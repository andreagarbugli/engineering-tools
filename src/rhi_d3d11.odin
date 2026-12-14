package main

import "core:fmt"
import "core:mem"
import "vendor:directx/d3d11"
import "vendor:directx/dxgi"

// =================================================================================================
// Constants & D3D11 Types / State
// =================================================================================================

GPU_TIMER_RING_COUNT :: 4
GPU_TIMER_POLL_MAX   :: 1_000_000

PRIM_VS_BYTECODE :: #load("../build/prim_vs.cso")
PRIM_PS_BYTECODE :: #load("../build/prim_ps.cso")

#assert(GPU_TIMER_RING_COUNT >= 3)

Frame_Constants :: struct {
    viewport_size_px: [2]f32,
    _pad:             [2]f32,
}
#assert(size_of(Frame_Constants) % 16 == 0)

GPU_Timer_Slot :: struct {
    disjoint: ^d3d11.IQuery,
    ts_start: ^d3d11.IQuery,
    ts_end:   ^d3d11.IQuery,
    written:  bool,
}

Offscreen_Target :: struct {
    texture:   ^d3d11.ITexture2D,
    rtv:       ^d3d11.IRenderTargetView,
    width_px:  u32,
    height_px: u32,
}

dxgi_factory:           ^dxgi.IFactory2
dxgi_adapter:           ^dxgi.IAdapter
d3d_device:             ^d3d11.IDevice
d3d_device_context:     ^d3d11.IDeviceContext
dxgi_swapchain:         ^dxgi.ISwapChain1
swapchain_rtv:          ^d3d11.IRenderTargetView

prim_vertex_shader:     ^d3d11.IVertexShader
prim_pixel_shader:      ^d3d11.IPixelShader
primitives_buffer:      ^d3d11.IBuffer
primitives_shader_view: ^d3d11.IShaderResourceView
frame_cbuffer:          ^d3d11.IBuffer
rasterizer_state:       ^d3d11.IRasterizerState
blend_state:            ^d3d11.IBlendState

gpu_timers:             [GPU_TIMER_RING_COUNT]GPU_Timer_Slot
gpu_timer_frame_count:  u64
gpu_last_time_ms:       f64
frame_draw_count:       u32
frame_instance_count:   u32

clear_color := [4]f32{ 0x0e / 255.0, 0x0e / 255.0, 0x10 / 255.0, 1.0 }

// =================================================================================================
// Targets & GPU Timestamp Queries
// =================================================================================================

rhi_swapchain_create_rtv :: proc() {
    back_buffer: ^d3d11.ITexture2D
    hr := dxgi_swapchain->GetBuffer(0, d3d11.ITexture2D_UUID, cast(^rawptr)&back_buffer)
    assert(hr >= 0)
    defer back_buffer->Release()

    hr = d3d_device->CreateRenderTargetView(back_buffer, nil, &swapchain_rtv)
    assert(hr >= 0)
}

rhi_offscreen_target_create :: proc(width_px, height_px: u32) -> Offscreen_Target {
    assert(width_px > 0)
    assert(height_px > 0)

    desc := d3d11.TEXTURE2D_DESC{
        Width      = width_px,
        Height     = height_px,
        MipLevels  = 1,
        ArraySize  = 1,
        Format     = .R8G8B8A8_UNORM,
        SampleDesc = { Count = 1 },
        Usage      = .DEFAULT,
        BindFlags  = { .RENDER_TARGET },
    }

    target := Offscreen_Target{
        width_px  = width_px,
        height_px = height_px,
    }
    hr := d3d_device->CreateTexture2D(&desc, nil, &target.texture)
    assert(hr >= 0)
    hr = d3d_device->CreateRenderTargetView(target.texture, nil, &target.rtv)
    assert(hr >= 0)
    return target
}

rhi_offscreen_target_destroy :: proc(target: ^Offscreen_Target) {
    if target.rtv != nil {
        target.rtv->Release()
        target.rtv = nil
    }
    if target.texture != nil {
        target.texture->Release()
        target.texture = nil
    }
}

gpu_query_get_data :: proc(query: ^d3d11.IQuery, out_ptr: rawptr, size_bytes: u32, wait: bool) -> bool {
    if !wait {
        no_flush := transmute(u32)d3d11.ASYNC_GETDATA_FLAGS{ .DONOTFLUSH }
        return d3d_device_context->GetData(query, out_ptr, size_bytes, no_flush) == 0
    }
    for _ in 0 ..< GPU_TIMER_POLL_MAX {
        if d3d_device_context->GetData(query, out_ptr, size_bytes, 0) == 0 {
            return true
        }
    }
    return false
}

gpu_timer_begin :: proc() {
    slot := &gpu_timers[gpu_timer_frame_count % GPU_TIMER_RING_COUNT]
    d3d_device_context->Begin(slot.disjoint)
    d3d_device_context->End(slot.ts_start) // TIMESTAMP queries use End only, never Begin.
}

gpu_timer_end :: proc(wait_for_oldest: bool) -> (gpu_ms: f64, ok: bool) {
    current := &gpu_timers[gpu_timer_frame_count % GPU_TIMER_RING_COUNT]
    d3d_device_context->End(current.ts_end)
    d3d_device_context->End(current.disjoint)
    current.written = true
    gpu_timer_frame_count += 1

    oldest := &gpu_timers[gpu_timer_frame_count % GPU_TIMER_RING_COUNT]
    if !oldest.written do return 0, false

    disjoint_data: d3d11.QUERY_DATA_TIMESTAMP_DISJOINT
    if !gpu_query_get_data(oldest.disjoint, &disjoint_data, size_of(disjoint_data), wait_for_oldest) {
        return 0, false
    }
    if disjoint_data.Disjoint != false || disjoint_data.Frequency == 0 {
        return 0, false
    }

    ts_start_ticks, ts_end_ticks: u64
    if !gpu_query_get_data(oldest.ts_start, &ts_start_ticks, size_of(ts_start_ticks), wait_for_oldest) {
        return 0, false
    }
    if !gpu_query_get_data(oldest.ts_end, &ts_end_ticks, size_of(ts_end_ticks), wait_for_oldest) {
        return 0, false
    }

    return f64(ts_end_ticks - ts_start_ticks) / f64(disjoint_data.Frequency) * 1000.0, true
}

// =================================================================================================
// Device Lifecycle & Submission
// =================================================================================================

@(require_results)
rhi_init :: proc(prim_capacity: u32) -> bool {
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
        &d3d_device, nil, &d3d_device_context,
    )
    if hr == dxgi.ERROR_SDK_COMPONENT_MISSING {
        device_flags -= { .DEBUG }
        hr = d3d11.CreateDevice(
            nil, .HARDWARE, nil,
            device_flags,
            raw_data(feature_levels[:]), len(feature_levels),
            d3d11.SDK_VERSION,
            &d3d_device, nil, &d3d_device_context,
        )
    }
    if hr < 0 || d3d_device == nil {
        fmt.eprintfln("D3D11 CreateDevice failed: 0x%08x", u32(hr))
        return false
    }

    dxgi_device: ^dxgi.IDevice
    hr = d3d_device->QueryInterface(dxgi.IDevice_UUID, cast(^rawptr)&dxgi_device)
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
    hr = dxgi_factory->CreateSwapChainForHwnd(d3d_device, window_handle, &swapchain_desc, nil, nil, &dxgi_swapchain)
    assert(hr >= 0)

    dxgi_factory->MakeWindowAssociation(window_handle, { .NO_ALT_ENTER })
    rhi_swapchain_create_rtv()
    needs_resize = false

    // Create primitive shaders from offline-compiled DXBC bytecode (#load)
    hr = d3d_device->CreateVertexShader(
        raw_data(PRIM_VS_BYTECODE), len(PRIM_VS_BYTECODE),
        nil, &prim_vertex_shader,
    )
    assert(hr >= 0)

    hr = d3d_device->CreatePixelShader(
        raw_data(PRIM_PS_BYTECODE), len(PRIM_PS_BYTECODE),
        nil, &prim_pixel_shader,
    )
    assert(hr >= 0)

    primitives_buffer_desc := d3d11.BUFFER_DESC{
        ByteWidth           = prim_capacity * size_of(Prim_Instance),
        Usage               = .DYNAMIC,
        BindFlags           = { .SHADER_RESOURCE },
        CPUAccessFlags      = { .WRITE },
        MiscFlags           = { .BUFFER_STRUCTURED },
        StructureByteStride = size_of(Prim_Instance),
    }
    hr = d3d_device->CreateBuffer(&primitives_buffer_desc, nil, &primitives_buffer)
    assert(hr >= 0)

    primitives_shader_view_desc := d3d11.SHADER_RESOURCE_VIEW_DESC{
        Format        = .UNKNOWN, // Required by D3D11 for structured buffers
        ViewDimension = .BUFFER,
        Buffer = {
            FirstElement = 0,
            NumElements  = prim_capacity,
        },
    }
    hr = d3d_device->CreateShaderResourceView(primitives_buffer, &primitives_shader_view_desc, &primitives_shader_view)
    assert(hr >= 0)

    // Buffers
    cbuffer_desc := d3d11.BUFFER_DESC{
        ByteWidth      = size_of(Frame_Constants),
        Usage          = .DYNAMIC,
        BindFlags      = { .CONSTANT_BUFFER },
        CPUAccessFlags = { .WRITE },
    }
    hr = d3d_device->CreateBuffer(&cbuffer_desc, nil, &frame_cbuffer)
    assert(hr >= 0)

    // Fixed-function states
    rasterizer_desc := d3d11.RASTERIZER_DESC{
        FillMode      = .SOLID,
        CullMode      = .NONE,
        ScissorEnable = true,
    }
    hr = d3d_device->CreateRasterizerState(&rasterizer_desc, &rasterizer_state)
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
    hr = d3d_device->CreateBlendState(&blend_desc, &blend_state)
    assert(hr >= 0)

    // GPU timestamp query ring
    disjoint_desc := d3d11.QUERY_DESC{ Query = .TIMESTAMP_DISJOINT }
    timestamp_desc := d3d11.QUERY_DESC{ Query = .TIMESTAMP }
    for &slot in gpu_timers {
        assert(d3d_device->CreateQuery(&disjoint_desc, &slot.disjoint) >= 0)
        assert(d3d_device->CreateQuery(&timestamp_desc, &slot.ts_start) >= 0)
        assert(d3d_device->CreateQuery(&timestamp_desc, &slot.ts_end) >= 0)
    }

    return true
}

rhi_shutdown :: proc() {
    for &slot in gpu_timers {
        if slot.ts_end != nil do slot.ts_end->Release()
        if slot.ts_start != nil do slot.ts_start->Release()
        if slot.disjoint != nil do slot.disjoint->Release()
    }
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
    if d3d_device_context != nil do d3d_device_context->Release()
    if d3d_device != nil do d3d_device->Release()
}

draw_scene :: proc(rtv: ^d3d11.IRenderTargetView, width_px, height_px: i32) {
    assert(rtv != nil)
    assert(width_px > 0)
    assert(height_px > 0)

    rtv_target := rtv
    d3d_device_context->OMSetRenderTargets(1, &rtv_target, nil)
    d3d_device_context->ClearRenderTargetView(rtv, &clear_color)

    // Update per-frame constant buffer
    mapped: d3d11.MAPPED_SUBRESOURCE
    {
        hr := d3d_device_context->Map(frame_cbuffer, 0, .WRITE_DISCARD, {}, &mapped)
        assert(hr >= 0)
        defer d3d_device_context->Unmap(frame_cbuffer, 0)

        frame_constants := Frame_Constants{
            viewport_size_px = { f32(width_px), f32(height_px) },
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
            hr := d3d_device_context->Map(primitives_buffer, 0, .WRITE_DISCARD, {}, &mapped)
            assert(hr >= 0)
            defer d3d_device_context->Unmap(primitives_buffer, 0)

            mem.copy(mapped.pData, &frame_primitives[0], int(frame_primitives_count) * size_of(Prim_Instance))
        }

        d3d_device_context->IASetInputLayout(nil)
        d3d_device_context->IASetPrimitiveTopology(.TRIANGLESTRIP)
        d3d_device_context->VSSetShader(prim_vertex_shader, nil, 0)
        d3d_device_context->VSSetConstantBuffers(0, 1, &frame_cbuffer)
        d3d_device_context->VSSetShaderResources(0, 1, &primitives_shader_view)
        d3d_device_context->PSSetShader(prim_pixel_shader, nil, 0)
        d3d_device_context->PSSetShaderResources(0, 1, &primitives_shader_view)
        d3d_device_context->RSSetState(rasterizer_state)
        d3d_device_context->RSSetViewports(1, &viewport)
        d3d_device_context->RSSetScissorRects(1, &scissor)
        d3d_device_context->OMSetBlendState(blend_state, nil, 0xFFFFFFFF)

        d3d_device_context->DrawInstanced(4, frame_primitives_count, 0, 0)
        frame_draw_count = 1
        frame_instance_count = frame_primitives_count
    }
}
