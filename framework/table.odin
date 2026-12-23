package framework

import "base:runtime"
import "core:fmt"
import "core:testing"
import "base"
import "ui"

// =================================================================================================
// Virtualized Lists & Table (`kit_table`)
// =================================================================================================

TABLE_COLUMN_CAPACITY          :: 16
TABLE_DEFAULT_ROW_HEIGHT_LP    :: f32(24.0)
TABLE_DEFAULT_HEADER_HEIGHT_LP :: f32(26.0)
TABLE_DEFAULT_COL_WIDTH_LP     :: f32(100.0)
TABLE_DEFAULT_COL_MIN_WIDTH_LP :: f32(40.0)
TABLE_RESIZE_GRAB_WIDTH_LP     :: f32(6.0)
TABLE_FALLBACK_VIEW_HEIGHT_LP  :: f32(600.0)
TABLE_FALLBACK_PAGE_ROWS       :: 10

Kit_List_Range :: struct {
	first_row:      int,
	last_row:       int, // Exclusive
	top_spacer_lp:  f32, // Stands in for the rows above
	bot_spacer_lp:  f32, // ... and below
}

@(require_results)
kit_list_range_compute :: proc(
	scroll_y_lp: f32,
	view_height_lp: f32,
	row_count: int,
	row_height_lp: f32,
	overscan_rows := 2,
) -> Kit_List_Range {
	if row_count <= 0 || row_height_lp <= 0 do return {}

	first_row := clamp(int(scroll_y_lp / row_height_lp) - overscan_rows, 0, row_count)
	last_row := clamp(
		int((scroll_y_lp + view_height_lp) / row_height_lp) + 1 + overscan_rows,
		first_row,
		row_count,
	)

	return Kit_List_Range{
		first_row     = first_row,
		last_row      = last_row,
		top_spacer_lp = f32(first_row) * row_height_lp,
		bot_spacer_lp = f32(row_count - last_row) * row_height_lp,
	}
}

@(require_results)
kit_list_range :: proc(
	ctx: ^ui.State,
	scroll_id: base.Id,
	row_count: int,
	row_height_lp: f32,
	overscan_rows := 2,
) -> Kit_List_Range {
	scale := max(ctx.dpi_scale, 0.25)
	offset_px, _, view_px, has_scroll := ui.scroll_info(ctx, scroll_id)
	scroll_y_lp := (offset_px.y / scale) if has_scroll else 0.0
	view_height_lp := (view_px.y / scale) if (has_scroll && view_px.y > 0) else TABLE_FALLBACK_VIEW_HEIGHT_LP

	return kit_list_range_compute(
		scroll_y_lp,
		view_height_lp,
		row_count,
		row_height_lp,
		overscan_rows,
	)
}

Kit_Sort_Direction :: enum u8 {
	None,
	Asc,
	Desc,
}

Kit_Table_Align :: enum u8 {
	Left,
	Right,
	Center,
}

Kit_Table_Flag :: enum u8 {
	No_Zebra,
	Row_Borders,
	Col_Borders,
	Hide_Header,
	Selection_Fill_Only, // No outline
}
Kit_Table_Flags :: bit_set[Kit_Table_Flag; u8]

Kit_Table_Desc :: struct {
	flags:            Kit_Table_Flags,
	row_height_lp:    f32, // 0 -> 24
	header_height_lp: f32, // 0 -> 26
}

Kit_Table_Column :: struct {
	title:        string,
	width_lp:     f32,
	min_width_lp: f32,
	align:        Kit_Table_Align,
	sortable:     bool,
	resizable:    bool,
}

Kit_Table_State :: struct {
	columns:             [TABLE_COLUMN_CAPACITY]Kit_Table_Column,
	column_count:        int,
	sort_column:         int, // -1 = unsorted
	sort_direction:      Kit_Sort_Direction,
	row_height_lp:       f32,
	header_height_lp:    f32,

	// Written by kit_table
	active_flags:        Kit_Table_Flags,
	active_row_h_lp:     f32,
	body_id:             base.Id,
	range:               Kit_List_Range,
	row_width_lp:        f32,
	sort_changed:        bool,
	clicked_row:         int, // -1 = none

	resizing_column:     int, // -1 = none
	resize_start_x_px:   f32,
	resize_start_w_lp:   f32,
}

kit_table_init :: proc(
	state: ^Kit_Table_State,
	columns: []Kit_Table_Column,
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
kit_table_total_width_lp :: proc(state: ^Kit_Table_State) -> f32 {
	total_width_lp := f32(0)
	for col_idx in 0 ..< state.column_count {
		total_width_lp += state.columns[col_idx].width_lp
	}
	return total_width_lp
}

@(private = "file")
kit_table_pop :: proc(
	kit: UI_Kit,
	_: string,
	state: ^Kit_Table_State,
	_: int,
	_: Kit_Table_Desc,
	_: runtime.Source_Code_Location,
	entered: bool,
) {
	if !entered do return
	x_scroll_pad_lp := ui.metric_table_x_scroll_pad_lp(kit.theme.metrics, kit.ui.scrollbar_mode)
	bottom_pad_lp   := state.range.bot_spacer_lp + x_scroll_pad_lp
	if bottom_pad_lp > 0 {
		_ = ui.push_box(
			kit.ui,
			{
				id   = ui.id_from_string(kit.ui, "__tbl_bot"),
				size = {ui.size_lp(1), ui.size_lp(bottom_pad_lp)},
			},
		)
	}
	body_box := &kit.ui.boxes[kit.ui.parent_stack[kit.ui.parent_depth - 1]]
	kit_scrollbar_overlay(kit, body_box.id, body_box.flags)
	ui.pop_parent(kit.ui) // Body
	ui.pop_parent(kit.ui) // Table
}

@(deferred_in_out = kit_table_pop)
kit_table :: proc(
	kit: UI_Kit,
	id_str: string,
	state: ^Kit_Table_State,
	row_count: int,
	desc: Kit_Table_Desc = {},
	loc := #caller_location,
) -> bool {
	assert(state != nil && state.column_count > 0)
	theme := kit.theme
	ctx   := kit.ui
	scale := ctx.dpi_scale

	row_h_lp    := desc.row_height_lp if desc.row_height_lp > 0 else state.row_height_lp
	header_h_lp := desc.header_height_lp if desc.header_height_lp > 0 else state.header_height_lp
	state.active_flags    = desc.flags
	state.active_row_h_lp = row_h_lp
	state.sort_changed    = false
	state.clicked_row     = ui.INDEX_NONE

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
	state.row_width_lp = max(kit_table_total_width_lp(state), body_view_width_lp)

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
								font_id        = .Sans_600,
								font_size_lp   = theme.text_lp[.Small],
								text_vcentered = true,
								text_centered  = column.align == .Center,
								text_overflow  = .Ellipsis,
								text_color     = text_color,
							},
							text  = column.title,
						},
					)
					if is_sorted {
						kit_icon_color(kit, .Chevron_Up if state.sort_direction == .Asc else .Chevron_Down, 12.0, text_color)
					}
				}

				// Grab area on the right edge of the column
				if column.resizable {
					if hdr_rect, has_rect := ui.last_rect(ctx, hdr_id); has_rect && hdr_rect.width_px > 0 {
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

	state.range = kit_list_range(ctx, body_id, row_count, row_h_lp)
	if state.range.top_spacer_lp > 0 {
		_ = ui.push_box(
			ctx,
			{
				id   = ui.id_from_string(ctx, "__tbl_top"),
				size = {ui.size_lp(kit_table_total_width_lp(state)), ui.size_lp(state.range.top_spacer_lp)},
			},
		)
	}
	return true
}

@(private = "file")
kit_table_row_pop :: proc(
	kit: UI_Kit,
	_: ^Kit_Table_State,
	_: int,
	_: bool,
	_: runtime.Source_Code_Location,
	entered: bool,
) {
	if entered do ui.pop_parent(kit.ui)
}

@(deferred_in_out = kit_table_row_pop)
kit_table_row :: proc(
	kit: UI_Kit,
	state: ^Kit_Table_State,
	row_idx: int,
	selected: bool,
	loc := #caller_location,
) -> bool {
	theme  := kit.theme
	row_id := ui.id_from_int(kit.ui, "__r", row_idx)
	signal := ui.interact(kit.ui, row_id, {.Clickable})
	if signal.clicked {
		state.clicked_row = row_idx
		kit.ui.focus_id   = state.body_id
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
		kit.ui,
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

kit_table_cell :: proc(
	kit: UI_Kit,
	state: ^Kit_Table_State,
	col_idx: int,
	text: string,
	tone: Kit_Tone = .Primary,
	mono := false,
	loc := #caller_location,
) {
	assert(col_idx >= 0 && col_idx < state.column_count)
	column     := &state.columns[col_idx]
	cell_flags := ui.Box_Flags{.Draw_Text, .Clip_Children}
	cell_style := ui.Box_Style{
		font_id        = .Mono_400 if mono else .Sans_400,
		font_size_lp   = kit.theme.text_lp[.Small if mono else .Control],
		text_color     = kit_tone_color(kit.theme, tone),
		text_vcentered = true,
		text_centered  = column.align == .Center,
		text_overflow  = .Ellipsis,
	}
	if .Col_Borders in state.active_flags {
		cell_flags             += {.Draw_Border}
		cell_style.borders_px   = {0, 1, 0, 0}
		cell_style.border_color = kit.theme.hair
	}
	_ = ui.push_box(
		kit.ui,
		{
			id     = ui.id_from_int(kit.ui, "__c", col_idx),
			flags  = cell_flags,
			size   = {ui.size_lp(column.width_lp), ui.size_lp(state.active_row_h_lp)},
			pad_lp = {8, 0},
			text   = text,
			style  = cell_style,
		},
	)
}

kit_table_cell_f :: proc(
	kit: UI_Kit,
	state: ^Kit_Table_State,
	col_idx: int,
	format: string,
	args: ..any,
	tone: Kit_Tone = .Primary,
	mono := false,
	allocator := context.temp_allocator,
	loc := #caller_location,
) {
	kit_table_cell(
		kit,
		state,
		col_idx,
		fmt.aprintf(format, ..args, allocator = allocator),
		tone,
		mono,
		loc,
	)
}

@(require_results)
kit_table_navigate :: proc(
	kit: UI_Kit,
	state: ^Kit_Table_State,
	current_row: int,
	row_count: int,
) -> (new_row: int, changed: bool) {
	new_row = current_row
	ctx := kit.ui
	if state == nil || row_count <= 0 || state.body_id == base.ID_NIL do return new_row, false
	if !ui.focusable(ctx, state.body_id) do return new_row, false

	row_h_phys := max(state.active_row_h_lp, 16.0) * max(ctx.dpi_scale, 0.25)
	_, _, view_px, has_scroll := ui.scroll_info(ctx, state.body_id)
	page_rows := max(int(view_px.y / row_h_phys) - 1, 1) if (has_scroll && view_px.y > 0) else TABLE_FALLBACK_PAGE_ROWS

	target := current_row
	if target < 0 do target = 0

	if base.input_consume_key_press(ctx.events, .Up, {}, true) {
		target = max(target - 1, 0)
	} else if base.input_consume_key_press(ctx.events, .Down, {}, true) {
		target = min(target + 1, row_count - 1)
	} else if base.input_consume_key_press(ctx.events, .Page_Up, {}, true) {
		target = max(target - page_rows, 0)
	} else if base.input_consume_key_press(ctx.events, .Page_Down, {}, true) {
		target = min(target + page_rows, row_count - 1)
	} else if base.input_consume_key_press(ctx.events, .Home) {
		target = 0
	} else if base.input_consume_key_press(ctx.events, .End) {
		target = row_count - 1
	} else {
		return new_row, false
	}

	if target != current_row {
		new_row = target
		changed = true
	}

	ui.scroll_show_range(ctx, state.body_id, f32(target) * row_h_phys, f32(target + 1) * row_h_phys)
	return new_row, changed
}

@(test)
test_kit_list_range :: proc(testing_ctx: ^testing.T) {
	empty_range := kit_list_range_compute(0, 400, 0, 24)
	testing.expect_value(testing_ctx, empty_range.first_row, 0)
	testing.expect_value(testing_ctx, empty_range.last_row, 0)

	// 120,000 px / 24 px = row 5000
	mid_range := kit_list_range_compute(120_000, 240, 10_000, 24, overscan_rows = 2)
	testing.expect_value(testing_ctx, mid_range.first_row, 4998)
	testing.expect_value(testing_ctx, mid_range.last_row, 5013)
	testing.expect_value(testing_ctx, mid_range.top_spacer_lp, f32(4998 * 24))
	testing.expect_value(testing_ctx, mid_range.bot_spacer_lp, f32((10_000 - 5013) * 24))
}
