package framework

import "core:fmt"
import "core:math"
import "core:mem"
import "core:testing"
import "core:unicode/utf8"

// =================================================================================================
// Multi-Line Text Area & Code Editor (`kit_code_editor`)
// Virtualized O(visible lines) rendering over the decoupled `Text_Buffer` 6-op seam + branching
// `Undo_Tree(Code_Undo_Edit)` + pluggable stateless per-line syntax highlighter.
// =================================================================================================

CODE_LINE_SCRATCH_BYTES   :: 4096
CODE_LINE_SPANS_MAX       :: 256
CODE_UNDO_SLAB_BYTES      :: 256 * 1024 // Fixed circular byte slab for undo text (0 per-edit allocs)
CODE_DEFAULT_FONT_SIZE_PX :: f32(12.5)
CODE_MIN_FONT_SIZE_PX     :: f32(8.0)
CODE_MAX_FONT_SIZE_PX     :: f32(32.0)
CODE_DEFAULT_TAB_SPACES   :: 4

Kit_Code_Token_Kind :: enum u8 {
	Default,
	Keyword,
	Type,
	String,
	Number,
	Comment,
	Operator,
	Preprocessor,
	Error,
}

Kit_Code_Span :: struct {
	start_byte: u16, // Byte offset within the current line
	end_byte:   u16,
	kind:       Kit_Code_Token_Kind,
}

// Stateless per-line tokenizer: fills `out_spans` with non-overlapping spans for `line_text`.
// Leave nil in `Kit_Code_Desc` for a plain multi-line text area.
Kit_Code_Tokenizer_Proc :: #type proc(
	user_data: rawptr,
	line_idx:  int,
	line_text: string,
	out_spans: []Kit_Code_Span,
) -> (span_count: int)

Kit_Code_Flag :: enum u8 {
	Show_Line_Numbers,
	Highlight_Current_Line,
	Read_Only,
	Use_Tabs,
	Hide_Border,
}
Kit_Code_Flags :: bit_set[Kit_Code_Flag; u8]

Kit_Code_Desc :: struct {
	flags:         Kit_Code_Flags,
	font_id:       Font_Id,                 // Default .Mono_400
	font_size_px:  f32,                     // 0 -> state.font_size_px (supports Ctrl+Wheel zoom)
	tab_spaces:    int,                     // 0 -> CODE_DEFAULT_TAB_SPACES
	tokenize_line: Kit_Code_Tokenizer_Proc, // nil -> plain text area
	tokenize_data: rawptr,
	width:         UI_Size,                 // 0 -> size_grow()
	height:        UI_Size,                 // 0 -> size_grow()
}

Code_Undo_Edit :: struct {
	byte_offset:   u32,
	old_slab_off:  u32,
	old_len:       u32,
	new_slab_off:  u32,
	new_len:       u32,
	cursor_before: u32,
	mark_before:   u32,
	cursor_after:  u32,
	mark_after:    u32,
}

Kit_Code_Editor_State :: struct {
	allocator:      mem.Allocator,
	buf:            Text_Buffer,
	undo:           Undo_Tree(Code_Undo_Edit),
	undo_slab:      []u8,
	undo_slab_head: u32,

	cursor_byte:    int, // Active caret byte offset in `buf`
	mark_byte:      int, // Selection anchor byte offset (== cursor_byte when no selection)
	preferred_x_px: f32, // Sticky horizontal pixel column for Up/Down/PageUp/PageDown
	has_pref_x:     bool,

	font_size_px:   f32, // Independent per-editor zoom (Ctrl+Wheel)
	scroll_id:      UI_Id,
	scroll_to_caret: bool,
}

kit_code_editor_init :: proc(
	state:        ^Kit_Code_Editor_State,
	initial_text: string = "",
	allocator     := context.allocator,
) {
	assert(state != nil)
	state^ = {}
	state.allocator    = allocator
	state.font_size_px = CODE_DEFAULT_FONT_SIZE_PX
	state.undo_slab    = make([]u8, CODE_UNDO_SLAB_BYTES, allocator)
	text_buffer_init(&state.buf, initial_text, allocator)
	undo_tree_init(&state.undo, UNDO_TREE_CAPACITY_DEFAULT, allocator)
}

kit_code_editor_shutdown :: proc(state: ^Kit_Code_Editor_State) {
	assert(state != nil)
	text_buffer_shutdown(&state.buf)
	undo_tree_shutdown(&state.undo, state.allocator)
	if state.undo_slab != nil do delete(state.undo_slab, state.allocator)
	state^ = {}
}

kit_code_editor_set_text :: proc(state: ^Kit_Code_Editor_State, text: string) {
	assert(state != nil)
	text_buffer_delete(&state.buf, 0, text_buffer_len(&state.buf))
	text_buffer_insert(&state.buf, 0, text)
	state.cursor_byte     = 0
	state.mark_byte       = 0
	state.has_pref_x      = false
	state.undo_slab_head  = 0
	state.undo.count      = 1
	state.undo.head       = 0
	state.undo.nodes[0]   = {}
	state.scroll_to_caret = true
}

@(private = "file")
code_undo_slab_store :: proc(state: ^Kit_Code_Editor_State, data: string) -> (offset: u32, length: u32) {
	if len(data) == 0 || len(data) > len(state.undo_slab) do return 0, 0
	slab_cap := u32(len(state.undo_slab))
	need     := u32(len(data))
	if state.undo_slab_head + need > slab_cap {
		state.undo_slab_head = 0
	}
	offset = state.undo_slab_head
	copy(state.undo_slab[offset : offset + need], transmute([]u8)data)
	state.undo_slab_head += need
	return offset, need
}

@(private = "file")
code_apply_edit :: proc(
	state:      ^Kit_Code_Editor_State,
	start_byte: int,
	end_byte:   int,
	insert_str: string,
) {
	doc_len := text_buffer_len(&state.buf)
	lo      := clamp(start_byte, 0, doc_len)
	hi      := clamp(end_byte, lo, doc_len)
	del_len := hi - lo
	if del_len == 0 && len(insert_str) == 0 do return

	cursor_before := u32(state.cursor_byte)
	mark_before   := u32(state.mark_byte)

	old_off, old_len: u32
	if del_len > 0 && del_len <= len(state.undo_slab) {
		old_buf := make([]u8, del_len, context.temp_allocator)
		old_str := text_buffer_read_range(&state.buf, lo, hi, old_buf)
		old_off, old_len = code_undo_slab_store(state, old_str)
		text_buffer_delete(&state.buf, lo, hi)
	} else if del_len > 0 {
		text_buffer_delete(&state.buf, lo, hi)
	}

	new_off, new_len: u32
	if len(insert_str) > 0 {
		new_off, new_len = code_undo_slab_store(state, insert_str)
		text_buffer_insert(&state.buf, lo, insert_str)
	}

	state.cursor_byte     = lo + len(insert_str)
	state.mark_byte       = state.cursor_byte
	state.has_pref_x      = false
	state.scroll_to_caret = true

	// Record in branching Undo_Tree when both old & new text fit in the fixed slab.
	if (del_len == 0 || old_len == u32(del_len)) && (len(insert_str) == 0 || new_len == u32(len(insert_str))) {
		_ = undo_tree_push(
			&state.undo,
			Code_Undo_Edit{
				byte_offset   = u32(lo),
				old_slab_off  = old_off,
				old_len       = old_len,
				new_slab_off  = new_off,
				new_len       = new_len,
				cursor_before = cursor_before,
				mark_before   = mark_before,
				cursor_after  = u32(state.cursor_byte),
				mark_after    = u32(state.mark_byte),
			},
			0,
		)
	}
}

@(private = "file")
code_undo_step :: proc(state: ^Kit_Code_Editor_State, is_redo: bool) -> bool {
	node: ^Undo_Node(Code_Undo_Edit)
	step_ok: bool
	if is_redo {
		node, step_ok = undo_tree_step_redo(&state.undo)
	} else {
		node, step_ok = undo_tree_step_undo(&state.undo)
	}
	if !step_ok do return false

	edit := node.payload
	if is_redo {
		if edit.old_len > 0 {
			text_buffer_delete(&state.buf, int(edit.byte_offset), int(edit.byte_offset + edit.old_len))
		}
		if edit.new_len > 0 {
			slice_str := string(state.undo_slab[edit.new_slab_off : edit.new_slab_off + edit.new_len])
			text_buffer_insert(&state.buf, int(edit.byte_offset), slice_str)
		}
		state.cursor_byte = clamp(int(edit.cursor_after), 0, text_buffer_len(&state.buf))
		state.mark_byte   = clamp(int(edit.mark_after), 0, text_buffer_len(&state.buf))
	} else {
		if edit.new_len > 0 {
			text_buffer_delete(&state.buf, int(edit.byte_offset), int(edit.byte_offset + edit.new_len))
		}
		if edit.old_len > 0 {
			slice_str := string(state.undo_slab[edit.old_slab_off : edit.old_slab_off + edit.old_len])
			text_buffer_insert(&state.buf, int(edit.byte_offset), slice_str)
		}
		state.cursor_byte = clamp(int(edit.cursor_before), 0, text_buffer_len(&state.buf))
		state.mark_byte   = clamp(int(edit.mark_before), 0, text_buffer_len(&state.buf))
	}
	state.has_pref_x      = false
	state.scroll_to_caret = true
	return true
}

@(private = "file")
code_token_color :: proc(theme: ^UI_Theme, kind: Kit_Code_Token_Kind) -> Color_Rgba8_Packed {
	luma    := theme.ground_f32.r * 0.299 + theme.ground_f32.g * 0.587 + theme.ground_f32.b * 0.114
	is_dark := luma < 0.5
	switch kind {
	case .Default:      return theme.ink
	case .Keyword:      return theme.lime_line
	case .Type:         return hex_rgba(0x73c2fb) if is_dark else hex_rgba(0x0b5cad)
	case .String:       return hex_rgba(0xe5b567) if is_dark else hex_rgba(0x8a4b08)
	case .Number:       return hex_rgba(0xc695e6) if is_dark else hex_rgba(0x6c2d9c)
	case .Comment:      return theme.dim
	case .Operator:     return theme.ink2
	case .Preprocessor: return hex_rgba(0x64d2a3) if is_dark else hex_rgba(0x12704a)
	case .Error:        return theme.over
	}
	return theme.ink
}

@(private = "file")
code_line_read :: proc(
	buf:      ^Text_Buffer,
	line_idx: int,
	scratch:  []u8,
) -> (line_start: int, line_end: int, text: string) {
	line_start, line_end = text_buffer_line_range(buf, line_idx)
	text = text_buffer_read_range(buf, line_start, line_end, scratch)
	return line_start, line_end, text
}

@(private = "file")
code_caret_x_px :: proc(
	buf:         ^Text_Buffer,
	byte_offset: int,
	font_px:     f32,
	font_id:     Font_Id,
) -> f32 {
	line_idx := text_buffer_line_from_byte(buf, byte_offset)
	scratch: [CODE_LINE_SCRATCH_BYTES]u8
	line_start, _, line_text := code_line_read(buf, line_idx, scratch[:])
	col_bytes := clamp(byte_offset - line_start, 0, len(line_text))
	if col_bytes <= 0 do return 0.0
	return text_measure(font_px, line_text[:col_bytes], font_id).x
}

@(private = "file")
code_move_vertical :: proc(
	state:      ^Kit_Code_Editor_State,
	delta_line: int,
	extend_sel: bool,
	font_px:    f32,
	font_id:    Font_Id,
) {
	if !state.has_pref_x {
		state.preferred_x_px = code_caret_x_px(&state.buf, state.cursor_byte, font_px, font_id)
		state.has_pref_x     = true
	}
	line_count  := text_buffer_line_count(&state.buf)
	cur_line    := text_buffer_line_from_byte(&state.buf, state.cursor_byte)
	target_line := clamp(cur_line + delta_line, 0, max(line_count - 1, 0))

	scratch: [CODE_LINE_SCRATCH_BYTES]u8
	line_start, _, line_text := code_line_read(&state.buf, target_line, scratch[:])
	col_bytes := ui_text_byte_for_x(font_px, line_text, state.preferred_x_px, font_id)
	state.cursor_byte = line_start + col_bytes
	if !extend_sel do state.mark_byte = state.cursor_byte
	state.scroll_to_caret = true
}

kit_code_editor :: proc(
	kit:    UI_Kit,
	id_str: string,
	state:  ^Kit_Code_Editor_State,
	desc:   Kit_Code_Desc = {},
	loc     := #caller_location,
) -> (changed: bool) {
	assert(state != nil)
	ui    := kit.ui
	theme := kit.theme
	scale := max(ui.dpi_scale, 0.25)

	font_id       := desc.font_id if desc.font_id != .Sans_400 || desc.tokenize_line == nil else .Mono_400
	if desc.font_id == .Sans_400 && desc.tokenize_line != nil {
		font_id = .Mono_400
	}
	if desc.font_size_px > 0 {
		state.font_size_px = clamp(desc.font_size_px, CODE_MIN_FONT_SIZE_PX, CODE_MAX_FONT_SIZE_PX)
	}
	if state.font_size_px <= 0 do state.font_size_px = CODE_DEFAULT_FONT_SIZE_PX

	font_px        := state.font_size_px * scale
	line_height_px := math.round(font_px * 1.45)
	line_height_lp := line_height_px / scale
	read_only      := .Read_Only in desc.flags
	show_gutter    := .Show_Line_Numbers in desc.flags
	tab_spaces     := desc.tab_spaces if desc.tab_spaces > 0 else CODE_DEFAULT_TAB_SPACES

	line_count := max(text_buffer_line_count(&state.buf), 1)
	gutter_w_lp: f32 = 0.0
	if show_gutter {
		digits := 2
		for count_tmp := line_count; count_tmp >= 100; count_tmp /= 10 {
			digits += 1
		}
		gutter_w_lp = f32(digits) * (state.font_size_px * 0.62) + 20.0
	}
	gutter_w_px  := math.round(gutter_w_lp * scale)
	text_pad_x   := math.round(8.0 * scale)
	content_x0_d := gutter_w_px + text_pad_x

	box_width  := desc.width  if desc.width.kind  != .Fit || desc.width.value  != 0 else size_grow()
	box_height := desc.height if desc.height.kind != .Fit || desc.height.value != 0 else size_grow()

	editor_style := UI_Box_Style{
		fill_color   = theme.well,
		border_color = theme.edge,
		borders_px   = {} if (.Hide_Border in desc.flags) else borders_all(1),
		radii_px     = radii_all(theme.radius_well_px),
	}

	// Register scroll container box for hit-testing, focus, wheel scroll, and scrollbars.
	editor_id := ui_id_from_string(ui, id_str, loc)
	state.scroll_id = editor_id
	signal := ui_interact(ui, editor_id, { .Clickable, .Draggable, .Focusable, .Editable })

	if signal.focused {
		editor_style.border_color = theme.lime_line
		ui_capture_tab_next_frame(ui)
	} else if signal.hovered {
		editor_style.border_color = theme.lit
	}

	// Independent per-editor Ctrl+Wheel zoom when hovered
	if signal.hovered && ui.input.wheel_delta.y != 0 && (ui_primary_modifier() in ui.input.modifiers) {
		state.font_size_px = clamp(
			state.font_size_px + ui.input.wheel_delta.y * 1.0,
			CODE_MIN_FONT_SIZE_PX,
			CODE_MAX_FONT_SIZE_PX,
		)
		ui.input.wheel_delta.y = 0 // Prevent simultaneous scroll
		ui_request_redraw(ui)
	}

	scroll_offset_px, _, view_px, has_scroll := ui_scroll_info(ui, editor_id)
	scroll_x_px := scroll_offset_px.x if has_scroll else 0.0
	scroll_y_px := scroll_offset_px.y if has_scroll else 0.0

	// Mouse click / double-click word / triple-click line / drag selection
	if (signal.pressed || signal.dragging) && signal.rect.width_px > 0 {
		rel_x_px    := ui.input.mouse_pos_px.x - (signal.rect.x_px + content_x0_d) + scroll_x_px
		rel_y_px    := ui.input.mouse_pos_px.y - signal.rect.y_px + scroll_y_px
		target_line := clamp(int(math.floor(rel_y_px / max(line_height_px, 1.0))), 0, line_count - 1)

		scratch: [CODE_LINE_SCRATCH_BYTES]u8
		line_start, line_end, line_text := code_line_read(&state.buf, target_line, scratch[:])
		col_bytes := ui_text_byte_for_x(font_px, line_text, rel_x_px, font_id)
		hit_byte  := line_start + col_bytes

		if signal.pressed {
			if ui.input.click_count >= 3 {
				state.mark_byte   = line_start
				state.cursor_byte = line_end
			} else if ui.input.click_count == 2 {
				word_start, word_end := ui_utf8_word_bounds_at(line_text, col_bytes)
				state.mark_byte   = line_start + word_start
				state.cursor_byte = line_start + word_end
			} else {
				state.cursor_byte = hit_byte
				if .Shift not_in ui.input.modifiers {
					state.mark_byte = hit_byte
				}
			}
			state.has_pref_x = false
			ui_request_redraw(ui)
		} else if signal.dragging && ui.input.click_count <= 1 {
			state.cursor_byte = hit_byte
			state.has_pref_x  = false
			ui_request_redraw(ui)
		}
	}

	// Semantic keyboard actions + typed text (when focused)
	if signal.focused && !ui_has_modal(ui) {
		page_lines := max(int(view_px.y / max(line_height_px, 1.0)) - 1, 1) if (has_scroll && view_px.y > 0) else 15

		for _ in 0 ..< OS_EVENT_CAPACITY {
			action, extend_sel := ui_consume_edit_action(ui, allow_multiline = true)
			if action == .None do break

			scratch: [CODE_LINE_SCRATCH_BYTES]u8
			doc_len := text_buffer_len(&state.buf)

			#partial switch action {
			case .Move_Left:
				if !extend_sel && state.cursor_byte != state.mark_byte {
					state.cursor_byte = min(state.cursor_byte, state.mark_byte)
				} else if state.cursor_byte > 0 {
					cur_line := text_buffer_line_from_byte(&state.buf, state.cursor_byte)
					line_start, _, line_text := code_line_read(&state.buf, cur_line, scratch[:])
					if state.cursor_byte > line_start {
						state.cursor_byte = line_start + ui_utf8_prev_boundary(line_text, state.cursor_byte - line_start)
					} else if cur_line > 0 {
						_, prev_end := text_buffer_line_range(&state.buf, cur_line - 1)
						state.cursor_byte = prev_end
					}
				}
				if !extend_sel do state.mark_byte = state.cursor_byte
				state.has_pref_x      = false
				state.scroll_to_caret = true

			case .Move_Right:
				if !extend_sel && state.cursor_byte != state.mark_byte {
					state.cursor_byte = max(state.cursor_byte, state.mark_byte)
				} else if state.cursor_byte < doc_len {
					cur_line := text_buffer_line_from_byte(&state.buf, state.cursor_byte)
					line_start, line_end, line_text := code_line_read(&state.buf, cur_line, scratch[:])
					if state.cursor_byte < line_end {
						state.cursor_byte = line_start + ui_utf8_next_boundary(line_text, state.cursor_byte - line_start)
					} else if cur_line + 1 < line_count {
						next_start, _ := text_buffer_line_range(&state.buf, cur_line + 1)
						state.cursor_byte = next_start
					}
				}
				if !extend_sel do state.mark_byte = state.cursor_byte
				state.has_pref_x      = false
				state.scroll_to_caret = true

			case .Word_Left:
				cur_line := text_buffer_line_from_byte(&state.buf, state.cursor_byte)
				line_start, _, line_text := code_line_read(&state.buf, cur_line, scratch[:])
				if state.cursor_byte > line_start {
					state.cursor_byte = line_start + ui_utf8_prev_word(line_text, state.cursor_byte - line_start)
				} else if cur_line > 0 {
					_, prev_end := text_buffer_line_range(&state.buf, cur_line - 1)
					state.cursor_byte = prev_end
				}
				if !extend_sel do state.mark_byte = state.cursor_byte
				state.has_pref_x      = false
				state.scroll_to_caret = true

			case .Word_Right:
				cur_line := text_buffer_line_from_byte(&state.buf, state.cursor_byte)
				line_start, line_end, line_text := code_line_read(&state.buf, cur_line, scratch[:])
				if state.cursor_byte < line_end {
					state.cursor_byte = line_start + ui_utf8_next_word(line_text, state.cursor_byte - line_start)
				} else if cur_line + 1 < line_count {
					next_start, _ := text_buffer_line_range(&state.buf, cur_line + 1)
					state.cursor_byte = next_start
				}
				if !extend_sel do state.mark_byte = state.cursor_byte
				state.has_pref_x      = false
				state.scroll_to_caret = true

			case .Move_Up:    code_move_vertical(state, -1, extend_sel, font_px, font_id)
			case .Move_Down:  code_move_vertical(state, +1, extend_sel, font_px, font_id)
			case .Page_Up:    code_move_vertical(state, -page_lines, extend_sel, font_px, font_id)
			case .Page_Down:  code_move_vertical(state, +page_lines, extend_sel, font_px, font_id)

			case .Line_Home:
				cur_line := text_buffer_line_from_byte(&state.buf, state.cursor_byte)
				line_start, _ := text_buffer_line_range(&state.buf, cur_line)
				state.cursor_byte = line_start
				if !extend_sel do state.mark_byte = state.cursor_byte
				state.has_pref_x      = false
				state.scroll_to_caret = true

			case .Line_End:
				cur_line := text_buffer_line_from_byte(&state.buf, state.cursor_byte)
				_, line_end := text_buffer_line_range(&state.buf, cur_line)
				state.cursor_byte = line_end
				if !extend_sel do state.mark_byte = state.cursor_byte
				state.has_pref_x      = false
				state.scroll_to_caret = true

			case .Doc_Home:
				state.cursor_byte = 0
				if !extend_sel do state.mark_byte = 0
				state.has_pref_x      = false
				state.scroll_to_caret = true

			case .Doc_End:
				state.cursor_byte = doc_len
				if !extend_sel do state.mark_byte = doc_len
				state.has_pref_x      = false
				state.scroll_to_caret = true

			case .Select_All:
				state.mark_byte   = 0
				state.cursor_byte = doc_len

			case .Copy:
				if state.cursor_byte != state.mark_byte {
					sel_lo  := min(state.cursor_byte, state.mark_byte)
					sel_hi  := max(state.cursor_byte, state.mark_byte)
					sel_buf := make([]u8, sel_hi - sel_lo, context.temp_allocator)
					_ = ui_clipboard_set(ui, text_buffer_read_range(&state.buf, sel_lo, sel_hi, sel_buf))
				}

			case .Cut:
				if !read_only && state.cursor_byte != state.mark_byte {
					sel_lo  := min(state.cursor_byte, state.mark_byte)
					sel_hi  := max(state.cursor_byte, state.mark_byte)
					sel_buf := make([]u8, sel_hi - sel_lo, context.temp_allocator)
					_ = ui_clipboard_set(ui, text_buffer_read_range(&state.buf, sel_lo, sel_hi, sel_buf))
					code_apply_edit(state, sel_lo, sel_hi, "")
					changed = true
				}

			case .Paste:
				if !read_only {
					if clip, clip_ok := ui_clipboard_get(ui, context.temp_allocator); clip_ok && len(clip) > 0 {
						sel_lo := min(state.cursor_byte, state.mark_byte)
						sel_hi := max(state.cursor_byte, state.mark_byte)
						code_apply_edit(state, sel_lo, sel_hi, clip)
						changed = true
					}
				}

			case .Undo:
				if !read_only && code_undo_step(state, false) {
					changed = true
				}

			case .Redo:
				if !read_only && code_undo_step(state, true) {
					changed = true
				}

			case .Delete_Prev, .Delete_Word_Prev:
				if !read_only {
					if state.cursor_byte != state.mark_byte {
						code_apply_edit(state, min(state.cursor_byte, state.mark_byte), max(state.cursor_byte, state.mark_byte), "")
						changed = true
					} else if state.cursor_byte > 0 {
						cur_line := text_buffer_line_from_byte(&state.buf, state.cursor_byte)
						line_start, _, line_text := code_line_read(&state.buf, cur_line, scratch[:])
						del_start := state.cursor_byte - 1
						if state.cursor_byte > line_start {
							rel := state.cursor_byte - line_start
							del_start = line_start + (ui_utf8_prev_word(line_text, rel) if action == .Delete_Word_Prev else ui_utf8_prev_boundary(line_text, rel))
						} else if cur_line > 0 {
							_, prev_end := text_buffer_line_range(&state.buf, cur_line - 1)
							del_start = prev_end
						}
						code_apply_edit(state, del_start, state.cursor_byte, "")
						changed = true
					}
				}

			case .Delete_Next, .Delete_Word_Next:
				if !read_only {
					if state.cursor_byte != state.mark_byte {
						code_apply_edit(state, min(state.cursor_byte, state.mark_byte), max(state.cursor_byte, state.mark_byte), "")
						changed = true
					} else if state.cursor_byte < doc_len {
						cur_line := text_buffer_line_from_byte(&state.buf, state.cursor_byte)
						line_start, line_end, line_text := code_line_read(&state.buf, cur_line, scratch[:])
						del_end := state.cursor_byte + 1
						if state.cursor_byte < line_end {
							rel := state.cursor_byte - line_start
							del_end = line_start + (ui_utf8_next_word(line_text, rel) if action == .Delete_Word_Next else ui_utf8_next_boundary(line_text, rel))
						} else if cur_line + 1 < line_count {
							next_start, _ := text_buffer_line_range(&state.buf, cur_line + 1)
							del_end = next_start
						}
						code_apply_edit(state, state.cursor_byte, del_end, "")
						changed = true
					}
				}

			case .Confirm:
				if !read_only {
					// Preserve current line's leading indentation on Enter.
					sel_lo   := min(state.cursor_byte, state.mark_byte)
					sel_hi   := max(state.cursor_byte, state.mark_byte)
					cur_line := text_buffer_line_from_byte(&state.buf, sel_lo)
					line_start, _, line_text := code_line_read(&state.buf, cur_line, scratch[:])
					indent_len := 0
					max_indent := min(sel_lo - line_start, len(line_text))
					for indent_len < max_indent && (line_text[indent_len] == ' ' || line_text[indent_len] == '\t') {
						indent_len += 1
					}
					nl_buf: [128]u8
					nl_buf[0] = '\n'
					copy_indent := min(indent_len, len(nl_buf) - 1)
					if copy_indent > 0 {
						copy(nl_buf[1 : 1 + copy_indent], transmute([]u8)line_text[:copy_indent])
					}
					code_apply_edit(state, sel_lo, sel_hi, string(nl_buf[:1 + copy_indent]))
					changed = true
				}

			case .Indent:
				if !read_only {
					sel_lo := min(state.cursor_byte, state.mark_byte)
					sel_hi := max(state.cursor_byte, state.mark_byte)
					spaces := "        "
					indent_str := "\t" if (.Use_Tabs in desc.flags) else spaces[:clamp(tab_spaces, 1, len(spaces))]
					code_apply_edit(state, sel_lo, sel_hi, indent_str)
					changed = true
				}

			case .Unindent:
				if !read_only {
					cur_line := text_buffer_line_from_byte(&state.buf, state.cursor_byte)
					line_start, _, line_text := code_line_read(&state.buf, cur_line, scratch[:])
					remove_len := 0
					if len(line_text) > 0 && line_text[0] == '\t' {
						remove_len = 1
					} else {
						for remove_len < min(tab_spaces, len(line_text)) && line_text[remove_len] == ' ' {
							remove_len += 1
						}
					}
					if remove_len > 0 {
						code_apply_edit(state, line_start, line_start + remove_len, "")
						changed = true
					}
				}

			case .Cancel:
				if state.cursor_byte != state.mark_byte {
					state.mark_byte = state.cursor_byte
				} else {
					ui.focus_id = UI_ID_NIL
				}
			}
			ui_request_redraw(ui)
		}

		// Typed characters (`WM_CHAR`)
		if !read_only {
			for _ in 0 ..< OS_EVENT_CAPACITY {
				ch, char_ok := input_consume_text_char(ui.events, ui.window)
				if !char_ok do break
				if ch < 32 do continue // Control chars already handled as UI_Edit_Action
				enc_buf, enc_len := utf8.encode_rune(ch)
				sel_lo := min(state.cursor_byte, state.mark_byte)
				sel_hi := max(state.cursor_byte, state.mark_byte)
				code_apply_edit(state, sel_lo, sel_hi, string(enc_buf[:enc_len]))
				changed = true
				ui_request_redraw(ui)
			}
		}
	}

	// Recompute line count & auto-scroll caret into view after edits/navigation.
	line_count = max(text_buffer_line_count(&state.buf), 1)
	if state.scroll_to_caret && has_scroll && view_px.y > 0 {
		caret_line := text_buffer_line_from_byte(&state.buf, state.cursor_byte)
		caret_y0   := f32(caret_line) * line_height_px
		caret_y1   := caret_y0 + line_height_px
		if caret_y0 < scroll_y_px {
			scroll_y_px = caret_y0
			ui_scroll_set_y(ui, editor_id, scroll_y_px)
		} else if caret_y1 > scroll_y_px + view_px.y {
			scroll_y_px = caret_y1 - view_px.y
			ui_scroll_set_y(ui, editor_id, scroll_y_px)
		}

		caret_x := code_caret_x_px(&state.buf, state.cursor_byte, font_px, font_id)
		text_view_w := max(view_px.x - content_x0_d - 16.0 * scale, 1.0)
		if caret_x < scroll_x_px {
			scroll_x_px = max(caret_x - 24.0 * scale, 0)
			ui_scroll_set_x(ui, editor_id, scroll_x_px)
		} else if caret_x > scroll_x_px + text_view_w {
			scroll_x_px = caret_x - text_view_w
			ui_scroll_set_x(ui, editor_id, scroll_x_px)
		}
		state.scroll_to_caret = false
	}

	// Push scrollable container box + virtualized content sizer + Tier-2 custom_draw callback
	// so the editor renders in exact Z-order (after dock/card/well backgrounds, before popups)
	// using current-frame solved `box.rect` & `box.clip_px` (0-frame resize lag).
	total_content_h_lp := f32(line_count) * line_height_lp + 24.0
	if ui_push_container(
		ui,
		.Col,
		{
			id     = id_str,
			width  = box_width,
			height = box_height,
			flags  = { .Scroll_X, .Scroll_Y, .Clip_Children },
			style  = editor_style,
		},
		loc,
	) {
		editor_box := &ui.boxes[ui.parent_stack[ui.parent_depth - 1]]
		draw_ctx := new(Code_Draw_Ctx, context.temp_allocator)
		draw_ctx^ = Code_Draw_Ctx{
			state          = state,
			theme          = theme,
			desc           = desc,
			editor_id      = editor_id,
			font_id        = font_id,
			font_px        = font_px,
			line_height_px = line_height_px,
			line_height_lp = line_height_lp,
			gutter_w_px    = gutter_w_px,
			content_x0_d   = content_x0_d,
			scroll_x_px    = scroll_x_px,
			scroll_y_px    = scroll_y_px,
			line_count     = line_count,
			focused        = signal.focused,
		}
		editor_box.custom_draw      = code_editor_draw_callback
		editor_box.custom_draw_data = draw_ctx

		// Virtual sizer box sets total scrollable document dimensions (O(1)).
		_ = ui_push_box(ui, UI_Box{
			id   = ui_id_from_string(ui, "__code_sizer"),
			size = { size_px(max(gutter_w_lp + 960.0, 400.0)), size_px(total_content_h_lp) },
		})

		kit_scrollbar_overlay(kit, editor_id, { .Scroll_X, .Scroll_Y })
		ui_pop_parent(ui)
	}

	return changed
}

@(private = "file")
Code_Draw_Ctx :: struct {
	state:          ^Kit_Code_Editor_State,
	theme:          ^UI_Theme,
	desc:           Kit_Code_Desc,
	editor_id:      UI_Id,
	font_id:        Font_Id,
	font_px:        f32,
	line_height_px: f32,
	line_height_lp: f32,
	gutter_w_px:    f32,
	content_x0_d:   f32,
	scroll_x_px:    f32,
	scroll_y_px:    f32,
	line_count:     int,
	focused:        bool,
}

@(private = "file")
code_editor_draw_callback :: proc(ui: ^UI_State, box: ^UI_Box, user_data: rawptr) {
	ctx := cast(^Code_Draw_Ctx)user_data
	if ctx == nil || ctx.state == nil || ctx.theme == nil do return

	state       := ctx.state
	theme       := ctx.theme
	desc        := ctx.desc
	scale       := max(ui.dpi_scale, 0.25)
	show_gutter := .Show_Line_Numbers in desc.flags

	ed_rect := box.rect
	ed_clip := [4]f32{
		max(box.clip_px.x, ed_rect.x_px),
		max(box.clip_px.y, ed_rect.y_px),
		min(box.clip_px.z, ed_rect.x_px + ed_rect.width_px),
		min(box.clip_px.w, ed_rect.y_px + ed_rect.height_px),
	}
	if ed_clip.z <= ed_clip.x || ed_clip.w <= ed_clip.y do return

	text_clip := [4]f32{
		max(ed_clip.x, ed_rect.x_px + ctx.gutter_w_px),
		ed_clip.y,
		ed_clip.z,
		ed_clip.w,
	}

	// Gutter background strip
	if show_gutter {
		push_primitive(Primitive_Instance{
			pos_px       = { ed_rect.x_px, ed_rect.y_px },
			size_px      = { ctx.gutter_w_px, ed_rect.height_px },
			borders_px   = { 0, 1, 0, 0 },
			clip_px      = ed_clip,
			fill_color   = theme.face1,
			border_color = theme.hair,
			kind_flags   = PRIM_KIND_RECT,
		})
	}

	visible_range := kit_list_range(ui, ctx.editor_id, ctx.line_count, ctx.line_height_lp, overscan_rows = 2)
	caret_line    := text_buffer_line_from_byte(&state.buf, state.cursor_byte)
	sel_lo        := min(state.cursor_byte, state.mark_byte)
	sel_hi        := max(state.cursor_byte, state.mark_byte)
	has_selection := sel_hi > sel_lo

	line_scratch: [CODE_LINE_SCRATCH_BYTES]u8
	spans:        [CODE_LINE_SPANS_MAX]Kit_Code_Span

	for line_idx in visible_range.first_row ..< visible_range.last_row {
		row_y_px := math.round(ed_rect.y_px + f32(line_idx) * ctx.line_height_px - ctx.scroll_y_px)
		line_start, line_end, line_text := code_line_read(&state.buf, line_idx, line_scratch[:])

		// Active line highlight band
		if .Highlight_Current_Line in desc.flags && line_idx == caret_line {
			push_primitive(Primitive_Instance{
				pos_px     = { ed_rect.x_px + ctx.gutter_w_px, row_y_px },
				size_px    = { max(ed_rect.width_px - ctx.gutter_w_px, 0), ctx.line_height_px },
				clip_px    = text_clip,
				fill_color = color_with_alpha(theme.face2, 110),
				kind_flags = PRIM_KIND_RECT,
			})
		}

		// Gutter line number
		if show_gutter {
			num_str := fmt.tprintf("%d", line_idx + 1)
			num_sz  := text_measure(ctx.font_px * 0.9, num_str, .Mono_400)
			num_x   := ed_rect.x_px + ctx.gutter_w_px - num_sz.x - 8.0 * scale
			num_y   := row_y_px + (ctx.line_height_px - num_sz.y) * 0.5
			num_col := theme.ink if line_idx == caret_line else theme.dim
			draw_text({ num_x, num_y }, ctx.font_px * 0.9, num_col, num_str, ed_clip, .Mono_400)
		}

		text_x0_px := ed_rect.x_px + ctx.content_x0_d - ctx.scroll_x_px
		text_y_px  := row_y_px + (ctx.line_height_px - ctx.font_px) * 0.42

		// Selection highlight quad for this line
		if has_selection && sel_lo <= line_end && sel_hi >= line_start {
			s0_rel := clamp(sel_lo - line_start, 0, len(line_text))
			s1_rel := clamp(sel_hi - line_start, 0, len(line_text))
			x0 := text_measure(ctx.font_px, line_text[:s0_rel], ctx.font_id).x if s0_rel > 0 else 0.0
			x1 := text_measure(ctx.font_px, line_text[:s1_rel], ctx.font_id).x if s1_rel > 0 else 0.0
			if sel_hi > line_end do x1 += ctx.font_px * 0.55 // Highlight newline extension
			if x1 > x0 {
				push_primitive(Primitive_Instance{
					pos_px     = { text_x0_px + x0, row_y_px },
					size_px    = { x1 - x0, ctx.line_height_px },
					clip_px    = text_clip,
					fill_color = color_with_alpha(theme.lime, 75),
					kind_flags = PRIM_KIND_RECT,
				})
			}
		}

		// Line text (pluggable tokenizer spans or single plain draw)
		if len(line_text) > 0 {
			if desc.tokenize_line != nil {
				span_count := clamp(desc.tokenize_line(desc.tokenize_data, line_idx, line_text, spans[:]), 0, CODE_LINE_SPANS_MAX)
				cursor_b := 0
				pen_x_px := text_x0_px
				for span_idx in 0 ..< span_count {
					sp       := spans[span_idx]
					sp_start := clamp(int(sp.start_byte), cursor_b, len(line_text))
					sp_end   := clamp(int(sp.end_byte), sp_start, len(line_text))
					if sp_start > cursor_b {
						gap_str := line_text[cursor_b:sp_start]
						draw_text({ pen_x_px, text_y_px }, ctx.font_px, theme.ink, gap_str, text_clip, ctx.font_id)
						pen_x_px += text_measure(ctx.font_px, gap_str, ctx.font_id).x
					}
					if sp_end > sp_start {
						tok_str := line_text[sp_start:sp_end]
						draw_text({ pen_x_px, text_y_px }, ctx.font_px, code_token_color(theme, sp.kind), tok_str, text_clip, ctx.font_id)
						pen_x_px += text_measure(ctx.font_px, tok_str, ctx.font_id).x
					}
					cursor_b = sp_end
				}
				if cursor_b < len(line_text) {
					tail_str := line_text[cursor_b:]
					draw_text({ pen_x_px, text_y_px }, ctx.font_px, theme.ink, tail_str, text_clip, ctx.font_id)
				}
			} else {
				draw_text({ text_x0_px, text_y_px }, ctx.font_px, theme.ink, line_text, text_clip, ctx.font_id)
			}
		}

		// Caret bar when focused
		if ctx.focused && line_idx == caret_line {
			col_rel := clamp(state.cursor_byte - line_start, 0, len(line_text))
			caret_x := text_measure(ctx.font_px, line_text[:col_rel], ctx.font_id).x if col_rel > 0 else 0.0
			push_primitive(Primitive_Instance{
				pos_px     = { math.round(text_x0_px + caret_x), row_y_px + 2.0 * scale },
				size_px    = { max(2.0 * scale, 1.5), max(ctx.line_height_px - 4.0 * scale, 4.0) },
				clip_px    = text_clip,
				fill_color = theme.lime_line,
				kind_flags = PRIM_KIND_RECT,
			})
		}
	}
}

@(test)
test_code_editor_edits_and_undo_branching :: proc(testing_ctx: ^testing.T) {
	editor_state: Kit_Code_Editor_State
	kit_code_editor_init(&editor_state, "line1\nline2")
	defer kit_code_editor_shutdown(&editor_state)

	scratch: [128]u8
	code_apply_edit(&editor_state, 5, 5, "_A")
	testing.expect_value(
		testing_ctx,
		text_buffer_read_range(&editor_state.buf, 0, text_buffer_len(&editor_state.buf), scratch[:]),
		"line1_A\nline2",
	)

	// Undo back to original, then branch with "_B", then undo & redo
	testing.expect(testing_ctx, code_undo_step(&editor_state, false))
	testing.expect_value(
		testing_ctx,
		text_buffer_read_range(&editor_state.buf, 0, text_buffer_len(&editor_state.buf), scratch[:]),
		"line1\nline2",
	)

	code_apply_edit(&editor_state, 5, 5, "_B")
	testing.expect_value(
		testing_ctx,
		text_buffer_read_range(&editor_state.buf, 0, text_buffer_len(&editor_state.buf), scratch[:]),
		"line1_B\nline2",
	)

	testing.expect(testing_ctx, code_undo_step(&editor_state, false))
	testing.expect(testing_ctx, code_undo_step(&editor_state, true))
	testing.expect_value(
		testing_ctx,
		text_buffer_read_range(&editor_state.buf, 0, text_buffer_len(&editor_state.buf), scratch[:]),
		"line1_B\nline2",
	)
}
