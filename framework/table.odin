package framework

import "base:runtime"
import "core:fmt"
import "core:testing"

// =================================================================================================
// Shared O(1) Virtualized List Clipper & Generic Virtualized Table (`kit_table`)
// =================================================================================================

TABLE_COLUMN_CAPACITY          :: 16
TABLE_DEFAULT_ROW_HEIGHT_PX    :: f32(24.0)
TABLE_DEFAULT_HEADER_HEIGHT_PX :: f32(26.0)
TABLE_DEFAULT_COL_WIDTH_PX     :: f32(100.0)
TABLE_DEFAULT_COL_MIN_WIDTH_PX :: f32(40.0)
TABLE_RESIZE_GRAB_WIDTH_PX     :: f32(6.0)
TABLE_FALLBACK_VIEW_HEIGHT_PX  :: f32(600.0)
TABLE_FALLBACK_PAGE_ROWS       :: 10

Kit_List_Range :: struct {
	first_row:      int,
	last_row:       int, // Exclusive: iterate `for row_idx in range.first_row ..< range.last_row`
	top_spacer_px:  f32, // Logical px spacer above visible rows
	bot_spacer_px:  f32, // Logical px spacer below visible rows
}

@(require_results)
kit_list_range_compute :: proc(
	scroll_y_logical_px: f32,
	view_height_logical_px: f32,
	row_count: int,
	row_height_px: f32,
	overscan_rows := 2,
) -> Kit_List_Range {
	if row_count <= 0 || row_height_px <= 0 do return {}

	first_row := clamp(int(scroll_y_logical_px / row_height_px) - overscan_rows, 0, row_count)
	last_row := clamp(
		int((scroll_y_logical_px + view_height_logical_px) / row_height_px) + 1 + overscan_rows,
		first_row,
		row_count,
	)

	return Kit_List_Range{
		first_row     = first_row,
		last_row      = last_row,
		top_spacer_px = f32(first_row) * row_height_px,
		bot_spacer_px = f32(row_count - last_row) * row_height_px,
	}
}

@(require_results)
kit_list_range :: proc(
	ui: ^UI_State,
	scroll_id: UI_Id,
	row_count: int,
	row_height_px: f32,
	overscan_rows := 2,
) -> Kit_List_Range {
	scale := max(ui.dpi_scale, 0.25)
	offset_px, _, view_px, has_scroll := ui_scroll_info(ui, scroll_id)
	scroll_y_logical_px := (offset_px.y / scale) if has_scroll else 0.0
	view_height_logical_px := (view_px.y / scale) if (has_scroll && view_px.y > 0) else TABLE_FALLBACK_VIEW_HEIGHT_PX

	return kit_list_range_compute(
		scroll_y_logical_px,
		view_height_logical_px,
		row_count,
		row_height_px,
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
	No_Zebra,            // Disable alternating odd-row subtle zebra tint
	Row_Borders,         // Draw 1 px horizontal divider on every row
	Col_Borders,         // Draw 1 px vertical dividers between body cells
	Hide_Header,         // Frameless virtualized list mode (no sticky header)
	Selection_Fill_Only, // Fill-only selection without lime outline border
}
Kit_Table_Flags :: bit_set[Kit_Table_Flag; u8]

Kit_Table_Desc :: struct {
	flags:            Kit_Table_Flags,
	row_height_px:    f32, // 0 -> state.row_height_px (default 24 px)
	header_height_px: f32, // 0 -> state.header_height_px (default 26 px)
}

Kit_Table_Column :: struct {
	title:        string,
	width_px:     f32,
	min_width_px: f32,
	align:        Kit_Table_Align,
	sortable:     bool,
	resizable:    bool,
}

Kit_Table_State :: struct {
	columns:             [TABLE_COLUMN_CAPACITY]Kit_Table_Column,
	column_count:        int,
	sort_column:         int, // -1 = unsorted
	sort_direction:      Kit_Sort_Direction,
	row_height_px:       f32,
	header_height_px:    f32,

	// Per-frame active config & outputs populated by kit_table:
	active_flags:        Kit_Table_Flags,
	active_row_h_px:     f32,
	body_id:             UI_Id,
	range:               Kit_List_Range,
	row_width_px:        f32,
	sort_changed:        bool,
	clicked_row:         int, // -1 if none

	// Internal column resize drag state:
	resizing_column:     int, // -1 = none
	resize_start_x_px:   f32,
	resize_start_w_px:   f32,
}

kit_table_init :: proc(
	state: ^Kit_Table_State,
	columns: []Kit_Table_Column,
	row_height_px: f32 = TABLE_DEFAULT_ROW_HEIGHT_PX,
) {
	assert(state != nil && len(columns) <= TABLE_COLUMN_CAPACITY)
	state^ = {}
	state.column_count     = len(columns)
	state.sort_column      = INDEX_NONE
	state.row_height_px    = row_height_px
	state.header_height_px = TABLE_DEFAULT_HEADER_HEIGHT_PX
	state.resizing_column  = INDEX_NONE
	state.clicked_row      = INDEX_NONE

	for col_idx in 0 ..< len(columns) {
		column := columns[col_idx]
		if column.width_px <= 0     do column.width_px = TABLE_DEFAULT_COL_WIDTH_PX
		if column.min_width_px <= 0 do column.min_width_px = TABLE_DEFAULT_COL_MIN_WIDTH_PX
		state.columns[col_idx] = column
	}
}

@(private = "file")
kit_table_total_width_px :: proc(state: ^Kit_Table_State) -> f32 {
	total_width_px := f32(0)
	for col_idx in 0 ..< state.column_count {
		total_width_px += state.columns[col_idx].width_px
	}
	return total_width_px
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
	x_scroll_pad_px := ui_metric_table_x_scroll_pad_px(kit.theme.metrics, kit.ui.scrollbar_mode)
	bottom_pad_px   := state.range.bot_spacer_px + x_scroll_pad_px
	if bottom_pad_px > 0 {
		_ = ui_push_box(
			kit.ui,
			{
				id   = ui_id_from_string(kit.ui, "__tbl_bot"),
				size = {size_px(1), size_px(bottom_pad_px)},
			},
		)
	}
	// Emit automatic 2D scrollbars for body, then pop body + outer table column.
	body_box := &kit.ui.boxes[kit.ui.parent_stack[kit.ui.parent_depth - 1]]
	kit_scrollbar_overlay(kit, body_box.id, body_box.flags)
	ui_pop_parent(kit.ui) // body
	ui_pop_parent(kit.ui) // outer table col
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
	ui    := kit.ui
	scale := ui.dpi_scale

	row_h_px    := desc.row_height_px if desc.row_height_px > 0 else state.row_height_px
	header_h_px := desc.header_height_px if desc.header_height_px > 0 else state.header_height_px
	state.active_flags    = desc.flags
	state.active_row_h_px = row_h_px
	state.sort_changed    = false
	state.clicked_row     = INDEX_NONE

	// Active column resize drag (0-lag mouse delta)
	if state.resizing_column >= 0 {
		if .Left not_in ui.input.mouse_down {
			state.resizing_column = INDEX_NONE
		} else {
			column := &state.columns[state.resizing_column]
			delta_x_logical := (ui.input.mouse_pos_px.x - state.resize_start_x_px) / max(scale, 0.25)
			column.width_px = max(state.resize_start_w_px + delta_x_logical, column.min_width_px)
			ui.desired_cursor = .Resize_EW
			ui_request_redraw(ui)
		}
	}

	outer_style := UI_Box_Style{
		fill_color   = theme.well,
		border_color = theme.edge,
		borders_px   = borders_all(1),
		radii_px     = radii_all(theme.radius_key_px),
	}
	if !ui_push_container(
		ui,
		.Col,
		{
			id     = id_str,
			width  = size_grow(),
			height = size_grow(),
			flags  = {.Clip_Children},
			style  = outer_style,
		},
		loc,
	) {
		return false
	}

	// Read body's scroll_x and viewport width so sticky header & rows match pane width cleanly.
	body_id := ui_id_from_string(ui, "__tbl_body")
	state.body_id = body_id
	body_scroll_px, _, body_view_px, has_body_scroll := ui_scroll_info(ui, body_id)
	scroll_x_px := body_scroll_px.x if has_body_scroll else 0.0
	body_view_width_logical := (body_view_px.x / max(scale, 0.25)) if (has_body_scroll && body_view_px.x > 0) else 0.0
	state.row_width_px = max(kit_table_total_width_px(state), body_view_width_logical)

	// 1. Sticky Header Row (clipped, scrolled horizontally via offset)
	if .Hide_Header not_in desc.flags {
		header_style := UI_Box_Style{
			fill_color   = theme.face1,
			borders_px   = {0, 0, 1, 0},
			border_color = theme.edge,
		}
		if ui_push_container(
			ui,
			.Row,
			{
				id          = "__tbl_hdr",
				width       = size_grow(),
				height      = size_px(header_h_px),
				cross_align = .Center,
				flags       = {.Clip_Children},
				style       = header_style,
			},
		) {
			// Sync sticky header horizontal shift with body's scroll_x.
			header_box := &ui.boxes[ui.parent_stack[ui.parent_depth - 1]]
			header_box.scroll_offset_px.x = scroll_x_px

			for col_idx in 0 ..< state.column_count {
				column     := &state.columns[col_idx]
				hdr_flags  := UI_Box_Flags{.Clip_Children} | ({.Clickable} if column.sortable else {})
				hdr_id     := ui_id_from_int(ui, "__hdr", col_idx)
				hdr_signal := ui_interact(ui, hdr_id, hdr_flags) if column.sortable else {}

				if column.sortable && hdr_signal.clicked {
					if state.sort_column != col_idx {
						state.sort_column    = col_idx
						state.sort_direction = .Asc
					} else if state.sort_direction == .Asc {
						state.sort_direction = .Desc
					} else {
						state.sort_column    = INDEX_NONE
						state.sort_direction = .None
					}
					state.sort_changed = true
				}

				is_sorted  := state.sort_column == col_idx && state.sort_direction != .None
				text_color := theme.lime_line if is_sorted else (theme.ink if hdr_signal.hovered else theme.ink2)
				cell_style := UI_Box_Style{
					borders_px   = {0, 1, 0, 0},
					border_color = theme.hair,
				}
				if hdr_signal.hovered do cell_style.fill_color = theme.face2

				if ui_row(
					ui,
					{
						id_override = hdr_id,
						width       = size_px(column.width_px),
						height      = size_px(header_h_px),
						pad_px      = {8, 0},
						gap_px      = 4,
						cross_align = .Center,
						flags       = hdr_flags | {.Draw_Border} | ({.Draw_Background} if hdr_signal.hovered else {}),
						style       = cell_style,
					},
				) {
					_ = ui_push_box(
						ui,
						{
							id    = ui_id_from_string(ui, "__hdr_label"),
							flags = {.Draw_Text, .Clip_Children},
							size  = {size_grow(), size_grow()},
							style = UI_Box_Style{
								font_id        = .Sans_600,
								font_size_px   = theme.text_px[.Small],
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

				// 6 px invisible drag handle on right edge of resizable column
				if column.resizable {
					if hdr_rect, has_rect := ui_last_rect(ui, hdr_id); has_rect && hdr_rect.width_px > 0 {
						grab_width_px := TABLE_RESIZE_GRAB_WIDTH_PX * scale
						grab_rect := UI_Rect{
							x_px      = hdr_rect.x_px + hdr_rect.width_px - grab_width_px * 0.5,
							y_px      = hdr_rect.y_px,
							width_px  = grab_width_px,
							height_px = hdr_rect.height_px,
						}
						resize_id     := ui_id_from_int(ui, "__col_res", col_idx)
						resize_signal := ui_interact(ui, resize_id, {.Clickable, .Draggable})
						if resize_signal.hovered || state.resizing_column == col_idx {
							ui.desired_cursor = .Resize_EW
						}
						if resize_signal.pressed {
							state.resizing_column   = col_idx
							state.resize_start_x_px = ui.input.mouse_pos_px.x
							state.resize_start_w_px = column.width_px
						}
						_ = ui_push_box(
							ui,
							{id = resize_id, flags = {.Floating, .Clickable, .Draggable}, floating_rect = grab_rect},
						)
					}
				}
			}
			ui_pop_parent(ui)
		}
	}

	// 2. Virtualized Scroll Body
	_ = ui_push_container(
		ui,
		.Col,
		{
			id     = "__tbl_body",
			width  = size_grow(),
			height = size_grow(),
			flags  = {.Scroll_X, .Scroll_Y},
		},
	)

	state.range = kit_list_range(ui, body_id, row_count, row_h_px)
	if state.range.top_spacer_px > 0 {
		_ = ui_push_box(
			ui,
			{
				id   = ui_id_from_string(ui, "__tbl_top"),
				size = {size_px(kit_table_total_width_px(state)), size_px(state.range.top_spacer_px)},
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
	if entered do ui_pop_parent(kit.ui)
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
	row_id := ui_id_from_int(kit.ui, "__r", row_idx)
	signal := ui_interact(kit.ui, row_id, {.Clickable})
	if signal.clicked {
		state.clicked_row = row_idx
		kit.ui.focus_id   = state.body_id
	}

	row_style := UI_Box_Style{}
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

	return ui_push_container(
		kit.ui,
		.Row,
		{
			id_override = row_id,
			width       = size_px(state.row_width_px),
			height      = size_px(state.active_row_h_px),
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
	cell_flags := UI_Box_Flags{.Draw_Text, .Clip_Children}
	cell_style := UI_Box_Style{
		font_id        = .Mono_400 if mono else .Sans_400,
		font_size_px   = kit.theme.text_px[.Small if mono else .Control],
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
	_ = ui_push_box(
		kit.ui,
		{
			id     = ui_id_from_int(kit.ui, "__c", col_idx),
			flags  = cell_flags,
			size   = {size_px(column.width_px), size_px(state.active_row_h_px)},
			pad_px = {8, 0},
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

// Keyboard navigation (Up/Down/PageUp/PageDown/Home/End) + automatic scroll-into-view when focused.
@(require_results)
kit_table_navigate :: proc(
	kit: UI_Kit,
	state: ^Kit_Table_State,
	current_row: int,
	row_count: int,
) -> (new_row: int, changed: bool) {
	new_row = current_row
	ui := kit.ui
	if state == nil || row_count <= 0 || state.body_id == UI_ID_NIL do return new_row, false
	if !ui_focusable(ui, state.body_id) do return new_row, false

	row_h_phys := max(state.active_row_h_px, 16.0) * max(ui.dpi_scale, 0.25)
	_, _, view_px, has_scroll := ui_scroll_info(ui, state.body_id)
	page_rows := max(int(view_px.y / row_h_phys) - 1, 1) if (has_scroll && view_px.y > 0) else TABLE_FALLBACK_PAGE_ROWS

	target := current_row
	if target < 0 do target = 0

	if input_consume_key_press(ui.events, .Up, {}, true) {
		target = max(target - 1, 0)
	} else if input_consume_key_press(ui.events, .Down, {}, true) {
		target = min(target + 1, row_count - 1)
	} else if input_consume_key_press(ui.events, .Page_Up, {}, true) {
		target = max(target - page_rows, 0)
	} else if input_consume_key_press(ui.events, .Page_Down, {}, true) {
		target = min(target + page_rows, row_count - 1)
	} else if input_consume_key_press(ui.events, .Home) {
		target = 0
	} else if input_consume_key_press(ui.events, .End) {
		target = row_count - 1
	} else {
		return new_row, false
	}

	if target != current_row {
		new_row = target
		changed = true
	}

	ui_scroll_show_range(ui, state.body_id, f32(target) * row_h_phys, f32(target + 1) * row_h_phys)
	return new_row, changed
}

@(test)
test_kit_list_range :: proc(testing_ctx: ^testing.T) {
	empty_range := kit_list_range_compute(0, 400, 0, 24)
	testing.expect_value(testing_ctx, empty_range.first_row, 0)
	testing.expect_value(testing_ctx, empty_range.last_row, 0)

	// 10,000 rows scrolled halfway down (120,000 px / 24 px = row 5000)
	mid_range := kit_list_range_compute(120_000, 240, 10_000, 24, overscan_rows = 2)
	testing.expect_value(testing_ctx, mid_range.first_row, 4998)
	testing.expect_value(testing_ctx, mid_range.last_row, 5013)
	testing.expect_value(testing_ctx, mid_range.top_spacer_px, f32(4998 * 24))
	testing.expect_value(testing_ctx, mid_range.bot_spacer_px, f32((10_000 - 5013) * 24))
}
