package framework

// =================================================================================================
// Backend-Independent RHI State & Shared Helpers (nbio-style `using impl` for backend resources)
// =================================================================================================

GLYPH_ATLAS_SIZE_PX :: 2048

RHI_State :: struct {
    clear_color:          [4]f32,
    text_gamma:           f32,
    primitives_capacity:  u32,
    frame_draw_count:     u32,
    frame_instance_count: u32,
    frame_scene_copies:   u32,
    gpu_last_ms:          f32,
    device_lost:          bool, // Driver update, GPU reset, unplugged GPU: nothing draws until rhi_recreate
    using impl:           _RHI_State,
}

RHI_Present_Result :: enum u8 {
    Ok,
    Occluded, // Nothing of the window is visible: Present returns at once instead of waiting for vsync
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

// Scene copy: what glass looks through

// A GPU cannot read the target it is drawing to, so glass reads a copy of it. An Image primitive with
// this tex_slot and the Glass flag sees all that was drawn before it, other glass included.
RHI_TEXTURE_SLOT_SCENE :: u16(0xFFFF)
#assert(RHI_TEXTURE_CAPACITY < int(RHI_TEXTURE_SLOT_SCENE))

// Past this many copies in one frame, glass keeps looking through the last one.
RHI_SCENE_COPY_COUNT_MAX :: 8

Scene_Copy_Plan :: struct {
    copied_count: u32,    // prims[:copied_count] are in the copy
    seen_count:   u32,    // prims[copied_count:seen_count] are inside pending_px
    copy_count:   u32,
    pending_px:   [4]f32, // Everything drawn since the copy
    wanted_px:    [4]f32, // Everything the glass of this frame can read
}

// Called for each glass primitive in draw order. `needed` = the draw has to stop here and bring
// `region_px` of the copy up to date, because something this glass can see was drawn since the last time.
@(require_results)
scene_copy_before_glass :: proc(
    plan:      ^Scene_Copy_Plan,
    prims:     []Primitive_Instance,
    glass_idx: u32,
    target_px: [2]f32,
) -> (region_px: [4]f32, needed: bool) {
    assert(plan != nil && int(glass_idx) < len(prims))
    target := [4]f32{ 0, 0, target_px.x, target_px.y }
    glass  := &prims[glass_idx]
    if plan.copy_count >= RHI_SCENE_COPY_COUNT_MAX             do return {}, false
    if !bounds_overlap(prim_write_bounds(glass), target)       do return {}, false

    if plan.copy_count == 0 {
        // Only now, so a frame without glass never pays for this second walk.
        plan.pending_px = target
        plan.wanted_px  = BOUNDS_EMPTY
        for &prim in prims[glass_idx:] {
            if prim.kind != .Image || prim.tex_slot != RHI_TEXTURE_SLOT_SCENE do continue
            plan.wanted_px = bounds_union(plan.wanted_px, prim_glass_read_bounds(&prim))
        }
    } else {
        for &prim in prims[plan.seen_count:glass_idx] {
            plan.pending_px = bounds_union(plan.pending_px, prim_write_bounds(&prim))
        }
        plan.seen_count = glass_idx

        read_px := prim_glass_read_bounds(glass)
        if !bounds_overlap(read_px, plan.pending_px) do return {}, false
        touched := false
        for &prim in prims[plan.copied_count:glass_idx] {
            touched = bounds_overlap(read_px, prim_write_bounds(&prim))
            if touched do break
        }
        if !touched do return {}, false
    }

    region_px          = bounds_intersect(bounds_intersect(plan.pending_px, plan.wanted_px), target)
    plan.pending_px    = BOUNDS_EMPTY
    plan.copied_count  = glass_idx
    plan.seen_count    = glass_idx
    plan.copy_count   += 1
    return region_px, true
}

// Textures

RHI_TEXTURE_CAPACITY :: 256 // Slot 0 reserved as nil sentinel; 1..255 live textures

RHI_Texture_Handle :: distinct u32
RHI_TEXTURE_NIL    :: RHI_Texture_Handle(0)

RHI_Texture_Filter :: enum u8 {
    Linear,
    Nearest,
}

RHI_Texture_Desc :: struct {
    width_px:      u32,
    height_px:     u32,
    filter:        RHI_Texture_Filter, // Default .Linear
    render_target: bool,               // True -> also creates RTV for rhi_submit_to_texture
    initial_rgba8: []u8,               // Optional startup upload (len == width_px * height_px * 4)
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
