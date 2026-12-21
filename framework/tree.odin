package framework

import "core:fmt"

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

Kit_Tree_Result :: struct {
	clicked_id: u64,
	toggled_id: u64,
}


kit_tree :: proc(
	kit: UI_Kit,
	id_str: string,
	rows: []Kit_Tree_Row,
	selected_id: u64 = 0,
	row_height_px: f32 = 22.0,
	loc := #caller_location,
) -> (
	result: Kit_Tree_Result,
) {
	theme := kit.theme
	ui := kit.ui
	scale := ui.dpi_scale

	if kit_scroll_col(kit, {id = id_str, width = size_grow(), height = size_grow()}, loc) {
		scroll_id := ui.boxes[ui.parent_stack[ui.parent_depth - 1]].id
		visible_range := kit_list_range(ui, scroll_id, len(rows), row_height_px)

		if visible_range.top_spacer_px > 0 {
			_ = ui_push_box(
				ui,
				UI_Box {
					id = ui_id_from_string(ui, "__tree_top"),
					size = {size_px(1), size_px(visible_range.top_spacer_px)},
				},
			)
		}

		INDENT_STEP_PX :: f32(14.0)
		for row_idx in visible_range.first_row ..< visible_range.last_row {
			row := rows[row_idx]
			is_selected := selected_id != 0 && row.id == selected_id
			row_id_str := fmt.tprintf("__tree_row_%d", row.id)
			row_id := ui_id_from_string(ui, row_id_str)
			row_signal := ui_interact(ui, row_id, {.Clickable})
			if row_signal.clicked {
				result.clicked_id = row.id
			}

			row_style := UI_Box_Style {
				radii_px = radii_all(4),
			}
			if is_selected {
				row_style.fill_color = theme.sel1
			} else if row_signal.hovered {
				row_style.fill_color = theme.face1
			}

			if ui_row(
				ui,
				{
					id = row_id_str,
					width = size_grow(),
					height = size_px(row_height_px),
					pad_px = {4, 0},
					gap_px = 4,
					cross_align = .Center,
					flags = {.Clickable, .Clip_Children},
					style = row_style,
				},
			) {
				// Subtle vertical indent guide hairlines + indentation spacer
				if row.depth > 0 {
					if row_rect, has_rect := ui_last_rect(ui, row_id); has_rect {
						for depth_idx in u16(0) ..< row.depth {
							guide_x_px :=
								row_rect.x_px +
								(4.0 + f32(depth_idx) * INDENT_STEP_PX + 7.0) * scale
							_ = ui_push_box(
								ui,
								UI_Box {
									id = ui_id_from_string(
										ui,
										fmt.tprintf("__guide_%d", depth_idx),
									),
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
					_ = ui_push_box(
						ui,
						UI_Box {
							id = ui_id_from_string(ui, "__indent"),
							size = {size_px(f32(row.depth) * INDENT_STEP_PX), size_px(1)},
						},
					)
				}

				// Disclosure chevron (or matching 16 px blank slot so leaves align with sibling folders)
				if .HasChildren in row.flags {
					chevron_id := ui_id_from_string(ui, "__chevron")
					chevron_signal := ui_interact(ui, chevron_id, {.Clickable, .Draw_Text})
					if chevron_signal.clicked {
						result.toggled_id = row.id
					}
					_ = ui_push_box(
						ui,
						UI_Box {
							id = chevron_id,
							flags = {.Clickable, .Draw_Text},
							size = {size_px(16), size_px(16)},
							text = "v" if .Expanded in row.flags else ">",
							style = UI_Box_Style {
								font_id = .Mono_500,
								font_size_px = 10.5,
								text_centered = true,
								text_color = theme.ink if chevron_signal.hovered else theme.dim,
							},
						},
					)
				} else {
					_ = ui_push_box(
						ui,
						UI_Box {
							id = ui_id_from_string(ui, "__leaf_pad"),
							size = {size_px(16), size_px(16)},
						},
					)
				}

				// Ellipsized node label
				_ = ui_push_box(
					ui,
					UI_Box {
						id = ui_id_from_string(ui, "__label"),
						flags = {.Draw_Text, .Clip_Children},
						size = {size_grow(), size_px(row_height_px)},
						text = row.label,
						style = UI_Box_Style {
							font_id = .Sans_500 if (is_selected ||.HasChildren in row.flags) else .Sans_400,
							font_size_px = 12.0,
							text_vcentered = true,
							text_overflow = .Ellipsis,
							text_color = theme.lime_line if is_selected else (theme.ink if .HasChildren in row.flags else theme.ink2),
						},
					},
				)

				if len(row.badge) > 0 {
					kit_mono(kit, row.badge, .Dim, 10.5)
				}
				// Reserve trailing gutter so badges never collide with the vertical scrollbar thumb.
				_ = ui_push_box(
					ui,
					UI_Box{
						id   = ui_id_from_string(ui, "__scroll_pad"),
						size = {size_px(10), size_px(1)},
					},
				)
			}
		}

		if visible_range.bot_spacer_px > 0 {
			_ = ui_push_box(
				ui,
				UI_Box {
					id = ui_id_from_string(ui, "__tree_bot"),
					size = {size_px(1), size_px(visible_range.bot_spacer_px)},
				},
			)
		}
	}

	return result
}
