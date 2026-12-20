package framework

import "core:fmt"
import "core:mem"
import "vendor:directx/d3d11"
import "vendor:directx/dxgi"

// =================================================================================================
// D3D11 Backend Implementation (nbio-style `_RHI_State` embedded in `RHI_State`)
// =================================================================================================

PRIM_VS_BYTECODE :: #load("../build/prim_vs.cso")
PRIM_PS_BYTECODE :: #load("../build/prim_ps.cso")

Frame_Constants :: struct {
    viewport_size_px: [2]f32,
    text_gamma:       f32,
    _pad:             f32,
}
#assert(size_of(Frame_Constants) % 16 == 0)

_RHI_State :: struct {
    dxgi_factory:            ^dxgi.IFactory2,
    dxgi_adapter:            ^dxgi.IAdapter,
    device:                  ^d3d11.IDevice,
    device_context:          ^d3d11.IDeviceContext,
    dxgi_swapchain:          ^dxgi.ISwapChain1,
    swapchain_rtv:           ^d3d11.IRenderTargetView,

    prim_vertex_shader:      ^d3d11.IVertexShader,
    prim_pixel_shader:       ^d3d11.IPixelShader,
    primitives_buffer:       ^d3d11.IBuffer,
    primitives_shader_view:  ^d3d11.IShaderResourceView,
    frame_cbuffer:           ^d3d11.IBuffer,
    rasterizer_state:        ^d3d11.IRasterizerState,
    blend_state:             ^d3d11.IBlendState,

    glyph_atlas_texture:     ^d3d11.ITexture2D,
    glyph_atlas_shader_view: ^d3d11.IShaderResourceView,
    glyph_sampler:           ^d3d11.ISamplerState,
}

// =================================================================================================
// Targets & Swapchain Helpers
// =================================================================================================

@(private = "file")
rhi_swapchain_create_rtv :: proc(rhi: ^RHI_State) {
    back_buffer: ^d3d11.ITexture2D
    hr := rhi.dxgi_swapchain->GetBuffer(0, d3d11.ITexture2D_UUID, cast(^rawptr)&back_buffer)
    assert(hr >= 0)
    defer back_buffer->Release()

    hr = rhi.device->CreateRenderTargetView(back_buffer, nil, &rhi.swapchain_rtv)
    assert(hr >= 0)
}

// =================================================================================================
// Device Lifecycle & Submission
// =================================================================================================

@(require_results)
rhi_init :: proc(rhi: ^RHI_State, native_window: OS_Native_Window, primitives_capacity: u32) -> (ok: bool) {
    assert(rhi != nil)
    assert(native_window.hwnd != nil)
    assert(primitives_capacity > 0)

    rhi^ = RHI_State{
        clear_color         = { 0x0e / 255.0, 0x0e / 255.0, 0x10 / 255.0, 1.0 },
        text_gamma          = 0.78,
        primitives_capacity = primitives_capacity,
    }
    defer if !ok do rhi_shutdown(rhi)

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
        &rhi.device, nil, &rhi.device_context,
    )
    if hr == dxgi.ERROR_SDK_COMPONENT_MISSING {
        device_flags -= { .DEBUG }
        hr = d3d11.CreateDevice(
            nil, .HARDWARE, nil,
            device_flags,
            raw_data(feature_levels[:]), len(feature_levels),
            d3d11.SDK_VERSION,
            &rhi.device, nil, &rhi.device_context,
        )
    }
    if hr < 0 || rhi.device == nil {
        fmt.eprintfln("D3D11 CreateDevice failed: 0x%08x", u32(hr))
        return false
    }

    dxgi_device: ^dxgi.IDevice
    hr = rhi.device->QueryInterface(dxgi.IDevice_UUID, cast(^rawptr)&dxgi_device)
    assert(hr >= 0)
    defer dxgi_device->Release()

    hr = dxgi_device->GetAdapter(&rhi.dxgi_adapter)
    assert(hr >= 0)
    hr = rhi.dxgi_adapter->GetParent(dxgi.IFactory2_UUID, cast(^rawptr)&rhi.dxgi_factory)
    assert(hr >= 0)

    swapchain_desc := dxgi.SWAP_CHAIN_DESC1{
        Format      = .R8G8B8A8_UNORM, // Non-sRGB gamma space so blends match browser goldens.
        SampleDesc  = { Count = 1 },
        BufferUsage = { .RENDER_TARGET_OUTPUT },
        BufferCount = 2,
        SwapEffect  = .FLIP_DISCARD,
        Scaling     = .NONE,
    }
    hr = rhi.dxgi_factory->CreateSwapChainForHwnd(rhi.device, native_window.hwnd, &swapchain_desc, nil, nil, &rhi.dxgi_swapchain)
    assert(hr >= 0)

    rhi.dxgi_factory->MakeWindowAssociation(native_window.hwnd, { .NO_ALT_ENTER })
    rhi_swapchain_create_rtv(rhi)

    // Create primitive shaders from offline-compiled DXBC bytecode (#load)
    hr = rhi.device->CreateVertexShader(
        raw_data(PRIM_VS_BYTECODE), len(PRIM_VS_BYTECODE),
        nil, &rhi.prim_vertex_shader,
    )
    assert(hr >= 0)

    hr = rhi.device->CreatePixelShader(
        raw_data(PRIM_PS_BYTECODE), len(PRIM_PS_BYTECODE),
        nil, &rhi.prim_pixel_shader,
    )
    assert(hr >= 0)

    primitives_buffer_desc := d3d11.BUFFER_DESC{
        ByteWidth           = primitives_capacity * size_of(Primitive_Instance),
        Usage               = .DYNAMIC,
        BindFlags           = { .SHADER_RESOURCE },
        CPUAccessFlags      = { .WRITE },
        MiscFlags           = { .BUFFER_STRUCTURED },
        StructureByteStride = size_of(Primitive_Instance),
    }
    hr = rhi.device->CreateBuffer(&primitives_buffer_desc, nil, &rhi.primitives_buffer)
    assert(hr >= 0)

    primitives_shader_view_desc := d3d11.SHADER_RESOURCE_VIEW_DESC{
        Format        = .UNKNOWN, // Required by D3D11 for structured buffers
        ViewDimension = .BUFFER,
        Buffer = {
            FirstElement = 0,
            NumElements  = primitives_capacity,
        },
    }
    hr = rhi.device->CreateShaderResourceView(rhi.primitives_buffer, &primitives_shader_view_desc, &rhi.primitives_shader_view)
    assert(hr >= 0)

    cbuffer_desc := d3d11.BUFFER_DESC{
        ByteWidth      = size_of(Frame_Constants),
        Usage          = .DYNAMIC,
        BindFlags      = { .CONSTANT_BUFFER },
        CPUAccessFlags = { .WRITE },
    }
    hr = rhi.device->CreateBuffer(&cbuffer_desc, nil, &rhi.frame_cbuffer)
    assert(hr >= 0)

    rasterizer_desc := d3d11.RASTERIZER_DESC{
        FillMode      = .SOLID,
        CullMode      = .NONE,
        ScissorEnable = true,
    }
    hr = rhi.device->CreateRasterizerState(&rasterizer_desc, &rhi.rasterizer_state)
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
    hr = rhi.device->CreateBlendState(&blend_desc, &rhi.blend_state)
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
    hr = rhi.device->CreateTexture2D(&atlas_desc, nil, &rhi.glyph_atlas_texture)
    assert(hr >= 0)

    hr = rhi.device->CreateShaderResourceView(rhi.glyph_atlas_texture, nil, &rhi.glyph_atlas_shader_view)
    assert(hr >= 0)

    sampler_desc := d3d11.SAMPLER_DESC{
        Filter         = .MIN_MAG_MIP_POINT,
        AddressU       = .CLAMP,
        AddressV       = .CLAMP,
        AddressW       = .CLAMP,
        ComparisonFunc = .NEVER,
        MaxLOD         = max(f32),
    }
    hr = rhi.device->CreateSamplerState(&sampler_desc, &rhi.glyph_sampler)
    assert(hr >= 0)

    return true
}

rhi_shutdown :: proc(rhi: ^RHI_State) {
    assert(rhi != nil)
    if rhi.glyph_sampler != nil           do rhi.glyph_sampler->Release()
    if rhi.glyph_atlas_shader_view != nil do rhi.glyph_atlas_shader_view->Release()
    if rhi.glyph_atlas_texture != nil     do rhi.glyph_atlas_texture->Release()
    if rhi.primitives_shader_view != nil  do rhi.primitives_shader_view->Release()
    if rhi.primitives_buffer != nil       do rhi.primitives_buffer->Release()
    if rhi.blend_state != nil             do rhi.blend_state->Release()
    if rhi.rasterizer_state != nil        do rhi.rasterizer_state->Release()
    if rhi.frame_cbuffer != nil           do rhi.frame_cbuffer->Release()
    if rhi.prim_pixel_shader != nil       do rhi.prim_pixel_shader->Release()
    if rhi.prim_vertex_shader != nil      do rhi.prim_vertex_shader->Release()
    if rhi.swapchain_rtv != nil           do rhi.swapchain_rtv->Release()
    if rhi.dxgi_swapchain != nil          do rhi.dxgi_swapchain->Release()
    if rhi.dxgi_factory != nil            do rhi.dxgi_factory->Release()
    if rhi.dxgi_adapter != nil            do rhi.dxgi_adapter->Release()
    if rhi.device_context != nil          do rhi.device_context->Release()
    if rhi.device != nil                  do rhi.device->Release()
    rhi^ = {}
}

rhi_resize :: proc(rhi: ^RHI_State, width_px, height_px: i32) {
    assert(rhi != nil && rhi.device_context != nil && rhi.dxgi_swapchain != nil)
    assert(width_px > 0 && height_px > 0)

    rhi.device_context->OMSetRenderTargets(0, nil, nil)
    if rhi.swapchain_rtv != nil {
        rhi.swapchain_rtv->Release()
        rhi.swapchain_rtv = nil
    }

    hr := rhi.dxgi_swapchain->ResizeBuffers(0, u32(width_px), u32(height_px), .UNKNOWN, {})
    assert(hr >= 0)

    rhi_swapchain_create_rtv(rhi)
}

rhi_trim :: proc(rhi: ^RHI_State) {
    if rhi == nil || rhi.device == nil do return
    dxgi_dev3: ^dxgi.IDevice3
    if rhi.device->QueryInterface(dxgi.IDevice3_UUID, (^rawptr)(&dxgi_dev3)) >= 0 && dxgi_dev3 != nil {
        defer dxgi_dev3->Release()
        dxgi_dev3->Trim()
    }
}

rhi_glyph_atlas_upload_rect :: proc(
    rhi:             ^RHI_State,
    x_px:            u16,
    y_px:            u16,
    width_px:        u16,
    height_px:       u16,
    pixels:          [^]u8,
    row_pitch_bytes: u32,
) {
    assert(rhi != nil && rhi.device_context != nil && rhi.glyph_atlas_texture != nil)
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
    rhi.device_context->UpdateSubresource(rhi.glyph_atlas_texture, 0, &box, pixels, row_pitch_bytes, 0)
}

rhi_submit_frame :: proc(rhi: ^RHI_State, prims: []Primitive_Instance, width_px, height_px: i32) {
    assert(rhi != nil && rhi.device_context != nil)
    rtv := rhi.swapchain_rtv
    assert(rtv != nil)
    assert(width_px > 0 && height_px > 0)

    rtv_target := rtv
    rhi.device_context->OMSetRenderTargets(1, &rtv_target, nil)
    rhi.device_context->ClearRenderTargetView(rtv, &rhi.clear_color)

    mapped: d3d11.MAPPED_SUBRESOURCE
    {
        hr := rhi.device_context->Map(rhi.frame_cbuffer, 0, .WRITE_DISCARD, {}, &mapped)
        assert(hr >= 0)
        defer rhi.device_context->Unmap(rhi.frame_cbuffer, 0)

        frame_constants := Frame_Constants{
            viewport_size_px = { f32(width_px), f32(height_px) },
            text_gamma       = rhi.text_gamma,
        }
        mem.copy(mapped.pData, &frame_constants, size_of(frame_constants))
    }

    viewport := d3d11.VIEWPORT{
        TopLeftX = 0,
        TopLeftY = 0,
        Width    = f32(width_px),
        Height   = f32(height_px),
        MinDepth = 0,
        MaxDepth = 1,
    }
    scissor := d3d11.RECT{ 0, 0, width_px, height_px }

    rhi.frame_draw_count     = 0
    rhi.frame_instance_count = 0
    if len(prims) > 0 {
        assert(u32(len(prims)) <= rhi.primitives_capacity)
        {
            hr := rhi.device_context->Map(rhi.primitives_buffer, 0, .WRITE_DISCARD, {}, &mapped)
            assert(hr >= 0)
            defer rhi.device_context->Unmap(rhi.primitives_buffer, 0)

            mem.copy(mapped.pData, raw_data(prims), len(prims) * size_of(Primitive_Instance))
        }

        rhi.device_context->IASetInputLayout(nil)
        rhi.device_context->IASetPrimitiveTopology(.TRIANGLESTRIP)
        rhi.device_context->VSSetShader(rhi.prim_vertex_shader, nil, 0)
        rhi.device_context->VSSetConstantBuffers(0, 1, &rhi.frame_cbuffer)
        rhi.device_context->VSSetShaderResources(0, 1, &rhi.primitives_shader_view)
        rhi.device_context->PSSetShader(rhi.prim_pixel_shader, nil, 0)
        ps_srvs := [2]^d3d11.IShaderResourceView{ rhi.primitives_shader_view, rhi.glyph_atlas_shader_view }
        rhi.device_context->PSSetShaderResources(0, 2, &ps_srvs[0])
        rhi.device_context->PSSetSamplers(0, 1, &rhi.glyph_sampler)
        rhi.device_context->PSSetConstantBuffers(0, 1, &rhi.frame_cbuffer)
        rhi.device_context->RSSetState(rhi.rasterizer_state)
        rhi.device_context->RSSetViewports(1, &viewport)
        rhi.device_context->RSSetScissorRects(1, &scissor)
        rhi.device_context->OMSetBlendState(rhi.blend_state, nil, 0xFFFFFFFF)

        rhi.device_context->DrawInstanced(4, u32(len(prims)), 0, 0)
        rhi.frame_draw_count     = 1
        rhi.frame_instance_count = u32(len(prims))
    }
}

rhi_present :: proc(rhi: ^RHI_State, sync_interval: u32) {
    assert(rhi != nil && rhi.dxgi_swapchain != nil)
    rhi.dxgi_swapchain->Present(sync_interval, {})
}
