package main

import "core:fmt"
import "core:slice"
import "core:strings"
import fw "../../framework"

// =================================================================================================
// Demo: Composite Data Widgets (10k-Row Virtualized Table + Flat Tree + Code Editor / Text Area)
// Showcases live `Kit_Table_Desc`, `Kit_Tree_Desc`, and `Kit_Code_Desc` customization flags,
// sorting, column resizing, syntax highlighting, branching undo/redo, and O(visible) virtualization.
// =================================================================================================

RECORD_COUNT :: 10_000

Demo_View_Mode :: enum int {
	Tree_And_Table  = 0,
	Code_Editor     = 1,
	Plain_Text_Area = 2,
}

@(rodata)
DEMO_VIEW_MODE_LABELS := [?]string{"Tree + Table (10k)", "Code Editor", "Plain Text Area"}

DEMO_SAMPLE_ODIN_CODE :: `package example

import "core:fmt"
import fw "../../framework"

// Virtualized O(visible) code editor backed by a decoupled Gap Buffer + branching Undo_Tree.
// Try: Ctrl+Wheel to zoom, Tab/Shift+Tab to indent, Ctrl+Z/Y to undo/redo, Shift+Arrows to select!

MAX_WORKERS :: 10_000

Worker_Stats :: struct {
    active_count: u32,
    avg_load_pct: f32,
    healthy:      bool,
}

compute_summary :: proc(loads: []f32) -> Worker_Stats {
    total_load: f32 = 0.0
    for idx in 0 ..< len(loads) {
        total_load += loads[idx]
    }
    avg := total_load / f32(max(len(loads), 1))
    return Worker_Stats{
        active_count = u32(len(loads)),
        avg_load_pct = avg,
        healthy      = avg < 85.0,
    }
}
`

DEMO_SAMPLE_PLAIN_TEXT :: `Plain Multi-Line Text Area Mode (tokenize_line = nil)

This uses the exact same fw.kit_code_editor widget with:
- Sans-serif proportional font (.Sans_400)
- No line-number gutter
- No syntax highlighter callback

Try double-clicking a word, triple-clicking a line, Ctrl+Left/Right,
Ctrl+C / Ctrl+V, or Ctrl+Z / Ctrl+Y!
`

Record_Category :: enum u8 {
	Core,
	Network,
	Storage,
	Telemetry,
}

@(rodata)
CATEGORY_NAMES := [Record_Category]string{
	.Core      = "Core",
	.Network   = "Network",
	.Storage   = "Storage",
	.Telemetry = "Telemetry",
}

Demo_Record :: struct {
	id:         u32,
	name:       fw.Text_Buf(48),
	category:   Record_Category,
	latency_us: u32,
	load_pct:   f32,
	active:     bool,
}

Data_Demo_State :: struct {
	dark_theme:        bool,
	view_mode:         int,
	records:           []Demo_Record,
	sorted_indices:    []u32,
	selected_id:       u32,

	table_state:       fw.Kit_Table_State,
	table_zebra:       bool,
	table_row_lines:   bool,
	table_col_lines:   bool,
	table_header:      bool,
	table_fill_sel:    bool,

	tree_expanded:     [5]bool, // [0] root + [1..4] categories
	tree_rows:         []fw.Kit_Tree_Row,
	tree_row_count:    int,
	tree_dirty:        bool,
	tree_guides:       bool,
	tree_full_toggle:  bool,
	root_badge:        fw.Text_Buf(16),
	cat_badges:        [Record_Category]fw.Text_Buf(16),

	code_editor:       fw.Kit_Code_Editor_State,
	plain_editor:      fw.Kit_Code_Editor_State,
	code_line_numbers: bool,
	code_hl_line:      bool,
	code_read_only:    bool,
}

TREE_ROOT_ID :: u64(1)
TREE_CAT_BASE :: u64(10)
TREE_REC_BIT  :: u64(1) << 63

Demo_Sort_Ctx :: struct {
	records:   []Demo_Record,
	column:    int,
	ascending: bool,
}

demo_data_init :: proc(state: ^Data_Demo_State) {
	state.dark_theme       = true
	state.table_zebra      = true
	state.table_header     = true
	state.tree_guides      = true
	state.tree_full_toggle = true

	state.records        = make([]Demo_Record, RECORD_COUNT)
	state.sorted_indices = make([]u32, RECORD_COUNT)
	state.tree_rows      = make([]fw.Kit_Tree_Row, RECORD_COUNT + 16)

	categories := [?]Record_Category{.Core, .Network, .Storage, .Telemetry}
	for idx in u32(0) ..< RECORD_COUNT {
		cat := categories[idx % u32(len(categories))]
		state.records[idx] = Demo_Record{
			id         = idx + 1,
			name       = fw.text_buf_make(48, fmt.tprintf("%s_Worker_%05d", CATEGORY_NAMES[cat], idx + 1)),
			category   = cat,
			latency_us = 15 + (idx * 37) % 2400,
			load_pct   = f32((idx * 13) % 1000) * 0.1,
			active     = (idx % 11) != 0,
		}
		state.sorted_indices[idx] = idx
	}
	state.selected_id      = 1
	state.tree_expanded[0] = true
	state.tree_expanded[1] = true
	state.tree_dirty       = true

	columns := [?]fw.Kit_Table_Column{
		{title = "ID",           width_px = 68,  min_width_px = 48, align = .Center, sortable = true, resizable = true},
		{title = "Worker Name",  width_px = 200, min_width_px = 90, sortable = true, resizable = true},
		{title = "Category",     width_px = 100, min_width_px = 60, sortable = true, resizable = true},
		{title = "Latency (us)", width_px = 105, min_width_px = 70, sortable = true, resizable = true},
		{title = "Load (%)",     width_px = 85,  min_width_px = 60, sortable = true, resizable = true},
		{title = "Active",       width_px = 70,  min_width_px = 50, align = .Center, sortable = true, resizable = true},
	}
	fw.kit_table_init(&state.table_state, columns[:], row_height_px = 24.0)

	state.code_line_numbers = true
	state.code_hl_line      = true
	fw.kit_code_editor_init(&state.code_editor, DEMO_SAMPLE_ODIN_CODE)
	fw.kit_code_editor_init(&state.plain_editor, DEMO_SAMPLE_PLAIN_TEXT)
}

demo_data_shutdown :: proc(state: ^Data_Demo_State) {
	fw.kit_code_editor_shutdown(&state.code_editor)
	fw.kit_code_editor_shutdown(&state.plain_editor)
	delete(state.records)
	delete(state.sorted_indices)
	delete(state.tree_rows)
}

@(private = "file")
demo_is_ident_char :: proc(byte_val: u8) -> bool {
	return (byte_val >= 'a' && byte_val <= 'z') ||
		(byte_val >= 'A' && byte_val <= 'Z') ||
		(byte_val >= '0' && byte_val <= '9') ||
		byte_val == '_'
}

@(private = "file")
demo_tokenize_odin_line :: proc(
	_:         rawptr,
	_:         int,
	line_text: string,
	out_spans: []fw.Kit_Code_Span,
) -> (span_count: int) {
	line_len := len(line_text)
	byte_idx := 0
	for byte_idx < line_len && span_count < len(out_spans) {
		ch := line_text[byte_idx]
		if ch == '/' && byte_idx + 1 < line_len && line_text[byte_idx + 1] == '/' {
			out_spans[span_count] = {u16(byte_idx), u16(line_len), .Comment}
			span_count += 1
			break
		}
		if ch == '"' || ch == '`' {
			quote     := ch
			str_start := byte_idx
			byte_idx  += 1
			for byte_idx < line_len {
				if quote == '"' && line_text[byte_idx] == '\\' && byte_idx + 1 < line_len {
					byte_idx += 2
					continue
				}
				if line_text[byte_idx] == quote {
					byte_idx += 1
					break
				}
				byte_idx += 1
			}
			out_spans[span_count] = {u16(str_start), u16(byte_idx), .String}
			span_count += 1
			continue
		}
		if ch >= '0' && ch <= '9' {
			num_start := byte_idx
			for byte_idx < line_len &&
			    ((line_text[byte_idx] >= '0' && line_text[byte_idx] <= '9') ||
			        line_text[byte_idx] == '_' ||
			        line_text[byte_idx] == '.') {
				byte_idx += 1
			}
			out_spans[span_count] = {u16(num_start), u16(byte_idx), .Number}
			span_count += 1
			continue
		}
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_' {
			ident_start := byte_idx
			for byte_idx < line_len && demo_is_ident_char(line_text[byte_idx]) {
				byte_idx += 1
			}
			word := line_text[ident_start:byte_idx]
			kind := fw.Kit_Code_Token_Kind.Default
			switch word {
			case "package", "import", "proc", "struct", "for", "in", "return", "if", "else", "defer", "switch", "case", "true", "false":
				kind = .Keyword
			case "u32", "i32", "f32", "f64", "int", "bool", "string", "Worker_Stats":
				kind = .Type
			}
			if kind != .Default {
				out_spans[span_count] = {u16(ident_start), u16(byte_idx), kind}
				span_count += 1
			}
			continue
		}
		byte_idx += 1
	}
	return span_count
}

demo_data_resort :: proc(state: ^Data_Demo_State) {
	for idx in u32(0) ..< RECORD_COUNT {
		state.sorted_indices[idx] = idx
	}
	if state.table_state.sort_column < 0 || state.table_state.sort_direction == .None do return

	sort_ctx := Demo_Sort_Ctx{
		records   = state.records,
		column    = state.table_state.sort_column,
		ascending = state.table_state.sort_direction == .Asc,
	}
	slice.sort_by_with_data(
		state.sorted_indices,
		proc(left_idx, right_idx: u32, user_data: rawptr) -> bool {
			ctx   := cast(^Demo_Sort_Ctx)user_data
			left  := &ctx.records[left_idx]
			right := &ctx.records[right_idx]
			cmp: int
			switch ctx.column {
			case 0: cmp = int(left.id) - int(right.id)
			case 1: cmp = strings.compare(fw.text_buf_str(&left.name), fw.text_buf_str(&right.name))
			case 2: cmp = int(left.category) - int(right.category)
			case 3: cmp = int(left.latency_us) - int(right.latency_us)
			case 4: cmp = -1 if left.load_pct < right.load_pct else (1 if left.load_pct > right.load_pct else 0)
			case 5: cmp = int(left.active) - int(right.active)
			}
			if cmp == 0 do cmp = int(left_idx) - int(right_idx)
			return cmp < 0 if ctx.ascending else cmp > 0
		},
		&sort_ctx,
	)
}

demo_data_rebuild_tree :: proc(state: ^Data_Demo_State) {
	if !state.tree_dirty do return

	counts: [Record_Category]u32
	for &record in state.records {
		counts[record.category] += 1
	}

	row_count := 0
	state.root_badge = fw.text_buf_make(16, fmt.tprintf("%d", len(state.records)))
	state.tree_rows[row_count] = fw.Kit_Tree_Row{
		id    = TREE_ROOT_ID,
		label = "All Workers",
		badge = fw.text_buf_str(&state.root_badge),
		depth = 0,
		flags = {.HasChildren} | ({.Expanded} if state.tree_expanded[0] else {}),
	}
	row_count += 1

	if state.tree_expanded[0] {
		for category in Record_Category {
			expanded := state.tree_expanded[1 + int(category)]
			state.cat_badges[category] = fw.text_buf_make(16, fmt.tprintf("%d", counts[category]))
			state.tree_rows[row_count] = fw.Kit_Tree_Row{
				id    = TREE_CAT_BASE + u64(category),
				label = CATEGORY_NAMES[category],
				badge = fw.text_buf_str(&state.cat_badges[category]),
				depth = 1,
				flags = {.HasChildren} | ({.Expanded} if expanded else {}),
			}
			row_count += 1

			if expanded {
				for &record in state.records {
					if record.category != category do continue
					state.tree_rows[row_count] = fw.Kit_Tree_Row{
						id    = TREE_REC_BIT | u64(record.id),
						label = fw.text_buf_str(&record.name),
						depth = 2,
					}
					row_count += 1
				}
			}
		}
	}

	state.tree_row_count = row_count
	state.tree_dirty     = false
}

demo_data_frame :: proc(host: ^fw.App, state: ^Data_Demo_State) {
	editor_focused :=
		(state.code_editor.scroll_id  != fw.UI_ID_NIL && host.ui.focus_id == state.code_editor.scroll_id) ||
		(state.plain_editor.scroll_id != fw.UI_ID_NIL && host.ui.focus_id == state.plain_editor.scroll_id)
	if !editor_focused && fw.input_consume_key_press(&host.os.events, .Escape) {
		host.os.should_quit = true
		return
	}

	host.theme = fw.theme_make_dark() if state.dark_theme else fw.theme_make_light()
	kit := fw.app_kit(host)

	if fw.kit_col(kit, {id = "root", width = fw.size_grow(), height = fw.size_grow(), pad_px = {14, 12}, gap_px = 10}) {
		// Top bar: mode switcher + contextual toggles
		if fw.kit_row(kit, {id = "top_controls", width = fw.size_grow(), gap_px = 12, cross_align = .Center}) {
			_ = fw.kit_segmented(kit, "mode_seg", DEMO_VIEW_MODE_LABELS[:], &state.view_mode)
			fw.kit_spacer(kit)
			if Demo_View_Mode(state.view_mode) == .Tree_And_Table {
				fw.kit_switch(kit, "Zebra", &state.table_zebra)
				fw.kit_switch(kit, "Row Lines", &state.table_row_lines)
				fw.kit_switch(kit, "Col Lines", &state.table_col_lines)
				fw.kit_switch(kit, "Header", &state.table_header)
				fw.kit_switch(kit, "Fill Sel", &state.table_fill_sel)
				fw.kit_switch(kit, "Tree Guides", &state.tree_guides)
			} else {
				if Demo_View_Mode(state.view_mode) == .Code_Editor {
					fw.kit_switch(kit, "Line Numbers", &state.code_line_numbers)
				}
				fw.kit_switch(kit, "Highlight Line", &state.code_hl_line)
				fw.kit_switch(kit, "Read-Only", &state.code_read_only)
			}
			fw.kit_switch(kit, "Dark", &state.dark_theme)
		}

		switch Demo_View_Mode(state.view_mode) {
		case .Tree_And_Table:
		// Main split: Flat Tree (left) + Virtualized 10k Table (right)
		if fw.kit_row(kit, {id = "split", width = fw.size_grow(), height = fw.size_grow(), gap_px = 12}) {
			// Left: Non-recursive Flat Tree
			if fw.kit_card(kit, {id = "tree_pane", width = fw.size_px(260), height = fw.size_grow(), pad_px = {10, 10}, gap_px = 8}) {
				fw.kit_heading(kit, "Flat Tree View", 13.0)
				demo_data_rebuild_tree(state)

				tree_desc: fw.Kit_Tree_Desc
				if !state.tree_guides     do tree_desc.flags += {.Hide_Guides}
				if state.tree_full_toggle do tree_desc.flags += {.Full_Row_Toggle}

				selected_node := TREE_REC_BIT | u64(state.selected_id)
				tree_res := fw.kit_tree(kit, "demo_tree", state.tree_rows[:state.tree_row_count], selected_node, tree_desc)

				if tree_res.toggled_id == TREE_ROOT_ID {
					state.tree_expanded[0] = !state.tree_expanded[0]
					state.tree_dirty = true
				} else if tree_res.toggled_id >= TREE_CAT_BASE && tree_res.toggled_id < TREE_CAT_BASE + u64(len(Record_Category)) {
					slot := 1 + int(tree_res.toggled_id - TREE_CAT_BASE)
					state.tree_expanded[slot] = !state.tree_expanded[slot]
					state.tree_dirty = true
				} else if (tree_res.clicked_id & TREE_REC_BIT) != 0 {
					state.selected_id = u32(tree_res.clicked_id & 0xFFFF_FFFF)
				}
			}

			// Right: Virtualized 10,000-Row Table
			if fw.kit_card(kit, {id = "table_pane", width = fw.size_grow(), height = fw.size_grow(), pad_px = {10, 10}, gap_px = 8}) {
				if fw.kit_row(kit, {id = "tbl_hdr_bar", width = fw.size_grow(), cross_align = .Center}) {
					fw.kit_heading(kit, "Virtualized Table", 13.0)
					fw.kit_spacer(kit)
					fw.kit_mono_f(kit, "Selected #%d  ·  UI Boxes: %d", state.selected_id, kit.ui.box_count, tone = .Dim)
				}

				table_desc: fw.Kit_Table_Desc
				if !state.table_zebra     do table_desc.flags += {.No_Zebra}
				if state.table_row_lines  do table_desc.flags += {.Row_Borders}
				if state.table_col_lines  do table_desc.flags += {.Col_Borders}
				if !state.table_header    do table_desc.flags += {.Hide_Header}
				if state.table_fill_sel   do table_desc.flags += {.Selection_Fill_Only}

				if fw.kit_table(kit, "demo_table", &state.table_state, RECORD_COUNT, table_desc) {
					visible_range := state.table_state.range
					for row_idx in visible_range.first_row ..< visible_range.last_row {
						record      := &state.records[state.sorted_indices[row_idx]]
						is_selected := record.id == state.selected_id
						if fw.kit_table_row(kit, &state.table_state, row_idx, is_selected) {
							fw.kit_table_cell_f(kit, &state.table_state, 0, "%d", record.id, tone = .Dim, mono = true)
							fw.kit_table_cell(kit, &state.table_state, 1, fw.text_buf_str(&record.name))
							fw.kit_table_cell(kit, &state.table_state, 2, CATEGORY_NAMES[record.category], tone = .Secondary)
							fw.kit_table_cell_f(kit, &state.table_state, 3, "%d", record.latency_us, tone = .Secondary, mono = true)
							fw.kit_table_cell_f(kit, &state.table_state, 4, "%.1f%%", record.load_pct, tone = .Secondary, mono = true)
							fw.kit_table_cell(kit, &state.table_state, 5, "YES" if record.active else "NO", tone = .Accent if record.active else .Dim, mono = true)
						}
					}
				}
				if state.table_state.sort_changed {
					demo_data_resort(state)
				}
				if state.table_state.clicked_row >= 0 && state.table_state.clicked_row < RECORD_COUNT {
					state.selected_id = state.records[state.sorted_indices[state.table_state.clicked_row]].id
				}
				// Keyboard navigation (Up/Down/PageUp/PageDown/Home/End + auto-scroll)
				selected_row := -1
				for scan_idx in 0 ..< RECORD_COUNT {
					if state.records[state.sorted_indices[scan_idx]].id == state.selected_id {
						selected_row = scan_idx
						break
					}
				}
				if next_row, nav_changed := fw.kit_table_navigate(kit, &state.table_state, selected_row, RECORD_COUNT); nav_changed {
					state.selected_id = state.records[state.sorted_indices[next_row]].id
				}
			}
		}

		case .Code_Editor, .Plain_Text_Area:
			is_code := Demo_View_Mode(state.view_mode) == .Code_Editor
			editor  := &state.code_editor if is_code else &state.plain_editor

			if fw.kit_card(kit, {id = "editor_pane", width = fw.size_grow(), height = fw.size_grow(), pad_px = {12, 10}, gap_px = 8}) {
				if fw.kit_row(kit, {id = "ed_hdr_bar", width = fw.size_grow(), gap_px = 8, cross_align = .Center}) {
					fw.kit_heading(kit, "Virtualized Code Editor" if is_code else "Plain Multi-Line Text Area", 13.0)
					fw.kit_spacer(kit)
					caret_line := fw.text_buffer_line_from_byte(&editor.buf, editor.cursor_byte)
					line_start, _ := fw.text_buffer_line_range(&editor.buf, caret_line)
					fw.kit_mono_f(
						kit,
						"Ln %d, Col %d  ·  %d lines  ·  %.1fpx  ·  undo %d",
						caret_line + 1,
						editor.cursor_byte - line_start + 1,
						fw.text_buffer_line_count(&editor.buf),
						editor.font_size_px,
						editor.undo.count - 1,
						tone = .Dim,
					)
					if fw.kit_button(kit, "Reset", {size = .Sm}).clicked {
						fw.kit_code_editor_set_text(editor, DEMO_SAMPLE_ODIN_CODE if is_code else DEMO_SAMPLE_PLAIN_TEXT)
					}
				}

				code_flags: fw.Kit_Code_Flags
				if is_code && state.code_line_numbers do code_flags += {.Show_Line_Numbers}
				if state.code_hl_line                 do code_flags += {.Highlight_Current_Line}
				if state.code_read_only               do code_flags += {.Read_Only}

				_ = fw.kit_code_editor(
					kit,
					"demo_code_ed" if is_code else "demo_plain_ed",
					editor,
					{
						flags         = code_flags,
						font_id       = .Mono_400 if is_code else .Sans_400,
						tokenize_line = demo_tokenize_odin_line if is_code else nil,
					},
				)
			}
		}
	}
}

main :: proc() {
	host: fw.App
	if !fw.app_init(&host, {width_px = 1140, height_px = 680, title = "Demo — Composite Data Widgets (10k Rows)"}) {
		fmt.eprintln("demo_data: app_init failed")
		return
	}
	defer fw.app_shutdown(&host)

	state := new(Data_Demo_State)
	defer free(state)
	demo_data_init(state)
	defer demo_data_shutdown(state)

	fw.app_run(&host, state, demo_data_frame)
}
