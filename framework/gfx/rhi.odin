package gfx

import "core:testing"
import "../base"

// =================================================================================================
// RHI State & Backend-Independent Helpers
// =================================================================================================

// Doubles up to primitives_capacity.
PRIMS_ROOM_START :: u32(8_192)

State :: struct {
    clear_color:          [4]f32,
    text_gamma:           f32,
    primitives_capacity:  u32,
    frame_draw_count:     u32,
    frame_instance_count: u32,
    frame_scene_copies:   u32,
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

    region_px          = base.bounds_intersect(base.bounds_intersect(plan.pending_px, plan.wanted_px), target)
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

// =================================================================================================
// Tests
// =================================================================================================

// Which glass primitives need a copy of the scene, and of which part.
@(private = "file")
glass_copies :: proc(prims: []base.Primitive_Instance) -> (at: bit_set[0 ..< 64; u64], regions: [SCENE_COPY_COUNT_MAX][4]f32) {
    plan: Scene_Copy_Plan
    for prim, prim_idx in prims {
        if .Glass not_in prim.flags do continue
        region := scene_copy_before_glass(&plan, prims, u32(prim_idx), { 1000, 800 }) or_continue
        regions[plan.copy_count - 1] = region
        at += { prim_idx }
    }
    return at, regions
}

@(test)
test_glass_copies_only_when_something_new_is_behind_it :: proc(t: ^testing.T) {
    rect  :: proc(x, y, w, h: f32) -> base.Primitive_Instance { return { pos_px = { x, y }, size_px = { w, h }, fill_color = base.rgba8(255, 255, 255, 255), kind = .Rect } }
    glass :: proc(x, y, w, h: f32) -> base.Primitive_Instance { return { pos_px = { x, y }, size_px = { w, h }, inset_px = 10, kind = .Image, flags = { .Glass }, tex_slot = TEXTURE_SLOT_SCENE } }

    apart := [?]base.Primitive_Instance{ rect(0, 0, 1000, 800), glass(100, 100, 200, 200), rect(120, 120, 50, 20), glass(400, 100, 200, 200), glass(100, 400, 200, 200) }
    at, regions := glass_copies(apart[:])
    testing.expect_value(t, at, bit_set[0 ..< 64; u64]{ 1 })
    testing.expect_value(t, regions[0], [4]f32{ 89, 89, 611, 611 }) // The blur reaches 10 px out, the filter one more

    stacked := [?]base.Primitive_Instance{ rect(0, 0, 1000, 800), glass(100, 100, 200, 200), glass(250, 250, 200, 200), glass(400, 400, 200, 200) }
    at, _ = glass_copies(stacked[:])
    testing.expect_value(t, at, bit_set[0 ..< 64; u64]{ 1, 2, 3 })

    // Only the far corners of the quad are behind the second glass
    quad   := base.Primitive_Instance{ pos_px = { 10, 10 }, size_px = { 20, 10 }, radii_px = { 500, 500, 490, 500 }, kind = .Quad }
    behind := [?]base.Primitive_Instance{ rect(0, 0, 1000, 800), glass(0, 600, 50, 50), quad, glass(400, 400, 50, 50) }
    at, _ = glass_copies(behind[:])
    testing.expect_value(t, at, bit_set[0 ..< 64; u64]{ 1, 3 })

    many: [20]base.Primitive_Instance
    for &prim, prim_idx in many do prim = glass(100 + f32(prim_idx) * 10, 100, 200, 200)
    at, _ = glass_copies(many[:])
    testing.expect_value(t, card(at), SCENE_COPY_COUNT_MAX)
}

@(test)
test_rhi_prims_room_doubles_up_to_the_capacity :: proc(t: ^testing.T) {
    testing.expect_value(t, prims_room(PRIMS_ROOM_START, 131_072), PRIMS_ROOM_START)
    testing.expect_value(t, prims_room(PRIMS_ROOM_START + 1, 131_072), PRIMS_ROOM_START * 2)
    testing.expect_value(t, prims_room(90_000, 100_000), 100_000)
    testing.expect_value(t, prims_room(10, 500), 500)
}
