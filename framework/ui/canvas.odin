package ui

import "core:math"
import "core:testing"
import "../base"

// =================================================================================================
// Canvas: pan and zoom over a world of any size
// =================================================================================================

CANVAS_ZOOM_PER_NOTCH :: f64(1.2)
CANVAS_FIT_MARGIN_LP  :: f64(24)
CANVAS_GUARD_PX       :: f64(64) // A clamped span reaches this far past the edge, which hides its border and radius

// NOTE(garbu): push the box with these flags too. Not .Clickable, or Space and Enter would "click" the canvas:
// a click is `released` with a short drag_total_px.
CANVAS_FLAGS :: Box_Flags{ .Draggable, .Focusable, .Takes_Middle, .Takes_Right, .Takes_Wheel, .Clip_Children }

Canvas_Axes :: bit_set[Axis; u8]

// Owned by the app; save `origin` and `lp_per_unit`. Zeroed is valid: 1 logical px per unit.
Canvas_View :: struct {
    origin:      [2]f64, // World position of the top left corner
    lp_per_unit: [2]f64, // Logical px per world unit
    grab:        [2]f64, // World point under the pointer when the pan began
    panning:     bool,
    moved:       bool,   // By hand: no more automatic fit
}

Canvas_Desc :: struct {
    zoom_axes:     Canvas_Axes, // {} = both
    zoom_min:      f64,         // Limits of lp_per_unit
    zoom_max:      f64,
    wheel_scrolls: bool,        // Ctrl + wheel zooms instead (timelines)
    left_pans:     bool,        // For viewers with nothing to select
}

// A view through one rect, in physical px. Input needs last frame's rect, drawing this frame's.
Canvas_Map :: struct {
    origin:      [2]f64,
    px_per_unit: [2]f64,
    min_px:      [2]f32,
    size_px:     [2]f32,
}

@(require_results)
canvas_map :: proc(view: Canvas_View, rect: base.Rect, dpi_scale: f32) -> Canvas_Map {
    assert(view.lp_per_unit.x > 0 && view.lp_per_unit.y > 0, "Canvas_View.lp_per_unit is not set")
    return {
        origin      = view.origin,
        px_per_unit = view.lp_per_unit * f64(dpi_scale),
        min_px      = { rect.x_px, rect.y_px },
        size_px     = { rect.width_px, rect.height_px },
    }
}

// Subtract in f64: only small on-screen numbers become f32.
@(require_results)
canvas_to_px :: proc(m: Canvas_Map, world: [2]f64) -> [2]f32 {
    offset := (world - m.origin) * m.px_per_unit
    return m.min_px + { f32(offset.x), f32(offset.y) }
}

@(require_results)
canvas_to_world :: proc(m: Canvas_Map, pos_px: [2]f32) -> [2]f64 {
    offset := pos_px - m.min_px
    return m.origin + [2]f64{ f64(offset.x), f64(offset.y) } / m.px_per_unit
}

// [from, to) on one axis, cut near the edges: zoomed in, a span can be a billion px long.
@(require_results)
canvas_span_px :: proc(m: Canvas_Map, axis: Axis, from, to: f64) -> (lo_px, hi_px: f32, visible: bool) {
    a       := int(axis)
    size_px := f64(m.size_px[a])
    lo      := (from - m.origin[a]) * m.px_per_unit[a]
    hi      := (to   - m.origin[a]) * m.px_per_unit[a]
    if hi < 0 || lo > size_px do return 0, 0, false
    return m.min_px[a] + f32(max(lo, -CANVAS_GUARD_PX)), m.min_px[a] + f32(min(hi, size_px + CANVAS_GUARD_PX)), true
}

// `clip_px` for what a custom_draw emits.
@(require_results)
canvas_clip_px :: proc(box: ^Box) -> [4]f32 {
    return {
        max(box.clip_px.x, box.rect.x_px),
        max(box.clip_px.y, box.rect.y_px),
        min(box.clip_px.z, box.rect.x_px + box.rect.width_px),
        min(box.clip_px.w, box.rect.y_px + box.rect.height_px),
    }
}

// Moves the view so that `world` lies under `pos_px`.
canvas_hold :: proc(view: ^Canvas_View, rect: base.Rect, dpi_scale: f32, world: [2]f64, pos_px: [2]f32) {
    m      := canvas_map(view^, rect, dpi_scale)
    offset := pos_px - m.min_px
    view.origin = world - [2]f64{ f64(offset.x), f64(offset.y) } / m.px_per_unit
}

canvas_fit :: proc(view: ^Canvas_View, rect: base.Rect, dpi_scale: f32, desc: Canvas_Desc, world_min, world_max: [2]f64) {
    axes    := desc.zoom_axes if desc.zoom_axes != {} else { .Row, .Col }
    size_lp := [2]f64{ f64(rect.width_px), f64(rect.height_px) } / f64(dpi_scale)
    zoom    := desc.zoom_max
    for axis in axes {
        extent := world_max[int(axis)] - world_min[int(axis)]
        room   := max(size_lp[int(axis)] - CANVAS_FIT_MARGIN_LP * 2, 1)
        if extent > 0 do zoom = min(zoom, room / extent)
    }
    zoom = max(zoom, desc.zoom_min)
    for axis in axes {
        a := int(axis)
        view.lp_per_unit[a] = zoom
        view.origin[a]      = (world_min[a] + world_max[a] - size_lp[a] / zoom) * 0.5
    }
}

// Middle drag or Space + left drag pans, the wheel zooms. Other drags and clicks are in the signal.
@(require_results)
canvas_input :: proc(ctx: ^State, id: base.Id, view: ^Canvas_View, desc: Canvas_Desc) -> Signal {
    assert(desc.zoom_min > 0 && desc.zoom_max > desc.zoom_min, "Canvas_Desc needs zoom_min and zoom_max")
    sig := interact(ctx, id, CANVAS_FLAGS)
    for &zoom in view.lp_per_unit do if zoom == 0 do zoom = 1
    if sig.prev_rect.width_px <= 0 || sig.prev_rect.height_px <= 0 {
        if _, laid_out := last_rect(ctx, id); !laid_out do request_redraw(ctx) // The app can only fit once there is a size
        return sig
    }

    scale  := ctx.dpi_scale
    before := view^

    if sig.pressed {
        view.panning = sig.button == .Middle || (sig.button == .Left && (desc.left_pans || .Space in ctx.input.key_down))
        view.grab    = canvas_to_world(canvas_map(view^, sig.prev_rect, scale), sig.drag_start_px)
    } else if !sig.active && !sig.released {
        view.panning = false
    }

    wheel := sig.wheel
    if wheel.y != 0 && (!desc.wheel_scrolls || primary_modifier() in ctx.input.modifiers) {
        axes   := desc.zoom_axes if desc.zoom_axes != {} else { .Row, .Col }
        anchor := canvas_to_world(canvas_map(view^, sig.prev_rect, scale), ctx.input.mouse_pos_px)
        factor := math.pow(CANVAS_ZOOM_PER_NOTCH, f64(wheel.y))
        for axis in axes {
            zoom  := view.lp_per_unit[int(axis)]
            factor = clamp(factor, desc.zoom_min / zoom, desc.zoom_max / zoom)
        }
        for axis in axes do view.lp_per_unit[int(axis)] *= factor
        canvas_hold(view, sig.prev_rect, scale, anchor, ctx.input.mouse_pos_px)
        wheel.y = 0
    }
    if wheel != {} {
        if .Shift in ctx.input.modifiers do wheel = { wheel.x - wheel.y, 0 }
        step_lp := f64(metric_wheel_step_lp(ctx.metrics))
        view.origin += [2]f64{ f64(wheel.x), -f64(wheel.y) } * step_lp / view.lp_per_unit
    }

    // Last, so the point stays under the pointer even if the wheel turned during the drag.
    if view.panning && (sig.dragging || sig.released) {
        canvas_hold(view, sig.prev_rect, scale, view.grab, sig.drag_start_px + sig.drag_total_px)
        ctx.desired_cursor = .Hand
    }

    if view.origin != before.origin || view.lp_per_unit != before.lp_per_unit {
        view.moved = true
        request_redraw(ctx)
    }
    return sig
}

@(test)
test_canvas_is_exact_an_hour_in_at_one_ns_per_px :: proc(t: ^testing.T) {
    HOUR_NS :: f64(3600e9)
    m := canvas_map({ origin = { HOUR_NS, 0 }, lp_per_unit = 1 }, { 0, 0, 600, 400 }, 1)
    for ns in 0 ..< 600 do testing.expect(t, abs(canvas_to_px(m, { HOUR_NS + f64(ns), 0 }).x - f32(ns)) < 0.01)
    lo_px, hi_px, visible := canvas_span_px(m, .Row, 0, HOUR_NS * 2) // Cut near the edges
    testing.expect(t, visible && lo_px == -64 && hi_px == 664)
}
