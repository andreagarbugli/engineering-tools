package framework

import "core:fmt"
import "core:math"
import "core:time"

// =================================================================================================
// Opt-In Translucent Debug & Telemetry HUD Overlay (Toggle with F11, Zero Cost When Closed)
// =================================================================================================

DEBUG_HUD_HISTORY_COUNT :: 60
DEBUG_HUD_WIDTH_LP      :: f32(284.0)
DEBUG_HUD_HEIGHT_LP     :: f32(230.0) // Everything that is always shown
DEBUG_HUD_LINE_H_LP     :: f32(22.0)  // Each optional line
DEBUG_HUD_INSPECT_H_LP  :: f32(66.0)
DEBUG_HUD_GRAPH_H_LP    :: f32(54.0)

Debug_Hud_State :: struct {
	open:               bool,
	inspect_hover:      bool,
	force_redraw:       bool,
	pos_initialized:    bool,
	pos_px:             [2]f32,

	cpu_ms_history:     [DEBUG_HUD_HISTORY_COUNT]f32,
	gpu_ms_history:     [DEBUG_HUD_HISTORY_COUNT]f32,
	history_cursor:     int,
	history_count:      int,
	frame_count:        u64,

	// Captured before HUD emission so metrics reflect the app's own scene (not the HUD's boxes).
	app_box_count:      int,
	app_wrapped_lines:  int,
	app_max_layer:      u8,
	last_draw_calls:    u32,
	last_instances:     u32,
}

@(private = "file")
Debug_Sparkline_Ctx :: struct {
	hud:   ^Debug_Hud_State,
	theme: ^UI_Theme,
}

@(private = "file")
debug_hud_sparkline_draw :: proc(ui: ^UI_State, box: ^UI_Box, user_data: rawptr) {
	ctx := cast(^Debug_Sparkline_Ctx)user_data
	if ctx == nil || ctx.hud == nil || ctx.theme == nil do return

	hud   := ctx.hud
	theme := ctx.theme
	rect  := box.rect
	clip  := box.clip_px
	if rect.width_px <= 4 || rect.height_px <= 4 do return

	// Reference 16.67 ms (60 Hz) horizontal budget line across the graph
	MAX_SCALE_MS :: f32(24.0)
	line_16_y := rect.y_px + rect.height_px * (1.0 - 16.67 / MAX_SCALE_MS)
	ui_push_primitive(ui, Primitive_Instance{
		pos_px     = { rect.x_px, math.round(line_16_y) },
		size_px    = { rect.width_px, 1.0 },
		clip_px    = clip,
		fill_color = color_with_alpha(theme.amber, 110),
		kind       = .Rect,
	})

	sample_count := hud.history_count
	if sample_count < 2 do return

	step_x := rect.width_px / f32(DEBUG_HUD_HISTORY_COUNT - 1)
	start_idx := (hud.history_cursor - sample_count + DEBUG_HUD_HISTORY_COUNT) % DEBUG_HUD_HISTORY_COUNT

	plot_series :: proc(
		ui:           ^UI_State,
		samples:      ^[DEBUG_HUD_HISTORY_COUNT]f32,
		start_idx:    int,
		sample_count: int,
		rect:         UI_Rect,
		clip:         [4]f32,
		step_x:       f32,
		color:        Color_Rgba8_Packed,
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
				ui_push_primitive(ui, Primitive_Instance{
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

	plot_series(ui, &hud.gpu_ms_history, start_idx, sample_count, rect, clip, step_x, theme.ok)
	plot_series(ui, &hud.cpu_ms_history, start_idx, sample_count, rect, clip, step_x, theme.lime_line)
}

@(private)
debug_hud_record_frame :: proc(hud: ^Debug_Hud_State, cpu_ms: f32, gpu_ms: f32, draw_calls: u32, instances: u32) {
	hud.frame_count    += 1
	hud.last_draw_calls = draw_calls
	hud.last_instances  = instances
	if !hud.open do return

	hud.cpu_ms_history[hud.history_cursor] = cpu_ms
	hud.gpu_ms_history[hud.history_cursor] = gpu_ms
	hud.history_cursor = (hud.history_cursor + 1) % DEBUG_HUD_HISTORY_COUNT
	if hud.history_count < DEBUG_HUD_HISTORY_COUNT {
		hud.history_count += 1
	}
}

// Emits the draggable translucent DevTools / Telemetry HUD overlay (layer = UI_LAYER_COUNT - 1, non-modal).
// Called automatically by `app_end_frame` when `app.debug_hud.open` is true (toggled via F11).
kit_debug_hud :: proc(app: ^App) {
	assert(app != nil)
	hud := &app.debug_hud
	if !hud.open do return

	ui    := &app.ui
	theme := &app.theme
	kit   := kit_make(ui, theme)
	scale := max(ui.dpi_scale, 0.25)

	// Snapshot app scene metrics BEFORE adding HUD boxes.
	hud.app_box_count     = max(ui.box_count - 2, 0)
	hud.app_wrapped_lines = ui.wrapped_line_count
	hud.app_max_layer     = ui.max_layer_used

	if hud.force_redraw {
		ui_request_redraw(ui)
	}

	hud_w_px := DEBUG_HUD_WIDTH_LP * scale
	has_drops := app.prims.dropped_count > 0 || ui.dropped_box_count > 0
	hud_h_lp  := DEBUG_HUD_HEIGHT_LP
	if hud.inspect_hover    do hud_h_lp += DEBUG_HUD_INSPECT_H_LP
	if ui.debug_flags != {} do hud_h_lp += DEBUG_HUD_LINE_H_LP
	if has_drops            do hud_h_lp += DEBUG_HUD_LINE_H_LP
	hud_h_px := hud_h_lp * scale
	margin   := 12.0 * scale

	if !hud.pos_initialized {
		// Below a custom title bar, or the panel covers the window's own close button.
		win := os_window_get(&app.os, app.window)
		top_px := margin + f32(win.title_bar_height_px)
		hud.pos_px          = { max(ui.viewport_size_px.x - hud_w_px - margin, margin), top_px }
		hud.pos_initialized = true
	}
	hud.pos_px.x = clamp(hud.pos_px.x, 4.0 * scale, max(ui.viewport_size_px.x - hud_w_px - 4.0 * scale, 4.0 * scale))
	hud.pos_px.y = clamp(hud.pos_px.y, 4.0 * scale, max(ui.viewport_size_px.y - hud_h_px - 4.0 * scale, 4.0 * scale))

	hud_rect := UI_Rect{
		x_px      = math.round(hud.pos_px.x),
		y_px      = math.round(hud.pos_px.y),
		width_px  = math.round(hud_w_px),
		height_px = math.round(hud_h_px),
	}

	// Optional DevTools hover element picker (inspect deepest non-HUD box under mouse cursor).
	inspected_id   := UI_ID_NIL
	inspected_rect := UI_Rect{}
	inspected_flags: UI_Box_Flags
	inspected_layer: u8
	if hud.inspect_hover && ui.input != nil && !ui_rect_contains(hud_rect, ui.input.mouse_pos_px) {
		mouse_px := ui.input.mouse_pos_px
		for box_idx := ui.box_count - 1; box_idx > int(UI_BOX_ROOT); box_idx -= 1 {
			candidate := &ui.boxes[box_idx]
			if candidate.id == UI_ID_NIL do continue
			if hit_rect, has_hit := ui_last_hit_rect(ui, candidate.id); has_hit && hit_rect.width_px > 0 && hit_rect.height_px > 0 {
				if ui_rect_contains(hit_rect, mouse_px) {
					inspected_id    = candidate.id
					inspected_rect  = hit_rect
					inspected_flags = candidate.flags
					inspected_layer = candidate.layer
					break
				}
			}
		}
		if inspected_id != UI_ID_NIL {
			ui_push_parent(ui, UI_BOX_ROOT)
			_ = ui_push_box(ui, {
				id            = ui_id_from_string(ui, "__dbg_hover_box"),
				flags         = { .Floating, .Draw_Background, .Draw_Border },
				layer         = UI_LAYER_COUNT - 1,
				floating_rect = inspected_rect,
				style         = UI_Box_Style{
					fill_color   = color_with_alpha(theme.ok, 38),
					border_color = theme.ok,
					borders_px   = borders_all(max(1.5 * scale, 1.0)),
				},
			})
			ui_pop_parent(ui)
		}
	}

	// Translucent floating HUD card (non-modal so user can still interact with app behind it).
	panel_style := UI_Box_Style{
		fill_color       = color_with_alpha(theme.menu, 218),
		border_color     = color_with_alpha(theme.lit, 180),
		borders_px       = borders_all(1),
		radii_px         = radii_all(theme.radius_panel_px),
		shadow_color     = theme.pop_shadow,
		shadow_offset_px = { 0, 8 },
		shadow_blur_px   = 20,
	}

	// A real overlay on the top layer: what lies under the panel must not get its clicks or wheel.
	prev_overlay_depth := ui.overlay_depth
	ui.overlay_depth    = UI_LAYER_COUNT - 2
	defer ui.overlay_depth = prev_overlay_depth

	if ui_overlay(ui, {
		id            = "__debug_hud_panel",
		floating_rect = hud_rect,
		pad_px        = { 10, 8 },
		gap_px        = 6,
		flags         = { .Clip_Children },
		style         = panel_style,
	}) {
		// Draggable title bar
		drag_id  := ui_id_from_string(ui, "__dbg_drag_hdr")
		drag_sig := ui_interact(ui, drag_id, { .Clickable, .Draggable })
		if drag_sig.dragging {
			hud.pos_px += drag_sig.drag_delta_px
			ui.desired_cursor = .Hand
		} else if drag_sig.hovered {
			ui.desired_cursor = .Hand
		}

		if ui_row(ui, { id_override = drag_id, width = size_grow(), gap_px = 6, cross_align = .Center, flags = { .Clickable, .Draggable } }) {
			kit_heading(kit, fmt.tprintf("Telemetry HUD (%v)", app.debug_hud_key), theme.text_px[.Control])
			kit_spacer(kit)
			if kit_icon_button(kit, "dbg_close", .Close, { variant = .Ghost, size = .Sm }).clicked {
				hud.open = false
			}
		}

		cpu_ms := f32(time.duration_milliseconds(app.cpu_last_duration))
		gpu_ms := rhi_gpu_last_ms(&app.rhi)
		eff_ms := max(max(cpu_ms, gpu_ms), 0.01)
		eff_hz := min(1000.0 / eff_ms, 9999.0)

		if kit_row(kit, { id = "__dbg_timing", width = size_grow(), gap_px = 8, cross_align = .Center }) {
			kit_mono_f(kit, "CPU %.2fms", cpu_ms, tone = .Accent, size_px = theme.text_px[.Small])
			kit_mono_f(kit, "GPU %.2fms", gpu_ms, tone = .Primary, size_px = theme.text_px[.Small])
			kit_spacer(kit)
			kit_mono_f(kit, "%.0f fps*", eff_hz, tone = .Dim, size_px = theme.text_px[.Caption])
		}

		// 60-frame CPU (lime) + GPU (teal) sparkline with 16.6 ms budget line
		spark_ctx := new(Debug_Sparkline_Ctx, context.temp_allocator)
		spark_ctx^ = Debug_Sparkline_Ctx{ hud = hud, theme = theme }
		_ = ui_push_box(ui, {
			id               = ui_id_from_string(ui, "__dbg_sparkline"),
			flags            = { .Draw_Background, .Draw_Border, .Clip_Children },
			size             = { size_grow(), size_px(DEBUG_HUD_GRAPH_H_LP) },
			style            = UI_Box_Style{
				fill_color   = color_with_alpha(theme.well, 210),
				border_color = theme.hair,
				borders_px   = borders_all(1),
				radii_px     = radii_all(theme.radius_item_px),
			},
			custom_draw      = debug_hud_sparkline_draw,
			custom_draw_data = spark_ctx,
		})

		// Geometry, batches, caches, & allocations
		kit_mono_f(kit, "Draws %d  |  Inst %d / %d", hud.last_draw_calls, hud.last_instances, len(app.prims.items), tone = .Secondary, size_px = theme.text_px[.Caption])
		kit_mono_f(kit, "Boxes %d / %d  |  Wrap %d  |  L%d", hud.app_box_count, len(ui.boxes), hud.app_wrapped_lines, hud.app_max_layer, tone = .Secondary, size_px = theme.text_px[.Caption])
		kit_mono_f(kit, "Glyphs %d/%d  |  AtlasY %d/%d", app.text.glyph_cache_count, GLYPH_CACHE_CAPACITY, app.text.atlas_packer.next_y_px, GLYPH_ATLAS_SIZE_PX, tone = .Dim, size_px = theme.text_px[.Caption])
		kit_mono_f(kit, "Runs %d/%d  |  Tex %d/%d  |  Alloc %d", text_run_cache_count(&app.text), TEXT_RUN_CACHE_CAPACITY * 2, rhi_texture_live_count(&app.rhi), RHI_TEXTURE_CAPACITY - 1, app.frame_alloc_count, tone = .Dim, size_px = theme.text_px[.Caption])
		if has_drops {
			kit_mono_f(kit, "DROPPED: %d prims, %d boxes", app.prims.dropped_count, ui.dropped_box_count, tone = .Accent, size_px = theme.text_px[.Caption])
		}

		kit_divider(kit)

		// Live DevTools diagnostic toggles
		if kit_row(kit, { id = "__dbg_toggles", width = size_grow(), gap_px = 4, flags = { .Wrap_Children } }) {
			ovf_on := .Highlight_Overflow in ui.debug_flags
			if kit_button(kit, "Overflow###dbg_ovf", { variant = .Ghost, size = .Sm, selected = ovf_on }).clicked {
				ui.debug_flags ~= { .Highlight_Overflow }
			}
			dup_on := .Highlight_Duplicate_Ids in ui.debug_flags
			if kit_button(kit, "Dup IDs###dbg_dup", { variant = .Ghost, size = .Sm, selected = dup_on }).clicked {
				ui.debug_flags ~= { .Highlight_Duplicate_Ids }
			}
			if kit_button(kit, "Inspect###dbg_insp", { variant = .Ghost, size = .Sm, selected = hud.inspect_hover }).clicked {
				hud.inspect_hover = !hud.inspect_hover
			}
			if kit_button(kit, "60fps###dbg_60", { variant = .Ghost, size = .Sm, selected = hud.force_redraw }).clicked {
				hud.force_redraw = !hud.force_redraw
			}
		}

		if ui.debug_flags != {} {
			kit_mono_f(kit, "Diag: overflow=%d  dup_id=%d", ui.debug_overflow_count, ui.debug_duplicate_id_count, tone = .Accent, size_px = theme.text_px[.Caption])
		}

		if hud.inspect_hover {
			if inspected_id != UI_ID_NIL {
				kit_mono_f(
					kit,
					"Hover 0x%08x  L%d  %.0fx%.0f @ %.0f,%.0f",
					u32(u64(inspected_id) & 0xFFFF_FFFF),
					inspected_layer,
					inspected_rect.width_px, inspected_rect.height_px,
					inspected_rect.x_px, inspected_rect.y_px,
					tone = .Primary, size_px = theme.text_px[.Caption],
				)
				kit_mono_f(kit, "Flags: %v", inspected_flags, tone = .Dim, size_px = theme.text_px[.Caption])
			} else {
				kit_mono(kit, "Hover any widget outside HUD to inspect", .Dim, theme.text_px[.Caption])
			}
		}
	}
}
