package game

import "core:math"
import "core:math/linalg"
import "../../../framework/base"
import "../../../examples/shared/gpu"
import "../../../examples/shared/view3d"

// =================================================================================================
// Draws the world into a pass that the host has opened. Editor and exe call the same code, so they look the same.
// =================================================================================================

HAZE_PER_M          :: f32(0.012)
GLOWS               :: view3d.Instance_Flags{.App} // FLAG_GLOWS in HLSL
COIN_TURN_RAD_PER_S :: f32(2.4)
COIN_BOB_M          :: f32(0.08)
SKY_TOP             :: [4]f32{0.22, 0.42, 0.70, 1}
SKY_LOW             :: [4]f32{0.62, 0.74, 0.85, 1}

Game_Constants :: struct #align (16) {
    sky_top, sky_low: [4]f32,
    ball_rel_m:       [3]f32,
    ball_radius_m:    f32,
    tile_origin:      [3]f32,
    haze_per_m:       f32,
    right_half:       [4]f32,
    up_half:          [4]f32,
}
#assert(size_of(Game_Constants) == 96)

Renderer :: struct {
    solids:    view3d.Solids,
    look, sky: gpu.Pipeline,
    batch:     view3d.Batch,
    constants: view3d.View_Constants,
    game:      Game_Constants,
}

@(require_results)
renderer_init :: proc(renderer: ^Renderer, g: ^gpu.State) -> (ok: bool) {
    SOURCE :: view3d.SOLIDS_HLSL + #load("game.hlsl", string)
    view3d.solids_init(&renderer.solids, g) or_return
    renderer.look = gpu.pipeline_create(g, {
        name = "game.hlsl", source = SOURCE, vs_entry = "vs_game", ps_entry = "ps_game",
        attributes = view3d.INSTANCE_ATTRIBUTES[:], slots = view3d.INSTANCE_SLOTS,
    }) or_return
    renderer.sky = gpu.pipeline_create(g, {name = "game.hlsl", source = SOURCE, vs_entry = "vs_sky", ps_entry = "ps_sky", cull = .None, depth = .Test}) or_return
    return true
}

// Before the pass: fills the lists. The editor may push more into `batch` before it draws.
renderer_prepare :: proc(renderer: ^Renderer, world: ^World, view: view3d.View) {
    batch := &renderer.batch
    renderer.constants = view3d.view_constants(view, 200)
    view3d.batch_reset(batch)
    for &entity, idx in world.scene.entities[:world.scene.count] {
        if world.is_taken[idx] do continue
        offset_m, _ := entity_offset(&entity, world.time_s)
        at_m        := entity.pos_m + offset_m
        yaw_rad     := math.to_radians(entity.yaw_deg)
        shape       := entity.shape
        size_m      := entity.size_m
        color       := entity.color
        flags: view3d.Instance_Flags
        #partial switch entity.role {
        case .Coin: // Stands on its edge and turns: a pipe is a cylinder lying down
            shape, size_m = .Pipe, size_m.zxy
            yaw_rad += world.time_s * COIN_TURN_RAD_PER_S + f32(idx)
            at_m.z  += math.sin(world.time_s * 3 + f32(idx)) * COIN_BOB_M
            flags    = GLOWS
        case .Goal:
            is_open := world.coin_count == world.coin_total
            flags    = GLOWS if is_open else {}
            if !is_open do color = base.color_mix(color, 0xFF_80_80_80, 0.75)
        }
        view3d.batch_push(batch, view, shape, wide(at_m), size_m, color, yaw_rad, flags)
    }

    // The ball, with four studs so one can see it roll
    pos := world.pos_m
    view3d.batch_push(batch, view, .Sphere, wide(pos), BALL_RADIUS_M * 2, 0xFF_F2_F2_F4)
    for corner in ([4][3]f32{{1, 1, 1}, {-1, -1, 1}, {-1, 1, -1}, {1, -1, -1}}) {
        at_m := pos + linalg.quaternion128_mul_vector3(world.spin, linalg.normalize(corner)) * BALL_RADIUS_M * 0.78
        view3d.batch_push(batch, view, .Sphere, wide(at_m), BALL_RADIUS_M * 0.62, 0xFF_40_6C_F0)
    }

    ball_rel_m := view3d.view_rel(view, wide(pos))
    right, up  := view.right * view.half_size.x, view.up * view.half_size.y
    renderer.game = {
        sky_top = SKY_TOP, sky_low = SKY_LOW,
        ball_rel_m = ball_rel_m, ball_radius_m = BALL_RADIUS_M,
        tile_origin = {f32(math.mod(view.eye_m.x, 2)), f32(math.mod(view.eye_m.y, 2)), 0},
        haze_per_m = 0 if view.is_ortho else HAZE_PER_M,
        right_half = {f32(right.x), f32(right.y), f32(right.z), 0} if !view.is_ortho else {},
        up_half    = {f32(up.x), f32(up.y), f32(up.z), 0} if !view.is_ortho else {},
    }
}

// Inside a pass, after view3d.batch_upload.
renderer_draw :: proc(renderer: ^Renderer, g: ^gpu.State) {
    gpu.set_constants(g, 0, &renderer.constants)
    gpu.set_constants(g, 1, &renderer.game)
    view3d.batch_draw(&renderer.solids, g, &renderer.batch, renderer.look, &renderer.solids.solid_meshes)
    gpu.set_pipeline(g, renderer.sky)
    gpu.draw(g, 3)
}

@(require_results)
wide :: proc(v: [3]f32) -> [3]f64 {
    return {f64(v.x), f64(v.y), f64(v.z)}
}
