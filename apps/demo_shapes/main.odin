package main

import "core:math"

import "../../framework/base"
import "../../framework/ui"
import "../../framework/kit"
import "../../framework/app"

// =================================================================================================
// Shapes: what one free quad can draw. Four pictures, one procedure each, in the order to read them
// =================================================================================================

// --- 1. Shapes: a quad is four corners, in order around the shape ---

RING_PIECE_COUNT :: 64

shapes_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
	look := cast(^Look)user_data
	s    := ctx.dpi_scale // lp to px
	at   := [2]f32{ box.rect.x_px, box.rect.y_px }

	// Third corner twice: a triangle
	ui.draw_quad(ctx, at + { 10, 20 } * s, at + { 60, 50 } * s, at + { 10, 80 } * s, at + { 10, 80 } * s, look.theme.amber, box.clip_px)

	// Any four corners
	ui.draw_quad(ctx, at + { 105, 15 } * s, at + { 140, 50 } * s, at + { 105, 85 } * s, at + { 70, 50 } * s, look.theme.agent, box.clip_px)

	// An arrow: one line, one triangle
	ui.draw_line(ctx, at + { 10, 120 } * s, at + { 120, 120 } * s, 3 * s, look.theme.ink2, box.clip_px)
	ui.draw_quad(ctx, at + { 118, 112 } * s, at + { 138, 120 } * s, at + { 118, 128 } * s, at + { 118, 128 } * s, look.theme.ink2, box.clip_px)

	// A gauge: the whole ring, then the value over it
	from, to :: f32(math.PI * 0.75), f32(math.PI * 2.25)
	ring_draw(ctx, at + { 215, 72 } * s, 48 * s, 12 * s, from, to, look.theme.hair, box.clip_px)
	ring_draw(ctx, at + { 215, 72 } * s, 48 * s, 12 * s, from, from + (to - from) * 0.64, look.theme.lime, box.clip_px)
}

// Round things are short quads side by side. Angles in radians: 0 is right, and they grow clockwise.
ring_draw :: proc(ctx: ^ui.State, center: [2]f32, radius_px, width_px, from, to: f32, color: base.Color, clip_px: [4]f32) {
	inner_px := radius_px - width_px * 0.5
	outer_px := radius_px + width_px * 0.5
	dir_a    := [2]f32{ math.cos(from), math.sin(from) }
	for idx in 0 ..< RING_PIECE_COUNT {
		angle := from + (to - from) * f32(idx + 1) / RING_PIECE_COUNT
		dir_b := [2]f32{ math.cos(angle), math.sin(angle) }

		// Two soft edges side by side let the background through, so the shared ones stay hard
		joined: ui.Quad_Edges
		if idx > 0                    do joined += { .DA }
		if idx < RING_PIECE_COUNT - 1 do joined += { .BC }
		ui.draw_quad(ctx, center + dir_a * inner_px, center + dir_b * inner_px, center + dir_b * outer_px, center + dir_a * outer_px, color, clip_px, joined)
		dir_a = dir_b
	}
}

// --- 2. Lines: a line is a long quad, a dashed line one quad per dash ---

WIRE_POINT_COUNT :: 32

lines_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
	look := cast(^Look)user_data
	s    := ctx.dpi_scale
	at   := [2]f32{ box.rect.x_px, box.rect.y_px }

	ui.draw_line(ctx, at + { 10, 12 } * s, at + { 270, 12 } * s, 1 * s, look.theme.ink2, box.clip_px, 6 * s, 4 * s)
	ui.draw_line(ctx, at + { 10, 22 } * s, at + { 264, 40 } * s, 3 * s, look.theme.amber, box.clip_px, 14 * s, 6 * s)

	// See-through and in pieces: left every piece alone, right as one line. Look at the corners
	color := base.color_with_alpha(look.theme.agent, 120)
	left  := [?][2]f32{ at + { 15, 105 } * s, at + { 45, 60 } * s, at + { 75, 105 } * s, at + { 120, 60 } * s }
	right := left
	for &point in right do point.x += 145 * s
	for idx in 0 ..< len(left) - 1 do ui.draw_line(ctx, left[idx], left[idx + 1], 12 * s, color, box.clip_px)
	ui.draw_polyline(ctx, right[:], 12 * s, color, box.clip_px)

	// A wire between two nodes: points on a curve, joined
	a, b := at + { 10, 152 } * s, at + { 270, 118 } * s
	bend := [2]f32{ 110, 0 } * s
	wire: [WIRE_POINT_COUNT][2]f32
	for &point, idx in wire {
		t := f32(idx) / (WIRE_POINT_COUNT - 1)
		u := 1 - t
		point = a * (u * u * u) + (a + bend) * (3 * u * u * t) + (b - bend) * (3 * u * t * t) + b * (t * t * t)
	}
	ui.draw_polyline(ctx, wire[:], 2 * s, look.theme.lime, box.clip_px)
}

// --- 3. A live plot: grid, area, line, limit ---

SAMPLE_COUNT       :: 240
SAMPLES_PER_SECOND :: 60
LIMIT              :: f32(0.8)

plot_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
	look := cast(^Look)user_data
	s    := ctx.dpi_scale
	rect := box.rect
	bottom_px := rect.y_px + rect.height_px

	// Half a pixel down, so a 1 px line fills one row and not half of two
	for idx in 0 ..= 4 {
		y_px := math.round(rect.y_px + (rect.height_px - 1) * f32(idx) / 4) + 0.5
		ui.draw_line(ctx, { rect.x_px, y_px }, { rect.x_px + rect.width_px, y_px }, 1, look.theme.hair, box.clip_px)
	}

	// Value to place: the only math a plot needs
	points: [SAMPLE_COUNT][2]f32
	for &point, idx in points {
		value := look.state.samples[(look.state.sample_next + idx) % SAMPLE_COUNT] // Oldest first
		point  = { rect.x_px + rect.width_px * f32(idx) / (SAMPLE_COUNT - 1), bottom_px - rect.height_px * value }
	}

	area_color := base.color_with_alpha(look.theme.lime, 50)
	for idx in 0 ..< SAMPLE_COUNT - 1 {
		a, b := points[idx], points[idx + 1]
		ui.draw_quad(ctx, a, b, { b.x, bottom_px }, { a.x, bottom_px }, area_color, box.clip_px, { .BC, .DA })
	}
	ui.draw_polyline(ctx, points[:], 1.5 * s, look.theme.lime, box.clip_px)

	limit_y_px := bottom_px - rect.height_px * LIMIT
	ui.draw_line(ctx, { rect.x_px, limit_y_px }, { rect.x_px + rect.width_px, limit_y_px }, 1 * s, look.theme.over, box.clip_px, 5 * s, 4 * s)
}

plot_step :: proc(state: ^State, dt_s: f32) {
	state.time_s += min(dt_s, 0.1) // After a long pause, do not catch up
	for f32(state.sample_total) < state.time_s * SAMPLES_PER_SECOND {
		t := f32(state.sample_total) / SAMPLES_PER_SECOND
		state.samples[state.sample_next] = 0.5 + 0.28 * math.sin(t * 2.1) + 0.12 * math.sin(t * 7.3)
		state.sample_next   = (state.sample_next + 1) % SAMPLE_COUNT
		state.sample_total += 1
	}
}

// --- 4. Several parts, one thing: UIPainter shares one shadow in a group. Here the order does it ---

shadows_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
	look := cast(^Look)user_data
	s    := ctx.dpi_scale
	for shadows_first, column in ([2]bool{ false, true }) {
		at    := [2]f32{ box.rect.x_px + (20 + 140 * f32(column)) * s, box.rect.y_px + 30 * s }
		parts := [?]base.Primitive_Instance{
			{ pos_px = at,                       size_px = { 60, 70 } * s, fill_color = look.theme.agent, radii_px = base.radii_all(8 * s) },
			{ pos_px = at + { 50, 15 } * s,      size_px = { 35, 40 } * s, fill_color = look.theme.lime,  radii_px = base.radii_all(4 * s) },
			{ pos_px = at + { 78, 27 } * s,      size_px = { 24, 16 } * s, fill_color = look.theme.amber, radii_px = base.radii_all(2 * s) },
		}
		for &part in parts {
			part.kind    = .Rect
			part.clip_px = box.clip_px
		}

		for part in parts {
			shadowed := part
			shadowed.shadow_color     = base.Color(0xb0000000)
			shadowed.shadow_blur_px   = 10 * s
			shadowed.shadow_offset_px = { 0, 5 * s }
			if shadows_first do shadowed.fill_color = 0 // Only the shadow, the fill comes below
			ui.push_primitive(ctx, shadowed)
		}
		if shadows_first do for part in parts do ui.push_primitive(ctx, part)
	}
}

// --- The window around them ---

State :: struct {
	samples:      [SAMPLE_COUNT]f32, // A ring: the oldest one is at sample_next
	sample_next:  int,
	sample_total: int,
	time_s:       f32,
	paused:       bool,
}

// What the pictures need. They are drawn after shapes_frame has returned, so it lives in the frame's memory.
Look :: struct {
	theme: ^kit.Theme,
	state: ^State,
}

picture :: proc(k: kit.Kit, title, hint: string, draw: ui.Box_Custom_Draw_Proc, look: ^Look) {
	if kit.card(k, { id = title, width = ui.size_grow(), pad_lp = { 14, 12 }, gap_lp = 8 }) {
		kit.heading(k, title, 13)
		kit.label(k, hint, .Secondary)
		if ui.col(k.ui, { id = "picture", width = ui.size_grow(), height = ui.size_lp(160), custom_draw = draw, custom_draw_data = look }) {}
	}
}

shapes_frame :: proc(host: ^app.App, state: ^State, k: kit.Kit) {
	if !state.paused {
		plot_step(state, k.ui.dt_s)
		ui.request_redraw(k.ui) // Without this the app sleeps until there is input
	}
	look := new(Look, context.temp_allocator)
	look^ = { &host.theme, state }

	if kit.col(k, { id = "root", width = ui.size_grow(), height = ui.size_grow(), pad_lp = { 16, 16 }, gap_lp = 12, flags = { .Scroll_Y } }) {
		if kit.row(k, { id = "top", width = ui.size_grow(), gap_lp = 12 }) {
			picture(k, "1. Shapes", "Four corners each", shapes_draw, look)
			picture(k, "2. Lines", "Left: pieces. Right: one line", lines_draw, look)
		}
		if kit.row(k, { id = "bottom", width = ui.size_grow(), gap_lp = 12 }) {
			picture(k, "3. A live plot", "Area, line, limit", plot_draw, look)
			picture(k, "4. One shadow for three parts", "Left: one each. Right: shared", shadows_draw, look)
		}
		kit.toggle(k, "Pause the plot (then nothing is drawn any more)###pause", &state.paused)
	}
}

main :: proc() {
	host: app.App
	if app.init(&host, { width = ui.size_lp(660), height = ui.size_lp(560), title = "Demo — Shapes", options = { .Quit_On_Escape } }) {
		defer app.shutdown(&host)

		state: State
		app.run(&host, &state, { frame = shapes_frame })
	}
}
