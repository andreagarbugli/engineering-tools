package kit

import "base:runtime"
import "core:fmt"
import "core:testing"
import "../base"
import "../ui"

// =================================================================================================
// Virtualized Lists & Table (`table()`)
// =================================================================================================

TABLE_COLUMN_CAPACITY          :: 16
TABLE_DEFAULT_ROW_HEIGHT_LP    :: f32(24.0)
TABLE_DEFAULT_HEADER_HEIGHT_LP :: f32(26.0)
TABLE_DEFAULT_COL_WIDTH_LP     :: f32(100.0)
TABLE_DEFAULT_COL_MIN_WIDTH_LP :: f32(40.0)
TABLE_RESIZE_GRAB_WIDTH_LP     :: f32(6.0)
TABLE_FALLBACK_VIEW_HEIGHT_LP  :: f32(600.0)
TABLE_FALLBACK_PAGE_ROWS       :: 10

List_Range :: struct {
	first_row:      int,
	last_row:       int, // Exclusive
	top_spacer_lp:  f32, // Stands in for the rows above
	bot_spacer_lp:  f32, // ... and below
}

@(private = "file", require_results)
list_range_compute :: proc(
	scroll_y_lp: f32,
	view_height_lp: f32,
	row_count: int,
	row_height_lp: f32,
	overscan_rows := 2,
) -> List_Range {
	if row_count <= 0 || row_height_lp <= 0 do return {}

	first_row := clamp(int(scroll_y_lp / row_height_lp) - overscan_rows, 0, row_count)
	last_row := clamp(
		int((scroll_y_lp + view_height_lp) / row_height_lp) + 1 + overscan_rows,
		first_row,
		row_count,
	)

	return List_Range{
		first_row     = first_row,
		last_row      = last_row,
		top_spacer_lp = f32(first_row) * row_height_lp,
		bot_spacer_lp = f32(row_count - last_row) * row_height_lp,
	}
}

@(require_results)
list_range :: proc(
	ctx: ^ui.State,
	scroll_id: base.Id,
	row_count: int,
	row_height_lp: f32,
	overscan_rows := 2,
) -> List_Range {
	scale := max(ctx.dpi_scale, 0.25)
	offset_px, _, view_px, has_scroll := ui.scroll_info(ctx, scroll_id)
	scroll_y_lp := (offset_px.y / scale) if has_scroll else 0.0
	view_height_lp := (view_px.y / scale) if (has_scroll && view_px.y > 0) else TABLE_FALLBACK_VIEW_HEIGHT_LP

	return list_range_compute(
		scroll_y_lp,
		view_height_lp,
		row_count,
		row_height_lp,
		overscan_rows,
	)
}

// Scrolls just enough to see the row and `margin_rows` around it, also when the list just got longer.
// false = the list was not on screen yet: try again in the next frame.
list_show_row :: proc(
	ctx: ^ui.State,
	scroll_id: base.Id,
	row_idx: int,
	row_count: int,
	row_h_lp: f32,
	margin_rows := 0,
) -> (
	shown: bool,
) {
	_, content_px, view_px, has_scroll := ui.scroll_info(ctx, scroll_id)
	if !has_scroll || view_px.y <= 0 do return false

	row_h_px := row_h_lp * max(ctx.dpi_scale, 0.25)
	ui.scroll_set_content(ctx, scroll_id, {content_px.x, max(content_px.y, f32(row_count) * row_h_px)})
	ui.scroll_show_range(
		ctx,
		scroll_id,
		f32(max(row_idx - margin_rows, 0)) * row_h_px,
		f32(min(row_idx + 1 + margin_rows, row_count)) * row_h_px,
	)
	return true
}

// Up, Down, Page Up, Page Down, Home and End, for the list with the focus. ui.INDEX_NONE = none of these keys.
@(private, require_results)
list_navigate :: proc(ctx: ^ui.State, scroll_id: base.Id, current_row, row_count: int, row_h_lp: f32) -> (new_row: int) {
	_, _, view_px, _ := ui.scroll_info(ctx, scroll_id)
	view_rows := int(view_px.y / (row_h_lp * max(ctx.dpi_scale, 0.25)))
	page_rows := max(view_rows - 1, 1) if view_px.y > 0 else TABLE_FALLBACK_PAGE_ROWS

	// Without a current row (-1), Up and Down go to the first one.
	if base.input_consume_key_press(ctx.events, .Up, {}, true) {
		new_row = current_row - 1
	} else if base.input_consume_key_press(ctx.events, .Down, {}, true) {
		new_row = current_row + 1
	} else if base.input_consume_key_press(ctx.events, .Page_Up, {}, true) {
		new_row = current_row - page_rows
	} else if base.input_consume_key_press(ctx.events, .Page_Down, {}, true) {
		new_row = max(current_row, 0) + page_rows
	} else if base.input_consume_key_press(ctx.events, .Home) {
		new_row = 0
	} else if base.input_consume_key_press(ctx.events, .End) {
		new_row = row_count - 1
	} else {
		return ui.INDEX_NONE
	}

	new_row = clamp(new_row, 0, row_count - 1)
	_ = list_show_row(ctx, scroll_id, new_row, row_count, row_h_lp)
	return new_row
}

// Right click on a row, or the menu key for the current one. Select `pressed_row` when it is not ui.INDEX_NONE:
// the menu shows from the next frame on, so its items are about that row.
@(require_results)
list_menu :: proc(
	k: Kit,
	scroll_id: base.Id,
	row_h_lp: f32,
	current_row: int,
	row_count: int,
	items: []Menu_Item,
) -> (
	picked: u32,
	pressed_row: int,
) {
	ctx := k.ui
	anchor, by_mouse, ok := context_click(ctx, scroll_id)
	if !ok do return menu(k, scroll_id, items), ui.INDEX_NONE

	list_rect, _       := ui.prev_rect(ctx, scroll_id)
	scroll_px, _, _, _ := ui.scroll_info(ctx, scroll_id)
	row_h_px           := row_h_lp * max(ctx.dpi_scale, 0.25)
	top_px             := list_rect.y_px - scroll_px.y
	pressed_row = int((anchor.y_px - top_px) / row_h_px) if by_mouse else current_row
	if pressed_row < 0 || pressed_row >= row_count do return 0, ui.INDEX_NONE // Below the last row

	if !by_mouse {
		row_y_px := clamp(top_px + f32(pressed_row) * row_h_px, list_rect.y_px, list_rect.y_px + list_rect.height_px - row_h_px)
		anchor = {list_rect.x_px, row_y_px, list_rect.width_px, row_h_px}
	}
	ctx.focus_id = scroll_id
	menu_open(ctx, scroll_id, anchor, by_mouse)
	return 0, pressed_row
}

Sort_Direction :: enum u8 {
	None,
	Asc,
	Desc,
}

Table_Align :: enum u8 {
	Left,
	Right,
	Center,
}

// Of the free room, what goes to the left of the text
@(private = "file", rodata)
TABLE_ALIGN_PART := [Table_Align]f32{.Left = 0, .Right = 1, .Center = 0.5}

Table_Flag :: enum u8 {
	No_Zebra,
	Row_Borders,
	Col_Borders,
	Hide_Header,
	Selection_Fill_Only, // No outline
}
Table_Flags :: bit_set[Table_Flag; u8]

Table_Desc :: struct {
	flags:            Table_Flags,
	row_height_lp:    f32, // 0 -> 24
	header_height_lp: f32, // 0 -> 26
}

Table_Column :: struct {
	title:        string,
	width_lp:     f32,
	min_width_lp: f32,
	align:        Table_Align,
	sortable:     bool,
	resizable:    bool,
}

Table_State :: struct {
	columns:             [TABLE_COLUMN_CAPACITY]Table_Column,
	column_count:        int,
	sort_column:         int, // -1 = unsorted
	sort_direction:      Sort_Direction,
	row_height_lp:       f32,
	header_height_lp:    f32,

	// Written by table()
	active_flags:        Table_Flags,
	active_row_h_lp:     f32,
	body_id:             base.Id,
	range:               List_Range,
	row_width_lp:        f32,
	sort_changed:        bool,
	clicked_row:         int, // -1 = none
	has_focus:           bool,
	hovered_id:          base.Id,
	row_hovered:         bool, // Of the row being built, e.g. to show its buttons

	resizing_column:     int, // -1 = none
	resize_start_x_px:   f32,
	resize_start_w_lp:   f32,
}

table_init :: proc(
	state: ^Table_State,
	columns: []Table_Column,
	row_height_lp: f32 = TABLE_DEFAULT_ROW_HEIGHT_LP,
) {
	assert(state != nil && len(columns) <= TABLE_COLUMN_CAPACITY)
	state^ = {}
	state.column_count     = len(columns)
	state.sort_column      = ui.INDEX_NONE
	state.row_height_lp    = row_height_lp
	state.header_height_lp = TABLE_DEFAULT_HEADER_HEIGHT_LP
	state.resizing_column  = ui.INDEX_NONE
	state.clicked_row      = ui.INDEX_NONE

	for col_idx in 0 ..< len(columns) {
		column := columns[col_idx]
		if column.width_lp <= 0     do column.width_lp = TABLE_DEFAULT_COL_WIDTH_LP
		if column.min_width_lp <= 0 do column.min_width_lp = TABLE_DEFAULT_COL_MIN_WIDTH_LP
		state.columns[col_idx] = column
	}
}

@(private = "file")
table_total_width_lp :: proc(state: ^Table_State) -> f32 {
	total_width_lp := f32(0)
	for col_idx in 0 ..< state.column_count {
		total_width_lp += state.columns[col_idx].width_lp
	}
	return total_width_lp
}

@(private = "file")
table_pop :: proc(
	k: Kit,
	_: string,
	state: ^Table_State,
	_: int,
	_: Table_Desc,
	_: runtime.Source_Code_Location,
	entered: bool,
) {
	if !entered do return
	x_scroll_pad_lp := ui.metric_table_x_scroll_pad_lp(k.theme.metrics, k.ui.scrollbar_mode)
	bottom_pad_lp   := state.range.bot_spacer_lp + x_scroll_pad_lp
	if bottom_pad_lp > 0 {
		_ = ui.push_box(
			k.ui,
			{
				id   = ui.id_from_string(k.ui, "__tbl_bot"),
				size = {ui.size_lp(1), ui.size_lp(bottom_pad_lp)},
			},
		)
	}
	body_box := &k.ui.boxes[k.ui.parent_stack[k.ui.parent_depth - 1]]
	scrollbar_overlay(k, body_box.id, body_box.flags)
	ui.pop_parent(k.ui) // Body
	ui.pop_parent(k.ui) // Table
}

@(deferred_in_out = table_pop)
table :: proc(
	k: Kit,
	id_str: string,
	state: ^Table_State,
	row_count: int,
	desc: Table_Desc = {},
	loc := #caller_location,
) -> bool {
	assert(state != nil && state.column_count > 0)
	theme := k.theme
	ctx   := k.ui
	scale := ctx.dpi_scale

	row_h_lp    := desc.row_height_lp if desc.row_height_lp > 0 else state.row_height_lp
	header_h_lp := desc.header_height_lp if desc.header_height_lp > 0 else state.header_height_lp
	state.active_flags    = desc.flags
	state.active_row_h_lp = row_h_lp
	state.sort_changed    = false
	state.clicked_row     = ui.INDEX_NONE
	if ctx.active_id == base.ID_NIL do state.hovered_id = base.ID_NIL // Stays while a button in the row is held down

	if state.resizing_column >= 0 {
		if .Left not_in ctx.input.mouse_down {
			state.resizing_column = ui.INDEX_NONE
		} else {
			column := &state.columns[state.resizing_column]
			delta_x_lp := (ctx.input.mouse_pos_px.x - state.resize_start_x_px) / max(scale, 0.25)
			column.width_lp = max(state.resize_start_w_lp + delta_x_lp, column.min_width_lp)
			ctx.desired_cursor = .Resize_EW
			ui.request_redraw(ctx)
		}
	}

	outer_style := ui.Box_Style{
		fill_color   = theme.well,
		border_color = theme.edge,
		borders_px   = base.borders_all(1),
		radii_lp     = base.radii_all(theme.radius_key_lp),
	}
	if !ui.push_container(
		ctx,
		.Col,
		{
			id     = id_str,
			width  = ui.size_grow(),
			height = ui.size_grow(),
			flags  = {.Clip_Children},
			style  = outer_style,
		},
		loc,
	) {
		return false
	}

	// Last frame's scroll and width of the body, so header and rows line up.
	body_id := ui.id_from_string(ctx, "__tbl_body")
	state.body_id = body_id
	body_scroll_px, _, body_view_px, has_body_scroll := ui.scroll_info(ctx, body_id)
	scroll_x_px := body_scroll_px.x if has_body_scroll else 0.0
	body_view_width_lp := (body_view_px.x / max(scale, 0.25)) if (has_body_scroll && body_view_px.x > 0) else 0.0
	state.row_width_lp = max(table_total_width_lp(state), body_view_width_lp)
	state.has_focus    = row_count > 0 && ui.focusable(ctx, body_id) // Before the rows: Tab gets here first, then to their widgets

	// 1. Header
	if .Hide_Header not_in desc.flags {
		header_style := ui.Box_Style{
			fill_color   = theme.face1,
			borders_px   = {0, 0, 1, 0},
			border_color = theme.edge,
		}
		if ui.push_container(
			ctx,
			.Row,
			{
				id          = "__tbl_hdr",
				width       = ui.size_grow(),
				height      = ui.size_lp(header_h_lp),
				cross_align = .Center,
				flags       = {.Clip_Children},
				style       = header_style,
			},
		) {
			header_box := &ctx.boxes[ctx.parent_stack[ctx.parent_depth - 1]]
			header_box.scroll_offset_px.x = scroll_x_px

			for col_idx in 0 ..< state.column_count {
				column     := &state.columns[col_idx]
				hdr_flags  := ui.Box_Flags{.Clip_Children} | ({.Clickable} if column.sortable else {})
				hdr_id     := ui.id_from_int(ctx, "__hdr", col_idx)
				hdr_signal := ui.interact(ctx, hdr_id, hdr_flags) if column.sortable else {}

				if column.sortable && hdr_signal.clicked {
					if state.sort_column != col_idx {
						state.sort_column    = col_idx
						state.sort_direction = .Asc
					} else if state.sort_direction == .Asc {
						state.sort_direction = .Desc
					} else {
						state.sort_column    = ui.INDEX_NONE
						state.sort_direction = .None
					}
					state.sort_changed = true
				}

				is_sorted  := state.sort_column == col_idx && state.sort_direction != .None
				text_color := theme.lime_line if is_sorted else (theme.ink if hdr_signal.hovered else theme.ink2)
				cell_style := ui.Box_Style{
					borders_px   = {0, 1, 0, 0},
					border_color = theme.hair,
				}
				if hdr_signal.hovered do cell_style.fill_color = theme.face2

				if ui.row(
					ctx,
					{
						id_override = hdr_id,
						width       = ui.size_lp(column.width_lp),
						height      = ui.size_lp(header_h_lp),
						pad_lp      = {8, 0},
						gap_lp      = 4,
						cross_align = .Center,
						flags       = hdr_flags | {.Draw_Border} | ({.Draw_Background} if hdr_signal.hovered else {}),
						style       = cell_style,
					},
				) {
					_ = ui.push_box(
						ctx,
						{
							id    = ui.id_from_string(ctx, "__hdr_label"),
							flags = {.Draw_Text, .Clip_Children},
							size  = {ui.size_grow(), ui.size_grow()},
							style = ui.Box_Style{
								font_id        = k.fonts[.Heading],
								font_size_lp   = theme.text_lp[.Small],
								text_vcentered = true,
								text_centered  = column.align == .Center,
								text_right     = column.align == .Right,
								text_overflow  = .Ellipsis,
								text_color     = text_color,
							},
							text  = column.title,
						},
					)
					if is_sorted {
						icon_color(k, .Chevron_Up if state.sort_direction == .Asc else .Chevron_Down, 12.0, text_color)
					}
				}

				// Grab area on the right edge of the column
				if column.resizable {
					if hdr_rect, has_rect := ui.prev_rect(ctx, hdr_id); has_rect && hdr_rect.width_px > 0 {
						grab_width_px := TABLE_RESIZE_GRAB_WIDTH_LP * scale
						grab_rect := base.Rect{
							x_px      = hdr_rect.x_px + hdr_rect.width_px - grab_width_px * 0.5,
							y_px      = hdr_rect.y_px,
							width_px  = grab_width_px,
							height_px = hdr_rect.height_px,
						}
						resize_id     := ui.id_from_int(ctx, "__col_res", col_idx)
						resize_signal := ui.interact(ctx, resize_id, {.Clickable, .Draggable})
						if resize_signal.hovered || state.resizing_column == col_idx {
							ctx.desired_cursor = .Resize_EW
						}
						if resize_signal.pressed {
							state.resizing_column   = col_idx
							state.resize_start_x_px = ctx.input.mouse_pos_px.x
							state.resize_start_w_lp = column.width_lp
						}
						_ = ui.push_box(
							ctx,
							{id = resize_id, flags = {.Floating, .Clickable, .Draggable}, floating_rect = grab_rect},
						)
					}
				}
			}
			ui.pop_parent(ctx)
		}
	}

	// 2. Rows
	_ = ui.push_container(
		ctx,
		.Col,
		{
			id     = "__tbl_body",
			width  = ui.size_grow(),
			height = ui.size_grow(),
			flags  = {.Scroll_X, .Scroll_Y},
		},
	)

	state.range = list_range(ctx, body_id, row_count, row_h_lp)
	if state.range.top_spacer_lp > 0 {
		_ = ui.push_box(
			ctx,
			{
				id   = ui.id_from_string(ctx, "__tbl_top"),
				size = {ui.size_lp(table_total_width_lp(state)), ui.size_lp(state.range.top_spacer_lp)},
			},
		)
	}
	return true
}

@(private = "file")
table_row_pop :: proc(
	k: Kit,
	_: ^Table_State,
	_: int,
	_: bool,
	_: u64,
	_: runtime.Source_Code_Location,
	entered: bool,
) {
	if entered do ui.pop_parent(k.ui)
}

@(deferred_in_out = table_row_pop)
table_row :: proc(
	k: Kit,
	state: ^Table_State,
	row_idx: int,
	selected: bool,
	id: u64 = 0, // Of the data, when rows can move: a pressed button stays with its row. 0 = row_idx
	loc := #caller_location,
) -> bool {
	theme  := k.theme
	row_id := ui.id_from_int(k.ui, "__r", int(id) if id != 0 else row_idx)
	signal := ui.interact(k.ui, row_id, {.Clickable})
	if signal.hovered_within do state.hovered_id = row_id
	state.row_hovered = state.hovered_id == row_id
	if signal.clicked {
		state.clicked_row = row_idx
		k.ui.focus_id     = state.body_id
	}

	row_style := ui.Box_Style{}
	if .Row_Borders in state.active_flags {
		row_style.borders_px   = {0, 0, 1, 0}
		row_style.border_color = theme.hair
	}
	if selected {
		row_style.fill_color = theme.sel1
		if .Selection_Fill_Only not_in state.active_flags {
			row_style.borders_px   = {1, 1, 1, 2}
			row_style.border_color = theme.lime_line
		}
	} else if signal.hovered_within {
		row_style.fill_color = theme.hover
	} else if .No_Zebra not_in state.active_flags && (row_idx & 1) == 1 {
		row_style.fill_color = theme.zebra
	}

	return ui.push_container(
		k.ui,
		.Row,
		{
			id_override = row_id,
			width       = ui.size_lp(state.row_width_lp),
			height      = ui.size_lp(state.active_row_h_lp),
			cross_align = .Center,
			flags       = {.Clickable},
			style       = row_style,
		},
		loc,
	)
}

@(private = "file")
table_cell_box_pop :: proc(k: Kit, _: ^Table_State, _: int, _: runtime.Source_Code_Location, entered: bool) {
	if entered do ui.pop_parent(k.ui)
}

// A cell with your own widgets.
@(deferred_in_out = table_cell_box_pop)
table_cell_box :: proc(k: Kit, state: ^Table_State, col_idx: int, loc := #caller_location) -> bool {
	assert(col_idx >= 0 && col_idx < state.column_count)
	cell_style := ui.Box_Style{}
	if .Col_Borders in state.active_flags {
		cell_style.borders_px   = {0, 1, 0, 0}
		cell_style.border_color = k.theme.hair
	}
	return ui.push_container(
		k.ui,
		.Row,
		{
			id_override = ui.id_from_int(k.ui, "__c", col_idx),
			width       = ui.size_lp(state.columns[col_idx].width_lp),
			height      = ui.size_lp(state.active_row_h_lp),
			pad_lp      = {8, 0},
			gap_lp      = TREE_GAP_LP,
			cross_align = .Center,
			flags       = {.Clip_Children},
			style       = cell_style,
		},
		loc,
	)
}

table_cell :: proc(
	k: Kit,
	state: ^Table_State,
	col_idx: int,
	text: string,
	tone: Tone = .Primary,
	mono := false,
	find := "", // Marked in the text
	loc := #caller_location,
) {
	assert(col_idx >= 0 && col_idx < state.column_count)
	column     := &state.columns[col_idx]
	cell_flags := ui.Box_Flags{.Draw_Text, .Clip_Children}
	cell_style := ui.Box_Style{
		font_id        = k.fonts[.Mono] if mono else k.fonts[.Body],
		font_size_lp   = k.theme.text_lp[.Small if mono else .Control],
		text_color     = tone_color(k.theme, tone),
		text_vcentered = true,
		text_centered  = column.align == .Center,
		text_right     = column.align == .Right,
		text_overflow  = .Ellipsis,
	}
	if .Col_Borders in state.active_flags {
		cell_flags             += {.Draw_Border}
		cell_style.borders_px   = {0, 1, 0, 0}
		cell_style.border_color = k.theme.hair
	}
	mark := text_mark_make(k, text, find, cell_style.font_id, cell_style.font_size_lp, TABLE_ALIGN_PART[column.align])
	_ = ui.push_box(
		k.ui,
		{
			id               = ui.id_from_int(k.ui, "__c", col_idx),
			flags            = cell_flags,
			size             = {ui.size_lp(column.width_lp), ui.size_lp(state.active_row_h_lp)},
			pad_lp           = {8, 0},
			text             = text,
			style            = cell_style,
			custom_draw      = text_mark_draw if mark != nil else nil,
			custom_draw_data = mark,
		},
	)
}

table_cell_f :: proc(
	k: Kit,
	state: ^Table_State,
	col_idx: int,
	format: string,
	args: ..any,
	tone: Tone = .Primary,
	mono := false,
	allocator := context.temp_allocator,
	loc := #caller_location,
) {
	table_cell(
		k,
		state,
		col_idx,
		fmt.aprintf(format, ..args, allocator = allocator),
		tone,
		mono,
		loc = loc,
	)
}

@(require_results)
table_navigate :: proc(
	k: Kit,
	state: ^Table_State,
	current_row: int,
	row_count: int,
) -> (new_row: int, changed: bool) {
	if state == nil || row_count <= 0 || !state.has_focus do return current_row, false
	new_row = list_navigate(k.ui, state.body_id, current_row, row_count, state.active_row_h_lp)
	if new_row == ui.INDEX_NONE do return current_row, false
	return new_row, new_row != current_row
}

@(test)
test_kit_list_range :: proc(testing_ctx: ^testing.T) {
	empty_range := list_range_compute(0, 400, 0, 24)
	testing.expect_value(testing_ctx, empty_range.first_row, 0)
	testing.expect_value(testing_ctx, empty_range.last_row, 0)

	// 120,000 px / 24 px = row 5000
	mid_range := list_range_compute(120_000, 240, 10_000, 24, overscan_rows = 2)
	testing.expect_value(testing_ctx, mid_range.first_row, 4998)
	testing.expect_value(testing_ctx, mid_range.last_row, 5013)
	testing.expect_value(testing_ctx, mid_range.top_spacer_lp, f32(4998 * 24))
	testing.expect_value(testing_ctx, mid_range.bot_spacer_lp, f32((10_000 - 5013) * 24))
}
