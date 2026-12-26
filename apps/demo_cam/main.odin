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
import "../../examples/shared/view3d"
import "../../examples/shared/view3d_ui"

// =================================================================================================
// Demo: CAD and CAM. A few numbers make a part, its toolpath, and the metal that the tool leaves behind.
//
//   Sketch    2D: the UI's own shapes, dimensions to drag
//   3D view   Three pipelines of its own (cam.hlsl): the exact part without a mesh, the stock as a height field,
//             and the toolpath as lines. They share one depth buffer with the tool and the grid from view3d
//   G-code    One row per move. Click one: the stock shows how far it got by then
//
//   part.odin   Part -> Path -> Stock, without UI and GPU
//   worker.odin The slow half, the stock, on its own thread
//   main.odin   Panes and drawing. The unit is the millimetre, also in view3d
// =================================================================================================

VIEWS_JSON :: `{"views": [
    {"id":"sketch",  "title":"Sketch",  "group":"Views", "doc":true},
    {"id":"view_3d", "title":"3D view", "group":"Views", "doc":true},
    {"id":"sizes",   "title":"Part and tool", "group":"Tools", "doc":false},
    {"id":"gcode",   "title":"G-code",  "group":"Tools", "doc":false}
]}`

WORKSPACES_JSON :: `{"workspaces": {
    "Mill": {"t":"s", "d":"r", "w":1, "k":[
        {"t":"g", "w":33, "tabs":["sketch"], "on":"sketch"},
        {"t":"g", "w":45, "tabs":["view_3d"], "on":"view_3d"},
        {"t":"s", "d":"c", "w":22, "k":[
            {"t":"g", "w":58, "tabs":["sizes"], "on":"sizes"},
            {"t":"g", "w":42, "tabs":["gcode"], "on":"gcode"}
        ]}
    ]}
}}`

@(rodata)
WORKSPACE_ORDER := [?]string{"Mill"}

TOPBAR_H_LP    :: f32(40)
UNDO_STEP_MAX  :: 512
SNAP_MM        :: f32(1)
GRAB_LP        :: f32(10)
SKETCH_CANVAS  :: ui.Canvas_Desc{lp_per_unit_min = 0.5, lp_per_unit_max = 200}
FLUTE_MM       :: f32(22)
SHANK_MM       :: f32(18)
PART_COLOR     :: [4]f32{0.74, 0.77, 0.80, 1}
PLAY_SPEEDS    :: [3]f32{10, 60, 300}
CAM_HLSL       :: view3d.SOLIDS_HLSL + #load("cam.hlsl", string)

@(rodata)
OPERATION_NAMES := [Operation]string{.Face = "Face", .Pocket = "Pocket", .Bore = "Bore", .Holes = "Holes", .Contour = "Contour"}
@(rodata)
OPERATION_COLORS := [Operation]base.Color{ // 0xAABBGGRR
    .Face = 0xFF_C8_B4_6A, .Pocket = 0xFF_4C_C0_F0, .Bore = 0xFF_E0_80_C0, .Holes = 0xFF_78_D0_80, .Contour = 0xFF_5A_78_F0,
}

Path_Vertex :: struct {
    pos_mm: [3]f32,
    at_s:   f32,
    color:  base.Color,
}
#assert(size_of(Path_Vertex) == 20)

Cam_Constants :: struct #align (16) {
    part_size:    [3]f32,
    corner:       f32,
    pocket_size:  [3]f32,
    pocket_round: f32,
    eye_mm:       [3]f32,
    bore_radius:  f32,
    hole_radius:  f32,
    hole_inset:   f32,
    time_s:       f32,
    px_per_unit:  f32,
    right_half:   [4]f32,
    up_half:      [4]f32,
    stock_low:    [2]f32,
    stock_cell:   f32,
    stock_top:    f32,
    stock_count:  [2]u32,
    stock_stride: [2]u32,
    part_color:   [4]f32,
}
#assert(size_of(Cam_Constants) == 144)

// What the mouse can take in the sketch
Grip :: enum u8 { None, Length, Width, Corner, Pocket_Length, Pocket_Width, Bore, Hole_Inset, Hole }

Setup :: struct {
    part: Part,
    tool: Tool,
}

State :: struct {
    host:              ^app.App,
    solids:            view3d.Solids,
    batch:             view3d.Batch,
    part_pipeline:     gpu.Pipeline,
    stock_pipeline:    gpu.Pipeline,
    path_pipeline:     gpu.Pipeline,
    stock_cells:       gpu.Buffer,
    stock_indices:     gpu.Buffer,
    path_vertices:     gpu.Buffer,
    gpu:               gpu.State, // Below the handles: from here on the field hides the package
    stock_uploaded:    u32, // machined_count
    path_uploaded:     u32,
    pane:              view3d_ui.Pane,
    device_generation: u32,
    dock:              kit.Dock_State,
    sketch_view:       ui.Canvas_View,
    table:             kit.Table_State,

    setup:             Setup, // What is edited
    made:              Setup, // What path and stock were made from
    undo:              base.Undo_Tree(Setup),
    path:              Path,
    worker:            Worker,
    machined_count:    u32, // Results taken from it
    sent:              Job,

    time_s:            f32,
    is_playing:        bool,
    speed:             int,
    shows_stock:       bool,
    shows_path:        bool,
    grip:              Grip,
}

// =================================================================================================
// Part -> path -> stock, only when something changed
// =================================================================================================

job_update :: proc(state: ^State) {
    part_fix(&state.setup.part)
    if state.setup != state.made {
        old_s := path_duration_s(&state.path)
        path_make(&state.path, &state.setup.part, state.setup.tool)
        state.made   = state.setup
        state.time_s = path_duration_s(&state.path) * (state.time_s / old_s if old_s > 0 else 1)
    }
    state.time_s = clamp(state.time_s, 0, path_duration_s(&state.path))

    // Only while it is on screen
    if latest.take(&state.worker.results) do state.machined_count += 1
    if job := (Job{state.setup, state.time_s}); state.shows_stock && job != state.sent {
        if worker_send(&state.worker, job) do state.sent = job
        else                               do ui.request_redraw(&state.host.ui)
    }

    // Undo: one step per finished change, wherever it came from
    is_busy := state.host.input.mouse_down != {} || state.host.ui.text_input_active
    if !is_busy && state.setup != state.undo.nodes[state.undo.head].payload do base.undo_tree_push(&state.undo, state.setup, 0)
}

setup_undo :: proc(state: ^State, forward: bool) {
    if forward {
        if _, ok := base.undo_tree_step_redo(&state.undo); !ok do return
    } else {
        if state.undo.nodes[state.undo.head].parent == base.UNDO_NODE_SENTINEL do return
        _, _ = base.undo_tree_step_undo(&state.undo)
    }
    state.setup = state.undo.nodes[state.undo.head].payload
    ui.request_redraw(&state.host.ui)
}

// =================================================================================================
// Sketch: the canvas looks at (x, -y), because its y points down
// =================================================================================================

@(require_results)
grip_pos_mm :: proc(part: ^Part, grip: Grip) -> [2]f32 {
    half := part.size_mm.xy * 0.5
    R    :: math.SQRT_TWO * 0.5
    switch grip {
    case .None:
    case .Length:        return {half.x, 0}
    case .Width:         return {0, half.y}
    case .Corner:        return {half.x - part.corner_mm * (1 - R), -half.y + part.corner_mm * (1 - R)}
    case .Pocket_Length: return {part.pocket_mm.x * 0.5, 0}
    case .Pocket_Width:  return {0, part.pocket_mm.y * 0.5}
    case .Bore:          return {-R, R} * part.bore_mm * 0.5
    case .Hole_Inset:    return half - part.hole_inset_mm
    case .Hole:          return {-half.x + part.hole_inset_mm + part.hole_mm * 0.5, half.y - part.hole_inset_mm}
    }
    return {}
}

@(require_results)
grip_text :: proc(part: ^Part, grip: Grip) -> string {
    switch grip {
    case .None:
    case .Length:        return fmt.tprintf("%.0f", part.size_mm.x)
    case .Width:         return fmt.tprintf("%.0f", part.size_mm.y)
    case .Corner:        return fmt.tprintf("R%.0f", part.corner_mm)
    case .Pocket_Length: return fmt.tprintf("%.0f", part.pocket_mm.x)
    case .Pocket_Width:  return fmt.tprintf("%.0f", part.pocket_mm.y)
    case .Bore:          return fmt.tprintf("Ø%.0f", part.bore_mm)
    case .Hole_Inset:    return fmt.tprintf("inset %.0f", part.hole_inset_mm)
    case .Hole:          return fmt.tprintf("4x Ø%.0f", part.hole_mm)
    }
    return ""
}

grip_drag :: proc(part: ^Part, grip: Grip, at_mm: [2]f32) {
    snap :: proc(value: f32) -> f32 { return math.round(value / SNAP_MM) * SNAP_MM }
    half := part.size_mm.xy * 0.5
    switch grip {
    case .None:
    case .Length:        part.size_mm.x    = snap(abs(at_mm.x) * 2)
    case .Width:         part.size_mm.y    = snap(abs(at_mm.y) * 2)
    case .Corner:        part.corner_mm    = snap(max(half.x - at_mm.x, half.y + at_mm.y, 0) / (1 - math.SQRT_TWO * 0.5))
    case .Pocket_Length: part.pocket_mm.x  = snap(abs(at_mm.x) * 2)
    case .Pocket_Width:  part.pocket_mm.y  = snap(abs(at_mm.y) * 2)
    case .Bore:          part.bore_mm      = snap(linalg.length(at_mm) * 2)
    case .Hole_Inset:    part.hole_inset_mm = snap(min(half.x - at_mm.x, half.y - at_mm.y))
    case .Hole:          part.hole_mm      = snap(linalg.length(at_mm - {-half.x + part.hole_inset_mm, half.y - part.hole_inset_mm}) * 2)
    }
}

@(require_results)
sketch_px :: proc(transform: ui.Canvas_Transform, at_mm: [2]f32) -> [2]f32 {
    return ui.canvas_px_from_world(transform, {f64(at_mm.x), -f64(at_mm.y)})
}

@(require_results)
grip_at :: proc(state: ^State, transform: ui.Canvas_Transform, pos_px: [2]f32) -> (nearest: Grip) {
    best_px := GRAB_LP * state.host.ui.dpi_scale
    for grip in Grip {
        if grip == .None do continue
        away_px := linalg.length(sketch_px(transform, grip_pos_mm(&state.setup.part, grip)) - pos_px)
        if away_px < best_px do best_px, nearest = away_px, grip
    }
    return nearest
}

sketch_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
    state     := cast(^State)user_data
    part      := &state.setup.part
    theme     := &state.host.theme
    scale     := ctx.dpi_scale
    clip      := ui.canvas_clip_px(box)
    transform := ui.canvas_transform_make(state.sketch_view, box.rect, scale)
    px_per_mm := f32(transform.px_per_unit.x)

    round_rect :: proc(ctx: ^ui.State, transform: ui.Canvas_Transform, center, size: [2]f32, radius: f32, fill, line: base.Color, clip: [4]f32) {
        if size.x <= 0 || size.y <= 0 do return
        px_per_mm := f32(transform.px_per_unit.x)
        ui.push_primitive(ctx, {
            pos_px = sketch_px(transform, center) - size * 0.5 * px_per_mm, size_px = size * px_per_mm, radii_px = base.radii_all(radius * px_per_mm),
            borders_px = base.borders_all(1.5 * ctx.dpi_scale), clip_px = clip, fill_color = fill, border_color = line, kind = .Rect,
        })
    }
    half := part.size_mm.xy * 0.5
    round_rect(ctx, transform, {}, part.size_mm.xy + STOCK_MARGIN_MM * 2, 0, 0, base.color_with_alpha(theme.dim, 90), clip)
    round_rect(ctx, transform, {}, part.size_mm.xy, part.corner_mm, theme.face2, theme.ink, clip)
    round_rect(ctx, transform, {}, part.pocket_mm.xy, part.pocket_round_mm, theme.well2, theme.ink2, clip)
    round_rect(ctx, transform, {}, part.bore_mm, part.bore_mm * 0.5, theme.well, theme.ink, clip)
    for sign in ([4][2]f32{{-1, -1}, {1, -1}, {1, 1}, {-1, 1}}) {
        round_rect(ctx, transform, sign * (half - part.hole_inset_mm), part.hole_mm, part.hole_mm * 0.5, theme.well, theme.ink, clip)
    }

    // Center lines
    for axis in 0 ..< 2 {
        end: [2]f32
        end[axis] = half[axis] + 8
        ui.draw_line(ctx, sketch_px(transform, -end), sketch_px(transform, end), scale, base.color_with_alpha(theme.dim, 140), clip, 14 * scale, 5 * scale)
    }

    // Length below, width on the left, both away from the stock
    dimension :: proc(ctx: ^ui.State, theme: ^kit.Theme, a, b, out: [2]f32, text: string, clip: [4]f32) {
        scale := ctx.dpi_scale
        away  := out * 30 * scale
        ui.draw_line(ctx, a + out * 6 * scale, a + away + out * 5 * scale, scale, theme.dim, clip)
        ui.draw_line(ctx, b + out * 6 * scale, b + away + out * 5 * scale, scale, theme.dim, clip)
        ui.draw_line(ctx, a + away, b + away, scale, theme.ink2, clip)
        along := linalg.normalize0(b - a)
        for end in ([2][2][2]f32{{a + away, along}, {b + away, -along}}) {
            side := [2]f32{-along.y, along.x} * 3 * scale
            ui.draw_quad(ctx, end[0], end[0] + end[1] * 9 * scale + side, end[0] + end[1] * 9 * scale - side, end[0], theme.ink2, clip)
        }
        text_px := ui.measure_text(ctx, 13 * scale, text)
        at_px   := (a + b) * 0.5 + away + out * (text_px * 0.5 + 5 * scale) - text_px * 0.5
        _ = ui.draw_text(ctx, linalg.round(at_px), 13 * scale, theme.ink, text, clip)
    }
    dimension(ctx, theme, sketch_px(transform, {-half.x, -half.y}), sketch_px(transform, {half.x, -half.y}), {0, 1}, grip_text(part, .Length), clip)
    dimension(ctx, theme, sketch_px(transform, {-half.x, -half.y}), sketch_px(transform, {-half.x, half.y}), {-1, 0}, grip_text(part, .Width), clip)

    // Grips, and the name of the one in use
    hot := state.grip if state.grip != .None else grip_at(state, transform, ctx.input.mouse_pos_px)
    for grip in Grip {
        if grip == .None do continue
        at_px  := sketch_px(transform, grip_pos_mm(part, grip))
        radius := (5 if grip == hot else 3.5) * scale
        ui.push_primitive(ctx, {
            pos_px = at_px - radius, size_px = radius * 2, radii_px = base.radii_all(radius), borders_px = base.borders_all(scale), clip_px = clip,
            fill_color = theme.lime if grip == hot else theme.lime_line, border_color = theme.well, kind = .Rect,
        })
        if grip == .Length || grip == .Width do continue // Have their dimension lines
        text     := grip_text(part, grip)
        away_px  := [2]f32{9 * scale + (part.hole_mm * 0.5 * px_per_mm if grip == .Hole_Inset else 0), -7 * scale}
        _ = ui.draw_text(ctx, linalg.round(at_px + away_px), 12 * scale, theme.ink if grip == hot else theme.ink2, text, clip)
    }

    // The tool from above
    tool_px := state.setup.tool.diameter_mm * px_per_mm
    at_px   := sketch_px(transform, path_tool_at(&state.path, path_find(&state.path, state.time_s), state.time_s).xy)
    ui.push_primitive(ctx, {
        pos_px = at_px - tool_px * 0.5, size_px = tool_px, radii_px = base.radii_all(tool_px * 0.5), borders_px = base.borders_all(1.5 * scale), clip_px = clip,
        fill_color = base.color_with_alpha(theme.lime, 40), border_color = theme.lime_line, kind = .Rect,
    })
}

sketch :: proc(state: ^State, k: kit.Kit) {
    ctx := k.ui
    id  := ui.id_from_string(ctx, "sketch_canvas")
    sig := ui.canvas_input(ctx, id, &state.sketch_view, SKETCH_CANVAS)
    if sig.prev_rect.width_px > 0 && sig.prev_rect.height_px > 0 {
        if !state.sketch_view.has_user_moved && state.grip == .None {
            half := state.setup.part.size_mm.xy * 0.5
            room := [2]f64{f64(half.x) + 22, f64(half.y) + 20}
            ui.canvas_fit_world_bounds(&state.sketch_view, sig.prev_rect, ctx.dpi_scale, SKETCH_CANVAS, -room, room)
        }
        transform := ui.canvas_transform_make(state.sketch_view, sig.prev_rect, ctx.dpi_scale)
        if sig.pressed && sig.button == .Left && !state.sketch_view.is_panning do state.grip = grip_at(state, transform, sig.drag_start_px)
        if sig.dragging && state.grip != .None {
            at := ui.canvas_world_from_px(transform, sig.drag_start_px + sig.drag_total_px)
            grip_drag(&state.setup.part, state.grip, {f32(at.x), -f32(at.y)})
            part_fix(&state.setup.part)
        }
        if state.grip != .None || (sig.hovered && grip_at(state, transform, ctx.input.mouse_pos_px) != .None) do ctx.desired_cursor = .Hand
        if sig.released do state.grip = .None
    }
    if ui.box(ctx, .Row, {
        id_override = id, flags = ui.CANVAS_FLAGS, width = ui.size_grow(), height = ui.size_grow(), custom_draw = sketch_draw, custom_draw_data = state,
    }) {}
}

// =================================================================================================
// 3D view
// =================================================================================================

// Only what changed since the last picture goes to the GPU.
buffers_upload :: proc(state: ^State) {
    g := &state.gpu
    if state.shows_stock && state.stock_uploaded != state.machined_count {
        state.stock_uploaded = state.machined_count
        gpu.buffer_write(g, state.stock_cells, gpu.bytes(latest.read(&state.worker.results).heights_mm[:]))
    }
    if state.path_uploaded != state.path.revision {
        state.path_uploaded = state.path.revision
        vertices := make([]Path_Vertex, state.path.count * 2, context.temp_allocator)
        from     := [3]f32{0, 0, state.path.safe_mm}
        for move, idx in state.path.moves[:state.path.count] {
            color := base.color_with_alpha(OPERATION_COLORS[move.op], 60 if move.kind == .Rapid else 230)
            start := state.path.moves[idx - 1].end_s if idx > 0 else 0
            vertices[idx * 2], vertices[idx * 2 + 1] = {from, start, color}, {move.to_mm, move.end_s, color}
            from = move.to_mm
        }
        gpu.buffer_write(g, state.path_vertices, gpu.bytes(vertices))
    }
    view3d.batch_upload(&state.solids, g, &state.batch)
}

view_3d_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
    state   := cast(^State)user_data
    theme   := &state.host.theme
    pane, g := &state.pane, &state.gpu
    view, clip, ok := view3d_ui.pane_view(pane, box)
    if !ok do return

    // The stock can be a drag step behind the sketch. Everything that belongs to it comes from its own setup
    machined    := latest.read(&state.worker.results)
    shows_stock := state.shows_stock && machined.cell_mm > 0 // Nothing before the first result
    part        := &machined.job.setup.part if shows_stock else &state.setup.part

    constants := view3d.view_constants(view, 1500)
    constants.grid_color = base.color_to_f32(theme.faint)
    if shows_stock do constants.ground_rel_m -= 0.02 // Under the stock's own floor
    right, up := view.right * view.half_size.x, view.up * view.half_size.y
    cam := Cam_Constants{
        part_size = part.size_mm, corner = part.corner_mm, pocket_size = part.pocket_mm, pocket_round = part.pocket_round_mm,
        eye_mm = {f32(view.eye_m.x), f32(view.eye_m.y), f32(view.eye_m.z)},
        bore_radius = part.bore_mm * 0.5, hole_radius = part.hole_mm * 0.5, hole_inset = part.hole_inset_mm,
        time_s = state.time_s, px_per_unit = f32(f64(view.rect.height_px) * 0.5 / view.half_size.y),
        right_half = {f32(right.x), f32(right.y), f32(right.z), 0}, up_half = {f32(up.x), f32(up.y), f32(up.z), 0},
        stock_low = machined.low_mm, stock_cell = machined.cell_mm, stock_top = machined.top_mm,
        stock_count = {u32(machined.count.x), u32(machined.count.y)}, stock_stride = {STOCK_NX, STOCK_NY},
        part_color = PART_COLOR,
    }
    view3d.batch_reset(&state.batch)
    if shows_stock {
        tool, d := machined.tool_mm, machined.job.setup.tool.diameter_mm
        at      := [3]f64{f64(tool.x), f64(tool.y), f64(tool.z)}
        view3d.batch_push(&state.batch, view, .Cylinder, at + {0, 0, f64(FLUTE_MM) * 0.5}, {d, d, FLUTE_MM}, 0xFF_60_B8_E8)
        view3d.batch_push(&state.batch, view, .Cylinder, at + {0, 0, f64(FLUTE_MM + SHANK_MM * 0.5)}, {d + 14, d + 14, SHANK_MM}, 0xFF_78_70_68)
    }

    hash := view3d.picture_hash(gpu.bytes_of(&constants), &state.batch, u64(theme.well))
    hash  = view3d.picture_hash(gpu.bytes_of(&cam), nil, hash)
    seen := [4]u32{state.machined_count if shows_stock else 0, state.path.revision, u32(state.shows_path), u32(shows_stock)}
    hash  = view3d.picture_hash(gpu.bytes_of(&seen), nil, hash)
    if view3d_ui.pane_needs_picture(pane, view, hash) {
        buffers_upload(state)
        if gpu.pass_begin(g, pane.target, view3d_ui.pane_size_px(view), base.color_to_f32(theme.well)) {
            defer gpu.pass_end(g)
            gpu.set_constants(g, 0, &constants)
            gpu.set_constants(g, 1, &cam)
            if shows_stock {
                gpu.set_pipeline(g, state.stock_pipeline)
                gpu.set_storage(g, 0, state.stock_cells)
                gpu.set_index_buffer(g, state.stock_indices)
                gpu.draw_indexed(g, (STOCK_NX + 1) * (STOCK_NY + 1) * 6)
                view3d.batch_draw(&state.solids, g, &state.batch, state.solids.solid, &state.solids.solid_meshes)
                view3d.batch_draw(&state.solids, g, &state.batch, state.solids.edge, &state.solids.edge_meshes)
            } else {
                gpu.set_pipeline(g, state.part_pipeline)
                gpu.draw(g, 3)
            }
            view3d.grid_draw(&state.solids, g)
            if state.shows_path {
                gpu.set_pipeline(g, state.path_pipeline)
                gpu.set_vertex_buffer(g, 0, state.path_vertices)
                gpu.draw(g, u32(state.path.count) * 2)
            }
        }
    }
    view3d_ui.pane_show(pane, ctx, g, view, clip)
    view3d_ui.corner_axes_draw(ctx, theme, view, clip)

    scale := ctx.dpi_scale
    at_px := [2]f32{view.rect.x_px, view.rect.y_px} + 10 * scale
    text  := fmt.tprintf("%.2f ms GPU, picture %d", gpu.pass_ms(g), pane.picture_count)
    _ = ui.draw_text(ctx, at_px, 11 * scale, theme.dim, text, clip)
    if state.shows_path do for name, op in OPERATION_NAMES {
        at_px.y += 17 * scale
        ui.draw_line(ctx, at_px + [2]f32{0, 7} * scale, at_px + [2]f32{14, 7} * scale, 3 * scale, OPERATION_COLORS[op], clip)
        _ = ui.draw_text(ctx, at_px + [2]f32{20, 0} * scale, 11 * scale, theme.ink2, name, clip)
    }
}

view_3d :: proc(state: ^State, k: kit.Kit) {
    id    := ui.id_from_string(k.ui, "view_3d_canvas")
    input := view3d_ui.pane_input(&state.pane, k.ui, id)
    if input.sig.focused && base.input_consume_key_press(k.ui.events, .F) do frame_part(state)
    view3d_ui.pane_box(k, id, view_3d_draw, state)
}

frame_part :: proc(state: ^State) {
    size := state.setup.part.size_mm
    view3d_ui.pane_frame(&state.pane, {0, 0, f64(size.z) * 0.5}, f64(linalg.length(size)) * 0.56)
    ui.request_redraw(&state.host.ui)
}

// =================================================================================================
// Panels
// =================================================================================================

number_row :: proc(k: kit.Kit, label: string, value: ^f32, min_val, max_val: f32, unit := "mm", speed := 0.05, format := "%.1f") {
    if kit.row(k, {id = label, width = ui.size_grow(), gap_lp = 8, cross_align = .Center}) {
        if kit.row(k, {id = "name", width = ui.size_lp(112)}) do kit.label(k, label, .Secondary)
        _ = kit.drag(k, "value", value, min_val, max_val, speed, format, unit)
    }
}

sizes_panel :: proc(state: ^State, k: kit.Kit) {
    part, tool := &state.setup.part, &state.setup.tool
    number_row(k, "Length", &part.size_mm.x, 30, 200)
    number_row(k, "Width", &part.size_mm.y, 30, 200)
    number_row(k, "Height", &part.size_mm.z, 5, 60)
    number_row(k, "Corner radius", &part.corner_mm, 0, 100)
    number_row(k, "Pocket length", &part.pocket_mm.x, 0, 200)
    number_row(k, "Pocket width", &part.pocket_mm.y, 0, 200)
    number_row(k, "Pocket depth", &part.pocket_mm.z, 0, 60)
    number_row(k, "Pocket radius", &part.pocket_round_mm, 0, 100)
    number_row(k, "Bore", &part.bore_mm, 0, 200)
    number_row(k, "Holes", &part.hole_mm, 0, 50)
    kit.divider(k, "Tool")
    number_row(k, "Diameter", &tool.diameter_mm, 2, 20)
    number_row(k, "Step down", &tool.step_down_mm, 0.5, 20)
    number_row(k, "Step over", &tool.step_over_pct, 10, 80, "pct", 0.2, "%.0f")
    number_row(k, "Feed", &tool.feed_mm_min, 50, 6000, "mm/min", 5, "%.0f")
    kit.divider(k)
    kit.mono_f(k, "%d moves, %.1f m of cutting", state.path.count, state.path.cut_mm / 1000)
    if state.path.is_full do kit.badge(k, "Path too long, the rest is missing", .Danger)
    machined := latest.read(&state.worker.results)
    if !state.shows_stock || !machined.is_judged || machined.job != state.sent do return
    // Smaller than the tool can reach, as in a real shop: the pocket's corners, or holes under the tool's size
    if machined.left_mm3 > 1 do kit.badge(k, fmt.tprintf("%.0f mm3 not reached (blue)", machined.left_mm3), .Warn)
    if machined.lost_mm3 > 1 do kit.badge(k, fmt.tprintf("%.0f mm3 too much (red)", machined.lost_mm3), .Danger)
    if machined.left_mm3 <= 1 && machined.lost_mm3 <= 1 do kit.badge(k, "Matches the part", .Success)
}

gcode_panel :: proc(state: ^State, k: kit.Kit) {
    table, path := &state.table, &state.path
    current     := path_find(path, state.time_s)
    if state.is_playing do _ = kit.list_show_row(k.ui, table.body_id, current, path.count, table.active_row_h_lp, 2)
    if kit.table(k, "gcode_table", table, path.count, {flags = {.No_Zebra, .Hide_Header}}) {
        for row_idx in table.range.first_row ..< table.range.last_row { // Only the rows on screen are ever written out
            move := path.moves[row_idx]
            if kit.table_row(k, table, row_idx, row_idx == current) {
                kit.table_cell_f(k, table, 0, "%d", (row_idx + 1) * 10, tone = .Dim, mono = true)
                kit.table_cell_f(k, table, 1, "G%d X%.2f Y%.2f Z%.2f", 0 if move.kind == .Rapid else 1, move.to_mm.x, move.to_mm.y, move.to_mm.z, mono = true, tone = .Dim if move.kind == .Rapid else .Primary)
                kit.table_cell(k, table, 2, OPERATION_NAMES[move.op], tone = .Secondary)
            }
        }
    }
    if table.clicked_row >= 0 {
        state.time_s     = path.moves[table.clicked_row].end_s
        state.is_playing = false
        ui.request_redraw(k.ui)
    }
}

topbar :: proc(state: ^State, k: kit.Kit) {
    if kit.row(k, {id = "topbar", width = ui.size_grow(), height = ui.size_lp(TOPBAR_H_LP), pad_lp = {10, 0}, gap_lp = 8, cross_align = .Center}) {
        shown := int(state.shows_stock)
        if kit.segmented(k, "shown", {"Part", "Machining"}, &shown) do state.shows_stock = shown == 1
        kit.toggle(k, "Path", &state.shows_path)
        if kit.button(k, "Pause###play" if state.is_playing else "Run###play", {variant = .Primary, size = .Sm, min_width_lp = 60}).clicked {
            state.is_playing = !state.is_playing
            if state.is_playing && state.time_s >= path_duration_s(&state.path) do state.time_s = 0
            state.shows_stock = true
        }
        _ = kit.segmented(k, "speed", {"10x", "60x", "300x"}, &state.speed)
        if kit.slider(k, "time", &state.time_s, 0, path_duration_s(&state.path), "%.0f s", width = ui.size_grow()) {
            state.is_playing, state.shows_stock = false, true
        }
        kit.mono_f(k, "of %.0f s", path_duration_s(&state.path))
        view3d_ui.pane_buttons(&state.pane, k)
    }
}

draw_pane :: proc(user_data: rawptr, k: kit.Kit, view_id: string, _: i32) -> (handled: bool, changed: bool) {
    state := cast(^State)user_data
    switch view_id {
    case "sketch":  sketch(state, k)
    case "view_3d": view_3d(state, k)
    case "sizes":   sizes_panel(state, k)
    case "gcode":   gcode_panel(state, k)
    case:           return false, false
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
    if state.is_playing {
        speeds       := PLAY_SPEEDS
        state.time_s += host.ui.dt_s * speeds[state.speed]
        if state.time_s >= path_duration_s(&state.path) do state.is_playing = false
        ui.request_redraw(&host.ui)
    }
    topbar(state, k)
    gap_px := k.theme.gap_lp * host.ui.dpi_scale
    top_px := TOPBAR_H_LP * host.ui.dpi_scale
    bounds := base.Rect{gap_px, top_px, max(host.ui.viewport_size_px.x - gap_px * 2, 0), max(host.ui.viewport_size_px.y - top_px - gap_px, 0)}
    kit.spacer(k)
    kit.dock_workspace(k, &state.dock, bounds, gap_px, draw_pane, state)

    if base.input_consume_key_press(&host.os.events, .Z, {.Ctrl}, allow_repeat = true) do setup_undo(state, false)
    if base.input_consume_key_press(&host.os.events, .Y, {.Ctrl}, allow_repeat = true) do setup_undo(state, true)
    job_update(state) // Last, so this frame's custom draws already show the new part
}

@(require_results)
gpu_init :: proc(state: ^State) -> (ok: bool) {
    g := &state.gpu
    gpu.shutdown(g)
    gpu.init(g, &state.host.rhi)          or_return
    view3d.solids_init(&state.solids, g)  or_return
    view3d_ui.pane_init_gpu(&state.pane, g) or_return

    desc := gpu.Pipeline_Desc{name = "cam.hlsl", source = CAM_HLSL, cull = .None}
    desc.vs_entry, desc.ps_entry = "vs_part", "ps_part"
    state.part_pipeline  = gpu.pipeline_create(g, desc) or_return
    desc.vs_entry, desc.ps_entry = "vs_stock", "ps_stock"
    state.stock_pipeline = gpu.pipeline_create(g, desc) or_return
    state.path_pipeline  = gpu.pipeline_create(g, {
        name = "cam.hlsl", source = CAM_HLSL, vs_entry = "vs_path", ps_entry = "ps_path", topology = .Lines, cull = .None, depth = .Test, blend = .Alpha,
        attributes = {
            {.F32x3, 0, u32(offset_of(Path_Vertex, pos_mm))},
            {.F32, 0, u32(offset_of(Path_Vertex, at_s))},
            {.Unorm8x4, 0, u32(offset_of(Path_Vertex, color))},
        },
        slots = {0 = {stride_bytes = size_of(Path_Vertex)}},
    }) or_return

    // Two triangles between any four neighbours, with one more row all around for the walls
    ROW :: STOCK_NX + 2
    indices := make([]u32, (STOCK_NX + 1) * (STOCK_NY + 1) * 6, context.temp_allocator)
    next    := 0
    for y in u32(0) ..= STOCK_NY do for x in u32(0) ..= STOCK_NX {
        corner := y * ROW + x
        for index in ([6]u32{corner, corner + 1, corner + ROW + 1, corner, corner + ROW + 1, corner + ROW}) {
            indices[next] = index
            next += 1
        }
    }
    state.stock_indices = gpu.buffer_create(g, {kind = .Index, size_bytes = u32(len(indices) * size_of(u32)), data = gpu.bytes(indices)}) or_return
    state.stock_cells   = gpu.buffer_create(g, {kind = .Storage, size_bytes = STOCK_NX * STOCK_NY * size_of(f32), stride_bytes = size_of(f32), is_dynamic = true}) or_return
    state.path_vertices = gpu.buffer_create(g, {size_bytes = MOVE_COUNT_MAX * 2 * size_of(Path_Vertex)}) or_return
    state.stock_uploaded, state.path_uploaded = max(u32), max(u32)
    return true
}

state_init :: proc(state: ^State, host: ^app.App) -> (ok: bool) {
    state.host  = host
    state.setup = {PART_DEFAULT, TOOL_DEFAULT}
    state.speed = 1
    state.shows_path = true
    base.undo_tree_init(&state.undo, UNDO_STEP_MAX)
    base.undo_tree_push(&state.undo, state.setup, 0)
    job_update(state)
    state.time_s = path_duration_s(&state.path)
    gpu_init(state) or_return
    state.pane.camera.yaw_rad, state.pane.camera.pitch_rad = 0.5, 0.75
    frame_part(state)
    worker_init(&state.worker, host)

    kit.table_init(&state.table, {{title = "N", width_lp = 52, align = .Right}, {title = "Code", width_lp = 190}, {title = "Operation", width_lp = 70}})
    kit.dock_init(&state.dock, transmute([]u8)string(VIEWS_JSON), transmute([]u8)string(WORKSPACES_JSON), WORKSPACE_ORDER[:])
    kit.dock_find_view(&state.dock, "sketch").edge_to_edge  = true
    kit.dock_find_view(&state.dock, "view_3d").edge_to_edge = true
    return true
}

state_shutdown :: proc(state: ^State) {
    worker_shutdown(&state.worker)
    kit.dock_shutdown(&state.dock)
    base.undo_tree_shutdown(&state.undo)
    gpu.shutdown(&state.gpu)
}

main :: proc() {
    host := new(app.App)
    defer free(host)
    if !app.init(host, {width = ui.size_lp(1520), height = ui.size_lp(860), title = "Demo: CAD and CAM", options = {.Quit_On_Escape}, devtools = .Always}) {
        fmt.eprintln("demo_cam: app.init failed")
        return
    }
    defer app.shutdown(host)

    state := new(State)
    defer free(state)
    if !state_init(state, host) {
        fmt.eprintln("demo_cam: no 3D renderer")
        return
    }
    defer state_shutdown(state)

    app.run(host, state, {frame = demo_frame})
}
