package kit

import "core:math"
import "../base"
import "../font"
import "../ui"

// =================================================================================================
// Tree View (virtualized)
// =================================================================================================

TREE_PAD_X_LP      :: f32(4)
TREE_GAP_LP        :: f32(4)
TREE_ROW_H_LP      :: f32(22)
TREE_STEP_LP       :: f32(14)
TREE_ICON_LP       :: f32(14)
TREE_CHEVRON_W_LP  :: f32(16)
TREE_BADGE_ROOM_LP :: f32(180) // In a narrower tree the labels get the room of the badges

Tree_Row_Flag :: enum u8 {
	HasChildren,
	Expanded,
}
Tree_Row_Flags :: bit_set[Tree_Row_Flag;u8]

Tree_Row :: struct {
	id:         u64,
	label:      string,
	badge:      string,
	depth:      u16,
	flags:      Tree_Row_Flags,
	icon:       font.Icon,  // {} = none
	icon_color: base.Color, // 0 = like the label. A theme color: set it every frame, the theme can change
}

Tree_Flag :: enum u8 {
	Hide_Guides,
	Full_Row_Toggle, // Not only the chevron
}
Tree_Flags :: bit_set[Tree_Flag; u8]

Tree_Desc :: struct {
	flags:          Tree_Flags,
	row_height_lp:  f32,    // 0 -> TREE_ROW_H_LP
	indent_step_lp: f32,    // 0 -> TREE_STEP_LP
	find:           string, // Marked in the labels
}

Tree_Result :: struct {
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
		chevron_px := math.round(box.rect.x_px + f32(level) * guides.step_lp * ctx.dpi_scale)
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
tree_selected_group :: proc(rows: []Tree_Row, range: List_Range, selected_id: u64) -> (first, last: int, level: i32) {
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

// Indent, guide lines and arrow: what makes any row a tree row. The row needs a gap of TREE_GAP_LP.
tree_indent :: proc(
	k: Kit,
	depth: u16,
	flags: Tree_Row_Flags,
	row_h_lp: f32,
	step_lp := TREE_STEP_LP,
	has_guides := true,
	active_level: i32 = -1, // Guide line to highlight
) -> (
	toggled: bool,
) {
	theme := k.theme
	ctx   := k.ui
	if depth > 0 {
		guides: ^Tree_Guides
		if has_guides {
			guides = new(Tree_Guides, context.temp_allocator)
			guides^ = {
				color        = base.color_with_alpha(theme.dim, 80), // Shows on the selected row too
				active_color = base.color_with_alpha(theme.lime_line, 170),
				step_lp      = step_lp,
				level_count  = i32(depth),
				active_level = active_level,
			}
		}
		// The row adds a gap after it.
		_ = ui.push_box(
			ctx,
			{
				id               = ui.id_from_string(ctx, "__indent"),
				size             = {ui.size_lp(max(f32(depth) * step_lp - TREE_GAP_LP, 0)), ui.size_lp(row_h_lp)},
				custom_draw      = tree_guides_draw if guides != nil else nil,
				custom_draw_data = guides,
			},
		)
	}

	// Leaves get the same width, so labels line up.
	if .HasChildren not_in flags {
		_ = ui.push_box(
			ctx,
			{
				id   = ui.id_from_string(ctx, "__leaf_pad"),
				size = {ui.size_lp(TREE_CHEVRON_W_LP), ui.size_lp(16)},
			},
		)
		return false
	}

	chevron_id     := ui.id_from_string(ctx, "__chevron")
	chevron_signal := ui.interact(ctx, chevron_id, {.Clickable, .Draw_Text})
	_ = ui.push_box(
		ctx,
		{
			id    = chevron_id,
			flags = {.Clickable, .Draw_Text},
			size  = {ui.size_lp(TREE_CHEVRON_W_LP), ui.size_lp(16)},
			text  = font.icon_str(.Chevron_Down if .Expanded in flags else .Chevron_Right),
			style = ui.Box_Style{
				font_id       = font.ICONS,
				font_size_lp  = 13.0,
				text_centered = true,
				text_color    = theme.ink if chevron_signal.hovered else theme.dim,
			},
		},
	)
	return chevron_signal.clicked
}

@(private = "file")
tree_icon_and_label :: proc(k: Kit, row: Tree_Row, row_h_lp: f32, font_id: font.Id, color: base.Color, find: string) {
	if row.icon != {} do icon_color(k, row.icon, TREE_ICON_LP, row.icon_color if row.icon_color != 0 else color)
	mark := text_mark_make(k, row.label, find, font_id, k.theme.text_lp[.Control])
	_ = ui.push_box(
		k.ui,
		{
			id               = ui.id_from_string(k.ui, "__label"),
			flags            = {.Draw_Text, .Clip_Children},
			size             = {ui.size_grow(), ui.size_lp(row_h_lp)},
			text             = row.label,
			custom_draw      = text_mark_draw if mark != nil else nil,
			custom_draw_data = mark,
			style            = ui.Box_Style{
				font_id        = font_id,
				font_size_lp   = k.theme.text_lp[.Control],
				text_vcentered = true,
				text_overflow  = .Ellipsis,
				text_color     = color,
			},
		},
	)
}

// A tree in one column of a table. The keys come from tree_navigate, instead of table_navigate.
tree_cell :: proc(
	k: Kit,
	state: ^Table_State,
	col_idx: int,
	row: Tree_Row,
	tone: Tone = .Primary,
	find := "", // Marked in the label
	loc := #caller_location,
) -> (
	toggled: bool,
) {
	if table_cell_box(k, state, col_idx, loc) {
		toggled = tree_indent(k, row.depth, row.flags, state.active_row_h_lp)
		tree_icon_and_label(k, row, state.active_row_h_lp, k.fonts[.Body], tone_color(k.theme, tone), find)
	}
	if toggled do ui.set_focus(k.ui, state.body_id)
	return toggled
}

// Keeps the rows with all words of `query` in the label, and their parents to show where they are. Give it the rows of all
// nodes, also of closed ones. They come back without arrows: everything found is open. The result is the end of `rows`.
@(require_results)
tree_filter :: proc(rows: []Tree_Row, query: string) -> (found: []Tree_Row, match_count: int) {
	first_kept   := len(rows)
	parent_depth := -1 // Of the row kept last: the next one above with this depth is its parent
	#reverse for row in rows {
		matches   := base.text_has_words(row.label, query)
		is_parent := int(row.depth) == parent_depth
		if !matches && !is_parent do continue
		parent_depth  = int(row.depth) - 1
		match_count  += int(matches)
		first_kept   -= 1
		rows[first_kept]       = row
		rows[first_kept].flags = {.Expanded} if is_parent else {} // For its icon
	}
	return rows[first_kept:], match_count
}

// What Enter in the search field selects: the first match, unless the selected row is one. Never only a parent.
@(require_results)
tree_match :: proc(rows: []Tree_Row, query: string, selected_id: u64) -> (row_id: u64) {
	for row in rows {
		if !base.text_has_words(row.label, query) do continue
		if row.id == selected_id do return selected_id
		if row_id == 0 do row_id = row.id
	}
	return row_id if row_id != 0 else selected_id
}

tree :: proc(
	k: Kit,
	id_str: string,
	rows: []Tree_Row,
	selected_id: u64 = 0,
	desc: Tree_Desc = {},
	loc := #caller_location,
) -> (
	result: Tree_Result,
) {
	theme          := k.theme
	ctx            := k.ui
	scale          := ctx.dpi_scale
	row_height_lp  := desc.row_height_lp if desc.row_height_lp > 0 else TREE_ROW_H_LP
	indent_step_lp := desc.indent_step_lp if desc.indent_step_lp > 0 else TREE_STEP_LP

	if scroll_col(k, {id = id_str, width = ui.size_grow(), height = ui.size_grow()}, loc) {
		scroll_id := ui.current_box_id(ctx)
		visible_range := list_range(ctx, scroll_id, len(rows), row_height_lp)
		has_focus     := len(rows) > 0 && ui.focusable(ctx, scroll_id)

		_, _, tree_px, _ := ui.scroll_info(ctx, scroll_id)
		has_badge_room   := tree_px.x == 0 || tree_px.x >= TREE_BADGE_ROOM_LP * scale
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
				ui.set_focus(ctx, scroll_id)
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

			if ui.row(
				ctx,
				{
					id_override = row_id,
					width       = ui.size_grow(),
					height      = ui.size_lp(row_height_lp),
					pad_lp      = {TREE_PAD_X_LP, 0},
					gap_lp      = TREE_GAP_LP,
					cross_align = .Center,
					flags       = {.Clickable, .Clip_Children},
					style       = row_style,
				},
			) {
				active_level := group_level if row_idx >= group_first && row_idx < group_last else -1
				if tree_indent(k, row.depth, row.flags, row_height_lp, indent_step_lp, .Hide_Guides not_in desc.flags, active_level) {
					result.toggled_id = row.id
					ui.set_focus(ctx, scroll_id)
				}
				is_parent   := .HasChildren in row.flags
				label_font  := k.fonts[.Strong] if is_selected || is_parent else k.fonts[.Body]
				label_color := theme.lime_line if is_selected else (theme.ink if is_parent else theme.ink2)
				tree_icon_and_label(k, row, row_height_lp, label_font, label_color, desc.find)

				if len(row.badge) > 0 && has_badge_room {
					mono(k, row.badge, .Dim, theme.text_lp[.Caption])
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

		if has_focus do tree_keys(ctx, scroll_id, rows, selected_id, row_height_lp, &result)
	}

	return result
}

// The keys of a tree in a table. `clicked_id` = the row to select, or Enter on a selected one without children.
@(require_results)
tree_navigate :: proc(k: Kit, state: ^Table_State, rows: []Tree_Row, selected_id: u64) -> (result: Tree_Result) {
	if state.has_focus && len(rows) > 0 do tree_keys(k.ui, state.body_id, rows, selected_id, state.active_row_h_lp, &result)
	return result
}

@(private = "file")
tree_has_key_press :: proc(events: ^base.Event_Queue) -> bool {
	if events == nil || events.head == events.tail do return false
	mask := u32(base.EVENT_CAPACITY - 1)
	for event_idx := events.head; event_idx != events.tail; event_idx += 1 {
		ev := &events.items[event_idx & mask]
		if !ev.consumed && ev.kind == .Key && ev.is_down do return true
	}
	return false
}

@(private = "file")
tree_keys :: proc(ctx: ^ui.State, scroll_id: base.Id, rows: []Tree_Row, selected_id: u64, row_h_lp: f32, result: ^Tree_Result) {
	// Fast O(1) idle exit: do not scan 100k rows on every mouse move / animation frame.
	if !tree_has_key_press(ctx.events) do return

	cur_idx := ui.INDEX_NONE
	for row, row_idx in rows {
		if row.id == selected_id {
			cur_idx = row_idx
			break
		}
	}

	next_idx := list_navigate(ctx, scroll_id, cur_idx, len(rows), row_h_lp)
	if cur_idx >= 0 && next_idx == ui.INDEX_NONE {
		cur_row     := rows[cur_idx]
		is_parent   := .HasChildren in cur_row.flags
		is_expanded := is_parent && .Expanded in cur_row.flags
		if base.input_consume_key_press(ctx.events, .Enter) {
			if is_parent do result.toggled_id = cur_row.id
			else         do result.clicked_id = cur_row.id
		} else if base.input_consume_key_press(ctx.events, .Right) {
			if is_parent && !is_expanded {
				result.toggled_id = cur_row.id
			} else if cur_idx + 1 < len(rows) && rows[cur_idx + 1].depth > cur_row.depth {
				next_idx = cur_idx + 1
			}
		} else if base.input_consume_key_press(ctx.events, .Left) {
			if is_expanded {
				result.toggled_id = cur_row.id
			} else {
				for back_idx := cur_idx - 1; back_idx >= 0; back_idx -= 1 {
					if rows[back_idx].depth < cur_row.depth {
						next_idx = back_idx
						break
					}
				}
			}
		}
		if next_idx != ui.INDEX_NONE do _ = list_show_row(ctx, scroll_id, next_idx, len(rows), row_h_lp)
	}

	if next_idx != ui.INDEX_NONE && next_idx != cur_idx do result.clicked_id = rows[next_idx].id
}
