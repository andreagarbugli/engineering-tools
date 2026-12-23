package framework

import "core:fmt"
import "core:image"
import "core:image/png"
import "core:math"
import "core:mem"
import w32 "core:sys/windows"
import "core:time"
import "vendor:directx/d3d11"
import "vendor:directx/dxgi"
import "base"
import "platform"

// =================================================================================================
// D3D11 Backend
// =================================================================================================

PRIM_VS_BYTECODE    :: #load("../build/prim_vs.cso")
PRIM_PS_BYTECODE    :: #load("../build/prim_ps.cso")
RHI_GPU_TIMER_SLOTS :: 3
RHI_RELEASE_WAIT_MS :: 20

Frame_Constants :: struct {
    viewport_size_px: [2]f32,
    text_gamma:       f32,
    instance_offset:  u32,
}
#assert(size_of(Frame_Constants) % 16 == 0)

@(private = "file")
RHI_D3D11_Timer_Slot :: struct {
    disjoint:  ^d3d11.IQuery,
    start:     ^d3d11.IQuery,
    end:       ^d3d11.IQuery,
    in_flight: bool,
}

@(private = "file")
RHI_D3D11_Texture_Slot :: struct {
    texture:    ^d3d11.ITexture2D,
    srv:        ^d3d11.IShaderResourceView,
    rtv:        ^d3d11.IRenderTargetView, // Only for desc.render_target
    width_px:   u32,
    height_px:  u32,
    generation: u16,
    filter:     RHI_Texture_Filter,
    in_use:     bool,
}

_RHI_State :: struct {
    native_window:           platform.Native_Window, // For rhi_recreate
    dxgi_factory:            ^dxgi.IFactory2,
    dxgi_adapter:            ^dxgi.IAdapter,
    driver_version:          dxgi.LARGE_INTEGER, // 0 until rhi_info asks
    device:                  ^d3d11.IDevice,
    device_context:          ^d3d11.IDeviceContext,
    dxgi_swapchain:          ^dxgi.ISwapChain1,
    swapchain_rtv:           ^d3d11.IRenderTargetView,

    prim_vertex_shader:      ^d3d11.IVertexShader,
    prim_pixel_shader:       ^d3d11.IPixelShader,
    primitives_buffer:       ^d3d11.IBuffer,
    primitives_shader_view:  ^d3d11.IShaderResourceView,
    primitives_room:         u32, // What fits now, up to primitives_capacity
    frame_cbuffer:           ^d3d11.IBuffer,
    rasterizer_state:        ^d3d11.IRasterizerState,
    blend_state:             ^d3d11.IBlendState,

    glyph_atlas_texture:     ^d3d11.ITexture2D,
    glyph_atlas_shader_view: ^d3d11.IShaderResourceView,
    glyph_atlas_size_px:     u16,
    glyph_sampler:           ^d3d11.ISamplerState,

    // 3 GPU timestamps in flight
    timer_slots:             [RHI_GPU_TIMER_SLOTS]RHI_D3D11_Timer_Slot,
    timer_write_idx:         u32,
    timer_last_submitted:    u32,

    // Offscreen target of --shot and --bench
    offscreen_tex:           ^d3d11.ITexture2D,
    offscreen_rtv:           ^d3d11.IRenderTargetView,
    offscreen_w_px:          i32,
    offscreen_h_px:          i32,

    // Made by the first frame with glass
    scene_tex:               ^d3d11.ITexture2D,
    scene_srv:               ^d3d11.IShaderResourceView,
    scene_w_px:              i32,
    scene_h_px:              i32,

    textures:                [RHI_TEXTURE_CAPACITY]RHI_D3D11_Texture_Slot,
    linear_sampler:          ^d3d11.ISamplerState,
}

// =================================================================================================
// Targets & GPU Timestamp Helpers
// =================================================================================================

// A lost device (driver update, GPU switch) is not a bug: rhi_recreate handles it. Other failures assert.
@(private = "file", require_results)
rhi_check :: proc(rhi: ^RHI_State, hr: dxgi.HRESULT) -> bool {
    if hr >= 0 do return true
    switch hr {
    case dxgi.ERROR_DEVICE_REMOVED, dxgi.ERROR_DEVICE_RESET, dxgi.ERROR_DEVICE_HUNG, dxgi.ERROR_DRIVER_INTERNAL_ERROR:
        if !rhi.device_lost {
            fmt.eprintfln("D3D11 device lost: 0x%08x (reason 0x%08x)", u32(hr), u32(rhi.device->GetDeviceRemovedReason()))
        }
        rhi.device_lost = true
    }
    return false
}

@(private = "file")
rhi_swapchain_create_rtv :: proc(rhi: ^RHI_State) {
    back_buffer: ^d3d11.ITexture2D
    hr := rhi.dxgi_swapchain->GetBuffer(0, d3d11.ITexture2D_UUID, cast(^rawptr)&back_buffer)
    if !rhi_check(rhi, hr) {
        assert(rhi.device_lost, "swapchain GetBuffer failed")
        return
    }
    defer back_buffer->Release()

    hr = rhi.device->CreateRenderTargetView(back_buffer, nil, &rhi.swapchain_rtv)
    assert(rhi_check(rhi, hr) || rhi.device_lost, "CreateRenderTargetView failed")
}

@(private = "file")
rhi_ensure_offscreen :: proc(rhi: ^RHI_State, width_px, height_px: i32) {
    assert(width_px > 0 && height_px > 0)
    if rhi.offscreen_tex != nil && rhi.offscreen_w_px == width_px && rhi.offscreen_h_px == height_px {
        return
    }
    if rhi.offscreen_rtv != nil {
        rhi.offscreen_rtv->Release()
        rhi.offscreen_rtv = nil
    }
    if rhi.offscreen_tex != nil {
        rhi.offscreen_tex->Release()
        rhi.offscreen_tex = nil
    }

    tex_desc := d3d11.TEXTURE2D_DESC{
        Width      = u32(width_px),
        Height     = u32(height_px),
        MipLevels  = 1,
        ArraySize  = 1,
        Format     = .R8G8B8A8_UNORM,
        SampleDesc = { Count = 1 },
        Usage      = .DEFAULT,
        BindFlags  = { .RENDER_TARGET },
    }
    hr := rhi.device->CreateTexture2D(&tex_desc, nil, &rhi.offscreen_tex)
    assert(hr >= 0)

    hr = rhi.device->CreateRenderTargetView(rhi.offscreen_tex, nil, &rhi.offscreen_rtv)
    assert(hr >= 0)

    rhi.offscreen_w_px = width_px
    rhi.offscreen_h_px = height_px
}

@(private = "file")
rhi_release_scene_copy :: proc(rhi: ^RHI_State) {
    if rhi.scene_srv != nil do rhi.scene_srv->Release()
    if rhi.scene_tex != nil do rhi.scene_tex->Release()
    rhi.scene_srv, rhi.scene_tex   = nil, nil
    rhi.scene_w_px, rhi.scene_h_px = 0, 0
}

// Copies `region_px` of `rtv` into the scene copy.
@(private = "file")
rhi_copy_scene :: proc(rhi: ^RHI_State, rtv: ^d3d11.IRenderTargetView, region_px: [4]f32, width_px, height_px: i32) {
    if rhi.scene_tex == nil || rhi.scene_w_px != width_px || rhi.scene_h_px != height_px {
        rhi_release_scene_copy(rhi)

        tex_desc := d3d11.TEXTURE2D_DESC{
            Width      = u32(width_px),
            Height     = u32(height_px),
            MipLevels  = 1,
            ArraySize  = 1,
            Format     = .R8G8B8A8_UNORM, // CopySubresourceRegion does not convert
            SampleDesc = { Count = 1 },
            Usage      = .DEFAULT,
            BindFlags  = { .SHADER_RESOURCE },
        }
        hr := rhi.device->CreateTexture2D(&tex_desc, nil, &rhi.scene_tex)
        if hr >= 0 do hr = rhi.device->CreateShaderResourceView(rhi.scene_tex, nil, &rhi.scene_srv)
        if !rhi_check(rhi, hr) {
            assert(rhi.device_lost, "scene copy texture failed")
            return
        }
        rhi.scene_w_px = width_px
        rhi.scene_h_px = height_px
    }

    target: ^d3d11.IResource
    rtv->GetResource(&target)
    defer target->Release()

    box := d3d11.BOX{
        left   = u32(math.floor(region_px.x)),
        top    = u32(math.floor(region_px.y)),
        right  = u32(math.ceil(region_px.z)),
        bottom = u32(math.ceil(region_px.w)),
        back   = 1,
    }
    rhi.device_context->CopySubresourceRegion(rhi.scene_tex, 0, box.left, box.top, 0, target, 0, &box)
}

@(private = "file")
rhi_try_read_timer_slot :: proc(rhi: ^RHI_State, slot: ^RHI_D3D11_Timer_Slot, flags: d3d11.ASYNC_GETDATA_FLAGS) -> (ms: f32, ready: bool, valid: bool) {
    if !slot.in_flight || slot.disjoint == nil do return 0, false, false

    flags_u32 := transmute(u32)flags
    disjoint_data: d3d11.QUERY_DATA_TIMESTAMP_DISJOINT
    if rhi.device_context->GetData(slot.disjoint, &disjoint_data, size_of(disjoint_data), flags_u32) != 0 {
        return 0, false, false
    }
    t0, t1: u64
    if rhi.device_context->GetData(slot.start, &t0, size_of(t0), flags_u32) != 0 {
        return 0, false, false
    }
    if rhi.device_context->GetData(slot.end, &t1, size_of(t1), flags_u32) != 0 {
        return 0, false, false
    }

    slot.in_flight = false
    if disjoint_data.Disjoint != false || disjoint_data.Frequency == 0 || t1 < t0 {
        return 0, true, false
    }
    elapsed_ms := f32(f64(t1 - t0) * 1000.0 / f64(disjoint_data.Frequency))
    return elapsed_ms, true, true
}

@(private = "file")
rhi_poll_timers :: proc(rhi: ^RHI_State) {
    for &slot in rhi.timer_slots {
        ms, ready, valid := rhi_try_read_timer_slot(rhi, &slot, { .DONOTFLUSH })
        if ready && valid {
            rhi.gpu_last_ms = ms
        }
    }
}

// Waits for the last frame's GPU time (--bench).
@(require_results)
rhi_gpu_wait_last_ms :: proc(rhi: ^RHI_State) -> (ms: f32, ok: bool) {
    assert(rhi != nil && rhi.device_context != nil)
    slot := &rhi.timer_slots[rhi.timer_last_submitted]
    if !slot.in_flight do return rhi.gpu_last_ms, false

    rhi.device_context->Flush()
    MAX_SPINS :: 1_000_000
    for _ in 0 ..< MAX_SPINS {
        elapsed_ms, ready, valid := rhi_try_read_timer_slot(rhi, slot, {})
        if ready {
            if valid {
                rhi.gpu_last_ms = elapsed_ms
            }
            return elapsed_ms, valid
        }
    }
    slot.in_flight = false
    return 0, false
}

// =================================================================================================
// Device Lifecycle & Submission
// =================================================================================================

@(require_results)
rhi_init :: proc(
    rhi:                 ^RHI_State,
    native_window:       platform.Native_Window,
    primitives_capacity: u32,
    no_driver_threads:   bool = false,
) -> (ok: bool) {
    assert(rhi != nil)
    assert(native_window.hwnd != nil)
    assert(primitives_capacity > 0)

    rhi^ = RHI_State{
        native_window       = native_window,
        clear_color         = { 0x0e / 255.0, 0x0e / 255.0, 0x10 / 255.0, 1.0 },
        text_gamma          = 0.78,
        primitives_capacity = primitives_capacity,
        no_driver_threads   = no_driver_threads,
    }
    defer if !ok do rhi_shutdown(rhi)

    device_flags := d3d11.CREATE_DEVICE_FLAGS{ .BGRA_SUPPORT }
    when ODIN_DEBUG {
        device_flags += { .DEBUG }
    } else {
        device_flags += { .SINGLETHREADED }
    }
    // The driver's own threads cost 17 MB on an Iris Xe and make no frame faster, but they compile the shaders:
    // without them the very first start took 1.4 to 3.9 s instead of 0.6 s.
    if no_driver_threads do device_flags += { .PREVENT_INTERNAL_THREADING_OPTIMIZATIONS }

    // The debug layer may not be installed: then the plain device. WARP (CPU) is the last resort.
    Device_Attempt :: struct { driver: d3d11.DRIVER_TYPE, flags: d3d11.CREATE_DEVICE_FLAGS }
    attempts := [?]Device_Attempt{
        { .HARDWARE, device_flags },
        { .HARDWARE, device_flags - { .DEBUG } },
        { .WARP,     device_flags - { .DEBUG } },
    }
    feature_levels := [?]d3d11.FEATURE_LEVEL{ ._11_0 }
    hr: dxgi.HRESULT
    for attempt in attempts {
        hr = d3d11.CreateDevice(
            nil, attempt.driver, nil,
            attempt.flags,
            raw_data(feature_levels[:]), len(feature_levels),
            d3d11.SDK_VERSION,
            &rhi.device, nil, &rhi.device_context,
        )
        if hr >= 0 {
            rhi.is_software = attempt.driver == .WARP
            if rhi.is_software do fmt.eprintln("D3D11: no usable GPU, drawing with the CPU (WARP)")
            break
        }
    }
    if hr < 0 || rhi.device == nil {
        fmt.eprintfln("D3D11 CreateDevice failed: 0x%08x", u32(hr))
        return false
    }

    dxgi_device: ^dxgi.IDevice1
    hr = rhi.device->QueryInterface(dxgi.IDevice1_UUID, cast(^rawptr)&dxgi_device)
    assert(hr >= 0)
    defer dxgi_device->Release()

    // The default of 3 queued frames shows input up to 3 refreshes late.
    dxgi_device->SetMaximumFrameLatency(1)

    hr = dxgi_device->GetAdapter(&rhi.dxgi_adapter)
    assert(hr >= 0)
    hr = rhi.dxgi_adapter->GetParent(dxgi.IFactory2_UUID, cast(^rawptr)&rhi.dxgi_factory)
    assert(hr >= 0)

    swapchain_desc := dxgi.SWAP_CHAIN_DESC1{
        Format      = .R8G8B8A8_UNORM, // Not sRGB: blends match the browser goldens
        SampleDesc  = { Count = 1 },
        BufferUsage = { .RENDER_TARGET_OUTPUT },
        BufferCount = 2,
        SwapEffect  = .FLIP_DISCARD,
        Scaling     = .NONE,
    }
    hr = rhi.dxgi_factory->CreateSwapChainForHwnd(rhi.device, native_window.hwnd, &swapchain_desc, nil, nil, &rhi.dxgi_swapchain)
    if hr < 0 {
        fmt.eprintfln("CreateSwapChainForHwnd failed: 0x%08x", u32(hr))
        return false
    }

    rhi.dxgi_factory->MakeWindowAssociation(native_window.hwnd, { .NO_ALT_ENTER })
    rhi_swapchain_create_rtv(rhi)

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

    if !rhi_prims_set_room(rhi, rhi_prims_room(0, primitives_capacity)) do return false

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

    if rhi_glyph_atlas_reserve(rhi, base.GLYPH_ATLAS_SIZE_START_PX) == 0 do return false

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

    linear_sampler_desc := d3d11.SAMPLER_DESC{
        Filter         = .MIN_MAG_MIP_LINEAR,
        AddressU       = .CLAMP,
        AddressV       = .CLAMP,
        AddressW       = .CLAMP,
        ComparisonFunc = .NEVER,
        MaxLOD         = max(f32),
    }
    hr = rhi.device->CreateSamplerState(&linear_sampler_desc, &rhi.linear_sampler)
    assert(hr >= 0)

    disjoint_desc  := d3d11.QUERY_DESC{ Query = .TIMESTAMP_DISJOINT }
    timestamp_desc := d3d11.QUERY_DESC{ Query = .TIMESTAMP }
    for &slot in rhi.timer_slots {
        hr = rhi.device->CreateQuery(&disjoint_desc, &slot.disjoint)
        assert(hr >= 0)
        hr = rhi.device->CreateQuery(&timestamp_desc, &slot.start)
        assert(hr >= 0)
        hr = rhi.device->CreateQuery(&timestamp_desc, &slot.end)
        assert(hr >= 0)
    }

    return true
}

// After `device_lost`. Old texture handles stay invalid; whoever owned them uploads again.
@(require_results)
rhi_recreate :: proc(rhi: ^RHI_State) -> bool {
    assert(rhi != nil && rhi.native_window.hwnd != nil)
    window            := rhi.native_window
    capacity          := rhi.primitives_capacity
    no_driver_threads := rhi.no_driver_threads
    generations: [RHI_TEXTURE_CAPACITY]u16
    for &slot, slot_idx in rhi.textures do generations[slot_idx] = slot.generation

    rhi_shutdown(rhi)
    ok := rhi_init(rhi, window, capacity, no_driver_threads)
    rhi.native_window       = window
    rhi.primitives_capacity = capacity
    rhi.no_driver_threads   = no_driver_threads
    rhi.device_lost         = !ok
    for &slot, slot_idx in rhi.textures do slot.generation = generations[slot_idx]
    return ok
}

rhi_shutdown :: proc(rhi: ^RHI_State) {
    assert(rhi != nil)
    if rhi.device_context != nil {
        // D3D11 destroys lazily, and a swapchain still in that queue blocks a second one on this window.
        rhi.device_context->ClearState()
        rhi.device_context->Flush()
    }
    for &slot in rhi.timer_slots {
        if slot.end != nil      do slot.end->Release()
        if slot.start != nil    do slot.start->Release()
        if slot.disjoint != nil do slot.disjoint->Release()
    }
    for &tex_slot in rhi.textures {
        if tex_slot.rtv != nil     do tex_slot.rtv->Release()
        if tex_slot.srv != nil     do tex_slot.srv->Release()
        if tex_slot.texture != nil do tex_slot.texture->Release()
    }
    rhi_release_scene_copy(rhi)
    if rhi.offscreen_rtv != nil           do rhi.offscreen_rtv->Release()
    if rhi.offscreen_tex != nil           do rhi.offscreen_tex->Release()
    if rhi.linear_sampler != nil          do rhi.linear_sampler->Release()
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
    if !rhi_check(rhi, hr) {
        assert(rhi.device_lost, "ResizeBuffers failed")
        return
    }

    rhi_swapchain_create_rtv(rhi)
}

// Blocks for about 30 ms, so only for an app that goes to sleep. The next frame makes what it needs again.
rhi_release_unused_memory :: proc(rhi: ^RHI_State) {
    assert(rhi != nil)
    if rhi.device == nil || rhi.device_lost do return

    // What is bound stays alive.
    rhi.device_context->ClearState()

    // Also if still in use: it is as large as the window, and quick to make.
    rhi_release_scene_copy(rhi)
    room := rhi_prims_room(rhi.frame_instance_count, rhi.primitives_capacity)
    if room < rhi.primitives_room do _ = rhi_prims_set_room(rhi, room) // Failed: the old one still works

    // Destroyed at the next Flush, on a thread of the driver. A wait too short only frees less.
    rhi.device_context->Flush()
    time.sleep(RHI_RELEASE_WAIT_MS * time.Millisecond)

    // Without Trim the driver keeps the memory for its next buffers.
    dxgi_dev3: ^dxgi.IDevice3
    if rhi.device->QueryInterface(dxgi.IDevice3_UUID, (^rawptr)(&dxgi_dev3)) >= 0 && dxgi_dev3 != nil {
        defer dxgi_dev3->Release()
        dxgi_dev3->Trim()
    }
}

// Strings live until the end of the frame.
@(require_results)
rhi_info :: proc(rhi: ^RHI_State) -> (info: RHI_Info) {
    assert(rhi != nil)
    if rhi.device == nil do return {}

    level := u32(rhi.device->GetFeatureLevel()) // 0xb100 is 11.1
    info.backend     = fmt.tprintf("Direct3D 11, level %d.%d", level >> 12, (level >> 8) & 0xF)
    info.prims_room  = rhi.primitives_room
    info.prims_bytes = u64(rhi.primitives_room) * size_of(base.Primitive_Instance)
    info.atlas_bytes = u64(rhi.glyph_atlas_size_px) * u64(rhi.glyph_atlas_size_px)
    info.glass_bytes = u64(rhi.scene_w_px) * u64(rhi.scene_h_px) * 4
    for &slot in rhi.textures {
        if slot.in_use do info.images_bytes += u64(slot.width_px) * u64(slot.height_px) * 4
    }
    swapchain_desc: dxgi.SWAP_CHAIN_DESC1
    if rhi.dxgi_swapchain->GetDesc1(&swapchain_desc) >= 0 {
        info.window_bytes = u64(swapchain_desc.Width) * u64(swapchain_desc.Height) * u64(swapchain_desc.BufferCount) * 4
    }

    adapter_desc: dxgi.ADAPTER_DESC
    if rhi.dxgi_adapter->GetDesc(&adapter_desc) >= 0 {
        info.adapter = w32.utf16_to_utf8(adapter_desc.Description[:], context.temp_allocator) or_else ""
    }
    // Once: it takes 2 to 3 ms.
    if rhi.driver_version == 0 do rhi.dxgi_adapter->CheckInterfaceSupport(dxgi.IDevice_UUID, &rhi.driver_version)
    if rhi.driver_version != 0 {
        parts      := transmute([4]u16)rhi.driver_version
        info.driver = fmt.tprintf("%d.%d.%d.%d", parts[3], parts[2], parts[1], parts[0])
    }
    adapter3: ^dxgi.IAdapter3
    if rhi.dxgi_adapter->QueryInterface(dxgi.IAdapter3_UUID, (^rawptr)(&adapter3)) >= 0 && adapter3 != nil {
        defer adapter3->Release()
        // A GPU inside the CPU reports its share as local too.
        for group in dxgi.MEMORY_SEGMENT_GROUP {
            memory: dxgi.QUERY_VIDEO_MEMORY_INFO
            if adapter3->QueryVideoMemoryInfo(0, group, &memory) >= 0 do info.gpu_used_bytes += memory.CurrentUsage
        }
    }
    return info
}

// Returns the size there is. The pixels keep their place in the top left corner.
@(require_results)
rhi_glyph_atlas_reserve :: proc(rhi: ^RHI_State, size_px: u16) -> (actual_px: u16) {
    assert(rhi != nil && rhi.device != nil)
    assert(size_px > 0 && size_px <= base.GLYPH_ATLAS_SIZE_MAX_PX)
    if size_px <= rhi.glyph_atlas_size_px do return rhi.glyph_atlas_size_px

    atlas_desc := d3d11.TEXTURE2D_DESC{
        Width      = u32(size_px),
        Height     = u32(size_px),
        MipLevels  = 1,
        ArraySize  = 1,
        Format     = .R8_UNORM,
        SampleDesc = { Count = 1 },
        Usage      = .DEFAULT,
        BindFlags  = { .SHADER_RESOURCE },
    }
    texture: ^d3d11.ITexture2D
    if !rhi_check(rhi, rhi.device->CreateTexture2D(&atlas_desc, nil, &texture)) do return rhi.glyph_atlas_size_px
    view: ^d3d11.IShaderResourceView
    if !rhi_check(rhi, rhi.device->CreateShaderResourceView(texture, nil, &view)) {
        texture->Release()
        return rhi.glyph_atlas_size_px
    }

    if rhi.glyph_atlas_texture != nil {
        rhi.device_context->CopySubresourceRegion(texture, 0, 0, 0, 0, rhi.glyph_atlas_texture, 0, nil)
        rhi.glyph_atlas_shader_view->Release()
        rhi.glyph_atlas_texture->Release()
    }
    rhi.glyph_atlas_texture     = texture
    rhi.glyph_atlas_shader_view = view
    rhi.glyph_atlas_size_px     = size_px
    return size_px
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
    assert(u32(x_px) + u32(width_px) <= u32(rhi.glyph_atlas_size_px))
    assert(u32(y_px) + u32(height_px) <= u32(rhi.glyph_atlas_size_px))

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

// Rewritten every frame, so there is nothing to copy.
@(private = "file", require_results)
rhi_prims_set_room :: proc(rhi: ^RHI_State, room: u32) -> bool {
    assert(room > 0 && room <= rhi.primitives_capacity)
    buffer_desc := d3d11.BUFFER_DESC{
        ByteWidth           = room * size_of(base.Primitive_Instance),
        Usage               = .DYNAMIC,
        BindFlags           = { .SHADER_RESOURCE },
        CPUAccessFlags      = { .WRITE },
        MiscFlags           = { .BUFFER_STRUCTURED },
        StructureByteStride = size_of(base.Primitive_Instance),
    }
    buffer: ^d3d11.IBuffer
    if !rhi_check(rhi, rhi.device->CreateBuffer(&buffer_desc, nil, &buffer)) do return false

    view_desc := d3d11.SHADER_RESOURCE_VIEW_DESC{
        Format        = .UNKNOWN, // Required for structured buffers
        ViewDimension = .BUFFER,
        Buffer        = { FirstElement = 0, NumElements = room },
    }
    view: ^d3d11.IShaderResourceView
    if !rhi_check(rhi, rhi.device->CreateShaderResourceView(buffer, &view_desc, &view)) {
        buffer->Release()
        return false
    }

    if rhi.primitives_shader_view != nil do rhi.primitives_shader_view->Release()
    if rhi.primitives_buffer != nil      do rhi.primitives_buffer->Release()
    rhi.primitives_buffer      = buffer
    rhi.primitives_shader_view = view
    rhi.primitives_room        = room
    return true
}

@(private = "file")
rhi_render_to_rtv :: proc(
    rhi:          ^RHI_State,
    rtv:          ^d3d11.IRenderTargetView,
    prims_wanted: []base.Primitive_Instance,
    width_px:     i32,
    height_px:    i32,
    record_timer: bool = true,
) {
    assert(rhi != nil && rhi.device_context != nil && rtv != nil)
    assert(width_px > 0 && height_px > 0)

    slot_idx: u32
    slot:     ^RHI_D3D11_Timer_Slot
    use_timer := false
    if record_timer {
        rhi_poll_timers(rhi)
        slot_idx  = rhi.timer_write_idx
        slot      = &rhi.timer_slots[slot_idx]
        use_timer = !slot.in_flight && slot.disjoint != nil
        if use_timer {
            rhi.device_context->Begin(slot.disjoint)
            rhi.device_context->End(slot.start)
        }
    }

    // A texture drawn to must not be bound for reading.
    null_srv: ^d3d11.IShaderResourceView = nil
    rhi.device_context->PSSetShaderResources(2, 1, &null_srv)

    rtv_target := rtv
    rhi.device_context->OMSetRenderTargets(1, &rtv_target, nil)
    rhi.device_context->ClearRenderTargetView(rtv, &rhi.clear_color)

    mapped: d3d11.MAPPED_SUBRESOURCE
    {
        hr := rhi.device_context->Map(rhi.frame_cbuffer, 0, .WRITE_DISCARD, {}, &mapped)
        if !rhi_check(rhi, hr) {
            assert(rhi.device_lost, "Map frame constants failed")
            return
        }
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

    if record_timer {
        rhi.frame_draw_count     = 0
        rhi.frame_instance_count = 0
        rhi.frame_scene_copies   = 0
    }
    prims := prims_wanted
    if u32(len(prims)) > rhi.primitives_room {
        // No memory: draw what fits.
        if !rhi_prims_set_room(rhi, rhi_prims_room(u32(len(prims)), rhi.primitives_capacity)) do prims = prims[:rhi.primitives_room]
    }
    if len(prims) > 0 {
        {
            hr := rhi.device_context->Map(rhi.primitives_buffer, 0, .WRITE_DISCARD, {}, &mapped)
            if !rhi_check(rhi, hr) {
                assert(rhi.device_lost, "Map primitives failed")
                return
            }
            defer rhi.device_context->Unmap(rhi.primitives_buffer, 0)

            mem.copy(mapped.pData, raw_data(prims), len(prims) * size_of(base.Primitive_Instance))
        }

        rhi.device_context->IASetInputLayout(nil)
        rhi.device_context->IASetPrimitiveTopology(.TRIANGLESTRIP)
        rhi.device_context->VSSetShader(rhi.prim_vertex_shader, nil, 0)
        rhi.device_context->VSSetConstantBuffers(0, 1, &rhi.frame_cbuffer)
        rhi.device_context->VSSetShaderResources(0, 1, &rhi.primitives_shader_view)
        rhi.device_context->PSSetShader(rhi.prim_pixel_shader, nil, 0)
        ps_srvs := [2]^d3d11.IShaderResourceView{ rhi.primitives_shader_view, rhi.glyph_atlas_shader_view }
        rhi.device_context->PSSetShaderResources(0, 2, &ps_srvs[0])
        samplers := [2]^d3d11.ISamplerState{ rhi.glyph_sampler, rhi.linear_sampler }
        rhi.device_context->PSSetSamplers(0, 2, &samplers[0])
        rhi.device_context->PSSetConstantBuffers(0, 1, &rhi.frame_cbuffer)
        rhi.device_context->RSSetState(rhi.rasterizer_state)
        rhi.device_context->RSSetViewports(1, &viewport)
        rhi.device_context->RSSetScissorRects(1, &scissor)
        rhi.device_context->OMSetBlendState(rhi.blend_state, nil, 0xFFFFFFFF)

        // One draw per run of primitives with the same texture.
        // NOTE(garbu): SV_InstanceID always starts at 0 in D3D11, so the offset goes through Frame_Constants.
        rhi_flush_batch :: proc(
            rhi:         ^RHI_State,
            width_px:    i32,
            height_px:   i32,
            batch_start: u32,
            batch_count: u32,
        ) {
            if batch_count == 0 do return
            if batch_start > 0 {
                batch_mapped: d3d11.MAPPED_SUBRESOURCE
                hr := rhi.device_context->Map(rhi.frame_cbuffer, 0, .WRITE_DISCARD, {}, &batch_mapped)
                if !rhi_check(rhi, hr) {
                    assert(rhi.device_lost, "Map batch constants failed")
                    return
                }
                defer rhi.device_context->Unmap(rhi.frame_cbuffer, 0)

                frame_constants := Frame_Constants{
                    viewport_size_px = { f32(width_px), f32(height_px) },
                    text_gamma       = rhi.text_gamma,
                    instance_offset  = batch_start,
                }
                mem.copy(batch_mapped.pData, &frame_constants, size_of(frame_constants))
            }
            rhi.device_context->DrawInstanced(4, batch_count, 0, 0)
        }

        batch_start := u32(0)
        bound_slot  := u16(0)
        prim_count  := u32(len(prims))
        draw_calls  := u32(0)
        scene_plan: Scene_Copy_Plan

        for prim_idx in u32(0) ..< prim_count {
            if prims[prim_idx].kind != .Image do continue
            want_slot := prims[prim_idx].tex_slot

            copy_px:     [4]f32
            copy_needed: bool
            if want_slot == RHI_TEXTURE_SLOT_SCENE {
                assert(record_timer, "glass over the scene works in the window pass, not in rhi_submit_to_texture")
                copy_px, copy_needed = scene_copy_before_glass(&scene_plan, prims, prim_idx, { f32(width_px), f32(height_px) })
            }
            if want_slot == 0 || (want_slot == bound_slot && !copy_needed) do continue

            // The copy needs everything drawn before it.
            if (bound_slot != 0 || copy_needed) && prim_idx > batch_start {
                rhi_flush_batch(rhi, width_px, height_px, batch_start, prim_idx - batch_start)
                draw_calls += 1
                batch_start = prim_idx
            }

            if copy_needed do rhi_copy_scene(rhi, rtv, copy_px, width_px, height_px)

            bound_slot = want_slot
            tex_srv: ^d3d11.IShaderResourceView = nil
            if want_slot == RHI_TEXTURE_SLOT_SCENE {
                tex_srv = rhi.scene_srv
            } else if int(want_slot) > 0 && int(want_slot) < RHI_TEXTURE_CAPACITY && rhi.textures[want_slot].in_use {
                tex_srv = rhi.textures[want_slot].srv
            }
            rhi.device_context->PSSetShaderResources(2, 1, &tex_srv)
        }

        if prim_count > batch_start {
            rhi_flush_batch(rhi, width_px, height_px, batch_start, prim_count - batch_start)
            draw_calls += 1
        }
        if record_timer {
            rhi.frame_draw_count     = draw_calls
            rhi.frame_instance_count = prim_count
            rhi.frame_scene_copies   = scene_plan.copy_count
        }
    }

    if use_timer {
        rhi.device_context->End(slot.end)
        rhi.device_context->End(slot.disjoint)
        slot.in_flight           = true
        rhi.timer_last_submitted = slot_idx
        rhi.timer_write_idx      = (slot_idx + 1) % RHI_GPU_TIMER_SLOTS
    }
}

rhi_submit_frame :: proc(rhi: ^RHI_State, prims: []base.Primitive_Instance, width_px, height_px: i32) {
    if rhi.device_lost do return
    rhi_render_to_rtv(rhi, rhi.swapchain_rtv, prims, width_px, height_px)
}

rhi_submit_offscreen :: proc(rhi: ^RHI_State, prims: []base.Primitive_Instance, width_px, height_px: i32) {
    rhi_ensure_offscreen(rhi, width_px, height_px)
    rhi_render_to_rtv(rhi, rhi.offscreen_rtv, prims, width_px, height_px)
}

// Renders into a texture made with `render_target`, to show with kit_image.
rhi_submit_to_texture :: proc(
    rhi:        ^RHI_State,
    handle:     RHI_Texture_Handle,
    prims:      []base.Primitive_Instance,
    clear_rgba: [4]f32,
) {
    if rhi.device_lost do return
    slot_idx, valid := rhi_texture_slot(rhi, handle)
    if !valid do return
    entry := &rhi.textures[slot_idx]
    assert(entry.rtv != nil, "rhi_submit_to_texture requires RHI_Texture_Desc.render_target = true")

    saved_clear := rhi.clear_color
    rhi.clear_color = clear_rgba
    defer rhi.clear_color = saved_clear

    rhi_render_to_rtv(rhi, entry.rtv, prims, i32(entry.width_px), i32(entry.height_px), record_timer = false)
    rhi.device_context->OMSetRenderTargets(0, nil, nil)
}

// Renders offscreen and writes a PNG.
@(require_results)
rhi_capture_png :: proc(
    rhi:       ^RHI_State,
    prims:     []base.Primitive_Instance,
    width_px:  i32,
    height_px: i32,
    out_path:  string,
) -> bool {
    rhi_submit_offscreen(rhi, prims, width_px, height_px)

    staging_desc := d3d11.TEXTURE2D_DESC{
        Width          = u32(width_px),
        Height         = u32(height_px),
        MipLevels      = 1,
        ArraySize      = 1,
        Format         = .R8G8B8A8_UNORM,
        SampleDesc     = { Count = 1 },
        Usage          = .STAGING,
        CPUAccessFlags = { .READ },
    }
    staging: ^d3d11.ITexture2D
    if rhi.device->CreateTexture2D(&staging_desc, nil, &staging) < 0 || staging == nil {
        return false
    }
    defer staging->Release()

    rhi.device_context->CopyResource(staging, rhi.offscreen_tex)

    mapped: d3d11.MAPPED_SUBRESOURCE
    if rhi.device_context->Map(staging, 0, .READ, {}, &mapped) < 0 {
        return false
    }
    defer rhi.device_context->Unmap(staging, 0)

    row_bytes   := int(width_px) * 4
    total_bytes := row_bytes * int(height_px)
    pixels      := make([dynamic]byte, total_bytes)
    defer delete(pixels)

    src_base := cast([^]u8)mapped.pData
    for row_idx in 0 ..< int(height_px) {
        src_row := src_base[row_idx * int(mapped.RowPitch):]
        dst_row := pixels[row_idx * row_bytes : (row_idx + 1) * row_bytes]
        copy(dst_row, src_row[:row_bytes])
    }

    img := image.Image{
        width    = int(width_px),
        height   = int(height_px),
        channels = 4,
        depth    = 8,
        pixels   = pixels,
    }
    return png.save_to_file(out_path, &img) == nil
}

@(require_results)
rhi_present :: proc(rhi: ^RHI_State, sync_interval: u32) -> RHI_Present_Result {
    assert(rhi != nil && rhi.dxgi_swapchain != nil)
    if rhi.device_lost do return .Device_Lost
    hr := rhi.dxgi_swapchain->Present(sync_interval, {})
    if hr == dxgi.STATUS_OCCLUDED do return .Occluded
    if !rhi_check(rhi, hr) {
        assert(rhi.device_lost, "Present failed")
        return .Device_Lost
    }
    return .Ok
}

// Texture lifecycle

@(require_results)
rhi_texture_create :: proc(rhi: ^RHI_State, desc: RHI_Texture_Desc) -> (handle: RHI_Texture_Handle, ok: bool) {
    assert(rhi != nil && rhi.device != nil)
    if desc.width_px == 0 || desc.height_px == 0 do return RHI_TEXTURE_NIL, false

    free_slot := u16(0)
    for slot_idx in 1 ..< RHI_TEXTURE_CAPACITY {
        if !rhi.textures[slot_idx].in_use {
            free_slot = u16(slot_idx)
            break
        }
    }
    if free_slot == 0 do return RHI_TEXTURE_NIL, false

    bind_flags := d3d11.BIND_FLAGS{ .SHADER_RESOURCE }
    if desc.render_target {
        bind_flags += { .RENDER_TARGET }
    }
    tex_desc := d3d11.TEXTURE2D_DESC{
        Width      = desc.width_px,
        Height     = desc.height_px,
        MipLevels  = 1,
        ArraySize  = 1,
        Format     = .R8G8B8A8_UNORM,
        SampleDesc = { Count = 1 },
        Usage      = .DEFAULT,
        BindFlags  = bind_flags,
    }

    init_data: d3d11.SUBRESOURCE_DATA
    init_ptr: ^d3d11.SUBRESOURCE_DATA = nil
    expected_bytes := int(desc.width_px) * int(desc.height_px) * 4
    if len(desc.initial_rgba8) > 0 {
        assert(len(desc.initial_rgba8) >= expected_bytes)
        init_data = d3d11.SUBRESOURCE_DATA{
            pSysMem     = raw_data(desc.initial_rgba8),
            SysMemPitch = desc.width_px * 4,
        }
        init_ptr = &init_data
    }

    tex: ^d3d11.ITexture2D
    if rhi.device->CreateTexture2D(&tex_desc, init_ptr, &tex) < 0 || tex == nil {
        return RHI_TEXTURE_NIL, false
    }
    defer if !ok && tex != nil do tex->Release()

    srv: ^d3d11.IShaderResourceView
    if rhi.device->CreateShaderResourceView(tex, nil, &srv) < 0 || srv == nil {
        return RHI_TEXTURE_NIL, false
    }
    defer if !ok && srv != nil do srv->Release()

    rtv: ^d3d11.IRenderTargetView
    if desc.render_target {
        if rhi.device->CreateRenderTargetView(tex, nil, &rtv) < 0 || rtv == nil {
            return RHI_TEXTURE_NIL, false
        }
    }

    entry := &rhi.textures[free_slot]
    next_gen := entry.generation + 1
    if next_gen == 0 do next_gen = 1 // Or slot 0 could make RHI_TEXTURE_NIL
    entry^ = RHI_D3D11_Texture_Slot{
        texture    = tex,
        srv        = srv,
        rtv        = rtv,
        width_px   = desc.width_px,
        height_px  = desc.height_px,
        generation = next_gen,
        filter     = desc.filter,
        in_use     = true,
    }
    ok = true
    return rhi_texture_handle_make(free_slot, next_gen), true
}

rhi_texture_update :: proc(rhi: ^RHI_State, handle: RHI_Texture_Handle, rgba8_pixels: []u8) {
    slot_idx, valid := rhi_texture_slot(rhi, handle)
    if !valid do return
    entry := &rhi.textures[slot_idx]
    assert(len(rgba8_pixels) >= int(entry.width_px) * int(entry.height_px) * 4)
    rhi.device_context->UpdateSubresource(entry.texture, 0, nil, raw_data(rgba8_pixels), entry.width_px * 4, 0)
}

rhi_texture_destroy :: proc(rhi: ^RHI_State, handle: RHI_Texture_Handle) {
    slot_idx, valid := rhi_texture_slot(rhi, handle)
    if !valid do return
    entry := &rhi.textures[slot_idx]
    if entry.rtv != nil     do entry.rtv->Release()
    if entry.srv != nil     do entry.srv->Release()
    if entry.texture != nil do entry.texture->Release()
    saved_gen := entry.generation
    entry^ = RHI_D3D11_Texture_Slot{ generation = saved_gen } // Keeps old handles invalid
}

@(require_results)
rhi_texture_slot :: proc(rhi: ^RHI_State, handle: RHI_Texture_Handle) -> (slot: u16, valid: bool) {
    if rhi == nil || handle == RHI_TEXTURE_NIL do return 0, false
    slot_idx, gen := rhi_texture_handle_parts(handle)
    if int(slot_idx) <= 0 || int(slot_idx) >= RHI_TEXTURE_CAPACITY do return 0, false
    entry := &rhi.textures[slot_idx]
    if !entry.in_use || entry.generation != gen do return 0, false
    return slot_idx, true
}

@(require_results)
rhi_texture_info :: proc(rhi: ^RHI_State, handle: RHI_Texture_Handle) -> (width_px, height_px: u32, filter: RHI_Texture_Filter, valid: bool) {
    slot_idx, ok := rhi_texture_slot(rhi, handle)
    if !ok do return 0, 0, .Linear, false
    entry := &rhi.textures[slot_idx]
    return entry.width_px, entry.height_px, entry.filter, true
}

// The flags an Image needs to show this texture right.
@(require_results)
rhi_texture_prim_flags :: proc(rhi: ^RHI_State, handle: RHI_Texture_Handle) -> (flags: base.Primitive_Flags) {
    slot_idx, ok := rhi_texture_slot(rhi, handle)
    if !ok do return {}
    if rhi.textures[slot_idx].filter == .Nearest do flags += { .Nearest }
    if rhi.textures[slot_idx].rtv != nil         do flags += { .Premultiplied }
    return flags
}

@(require_results)
rhi_texture_live_count :: proc(rhi: ^RHI_State) -> u32 {
    if rhi == nil do return 0
    count := u32(0)
    for slot_idx in 1 ..< RHI_TEXTURE_CAPACITY {
        if rhi.textures[slot_idx].in_use do count += 1
    }
    return count
}
