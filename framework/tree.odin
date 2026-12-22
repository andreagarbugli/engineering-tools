package framework

// =================================================================================================
// Non-Recursive Virtualized Flat Tree View (`kit_tree`)
// =================================================================================================

Kit_Tree_Row_Flag :: enum u8 {
	HasChildren,
	Expanded,
}
Kit_Tree_Row_Flags :: bit_set[Kit_Tree_Row_Flag;u8]

Kit_Tree_Row :: struct {
	id:    u64,
	label: string,
	badge: string,
	depth: u16,
	flags: Kit_Tree_Row_Flags,
}

Kit_Tree_Flag :: enum u8 {
	Hide_Guides,     // Suppress subtle vertical indent guide hairlines
	Full_Row_Toggle, // Clicking anywhere on a folder row sets toggled_id
}
Kit_Tree_Flags :: bit_set[Kit_Tree_Flag; u8]

Kit_Tree_Desc :: struct {
	flags:          Kit_Tree_Flags,
	row_height_px:  f32,    // 0 -> 22.0 px
	indent_step_px: f32,    // 0 -> 14.0 px
}

Kit_Tree_Result :: struct {
	clicked_id: u64,
	toggled_id: u64,
}

kit_tree :: proc(
	kit: UI_Kit,
	id_str: string,
	rows: []Kit_Tree_Row,
	selected_id: u64 = 0,
	desc: Kit_Tree_Desc = {},
	loc := #caller_location,
) -> (
	result: Kit_Tree_Result,
) {
	theme          := kit.theme
	ui             := kit.ui
	scale          := ui.dpi_scale
	row_height_px  := desc.row_height_px if desc.row_height_px > 0 else 22.0
	indent_step_px := desc.indent_step_px if desc.indent_step_px > 0 else 14.0

	if kit_scroll_col(kit, {id = id_str, width = size_grow(), height = size_grow()}, loc) {
		scroll_id := ui.boxes[ui.parent_stack[ui.parent_depth - 1]].id
		visible_range := kit_list_range(ui, scroll_id, len(rows), row_height_px)
		has_focus     := len(rows) > 0 && ui_focusable(ui, scroll_id)

		if visible_range.top_spacer_px > 0 {
			_ = ui_push_box(
				ui,
				{
					id   = ui_id_from_string(ui, "__tree_top"),
					size = {size_px(1), size_px(visible_range.top_spacer_px)},
				},
			)
		}

		for row_idx in visible_range.first_row ..< visible_range.last_row {
			row         := rows[row_idx]
			is_selected := selected_id != 0 && row.id == selected_id
			row_id      := ui_id_from_int(ui, "__tree_row", int(row.id))
			row_signal  := ui_interact(ui, row_id, {.Clickable})
			if row_signal.clicked {
				result.clicked_id = row.id
				ui.focus_id       = scroll_id
				if .Full_Row_Toggle in desc.flags && .HasChildren in row.flags {
					result.toggled_id = row.id
				}
			}

			row_style := UI_Box_Style{
				radii_px = radii_all(theme.radius_item_px),
			}
			if is_selected {
				row_style.fill_color = theme.sel1
				if has_focus && ui.focus_by_keyboard {
					row_style.borders_px   = borders_all(1)
					row_style.border_color = theme.focus
				}
			} else if row_signal.hovered_within {
				row_style.fill_color = theme.hover
			}

			if ui_row(
				ui,
				{
					id_override = row_id,
					width       = size_grow(),
					height      = size_px(row_height_px),
					pad_px      = {4, 0},
					gap_px      = 4,
					cross_align = .Center,
					flags       = {.Clickable, .Clip_Children},
					style       = row_style,
				},
			) {
				// Subtle vertical indent guide hairlines + indentation spacer
				if row.depth > 0 {
					if .Hide_Guides not_in desc.flags {
						if row_rect, has_rect := ui_last_rect(ui, row_id); has_rect {
							for depth_idx in u16(0) ..< row.depth {
								guide_x_px :=
									row_rect.x_px +
									(4.0 + f32(depth_idx) * indent_step_px + 7.0) * scale
								_ = ui_push_box(
									ui,
									{
										id = ui_id_from_int(ui, "__guide", int(depth_idx)),
										flags = {.Floating, .Draw_Background},
										floating_rect = {
											guide_x_px,
											row_rect.y_px,
											max(1.0 * scale, 1.0),
											row_rect.height_px,
										},
										style = UI_Box_Style{fill_color = theme.hair},
									},
								)
							}
						}
					}
					_ = ui_push_box(
						ui,
						{
							id   = ui_id_from_string(ui, "__indent"),
							size = {size_px(f32(row.depth) * indent_step_px), size_px(1)},
						},
					)
				}

				// Disclosure chevron (or matching 16 px blank slot so leaves align with sibling folders)
				if .HasChildren in row.flags {
					chevron_id     := ui_id_from_string(ui, "__chevron")
					chevron_signal := ui_interact(ui, chevron_id, {.Clickable, .Draw_Text})
					if chevron_signal.clicked {
						result.toggled_id = row.id
						ui.focus_id       = scroll_id
					}
					_ = ui_push_box(
						ui,
						{
							id    = chevron_id,
							flags = {.Clickable, .Draw_Text},
							size  = {size_px(16), size_px(16)},
							text  = ui_icon_str(.Chevron_Down if .Expanded in row.flags else .Chevron_Right),
							style = UI_Box_Style{
								font_id       = .Icons,
								font_size_px  = 13.0,
								text_centered = true,
								text_color    = theme.ink if chevron_signal.hovered else theme.dim,
							},
						},
					)
				} else {
					_ = ui_push_box(
						ui,
						{
							id   = ui_id_from_string(ui, "__leaf_pad"),
							size = {size_px(16), size_px(16)},
						},
					)
				}

				// Ellipsized node label
				_ = ui_push_box(
					ui,
					{
						id    = ui_id_from_string(ui, "__label"),
						flags = {.Draw_Text, .Clip_Children},
						size  = {size_grow(), size_px(row_height_px)},
						text  = row.label,
						style = UI_Box_Style{
							font_id        = .Sans_500 if (is_selected || .HasChildren in row.flags) else .Sans_400,
							font_size_px   = theme.text_px[.Control],
							text_vcentered = true,
							text_overflow  = .Ellipsis,
							text_color     = theme.lime_line if is_selected else (theme.ink if .HasChildren in row.flags else theme.ink2),
						},
					},
				)

				if len(row.badge) > 0 {
					kit_mono(kit, row.badge, .Dim, theme.text_px[.Caption])
				}
				// Reserve trailing gutter in overlay modes so badges never collide with the scrollbar thumb.
				if ui.scrollbar_mode != .Gutter {
					_ = ui_push_box(
						ui,
						{
							id   = ui_id_from_string(ui, "__scroll_pad"),
							size = {size_px(ui_metric_scrollbar_gutter_px(theme.metrics)), size_px(1)},
						},
					)
				}
			}
		}

		if visible_range.bot_spacer_px > 0 {
			_ = ui_push_box(
				ui,
				{
					id   = ui_id_from_string(ui, "__tree_bot"),
					size = {size_px(1), size_px(visible_range.bot_spacer_px)},
				},
			)
		}

		// Keyboard navigation (arrows, Home/End, Page keys, Enter folds) + auto-scroll when tree has focus.
		if has_focus {
			row_h_phys := row_height_px * max(scale, 0.25)
			_, _, view_px, _ := ui_scroll_info(ui, scroll_id)
			page_rows  := max(int(view_px.y / row_h_phys) - 1, 1)
			cur_idx := -1
			for scan_idx in 0 ..< len(rows) {
				if rows[scan_idx].id == selected_id {
					cur_idx = scan_idx
					break
				}
			}

			next_idx := -1
			if input_consume_key_press(ui.events, .Down, {}, true) {
				next_idx = 0 if cur_idx < 0 else min(cur_idx + 1, len(rows) - 1)
			} else if input_consume_key_press(ui.events, .Up, {}, true) {
				next_idx = 0 if cur_idx < 0 else max(cur_idx - 1, 0)
			} else if input_consume_key_press(ui.events, .Page_Down, {}, true) {
				next_idx = min(max(cur_idx, 0) + page_rows, len(rows) - 1)
			} else if input_consume_key_press(ui.events, .Page_Up, {}, true) {
				next_idx = max(cur_idx - page_rows, 0)
			} else if input_consume_key_press(ui.events, .Home) {
				next_idx = 0
			} else if input_consume_key_press(ui.events, .End) {
				next_idx = len(rows) - 1
			} else if cur_idx >= 0 && input_consume_key_press(ui.events, .Enter) {
				if .HasChildren in rows[cur_idx].flags {
					result.toggled_id = rows[cur_idx].id
				} else {
					result.clicked_id = rows[cur_idx].id
				}
			} else if cur_idx >= 0 && input_consume_key_press(ui.events, .Right) {
				cur_row := rows[cur_idx]
				if .HasChildren in cur_row.flags && .Expanded not_in cur_row.flags {
					result.toggled_id = cur_row.id
				} else if cur_idx + 1 < len(rows) && rows[cur_idx + 1].depth > cur_row.depth {
					next_idx = cur_idx + 1
				}
			} else if cur_idx >= 0 && input_consume_key_press(ui.events, .Left) {
				cur_row := rows[cur_idx]
				if .HasChildren in cur_row.flags && .Expanded in cur_row.flags {
					result.toggled_id = cur_row.id
				} else if cur_row.depth > 0 {
					for back_idx := cur_idx - 1; back_idx >= 0; back_idx -= 1 {
						if rows[back_idx].depth < cur_row.depth {
							next_idx = back_idx
							break
						}
					}
				}
			}

			if next_idx >= 0 && next_idx != cur_idx {
				result.clicked_id = rows[next_idx].id
				ui_scroll_show_range(ui, scroll_id, f32(next_idx) * row_h_phys, f32(next_idx + 1) * row_h_phys)
			}
		}
	}

	return result
}
