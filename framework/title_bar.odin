package framework

// =================================================================================================
// Opt-In Frameless Custom Title Bar Kit Helper (`kit_title_bar` + `kit_title_bar_window_controls`)
// Automatically registers solved interactive control rects for WM_NCHITTEST & Win11 HTMAXBUTTON.
// =================================================================================================

TITLE_BAR_HEIGHT_DEFAULT_LP :: f32(34.0)

@(deferred_in_out = kit_title_bar_end)
kit_title_bar :: proc(app: ^App, height_lp: f32 = TITLE_BAR_HEIGHT_DEFAULT_LP) -> bool {
	return kit_title_bar_begin(app, height_lp)
}

kit_title_bar_begin :: proc(app: ^App, height_lp: f32 = TITLE_BAR_HEIGHT_DEFAULT_LP) -> bool {
	assert(app != nil)
	win   := os_window_get(&app.os, app.window)
	scale := max(app.ui.dpi_scale, 0.25)
	win.title_bar_height_px   = i32(height_lp * scale)
	win.title_bar_max_rect_px = {}

	style := UI_Box_Style{
		fill_color   = app.theme.ground,
		border_color = app.theme.hair,
		borders_px   = { 0, 0, 1, 0 },
	}
	return ui_push_container(&app.ui, .Row, {
		id          = "__app_title_bar",
		width       = size_grow(),
		height      = size_px(height_lp),
		pad_px      = { 10, 0 },
		gap_px      = 6,
		cross_align = .Center,
		flags       = { .Draw_Background, .Draw_Border },
		style       = style,
	})
}

kit_title_bar_end :: proc(app: ^App, _: f32, open: bool) {
	if open {
		ui_pop_parent(&app.ui)
	}
}

// Right-aligned Minimize / Maximize-Restore (Win11 HTMAXBUTTON Snap Layouts!) / Close caption buttons.
kit_title_bar_window_controls :: proc(app: ^App) {
	assert(app != nil)
	win   := os_window_get(&app.os, app.window)
	kit   := app_kit(app)
	theme := kit.theme
	is_max := os_window_is_maximized(&app.os, app.window)

	if ui_row(&app.ui, { id = "__win_ctrls", gap_px = 2, cross_align = .Center }) {
		if kit_icon_button(kit, "__win_min", .Minus, { variant = .Ghost, size = .Md, width = size_px(32) }, 14.0).clicked {
			os_window_minimize(&app.os, app.window)
		}

		// Maximize/Restore button: WM_NCHITTEST returns HTMAXBUTTON over its solved rect so Win11
		// displays native Snap Layouts on hover, while WM_NCLBUTTONUP toggles maximize!
		max_id    := ui_id_from_string(&app.ui, "__win_max")
		max_sig   := ui_interact(&app.ui, max_id, { .Clickable })
		max_hover := max_sig.hovered || win.title_bar_max_hovered
		max_style := UI_Box_Style{
			font_id       = .Icons,
			font_size_px  = 13.0,
			radii_px      = radii_all(5),
			text_centered = true,
			text_color    = theme.ink if max_hover else theme.ink2,
		}
		max_flags := UI_Box_Flags{ .Clickable, .Draw_Text }
		if max_hover {
			max_flags += { .Draw_Background }
			max_style.fill_color = color_with_alpha(theme.face2, 185)
		}
		_ = ui_push_box(&app.ui, {
			id    = max_id,
			flags = max_flags,
			size  = { size_px(32), size_px(26) },
			style = max_style,
			text  = ui_icon_str(.Contract if is_max else .Maximise),
		})
		if max_sig.clicked {
			os_window_toggle_maximize(&app.os, app.window)
		}
		if rect, has_rect := ui_last_rect(&app.ui, max_id); has_rect {
			win.title_bar_max_rect_px = {
				i32(rect.x_px),
				i32(rect.y_px),
				i32(rect.x_px + rect.width_px),
				i32(rect.y_px + rect.height_px),
			}
		}

		if kit_icon_button(kit, "__win_close", .Close, { variant = .Danger, size = .Md, width = size_px(32) }, 15.0).clicked {
			os_window_close(&app.os, app.window)
		}
	}
}

// Called automatically in `app_end_frame` after layout solves: records every interactive box overlapping
// the title bar strip so WM_NCHITTEST returns HTCLIENT over buttons and HTCAPTION over blank drag space.
@(private)
app_sync_title_bar_hit_rects :: proc(app: ^App, win: ^OS_Window) {
	win.title_bar_client_rect_count = 0
	if win.title_bar_height_px <= 0 do return

	// When a modal dropdown/menu is open, disable caption dragging so clicks dismiss the popup cleanly.
	if app.ui.cur_modal_active {
		win.title_bar_max_rect_px = {}
		win.title_bar_client_rects_px[0] = { 0, 0, win.client_width_px, win.title_bar_height_px }
		win.title_bar_client_rect_count  = 1
		return
	}

	bar_h := f32(win.title_bar_height_px)
	for box_idx in 1 ..< app.ui.box_count {
		box := &app.ui.boxes[box_idx]
		if box.rect.width_px <= 0 || box.rect.height_px <= 0 do continue
		if box.rect.y_px >= bar_h do continue
		if .Clickable not_in box.flags && box.layer == 0 do continue
		if win.title_bar_client_rect_count >= OS_TITLE_BAR_RECT_CAP do break

		win.title_bar_client_rects_px[win.title_bar_client_rect_count] = {
			i32(box.rect.x_px),
			i32(box.rect.y_px),
			i32(box.rect.x_px + box.rect.width_px),
			i32(box.rect.y_px + box.rect.height_px),
		}
		win.title_bar_client_rect_count += 1
	}
}
