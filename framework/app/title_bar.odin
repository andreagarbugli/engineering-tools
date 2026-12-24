package app

import "../platform"
import "../font"
import "../ui"
import "../kit"

// =================================================================================================
// Custom Title Bar
// =================================================================================================

TITLE_BAR_HEIGHT_DEFAULT_LP :: f32(34.0)

@(deferred_in_out = title_bar_end)
title_bar :: proc(host: ^App, height_lp: f32 = TITLE_BAR_HEIGHT_DEFAULT_LP) -> bool {
	return title_bar_begin(host, height_lp)
}

title_bar_begin :: proc(host: ^App, height_lp: f32 = TITLE_BAR_HEIGHT_DEFAULT_LP) -> bool {
	assert(host != nil)
	win   := platform.window_get(&host.os, host.window)
	scale := max(host.ui.dpi_scale, 0.25)
	win.title_bar_height_px   = i32(height_lp * scale)
	win.title_bar_max_rect_px = {}

	style := ui.Box_Style{
		fill_color   = host.theme.ground,
		border_color = host.theme.hair,
		borders_px   = { 0, 0, 1, 0 },
	}
	// Across the whole window, also above DevTools: the window buttons stay in the corner.
	return ui.push_container(&host.ui, .Row, {
		id          = "__app_title_bar",
		width       = ui.size_lp((host.ui.viewport_size_px.x + host.devtools.width_px) / scale),
		height      = ui.size_lp(height_lp),
		pad_lp      = { 10, 0 },
		gap_lp      = 6,
		cross_align = .Center,
		flags       = { .Draw_Background, .Draw_Border },
		style       = style,
	})
}

title_bar_end :: proc(host: ^App, _: f32, open: bool) {
	if open {
		ui.pop_parent(&host.ui)
	}
}

title_bar_window_controls :: proc(host: ^App) {
	assert(host != nil)
	win   := platform.window_get(&host.os, host.window)
	k     := make_kit(host)
	theme := k.theme
	is_max := platform.window_is_maximized(&host.os, host.window)

	if ui.row(&host.ui, { id = "__win_ctrls", gap_lp = 2, cross_align = .Center }) {
		if kit.icon_button(k, "__win_min", .Minus, { variant = .Ghost, size = .Md, width = ui.size_lp(32) }, 14.0).clicked {
			platform.window_minimize(&host.os, host.window)
		}

		// WM_NCHITTEST returns HTMAXBUTTON over it, so Win11 shows its snap layouts.
		max_id    := ui.id_from_string(&host.ui, "__win_max")
		max_sig   := ui.interact(&host.ui, max_id, { .Clickable })
		max_hover := max_sig.hovered || win.title_bar_max_hovered
		max_state := kit.Control_State.Hover if max_hover else .Rest
		max_style, max_parts := kit.control_style(theme, .Ghost, max_state)
		max_style.font_id       = font.ICONS
		max_style.font_size_lp  = 13.0
		max_style.text_centered = true
		_ = ui.push_box(&host.ui, {
			id    = max_id,
			flags = { .Clickable, .Draw_Text } | max_parts,
			size  = { ui.size_lp(32), ui.size_lp(theme.control_h_lp[.Md]) },
			style = max_style,
			text  = font.icon_str(.Restore if is_max else .Maximise),
		})
		if max_sig.clicked {
			platform.window_toggle_maximize(&host.os, host.window)
		}
		if rect, has_rect := ui.last_rect(&host.ui, max_id); has_rect {
			win.title_bar_max_rect_px = {
				i32(rect.x_px),
				i32(rect.y_px),
				i32(rect.x_px + rect.width_px),
				i32(rect.y_px + rect.height_px),
			}
		}

		if kit.icon_button(k, "__win_close", .Close, { variant = .Danger_Quiet, size = .Md, width = ui.size_lp(32) }, 15.0).clicked {
			platform.window_close(&host.os, host.window)
		}
	}
}

// After layout: boxes on the bar get the mouse (HTCLIENT), the rest of it drags the window (HTCAPTION).
@(private)
sync_title_bar_hit_rects :: proc(host: ^App, win: ^platform.Window) {
	win.title_bar_client_rect_count = 0
	if win.title_bar_height_px <= 0 do return

	// An open popup closes on a press here, and DevTools picks boxes here: no window drag then.
	if host.ui.cur_modal_layer > 0 || host.devtools.picking {
		win.title_bar_max_rect_px = {}
		win.title_bar_client_rects_px[0] = { 0, 0, win.client_width_px, win.title_bar_height_px }
		win.title_bar_client_rect_count  = 1
		return
	}

	bar_h := f32(win.title_bar_height_px)
	for box_idx in 1 ..< host.ui.box_count {
		box := &host.ui.boxes[box_idx]
		if box.rect.width_px <= 0 || box.rect.height_px <= 0 do continue
		if box.rect.y_px >= bar_h do continue
		if .Clickable not_in box.flags && box.layer == 0 do continue
		if win.title_bar_client_rect_count >= platform.TITLE_BAR_RECT_CAP do break

		win.title_bar_client_rects_px[win.title_bar_client_rect_count] = {
			i32(box.rect.x_px),
			i32(box.rect.y_px),
			i32(box.rect.x_px + box.rect.width_px),
			i32(box.rect.y_px + box.rect.height_px),
		}
		win.title_bar_client_rect_count += 1
	}
}
