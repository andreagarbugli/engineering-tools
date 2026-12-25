package app

import "core:fmt"
import "core:math"
import "core:time"
import "../base"
import "../platform"
import "../gfx"
import "../font"
import "../ui"
import "../kit"

// =================================================================================================
// Debug HUD (F11)
// =================================================================================================

DEBUG_HUD_HISTORY_COUNT :: 60
DEBUG_HUD_WIDTH_LP      :: f32(284.0)
DEBUG_HUD_HEIGHT_LP     :: f32(230.0)
DEBUG_HUD_LINE_H_LP     :: f32(22.0)
DEBUG_HUD_GRAPH_H_LP    :: f32(54.0)

Debug_Hud_State :: struct {
	open:               bool,
	force_redraw:       bool,
	pos_initialized:    bool,
	pos_px:             [2]f32,

	cpu_ms_history:     [DEBUG_HUD_HISTORY_COUNT]f32,
	gpu_ms_history:     [DEBUG_HUD_HISTORY_COUNT]f32,
	history_cursor:     int,
	history_count:      int,
	frame_count:        u64,

	app_box_count:      int,
	app_box_limit:      int, // ctx.box_count before DevTools/HUD adds its boxes
	app_wrapped_lines:  int,
	app_max_layer:      u8,
	last_draw_calls:    u32,
	last_instances:     u32,
}

@(private = "file")
Debug_Sparkline_Ctx :: struct {
	hud:   ^Debug_Hud_State,
	theme: ^kit.Theme,
}

@(private = "file")
debug_hud_sparkline_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
	draw_ctx := cast(^Debug_Sparkline_Ctx)user_data
	if draw_ctx == nil || draw_ctx.hud == nil || draw_ctx.theme == nil do return

	hud   := draw_ctx.hud
	theme := draw_ctx.theme
	rect  := box.rect
	clip  := box.clip_px
	if rect.width_px <= 4 || rect.height_px <= 4 do return

	// 16.67 ms budget line
	MAX_SCALE_MS :: f32(24.0)
	line_16_y := rect.y_px + rect.height_px * (1.0 - 16.67 / MAX_SCALE_MS)
	ui.push_primitive(ctx, base.Primitive_Instance{
		pos_px     = { rect.x_px, math.round(line_16_y) },
		size_px    = { rect.width_px, 1.0 },
		clip_px    = clip,
		fill_color = base.color_with_alpha(theme.amber, 110),
		kind       = .Rect,
	})

	sample_count := hud.history_count
	if sample_count < 2 do return

	step_x := rect.width_px / f32(DEBUG_HUD_HISTORY_COUNT - 1)
	start_idx := (hud.history_cursor - sample_count + DEBUG_HUD_HISTORY_COUNT) % DEBUG_HUD_HISTORY_COUNT

	plot_series :: proc(
		ctx:          ^ui.State,
		samples:      ^[DEBUG_HUD_HISTORY_COUNT]f32,
		start_idx:    int,
		sample_count: int,
		rect:         base.Rect,
		clip:         [4]f32,
		step_x:       f32,
		color:        base.Color,
	) {
		prev_pos: [2]f32
		for idx in 0 ..< sample_count {
			ring_idx := (start_idx + idx) % DEBUG_HUD_HISTORY_COUNT
			val_norm := clamp(samples[ring_idx] / MAX_SCALE_MS, 0.0, 1.0)
			cur_pos  := [2]f32{
				rect.x_px + f32(idx) * step_x,
				rect.y_px + rect.height_px - 2.0 - val_norm * max(rect.height_px - 4.0, 1.0),
			}
			if idx > 0 {
				ui.push_primitive(ctx, base.Primitive_Instance{
					pos_px     = prev_pos,
					size_px    = cur_pos,
					radii_px   = { 1.15, 0, 0, 0 },
					clip_px    = clip,
					fill_color = color,
					kind       = .Capsule,
				})
			}
			prev_pos = cur_pos
		}
	}

	plot_series(ctx, &hud.gpu_ms_history, start_idx, sample_count, rect, clip, step_x, theme.ok)
	plot_series(ctx, &hud.cpu_ms_history, start_idx, sample_count, rect, clip, step_x, theme.lime_line)
}

@(private)
debug_hud_record_frame :: proc(host: ^App, cpu_ms: f32, gpu_ms: f32, draw_calls: u32, instances: u32) {
	hud, ctx := &host.debug_hud, &host.ui
	hud.frame_count    += 1
	hud.last_draw_calls = draw_calls
	hud.last_instances  = instances
	if !hud.open do return

	// Count wrapped lines produced by layout_solve for app boxes only (excluding DevTools/HUD).
	wrapped := 0
	limit   := min(hud.app_box_limit, ctx.box_count)
	for box_idx in int(ui.BOX_ROOT) + 1 ..< limit {
		wrapped += int(ctx.box_draws[box_idx].line_count)
	}
	hud.app_wrapped_lines = wrapped

	hud.cpu_ms_history[hud.history_cursor] = cpu_ms
	hud.gpu_ms_history[hud.history_cursor] = gpu_ms
	hud.history_cursor = (hud.history_cursor + 1) % DEBUG_HUD_HISTORY_COUNT
	if hud.history_count < DEBUG_HUD_HISTORY_COUNT {
		hud.history_count += 1
	}
}

// Taken before the HUD adds its own boxes.
@(private)
debug_hud_snapshot :: proc(host: ^App) {
	hud, ctx := &host.debug_hud, &host.ui
	hud.app_box_limit = ctx.box_count
	hud.app_box_count = max(ctx.box_count - 2, 0)
	hud.app_max_layer = ctx.max_layer_used
	if hud.force_redraw do ui.request_redraw(ctx)
}

// Shared by the floating HUD and the docked panel.
@(private)
debug_hud_body :: proc(k: kit.Kit, host: ^App) {
	hud, ctx, theme := &host.debug_hud, &host.ui, k.theme
	has_drops       := host.prims.dropped_count > 0 || ctx.dropped_box_count > 0

	cpu_ms := f32(time.duration_milliseconds(host.cpu_last_duration))
	gpu_ms := gfx.gpu_last_ms(&host.rhi)
	eff_ms := max(max(cpu_ms, gpu_ms), 0.01)
	eff_hz := min(1000.0 / eff_ms, 9999.0)

	if kit.row(k, { id = "__dbg_timing", width = ui.size_grow(), gap_lp = 8, cross_align = .Center }) {
		kit.mono_f(k, "CPU %.2fms", cpu_ms, tone = .Accent, size_lp = theme.text_lp[.Small])
		kit.mono_f(k, "GPU %.2fms", gpu_ms, tone = .Primary, size_lp = theme.text_lp[.Small])
		kit.spacer(k)
		kit.mono_f(k, "%.0f fps*", eff_hz, tone = .Dim, size_lp = theme.text_lp[.Caption])
	}

	spark_ctx := new(Debug_Sparkline_Ctx, context.temp_allocator)
	spark_ctx^ = Debug_Sparkline_Ctx{ hud = hud, theme = theme }
	_ = ui.push_box(ctx, {
		id               = ui.id_from_string(ctx, "__dbg_sparkline"),
		flags            = { .Draw_Background, .Draw_Border, .Clip_Children },
		size             = { ui.size_grow(), ui.size_lp(DEBUG_HUD_GRAPH_H_LP) },
		style            = ui.Box_Style{
			fill_color   = base.color_with_alpha(theme.well, 210),
			border_color = theme.hair,
			borders_px   = base.borders_all(1),
			radii_lp     = base.radii_all(theme.radius_item_lp),
		},
		custom_draw      = debug_hud_sparkline_draw,
		custom_draw_data = spark_ctx,
	})

	kit.mono_f(k, "Draws %d  |  Inst %d / %d", hud.last_draw_calls, hud.last_instances, len(host.prims.items), tone = .Secondary, size_lp = theme.text_lp[.Caption])
	kit.mono_f(k, "Boxes %d / %d  |  Wrap %d  |  L%d", hud.app_box_count, len(ctx.boxes), hud.app_wrapped_lines, hud.app_max_layer, tone = .Secondary, size_lp = theme.text_lp[.Caption])
	kit.mono_f(k, "Glyphs %d/%d  |  AtlasY %d/%d", host.text.glyph_cache_count, font.GLYPH_CACHE_CAPACITY, host.text.atlas_packer.next_y_px, host.text.atlas_packer.height_px, tone = .Dim, size_lp = theme.text_lp[.Caption])
	kit.mono_f(k, "Runs %d/%d  |  Tex %d/%d  |  Alloc %d", font.run_cache_count(&host.text), font.RUN_CACHE_CAPACITY * 2, gfx.texture_live_count(&host.rhi), gfx.TEXTURE_CAPACITY - 1, host.frame_alloc_count, tone = .Dim, size_lp = theme.text_lp[.Caption])
	if has_drops {
		kit.mono_f(k, "DROPPED: %d prims, %d boxes", host.prims.dropped_count, ctx.dropped_box_count, tone = .Accent, size_lp = theme.text_lp[.Caption])
	}

	kit.divider(k)

	if kit.row(k, { id = "__dbg_toggles", width = ui.size_grow(), gap_lp = 4, flags = { .Wrap_Children } }) {
		ovf_on := .Highlight_Overflow in ctx.debug_flags
		if kit.button(k, "Overflow###dbg_ovf", { variant = .Ghost, size = .Sm, selected = ovf_on }).clicked {
			ctx.debug_flags ~= { .Highlight_Overflow }
		}
		dup_on := .Highlight_Duplicate_Ids in ctx.debug_flags
		if kit.button(k, "Dup IDs###dbg_dup", { variant = .Ghost, size = .Sm, selected = dup_on }).clicked {
			ctx.debug_flags ~= { .Highlight_Duplicate_Ids }
		}
		if kit.button(k, "60fps###dbg_60", { variant = .Ghost, size = .Sm, selected = hud.force_redraw }).clicked {
			hud.force_redraw = !hud.force_redraw
		}
	}

	if ctx.debug_flags != {} {
		kit.mono_f(k, "Diag: overflow=%d  dup_id=%d", ctx.debug_overflow_count, ctx.debug_duplicate_id_count, tone = .Accent, size_lp = theme.text_lp[.Caption])
	}
}

// The floating HUD. Called by end_frame while it is open.
@(private)
debug_hud :: proc(host: ^App) {
	assert(host != nil)
	hud := &host.debug_hud
	if !hud.open do return

	ctx   := &host.ui
	theme := &host.devtools.theme
	k     := kit.create(ctx, theme, host.fonts)
	scale := max(ctx.dpi_scale, 0.25)

	debug_hud_snapshot(host)

	hud_w_px := DEBUG_HUD_WIDTH_LP * scale
	has_drops := host.prims.dropped_count > 0 || ctx.dropped_box_count > 0
	hud_h_lp  := DEBUG_HUD_HEIGHT_LP
	if ctx.debug_flags != {} do hud_h_lp += DEBUG_HUD_LINE_H_LP
	if has_drops            do hud_h_lp += DEBUG_HUD_LINE_H_LP
	hud_h_px := hud_h_lp * scale
	margin   := 12.0 * scale

	if !hud.pos_initialized {
		// Below a custom title bar, or it covers the window's close button.
		win := platform.window_get(&host.os, host.window)
		top_px := margin + f32(win.title_bar_height_px)
		hud.pos_px          = { max(ctx.viewport_size_px.x - hud_w_px - margin, margin), top_px }
		hud.pos_initialized = true
	}
	hud.pos_px.x = clamp(hud.pos_px.x, 4.0 * scale, max(ctx.viewport_size_px.x - hud_w_px - 4.0 * scale, 4.0 * scale))
	hud.pos_px.y = clamp(hud.pos_px.y, 4.0 * scale, max(ctx.viewport_size_px.y - hud_h_px - 4.0 * scale, 4.0 * scale))

	hud_rect := base.Rect{
		x_px      = math.round(hud.pos_px.x),
		y_px      = math.round(hud.pos_px.y),
		width_px  = math.round(hud_w_px),
		height_px = math.round(hud_h_px),
	}

	panel_style := ui.Box_Style{
		fill_color       = base.color_with_alpha(theme.menu, 242),
		border_color     = base.color_with_alpha(theme.lit, 180),
		borders_px       = base.borders_all(1),
		radii_lp         = base.radii_all(theme.radius_panel_lp),
		shadow_color     = theme.pop_shadow,
		shadow_offset_lp = { 0, 8 },
		shadow_blur_lp   = 20,
	}

	// On the top layer, so what lies below gets neither clicks nor wheel.
	prev_overlay_depth := ctx.overlay_depth
	ctx.overlay_depth    = ui.LAYER_COUNT - 2
	defer ctx.overlay_depth = prev_overlay_depth

	if ui.overlay(ctx, hud_rect, {
		id     = "__debug_hud_panel",
		pad_lp = { 10, 8 },
		gap_lp = 6,
		flags  = { .Clip_Children },
		style  = panel_style,
	}) {
		drag_id  := ui.id_from_string(ctx, "__dbg_drag_hdr")
		drag_sig := ui.interact(ctx, drag_id, { .Clickable, .Draggable })
		if drag_sig.dragging {
			hud.pos_px += drag_sig.drag_delta_px
			ctx.desired_cursor = .Hand
		} else if drag_sig.hovered {
			ctx.desired_cursor = .Hand
		}

		if ui.row(ctx, { id_override = drag_id, width = ui.size_grow(), gap_lp = 6, cross_align = .Center, flags = { .Clickable, .Draggable } }) {
			kit.heading(k, fmt.tprintf("Telemetry HUD (%v)", host.debug_hud_key), theme.text_lp[.Control])
			kit.spacer(k)
			if kit.icon_button(k, "dbg_dock", .Panel_Right, { variant = .Ghost, size = .Sm, tooltip = "Dock at the side" }).clicked {
				host.devtools.floating = false
			}
			if kit.icon_button(k, "dbg_close", .Close, { variant = .Ghost, size = .Sm }).clicked {
				hud.open = false
			}
		}

		debug_hud_body(k, host)
	}
}
