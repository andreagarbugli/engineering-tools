#+build windows
package gfx

import "core:fmt"
import "core:math"
import "core:mem"
import w32 "core:sys/windows"
import "core:time"
import "vendor:directx/d3d11"
import "vendor:directx/dxgi"
import "../base"
import "../platform"

// =================================================================================================
// D3D11 Backend
// =================================================================================================

when GFX_BACKEND == "d3d11" {

@(private = "file")
PRIM_VS_BYTECODE          :: #load("../../build/prim_vs.cso")
@(private = "file")
PRIM_PS_BYTECODE          :: #load("../../build/prim_ps.cso")
@(private = "file")
PRIM_GLASS_PS_BYTECODE    :: #load("../../build/prim_glass_ps.cso")
@(private = "file")
PRIM_FS_VS_BYTECODE       :: #load("../../build/prim_fs_vs.cso")
@(private = "file")
PRIM_KAWASE_DOWN_BYTECODE :: #load("../../build/prim_kawase_down_ps.cso")
@(private = "file")
PRIM_KAWASE_UP_BYTECODE   :: #load("../../build/prim_kawase_up_ps.cso")
GPU_TIMER_SLOTS           :: 3
RELEASE_WAIT_MS           :: 20
SCENE_TEX_BUCKET_PX       :: i32(256)
LAYER_POOL_CAPACITY       :: 8
LAYER_TEX_BUCKET_PX       :: i32(256)
LAYER_SLOT_BASE           :: u16(TEXTURE_CAPACITY) // Reserved internal slots [256..263] for pooled offscreen layers
#assert(int(LAYER_SLOT_BASE) + LAYER_POOL_CAPACITY < int(TEXTURE_SLOT_SCENE))

@(private = "file")
Frame_Constants :: struct {
    viewport_size_px:   [2]f32,
    text_gamma:         f32,
    instance_offset:    u32,
    scene_size_px:      [2]f32,
    viewport_origin_px: [2]f32,
}
#assert(size_of(Frame_Constants) % 16 == 0)

@(private = "file")
D3D11_Timer_Slot :: struct {
    disjoint:  ^d3d11.IQuery,
    start:     ^d3d11.IQuery,
    end:       ^d3d11.IQuery,
    in_flight: bool,
}

@(private = "file")
D3D11_Layer_Target :: struct {
    texture:   ^d3d11.ITexture2D,
    srv:       ^d3d11.IShaderResourceView,
    rtv:       ^d3d11.IRenderTargetView,
    width_px:  i32,
    height_px: i32,
    in_use:    bool,
}

@(private = "file")
D3D11_Texture_Slot :: struct {
    texture:    ^d3d11.ITexture2D,
    srv:        ^d3d11.IShaderResourceView,
    rtv:        ^d3d11.IRenderTargetView, // Only for desc.render_target
    width_px:   u32,
    height_px:  u32,
    generation: u16,
    filter:     Texture_Filter,
    in_use:     bool,
}

_State :: struct {
    native_window:           platform.Native_Window, // For recreate()
    dxgi_factory:            ^dxgi.IFactory2,
    dxgi_adapter:            ^dxgi.IAdapter,
    driver_version:          dxgi.LARGE_INTEGER, // 0 until info() asks
    device:                  ^d3d11.IDevice,
    device_context:          ^d3d11.IDeviceContext,
    dxgi_swapchain:          ^dxgi.ISwapChain1,
    swapchain_rtv:           ^d3d11.IRenderTargetView,
    swapchain_flags:         dxgi.SWAP_CHAIN,
    frame_latency_waitable:  w32.HANDLE,
    frame_wait_pending:      bool,

    prim_vertex_shader:      ^d3d11.IVertexShader,
    prim_pixel_shader:       ^d3d11.IPixelShader,
    prim_glass_pixel_shader: ^d3d11.IPixelShader,
    fs_vertex_shader:        ^d3d11.IVertexShader,
    kawase_down_ps:          ^d3d11.IPixelShader,
    kawase_up_ps:            ^d3d11.IPixelShader,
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
    timer_slots:             [GPU_TIMER_SLOTS]D3D11_Timer_Slot,
    timer_write_idx:         u32,
    timer_last_submitted:    u32,

    // Offscreen target of --shot and --bench
    offscreen_tex:           ^d3d11.ITexture2D,
    offscreen_rtv:           ^d3d11.IRenderTargetView,
    offscreen_w_px:          i32,
    offscreen_h_px:          i32,

    // Made by the first frame with glass (plus half-res Dual Kawase ping-pong targets)
    scene_tex:               ^d3d11.ITexture2D,
    scene_srv:               ^d3d11.IShaderResourceView,
    scene_w_px:              i32,
    scene_h_px:              i32,
    blur_tex:                [2]^d3d11.ITexture2D,
    blur_srv:                [2]^d3d11.IShaderResourceView,
    blur_rtv:                [2]^d3d11.IRenderTargetView,
    blur_w_px:               i32,
    blur_h_px:               i32,

    textures:                [TEXTURE_CAPACITY]D3D11_Texture_Slot,
    layer_pool:              [LAYER_POOL_CAPACITY]D3D11_Layer_Target,
    linear_sampler:          ^d3d11.ISamplerState,
}

// =================================================================================================
// Targets & GPU Timestamp Helpers
// =================================================================================================

// A lost device (driver update, GPU switch) is not a bug: recreate() handles it. Other failures assert.
@(private = "file", require_results)
check :: proc(rhi: ^State, hr: dxgi.HRESULT) -> bool {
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
swapchain_create_rtv :: proc(rhi: ^State) {
    back_buffer: ^d3d11.ITexture2D
    hr := rhi.dxgi_swapchain->GetBuffer(0, d3d11.ITexture2D_UUID, cast(^rawptr)&back_buffer)
    if !check(rhi, hr) {
        assert(rhi.device_lost, "swapchain GetBuffer failed")
        return
    }
    defer back_buffer->Release()

    hr = rhi.device->CreateRenderTargetView(back_buffer, nil, &rhi.swapchain_rtv)
    assert(check(rhi, hr) || rhi.device_lost, "CreateRenderTargetView failed")
}

@(private = "file")
ensure_offscreen :: proc(rhi: ^State, width_px, height_px: i32) {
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
    if hr >= 0 do hr = rhi.device->CreateRenderTargetView(rhi.offscreen_tex, nil, &rhi.offscreen_rtv)
    if !check(rhi, hr) {
        if rhi.offscreen_rtv != nil do rhi.offscreen_rtv->Release()
        if rhi.offscreen_tex != nil do rhi.offscreen_tex->Release()
        rhi.offscreen_rtv, rhi.offscreen_tex = nil, nil
        assert(rhi.device_lost, "offscreen render target creation failed")
        return
    }

    rhi.offscreen_w_px = width_px
    rhi.offscreen_h_px = height_px
}

@(private = "file")
release_scene_copy :: proc(rhi: ^State) {
    for i in 0 ..< 2 {
        if rhi.blur_rtv[i] != nil do rhi.blur_rtv[i]->Release()
        if rhi.blur_srv[i] != nil do rhi.blur_srv[i]->Release()
        if rhi.blur_tex[i] != nil do rhi.blur_tex[i]->Release()
        rhi.blur_rtv[i], rhi.blur_srv[i], rhi.blur_tex[i] = nil, nil, nil
    }
    rhi.blur_w_px, rhi.blur_h_px = 0, 0
    if rhi.scene_srv != nil do rhi.scene_srv->Release()
    if rhi.scene_tex != nil do rhi.scene_tex->Release()
    rhi.scene_srv, rhi.scene_tex   = nil, nil
    rhi.scene_w_px, rhi.scene_h_px = 0, 0
}

@(private = "file")
release_layer_pool :: proc(rhi: ^State) {
    for &slot in rhi.layer_pool {
        if slot.rtv != nil     do slot.rtv->Release()
        if slot.srv != nil     do slot.srv->Release()
        if slot.texture != nil do slot.texture->Release()
        slot = {}
    }
}

@(private = "file", require_results)
acquire_layer_target :: proc(rhi: ^State, min_w_px, min_h_px: i32) -> (pool_idx: int, ok: bool) {
    want_w := max(((min_w_px + LAYER_TEX_BUCKET_PX - 1) / LAYER_TEX_BUCKET_PX) * LAYER_TEX_BUCKET_PX, LAYER_TEX_BUCKET_PX)
    want_h := max(((min_h_px + LAYER_TEX_BUCKET_PX - 1) / LAYER_TEX_BUCKET_PX) * LAYER_TEX_BUCKET_PX, LAYER_TEX_BUCKET_PX)

    // Prefer an existing free target that already fits to avoid GPU reallocation.
    best_idx := -1
    for &slot, idx in rhi.layer_pool {
        if slot.in_use do continue
        if slot.texture != nil && slot.width_px >= min_w_px && slot.height_px >= min_h_px {
            slot.in_use = true
            return idx, true
        }
        if best_idx < 0 do best_idx = idx
    }
    if best_idx < 0 do return -1, false

    slot := &rhi.layer_pool[best_idx]
    if slot.rtv != nil     do slot.rtv->Release()
    if slot.srv != nil     do slot.srv->Release()
    if slot.texture != nil do slot.texture->Release()
    slot^ = {}

    tex_desc := d3d11.TEXTURE2D_DESC{
        Width      = u32(want_w),
        Height     = u32(want_h),
        MipLevels  = 1,
        ArraySize  = 1,
        Format     = .R8G8B8A8_UNORM,
        SampleDesc = { Count = 1 },
        Usage      = .DEFAULT,
        BindFlags  = { .SHADER_RESOURCE, .RENDER_TARGET },
    }
    hr := rhi.device->CreateTexture2D(&tex_desc, nil, &slot.texture)
    if hr >= 0 do hr = rhi.device->CreateShaderResourceView(slot.texture, nil, &slot.srv)
    if hr >= 0 do hr = rhi.device->CreateRenderTargetView(slot.texture, nil, &slot.rtv)
    if !check(rhi, hr) {
        if slot.rtv != nil     do slot.rtv->Release()
        if slot.srv != nil     do slot.srv->Release()
        if slot.texture != nil do slot.texture->Release()
        slot^ = {}
        return -1, false
    }
    slot.width_px  = want_w
    slot.height_px = want_h
    slot.in_use    = true
    return best_idx, true
}

// Runs 2-pass half-res Dual Kawase blur on `scene_tex` over `region_px`, leaving blurred output in `blur_srv[1]`.
@(private = "file")
kawase_blur_scene :: proc(
    rhi:            ^State,
    caller_rtv:     ^d3d11.IRenderTargetView,
    x0, y0, x1, y1: i32,
    width_px:       i32,
    height_px:      i32,
    blur_radius_px: f32,
) {
    want_w := max(rhi.scene_w_px / 2, 1)
    want_h := max(rhi.scene_h_px / 2, 1)
    if rhi.blur_tex[0] == nil || rhi.blur_w_px != want_w || rhi.blur_h_px != want_h {
        for i in 0 ..< 2 {
            if rhi.blur_rtv[i] != nil do rhi.blur_rtv[i]->Release()
            if rhi.blur_srv[i] != nil do rhi.blur_srv[i]->Release()
            if rhi.blur_tex[i] != nil do rhi.blur_tex[i]->Release()
            rhi.blur_rtv[i], rhi.blur_srv[i], rhi.blur_tex[i] = nil, nil, nil

            tex_desc := d3d11.TEXTURE2D_DESC{
                Width      = u32(want_w),
                Height     = u32(want_h),
                MipLevels  = 1,
                ArraySize  = 1,
                Format     = .R8G8B8A8_UNORM,
                SampleDesc = { Count = 1 },
                Usage      = .DEFAULT,
                BindFlags  = { .SHADER_RESOURCE, .RENDER_TARGET },
            }
            hr := rhi.device->CreateTexture2D(&tex_desc, nil, &rhi.blur_tex[i])
            if hr >= 0 do hr = rhi.device->CreateShaderResourceView(rhi.blur_tex[i], nil, &rhi.blur_srv[i])
            if hr >= 0 do hr = rhi.device->CreateRenderTargetView(rhi.blur_tex[i], nil, &rhi.blur_rtv[i])
            if !check(rhi, hr) {
                assert(rhi.device_lost, "kawase blur target creation failed")
                return
            }
        }
        rhi.blur_w_px = want_w
        rhi.blur_h_px = want_h
    }

    // Unbind t2/t3 before writing to blur_rtv[0..1].
    null_srvs := [2]^d3d11.IShaderResourceView{ nil, nil }
    rhi.device_context->PSSetShaderResources(2, 2, &null_srvs[0])

    kawase_offset := max(blur_radius_px * 0.25, 1.0)
    uv_max_scene  := [2]f32{ (f32(width_px) - 0.5) / f32(rhi.scene_w_px), (f32(height_px) - 0.5) / f32(rhi.scene_h_px) }

    blur_vp := d3d11.VIEWPORT{
        TopLeftX = 0, TopLeftY = 0,
        Width = f32(want_w), Height = f32(want_h),
        MinDepth = 0, MaxDepth = 1,
    }
    pad_half_up   := i32(math.ceil(blur_radius_px * 0.5)) + 4
    pad_half_down := pad_half_up + i32(math.ceil(kawase_offset)) + 2
    blur_scissor_down := d3d11.RECT{
        left   = clamp(x0 / 2 - pad_half_down, 0, want_w),
        top    = clamp(y0 / 2 - pad_half_down, 0, want_h),
        right  = clamp((x1 + 1) / 2 + pad_half_down, 0, want_w),
        bottom = clamp((y1 + 1) / 2 + pad_half_down, 0, want_h),
    }
    blur_scissor_up := d3d11.RECT{
        left   = clamp(x0 / 2 - pad_half_up, 0, want_w),
        top    = clamp(y0 / 2 - pad_half_up, 0, want_h),
        right  = clamp((x1 + 1) / 2 + pad_half_up, 0, want_w),
        bottom = clamp((y1 + 1) / 2 + pad_half_up, 0, want_h),
    }

    rhi.device_context->OMSetBlendState(nil, nil, 0xFFFFFFFF)
    rhi.device_context->IASetPrimitiveTopology(.TRIANGLELIST)
    rhi.device_context->VSSetShader(rhi.fs_vertex_shader, nil, 0)
    rhi.device_context->RSSetViewports(1, &blur_vp)
    rhi.device_context->RSSetScissorRects(1, &blur_scissor_down)

    // Pass 1: Downsample scene_tex -> blur_rtv[0]
    mapped: d3d11.MAPPED_SUBRESOURCE
    if check(rhi, rhi.device_context->Map(rhi.frame_cbuffer, 0, .WRITE_DISCARD, {}, &mapped)) {
        fc := Frame_Constants{
            viewport_size_px = { f32(rhi.scene_w_px), f32(rhi.scene_h_px) },
            text_gamma       = kawase_offset,
            scene_size_px    = uv_max_scene,
        }
        mem.copy(mapped.pData, &fc, size_of(fc))
        rhi.device_context->Unmap(rhi.frame_cbuffer, 0)
    }
    rtv0 := rhi.blur_rtv[0]
    rhi.device_context->OMSetRenderTargets(1, &rtv0, nil)
    rhi.device_context->PSSetShader(rhi.kawase_down_ps, nil, 0)
    rhi.device_context->PSSetShaderResources(2, 1, &rhi.scene_srv)
    rhi.device_context->Draw(3, 0)

    // Pass 2: Upsample blur_srv[0] -> blur_rtv[1]
    rhi.device_context->PSSetShaderResources(2, 1, &null_srvs[0])
    rhi.device_context->RSSetScissorRects(1, &blur_scissor_up)
    if check(rhi, rhi.device_context->Map(rhi.frame_cbuffer, 0, .WRITE_DISCARD, {}, &mapped)) {
        fc := Frame_Constants{
            viewport_size_px = { f32(want_w), f32(want_h) },
            text_gamma       = kawase_offset,
            scene_size_px    = uv_max_scene,
        }
        mem.copy(mapped.pData, &fc, size_of(fc))
        rhi.device_context->Unmap(rhi.frame_cbuffer, 0)
    }
    rtv1 := rhi.blur_rtv[1]
    rhi.device_context->OMSetRenderTargets(1, &rtv1, nil)
    rhi.device_context->PSSetShader(rhi.kawase_up_ps, nil, 0)
    rhi.device_context->PSSetShaderResources(2, 1, &rhi.blur_srv[0])
    rhi.device_context->Draw(3, 0)

    // Restore primitive pipeline state and bind blur_srv[1] to t3.
    rhi.device_context->PSSetShaderResources(2, 1, &null_srvs[0])
    main_rtv := caller_rtv
    rhi.device_context->OMSetRenderTargets(1, &main_rtv, nil)
    main_vp := d3d11.VIEWPORT{
        TopLeftX = 0, TopLeftY = 0,
        Width = f32(width_px), Height = f32(height_px),
        MinDepth = 0, MaxDepth = 1,
    }
    main_scissor := d3d11.RECT{ 0, 0, width_px, height_px }
    rhi.device_context->RSSetViewports(1, &main_vp)
    rhi.device_context->RSSetScissorRects(1, &main_scissor)
    rhi.device_context->OMSetBlendState(rhi.blend_state, nil, 0xFFFFFFFF)
    rhi.device_context->IASetPrimitiveTopology(.TRIANGLESTRIP)
    rhi.device_context->VSSetShader(rhi.prim_vertex_shader, nil, 0)
    rhi.device_context->PSSetShaderResources(3, 1, &rhi.blur_srv[1])
}

// Copies `region_px` of `rtv` into the scene copy, and runs Dual Kawase blur when `blur_radius_px > 0.25`.
@(private = "file")
copy_scene :: proc(
    rhi:            ^State,
    rtv:            ^d3d11.IRenderTargetView,
    region_px:      [4]f32,
    width_px:       i32,
    height_px:      i32,
    blur_radius_px: f32,
) {
    // Round up to 256 px buckets so live drag-resize does not reallocate on every pixel change.
    want_w_px := ((width_px  + SCENE_TEX_BUCKET_PX - 1) / SCENE_TEX_BUCKET_PX) * SCENE_TEX_BUCKET_PX
    want_h_px := ((height_px + SCENE_TEX_BUCKET_PX - 1) / SCENE_TEX_BUCKET_PX) * SCENE_TEX_BUCKET_PX
    if rhi.scene_tex == nil || rhi.scene_w_px < width_px || rhi.scene_h_px < height_px {
        release_scene_copy(rhi)

        tex_desc := d3d11.TEXTURE2D_DESC{
            Width      = u32(want_w_px),
            Height     = u32(want_h_px),
            MipLevels  = 1,
            ArraySize  = 1,
            Format     = .R8G8B8A8_UNORM, // CopySubresourceRegion does not convert
            SampleDesc = { Count = 1 },
            Usage      = .DEFAULT,
            BindFlags  = { .SHADER_RESOURCE },
        }
        hr := rhi.device->CreateTexture2D(&tex_desc, nil, &rhi.scene_tex)
        if hr >= 0 do hr = rhi.device->CreateShaderResourceView(rhi.scene_tex, nil, &rhi.scene_srv)
        if !check(rhi, hr) {
            assert(rhi.device_lost, "scene copy texture failed")
            return
        }
        rhi.scene_w_px = want_w_px
        rhi.scene_h_px = want_h_px
    }

    x0 := clamp(i32(math.floor(region_px.x)), 0, width_px)
    y0 := clamp(i32(math.floor(region_px.y)), 0, height_px)
    x1 := clamp(i32(math.ceil(region_px.z)),  0, width_px)
    y1 := clamp(i32(math.ceil(region_px.w)),  0, height_px)
    if x1 <= x0 || y1 <= y0 do return

    target: ^d3d11.IResource
    rtv->GetResource(&target)
    defer target->Release()

    box := d3d11.BOX{
        left   = u32(x0),
        top    = u32(y0),
        right  = u32(x1),
        bottom = u32(y1),
        back   = 1,
    }
    rhi.device_context->CopySubresourceRegion(rhi.scene_tex, 0, box.left, box.top, 0, target, 0, &box)

    if blur_radius_px > 0.25 {
        kawase_blur_scene(rhi, rtv, x0, y0, x1, y1, width_px, height_px, blur_radius_px)
    }
}

@(private = "file")
try_read_timer_slot :: proc(rhi: ^State, slot: ^D3D11_Timer_Slot, flags: d3d11.ASYNC_GETDATA_FLAGS) -> (ms: f32, ready: bool, valid: bool) {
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
poll_timers :: proc(rhi: ^State) {
    for &slot in rhi.timer_slots {
        ms, ready, valid := try_read_timer_slot(rhi, &slot, { .DONOTFLUSH })
        if ready && valid {
            rhi.gpu_last_ms = ms
        }
    }
}

// Waits for the last frame's GPU time (--bench).
@(require_results)
gpu_wait_last_ms :: proc(rhi: ^State) -> (ms: f32, ok: bool) {
    assert(rhi != nil && rhi.device_context != nil)
    slot := &rhi.timer_slots[rhi.timer_last_submitted]
    if !slot.in_flight do return rhi.gpu_last_ms, false

    rhi.device_context->Flush()
    MAX_SPINS :: 1_000_000
    for _ in 0 ..< MAX_SPINS {
        elapsed_ms, ready, valid := try_read_timer_slot(rhi, slot, {})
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
init :: proc(
    rhi:                 ^State,
    native_window:       platform.Native_Window,
    primitives_capacity: u32,
    no_driver_threads:   bool = false,
) -> (ok: bool) {
    assert(rhi != nil)
    assert(native_window.hwnd != nil)
    assert(primitives_capacity > 0)

    rhi^ = State{
        native_window       = native_window,
        clear_color         = { 0x0e / 255.0, 0x0e / 255.0, 0x10 / 255.0, 1.0 },
        text_gamma          = 0.78,
        primitives_capacity = primitives_capacity,
        no_driver_threads   = no_driver_threads,
    }
    defer if !ok do shutdown(rhi)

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

    swapchain_flags := dxgi.SWAP_CHAIN{ .FRAME_LATENCY_WAITABLE_OBJECT }
    swapchain_desc := dxgi.SWAP_CHAIN_DESC1{
        Format      = .R8G8B8A8_UNORM, // Not sRGB: blends match the browser goldens
        SampleDesc  = { Count = 1 },
        BufferUsage = { .RENDER_TARGET_OUTPUT },
        BufferCount = 2,
        SwapEffect  = .FLIP_DISCARD,
        Scaling     = .NONE,
        Flags       = swapchain_flags,
    }
    hr = rhi.dxgi_factory->CreateSwapChainForHwnd(rhi.device, native_window.hwnd, &swapchain_desc, nil, nil, &rhi.dxgi_swapchain)
    if hr < 0 {
        // Fallback if waitable swapchain flag is unsupported by an older driver.
        swapchain_flags = {}
        swapchain_desc.Flags = {}
        hr = rhi.dxgi_factory->CreateSwapChainForHwnd(rhi.device, native_window.hwnd, &swapchain_desc, nil, nil, &rhi.dxgi_swapchain)
    }
    if hr < 0 {
        fmt.eprintfln("CreateSwapChainForHwnd failed: 0x%08x", u32(hr))
        return false
    }
    rhi.swapchain_flags = swapchain_flags
    if .FRAME_LATENCY_WAITABLE_OBJECT in swapchain_flags {
        sc2: ^dxgi.ISwapChain2
        if rhi.dxgi_swapchain->QueryInterface(dxgi.ISwapChain2_UUID, cast(^rawptr)&sc2) >= 0 && sc2 != nil {
            defer sc2->Release()
            _ = sc2->SetMaximumFrameLatency(1)
            rhi.frame_latency_waitable = sc2->GetFrameLatencyWaitableObject()
        }
    }

    rhi.dxgi_factory->MakeWindowAssociation(native_window.hwnd, { .NO_ALT_ENTER })
    swapchain_create_rtv(rhi)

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

    hr = rhi.device->CreatePixelShader(
        raw_data(PRIM_GLASS_PS_BYTECODE), len(PRIM_GLASS_PS_BYTECODE),
        nil, &rhi.prim_glass_pixel_shader,
    )
    assert(hr >= 0)

    hr = rhi.device->CreateVertexShader(
        raw_data(PRIM_FS_VS_BYTECODE), len(PRIM_FS_VS_BYTECODE),
        nil, &rhi.fs_vertex_shader,
    )
    assert(hr >= 0)

    hr = rhi.device->CreatePixelShader(
        raw_data(PRIM_KAWASE_DOWN_BYTECODE), len(PRIM_KAWASE_DOWN_BYTECODE),
        nil, &rhi.kawase_down_ps,
    )
    assert(hr >= 0)

    hr = rhi.device->CreatePixelShader(
        raw_data(PRIM_KAWASE_UP_BYTECODE), len(PRIM_KAWASE_UP_BYTECODE),
        nil, &rhi.kawase_up_ps,
    )
    assert(hr >= 0)

    if !prims_set_room(rhi, prims_room(0, primitives_capacity)) do return false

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

    if glyph_atlas_reserve(rhi, base.GLYPH_ATLAS_SIZE_START_PX) == 0 do return false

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
recreate :: proc(rhi: ^State) -> bool {
    assert(rhi != nil && rhi.native_window.hwnd != nil)
    window            := rhi.native_window
    capacity          := rhi.primitives_capacity
    no_driver_threads := rhi.no_driver_threads
    generations: [TEXTURE_CAPACITY]u16
    for &slot, slot_idx in rhi.textures do generations[slot_idx] = slot.generation

    shutdown(rhi)
    ok := init(rhi, window, capacity, no_driver_threads)
    rhi.native_window       = window
    rhi.primitives_capacity = capacity
    rhi.no_driver_threads   = no_driver_threads
    rhi.device_lost         = !ok
    for &slot, slot_idx in rhi.textures do slot.generation = generations[slot_idx]
    return ok
}

shutdown :: proc(rhi: ^State) {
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
    release_layer_pool(rhi)
    release_scene_copy(rhi)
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
    if rhi.kawase_up_ps != nil            do rhi.kawase_up_ps->Release()
    if rhi.kawase_down_ps != nil          do rhi.kawase_down_ps->Release()
    if rhi.fs_vertex_shader != nil        do rhi.fs_vertex_shader->Release()
    if rhi.prim_glass_pixel_shader != nil do rhi.prim_glass_pixel_shader->Release()
    if rhi.prim_pixel_shader != nil       do rhi.prim_pixel_shader->Release()
    if rhi.prim_vertex_shader != nil      do rhi.prim_vertex_shader->Release()
    if rhi.frame_latency_waitable != nil  do w32.CloseHandle(rhi.frame_latency_waitable)
    if rhi.swapchain_rtv != nil           do rhi.swapchain_rtv->Release()
    if rhi.dxgi_swapchain != nil          do rhi.dxgi_swapchain->Release()
    if rhi.dxgi_factory != nil            do rhi.dxgi_factory->Release()
    if rhi.dxgi_adapter != nil            do rhi.dxgi_adapter->Release()
    if rhi.device_context != nil          do rhi.device_context->Release()
    if rhi.device != nil                  do rhi.device->Release()
    rhi^ = {}
}

@(private)
backend_resize :: proc(rhi: ^State, width_px, height_px: i32) {
    assert(rhi != nil && rhi.device_context != nil && rhi.dxgi_swapchain != nil)
    assert(width_px > 0 && height_px > 0)

    rhi.device_context->OMSetRenderTargets(0, nil, nil)
    if rhi.swapchain_rtv != nil {
        rhi.swapchain_rtv->Release()
        rhi.swapchain_rtv = nil
    }

    hr := rhi.dxgi_swapchain->ResizeBuffers(0, u32(width_px), u32(height_px), .UNKNOWN, rhi.swapchain_flags)
    if !check(rhi, hr) {
        assert(rhi.device_lost, "ResizeBuffers failed")
        return
    }

    swapchain_create_rtv(rhi)
}

// Blocks for about 30 ms, so only for an app that goes to sleep. The next frame makes what it needs again.
release_unused_memory :: proc(rhi: ^State) {
    assert(rhi != nil)
    if rhi.device == nil || rhi.device_lost do return

    // What is bound stays alive.
    rhi.device_context->ClearState()

    // Also if still in use: it is as large as the window, and quick to make.
    release_layer_pool(rhi)
    release_scene_copy(rhi)
    room := prims_room(rhi.frame_instance_count, rhi.primitives_capacity)
    if room < rhi.primitives_room do _ = prims_set_room(rhi, room) // Failed: the old one still works

    // Destroyed at the next Flush, on a thread of the driver. A wait too short only frees less.
    rhi.device_context->Flush()
    time.sleep(RELEASE_WAIT_MS * time.Millisecond)

    // Without Trim the driver keeps the memory for its next buffers.
    dxgi_dev3: ^dxgi.IDevice3
    if rhi.device->QueryInterface(dxgi.IDevice3_UUID, (^rawptr)(&dxgi_dev3)) >= 0 && dxgi_dev3 != nil {
        defer dxgi_dev3->Release()
        dxgi_dev3->Trim()
    }
}

// Strings live until the end of the frame.
@(require_results)
info :: proc(rhi: ^State) -> (info: Info) {
    assert(rhi != nil)
    if rhi.device == nil do return {}

    level := u32(rhi.device->GetFeatureLevel()) // 0xb100 is 11.1
    info.backend     = fmt.tprintf("Direct3D 11, level %d.%d", level >> 12, (level >> 8) & 0xF)
    info.prims_room  = rhi.primitives_room
    info.prims_bytes = u64(rhi.primitives_room) * size_of(base.Primitive_Instance)
    info.atlas_bytes = u64(rhi.glyph_atlas_size_px) * u64(rhi.glyph_atlas_size_px)
    info.glass_bytes = u64(rhi.scene_w_px) * u64(rhi.scene_h_px) * 4 + u64(rhi.blur_w_px) * u64(rhi.blur_h_px) * 8
    for &slot in rhi.textures {
        if slot.in_use do info.images_bytes += u64(slot.width_px) * u64(slot.height_px) * 4
    }
    for &slot in rhi.layer_pool {
        if slot.texture != nil do info.glass_bytes += u64(slot.width_px) * u64(slot.height_px) * 4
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
glyph_atlas_reserve :: proc(rhi: ^State, size_px: u16) -> (actual_px: u16) {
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
    if !check(rhi, rhi.device->CreateTexture2D(&atlas_desc, nil, &texture)) do return rhi.glyph_atlas_size_px
    view: ^d3d11.IShaderResourceView
    if !check(rhi, rhi.device->CreateShaderResourceView(texture, nil, &view)) {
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

glyph_atlas_upload_rect :: proc(
    rhi:             ^State,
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
    rhi.content_revision += 1
}

// Rewritten every frame, so there is nothing to copy.
@(private = "file", require_results)
prims_set_room :: proc(rhi: ^State, room: u32) -> bool {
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
    if !check(rhi, rhi.device->CreateBuffer(&buffer_desc, nil, &buffer)) do return false

    view_desc := d3d11.SHADER_RESOURCE_VIEW_DESC{
        Format        = .UNKNOWN, // Required for structured buffers
        ViewDimension = .BUFFER,
        Buffer        = { FirstElement = 0, NumElements = room },
    }
    view: ^d3d11.IShaderResourceView
    if !check(rhi, rhi.device->CreateShaderResourceView(buffer, &view_desc, &view)) {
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
render_to_rtv :: proc(
    rhi:                ^State,
    rtv:                ^d3d11.IRenderTargetView,
    prims_wanted:       []base.Primitive_Instance,
    width_px:           i32,
    height_px:          i32,
    record_timer:       bool   = true,
    viewport_origin_px: [2]f32 = {},
    clear_override:     Maybe([4]f32) = nil,
) {
    assert(rhi != nil && rhi.device_context != nil && rtv != nil)
    assert(width_px > 0 && height_px > 0)

    // Textures drawn to must not be bound for reading.
    null_srvs := [2]^d3d11.IShaderResourceView{ nil, nil }
    rhi.device_context->PSSetShaderResources(2, 2, &null_srvs[0])

    rtv_target := rtv
    rhi.device_context->OMSetRenderTargets(1, &rtv_target, nil)
    clear_rgba := clear_override.? or_else rhi.clear_color
    rhi.device_context->ClearRenderTargetView(rtv, &clear_rgba)

    slot_idx: u32
    slot:     ^D3D11_Timer_Slot
    use_timer := false
    if record_timer {
        poll_timers(rhi)
        slot_idx  = rhi.timer_write_idx
        slot      = &rhi.timer_slots[slot_idx]
        use_timer = !slot.in_flight && slot.disjoint != nil
        if use_timer {
            rhi.device_context->Begin(slot.disjoint)
            rhi.device_context->End(slot.start)
        }
    }

    mapped: d3d11.MAPPED_SUBRESOURCE
    {
        hr := rhi.device_context->Map(rhi.frame_cbuffer, 0, .WRITE_DISCARD, {}, &mapped)
        if !check(rhi, hr) {
            assert(rhi.device_lost, "Map frame constants failed")
            return
        }
        defer rhi.device_context->Unmap(rhi.frame_cbuffer, 0)

        scene_w := f32(rhi.scene_w_px) if rhi.scene_w_px > 0 else f32(width_px)
        scene_h := f32(rhi.scene_h_px) if rhi.scene_h_px > 0 else f32(height_px)
        frame_constants := Frame_Constants{
            viewport_size_px   = { f32(width_px), f32(height_px) },
            text_gamma         = rhi.text_gamma,
            scene_size_px      = { scene_w, scene_h },
            viewport_origin_px = viewport_origin_px,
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
        if !prims_set_room(rhi, prims_room(u32(len(prims)), rhi.primitives_capacity)) do prims = prims[:rhi.primitives_room]
    }
    if len(prims) > 0 {
        {
            hr := rhi.device_context->Map(rhi.primitives_buffer, 0, .WRITE_DISCARD, {}, &mapped)
            if !check(rhi, hr) {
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

        // One draw per run of primitives with the same texture and pixel shader.
        // NOTE(garbu): SV_InstanceID always starts at 0 in D3D11, so the offset goes through Frame_Constants.
        flush_batch :: proc(
            rhi:                ^State,
            width_px:           i32,
            height_px:          i32,
            viewport_origin_px: [2]f32,
            batch_start:        u32,
            batch_count:        u32,
            cbuffer_dirty:      bool,
        ) {
            if batch_count == 0 do return
            if batch_start > 0 || cbuffer_dirty {
                batch_mapped: d3d11.MAPPED_SUBRESOURCE
                hr := rhi.device_context->Map(rhi.frame_cbuffer, 0, .WRITE_DISCARD, {}, &batch_mapped)
                if !check(rhi, hr) {
                    assert(rhi.device_lost, "Map batch constants failed")
                    return
                }
                defer rhi.device_context->Unmap(rhi.frame_cbuffer, 0)

                scene_w := f32(rhi.scene_w_px) if rhi.scene_w_px > 0 else f32(width_px)
                scene_h := f32(rhi.scene_h_px) if rhi.scene_h_px > 0 else f32(height_px)
                frame_constants := Frame_Constants{
                    viewport_size_px   = { f32(width_px), f32(height_px) },
                    text_gamma         = rhi.text_gamma,
                    instance_offset    = batch_start,
                    scene_size_px      = { scene_w, scene_h },
                    viewport_origin_px = viewport_origin_px,
                }
                mem.copy(batch_mapped.pData, &frame_constants, size_of(frame_constants))
            }
            rhi.device_context->DrawInstanced(4, batch_count, 0, 0)
        }

        batch_start   := u32(0)
        bound_slot    := u16(0)
        bound_glass   := false
        cbuffer_dirty := false
        prim_count    := u32(len(prims))
        draw_calls    := u32(0)
        scene_plan: Scene_Copy_Plan

        for prim_idx in u32(0) ..< prim_count {
            prim := &prims[prim_idx]
            if prim.kind != .Image {
                if bound_glass {
                    if prim_idx > batch_start {
                        flush_batch(rhi, width_px, height_px, viewport_origin_px, batch_start, prim_idx - batch_start, cbuffer_dirty)
                        draw_calls   += 1
                        batch_start   = prim_idx
                        cbuffer_dirty = false
                    }
                    rhi.device_context->PSSetShader(rhi.prim_pixel_shader, nil, 0)
                    bound_glass = false
                }
                continue
            }

            want_slot  := prim.tex_slot
            want_glass := (.Glass in prim.flags) && want_slot != 0

            copy_px:     [4]f32
            copy_needed: bool
            if want_slot == TEXTURE_SLOT_SCENE {
                assert(record_timer, "glass over the scene works in the window pass, not in submit_to_texture")
                copy_px, copy_needed = scene_copy_before_glass(&scene_plan, prims, prim_idx, { f32(width_px), f32(height_px) })
            }

            slot_changed  := want_slot != 0 && want_slot != bound_slot
            glass_changed := want_glass != bound_glass
            if !slot_changed && !glass_changed && !copy_needed do continue

            // Flush everything drawn before changing texture, pixel shader, or refreshing the scene copy.
            if (bound_slot != 0 || bound_glass || copy_needed || glass_changed) && prim_idx > batch_start {
                flush_batch(rhi, width_px, height_px, viewport_origin_px, batch_start, prim_idx - batch_start, cbuffer_dirty)
                draw_calls   += 1
                batch_start   = prim_idx
                cbuffer_dirty = false
            }

            if copy_needed {
                blur_px := prim.inset_px
                for &later in prims[prim_idx:] {
                    if later.kind == .Image && (.Glass in later.flags) && later.tex_slot == TEXTURE_SLOT_SCENE {
                        blur_px = max(blur_px, later.inset_px)
                    }
                }
                copy_scene(rhi, rtv, copy_px, width_px, height_px, blur_px)
                cbuffer_dirty = true // Kawase pass rewrites frame_cbuffer and scene_w_px/h_px may have changed
                // Rebind pixel shader after Kawase pass replaced it.
                rhi.device_context->PSSetShader(rhi.prim_glass_pixel_shader if want_glass else rhi.prim_pixel_shader, nil, 0)
                bound_glass = want_glass
            } else if glass_changed {
                rhi.device_context->PSSetShader(rhi.prim_glass_pixel_shader if want_glass else rhi.prim_pixel_shader, nil, 0)
                bound_glass = want_glass
            }

            if slot_changed || copy_needed {
                bound_slot = want_slot
                tex_srv: ^d3d11.IShaderResourceView = nil
                if want_slot == TEXTURE_SLOT_SCENE {
                    tex_srv = rhi.scene_srv
                } else if want_slot >= LAYER_SLOT_BASE && int(want_slot - LAYER_SLOT_BASE) < LAYER_POOL_CAPACITY {
                    tex_srv = rhi.layer_pool[want_slot - LAYER_SLOT_BASE].srv
                } else if int(want_slot) > 0 && int(want_slot) < TEXTURE_CAPACITY && rhi.textures[want_slot].in_use {
                    tex_srv = rhi.textures[want_slot].srv
                }
                rhi.device_context->PSSetShaderResources(2, 1, &tex_srv)
            }
        }

        if prim_count > batch_start {
            flush_batch(rhi, width_px, height_px, viewport_origin_px, batch_start, prim_count - batch_start, cbuffer_dirty)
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
        rhi.timer_write_idx      = (slot_idx + 1) % GPU_TIMER_SLOTS
    }
}

@(private = "file")
submit_buffer_to_rtv :: proc(rhi: ^State, rtv: ^d3d11.IRenderTargetView, buffer: ^base.Prim_Buffer, width_px, height_px: i32) {
    assert(rhi != nil && buffer != nil)
    if buffer.layer_pass_count == 0 {
        render_to_rtv(rhi, rtv, base.prim_slice(buffer), width_px, height_px)
        return
    }

    // Passes are queued parent-before-child; render bottom-up so every child's pooled slot is ready for its parent.
    pass_pool: [base.LAYER_PASS_MAX]int
    for &p in pass_pool do p = -1
    defer for &slot in rhi.layer_pool do slot.in_use = false

    passes := base.prim_layer_passes(buffer)
    for pass_idx := len(passes) - 1; pass_idx >= 0; pass_idx -= 1 {
        pass := &passes[pass_idx]
        pw   := max(i32(math.ceil(pass.rect_px.width_px)), 1)
        ph   := max(i32(math.ceil(pass.rect_px.height_px)), 1)
        pool_idx, pool_ok := acquire_layer_target(rhi, pw, ph)
        if !pool_ok {
            // Pool exhausted: hide composite quad cleanly rather than sampling garbage.
            buffer.items[pass.composite_idx] = {}
            continue
        }
        pass_pool[pass_idx] = pool_idx
        target := &rhi.layer_pool[pool_idx]

        pass_prims := buffer.items[pass.first_prim : pass.first_prim + pass.prim_count]
        render_to_rtv(
            rhi, target.rtv, pass_prims, pw, ph,
            record_timer       = false,
            viewport_origin_px = { pass.rect_px.x_px, pass.rect_px.y_px },
            clear_override     = [4]f32{ 0, 0, 0, 0 },
        )

        // Release any child passes that were just composited into this pass.
        for child_idx in pass_idx + 1 ..< len(passes) {
            if passes[child_idx].parent_pass == i16(pass_idx) && pass_pool[child_idx] >= 0 {
                rhi.layer_pool[pass_pool[child_idx]].in_use = false
                pass_pool[child_idx] = -1
            }
        }

        // Patch parent's placeholder composite primitive with this pooled texture and group opacity/radii.
        comp := &buffer.items[pass.composite_idx]
        comp.pos_px     = { pass.rect_px.x_px, pass.rect_px.y_px }
        comp.size_px    = { f32(pw), f32(ph) }
        comp.radii_px   = pass.radii_px
        comp.clip_px    = pass.clip_px
        comp.uv_rect    = { 0, 0, f32(pw) / f32(target.width_px), f32(ph) / f32(target.height_px) }
        comp.fill_color = base.rgba8(255, 255, 255, u8(clamp(math.round(pass.opacity * 255.0), 0.0, 255.0)))
        comp.kind       = .Image
        comp.flags      = { .Premultiplied }
        comp.tex_slot   = LAYER_SLOT_BASE + u16(pool_idx)
    }

    render_to_rtv(rhi, rtv, base.prim_root_slice(buffer), width_px, height_px)
}

submit_frame :: proc(rhi: ^State, prims: []base.Primitive_Instance, width_px, height_px: i32) {
    if rhi.device_lost do return
    render_to_rtv(rhi, rhi.swapchain_rtv, prims, width_px, height_px)
}

submit_buffer :: proc(rhi: ^State, buffer: ^base.Prim_Buffer, width_px, height_px: i32) {
    if rhi.device_lost do return
    submit_buffer_to_rtv(rhi, rhi.swapchain_rtv, buffer, width_px, height_px)
}

submit_offscreen :: proc(rhi: ^State, prims: []base.Primitive_Instance, width_px, height_px: i32) {
    if rhi.device_lost do return
    ensure_offscreen(rhi, width_px, height_px)
    if rhi.offscreen_rtv == nil do return
    render_to_rtv(rhi, rhi.offscreen_rtv, prims, width_px, height_px)
}

// Renders into a texture made with `render_target`, to show with kit.image().
submit_to_texture :: proc(
    rhi:        ^State,
    handle:     Texture_Handle,
    prims:      []base.Primitive_Instance,
    clear_rgba: [4]f32,
) {
    if rhi.device_lost do return
    slot_idx, valid := texture_slot(rhi, handle)
    if !valid do return
    entry := &rhi.textures[slot_idx]
    assert(entry.rtv != nil, "submit_to_texture requires Texture_Desc.render_target = true")

    saved_clear := rhi.clear_color
    rhi.clear_color = clear_rgba
    defer rhi.clear_color = saved_clear

    render_to_rtv(rhi, entry.rtv, prims, i32(entry.width_px), i32(entry.height_px), record_timer = false)
    rhi.device_context->OMSetRenderTargets(0, nil, nil)
    rhi.content_revision += 1
}

// Renders offscreen and copies RGBA8 pixels into `out_rgba8` (len >= width_px * height_px * 4).
@(private, require_results)
readback_offscreen_rgba8 :: proc(
    rhi:       ^State,
    prims:     []base.Primitive_Instance,
    width_px:  i32,
    height_px: i32,
    out_rgba8: []u8,
) -> bool {
    row_bytes   := int(width_px) * 4
    total_bytes := row_bytes * int(height_px)
    assert(len(out_rgba8) >= total_bytes)

    submit_offscreen(rhi, prims, width_px, height_px)
    if rhi.offscreen_tex == nil do return false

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
    if !check(rhi, rhi.device->CreateTexture2D(&staging_desc, nil, &staging)) || staging == nil {
        return false
    }
    defer staging->Release()

    rhi.device_context->CopyResource(staging, rhi.offscreen_tex)

    mapped: d3d11.MAPPED_SUBRESOURCE
    if !check(rhi, rhi.device_context->Map(staging, 0, .READ, {}, &mapped)) {
        return false
    }
    defer rhi.device_context->Unmap(staging, 0)

    src_base := cast([^]u8)mapped.pData
    for row_idx in 0 ..< int(height_px) {
        src_row := src_base[row_idx * int(mapped.RowPitch):]
        dst_row := out_rgba8[row_idx * row_bytes : (row_idx + 1) * row_bytes]
        copy(dst_row, src_row[:row_bytes])
    }
    return true
}

// Sleeps until DXGI releases a swapchain back buffer so input is sampled right before VSync.
wait_for_frame :: proc(rhi: ^State) {
    if rhi == nil || rhi.device_lost || rhi.frame_latency_waitable == nil || !rhi.frame_wait_pending do return
    _ = w32.WaitForSingleObjectEx(rhi.frame_latency_waitable, 100, false)
    rhi.frame_wait_pending = false
}

@(require_results)
present :: proc(rhi: ^State, sync_interval: u32) -> Present_Result {
    assert(rhi != nil && rhi.dxgi_swapchain != nil)
    if rhi.device_lost do return .Device_Lost
    hr := rhi.dxgi_swapchain->Present(sync_interval, {})
    if hr == dxgi.STATUS_OCCLUDED do return .Occluded
    if !check(rhi, hr) {
        assert(rhi.device_lost, "Present failed")
        return .Device_Lost
    }
    if rhi.frame_latency_waitable != nil do rhi.frame_wait_pending = true
    return .Ok
}

// Texture lifecycle

@(require_results)
texture_create :: proc(rhi: ^State, desc: Texture_Desc) -> (handle: Texture_Handle, ok: bool) {
    assert(rhi != nil && rhi.device != nil)
    if desc.width_px == 0 || desc.height_px == 0 do return TEXTURE_NIL, false

    free_slot := u16(0)
    for slot_idx in 1 ..< TEXTURE_CAPACITY {
        if !rhi.textures[slot_idx].in_use {
            free_slot = u16(slot_idx)
            break
        }
    }
    if free_slot == 0 do return TEXTURE_NIL, false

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
    if !check(rhi, rhi.device->CreateTexture2D(&tex_desc, init_ptr, &tex)) || tex == nil {
        return TEXTURE_NIL, false
    }
    defer if !ok && tex != nil do tex->Release()

    srv: ^d3d11.IShaderResourceView
    if !check(rhi, rhi.device->CreateShaderResourceView(tex, nil, &srv)) || srv == nil {
        return TEXTURE_NIL, false
    }
    defer if !ok && srv != nil do srv->Release()

    rtv: ^d3d11.IRenderTargetView
    if desc.render_target {
        if !check(rhi, rhi.device->CreateRenderTargetView(tex, nil, &rtv)) || rtv == nil {
            return TEXTURE_NIL, false
        }
    }

    entry := &rhi.textures[free_slot]
    next_gen := entry.generation + 1
    if next_gen == 0 do next_gen = 1 // Or slot 0 could make TEXTURE_NIL
    entry^ = D3D11_Texture_Slot{
        texture    = tex,
        srv        = srv,
        rtv        = rtv,
        width_px   = desc.width_px,
        height_px  = desc.height_px,
        generation = next_gen,
        filter     = desc.filter,
        in_use     = true,
    }
    rhi.content_revision += 1
    ok = true
    return texture_handle_make(free_slot, next_gen), true
}

texture_update :: proc(rhi: ^State, handle: Texture_Handle, rgba8_pixels: []u8) {
    slot_idx, valid := texture_slot(rhi, handle)
    if !valid do return
    entry := &rhi.textures[slot_idx]
    assert(len(rgba8_pixels) >= int(entry.width_px) * int(entry.height_px) * 4)
    rhi.device_context->UpdateSubresource(entry.texture, 0, nil, raw_data(rgba8_pixels), entry.width_px * 4, 0)
    rhi.content_revision += 1
}

texture_destroy :: proc(rhi: ^State, handle: Texture_Handle) {
    slot_idx, valid := texture_slot(rhi, handle)
    if !valid do return
    entry := &rhi.textures[slot_idx]
    if entry.rtv != nil     do entry.rtv->Release()
    if entry.srv != nil     do entry.srv->Release()
    if entry.texture != nil do entry.texture->Release()
    saved_gen := entry.generation
    entry^ = D3D11_Texture_Slot{ generation = saved_gen } // Keeps old handles invalid
    rhi.content_revision += 1
}

@(require_results)
texture_slot :: proc(rhi: ^State, handle: Texture_Handle) -> (slot: u16, valid: bool) {
    if rhi == nil || handle == TEXTURE_NIL do return 0, false
    slot_idx, gen := texture_handle_parts(handle)
    if int(slot_idx) <= 0 || int(slot_idx) >= TEXTURE_CAPACITY do return 0, false
    entry := &rhi.textures[slot_idx]
    if !entry.in_use || entry.generation != gen do return 0, false
    return slot_idx, true
}

@(require_results)
texture_info :: proc(rhi: ^State, handle: Texture_Handle) -> (width_px, height_px: u32, filter: Texture_Filter, valid: bool) {
    slot_idx, ok := texture_slot(rhi, handle)
    if !ok do return 0, 0, .Linear, false
    entry := &rhi.textures[slot_idx]
    return entry.width_px, entry.height_px, entry.filter, true
}

// The flags an Image needs to show this texture right.
@(require_results)
texture_prim_flags :: proc(rhi: ^State, handle: Texture_Handle) -> (flags: base.Primitive_Flags) {
    slot_idx, ok := texture_slot(rhi, handle)
    if !ok do return {}
    if rhi.textures[slot_idx].filter == .Nearest do flags += { .Nearest }
    if rhi.textures[slot_idx].rtv != nil         do flags += { .Premultiplied }
    return flags
}

@(require_results)
texture_live_count :: proc(rhi: ^State) -> u32 {
    if rhi == nil do return 0
    count := u32(0)
    for slot_idx in 1 ..< TEXTURE_CAPACITY {
        if rhi.textures[slot_idx].in_use do count += 1
    }
    return count
}

} else {
    _ :: fmt; _ :: math; _ :: mem; _ :: w32; _ :: time; _ :: d3d11; _ :: dxgi; _ :: base; _ :: platform
}
