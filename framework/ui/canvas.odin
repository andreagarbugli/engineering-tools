package ui

import "core:math"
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

// Owned by the app; save `origin_world` and `lp_per_unit`. Zeroed is valid: 1 logical px per unit.
Canvas_View :: struct {
    origin_world:     [2]f64, // World position of the top left corner
    lp_per_unit:      [2]f64, // Logical px per world unit
    pan_anchor_world: [2]f64, // World point under the pointer when the pan began
    is_panning:       bool,
    has_user_moved:   bool,   // By hand: no more automatic fit
}

Canvas_Desc :: struct {
    zoom_axes:       Canvas_Axes, // {} = both
    lp_per_unit_min: f64,         // Limits of lp_per_unit
    lp_per_unit_max: f64,
    wheel_pans:      bool,        // Ctrl + wheel zooms instead (timelines)
    left_pans:       bool,        // For viewers with nothing to select
}

// A view through one rect, in physical px. Input needs last frame's rect, drawing this frame's.
Canvas_Transform :: struct {
    origin_world: [2]f64,
    px_per_unit:  [2]f64,
    origin_px:    [2]f32,
    size_px:      [2]f32,
}

@(require_results)
canvas_transform_make :: proc(view: Canvas_View, rect: base.Rect, dpi_scale: f32) -> Canvas_Transform {
    assert(view.lp_per_unit.x > 0 && view.lp_per_unit.y > 0, "Canvas_View.lp_per_unit is not set")
    return {
        origin_world = view.origin_world,
        px_per_unit  = view.lp_per_unit * f64(dpi_scale),
        origin_px    = { rect.x_px, rect.y_px },
        size_px      = { rect.width_px, rect.height_px },
    }
}

// Subtract in f64: only small on-screen numbers become f32.
@(require_results)
canvas_px_from_world :: proc(transform: Canvas_Transform, pos_world: [2]f64) -> [2]f32 {
    offset_px := (pos_world - transform.origin_world) * transform.px_per_unit
    return transform.origin_px + { f32(offset_px.x), f32(offset_px.y) }
}

@(require_results)
canvas_world_from_px :: proc(transform: Canvas_Transform, pos_px: [2]f32) -> [2]f64 {
    offset_px := pos_px - transform.origin_px
    return transform.origin_world + [2]f64{ f64(offset_px.x), f64(offset_px.y) } / transform.px_per_unit
}

// [from_world, to_world) on one axis, clamped near the edges: zoomed in, a span can be a billion px long.
@(require_results)
canvas_clamped_span_px_from_world :: proc(
    transform: Canvas_Transform,
    axis: Axis,
    from_world, to_world: f64,
) -> (min_px, max_px: f32, is_visible: bool) {
    axis_index := int(axis)
    size_px    := f64(transform.size_px[axis_index])
    lo_px      := (from_world - transform.origin_world[axis_index]) * transform.px_per_unit[axis_index]
    hi_px      := (to_world   - transform.origin_world[axis_index]) * transform.px_per_unit[axis_index]
    if hi_px < 0 || lo_px > size_px do return 0, 0, false
    return transform.origin_px[axis_index] + f32(max(lo_px, -CANVAS_GUARD_PX)),
           transform.origin_px[axis_index] + f32(min(hi_px, size_px + CANVAS_GUARD_PX)),
           true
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

// Moves the view so that `pos_world` lies under `pos_px`.
canvas_anchor_world_at_px :: proc(view: ^Canvas_View, rect: base.Rect, dpi_scale: f32, pos_world: [2]f64, pos_px: [2]f32) {
    transform := canvas_transform_make(view^, rect, dpi_scale)
    offset_px := pos_px - transform.origin_px
    view.origin_world = pos_world - [2]f64{ f64(offset_px.x), f64(offset_px.y) } / transform.px_per_unit
}

canvas_fit_world_bounds :: proc(
    view: ^Canvas_View,
    rect: base.Rect,
    dpi_scale: f32,
    desc: Canvas_Desc,
    min_world, max_world: [2]f64,
) {
    axes    := desc.zoom_axes if desc.zoom_axes != {} else { .Row, .Col }
    size_lp := [2]f64{ f64(rect.width_px), f64(rect.height_px) } / f64(dpi_scale)
    zoom    := desc.lp_per_unit_max
    for axis in axes {
        axis_index := int(axis)
        extent     := max_world[axis_index] - min_world[axis_index]
        room_lp    := max(size_lp[axis_index] - CANVAS_FIT_MARGIN_LP * 2, 1)
        if extent > 0 do zoom = min(zoom, room_lp / extent)
    }
    zoom = max(zoom, desc.lp_per_unit_min)
    for axis in axes {
        axis_index := int(axis)
        view.lp_per_unit[axis_index]  = zoom
        view.origin_world[axis_index] = (min_world[axis_index] + max_world[axis_index] - size_lp[axis_index] / zoom) * 0.5
    }
}

// Middle drag or Space + left drag pans, the wheel zooms. Other drags and clicks are in the signal.
@(require_results)
canvas_input :: proc(ctx: ^State, id: base.Id, view: ^Canvas_View, desc: Canvas_Desc) -> Signal {
    assert(
        desc.lp_per_unit_min > 0 && desc.lp_per_unit_max > desc.lp_per_unit_min,
        "Canvas_Desc needs lp_per_unit_min and lp_per_unit_max",
    )
    sig := interact(ctx, id, CANVAS_FLAGS)
    for &zoom in view.lp_per_unit do if zoom == 0 do zoom = 1
    if sig.prev_rect.width_px <= 0 || sig.prev_rect.height_px <= 0 {
        if _, laid_out := prev_rect(ctx, id); !laid_out do request_redraw(ctx) // The app can only fit once there is a size
        return sig
    }

    scale  := ctx.dpi_scale
    before := view^

    if sig.pressed {
        view.is_panning       = sig.button == .Middle || (sig.button == .Left && (desc.left_pans || .Space in ctx.input.key_down))
        view.pan_anchor_world = canvas_world_from_px(canvas_transform_make(view^, sig.prev_rect, scale), sig.drag_start_px)
    } else if !sig.active && !sig.released {
        view.is_panning = false
    }

    if ctx.input.pinch_scale != 0 && (sig.hovered || sig.hovered_within) {
        axes         := desc.zoom_axes if desc.zoom_axes != {} else { .Row, .Col }
        anchor_world := canvas_world_from_px(canvas_transform_make(view^, sig.prev_rect, scale), ctx.input.mouse_pos_px)
        factor       := f64(ctx.input.pinch_scale)
        for axis in axes {
            zoom  := view.lp_per_unit[int(axis)]
            factor = clamp(factor, desc.lp_per_unit_min / zoom, desc.lp_per_unit_max / zoom)
        }
        for axis in axes do view.lp_per_unit[int(axis)] *= factor
        canvas_anchor_world_at_px(view, sig.prev_rect, scale, anchor_world, ctx.input.mouse_pos_px)
    }

    wheel := sig.wheel
    if wheel.y != 0 && (!desc.wheel_pans || primary_modifier() in ctx.input.modifiers) {
        axes         := desc.zoom_axes if desc.zoom_axes != {} else { .Row, .Col }
        anchor_world := canvas_world_from_px(canvas_transform_make(view^, sig.prev_rect, scale), ctx.input.mouse_pos_px)
        factor       := math.pow(CANVAS_ZOOM_PER_NOTCH, f64(wheel.y))
        for axis in axes {
            zoom  := view.lp_per_unit[int(axis)]
            factor = clamp(factor, desc.lp_per_unit_min / zoom, desc.lp_per_unit_max / zoom)
        }
        for axis in axes do view.lp_per_unit[int(axis)] *= factor
        canvas_anchor_world_at_px(view, sig.prev_rect, scale, anchor_world, ctx.input.mouse_pos_px)
        wheel.y = 0
    }
    if wheel != {} {
        if .Shift in ctx.input.modifiers do wheel = { wheel.x - wheel.y, 0 }
        step_lp := f64(metric_wheel_step_lp(ctx.metrics))
        view.origin_world += [2]f64{ f64(wheel.x), -f64(wheel.y) } * step_lp / view.lp_per_unit
    }

    // Last, so the point stays under the pointer even if the wheel turned during the drag.
    if view.is_panning && (sig.dragging || sig.released) {
        canvas_anchor_world_at_px(view, sig.prev_rect, scale, view.pan_anchor_world, sig.drag_start_px + sig.drag_total_px)
        ctx.desired_cursor = .Hand
    }

    if view.origin_world != before.origin_world || view.lp_per_unit != before.lp_per_unit {
        view.has_user_moved = true
        request_redraw(ctx)
    }
    return sig
}
