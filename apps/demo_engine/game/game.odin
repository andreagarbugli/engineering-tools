package game

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "../../../framework/base"
import "../../../examples/shared/view3d"

// =================================================================================================
// The game: roll a ball over floating blocks, take all coins, reach the goal.
//
// This package knows no window, no UI and no file dialog. Two programs import it:
//   apps/demo_engine        The editor: runs it inside a pane, on a copy of the scene
//   apps/demo_engine_game   The game's own exe: runs it in a window, from a pack
//
//   game.odin   Scene (what is authored), World (what runs), one fixed step
//   pack.odin   The scene as bytes for the exe
//   draw.odin   How it looks, with game.hlsl
// =================================================================================================

ENTITY_COUNT_MAX   :: 256
BALL_RADIUS_M      :: f32(0.4)
STEP_S             :: f32(1.0 / 120.0)
STEPS_PER_FRAME_MAX :: 8
GRAVITY_MPS2       :: f32(18)
ROLL_ACCEL_MPS2    :: f32(26)
AIR_ACCEL_MPS2     :: f32(9)
ROLL_SPEED_MPS     :: f32(7)
ROLL_BRAKE_PER_S   :: f32(3.5)
JUMP_SPEED_MPS     :: f32(7.6)
JUMP_GRACE_S       :: f32(0.1)  // Jumping still works this long after leaving a block, and this long before landing
FLOOR_NORMAL_Z     :: f32(0.55) // Steeper than that is a wall
FALL_LIMIT_M       :: f32(12)   // Below the lowest block
PICKUP_REACH_M     :: f32(0.25)
CAMERA_TURN_RAD_PER_S :: f32(2.2)

Role :: enum u8 {
    Block,
    Mover,  // Goes to pos_m + move_m and back
    Hazard, // Touch = start again
    Coin,
    Goal,
}

// One row of the scene. Plain numbers, no pointers: so undo, play, save and the exe's pack are all just copies.
Entity :: struct {
    name:     base.Text_Buf(24) `ui:"-"`,
    pos_m:    [3]f32,
    size_m:   [3]f32,
    move_m:   [3]f32, // Movers and hazards
    yaw_deg:  f32,
    period_s: f32, // There and back. 0 = does not move
    phase:    f32, // 0 to 1
    color:    base.Color,
    shape:    view3d.Shape,
    role:     Role,
    _pad:     [2]u8,
}

Scene :: struct {
    name:     base.Text_Buf(32),
    start_m:  [3]f32,
    count:    u32,
    entities: [ENTITY_COUNT_MAX]Entity,
}

Phase :: enum u8 { Playing, Won }

// All that changes while the game runs. Also without pointers: copy it and you have a save game.
World :: struct {
    scene:       Scene, // Its own copy
    pos_m:       [3]f32,
    vel_mps:     [3]f32,
    spin:        quaternion128,
    camera_yaw:  f32,
    time_s:      f32,
    won_at_s:    f32,
    lag_s:       f32,
    air_s:       f32, // Since the last floor
    jump_s:      f32, // Since the jump key; large = not waiting
    lowest_m:    f32,
    step_count:  u64,
    coin_total:  u32,
    coin_count:  u32,
    fall_count:  u32,
    phase:       Phase,
    is_taken:    [ENTITY_COUNT_MAX]bool,
}

// What the host reads from keyboard, mouse or a gamepad.
Input :: struct {
    move: [2]f32, // x right, y away from the camera
    turn: f32,    // Of the camera
    jump: bool,   // Pressed since the last call
}

// The same keys in the editor and in the exe.
@(require_results)
input_from_keys :: proc(keys: base.Key_Set, jump_pressed: bool) -> (input: Input) {
    if .W in keys || .Up in keys   do input.move.y += 1
    if .S in keys || .Down in keys do input.move.y -= 1
    if .D in keys                  do input.move.x += 1
    if .A in keys                  do input.move.x -= 1
    if .Left in keys               do input.turn   += 1
    if .Right in keys              do input.turn   -= 1
    input.jump = jump_pressed
    return input
}

// =================================================================================================
// Scene
// =================================================================================================

scene_add :: proc(scene: ^Scene, name: string, role: Role, pos_m, size_m: [3]f32, shape := view3d.Shape.Box, yaw_deg: f32 = 0, move_m: [3]f32 = {}, period_s: f32 = 0) -> (entity_idx: int) {
    if scene.count >= ENTITY_COUNT_MAX do return -1
    entity_idx = int(scene.count)
    scene.entities[entity_idx] = {
        name = base.text_buf_make(24, name), role = role, shape = shape, color = ROLE_COLORS[role],
        pos_m = pos_m, size_m = size_m, yaw_deg = yaw_deg, move_m = move_m, period_s = period_s,
    }
    scene.count += 1
    return entity_idx
}

@(rodata)
ROLE_COLORS := [Role]base.Color{ // 0xAABBGGRR
    .Block  = 0xFF_A8_9A_86,
    .Mover  = 0xFF_D0_96_4A,
    .Hazard = 0xFF_4A_4A_E0,
    .Coin   = 0xFF_3C_C8_FF,
    .Goal   = 0xFF_78_D8_6A,
}

// The level that a new project starts with, and that the exe has when nobody gave it another one.
scene_default :: proc(scene: ^Scene) {
    scene^ = {name = base.text_buf_make(32, "First steps"), start_m = {0, 0, 1.2}}
    _ = scene_add(scene, "Start", .Block, {0, 0, 0}, {6, 6, 1})
    _ = scene_add(scene, "Step 1", .Block, {0, 6.4, 0.3}, {3, 4, 1})
    _ = scene_add(scene, "Pillar", .Block, {-1.1, 6.4, 1.3}, {0.7, 0.7, 1}, .Cylinder)
    _ = scene_add(scene, "Bridge", .Block, {0, 11, 0.6}, {1.4, 5.4, 0.6})
    _ = scene_add(scene, "Island", .Block, {0, 16.6, 0.4}, {7, 5.6, 1})
    _ = scene_add(scene, "Sweeper", .Hazard, {-2.6, 16.6, 1.3}, {0.5, 0.5, 0.8}, .Cylinder, move_m = {5.2, 0, 0}, period_s = 4)
    _ = scene_add(scene, "Lift", .Mover, {6.2, 16.6, 0.4}, {3.2, 3.2, 0.6}, move_m = {0, 0, 3.4}, period_s = 6)
    _ = scene_add(scene, "Balcony", .Block, {11, 16.6, 3.6}, {5, 4.4, 0.8})
    _ = scene_add(scene, "Ferry", .Mover, {11, 12.4, 3.6}, {2.8, 2.8, 0.5}, move_m = {0, -7, 0}, period_s = 7)
    _ = scene_add(scene, "Goal island", .Block, {11, 0.6, 3.2}, {6, 6, 1}, .Cylinder)
    _ = scene_add(scene, "Ramp stone", .Block, {8.9, 2.2, 3.9}, {1, 1, 0.8}, yaw_deg = 30)
    _ = scene_add(scene, "Goal", .Goal, {11, 0, 4.1}, {1.8, 1.8, 0.8}, .Cylinder)
    coins := [?][3]f32{{-2, 2, 1.2}, {1, 6.6, 1.5}, {0, 11, 1.6}, {2.6, 18.4, 1.6}, {12.4, 17.6, 4.7}, {11, 5.6, 5}}
    for coin in coins do _ = scene_add(scene, "Coin", .Coin, coin, {0.6, 0.6, 0.12}, .Cylinder)
}

// Of a mover at a time: a cosine, so it slows down at both ends. Works for any time, so nothing adds up.
@(require_results)
entity_offset :: proc(entity: ^Entity, time_s: f32) -> (offset_m, vel_mps: [3]f32) {
    if entity.period_s <= 0 || (entity.role != .Mover && entity.role != .Hazard) do return {}, {}
    s, c := math.sincos((time_s / entity.period_s + entity.phase) * math.TAU)
    return entity.move_m * (0.5 - 0.5 * c), entity.move_m * (0.5 * s * math.TAU / entity.period_s)
}

// =================================================================================================
// World
// =================================================================================================

world_init :: proc(world: ^World, scene: ^Scene) {
    world^ = {scene = scene^, spin = 1, jump_s = 1}
    lowest := scene.start_m.z
    for &entity in world.scene.entities[:scene.count] {
        lowest = min(lowest, entity.pos_m.z, entity.pos_m.z + entity.move_m.z)
        if entity.role == .Coin do world.coin_total += 1
    }
    world.lowest_m = lowest - FALL_LIMIT_M
    ball_restart(world)
}

@(private = "file")
ball_restart :: proc(world: ^World) {
    world.pos_m   = world.scene.start_m
    world.vel_mps = {}
    world.air_s   = 1
}

@(private = "file")
world_step :: proc(world: ^World, input: Input) {
    world.time_s     += STEP_S
    world.step_count += 1
    world.air_s      += STEP_S
    world.jump_s     += STEP_S
    pos, vel := &world.pos_m, &world.vel_mps

    sin_yaw, cos_yaw := math.sincos(world.camera_yaw)
    wish     := [2]f32{cos_yaw * input.move.x - sin_yaw * input.move.y, sin_yaw * input.move.x + cos_yaw * input.move.y}
    if linalg.dot(wish, wish) > 1 do wish = linalg.normalize(wish)
    on_floor := world.air_s < JUMP_GRACE_S
    if world.phase == .Won do wish = {}

    vel.z  -= GRAVITY_MPS2 * STEP_S
    vel.xy += wish * (ROLL_ACCEL_MPS2 if on_floor else AIR_ACCEL_MPS2) * STEP_S
    if on_floor && world.jump_s < JUMP_GRACE_S {
        vel.z = JUMP_SPEED_MPS
        world.air_s, world.jump_s = 1, 1
        on_floor = false
    }
    pos^ += vel^ * STEP_S

    floor_vel: [3]f32
    for &entity, idx in world.scene.entities[:world.scene.count] {
        if world.is_taken[idx] do continue
        offset_m, entity_vel := entity_offset(&entity, world.time_s)
        at_m     := entity.pos_m + offset_m
        reach_m  := BALL_RADIUS_M + (PICKUP_REACH_M if entity.role == .Coin else 0)
        // Far away: most of them, most of the time. The sphere around the box has to touch the ball.
        apart    := pos^ - at_m
        far_m    := linalg.length(entity.size_m) * 0.5 + reach_m
        if linalg.dot(apart, apart) > far_m * far_m do continue

        collider := view3d.collider_make(entity.shape, at_m, entity.size_m, math.to_radians(entity.yaw_deg))
        normal, depth_m := view3d.collider_push_out(&collider, pos^, reach_m) or_continue
        switch entity.role {
        case .Coin:
            world.is_taken[idx] = true
            world.coin_count   += 1
        case .Goal:
            if world.coin_count == world.coin_total && world.phase == .Playing {
                world.phase, world.won_at_s = .Won, world.time_s
            }
        case .Hazard:
            world.fall_count += 1
            ball_restart(world)
            return
        case .Block, .Mover:
            pos^ += normal * depth_m
            // Against the block's own speed, so a lift carries the ball and does not shoot it off.
            closing := linalg.dot(vel^ - entity_vel, normal)
            if closing < 0 do vel^ -= normal * closing
            if normal.z > FLOOR_NORMAL_Z && world.jump_s > 0 {
                world.air_s = 0
                floor_vel   = entity_vel
            }
        }
    }

    if world.air_s == 0 { // Rolls towards the wanted speed, or stops, relative to what it stands on
        rel     := vel.xy - floor_vel.xy
        rel     -= rel * min(ROLL_BRAKE_PER_S * STEP_S, 1)
        speed   := linalg.length(rel)
        if speed > ROLL_SPEED_MPS do rel *= ROLL_SPEED_MPS / speed
        vel.xy   = rel + floor_vel.xy
        if speed > 1e-3 {
            axis      := [3]f32{-rel.y, rel.x, 0} / speed
            world.spin = linalg.quaternion_normalize(linalg.quaternion_angle_axis_f32(speed * STEP_S / BALL_RADIUS_M, axis) * world.spin)
        }
    }
    if pos.z < world.lowest_m {
        world.fall_count += 1
        ball_restart(world)
    }
}

// Fixed steps: the same input gives the same run at any frame rate, in the editor and in the exe.
world_advance :: proc(world: ^World, input: Input, dt_s: f32) {
    if input.jump do world.jump_s = 0
    world.camera_yaw += input.turn * CAMERA_TURN_RAD_PER_S * dt_s
    world.lag_s      += dt_s
    for _ in 0 ..< STEPS_PER_FRAME_MAX {
        if world.lag_s < STEP_S do break
        world.lag_s -= STEP_S
        world_step(world, input)
    }
    world.lag_s = min(world.lag_s, STEP_S) // Too slow: the game slows down instead of falling further behind
}

// Behind the ball. The editor uses its own camera until Play.
@(require_results)
world_camera :: proc(world: ^World) -> view3d.Camera {
    pos := world.pos_m
    return {
        target_m   = {f64(pos.x), f64(pos.y), f64(max(pos.z, world.lowest_m + FALL_LIMIT_M * 0.5)) + 0.6},
        distance_m = 9.5,
        yaw_rad    = f64(world.camera_yaw),
        pitch_rad  = 0.62,
    }
}

// The host draws these with the text it has: the UI's in the editor, framework/font in the exe.
@(require_results)
world_hud :: proc(world: ^World, allocator := context.temp_allocator) -> (score, message: string) {
    score = fmt.aprintf("%d / %d coins    %.1f s    %d falls", world.coin_count, world.coin_total, world.time_s if world.phase == .Playing else world.won_at_s, world.fall_count, allocator = allocator)
    switch {
    case world.phase == .Won:                      message = "Done! R starts again"
    case world.time_s < 6:                         message = "W A S D to roll, Space to jump, Left and Right to look around"
    case world.coin_count == world.coin_total:     message = "All coins. Now to the green goal"
    }
    return score, message
}
