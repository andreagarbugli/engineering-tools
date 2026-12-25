package ui

import "core:math"
import "core:math/linalg"
import "../base"

// Shapes made of free quads. Positions in physical px.

Quad_Edge  :: enum u16 { AB, BC, CD, DA }
Quad_Edges :: bit_set[Quad_Edge; u16]

LINE_DASH_COUNT_MAX :: 2048
LINE_MITER_MAX      :: f32(4) // Sharper corners of a line are cut off

@(private = "file", require_results)
quad_visible :: proc(a, b, c, d: [2]f32, clip_px: [4]f32) -> bool {
    if clip_px.z <= clip_px.x || clip_px.w <= clip_px.y do return true
    min_x := min(min(a.x, b.x), min(c.x, d.x)) - base.QUAD_CORNER_REACH_PX
    max_x := max(max(a.x, b.x), max(c.x, d.x)) + base.QUAD_CORNER_REACH_PX
    min_y := min(min(a.y, b.y), min(c.y, d.y)) - base.QUAD_CORNER_REACH_PX
    max_y := max(max(a.y, b.y), max(c.y, d.y)) + base.QUAD_CORNER_REACH_PX
    return max_x > clip_px.x && min_x < clip_px.z && max_y > clip_px.y && min_y < clip_px.w
}

// Corners in order around the shape, c == d for a triangle. An edge that a neighbour shares goes in `joined`: it stays hard.
draw_quad :: proc(ctx: ^State, a, b, c, d: [2]f32, color: base.Color, clip_px: [4]f32 = {}, joined: Quad_Edges = {}) {
    if !quad_visible(a, b, c, d, clip_px) do return
    push_primitive(ctx, base.Primitive_Instance{
        pos_px     = a,
        size_px    = b,
        radii_px   = { c.x, c.y, d.x, d.y },
        clip_px    = clip_px,
        fill_color = color,
        kind       = .Quad,
        tex_slot   = transmute(u16)joined,
    })
}

// Flat ends. dash_px 0 = solid.
draw_line :: proc(ctx: ^State, a, b: [2]f32, width_px: f32, color: base.Color, clip_px: [4]f32 = {}, dash_px: f32 = 0, gap_px: f32 = 0) {
    length_px := linalg.length(b - a)
    if length_px <= 0 do return
    along := (b - a) / length_px
    side  := [2]f32{ -along.y, along.x } * width_px * 0.5

    if !quad_visible(a - side, b - side, b + side, a + side, clip_px) do return

    period_px := dash_px + max(gap_px, 0) if dash_px > 0 else length_px
    if period_px <= 0 do return
    piece_px  := dash_px if dash_px > 0 else length_px
    count     := min(int(math.ceil(length_px / period_px)), LINE_DASH_COUNT_MAX)
    for idx in 0 ..< count {
        from := a + along * (f32(idx) * period_px)
        to   := a + along * min(f32(idx) * period_px + piece_px, length_px)
        draw_quad(ctx, from - side, to - side, to + side, from + side, color, clip_px)
    }
}

// The pieces share their edges, so a see-through line keeps one color.
draw_polyline :: proc(ctx: ^State, points: [][2]f32, width_px: f32, color: base.Color, clip_px: [4]f32 = {}) {
    side_of :: proc(from, to: [2]f32) -> [2]f32 {
        along := linalg.normalize0(to - from)
        return { -along.y, along.x }
    }
    // From the middle of the line to its corner at a bend
    bend :: proc(side_in, side_out: [2]f32, half_px: f32) -> (offset: [2]f32, ok: bool) {
        middle := linalg.normalize0(side_in + side_out)
        cos    := linalg.dot(middle, side_in)
        if cos * LINE_MITER_MAX < 1 do return {}, false
        return middle * (half_px / cos), true
    }

    half_px := width_px * 0.5
    for idx in 0 ..< len(points) - 1 {
        a, b := points[idx], points[idx + 1]
        side := side_of(a, b)
        at_a := side * half_px
        at_b := at_a
        joined: Quad_Edges
        if idx > 0 {
            if offset, ok := bend(side_of(points[idx - 1], a), side, half_px); ok {
                at_a    = offset
                joined += { .DA }
            }
        }
        if idx + 2 < len(points) {
            side_next := side_of(b, points[idx + 2])
            if offset, ok := bend(side, side_next, half_px); ok {
                at_b    = offset
                joined += { .BC }
            } else { // Too sharp: fill the outside with a triangle
                outside: f32 = -1 if side.x * side_next.y - side.y * side_next.x > 0 else 1
                draw_quad(ctx, b, b + side * half_px * outside, b + side_next * half_px * outside, b + side_next * half_px * outside, color, clip_px)
            }
        }
        draw_quad(ctx, a - at_a, b - at_b, b + at_b, a + at_a, color, clip_px, joined)
    }
}
