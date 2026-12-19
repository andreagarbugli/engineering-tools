package framework

import "core:fmt"
import "core:mem"
import "vendor:directx/d3d11"
import "vendor:directx/dxgi"

// =================================================================================================
// Constants & D3D11 Types / State
// =================================================================================================

PRIM_VS_BYTECODE :: #load("../build/prim_vs.cso")
PRIM_PS_BYTECODE :: #load("../build/prim_ps.cso")

GLYPH_ATLAS_SIZE_PX :: 2048

Frame_Constants :: struct {
    viewport_size_px: [2]f32,
    text_gamma:       f32,
    _pad:             f32,
}
#assert(size_of(Frame_Constants) % 16 == 0)

dxgi_factory:           ^dxgi.IFactory2
dxgi_adapter:           ^dxgi.IAdapter
device:                 ^d3d11.IDevice
device_context:         ^d3d11.IDeviceContext
dxgi_swapchain:         ^dxgi.ISwapChain1
swapchain_rtv:          ^d3d11.IRenderTargetView

prim_vertex_shader:     ^d3d11.IVertexShader
prim_pixel_shader:      ^d3d11.IPixelShader
primitives_buffer:      ^d3d11.IBuffer
primitives_shader_view: ^d3d11.IShaderResourceView
frame_cbuffer:          ^d3d11.IBuffer
rasterizer_state:       ^d3d11.IRasterizerState
blend_state:            ^d3d11.IBlendState

glyph_atlas_texture:     ^d3d11.ITexture2D
glyph_atlas_shader_view: ^d3d11.IShaderResourceView
glyph_sampler:           ^d3d11.ISamplerState

frame_draw_count:       u32
frame_instance_count:   u32

clear_color    := [4]f32{ 0x0e / 255.0, 0x0e / 255.0, 0x10 / 255.0, 1.0 }
rhi_text_gamma := f32(0.78)

// =================================================================================================
// Targets & GPU Timestamp Queries
// =================================================================================================

rhi_swapchain_create_rtv :: proc() {
    back_buffer: ^d3d11.ITexture2D
    hr := dxgi_swapchain->GetBuffer(0, d3d11.ITexture2D_UUID, cast(^rawptr)&back_buffer)
    assert(hr >= 0)
    defer back_buffer->Release()

    hr = device->CreateRenderTargetView(back_buffer, nil, &swapchain_rtv)
    assert(hr >= 0)
}

// =================================================================================================
// Device Lifecycle & Submission
// =================================================================================================

@(require_results)
rhi_init :: proc(native_window: OS_Native_Window, prim_capacity: u32) -> bool {
    assert(native_window.hwnd != nil)
    assert(prim_capacity > 0)
    device_flags := d3d11.CREATE_DEVICE_FLAGS{ .BGRA_SUPPORT }
    when ODIN_DEBUG {
        device_flags += { .DEBUG }
    }

    feature_levels := [?]d3d11.FEATURE_LEVEL{ ._11_0 }
    hr := d3d11.CreateDevice(
        nil, .HARDWARE, nil,
        device_flags,
        raw_data(feature_levels[:]), len(feature_levels),
        d3d11.SDK_VERSION,
        &device, nil, &device_context,
    )
    if hr == dxgi.ERROR_SDK_COMPONENT_MISSING {
        device_flags -= { .DEBUG }
        hr = d3d11.CreateDevice(
            nil, .HARDWARE, nil,
            device_flags,
            raw_data(feature_levels[:]), len(feature_levels),
            d3d11.SDK_VERSION,
            &device, nil, &device_context,
        )
    }
    if hr < 0 || device == nil {
        fmt.eprintfln("D3D11 CreateDevice failed: 0x%08x", u32(hr))
        return false
    }

    dxgi_device: ^dxgi.IDevice
    hr = device->QueryInterface(dxgi.IDevice_UUID, cast(^rawptr)&dxgi_device)
    assert(hr >= 0)
    defer dxgi_device->Release()

    hr = dxgi_device->GetAdapter(&dxgi_adapter)
    assert(hr >= 0)
    hr = dxgi_adapter->GetParent(dxgi.IFactory2_UUID, cast(^rawptr)&dxgi_factory)
    assert(hr >= 0)

    swapchain_desc := dxgi.SWAP_CHAIN_DESC1{
        Format      = .R8G8B8A8_UNORM, // Non-sRGB gamma space so blends match browser goldens.
        SampleDesc  = { Count = 1 },
        BufferUsage = { .RENDER_TARGET_OUTPUT },
        BufferCount = 2,
        SwapEffect  = .FLIP_DISCARD,
        Scaling     = .NONE,
    }
    hr = dxgi_factory->CreateSwapChainForHwnd(device, native_window.hwnd, &swapchain_desc, nil, nil, &dxgi_swapchain)
    assert(hr >= 0)

    dxgi_factory->MakeWindowAssociation(native_window.hwnd, { .NO_ALT_ENTER })
    rhi_swapchain_create_rtv()

    // Create primitive shaders from offline-compiled DXBC bytecode (#load)
    hr = device->CreateVertexShader(
        raw_data(PRIM_VS_BYTECODE), len(PRIM_VS_BYTECODE),
        nil, &prim_vertex_shader,
    )
    assert(hr >= 0)

    hr = device->CreatePixelShader(
        raw_data(PRIM_PS_BYTECODE), len(PRIM_PS_BYTECODE),
        nil, &prim_pixel_shader,
    )
    assert(hr >= 0)

    primitives_buffer_desc := d3d11.BUFFER_DESC{
        ByteWidth           = prim_capacity * size_of(Primitive_Instance),
        Usage               = .DYNAMIC,
        BindFlags           = { .SHADER_RESOURCE },
        CPUAccessFlags      = { .WRITE },
        MiscFlags           = { .BUFFER_STRUCTURED },
        StructureByteStride = size_of(Primitive_Instance),
    }
    hr = device->CreateBuffer(&primitives_buffer_desc, nil, &primitives_buffer)
    assert(hr >= 0)

    primitives_shader_view_desc := d3d11.SHADER_RESOURCE_VIEW_DESC{
        Format        = .UNKNOWN, // Required by D3D11 for structured buffers
        ViewDimension = .BUFFER,
        Buffer = {
            FirstElement = 0,
            NumElements  = prim_capacity,
        },
    }
    hr = device->CreateShaderResourceView(primitives_buffer, &primitives_shader_view_desc, &primitives_shader_view)
    assert(hr >= 0)

    // Buffers
    cbuffer_desc := d3d11.BUFFER_DESC{
        ByteWidth      = size_of(Frame_Constants),
        Usage          = .DYNAMIC,
        BindFlags      = { .CONSTANT_BUFFER },
        CPUAccessFlags = { .WRITE },
    }
    hr = device->CreateBuffer(&cbuffer_desc, nil, &frame_cbuffer)
    assert(hr >= 0)

    // Fixed-function states
    rasterizer_desc := d3d11.RASTERIZER_DESC{
        FillMode      = .SOLID,
        CullMode      = .NONE,
        ScissorEnable = true,
    }
    hr = device->CreateRasterizerState(&rasterizer_desc, &rasterizer_state)
    assert(hr >= 0)

    blend_desc := d3d11.BLEND_DESC{}
    blend_desc.RenderTarget[0] = d3d11.RENDER_TARGET_BLEND_DESC{
        BlendEnable           = true,
        SrcBlend              = .ONE,
        DestBlend             = .INV_SRC_ALPHA,
        BlendOp               = .ADD,
        SrcBlendAlpha         = .ONE,
        DestBlendAlpha        = .INV_SRC_ALPHA,
        BlendOpAlpha          = .ADD,
        RenderTargetWriteMask = u8(transmute(u32)d3d11.COLOR_WRITE_ENABLE_ALL),
    }
    hr = device->CreateBlendState(&blend_desc, &blend_state)
    assert(hr >= 0)

    atlas_desc := d3d11.TEXTURE2D_DESC{
        Width      = GLYPH_ATLAS_SIZE_PX,
        Height     = GLYPH_ATLAS_SIZE_PX,
        MipLevels  = 1,
        ArraySize  = 1,
        Format     = .R8_UNORM,
        SampleDesc = { Count = 1 },
        Usage      = .DEFAULT,
        BindFlags  = { .SHADER_RESOURCE },
    }
    hr = device->CreateTexture2D(&atlas_desc, nil, &glyph_atlas_texture)
    assert(hr >= 0)

    hr = device->CreateShaderResourceView(glyph_atlas_texture, nil, &glyph_atlas_shader_view)
    assert(hr >= 0)

    sampler_desc := d3d11.SAMPLER_DESC{
         Filter         = .MIN_MAG_MIP_POINT,
         AddressU       = .CLAMP,
         AddressV       = .CLAMP,
         AddressW       = .CLAMP,
         ComparisonFunc = .NEVER,
         MaxLOD         = max(f32),
     }
     hr = device->CreateSamplerState(&sampler_desc, &glyph_sampler)
     assert(hr >= 0)

    return true
}

rhi_shutdown :: proc() {
    if glyph_sampler != nil do glyph_sampler->Release()
    if glyph_atlas_shader_view != nil do glyph_atlas_shader_view->Release()
    if glyph_atlas_texture != nil do glyph_atlas_texture->Release()
    if primitives_shader_view != nil do primitives_shader_view->Release()
    if primitives_buffer != nil do primitives_buffer->Release()
    if blend_state != nil do blend_state->Release()
    if rasterizer_state != nil do rasterizer_state->Release()
    if frame_cbuffer != nil do frame_cbuffer->Release()
    if prim_pixel_shader != nil do prim_pixel_shader->Release()
    if prim_vertex_shader != nil do prim_vertex_shader->Release()
    if swapchain_rtv != nil do swapchain_rtv->Release()
    if dxgi_swapchain != nil do dxgi_swapchain->Release()
    if dxgi_factory != nil do dxgi_factory->Release()
    if dxgi_adapter != nil do dxgi_adapter->Release()
    if device_context != nil do device_context->Release()
    if device != nil do device->Release()
}

rhi_resize :: proc(width_px, height_px: i32) {
    assert(width_px > 0 && height_px > 0)
    device_context->OMSetRenderTargets(0, nil, nil)
    if swapchain_rtv != nil {
        swapchain_rtv->Release()
        swapchain_rtv = nil
    }

    hr := dxgi_swapchain->ResizeBuffers(0, u32(width_px), u32(height_px), .UNKNOWN, {})
    assert(hr >= 0)

    rhi_swapchain_create_rtv()
}

rhi_trim :: proc() {
    if device == nil do return
    dxgi_dev3: ^dxgi.IDevice3
    if device->QueryInterface(dxgi.IDevice3_UUID, (^rawptr)(&dxgi_dev3)) >= 0 && dxgi_dev3 != nil {
        defer dxgi_dev3->Release()
        dxgi_dev3->Trim()
    }
}

rhi_glyph_atlas_upload_rect :: proc(
    x_px:            u16,
    y_px:            u16,
    width_px:        u16,
    height_px:       u16,
    pixels:          [^]u8,
    row_pitch_bytes: u32,
) {
    assert(width_px > 0 && height_px > 0)
    assert(u32(x_px) + u32(width_px) <= GLYPH_ATLAS_SIZE_PX)
    assert(u32(y_px) + u32(height_px) <= GLYPH_ATLAS_SIZE_PX)

    box := d3d11.BOX{
        left   = u32(x_px),
        top    = u32(y_px),
        front  = 0,
        right  = u32(x_px) + u32(width_px),
        bottom = u32(y_px) + u32(height_px),
        back   = 1,
    }
    device_context->UpdateSubresource(glyph_atlas_texture, 0, &box, pixels, row_pitch_bytes, 0)
}


rhi_submit_frame :: proc(width_px, height_px: i32) {
    rtv := swapchain_rtv

    assert(rtv != nil)
    assert(width_px > 0)
    assert(height_px > 0)

    rtv_target := rtv
    device_context->OMSetRenderTargets(1, &rtv_target, nil)
    device_context->ClearRenderTargetView(rtv, &clear_color)

    // Update per-frame constant buffer
    mapped: d3d11.MAPPED_SUBRESOURCE
    {
        hr := device_context->Map(frame_cbuffer, 0, .WRITE_DISCARD, {}, &mapped)
        assert(hr >= 0)
        defer device_context->Unmap(frame_cbuffer, 0)

        frame_constants := Frame_Constants{
            viewport_size_px = { f32(width_px), f32(height_px) },
            text_gamma       = rhi_text_gamma,
        }
        mem.copy(mapped.pData, &frame_constants, size_of(frame_constants))
    }

    // Bind pipeline state, viewport, scissor, and draw
    viewport := d3d11.VIEWPORT{
        TopLeftX = 0,
        TopLeftY = 0,
        Width    = f32(width_px),
        Height   = f32(height_px),
        MinDepth = 0,
        MaxDepth = 1,
    }
    scissor := d3d11.RECT{ 0, 0, width_px, height_px }

    frame_draw_count = 0
    frame_instance_count = 0
    if frame_primitives_count > 0 {
        assert(int(frame_primitives_count) <= len(frame_primitives))
        {
            hr := device_context->Map(primitives_buffer, 0, .WRITE_DISCARD, {}, &mapped)
            assert(hr >= 0)
            defer device_context->Unmap(primitives_buffer, 0)

            mem.copy(mapped.pData, &frame_primitives[0], int(frame_primitives_count) * size_of(Primitive_Instance))
        }

        device_context->IASetInputLayout(nil)
        device_context->IASetPrimitiveTopology(.TRIANGLESTRIP)
        device_context->VSSetShader(prim_vertex_shader, nil, 0)
        device_context->VSSetConstantBuffers(0, 1, &frame_cbuffer)
        device_context->VSSetShaderResources(0, 1, &primitives_shader_view)
        device_context->PSSetShader(prim_pixel_shader, nil, 0)
        ps_srvs := [2]^d3d11.IShaderResourceView{ primitives_shader_view, glyph_atlas_shader_view }
        device_context->PSSetShaderResources(0, 2, &ps_srvs[0])
        device_context->PSSetSamplers(0, 1, &glyph_sampler)
        device_context->PSSetConstantBuffers(0, 1, &frame_cbuffer)
        device_context->RSSetState(rasterizer_state)
        device_context->RSSetViewports(1, &viewport)
        device_context->RSSetScissorRects(1, &scissor)
        device_context->OMSetBlendState(blend_state, nil, 0xFFFFFFFF)

        device_context->DrawInstanced(4, frame_primitives_count, 0, 0)
        frame_draw_count = 1
        frame_instance_count = frame_primitives_count
    }
}

rhi_present :: proc(sync_interval: u32) {
    assert(dxgi_swapchain != nil)
    dxgi_swapchain->Present(sync_interval, {})
}

rhi_set_clear_color :: proc(rgba: [4]f32) {
    clear_color = rgba
}

rhi_set_text_gamma :: proc(gamma: f32) {
    rhi_text_gamma = gamma
}

@(require_results)
rhi_frame_stats :: proc() -> (draw_count, instance_count: u32) {
    return frame_draw_count, frame_instance_count
}
