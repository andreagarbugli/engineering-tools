package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "../../framework/app"
import "../../framework/base"
import "../../framework/kit"
import "../../framework/ui"
import "../../examples/shared/gpu"
import "../../examples/shared/view3d"
import "../../examples/shared/view3d_ui"

// =================================================================================================
// Demo: an app with its own renderer. One scene, two views of it in dock panes:
//   3D view   Own GPU pipelines into a texture, handles and labels drawn over it by the UI
//   Plan      No pipeline: ui.canvas_input and the UI's quads and lines
//
//   scene.odin                 Objects, picking, simulation
//   main.odin                  Panes, input, overlays
//   examples/shared/view3d     Camera, shapes and their shader
//   examples/shared/gpu        The portable API below, with Direct3D 11 in one file
// =================================================================================================

VIEWS_JSON :: `{"views": [
    {"id":"view_3d", "title":"3D view",    "group":"Views", "doc":true},
    {"id":"plan",    "title":"Plan",       "group":"Views", "doc":true},
    {"id":"model",   "title":"Model",      "group":"Tools", "doc":false},
    {"id":"props",   "title":"Properties", "group":"Tools", "doc":false}
]}`

WORKSPACES_JSON :: `{"workspaces": {
    "Split": {"t":"s", "d":"r", "w":1, "k":[
        {"t":"g", "w":49, "tabs":["view_3d"], "on":"view_3d"},
        {"t":"g", "w":31, "tabs":["plan"], "on":"plan"},
        {"t":"s", "d":"c", "w":20, "k":[
            {"t":"g", "w":50, "tabs":["model"], "on":"model"},
            {"t":"g", "w":50, "tabs":["props"], "on":"props"}
        ]}
    ]}
}}`

@(rodata)
WORKSPACE_ORDER := [?]string{"Split"}

TOPBAR_H_LP       :: f32(40)
SPEED_COLOR_MPS   :: f32(8)
SITE_RADIUS_M     :: f64(13.5)

PLAN_CANVAS :: ui.Canvas_Desc{lp_per_unit_min = 0.5, lp_per_unit_max = 400}
PLAN_MIN_M  :: [2]f64{-14, -9}
PLAN_MAX_M  :: [2]f64{14, 9}

@(rodata)
LAYER_COLORS := [Layer]base.Color{ // 0xAABBGGRR
    .Structure = 0xFF_B4_AE_A8,
    .Walls     = 0xFF_BC_CC_D6,
    .Piping    = 0xFF_B0_96_42,
    .Machines  = 0xFF_C4_86_5E,
    .Crates    = 0xFF_58_92_C4,
}

// A drag along one axis handle
Move :: struct {
    axis:          int, // -1 = none
    from_center_m: [3]f64,
    from_along_m:  f64,
}

State :: struct {
    host:              ^app.App,
    scene:             Scene,
    sim:               Sim,
    gpu:               gpu.State,
    solids:            view3d.Solids,
    batch:             view3d.Batch,
    pane:              view3d_ui.Pane,
    dock:              kit.Dock_State,
    plan_view:         ui.Canvas_View,
    selected:          int, // -1 = none
    move:              Move,
    plan_drags:        bool,
    plan_from_m:       [3]f64,
    is_light:          bool,
    device_generation: u32,
}

@(require_results)
selected_object :: proc(state: ^State) -> ^Object {
    if state.selected < 0 do return nil
    object := &state.scene.objects[state.selected]
    return object if scene_shows(&state.scene, object) else nil
}

// =================================================================================================
// 3D view
// =================================================================================================

@(private = "file")
view_3d_input :: proc(state: ^State, ctx: ^ui.State, input: view3d_ui.Pane_Input) {
    pane, move := &state.pane, &state.move
    sig, view  := input.sig, input.view
    object     := selected_object(state)

    hot_axis := -1
    if object != nil do hot_axis = view3d_ui.handle_at(view, object.center_m, sig.drag_start_px if sig.pressed else input.mouse_px, ctx.dpi_scale)
    if sig.pressed && sig.button == .Left && hot_axis >= 0 {
        origin_m, dir := view3d.view_ray(view, sig.drag_start_px)
        if along_m, ok := view3d.axis_at_ray(object.center_m, view3d.AXES[hot_axis], origin_m, dir); ok {
            pane.drag = .App // Not the camera's
            move^     = {axis = hot_axis, from_center_m = object.center_m, from_along_m = along_m}
        }
    }
    if sig.dragging && move.axis >= 0 && object != nil {
        origin_m, dir := view3d.view_ray(view, input.mouse_px)
        if along_m, ok := view3d.axis_at_ray(move.from_center_m, view3d.AXES[move.axis], origin_m, dir); ok {
            value_m := move.from_center_m[move.axis] + along_m - move.from_along_m - SITE_ORIGIN_M[move.axis]
            object.center_m[move.axis] = SITE_ORIGIN_M[move.axis] + snap_m(value_m)
        }
    }
    if input.clicked {
        origin_m, dir := view3d.view_ray(view, input.mouse_px)
        state.selected = scene_pick(&state.scene, origin_m, dir)
    }
    if sig.focused && base.input_consume_key_press(ctx.events, .F) {
        frame_selection(state)
        ui.request_redraw(ctx)
    }
    if move.axis >= 0 || (sig.hovered && pane.drag == .None && hot_axis >= 0) do ctx.desired_cursor = .Hand
    if sig.released do move.axis = -1
}

frame_selection :: proc(state: ^State) {
    if object := selected_object(state); object != nil {
        view3d_ui.pane_frame(&state.pane, object.center_m, linalg.length(object.size_m) * 0.75)
    } else {
        view3d_ui.pane_frame(&state.pane, SITE_ORIGIN_M + {0, 0, 2}, SITE_RADIUS_M)
    }
}

// Runs after the layout: the picture has exactly the size of this frame's pane.
@(private = "file")
view_3d_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
    state := cast(^State)user_data
    theme, scene, batch := &state.host.theme, &state.scene, &state.batch
    pane, g := &state.pane, &state.gpu
    view, clip, ok := view3d_ui.pane_view(pane, box)
    if !ok do return

    // Scene -> flat list for the GPU. All that is f64 or an object ends here.
    constants := view3d.view_constants(view, max(pane.camera.distance_m * 8, 100))
    constants.accent_color = base.color_to_f32(theme.lime)
    constants.cap_color    = base.color_to_f32(theme.over)
    constants.grid_color   = base.color_to_f32(theme.faint)
    if scene.is_cut do constants.cut_rel_m = f32(scene.cut_height_m - view.eye_m.z)
    view3d.batch_reset(batch)
    for &object, idx in scene.objects[:scene.object_count] {
        if !scene_shows(scene, &object) do continue
        view3d.batch_push(batch, view, object.shape, object.center_m, f32_from(object.size_m), LAYER_COLORS[object.layer], f32(object.yaw_rad), {.Selected} if idx == state.selected else {})
    }
    for pos, idx in state.sim.pos_m {
        speed := linalg.length(state.sim.vel_mps[idx])
        at_m  := SITE_ORIGIN_M + {f64(pos.x), f64(pos.y), f64(pos.z)}
        view3d.batch_push(batch, view, .Sphere, at_m, BALL_RADIUS_M * 2, base.color_mix(theme.pool_blue, theme.over, speed / SPEED_COLOR_MPS))
    }

    if view3d_ui.pane_needs_picture(pane, view, view3d.picture_hash(gpu.bytes_of(&constants), batch, u64(theme.well))) {
        view3d.batch_upload(&state.solids, g, batch)
        if gpu.pass_begin(g, pane.target, view3d_ui.pane_size_px(view), base.color_to_f32(theme.well)) {
            defer gpu.pass_end(g)
            solids := &state.solids
            gpu.set_constants(g, 0, &constants)
            view3d.batch_draw(solids, g, batch, solids.solid_cut if scene.is_cut else solids.solid, &solids.solid_meshes)
            view3d.batch_draw(solids, g, batch, solids.edge, &solids.edge_meshes)
            view3d.grid_draw(solids, g)
        }
    }
    view3d_ui.pane_show(pane, ctx, g, view, clip)

    // From here on it is plain UI drawing, on top of the picture.
    scale := ctx.dpi_scale
    if object := selected_object(state); object != nil {
        hot_axis := state.move.axis
        if pane.drag == .None do hot_axis = view3d_ui.handle_at(view, object.center_m, ctx.input.mouse_pos_px, scale)
        view3d_ui.handles_draw(ctx, view, object.center_m, hot_axis, theme.lime, clip)
        center_px, _ := view3d.view_px_from_world(view, object.center_m)
        if at, at_ok := view3d.view_px_from_world(view, view3d_ui.handle_tip_m(view, object.center_m, 2, scale)); at_ok && base.rect_contains(view.rect, center_px) {
            text := fmt.tprintf("%s   %.2f x %.2f x %.2f m", base.text_buf_str(&object.name), object.size_m.x, object.size_m.y, object.size_m.z)
            view3d_ui.label_draw(ctx, theme, view, at - {0, 16 * scale}, text, clip)
        }
    }
    view3d_ui.corner_axes_draw(ctx, theme, view, clip)
    stats := fmt.tprintf("%d triangles, %d draws, %.2f ms GPU, picture %d", g.stats.triangle_count, g.stats.draw_count, gpu.pass_ms(g), pane.picture_count)
    _ = ui.draw_text(ctx, {view.rect.x_px, view.rect.y_px} + 10 * scale, 11 * scale, theme.dim, stats, clip)
}

view_3d :: proc(state: ^State, k: kit.Kit) {
    id    := ui.id_from_string(k.ui, "view_3d_canvas")
    input := view3d_ui.pane_input(&state.pane, k.ui, id)
    if input.is_ready do view_3d_input(state, k.ui, input)
    view3d_ui.pane_box(k, id, view_3d_draw, state)
}

// =================================================================================================
// Plan: the canvas looks at (x, -y), because its y points down
// =================================================================================================

@(private = "file", require_results)
plan_from_world :: proc(pos_m: [3]f64) -> [2]f64 {
    return {pos_m.x, -pos_m.y}
}

// The smallest one under the point: a crate wins over the slab it stands on.
@(private = "file", require_results)
plan_pick :: proc(scene: ^Scene, at_plan: [2]f64) -> (object_idx: int) {
    object_idx = -1
    smallest  := math.F64_MAX
    for &object, idx in scene.objects[:scene.object_count] {
        area := object.size_m.x * object.size_m.y
        if area >= smallest || !scene_shows(scene, &object) do continue
        _, _ = view3d.shape_ray_range(object.shape, object.center_m, object.size_m, object.yaw_rad, {at_plan.x, -at_plan.y, 0}, {0, 0, 1}) or_continue
        smallest, object_idx = area, idx
    }
    return object_idx
}

@(private = "file")
plan_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
    state     := cast(^State)user_data
    scene     := &state.scene
    theme     := &state.host.theme
    scale     := ctx.dpi_scale
    clip      := ui.canvas_clip_px(box)
    transform := ui.canvas_transform_make(state.plan_view, box.rect, scale)
    px_per_m  := f32(transform.px_per_unit.x)

    for &object, idx in scene.objects[:scene.object_count] {
        if !scene_shows(scene, &object) do continue
        is_selected := idx == state.selected
        is_cut      := scene.is_cut && object.center_m.z + object.size_m.z * 0.5 > scene.cut_height_m
        line        := theme.lime_line if is_selected else theme.ink2
        fill        := base.color_with_alpha(theme.over if is_cut else LAYER_COLORS[object.layer], 230 if is_cut else 60)
        center_px   := ui.canvas_px_from_world(transform, plan_from_world(object.center_m))

        if object.shape == .Cylinder || object.shape == .Sphere {
            size_px := [2]f32{f32(object.size_m.x), f32(object.size_m.y)} * px_per_m
            ui.push_primitive(ctx, {
                pos_px = center_px - size_px * 0.5, size_px = size_px, radii_px = base.radii_all(size_px.x * 0.5), borders_px = base.borders_all(scale), clip_px = clip,
                fill_color = fill, border_color = line, kind = .Rect,
            })
            continue
        }
        corners: [4][2]f32
        for corner, corner_idx in ([4][3]f64{{-0.5, -0.5, 0}, {0.5, -0.5, 0}, {0.5, 0.5, 0}, {-0.5, 0.5, 0}}) {
            corners[corner_idx] = ui.canvas_px_from_world(transform, plan_from_world(object.center_m + view3d.turn_z(corner * object.size_m, object.yaw_rad)))
        }
        ui.draw_quad(ctx, corners[0], corners[1], corners[2], corners[3], fill, clip)
        for corner_idx in 0 ..< 4 do ui.draw_line(ctx, corners[corner_idx], corners[(corner_idx + 1) % 4], (2 if is_selected else 1) * scale, line, clip)
        if !is_selected do continue

        // Dimensions of the south and the east side
        for side in 0 ..< 2 {
            out := linalg.normalize0(corners[side] - corners[side + 3 if side == 0 else 0])
            a   := corners[side] + out * 18 * scale
            b   := corners[side + 1] + out * 18 * scale
            ui.draw_line(ctx, corners[side], a + out * 4 * scale, scale, theme.dim, clip)
            ui.draw_line(ctx, corners[side + 1], b + out * 4 * scale, scale, theme.dim, clip)
            ui.draw_line(ctx, a, b, scale, theme.dim, clip)
            text    := fmt.tprintf("%.2f", object.size_m[side])
            text_px := ui.measure_text(ctx, 12 * scale, text)
            _ = ui.draw_text(ctx, linalg.round((a + b) * 0.5 + out * (6 * scale + text_px.x * 0.5) - text_px * 0.5), 12 * scale, theme.ink, text, clip)
        }
    }

    ball_px := BALL_RADIUS_M * 2 * px_per_m
    for pos in state.sim.pos_m {
        if state.scene.is_cut && f64(pos.z) > scene.cut_height_m do continue
        center_px := ui.canvas_px_from_world(transform, plan_from_world(SITE_ORIGIN_M + {f64(pos.x), f64(pos.y), 0}))
        ui.push_primitive(ctx, {
            pos_px = center_px - ball_px * 0.5, size_px = ball_px, radii_px = base.radii_all(ball_px * 0.5), clip_px = clip,
            fill_color = base.color_with_alpha(theme.pool_blue, 150), kind = .Rect,
        })
    }

    // Where the 3D camera stands and looks
    forward   := [2]f64{-math.sin(state.pane.camera.yaw_rad), math.cos(state.pane.camera.yaw_rad)}
    target_px := ui.canvas_px_from_world(transform, plan_from_world(state.pane.camera.target_m))
    back_px   := f32(state.pane.camera.distance_m * math.cos(state.pane.camera.pitch_rad)) * px_per_m
    look      := [2]f32{f32(forward.x), -f32(forward.y)}
    eye_px    := target_px - look * back_px
    side      := [2]f32{-look.y, look.x} * 7 * scale
    ui.draw_line(ctx, eye_px, target_px, scale, base.color_with_alpha(theme.lime_line, 120), clip, 5 * scale, 4 * scale)
    ui.draw_quad(ctx, eye_px - side, eye_px + look * 16 * scale, eye_px + side, eye_px + side, theme.lime_line, clip)
}

plan :: proc(state: ^State, k: kit.Kit) {
    ctx := k.ui
    id  := ui.id_from_string(ctx, "plan_canvas")
    sig := ui.canvas_input(ctx, id, &state.plan_view, PLAN_CANVAS)
    if sig.prev_rect.width_px > 0 && sig.prev_rect.height_px > 0 {
        if !state.plan_view.has_user_moved {
            site := plan_from_world(SITE_ORIGIN_M)
            ui.canvas_fit_world_bounds(&state.plan_view, sig.prev_rect, ctx.dpi_scale, PLAN_CANVAS, site + PLAN_MIN_M, site + PLAN_MAX_M)
        }
        transform := ui.canvas_transform_make(state.plan_view, sig.prev_rect, ctx.dpi_scale)
        if sig.pressed {
            state.plan_drags = false
            if sig.button == .Left && !state.plan_view.is_panning {
                state.selected = plan_pick(&state.scene, ui.canvas_world_from_px(transform, sig.drag_start_px))
                if object := selected_object(state); object != nil {
                    state.plan_drags         = true
                    state.plan_from_m = object.center_m
                }
            }
        }
        if object := selected_object(state); object != nil && state.plan_drags && sig.dragging {
            if linalg.length(sig.drag_total_px) >= ui.metric_drag_threshold_lp(ctx.metrics) * ctx.dpi_scale {
                moved_m := [2]f64{f64(sig.drag_total_px.x), -f64(sig.drag_total_px.y)} / transform.px_per_unit
                for axis in 0 ..< 2 {
                    object.center_m[axis] = SITE_ORIGIN_M[axis] + snap_m(state.plan_from_m[axis] + moved_m[axis] - SITE_ORIGIN_M[axis])
                }
            }
        }
    }
    if ui.box(ctx, .Row, {
        id_override      = id,
        flags            = ui.CANVAS_FLAGS,
        width            = ui.size_grow(),
        height           = ui.size_grow(),
        custom_draw      = plan_draw,
        custom_draw_data = state,
    }) {}
}

// =================================================================================================
// Panels
// =================================================================================================

model_panel :: proc(state: ^State, k: kit.Kit) {
    scene := &state.scene
    counts: [Layer]int
    for &object in scene.objects[:scene.object_count] do counts[object.layer] += 1

    for layer in Layer {
        if kit.row(k, {id = fmt.tprintf("layer_%v", layer), width = ui.size_grow(), gap_lp = 8, cross_align = .Center}) {
            is_shown := layer in scene.shown
            if kit.checkbox(k, fmt.tprintf("%v", layer), &is_shown).clicked do scene.shown ~= {layer}
            kit.spacer(k)
            kit.mono_f(k, "%d", counts[layer])
        }
    }
    kit.divider(k)
    _ = kit.checkbox(k, "Cut at height", &scene.is_cut)
    _ = kit.slider(k, "cut_height", &scene.cut_height_m, 0.3, 6.0, "%.2f m", step = 0.05)
    kit.divider(k)
    kit.paragraph(k, "3D: drag to orbit, Shift or middle drag to pan, wheel to zoom, F to frame. Plan: middle drag to pan, left drag moves an object.", .Dim)
}

props_panel :: proc(state: ^State, k: kit.Kit) {
    object := selected_object(state)
    if object == nil {
        kit.paragraph(k, "Click an object in either view.", .Dim)
        return
    }
    kit.heading(k, base.text_buf_str(&object.name), 13)
    kit.mono_f(k, "%v, %v", object.layer, object.shape)
    for axis in 0 ..< 3 {
        if kit.row(k, {id = fmt.tprintf("axis_%d", axis), width = ui.size_grow(), gap_lp = 6, cross_align = .Center}) {
            kit.mono(k, view3d_ui.AXIS_NAMES[axis])
            local_m := object.center_m[axis] - SITE_ORIGIN_M[axis] // The panel shows site coordinates
            if kit.drag(k, "pos", &local_m, -500, 500, 0.02, "%.2f", "m") do object.center_m[axis] = SITE_ORIGIN_M[axis] + local_m
            _ = kit.drag(k, "size", &object.size_m[axis], SIZE_MIN_M, 100, 0.02, "%.2f", "m")
        }
    }
    yaw_deg := math.to_degrees(object.yaw_rad)
    if kit.drag(k, "yaw", &yaw_deg, -360, 360, 0.5, "%.1f", "deg") do object.yaw_rad = math.to_radians(yaw_deg)
}

topbar :: proc(state: ^State, k: kit.Kit) {
    sim := &state.sim
    if kit.row(k, {id = "topbar", width = ui.size_grow(), height = ui.size_lp(TOPBAR_H_LP), pad_lp = {10, 0}, gap_lp = 6, cross_align = .Center}) {
        if kit.button(k, "Pause###play" if sim.is_running else "Play###play", {variant = .Primary, size = .Sm, min_width_lp = 60}).clicked {
            sim.is_running = !sim.is_running
            sim.rest_steps = 0
        }
        if kit.button(k, "Reset", {size = .Sm}).clicked do sim_reset(sim)
        kit.mono_f(k, "%5.2f s", sim.time_s)
        kit.spacer(k)

        view3d_ui.pane_buttons(&state.pane, k)
        if kit.button(k, "Frame", {size = .Sm, tooltip = "Selection or all  (F)"}).clicked do frame_selection(state)
        kit.toggle(k, "Light", &state.is_light)
    }
}

draw_pane :: proc(user_data: rawptr, k: kit.Kit, view_id: string, _: i32) -> (handled: bool, changed: bool) {
    state := cast(^State)user_data
    switch view_id {
    case "view_3d": view_3d(state, k)
    case "plan":    plan(state, k)
    case "model":   model_panel(state, k)
    case "props":   props_panel(state, k)
    case:           return false, false
    }
    return true, false
}

// Also after a GPU reset, when all that was created before is gone.
@(require_results)
gpu_init :: proc(state: ^State) -> (ok: bool) {
    gpu.shutdown(&state.gpu)
    gpu.init(&state.gpu, &state.host.rhi)               or_return
    view3d.solids_init(&state.solids, &state.gpu)       or_return
    return view3d_ui.pane_init_gpu(&state.pane, &state.gpu)
}

demo_frame :: proc(host: ^app.App, state: ^State, k: kit.Kit) {
    if state.device_generation != host.device_generation {
        state.device_generation = host.device_generation
        if !gpu_init(state) {
            app.quit(host)
            return
        }
    }
    host.theme = kit.theme_make_light() if state.is_light else kit.theme_make_dark()

    sim_advance(&state.sim, &state.scene, host.ui.dt_s)
    if state.sim.is_running do ui.request_redraw(&host.ui)

    topbar(state, k)
    gap_px := k.theme.gap_lp * host.ui.dpi_scale
    top_px := TOPBAR_H_LP * host.ui.dpi_scale
    bounds := base.Rect{gap_px, top_px, max(host.ui.viewport_size_px.x - gap_px * 2, 0), max(host.ui.viewport_size_px.y - top_px - gap_px, 0)}
    kit.spacer(k)
    kit.dock_workspace(k, &state.dock, bounds, gap_px, draw_pane, state)
}

state_init :: proc(state: ^State, host: ^app.App) -> (ok: bool) {
    state.host      = host
    state.selected  = -1
    state.move.axis = -1
    scene_init(&state.scene)
    sim_reset(&state.sim)
    state.pane.camera.yaw_rad, state.pane.camera.pitch_rad = 0.6, 0.55
    frame_selection(state)
    gpu_init(state) or_return

    kit.dock_init(&state.dock, transmute([]u8)string(VIEWS_JSON), transmute([]u8)string(WORKSPACES_JSON), WORKSPACE_ORDER[:])
    kit.dock_find_view(&state.dock, "view_3d").edge_to_edge = true
    kit.dock_find_view(&state.dock, "plan").edge_to_edge    = true
    return true
}

state_shutdown :: proc(state: ^State) {
    kit.dock_shutdown(&state.dock)
    gpu.shutdown(&state.gpu)
}

main :: proc() {
    host := new(app.App)
    defer free(host)
    if !app.init(host, {width = ui.size_lp(1440), height = ui.size_lp(820), title = "Demo: own 3D renderer in a pane", options = {.Quit_On_Escape}, devtools = .Always}) {
        fmt.eprintln("demo_viewport: app.init failed")
        return
    }
    defer app.shutdown(host)

    state := new(State)
    defer free(state)
    if !state_init(state, host) {
        fmt.eprintln("demo_viewport: no 3D renderer")
        return
    }
    defer state_shutdown(state)

    app.run(host, state, {frame = demo_frame})
}
