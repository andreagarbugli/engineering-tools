#+build !js
package gfx

import "core:testing"
import "../base"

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

@(test)
test_rhi_texture_handle_packing :: proc(t: ^testing.T) {
    handle := texture_handle_make(42, 7)
    slot, gen := texture_handle_parts(handle)
    testing.expect(t, slot == 42 && gen == 7 && handle != TEXTURE_NIL)
    _, nil_valid := texture_slot(nil, TEXTURE_NIL)
    testing.expect(t, !nil_valid)
}
