package framework

import "core:math"
import "base"
import "font"
import "ui"

// =================================================================================================
// Tree View (virtualized)
// =================================================================================================

TREE_PAD_X_LP      :: f32(4)
TREE_GAP_LP        :: f32(4)
TREE_CHEVRON_W_LP  :: f32(16)
TREE_BADGE_ROOM_LP :: f32(180) // In a narrower tree the labels get the room of the badges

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
	Hide_Guides,
	Full_Row_Toggle, // Not only the chevron
}
Kit_Tree_Flags :: bit_set[Kit_Tree_Flag; u8]

Kit_Tree_Desc :: struct {
	flags:          Kit_Tree_Flags,
	row_height_lp:  f32,    // 0 -> 22
	indent_step_lp: f32,    // 0 -> 14
}

Kit_Tree_Result :: struct {
	clicked_id: u64,
	toggled_id: u64,
	hovered_id: u64,
}

@(private = "file")
Tree_Guides :: struct {
	color:        base.Color,
	active_color: base.Color,
	step_lp:      f32,
	level_count:  i32,
	active_level: i32, // The selected row's parent, -1 = other rows
}

// One line per open parent, centred under its chevron. Not boxes: those would sit where the row was last frame.
@(private = "file")
tree_guides_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
	guides  := cast(^Tree_Guides)user_data
	line_px := max(math.round(ctx.dpi_scale), 1)
	for level in 0 ..< guides.level_count {
		// Rounded like the layout rounds the chevron's box.
		chevron_px := math.round(box.rect.x_px + (TREE_PAD_X_LP + f32(level) * guides.step_lp) * ctx.dpi_scale)
		ui.push_primitive(ctx, base.Primitive_Instance{
			pos_px     = { math.round(chevron_px + (TREE_CHEVRON_W_LP * ctx.dpi_scale - line_px) * 0.5), box.rect.y_px },
			size_px    = { line_px, box.rect.height_px },
			clip_px    = box.clip_px,
			fill_color = guides.active_color if level == guides.active_level else guides.color,
		})
	}
}

// The visible rows below the selected row's parent, and that parent's level (-1 = none).
@(private = "file", require_results)
tree_selected_group :: proc(rows: []Kit_Tree_Row, range: Kit_List_Range, selected_id: u64) -> (first, last: int, level: i32) {
	if selected_id == 0 do return 0, 0, -1
	for idx in range.first_row ..< range.last_row {
		if rows[idx].id != selected_id do continue
		depth := rows[idx].depth
		if depth == 0 do break
		first, last = idx, idx + 1
		for first > range.first_row && rows[first - 1].depth >= depth do first -= 1
		for last  < range.last_row  && rows[last].depth      >= depth do last  += 1
		return first, last, i32(depth) - 1
	}
	return 0, 0, -1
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
	ctx            := kit.ui
	scale          := ctx.dpi_scale
	row_height_lp  := desc.row_height_lp if desc.row_height_lp > 0 else 22.0
	indent_step_lp := desc.indent_step_lp if desc.indent_step_lp > 0 else 14.0

	if kit_scroll_col(kit, {id = id_str, width = ui.size_grow(), height = ui.size_grow()}, loc) {
		scroll_id := ctx.boxes[ctx.parent_stack[ctx.parent_depth - 1]].id
		visible_range := kit_list_range(ctx, scroll_id, len(rows), row_height_lp)
		has_focus     := len(rows) > 0 && ui.focusable(ctx, scroll_id)

		_, _, tree_px, _ := ui.scroll_info(ctx, scroll_id)
		has_badge_room   := tree_px.x == 0 || tree_px.x >= TREE_BADGE_ROOM_LP * scale
		guides           := make([]Tree_Guides, visible_range.last_row - visible_range.first_row, context.temp_allocator)
		group_first, group_last, group_level := tree_selected_group(rows, visible_range, selected_id)

		if visible_range.top_spacer_lp > 0 {
			_ = ui.push_box(
				ctx,
				{
					id   = ui.id_from_string(ctx, "__tree_top"),
					size = {ui.size_lp(1), ui.size_lp(visible_range.top_spacer_lp)},
				},
			)
		}

		for row_idx in visible_range.first_row ..< visible_range.last_row {
			row         := rows[row_idx]
			is_selected := selected_id != 0 && row.id == selected_id
			row_id      := ui.id_from_int(ctx, "__tree_row", int(row.id))
			row_signal  := ui.interact(ctx, row_id, {.Clickable})
			if row_signal.clicked {
				result.clicked_id = row.id
				ctx.focus_id      = scroll_id
				if .Full_Row_Toggle in desc.flags && .HasChildren in row.flags {
					result.toggled_id = row.id
				}
			}

			if row_signal.hovered_within do result.hovered_id = row.id

			row_style := ui.Box_Style{
				radii_lp = base.radii_all(theme.radius_item_lp),
			}
			if is_selected {
				row_style.fill_color = theme.sel1
				if has_focus && ctx.focus_by_keyboard {
					row_style.borders_px   = base.borders_all(1)
					row_style.border_color = theme.focus
				}
			} else if row_signal.hovered_within {
				row_style.fill_color = theme.hover
			}

			row_guides := &guides[row_idx - visible_range.first_row]
			row_guides^ = Tree_Guides{
				color        = base.color_with_alpha(theme.dim, 80), // Shows on the selected row too
				active_color = base.color_with_alpha(theme.lime_line, 170),
				step_lp      = indent_step_lp,
				level_count  = 0 if .Hide_Guides in desc.flags else i32(row.depth),
				active_level = group_level if row_idx >= group_first && row_idx < group_last else -1,
			}

			if ui.row(
				ctx,
				{
					id_override      = row_id,
					width            = ui.size_grow(),
					height           = ui.size_lp(row_height_lp),
					pad_lp           = {TREE_PAD_X_LP, 0},
					gap_lp           = TREE_GAP_LP,
					cross_align      = .Center,
					flags            = {.Clickable, .Clip_Children},
					style            = row_style,
					custom_draw      = tree_guides_draw,
					custom_draw_data = row_guides,
				},
			) {
				if row.depth > 0 {
					// The row adds a gap after it.
					_ = ui.push_box(
						ctx,
						{
							id   = ui.id_from_string(ctx, "__indent"),
							size = {ui.size_lp(max(f32(row.depth) * indent_step_lp - TREE_GAP_LP, 0)), ui.size_lp(1)},
						},
					)
				}

				// Leaves get the same width, so labels line up.
				if .HasChildren in row.flags {
					chevron_id     := ui.id_from_string(ctx, "__chevron")
					chevron_signal := ui.interact(ctx, chevron_id, {.Clickable, .Draw_Text})
					if chevron_signal.clicked {
						result.toggled_id = row.id
						ctx.focus_id      = scroll_id
					}
					_ = ui.push_box(
						ctx,
						{
							id    = chevron_id,
							flags = {.Clickable, .Draw_Text},
							size  = {ui.size_lp(TREE_CHEVRON_W_LP), ui.size_lp(16)},
							text  = font.icon_str(.Chevron_Down if .Expanded in row.flags else .Chevron_Right),
							style = ui.Box_Style{
								font_id       = .Icons,
								font_size_lp  = 13.0,
								text_centered = true,
								text_color    = theme.ink if chevron_signal.hovered else theme.dim,
							},
						},
					)
				} else {
					_ = ui.push_box(
						ctx,
						{
							id   = ui.id_from_string(ctx, "__leaf_pad"),
							size = {ui.size_lp(TREE_CHEVRON_W_LP), ui.size_lp(16)},
						},
					)
				}

				_ = ui.push_box(
					ctx,
					{
						id    = ui.id_from_string(ctx, "__label"),
						flags = {.Draw_Text, .Clip_Children},
						size  = {ui.size_grow(), ui.size_lp(row_height_lp)},
						text  = row.label,
						style = ui.Box_Style{
							font_id        = .Sans_500 if (is_selected || .HasChildren in row.flags) else .Sans_400,
							font_size_lp   = theme.text_lp[.Control],
							text_vcentered = true,
							text_overflow  = .Ellipsis,
							text_color     = theme.lime_line if is_selected else (theme.ink if .HasChildren in row.flags else theme.ink2),
						},
					},
				)

				if len(row.badge) > 0 && has_badge_room {
					kit_mono(kit, row.badge, .Dim, theme.text_lp[.Caption])
				}
				// Room for the scrollbar, or it covers the badges.
				if ctx.scrollbar_mode != .Gutter {
					_ = ui.push_box(
						ctx,
						{
							id   = ui.id_from_string(ctx, "__scroll_pad"),
							size = {ui.size_lp(ui.metric_scrollbar_gutter_lp(theme.metrics)), ui.size_lp(1)},
						},
					)
				}
			}
		}

		if visible_range.bot_spacer_lp > 0 {
			_ = ui.push_box(
				ctx,
				{
					id   = ui.id_from_string(ctx, "__tree_bot"),
					size = {ui.size_lp(1), ui.size_lp(visible_range.bot_spacer_lp)},
				},
			)
		}

		if has_focus {
			row_h_phys := row_height_lp * max(scale, 0.25)
			_, _, view_px, _ := ui.scroll_info(ctx, scroll_id)
			page_rows  := max(int(view_px.y / row_h_phys) - 1, 1)
			cur_idx := -1
			for scan_idx in 0 ..< len(rows) {
				if rows[scan_idx].id == selected_id {
					cur_idx = scan_idx
					break
				}
			}

			next_idx := -1
			if base.input_consume_key_press(ctx.events, .Down, {}, true) {
				next_idx = 0 if cur_idx < 0 else min(cur_idx + 1, len(rows) - 1)
			} else if base.input_consume_key_press(ctx.events, .Up, {}, true) {
				next_idx = 0 if cur_idx < 0 else max(cur_idx - 1, 0)
			} else if base.input_consume_key_press(ctx.events, .Page_Down, {}, true) {
				next_idx = min(max(cur_idx, 0) + page_rows, len(rows) - 1)
			} else if base.input_consume_key_press(ctx.events, .Page_Up, {}, true) {
				next_idx = max(cur_idx - page_rows, 0)
			} else if base.input_consume_key_press(ctx.events, .Home) {
				next_idx = 0
			} else if base.input_consume_key_press(ctx.events, .End) {
				next_idx = len(rows) - 1
			} else if cur_idx >= 0 && base.input_consume_key_press(ctx.events, .Enter) {
				if .HasChildren in rows[cur_idx].flags {
					result.toggled_id = rows[cur_idx].id
				} else {
					result.clicked_id = rows[cur_idx].id
				}
			} else if cur_idx >= 0 && base.input_consume_key_press(ctx.events, .Right) {
				cur_row := rows[cur_idx]
				if .HasChildren in cur_row.flags && .Expanded not_in cur_row.flags {
					result.toggled_id = cur_row.id
				} else if cur_idx + 1 < len(rows) && rows[cur_idx + 1].depth > cur_row.depth {
					next_idx = cur_idx + 1
				}
			} else if cur_idx >= 0 && base.input_consume_key_press(ctx.events, .Left) {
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
				ui.scroll_show_range(ctx, scroll_id, f32(next_idx) * row_h_phys, f32(next_idx + 1) * row_h_phys)
			}
		}
	}

	return result
}
