package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "../../framework/base"
import "../../examples/shared/view3d"

// =================================================================================================
// The document: objects, picking and a small simulation. Knows neither the UI nor the GPU.
// Metres, z up. World positions are f64: 4 930 km from the origin, one f32 step is half a metre.
// =================================================================================================

OBJECT_COUNT_MAX   :: 128
SNAP_M             :: f64(0.1)
SIZE_MIN_M         :: f64(0.05)

BALL_COUNT             :: 240
BALL_RADIUS_M          :: f32(0.18)
SIM_STEP_S             :: f32(1.0 / 120.0)
SIM_STEPS_PER_FRAME_MAX :: 4
SIM_GRAVITY_MPS2       :: f32(9.81)
SIM_BOUNCE             :: f32(0.35)
SIM_BOUNCE_MIN_MPS     :: f32(0.5)  // Slower hits do not bounce, or a pile never rests
SIM_ROLL_LOSS          :: f32(0.02) // Per step of contact
SIM_REST_MPS           :: f32(0.06)
SIM_REST_STEPS         :: 60
#assert(OBJECT_COUNT_MAX + BALL_COUNT <= view3d.INSTANCE_COUNT_MAX)

@(rodata)
SITE_ORIGIN_M := [3]f64{686_000, 4_930_000, 0} // As in a real survey: easting, northing

Shape :: view3d.Shape

Layer :: enum u8 {
    Structure,
    Walls,
    Piping,
    Machines,
    Crates,
}
Layers :: bit_set[Layer; u8]

Object :: struct {
    name:     base.Text_Buf(24),
    shape:    Shape,
    layer:    Layer,
    center_m: [3]f64,
    size_m:   [3]f64,
    yaw_rad:  f64,
}

Scene :: struct {
    objects:      [OBJECT_COUNT_MAX]Object,
    object_count: int,
    shown:        Layers,
    is_cut:       bool,
    cut_height_m: f64, // Above the ground
}

// =================================================================================================
// A small factory hall
// =================================================================================================

@(private = "file")
scene_add :: proc(scene: ^Scene, name: string, shape: Shape, layer: Layer, center_m, size_m: [3]f64, yaw_deg: f64 = 0) {
    assert(scene.object_count < OBJECT_COUNT_MAX)
    scene.objects[scene.object_count] = {
        name     = base.text_buf_make(24, name),
        shape    = shape,
        layer    = layer,
        center_m = SITE_ORIGIN_M + center_m,
        size_m   = size_m,
        yaw_rad  = math.to_radians(yaw_deg),
    }
    scene.object_count += 1
}

scene_init :: proc(scene: ^Scene) {
    scene^ = {shown = ~{}, cut_height_m = 1.6}

    scene_add(scene, "Floor slab", .Box, .Structure, {0, 0, 0.11}, {25, 15, 0.18})
    for column in 0 ..< 5 {
        x := f64(column) * 6 - 12
        for y in ([2]f64{-7, 7}) do scene_add(scene, fmt.tprintf("Column %d%s", column + 1, "A" if y < 0 else "B"), .Box, .Structure, {x, y, 2.7}, {0.4, 0.4, 5})
        scene_add(scene, fmt.tprintf("Roof beam %d", column + 1), .Box, .Structure, {x, 0, 5.4}, {0.3, 13.6, 0.4})
    }
    for y in ([2]f64{-7, 7}) do scene_add(scene, "Edge beam", .Box, .Structure, {0, y, 5.45}, {24.4, 0.36, 0.5})
    scene_add(scene, "Mezzanine", .Box, .Structure, {-9, 0, 3.1}, {5.4, 13.2, 0.2})

    scene_add(scene, "North wall", .Box, .Walls, {0, 7, 2.2}, {23.9, 0.2, 4})
    scene_add(scene, "West wall", .Box, .Walls, {-12, 0, 2.2}, {0.2, 13.9, 4})
    scene_add(scene, "Office wall", .Box, .Walls, {-6.4, -2, 1.6}, {0.12, 9, 2.8})

    scene_add(scene, "Tank 1", .Cylinder, .Machines, {-10, 4.4, 1.5}, {2, 2, 2.6})
    scene_add(scene, "Tank 2", .Cylinder, .Machines, {-7.6, 4.4, 1.2}, {1.8, 1.8, 2})
    scene_add(scene, "Mill bed", .Box, .Machines, {-2.4, 3.6, 0.75}, {3.4, 2, 1.1})
    scene_add(scene, "Mill column", .Box, .Machines, {-2.4, 4.7, 1.7}, {1.1, 0.9, 3})
    scene_add(scene, "Mill spindle", .Cylinder, .Machines, {-2.4, 3.7, 2.2}, {0.45, 0.45, 1})
    scene_add(scene, "Robot base", .Cylinder, .Machines, {2.6, 3.2, 0.6}, {1.2, 1.2, 0.8})
    scene_add(scene, "Robot arm", .Pipe, .Machines, {3.7, 3.2, 1.25}, {2.6, 0.35, 0.35}, 24)
    scene_add(scene, "Conveyor", .Box, .Machines, {4.5, -1.2, 0.95}, {11, 1.2, 0.2})
    for leg in 0 ..< 4 do scene_add(scene, "Conveyor leg", .Box, .Machines, {f64(leg) * 3.2 - 0.3, -1.2, 0.52}, {0.2, 1, 0.64})

    scene_add(scene, "Supply pipe", .Pipe, .Piping, {-1, 6.4, 3.4}, {21, 0.3, 0.3})
    scene_add(scene, "Return pipe", .Pipe, .Piping, {-1, 6.4, 3.9}, {21, 0.22, 0.22})
    scene_add(scene, "Riser", .Cylinder, .Piping, {9.4, 6.4, 1.8}, {0.3, 0.3, 3.2})
    scene_add(scene, "Cross pipe", .Pipe, .Piping, {6, 0, 4.6}, {13, 0.26, 0.26}, 90)

    crates := [?]struct { at_m: [2]f64, z_m, size_m, yaw_deg: f64 }{
        {{1.2, -1.2}, 1.45, 0.8, 8}, {{4.2, -1.2}, 1.45, 0.8, -12}, {{8, -1.2}, 1.45, 0.8, 4},
        {{8.6, -5}, 0.8, 1.2, 15}, {{10.2, -4.7}, 0.8, 1.2, -6}, {{9.4, -4.9}, 1.95, 1.1, 28},
        {{-3.8, -4.6}, 0.7, 1, 35}, {{0.6, -5}, 0.7, 1, 0},
    }
    for crate, crate_idx in crates {
        scene_add(scene, fmt.tprintf("Crate %d", crate_idx + 1), .Box, .Crates, {crate.at_m.x, crate.at_m.y, crate.z_m}, crate.size_m, crate.yaw_deg)
    }
}

@(require_results)
scene_shows :: proc(scene: ^Scene, object: ^Object) -> bool {
    bottom_m := object.center_m.z - object.size_m.z * 0.5
    return object.layer in scene.shown && !(scene.is_cut && bottom_m >= scene.cut_height_m)
}

// =================================================================================================
// Picking
// =================================================================================================

// The first object the ray meets, or -1. What the cut takes away cannot be hit.
@(require_results)
scene_pick :: proc(scene: ^Scene, origin_m, dir: [3]f64) -> (object_idx: int) {
    object_idx = -1
    nearest   := math.F64_MAX
    ray_from, ray_to := 0.0, math.F64_MAX
    if scene.is_cut {
        above_m := origin_m.z - scene.cut_height_m
        if abs(dir.z) > 1e-12 {
            crossing := -above_m / dir.z
            if dir.z < 0 do ray_from = max(ray_from, crossing)
            else         do ray_to   = min(ray_to, crossing)
        } else if above_m > 0 {
            return -1
        }
    }
    for &object, idx in scene.objects[:scene.object_count] {
        if !scene_shows(scene, &object) do continue
        from, to := view3d.shape_ray_range(object.shape, object.center_m, object.size_m, object.yaw_rad, origin_m, dir) or_continue
        from      = max(from, ray_from)
        if from > min(to, ray_to) || from >= nearest do continue
        nearest, object_idx = from, idx
    }
    return object_idx
}

@(require_results)
f32_from :: proc(v: [3]f64) -> [3]f32 {
    return {f32(v.x), f32(v.y), f32(v.z)}
}

@(require_results)
snap_m :: proc(value_m: f64) -> f64 {
    return math.round(value_m / SNAP_M) * SNAP_M
}

// =================================================================================================
// Simulation: balls that fall into the hall. Fixed steps, so the frame rate does not change the result.
// =================================================================================================

Sim :: struct {
    pos_m:      [BALL_COUNT][3]f32, // From SITE_ORIGIN_M
    vel_mps:    [BALL_COUNT][3]f32,
    time_s:     f32,
    lag_s:      f32,
    rest_steps: int,
    is_running: bool,
}

sim_reset :: proc(sim: ^Sim) {
    sim^ = {}
    for &pos, idx in sim.pos_m {
        // A loose block of 10 x 6 x 4. The uneven rows keep it from falling as a perfect stack.
        ix, iy, iz := idx % 10, (idx / 10) % 6, idx / 60
        pos = {f32(ix) * 0.6 + 1.5 + f32(iz) * 0.13, f32(iy) * 0.6 - 3 + f32((ix + iz) % 3) * 0.07, 7 + f32(iz) * 0.6}
    }
}

@(private = "file")
sim_hit :: proc(vel_mps: ^[3]f32, normal: [3]f32) {
    speed := linalg.dot(vel_mps^, normal)
    if speed >= 0 do return
    bounce  := SIM_BOUNCE if speed < -SIM_BOUNCE_MIN_MPS else 0
    vel_mps^ = (vel_mps^ - normal * speed) * (1 - SIM_ROLL_LOSS) - normal * speed * bounce
}

@(private = "file")
sim_step :: proc(sim: ^Sim, colliders: []view3d.Collider) {
    for &pos, idx in sim.pos_m {
        vel   := &sim.vel_mps[idx]
        vel.z -= SIM_GRAVITY_MPS2 * SIM_STEP_S
        pos   += vel^ * SIM_STEP_S

        for &collider in colliders {
            normal, depth_m := view3d.collider_push_out(&collider, pos, BALL_RADIUS_M) or_continue
            pos += normal * depth_m
            sim_hit(vel, normal)
        }
        if pos.z < BALL_RADIUS_M {
            pos.z = BALL_RADIUS_M
            sim_hit(vel, {0, 0, 1})
        }
    }

    // Every pair: 29k distance tests. Past a few thousand balls this wants a grid.
    for a in 0 ..< BALL_COUNT {
        for b in a + 1 ..< BALL_COUNT {
            apart   := sim.pos_m[b] - sim.pos_m[a]
            dist_sq := linalg.dot(apart, apart)
            if dist_sq >= 4 * BALL_RADIUS_M * BALL_RADIUS_M || dist_sq < 1e-10 do continue
            dist_m := math.sqrt(dist_sq)
            normal := apart / dist_m
            push   := normal * (BALL_RADIUS_M - dist_m * 0.5)
            sim.pos_m[a] -= push
            sim.pos_m[b] += push
            closing := linalg.dot(sim.vel_mps[b] - sim.vel_mps[a], normal)
            if closing >= 0 do continue
            bounce  := SIM_BOUNCE if closing < -SIM_BOUNCE_MIN_MPS else 0
            impulse := normal * (closing * (1 + bounce) * 0.5)
            sim.vel_mps[a] += impulse
            sim.vel_mps[b] -= impulse
        }
    }
}

// Stops by itself once all lie still: then the app sleeps again.
sim_advance :: proc(sim: ^Sim, scene: ^Scene, dt_s: f32) {
    if !sim.is_running do return
    colliders: [OBJECT_COUNT_MAX]view3d.Collider
    count := 0
    for &object in scene.objects[:scene.object_count] {
        if object.layer not_in scene.shown do continue
        colliders[count] = view3d.collider_make(object.shape, f32_from(object.center_m - SITE_ORIGIN_M), f32_from(object.size_m), f32(object.yaw_rad))
        count += 1
    }

    sim.lag_s += dt_s
    for _ in 0 ..< SIM_STEPS_PER_FRAME_MAX {
        if sim.lag_s < SIM_STEP_S do break
        sim.lag_s  -= SIM_STEP_S
        sim.time_s += SIM_STEP_S
        sim_step(sim, colliders[:count])

        fastest_sq := f32(0)
        for vel in sim.vel_mps do fastest_sq = max(fastest_sq, linalg.dot(vel, vel))
        sim.rest_steps = sim.rest_steps + 1 if fastest_sq < SIM_REST_MPS * SIM_REST_MPS else 0
    }
    sim.lag_s = min(sim.lag_s, SIM_STEP_S) // Too slow: the simulation lags instead of piling up work
    if sim.rest_steps >= SIM_REST_STEPS do sim.is_running = false
}
