package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "../../framework/app"
import "../../framework/base"
import "../../framework/kit"
import "../../framework/ui"
import "../../examples/shared/gpu"
import "../../examples/shared/latest"

// =================================================================================================
// Demo: a physics simulation that does not know the UI. Air flows around a body you can drag while it runs.
//
//   solver.odin   The physics: 79 000 cells, one step in about a millisecond or less
//   worker.odin   Its thread, and how data gets in and out without anyone waiting
//   flow.hlsl     The field as a picture, straight from a buffer of cells
//   main.odin     Panes, drawing, plots. 2D: pan and zoom come from the UI's own canvas
//
// Paused, the solver thread sleeps and nothing is drawn: no CPU, no GPU.
// =================================================================================================

VIEWS_JSON :: `{"views": [
    {"id":"flow",   "title":"Wind tunnel", "group":"Views", "doc":true},
    {"id":"forces", "title":"Forces",      "group":"Views", "doc":true},
    {"id":"setup",  "title":"Setup",       "group":"Tools", "doc":false}
]}`

WORKSPACES_JSON :: `{"workspaces": {
    "Tunnel": {"t":"s", "d":"r", "w":1, "k":[
        {"t":"s", "d":"c", "w":78, "k":[
            {"t":"g", "w":68, "tabs":["flow"], "on":"flow"},
            {"t":"g", "w":32, "tabs":["forces"], "on":"forces"}
        ]},
        {"t":"g", "w":22, "tabs":["setup"], "on":"setup"}
    ]}
}}`

@(rodata)
WORKSPACE_ORDER := [?]string{"Tunnel"}

FLOW_HLSL         :: #load("flow.hlsl", string)
FLOW_CANVAS       :: ui.Canvas_Desc{lp_per_unit_min = 0.5, lp_per_unit_max = 40}
HISTORY_COUNT     :: 16_384 // Steps, power of 2
PLOT_STEP_MIN     :: 4096   // The time axis starts this long and doubles until HISTORY_COUNT
SWING_STEP_COUNT  :: 8000   // Only the last swings: the first ones are still growing
PLOT_POINT_MAX    :: 1024
PLOT_COLUMN_LP    :: f32(2)
SETTLE_STEP_COUNT :: 2000   // The start is a shock wave: not part of the plot's range
STEP_BUTTON_COUNT :: 10
RUN_FOREVER       :: max(i64)
STEPS_PER_S       :: [3]i32{250, 1000, 0}
ANGLE_MAX_DEG     :: f32(45)

Field_Mode :: enum u8 { Turning, Speed, Pressure }
@(rodata)
MODE_NAMES := [Field_Mode]string{.Turning = "Vorticity", .Speed = "Speed", .Pressure = "Pressure"}
@(rodata)
MODE_RANGES := [Field_Mode]f32{.Turning = 0.14, .Speed = 1.7, .Pressure = 1.2}

Flow_Constants :: struct #align (16) {
    origin:       [2]f32,
    cells_per_px: f32,
    range:        f32,
    grid:         [2]f32,
    mode:         u32,
    shape:        u32,
    body_pos:     [2]f32,
    body_size:    f32,
    body_cos:     f32,
    body_sin:     f32,
    _:            [3]f32,
    ground_color: [4]f32,
    calm_color:   [4]f32,
    body_color:   [4]f32,
}
#assert(size_of(Flow_Constants) == 112)

State :: struct {
    host:              ^app.App,
    worker:            Worker,
    pipeline:          gpu.Pipeline,
    cells:             gpu.Buffer,
    target:            gpu.Target,
    gpu:               gpu.State, // Below the handles: from here on the field hides the package
    device_generation: u32,
    dock:              kit.Dock_State,
    canvas:            ui.Canvas_View,

    setup:             Setup,
    sent:              Setup,
    is_sent:           bool,
    mode:              Field_Mode,
    drag_offset:       [2]f32, // From the pointer to the body's middle
    is_dragging:       bool,

    history:           [HISTORY_COUNT]Sample,
    history_count:     i64, // Ever, the newest is at (count - 1) % HISTORY_COUNT
    swing_step_count:  f32, // How long one swing of the wake takes, 0 = it does not swing

    snapshot_count:    int,
    uploaded_count:    int,
    shown:             Flow_Constants, // What the picture was made from
    shown_count:       int,
    shown_size_px:     [2]u32,
    picture_count:     int,
}

// =================================================================================================
// To and from the solver
// =================================================================================================

worker_pump :: proc(state: ^State) {
    has_new := false
    for {
        sample := base.spsc_pop(&state.worker.samples) or_break
        if sample.restart_count != state.setup.restart_count do continue // Still from before
        state.history[state.history_count % HISTORY_COUNT] = sample
        state.history_count += 1
        has_new = true
    }
    if latest.take(&state.worker.snapshots) do state.snapshot_count += 1
    if has_new do state.swing_step_count = swing_measure(state)
}

@(require_results)
history_range :: proc(state: ^State) -> (first, last: i64) {
    return max(state.history_count - HISTORY_COUNT, min(SETTLE_STEP_COUNT, state.history_count)), state.history_count
}

// Between the first and the last time the lift rises through its middle.
@(require_results)
swing_measure :: proc(state: ^State) -> (step_count: f32) {
    first, last := history_range(state)
    first        = max(first, last - SWING_STEP_COUNT)
    if last - first < SETTLE_STEP_COUNT do return 0
    low, high := max(f32), min(f32)
    for idx in first ..< last {
        lift     := state.history[idx % HISTORY_COUNT].lift
        low, high = min(low, lift), max(high, lift)
    }
    if high - low < 0.02 do return 0
    middle, is_below     := (low + high) * 0.5, false
    first_step, last_step: i64
    count                := 0
    for idx in first ..< last {
        sample := state.history[idx % HISTORY_COUNT]
        if sample.lift < middle - (high - low) * 0.1 do is_below = true
        if !is_below || sample.lift < middle do continue
        is_below = false
        if count == 0 do first_step = sample.step
        last_step = sample.step
        count    += 1
    }
    return f32(last_step - first_step) / f32(count - 1) if count >= 3 else 0
}

restart :: proc(state: ^State) {
    state.setup.restart_count += 1
    state.history_count, state.swing_step_count = 0, 0
}

@(require_results)
is_running :: proc(state: ^State) -> bool { return state.setup.run_to == RUN_FOREVER }

// =================================================================================================
// Wind tunnel. The canvas counts y down, the solver up
// =================================================================================================

flow_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
    state := cast(^State)user_data
    theme := &state.host.theme
    scale := ctx.dpi_scale
    g     := &state.gpu
    body  := state.setup.body
    if box.rect.width_px < 1 || box.rect.height_px < 1 do return

    // The picture starts on a whole pixel, so it is copied to the screen without blur
    rect      := base.Rect{math.floor(box.rect.x_px), math.floor(box.rect.y_px), math.ceil(box.rect.width_px), math.ceil(box.rect.height_px)}
    clip      := ui.canvas_clip_px(box)
    transform := ui.canvas_transform_make(state.canvas, rect, scale)
    calm      := base.color_to_f32(theme.well)
    s, c      := math.sincos(-body.angle_rad)
    constants := Flow_Constants{
        origin = {f32(transform.origin_world.x), f32(transform.origin_world.y)}, cells_per_px = f32(1 / transform.px_per_unit.x),
        range = MODE_RANGES[state.mode], grid = {GRID_W, GRID_H}, mode = u32(state.mode), shape = u32(body.shape),
        body_pos = body.pos, body_size = body.size, body_cos = c, body_sin = s,
        ground_color = base.color_to_f32(theme.ground), calm_color = calm, body_color = base.color_to_f32(theme.ink2),
    }
    size_px := [2]u32{u32(rect.width_px), u32(rect.height_px)}
    if constants != state.shown || size_px != state.shown_size_px || state.shown_count != state.snapshot_count {
        if state.uploaded_count != state.snapshot_count {
            state.uploaded_count = state.snapshot_count
            gpu.buffer_write(g, state.cells, gpu.bytes(latest.read(&state.worker.snapshots).field[:]))
        }
        if gpu.pass_begin(g, state.target, size_px, constants.ground_color) {
            gpu.set_pipeline(g, state.pipeline)
            gpu.set_constants(g, 0, &constants)
            gpu.set_storage(g, 0, state.cells)
            gpu.draw(g, 3)
            gpu.pass_end(g)
            state.shown, state.shown_size_px, state.shown_count = constants, size_px, state.snapshot_count
            state.picture_count += 1
        }
    }
    if picture, ok := gpu.target_primitive(g, state.target, rect, clip); ok do ui.push_primitive(ctx, picture)

    snapshot := latest.read(&state.worker.snapshots)
    text     := fmt.tprintf("step %d, %.0f steps/s, %.0f million cells/s, %.2f ms GPU", snapshot.step, snapshot.steps_per_s, snapshot.steps_per_s * CELL_COUNT / 1e6, gpu.pass_ms(g))
    _ = ui.draw_text(ctx, [2]f32{rect.x_px, rect.y_px} + 10 * scale, 11 * scale, theme.ink2, text, clip)

    // What is under the pointer
    at := ui.canvas_world_from_px(transform, ctx.input.mouse_pos_px)
    if ctx.hot_id == box.id && !state.is_dragging && at.x >= 0 && at.y >= 0 && at.x < GRID_W && at.y < GRID_H {
        cell := snapshot.field[(GRID_H - 1 - int(at.y)) * GRID_W + int(at.x)]
        if cell.solid == 0 {
            tip     := fmt.tprintf("speed %.2f, pressure %+.2f", linalg.length(cell.u), cell.push)
            text_px := ui.measure_text(ctx, 12 * scale, tip)
            pad_px  := [2]f32{8, 5} * scale
            tip_px  := linalg.round(ctx.input.mouse_pos_px + [2]f32{14, 16} * scale)
            tip_px.x = min(tip_px.x, clip.z - text_px.x - pad_px.x * 2)
            ui.push_primitive(ctx, {
                pos_px = tip_px, size_px = text_px + pad_px * 2, radii_px = base.radii_all(5 * scale), borders_px = base.borders_all(1), clip_px = clip,
                fill_color = theme.raised, border_color = theme.raised_edge, kind = .Rect,
            })
            _ = ui.draw_text(ctx, tip_px + pad_px, 12 * scale, theme.ink, tip, clip)
        }
    }
}

flow_pane :: proc(state: ^State, k: kit.Kit) {
    ctx := k.ui
    id  := ui.id_from_string(ctx, "flow_canvas")
    sig := ui.canvas_input(ctx, id, &state.canvas, FLOW_CANVAS)
    if sig.prev_rect.width_px > 0 && sig.prev_rect.height_px > 0 {
        if !state.canvas.has_user_moved do ui.canvas_fit_world_bounds(&state.canvas, sig.prev_rect, ctx.dpi_scale, FLOW_CANVAS, {-4, -4}, {GRID_W + 4, GRID_H + 4})
        transform := ui.canvas_transform_make(state.canvas, sig.prev_rect, ctx.dpi_scale)
        cell_at :: proc(transform: ui.Canvas_Transform, pos_px: [2]f32) -> [2]f32 {
            at := ui.canvas_world_from_px(transform, pos_px)
            return {f32(at.x), GRID_H - f32(at.y)}
        }
        body := &state.setup.body
        if sig.pressed && sig.button == .Left && !state.canvas.is_panning {
            at := cell_at(transform, sig.drag_start_px)
            state.is_dragging = body_distance(body^, at) < 4
            state.drag_offset = body.pos - at
        }
        if sig.dragging && state.is_dragging do body.pos = cell_at(transform, sig.drag_start_px + sig.drag_total_px) + state.drag_offset
        if sig.released do state.is_dragging = false
        if state.is_dragging || (sig.hovered && body_distance(body^, cell_at(transform, ctx.input.mouse_pos_px)) < 4) do ctx.desired_cursor = .Hand
    }
    if sig.focused && base.input_consume_key_press(ctx.events, .Space) do state.setup.run_to = 0 if is_running(state) else RUN_FOREVER
    if ui.box(ctx, .Row, {
        id_override = id, flags = ui.CANVAS_FLAGS, width = ui.size_grow(), height = ui.size_grow(), custom_draw = flow_draw, custom_draw_data = state,
    }) {}
}

// =================================================================================================
// Forces over time
// =================================================================================================

forces_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
    state := cast(^State)user_data
    theme := &state.host.theme
    scale := ctx.dpi_scale
    clip  := ui.canvas_clip_px(box)
    rect  := box.rect
    pad   := 14 * scale
    room  := base.Rect{rect.x_px + 46 * scale, rect.y_px + pad + 14 * scale, rect.width_px - 60 * scale, rect.height_px - pad * 2 - 14 * scale}
    if room.width_px < 40 || room.height_px < 20 do return

    first, last := history_range(state)
    low, high   := f32(0), f32(0.5)
    for idx in first ..< last {
        sample   := state.history[idx % HISTORY_COUNT]
        low, high = min(low, sample.lift, sample.drag), max(high, sample.lift, sample.drag)
    }
    y_of :: proc(room: base.Rect, low, high, value: f32) -> f32 {
        return room.y_px + room.height_px * (1 - clamp((value - low) / (high - low), -0.05, 1.05))
    }
    for value in ([3]f32{low, 0, high}) {
        y := math.round(y_of(room, low, high, value)) + 0.5
        ui.draw_line(ctx, {room.x_px, y}, {room.x_px + room.width_px, y}, 1, base.color_with_alpha(theme.dim, 110 if value == 0 else 45), clip)
        if value == 0 && low < 0 && -low < (high - low) * 0.12 do continue // No room for both numbers
        _ = ui.draw_text(ctx, linalg.round([2]f32{rect.x_px + 8 * scale, y - 6 * scale}), 11 * scale, theme.dim, fmt.tprintf("%.2f", value), clip)
    }

    // One point per column, always at the same steps: a line must not flicker while it moves
    step_count := i64(PLOT_STEP_MIN)
    for step_count < min(last, HISTORY_COUNT) do step_count *= 2
    point_count := min(int(room.width_px / (PLOT_COLUMN_LP * scale)), PLOT_POINT_MAX)
    stride      := max((step_count + i64(point_count) - 1) / i64(point_count), 1)
    CURVES      := [2]struct{name: string, color: base.Color}{{"Drag", theme.lime}, {"Lift", 0xFF_F0_A0_58}}
    text_x      := room.x_px
    for curve, curve_idx in CURVES {
        points: [PLOT_POINT_MAX + 2][2]f32
        count  := 0
        for at := (first + stride - 1) / stride * stride; at < last && count < len(points); at += stride {
            sample       := state.history[at % HISTORY_COUNT]
            points[count] = {room.x_px + room.width_px * (1 - f32(last - at) / f32(step_count)), y_of(room, low, high, sample.drag if curve_idx == 0 else sample.lift)}
            count        += 1
        }
        if count > 1 do ui.draw_polyline(ctx, points[:count], 1.5 * scale, curve.color, clip)
        newest: Sample
        if last > 0 do newest = state.history[(last - 1) % HISTORY_COUNT]
        text   := fmt.tprintf("%s %+.2f", curve.name, newest.drag if curve_idx == 0 else newest.lift)
        _       = ui.draw_text(ctx, linalg.round([2]f32{text_x, rect.y_px + 8 * scale}), 12 * scale, curve.color, text, clip)
        text_x += 110 * scale
    }
}

forces_pane :: proc(state: ^State, k: kit.Kit) {
    if ui.box(k.ui, .Row, {
        id = "forces_plot", flags = {.Clip_Children}, width = ui.size_grow(), height = ui.size_grow(), custom_draw = forces_draw, custom_draw_data = state,
    }) {}
}

// =================================================================================================
// Setup
// =================================================================================================

setup_pane :: proc(state: ^State, k: kit.Kit) {
    setup, body := &state.setup, &state.setup.body
    if kit.row(k, {id = "run", width = ui.size_grow(), gap_lp = 6, cross_align = .Center}) {
        if kit.button(k, "Pause###run" if is_running(state) else "Run###run", {variant = .Primary, size = .Sm, min_width_lp = 60}).clicked {
            setup.run_to = 0 if is_running(state) else RUN_FOREVER
        }
        if kit.button(k, "10 steps", {size = .Sm, disabled = is_running(state)}).clicked {
            setup.run_to = latest.read(&state.worker.snapshots).step + STEP_BUTTON_COUNT
        }
        if kit.button(k, "Restart", {size = .Sm}).clicked do restart(state)
    }
    steps := STEPS_PER_S
    speed := 0
    for count, idx in steps do if count == setup.steps_per_s do speed = idx
    kit.label(k, "Steps per second", .Secondary)
    if kit.segmented(k, "speed", {"250", "1000", "Max"}, &speed) do setup.steps_per_s = steps[speed]

    kit.divider(k, "Picture")
    mode := int(state.mode)
    if kit.segmented(k, "mode", {MODE_NAMES[.Turning], MODE_NAMES[.Speed], MODE_NAMES[.Pressure]}, &mode) do state.mode = Field_Mode(mode)

    kit.divider(k, "Body")
    shape := int(body.shape)
    if kit.segmented(k, "shape", {"Cylinder", "Box", "Wing"}, &shape) {
        body.shape = Shape(shape)
        body.size  = 60 if body.shape == .Wing else 22
    }
    kit.label(k, "Size in cells", .Secondary)
    _ = kit.slider(k, "size", &body.size, SIZE_MIN, SIZE_MAX, "%.0f")
    angle_deg := math.to_degrees(body.angle_rad)
    kit.label(k, "Angle", .Secondary)
    if kit.slider(k, "angle", &angle_deg, -ANGLE_MAX_DEG, ANGLE_MAX_DEG, "%.0f°") do body.angle_rad = math.to_radians(angle_deg)
    kit.label(k, "Reynolds number", .Secondary)
    _ = kit.slider(k, "reynolds", &setup.reynolds, REYNOLDS_MIN, REYNOLDS_MAX, "%.0f")

    kit.divider(k, "Measured")
    if state.swing_step_count > 0 {
        kit.mono_f(k, "Strouhal number %.3f", body.size / (WIND * state.swing_step_count))
        kit.paragraph(k, "How often the wake swings. A cylinder in open air has 0.16 to 0.2 at these Reynolds numbers.", .Dim)
    } else {
        kit.label(k, "The wake does not swing (yet)", .Dim)
    }
}

draw_pane :: proc(user_data: rawptr, k: kit.Kit, view_id: string, _: i32) -> (handled: bool, changed: bool) {
    state := cast(^State)user_data
    switch view_id {
    case "flow":   flow_pane(state, k)
    case "forces": forces_pane(state, k)
    case "setup":  setup_pane(state, k)
    case:          return false, false
    }
    return true, false
}

demo_frame :: proc(host: ^app.App, state: ^State, k: kit.Kit) {
    if state.device_generation != host.device_generation {
        state.device_generation = host.device_generation
        if !gpu_init(state) {
            app.quit(host)
            return
        }
    }
    worker_pump(state)

    gap_px := k.theme.gap_lp * host.ui.dpi_scale
    size   := host.ui.viewport_size_px
    kit.dock_workspace(k, &state.dock, {gap_px, gap_px, max(size.x - gap_px * 2, 0), max(size.y - gap_px * 2, 0)}, gap_px, draw_pane, state)

    body_fix(&state.setup.body)
    if !state.is_sent || state.setup != state.sent {
        state.sent    = state.setup
        state.is_sent = worker_send(&state.worker, state.setup)
        ui.request_redraw(&host.ui)
    }
}

@(require_results)
gpu_init :: proc(state: ^State) -> (ok: bool) {
    g := &state.gpu
    gpu.shutdown(g)
    gpu.init(g, &state.host.rhi) or_return
    state.pipeline = gpu.pipeline_create(g, {name = "flow.hlsl", source = FLOW_HLSL, vs_entry = "vs_flow", ps_entry = "ps_flow", cull = .None, depth = .Off}) or_return
    state.cells    = gpu.buffer_create(g, {kind = .Storage, size_bytes = CELL_COUNT * size_of(Field_Cell), stride_bytes = size_of(Field_Cell), is_dynamic = true}) or_return
    state.target   = gpu.target_create(g, 1) or_return // One sample: there are no edges in it
    state.uploaded_count, state.shown_count = -1, -1
    return true
}

state_init :: proc(state: ^State, host: ^app.App) -> (ok: bool) {
    state.host  = host
    state.setup = {body = {pos = {96, GRID_H * 0.5 + 0.3}, size = 22, shape = .Cylinder}, reynolds = 160, steps_per_s = 1000, run_to = RUN_FOREVER}
    gpu_init(state) or_return
    kit.dock_init(&state.dock, transmute([]u8)string(VIEWS_JSON), transmute([]u8)string(WORKSPACES_JSON), WORKSPACE_ORDER[:])
    kit.dock_find_view(&state.dock, "flow").edge_to_edge   = true
    kit.dock_find_view(&state.dock, "forces").edge_to_edge = true
    worker_init(&state.worker, host)
    return true
}

state_shutdown :: proc(state: ^State) {
    worker_shutdown(&state.worker)
    kit.dock_shutdown(&state.dock)
    gpu.shutdown(&state.gpu)
}

main :: proc() {
    host := new(app.App)
    defer free(host)
    if !app.init(host, {width = ui.size_lp(1440), height = ui.size_lp(840), title = "Demo: wind tunnel", options = {.Quit_On_Escape}, devtools = .Always}) {
        fmt.eprintln("demo_flow: app.init failed")
        return
    }
    defer app.shutdown(host)

    state := new(State)
    defer free(state)
    if !state_init(state, host) {
        fmt.eprintln("demo_flow: no GPU renderer")
        return
    }
    defer state_shutdown(state)

    app.run(host, state, {frame = demo_frame})
}
