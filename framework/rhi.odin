package framework

import "base"

// =================================================================================================
// RHI State & Backend-Independent Helpers
// =================================================================================================

// Doubles up to primitives_capacity.
RHI_PRIMS_ROOM_START :: u32(8_192)

RHI_State :: struct {
    clear_color:          [4]f32,
    text_gamma:           f32,
    primitives_capacity:  u32,
    frame_draw_count:     u32,
    frame_instance_count: u32,
    frame_scene_copies:   u32,
    gpu_last_ms:          f32,
    device_lost:          bool, // Nothing draws until rhi_recreate
    is_software:          bool, // The CPU draws
    no_driver_threads:    bool,
    using impl:           _RHI_State,
}

// For DevTools. Bytes are one copy of each thing; the driver keeps more, so gpu_used_bytes is larger.
RHI_Info :: struct {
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

RHI_Present_Result :: enum u8 {
    Ok,
    Occluded, // Nothing visible: Present returns at once
    Device_Lost,
}

rhi_set_clear_color :: proc(rhi: ^RHI_State, rgba: [4]f32) {
    assert(rhi != nil)
    rhi.clear_color = rgba
}

rhi_set_text_gamma :: proc(rhi: ^RHI_State, gamma: f32) {
    assert(rhi != nil)
    rhi.text_gamma = gamma
}

@(require_results)
rhi_frame_stats :: proc(rhi: ^RHI_State) -> (draw_count, instance_count: u32) {
    assert(rhi != nil)
    return rhi.frame_draw_count, rhi.frame_instance_count
}

@(require_results)
rhi_gpu_last_ms :: proc(rhi: ^RHI_State) -> f32 {
    assert(rhi != nil)
    return rhi.gpu_last_ms
}

// Doubling keeps a growing scene from making a new buffer on every frame.
@(require_results)
rhi_prims_room :: proc(count, capacity: u32) -> u32 {
    assert(count <= capacity)
    room := RHI_PRIMS_ROOM_START
    for room < count do room *= 2
    return min(room, capacity)
}

// Scene copy: what glass looks through

// A GPU cannot read its own target, so glass reads a copy: an Image with this tex_slot and the Glass flag.
// It samples by screen position and ignores uv_rect.
RHI_TEXTURE_SLOT_SCENE :: u16(0xFFFF)
#assert(RHI_TEXTURE_CAPACITY < int(RHI_TEXTURE_SLOT_SCENE))

// After that, glass keeps looking through the last copy.
RHI_SCENE_COPY_COUNT_MAX :: 8

Scene_Copy_Plan :: struct {
    copied_count: u32,    // prims[:copied_count] are in the copy
    seen_count:   u32,    // prims[copied_count:seen_count] are in pending_px
    copy_count:   u32,
    pending_px:   [4]f32, // Drawn since the copy
    wanted_px:    [4]f32, // Readable by this frame's glass
}

// Per glass primitive, in draw order. `needed` = stop the draw and refresh `region_px` of the copy.
@(require_results)
scene_copy_before_glass :: proc(
    plan:      ^Scene_Copy_Plan,
    prims:     []base.Primitive_Instance,
    glass_idx: u32,
    target_px: [2]f32,
) -> (region_px: [4]f32, needed: bool) {
    assert(plan != nil && int(glass_idx) < len(prims))
    target := [4]f32{ 0, 0, target_px.x, target_px.y }
    glass  := &prims[glass_idx]
    if plan.copy_count >= RHI_SCENE_COPY_COUNT_MAX             do return {}, false
    if !base.bounds_overlap(base.prim_write_bounds(glass), target)       do return {}, false

    if plan.copy_count == 0 {
        // Only here, so a frame without glass skips this second walk.
        plan.pending_px = target
        plan.wanted_px  = base.BOUNDS_EMPTY
        for &prim in prims[glass_idx:] {
            if prim.kind != .Image || prim.tex_slot != RHI_TEXTURE_SLOT_SCENE do continue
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

    region_px          = base.bounds_intersect(base.bounds_intersect(plan.pending_px, plan.wanted_px), target)
    plan.pending_px    = base.BOUNDS_EMPTY
    plan.copied_count  = glass_idx
    plan.seen_count    = glass_idx
    plan.copy_count   += 1
    return region_px, true
}

// Textures

RHI_TEXTURE_CAPACITY :: 256 // Slot 0 = nil

RHI_Texture_Handle :: distinct u32
RHI_TEXTURE_NIL    :: RHI_Texture_Handle(0)

RHI_Texture_Filter :: enum u8 {
    Linear,
    Nearest,
}

RHI_Texture_Desc :: struct {
    width_px:      u32,
    height_px:     u32,
    filter:        RHI_Texture_Filter, // 0 -> .Linear
    render_target: bool,
    initial_rgba8: []u8,               // width_px * height_px * 4 bytes
}

@(require_results)
rhi_texture_handle_make :: proc(slot, generation: u16) -> RHI_Texture_Handle {
    return RHI_Texture_Handle((u32(generation) << 16) | u32(slot))
}

@(require_results)
rhi_texture_handle_parts :: proc(handle: RHI_Texture_Handle) -> (slot: u16, generation: u16) {
    raw := u32(handle)
    return u16(raw & 0xFFFF), u16(raw >> 16)
}

// For this frame: a slot can get another texture later. {} for a stale handle.
@(require_results)
rhi_image :: proc(rhi: ^RHI_State, handle: RHI_Texture_Handle) -> (image: base.Image) {
    slot, ok := rhi_texture_slot(rhi, handle)
    if !ok do return {}
    image.width_px, image.height_px, _, _ = rhi_texture_info(rhi, handle)
    image.tex_slot = slot
    image.flags    = rhi_texture_prim_flags(rhi, handle)
    return image
}
