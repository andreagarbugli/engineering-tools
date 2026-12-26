package gfx

import "../base"

// =================================================================================================
// RHI State & Backend-Independent Helpers
//
// Backend contract (implemented by `rhi_d3d11.odin`, and future `rhi_gl45.odin` / `rhi_vulkan.odin`):
//   _State                                                     Backend-private device/swapchain/shader handles
//   init(rhi, native_window, prim_cap, no_driver_threads) -> bool
//   recreate(rhi) -> bool                                      Rebuild after `device_lost` preserving texture gens
//   shutdown(rhi)
//   resize(rhi, width_px, height_px)
//   release_unused_memory(rhi)
//   info(rhi) -> Info
//   glyph_atlas_reserve(rhi, size_px) -> u16
//   glyph_atlas_upload_rect(rhi, x, y, w, h, pixels, pitch)
//   submit_frame(rhi, prims, width_px, height_px)
//   submit_buffer(rhi, buffer, width_px, height_px)            Executes offscreen Layer_Passes bottom-up + root pass
//   submit_offscreen(rhi, prims, width_px, height_px)
//   submit_to_texture(rhi, handle, prims, clear_rgba)
//   readback_offscreen_rgba8(rhi, prims, w, h, out_rgba8) -> bool   (private; used by image.odin capture_png)
//   present(rhi, sync_interval) -> Present_Result
//   wait_for_frame(rhi)                                        Wait for swapchain frame slot before sampling input
//   gpu_wait_last_ms(rhi) -> (ms: f32, ok: bool)
//   texture_create / texture_update / texture_destroy / texture_slot / texture_info / texture_prim_flags / texture_live_count
// =================================================================================================

// Backend selection: defaults to D3D11 on Windows, WebGL2 on JS/WASM, OpenGL 4.5 elsewhere.
// Override on desktop with `-define:GFX_BACKEND=gl45` or `-define:GFX_BACKEND=d3d11`.
GFX_BACKEND_DEFAULT :: "d3d11" when ODIN_OS == .Windows else ("webgl2" when ODIN_OS == .JS else "gl45")
GFX_BACKEND         :: #config(GFX_BACKEND, GFX_BACKEND_DEFAULT)

// Kept at file scope (outside `when`) so `-vet-shadowing` allows shadowing Odin's builtin `resize`.
resize :: proc(rhi: ^State, width_px, height_px: i32) {
    backend_resize(rhi, width_px, height_px)
}

// Doubles up to primitives_capacity.
PRIMS_ROOM_START :: u32(8_192)

State :: struct {
    clear_color:          [4]f32,
    text_gamma:           f32,
    primitives_capacity:  u32,
    frame_draw_count:     u32,
    frame_instance_count: u32,
    frame_scene_copies:   u32,
    content_revision:     u64, // Bumped on texture/atlas/render-target writes so unchanged-frame skip stays exact
    gpu_last_ms:          f32,
    device_lost:          bool, // Nothing draws until recreate()
    is_software:          bool, // The CPU draws
    no_driver_threads:    bool,
    using impl:           _State,
}

// For DevTools. Bytes are one copy of each thing; the driver keeps more, so gpu_used_bytes is larger.
Info :: struct {
    backend:        string,
    adapter:        string,
    driver:         string,
    gpu_used_bytes: u64, // 0 = not known
    window_bytes:   u64,
    prims_bytes:    u64,
    prims_room:     u32,
    atlas_bytes:    u64,
    glass_bytes:    u64, // Scene copy
    images_bytes:   u64,
}

Present_Result :: enum u8 {
    Ok,
    Occluded, // Nothing visible: Present returns at once
    Device_Lost,
}

set_clear_color :: proc(rhi: ^State, rgba: [4]f32) {
    assert(rhi != nil)
    rhi.clear_color = rgba
}

set_text_gamma :: proc(rhi: ^State, gamma: f32) {
    assert(rhi != nil)
    rhi.text_gamma = gamma
}

@(require_results)
frame_stats :: proc(rhi: ^State) -> (draw_count, instance_count: u32) {
    assert(rhi != nil)
    return rhi.frame_draw_count, rhi.frame_instance_count
}

@(require_results)
gpu_last_ms :: proc(rhi: ^State) -> f32 {
    assert(rhi != nil)
    return rhi.gpu_last_ms
}

// Doubling keeps a growing scene from making a new buffer on every frame.
@(private, require_results)
prims_room :: proc(count, capacity: u32) -> u32 {
    assert(count <= capacity)
    room := PRIMS_ROOM_START
    for room < count do room *= 2
    return min(room, capacity)
}

// Scene copy: what glass looks through

// A GPU cannot read its own target, so glass reads a copy: an Image with this tex_slot and the Glass flag.
// It samples by screen position and ignores uv_rect.
TEXTURE_SLOT_SCENE :: u16(0xFFFF)
#assert(TEXTURE_CAPACITY < int(TEXTURE_SLOT_SCENE))

// After that, glass keeps looking through the last copy.
SCENE_COPY_COUNT_MAX :: 8

@(private)
Scene_Copy_Plan :: struct {
    copied_count: u32,    // prims[:copied_count] are in the copy
    seen_count:   u32,    // prims[copied_count:seen_count] are in pending_px
    copy_count:   u32,
    pending_px:   [4]f32, // Drawn since the copy
    wanted_px:    [4]f32, // Readable by this frame's glass
}

// Per glass primitive, in draw order. `needed` = stop the draw and refresh `region_px` of the copy.
@(private, require_results)
scene_copy_before_glass :: proc(
    plan:      ^Scene_Copy_Plan,
    prims:     []base.Primitive_Instance,
    glass_idx: u32,
    target_px: [2]f32,
) -> (region_px: [4]f32, needed: bool) {
    assert(plan != nil && int(glass_idx) < len(prims))
    target := [4]f32{ 0, 0, target_px.x, target_px.y }
    glass  := &prims[glass_idx]
    if plan.copy_count >= SCENE_COPY_COUNT_MAX             do return {}, false
    if !base.bounds_overlap(base.prim_write_bounds(glass), target)       do return {}, false

    if plan.copy_count == 0 {
        // Only here, so a frame without glass skips this second walk.
        plan.pending_px = target
        plan.wanted_px  = base.BOUNDS_EMPTY
        for &prim in prims[glass_idx:] {
            if prim.kind != .Image || prim.tex_slot != TEXTURE_SLOT_SCENE do continue
            plan.wanted_px = base.bounds_union(plan.wanted_px, base.prim_glass_read_bounds(&prim))
        }
    } else {
        for &prim in prims[plan.seen_count:glass_idx] {
            plan.pending_px = base.bounds_union(plan.pending_px, base.prim_write_bounds(&prim))
        }
        plan.seen_count = glass_idx

        read_px := base.prim_glass_read_bounds(glass)
        if !base.bounds_overlap(read_px, plan.pending_px) do return {}, false
        touched := false
        for &prim in prims[plan.copied_count:glass_idx] {
            touched = base.bounds_overlap(read_px, base.prim_write_bounds(&prim))
            if touched do break
        }
        if !touched do return {}, false
    }

    region_px = base.bounds_intersect(base.bounds_intersect(plan.pending_px, plan.wanted_px), target)
    if region_px.z <= region_px.x || region_px.w <= region_px.y do return {}, false
    plan.pending_px    = base.BOUNDS_EMPTY
    plan.copied_count  = glass_idx
    plan.seen_count    = glass_idx
    plan.copy_count   += 1
    return region_px, true
}

// Textures

TEXTURE_CAPACITY :: 256 // Slot 0 = nil

Texture_Handle :: distinct u32
TEXTURE_NIL    :: Texture_Handle(0)

Texture_Filter :: enum u8 {
    Linear,
    Nearest,
}

Texture_Desc :: struct {
    width_px:      u32,
    height_px:     u32,
    filter:        Texture_Filter, // 0 -> .Linear
    render_target: bool,
    initial_rgba8: []u8,           // width_px * height_px * 4 bytes
}

@(private, require_results)
texture_handle_make :: proc(slot, generation: u16) -> Texture_Handle {
    return Texture_Handle((u32(generation) << 16) | u32(slot))
}

@(private, require_results)
texture_handle_parts :: proc(handle: Texture_Handle) -> (slot: u16, generation: u16) {
    raw := u32(handle)
    return u16(raw & 0xFFFF), u16(raw >> 16)
}

// For this frame: a slot can get another texture later. {} for a stale handle.
@(require_results)
texture_image :: proc(rhi: ^State, handle: Texture_Handle) -> (image: base.Image) {
    slot, ok := texture_slot(rhi, handle)
    if !ok do return {}
    image.width_px, image.height_px, _, _ = texture_info(rhi, handle)
    image.tex_slot = slot
    image.flags    = texture_prim_flags(rhi, handle)
    return image
}
