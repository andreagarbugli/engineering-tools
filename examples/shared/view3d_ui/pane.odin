package view3d_ui

import "core:math"
import "core:math/linalg"
import "../../../framework/base"
import "../../../framework/kit"
import "../../../framework/ui"
import "../gpu"
import "../view3d"

// =================================================================================================
// A 3D view as a widget: mouse navigation, the picture, handles over it. The app draws the inside itself.
//
//   Each frame   pane_input, then the app's own clicks and drags, then pane_box
//   In its draw  pane_view -> hash -> pane_needs_picture? pass_begin .. pass_end -> pane_show -> overlays
// =================================================================================================

ORBIT_RAD_PER_LP :: f64(0.008)
HANDLE_LENGTH_LP :: f32(84)
HANDLE_GRAB_LP   :: f32(8)
CORNER_LP        :: f32(38)

@(rodata)
AXIS_NAMES := [3]string{"X", "Y", "Z"}
@(rodata)
AXIS_COLORS := [3]base.Color{0xFF_50_50_E8, 0xFF_58_B8_58, 0xFF_F0_8C_48} // 0xAABBGGRR

Drag :: enum u8 {
    None,
    Orbit,
    Pan,
    App, // The app has taken this drag
}

Pane :: struct {
    camera:        view3d.Camera,
    target:        gpu.Target,
    aspect:        f64, // Of the last picture
    drag:          Drag,
    is_locked:     bool, // The mouse does not move the camera
    drawn_hash:    u64,
    has_picture:   bool,
    picture_count: u32,
}

Pane_Input :: struct {
    sig:      ui.Signal,
    view:     view3d.View, // Of the last frame's rect, which is what the user sees and clicks
    mouse_px: [2]f32,
    is_ready: bool,        // False in the first frame
    clicked:  bool,        // Left, without a drag
}

// Also after a GPU reset
@(require_results)
pane_init_gpu :: proc(pane: ^Pane, g: ^gpu.State) -> (ok: bool) {
    pane.has_picture = false
    pane.target      = gpu.target_create(g) or_return
    return true
}

@(require_results)
pane_input :: proc(pane: ^Pane, ctx: ^ui.State, id: base.Id) -> (input: Pane_Input) {
    sig      := ui.interact(ctx, id, ui.CANVAS_FLAGS)
    input.sig = sig
    if sig.prev_rect.width_px < 1 || sig.prev_rect.height_px < 1 do return input
    camera        := &pane.camera
    view          := view3d.view_make(camera^, sig.prev_rect)
    input.view     = view
    input.is_ready = true
    input.mouse_px = sig.drag_start_px + sig.drag_total_px if sig.active || sig.released else ctx.input.mouse_pos_px

    if sig.pressed do pane.drag = .Pan if sig.button == .Middle || .Shift in ctx.input.modifiers else .Orbit
    if sig.dragging && !pane.is_locked {
        step := [2]f64{f64(sig.drag_delta_px.x), f64(sig.drag_delta_px.y)}
        #partial switch pane.drag {
        case .Orbit:
            step             *= ORBIT_RAD_PER_LP / f64(ctx.dpi_scale)
            camera.yaw_rad   -= step.x
            camera.pitch_rad  = clamp(camera.pitch_rad + step.y, -math.PI / 2, math.PI / 2)
        case .Pan:
            step              *= view3d.view_m_per_px(view, camera.target_m)
            camera.target_m   += view.up * step.y - view.right * step.x
            ctx.desired_cursor = .Hand
        }
    }
    if sig.released {
        is_short     := linalg.length(sig.drag_total_px) < ui.metric_drag_threshold_lp(ctx.metrics) * ctx.dpi_scale
        input.clicked = is_short && sig.button == .Left && pane.drag == .Orbit
        pane.drag     = .None
    }
    if sig.wheel.y != 0 && !pane.is_locked {
        view3d.camera_zoom(camera, view, sig.wheel.y, input.mouse_px)
        ui.request_redraw(ctx)
    }
    return input
}

pane_frame :: proc(pane: ^Pane, center_m: [3]f64, radius_m: f64) {
    view3d.camera_frame(&pane.camera, center_m, radius_m, pane.aspect if pane.aspect > 0 else 1)
}

// Perspective or flat, and the usual directions.
pane_buttons :: proc(pane: ^Pane, k: kit.Kit) {
    camera     := &pane.camera
    projection := int(camera.is_ortho)
    if kit.segmented(k, "projection", {"Perspective", "Ortho"}, &projection) do camera.is_ortho = projection == 1
    if kit.button(k, "Top", {size = .Sm}).clicked   do camera.yaw_rad, camera.pitch_rad = 0, math.PI / 2
    if kit.button(k, "Front", {size = .Sm}).clicked do camera.yaw_rad, camera.pitch_rad = 0, 0
    if kit.button(k, "Iso", {size = .Sm}).clicked   do camera.yaw_rad, camera.pitch_rad = 0.6, 0.55
}

pane_box :: proc(k: kit.Kit, id: base.Id, draw: ui.Box_Custom_Draw_Proc, user_data: rawptr) {
    if ui.box(k.ui, .Row, {
        id_override      = id,
        flags            = ui.CANVAS_FLAGS,
        width            = ui.size_grow(),
        height           = ui.size_grow(),
        custom_draw      = draw,
        custom_draw_data = user_data,
    }) {}
}

// =================================================================================================
// While drawing: the layout is done, so the picture gets exactly the size of this frame's pane
// =================================================================================================

@(require_results)
pane_view :: proc(pane: ^Pane, box: ^ui.Box) -> (view: view3d.View, clip_px: [4]f32, ok: bool) {
    clip_px = ui.canvas_clip_px(box)
    if box.rect.width_px < 1 || box.rect.height_px < 1 || clip_px.z <= clip_px.x || clip_px.w <= clip_px.y do return {}, {}, false
    pane.aspect = f64(box.rect.width_px) / f64(box.rect.height_px)
    return view3d.view_make(pane.camera, box.rect), clip_px, true
}

@(require_results)
pane_size_px :: proc(view: view3d.View) -> [2]u32 {
    return {u32(view.rect.width_px), u32(view.rect.height_px)}
}

// The mouse over a button redraws the UI, but not a model of a million triangles. `hash` covers all the picture shows.
@(require_results)
pane_needs_picture :: proc(pane: ^Pane, view: view3d.View, hash: u64) -> bool {
    size_px := pane_size_px(view)
    full    := hash ~ (u64(size_px.x) << 32 | u64(size_px.y)) * 0x9E37_79B9_7F4A_7C15
    if pane.has_picture && full == pane.drawn_hash do return false
    pane.drawn_hash, pane.has_picture = full, true
    pane.picture_count += 1
    return true
}

pane_show :: proc(pane: ^Pane, ctx: ^ui.State, g: ^gpu.State, view: view3d.View, clip_px: [4]f32) {
    prim, ok := gpu.target_primitive(g, pane.target, view.rect, clip_px)
    if ok do ui.push_primitive(ctx, prim)
}

// =================================================================================================
// Overlays: plain UI drawing on top of the picture
// =================================================================================================

@(require_results)
handle_tip_m :: proc(view: view3d.View, center_m: [3]f64, axis: int, dpi_scale: f32) -> [3]f64 {
    return center_m + view3d.AXES[axis] * view3d.view_m_per_px(view, center_m) * f64(HANDLE_LENGTH_LP * dpi_scale)
}

// The axis of the move handle under the mouse, or -1
@(require_results)
handle_at :: proc(view: view3d.View, center_m: [3]f64, pos_px: [2]f32, dpi_scale: f32) -> (axis: int) {
    axis        = -1
    nearest_px := HANDLE_GRAB_LP * dpi_scale
    a, a_ok    := view3d.view_px_from_world(view, center_m)
    if !a_ok do return -1
    for idx in 0 ..< 3 {
        b      := view3d.view_px_from_world(view, handle_tip_m(view, center_m, idx, dpi_scale)) or_continue
        along  := b - a
        length := linalg.dot(along, along)
        if length < 1 do continue
        t       := clamp(linalg.dot(pos_px - a, along) / length, 0.15, 1) // Not the middle, where all three meet
        dist_px := linalg.length(pos_px - (a + along * t))
        if dist_px < nearest_px do nearest_px, axis = dist_px, idx
    }
    return axis
}

handles_draw :: proc(ctx: ^ui.State, view: view3d.View, center_m: [3]f64, hot_axis: int, hot_color: base.Color, clip_px: [4]f32) {
    scale    := ctx.dpi_scale
    from, ok := view3d.view_px_from_world(view, center_m)
    if !ok do return
    for axis in 0 ..< 3 {
        tip   := view3d.view_px_from_world(view, handle_tip_m(view, center_m, axis, scale)) or_continue
        along := linalg.normalize0(tip - from)
        side  := [2]f32{-along.y, along.x} * 5 * scale
        color := hot_color if axis == hot_axis else AXIS_COLORS[axis]
        ui.draw_line(ctx, from, tip, 3 * scale, color, clip_px)
        ui.draw_quad(ctx, tip - side, tip + along * 12 * scale, tip + side, tip + side, color, clip_px)
    }
}

// Which way the axes point
corner_axes_draw :: proc(ctx: ^ui.State, theme: ^kit.Theme, view: view3d.View, clip_px: [4]f32) {
    scale     := ctx.dpi_scale
    corner_px := [2]f32{view.rect.x_px + CORNER_LP * scale, view.rect.y_px + view.rect.height_px - CORNER_LP * scale}
    for axis in 0 ..< 3 {
        dir := view3d.AXES[axis]
        end := corner_px + [2]f32{f32(linalg.dot(dir, view.right)), -f32(linalg.dot(dir, view.up))} * 22 * scale
        ui.draw_line(ctx, corner_px, end, 2 * scale, AXIS_COLORS[axis], clip_px)
        letter_px := ui.measure_text(ctx, 11 * scale, AXIS_NAMES[axis])
        _ = ui.draw_text(ctx, end + linalg.normalize0(end - corner_px) * 8 * scale - letter_px * 0.5, 11 * scale, theme.ink2, AXIS_NAMES[axis], clip_px)
    }
}

// A label whose bottom middle is at `at_px`, kept inside the pane.
label_draw :: proc(ctx: ^ui.State, theme: ^kit.Theme, view: view3d.View, at_px: [2]f32, text: string, clip_px: [4]f32) {
    scale   := ctx.dpi_scale
    font_px := 12 * scale
    pad_px  := [2]f32{8, 4} * scale
    size_px := ui.measure_text(ctx, font_px, text) + pad_px * 2
    low_px  := [2]f32{view.rect.x_px, view.rect.y_px} + 8 * scale
    high_px := [2]f32{view.rect.x_px + view.rect.width_px, view.rect.y_px + view.rect.height_px} - 8 * scale - size_px
    pos_px  := linalg.round(linalg.max(low_px, linalg.min(high_px, at_px - {size_px.x * 0.5, size_px.y})))
    ui.push_primitive(ctx, {
        pos_px = pos_px, size_px = size_px, radii_px = base.radii_all(5 * scale), borders_px = base.borders_all(1), clip_px = clip_px,
        fill_color = theme.menu, border_color = theme.menu_edge, kind = .Rect,
    })
    _ = ui.draw_text(ctx, pos_px + pad_px, font_px, theme.ink, text, clip_px)
}
