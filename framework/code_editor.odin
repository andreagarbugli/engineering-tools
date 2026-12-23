package framework

import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"
import "base"
import "font"
import "ui"

// =================================================================================================
// Code Editor & Multi-Line Text Area (draws only the lines in view)
// =================================================================================================

CODE_LINE_SPANS_MAX       :: 256
CODE_UNDO_SLAB_BYTES      :: 256 * 1024 // Ring of deleted and inserted text
CODE_UNDO_COALESCE_MS     :: f64(500.0)
CODE_DEFAULT_FONT_SIZE_LP :: f32(12.5)
CODE_MIN_FONT_SIZE_LP     :: f32(8.0)
CODE_MAX_FONT_SIZE_LP     :: f32(32.0)
CODE_DEFAULT_TAB_SPACES   :: 4
CODE_TAB_SPACES_MAX       :: 8
CODE_DRAG_SCROLL_PER_S    :: f32(12.0) // px per second, for each px the mouse is outside
CODE_FIND_TEXT_BYTES      :: 128
CODE_FIND_BAR_W_LP        :: f32(300.0)
CODE_FIND_BAR_H_LP        :: f32(34.0)
CODE_FIND_LINE_HITS_MAX   :: 64        // Per line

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
	start_byte: u32, // Within the line
	end_byte:   u32,
	kind:       Kit_Code_Token_Kind,
}

// Fills `out_spans` for one line, without overlaps. nil in Kit_Code_Desc = plain text area.
Kit_Code_Tokenizer_Proc :: #type proc(
	user_data: rawptr,
	line_idx:  int,
	line_text: string,
	out_spans: []Kit_Code_Span,
) -> (span_count: int)

Kit_Code_Flag :: enum u8 {
	Read_Only,
	Use_Tabs,
	Frameless, // The pane around the editor is its frame
}
Kit_Code_Flags :: bit_set[Kit_Code_Flag; u8]

// What the user may change. kit_inspect_struct turns it into a settings panel.
Kit_Code_Options :: struct {
	font_size_lp: f32  `ui:"Font size,px,min=8,max=32,step=0.5"`, // Also Ctrl+Wheel
	tab_spaces:   int  `ui:"Tab width,,min=1,max=8,step=1"`,
	line_numbers: bool `ui:"Line numbers"`,
	current_line: bool `ui:"Highlight current line"`,
}

Kit_Code_Desc :: struct {
	flags:         Kit_Code_Flags,
	font_id:       font.Id,                 // Default .Mono_400
	tokenize_line: Kit_Code_Tokenizer_Proc, // nil = plain text
	tokenize_data: rawptr,
	line_comment:  string,                  // "--" or "//": enables Ctrl+/
	width:         ui.Size,                 // 0 -> ui.size_grow()
	height:        ui.Size,                 // 0 -> ui.size_grow()
}

Code_Undo_Edit :: struct {
	byte_offset:   u32,
	old_slab_off:  u32,
	old_len:       u32,
	old_epoch:     u32,
	new_slab_off:  u32,
	new_len:       u32,
	new_epoch:     u32,
	cursor_before: u32,
	mark_before:   u32,
	cursor_after:  u32,
	mark_after:    u32,
}

Kit_Code_Editor_State :: struct {
	allocator:         mem.Allocator,
	buf:               base.Text_Buffer,
	undo:              base.Undo_Tree(Code_Undo_Edit),
	undo_slab:         []u8,
	undo_slab_head:    u32,
	undo_slab_epoch:   u32, // Tells undo text that has been overwritten
	clock_start:       time.Tick,

	cursor_byte:       int,
	mark_byte:         int, // Other end of the selection
	preferred_x_px:    f32, // Column kept by Up and Down
	has_pref_x:        bool,

	options:           Kit_Code_Options,
	max_line_width_lp: f32, // Widest line seen
	max_line_font_lp:  f32, // Font size it was measured with
	scroll_id:         base.Id,
	scroll_to_caret:   bool,

	find_open:         bool,
	find_focus:        bool, // Focus the find field once it is laid out
	find_text:         base.Text_Buf(CODE_FIND_TEXT_BYTES),
	find_count:        int,  // Recounted when text or query change
	find_count_rev:    u64,
}

kit_code_editor_init :: proc(
	state:        ^Kit_Code_Editor_State,
	initial_text: string = "",
	allocator     := context.allocator,
) {
	assert(state != nil)
	state^ = {}
	state.allocator       = allocator
	state.options         = { font_size_lp = CODE_DEFAULT_FONT_SIZE_LP, tab_spaces = CODE_DEFAULT_TAB_SPACES, current_line = true }
	state.undo_slab       = make([]u8, CODE_UNDO_SLAB_BYTES, allocator)
	state.undo_slab_epoch = 1
	state.clock_start     = time.tick_now()
	base.text_buffer_init(&state.buf, initial_text, allocator)
	base.undo_tree_init(&state.undo, base.UNDO_TREE_CAPACITY_DEFAULT, allocator)
}

kit_code_editor_shutdown :: proc(state: ^Kit_Code_Editor_State) {
	assert(state != nil)
	base.text_buffer_shutdown(&state.buf)
	base.undo_tree_shutdown(&state.undo, state.allocator)
	if state.undo_slab != nil do delete(state.undo_slab, state.allocator)
	state^ = {}
}

kit_code_editor_set_text :: proc(state: ^Kit_Code_Editor_State, text: string) {
	assert(state != nil)
	base.text_buffer_delete(&state.buf, 0, base.text_buffer_len(&state.buf))
	base.text_buffer_insert(&state.buf, 0, text)
	state.cursor_byte       = 0
	state.mark_byte         = 0
	state.has_pref_x        = false
	state.max_line_width_lp = 0
	state.scroll_to_caret   = true
	code_undo_clear(state)
}

@(private = "file")
code_now_ms :: proc(state: ^Kit_Code_Editor_State) -> f64 {
	return time.duration_milliseconds(time.tick_diff(state.clock_start, time.tick_now()))
}

// In one piece, so the two halves of an edit never overwrite each other.
@(private = "file")
code_undo_slab_reserve :: proc(state: ^Kit_Code_Editor_State, total_bytes: int) -> bool {
	if total_bytes > len(state.undo_slab) do return false
	if int(state.undo_slab_head) + total_bytes > len(state.undo_slab) {
		state.undo_slab_head   = 0
		state.undo_slab_epoch += 1
	}
	return true
}

@(private = "file")
code_undo_slab_store :: proc(
	state: ^Kit_Code_Editor_State,
	data:  string,
) -> (offset: u32, length: u32, epoch: u32) {
	offset = state.undo_slab_head
	length = u32(len(data))
	copy(state.undo_slab[offset : offset + length], data)
	state.undo_slab_head += length
	return offset, length, state.undo_slab_epoch
}

@(private = "file")
code_undo_clear :: proc(state: ^Kit_Code_Editor_State) {
	state.undo_slab_head   = 0
	state.undo_slab_epoch += 1
	base.undo_tree_clear(&state.undo)
}

@(private = "file")
code_undo_slice_valid :: proc(state: ^Kit_Code_Editor_State, offset, length, epoch: u32) -> bool {
	if length == 0 do return true
	if int(offset + length) > len(state.undo_slab) do return false
	if epoch == state.undo_slab_epoch do return true
	// The previous epoch is intact until the write head reaches `offset`.
	return (epoch + 1 == state.undo_slab_epoch) && (offset >= state.undo_slab_head)
}

@(private = "file")
code_apply_edit :: proc(
	state:      ^Kit_Code_Editor_State,
	start_byte: int,
	end_byte:   int,
	insert_str: string,
	coalesce    := false,
	now_ms:     f64 = 0,
	select_after: Maybe([2]int) = nil, // { mark, cursor }; nil = caret after the text
) {
	doc_len := base.text_buffer_len(&state.buf)
	lo      := clamp(start_byte, 0, doc_len)
	hi      := clamp(end_byte, lo, doc_len)
	del_len := hi - lo
	if del_len == 0 && len(insert_str) == 0 do return

	// Typing at the tip of the history joins the last commit.
	if coalesce && del_len == 0 && len(insert_str) > 0 &&
	   insert_str[0] != '\n' && insert_str[0] != '\r' && insert_str[0] != ' ' && insert_str[0] != '\t' {
		if leaf, is_leaf := base.undo_tree_peek_leaf(&state.undo); is_leaf {
			edit := &leaf.payload
			need := u32(len(insert_str))
			if edit.old_len == 0 &&
			   edit.byte_offset + edit.new_len == u32(lo) &&
			   edit.new_epoch == state.undo_slab_epoch &&
			   edit.new_slab_off + edit.new_len == state.undo_slab_head &&
			   state.undo_slab_head + need <= u32(len(state.undo_slab)) &&
			   (now_ms - leaf.timestamp_ms) <= CODE_UNDO_COALESCE_MS {
				copy(state.undo_slab[state.undo_slab_head : state.undo_slab_head + need], transmute([]u8)insert_str)
				state.undo_slab_head += need
				base.text_buffer_insert(&state.buf, lo, insert_str)
				state.cursor_byte     = lo + len(insert_str)
				state.mark_byte       = state.cursor_byte
				state.has_pref_x      = false
				state.scroll_to_caret = true

				edit.new_len      += need
				edit.cursor_after  = u32(state.cursor_byte)
				edit.mark_after    = u32(state.mark_byte)
				leaf.timestamp_ms  = now_ms
				return
			}
		}
	}

	cursor_before := u32(state.cursor_byte)
	mark_before   := u32(state.mark_byte)

	// Larger than the slab: no undo. Older history goes too, its offsets describe a document that is gone.
	undoable := code_undo_slab_reserve(state, del_len + len(insert_str))
	if !undoable do code_undo_clear(state)

	old_off, old_len, old_epoch: u32
	new_off, new_len, new_epoch: u32
	if undoable {
		old_off, old_len, old_epoch = code_undo_slab_store(state, base.text_buffer_view_range(&state.buf, lo, hi))
		new_off, new_len, new_epoch = code_undo_slab_store(state, insert_str)
	}
	base.text_buffer_delete(&state.buf, lo, hi)
	base.text_buffer_insert(&state.buf, lo, insert_str)

	state.cursor_byte = lo + len(insert_str)
	state.mark_byte   = state.cursor_byte
	if selection, has_selection := select_after.?; has_selection {
		state.mark_byte   = clamp(selection[0], 0, base.text_buffer_len(&state.buf))
		state.cursor_byte = clamp(selection[1], 0, base.text_buffer_len(&state.buf))
	}
	state.has_pref_x      = false
	state.scroll_to_caret = true

	if undoable {
		_ = base.undo_tree_push(
			&state.undo,
			Code_Undo_Edit{
				byte_offset   = u32(lo),
				old_slab_off  = old_off,
				old_len       = old_len,
				old_epoch     = old_epoch,
				new_slab_off  = new_off,
				new_len       = new_len,
				new_epoch     = new_epoch,
				cursor_before = cursor_before,
				mark_before   = mark_before,
				cursor_after  = u32(state.cursor_byte),
				mark_after    = u32(state.mark_byte),
			},
			now_ms,
		)
	}
}

@(private = "file")
code_undo_step :: proc(state: ^Kit_Code_Editor_State, is_redo: bool) -> bool {
	// Check before moving `undo.head`, so overwritten text fails cleanly.
	if is_redo {
		if !base.undo_tree_can_redo(&state.undo) do return false
		target := state.undo.nodes[state.undo.nodes[state.undo.head].child_latest].payload
		if !code_undo_slice_valid(state, target.new_slab_off, target.new_len, target.new_epoch) {
			return false
		}
	} else {
		if !base.undo_tree_can_undo(&state.undo) do return false
		target := state.undo.nodes[state.undo.head].payload
		if !code_undo_slice_valid(state, target.old_slab_off, target.old_len, target.old_epoch) {
			return false
		}
	}

	node: ^base.Undo_Node(Code_Undo_Edit)
	step_ok: bool
	if is_redo {
		node, step_ok = base.undo_tree_step_redo(&state.undo)
	} else {
		node, step_ok = base.undo_tree_step_undo(&state.undo)
	}
	if !step_ok do return false

	edit := node.payload
	if is_redo {
		if edit.old_len > 0 {
			base.text_buffer_delete(&state.buf, int(edit.byte_offset), int(edit.byte_offset + edit.old_len))
		}
		if edit.new_len > 0 {
			slice_str := string(state.undo_slab[edit.new_slab_off : edit.new_slab_off + edit.new_len])
			base.text_buffer_insert(&state.buf, int(edit.byte_offset), slice_str)
		}
		state.cursor_byte = clamp(int(edit.cursor_after), 0, base.text_buffer_len(&state.buf))
		state.mark_byte   = clamp(int(edit.mark_after), 0, base.text_buffer_len(&state.buf))
	} else {
		if edit.new_len > 0 {
			base.text_buffer_delete(&state.buf, int(edit.byte_offset), int(edit.byte_offset + edit.new_len))
		}
		if edit.old_len > 0 {
			slice_str := string(state.undo_slab[edit.old_slab_off : edit.old_slab_off + edit.old_len])
			base.text_buffer_insert(&state.buf, int(edit.byte_offset), slice_str)
		}
		state.cursor_byte = clamp(int(edit.cursor_before), 0, base.text_buffer_len(&state.buf))
		state.mark_byte   = clamp(int(edit.mark_before), 0, base.text_buffer_len(&state.buf))
	}
	state.has_pref_x      = false
	state.scroll_to_caret = true
	return true
}

@(private = "file")
code_token_color :: proc(theme: ^UI_Theme, kind: Kit_Code_Token_Kind) -> base.Color {
	switch kind {
	case .Default:      return theme.ink
	case .Keyword:      return theme.code_keyword
	case .Type:         return theme.code_type
	case .String:       return theme.code_string
	case .Number:       return theme.code_number
	case .Comment:      return theme.dim
	case .Operator:     return theme.ink2
	case .Preprocessor: return theme.code_directive
	case .Error:        return theme.over_text
	}
	return theme.ink
}

@(private = "file")
code_line_read :: proc(buf: ^base.Text_Buffer, line_idx: int) -> (line_start: int, line_end: int, text: string) {
	line_start, line_end = base.text_buffer_line_range(buf, line_idx)
	return line_start, line_end, base.text_buffer_view_range(buf, line_start, line_end)
}

@(private = "file")
code_caret_x_px :: proc(
	ctx:         ^ui.State,
	buf:         ^base.Text_Buffer,
	byte_offset: int,
	font_px:     f32,
	font_id:     font.Id,
) -> f32 {
	line_start, _, line_text := code_line_read(buf, base.text_buffer_line_from_byte(buf, byte_offset))
	return ui.text_x_for_byte(ctx, font_px, line_text, clamp(byte_offset - line_start, 0, len(line_text)), font_id)
}

Code_Line_Op :: enum u8 { Indent, Unindent, Toggle_Comment }

@(private = "file")
code_indent_width :: proc(line_text: string) -> int {
	width := 0
	for width < len(line_text) && (line_text[width] == ' ' || line_text[width] == '\t') do width += 1
	return width
}

// One edit for the whole block, so one Ctrl+Z takes it back.
@(private = "file")
code_edit_lines :: proc(
	state:        ^Kit_Code_Editor_State,
	op:           Code_Line_Op,
	indent_text:  string,
	tab_spaces:   int,
	comment_text: string,
) -> (changed: bool) {
	if op == .Toggle_Comment && len(comment_text) == 0 do return false
	buf    := &state.buf
	sel_lo := min(state.cursor_byte, state.mark_byte)
	sel_hi := max(state.cursor_byte, state.mark_byte)

	first_line := base.text_buffer_line_from_byte(buf, sel_lo)
	last_line  := base.text_buffer_line_from_byte(buf, sel_hi)
	if last_line > first_line {
		last_start, _ := base.text_buffer_line_range(buf, last_line)
		if last_start == sel_hi do last_line -= 1 // Ends at column 0: that line is not part of it
	}

	// Comment, unless every line with text already is.
	commented    := true
	column       := max(int)
	for line_idx in first_line ..= last_line {
		_, _, line_text := code_line_read(buf, line_idx)
		indent := code_indent_width(line_text)
		if indent == len(line_text) do continue
		column = min(column, indent)
		if !strings.has_prefix(line_text[indent:], comment_text) do commented = false
	}
	if op == .Toggle_Comment && column == max(int) do return false

	block_start, _ := base.text_buffer_line_range(buf, first_line)
	_, block_end   := base.text_buffer_line_range(buf, last_line)
	builder        := strings.builder_make(0, block_end - block_start + 256, context.temp_allocator)
	cursor, mark   := state.cursor_byte, state.mark_byte

	for line_idx in first_line ..= last_line {
		line_start, line_end, line_text := code_line_read(buf, line_idx)
		cut_at, cut_len := 0, 0
		add             := ""
		add_space       := false
		switch op {
		case .Indent:
			if len(line_text) > 0 do add = indent_text
		case .Unindent:
			if strings.has_prefix(line_text, "\t") {
				cut_len = 1
			} else {
				for cut_len < min(tab_spaces, len(line_text)) && line_text[cut_len] == ' ' do cut_len += 1
			}
		case .Toggle_Comment:
			indent := code_indent_width(line_text)
			if indent == len(line_text) do break
			if commented {
				cut_at  = indent
				cut_len = len(comment_text)
				if cut_at + cut_len < len(line_text) && line_text[cut_at + cut_len] == ' ' do cut_len += 1
			} else {
				cut_at    = column
				add       = comment_text
				add_space = true
			}
		}

		strings.write_string(&builder, line_text[:cut_at])
		strings.write_string(&builder, add)
		if add_space do strings.write_byte(&builder, ' ')
		strings.write_string(&builder, line_text[cut_at + cut_len:])
		if line_idx < last_line {
			next_start, _ := base.text_buffer_line_range(buf, line_idx + 1)
			strings.write_string(&builder, base.text_buffer_view_range(buf, line_end, next_start))
		}

		// Caret and selection stay on their characters.
		edit_at := line_start + cut_at
		added   := len(add) + (1 if add_space else 0)
		shift :: proc(byte_pos: int, original, edit_at, cut_len, added: int) -> int {
			if original < edit_at do return byte_pos
			return byte_pos - min(original - edit_at, cut_len) + added
		}
		cursor = shift(cursor, state.cursor_byte, edit_at, cut_len, added)
		mark   = shift(mark, state.mark_byte, edit_at, cut_len, added)
	}

	new_text := strings.to_string(builder)
	if new_text == base.text_buffer_view_range(buf, block_start, block_end) do return false
	code_apply_edit(state, block_start, block_end, new_text, select_after = [2]int{ mark, cursor })
	return true
}

// At or after `from`, or ui.INDEX_NONE. A lower-case query matches any case.
@(private = "file")
code_find_index :: proc(text, query: string, from: int) -> int {
	if len(query) == 0 do return ui.INDEX_NONE
	any_case := true
	for byte_idx in 0 ..< len(query) {
		if query[byte_idx] >= 'A' && query[byte_idx] <= 'Z' do any_case = false
	}
	for start := max(from, 0); start + len(query) <= len(text); start += 1 {
		matched := 0
		for matched < len(query) {
			ch := text[start + matched]
			if any_case && ch >= 'A' && ch <= 'Z' do ch += 'a' - 'A'
			if ch != query[matched] do break
			matched += 1
		}
		if matched == len(query) do return start
	}
	return ui.INDEX_NONE
}

// Wraps at the ends of the document.
@(private = "file")
code_find_step :: proc(state: ^Kit_Code_Editor_State, direction: int) -> bool {
	query := base.text_buf_str(&state.find_text)
	text  := base.text_buffer_view_range(&state.buf, 0, base.text_buffer_len(&state.buf))
	lo    := min(state.cursor_byte, state.mark_byte)
	hit   := ui.INDEX_NONE
	if direction >= 0 {
		// 0 keeps a match at the selection (while typing), +1 moves past it.
		hit = code_find_index(text, query, lo + direction)
		if hit < 0 do hit = code_find_index(text, query, 0)
	} else {
		last := ui.INDEX_NONE
		for at := code_find_index(text, query, 0); at >= 0; at = code_find_index(text, query, at + 1) {
			if at < lo do hit = at
			last = at
		}
		if hit < 0 do hit = last
	}
	if hit < 0 do return false
	state.mark_byte       = hit
	state.cursor_byte     = hit + len(query)
	state.has_pref_x      = false
	state.scroll_to_caret = true
	return true
}

@(private = "file")
code_find_recount :: proc(state: ^Kit_Code_Editor_State) {
	query := base.text_buf_str(&state.find_text)
	text  := base.text_buffer_view_range(&state.buf, 0, base.text_buffer_len(&state.buf))
	state.find_count     = 0
	state.find_count_rev = state.buf.revision
	for at := code_find_index(text, query, 0); at >= 0; at = code_find_index(text, query, at + len(query)) {
		state.find_count += 1
	}
}

@(private = "file")
code_move_vertical :: proc(
	ctx:        ^ui.State,
	state:      ^Kit_Code_Editor_State,
	delta_line: int,
	extend_sel: bool,
	font_px:    f32,
	font_id:    font.Id,
) {
	if !state.has_pref_x {
		state.preferred_x_px = code_caret_x_px(ctx, &state.buf, state.cursor_byte, font_px, font_id)
		state.has_pref_x     = true
	}
	line_count  := base.text_buffer_line_count(&state.buf)
	cur_line    := base.text_buffer_line_from_byte(&state.buf, state.cursor_byte)
	target_line := clamp(cur_line + delta_line, 0, max(line_count - 1, 0))

	line_start, _, line_text := code_line_read(&state.buf, target_line)
	col_bytes := ui.text_byte_for_x(ctx, font_px, line_text, state.preferred_x_px, font_id)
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
	ctx   := kit.ui
	theme := kit.theme
	scale := max(ctx.dpi_scale, 0.25)

	font_id       := desc.font_id if desc.font_id != .Sans_400 || desc.tokenize_line == nil else .Mono_400
	if desc.font_id == .Sans_400 && desc.tokenize_line != nil {
		font_id = .Mono_400
	}
	// Clamped here, whoever wrote them.
	options := &state.options
	options.font_size_lp = clamp(options.font_size_lp, CODE_MIN_FONT_SIZE_LP, CODE_MAX_FONT_SIZE_LP)
	options.tab_spaces   = clamp(options.tab_spaces, 1, CODE_TAB_SPACES_MAX)
	if state.max_line_font_lp > 0 do state.max_line_width_lp *= options.font_size_lp / state.max_line_font_lp
	state.max_line_font_lp = options.font_size_lp

	font_px        := options.font_size_lp * scale
	line_height_px := math.round(font_px * 1.45)
	line_height_lp := line_height_px / scale
	read_only      := .Read_Only in desc.flags
	show_gutter    := options.line_numbers

	line_count := max(base.text_buffer_line_count(&state.buf), 1)
	gutter_w_lp: f32 = 0.0
	if show_gutter {
		digits := 2
		for count_tmp := line_count; count_tmp >= 100; count_tmp /= 10 {
			digits += 1
		}
		gutter_w_lp = f32(digits) * (options.font_size_lp * 0.62) + 20.0
	}
	gutter_w_px  := math.round(gutter_w_lp * scale)
	text_pad_x   := math.round(8.0 * scale)
	content_x0_d := gutter_w_px + text_pad_x

	box_width  := desc.width  if desc.width.kind  != .Fit || desc.width.value  != 0 else ui.size_grow()
	box_height := desc.height if desc.height.kind != .Fit || desc.height.value != 0 else ui.size_grow()

	editor_style: ui.Box_Style
	if .Frameless not_in desc.flags {
		editor_style = {
			fill_color   = theme.well,
			border_color = theme.edge,
			borders_px   = base.borders_all(1),
			radii_lp     = base.radii_all(theme.radius_well_lp),
		}
	}

	editor_id := ui.id_from_string(ctx, id_str, loc)
	state.scroll_id = editor_id
	signal := ui.interact(ctx, editor_id, { .Clickable, .Draggable, .Focusable, .Editable })

	if signal.focused {
		editor_style.border_color = theme.lime_line // Shows only with a border
		ui.capture_tab_next_frame(ctx)
	} else if signal.hovered {
		editor_style.border_color = theme.lit
	}

	if signal.hovered && ctx.input.wheel_delta.y != 0 && (ui.primary_modifier() in ctx.input.modifiers) {
		options.font_size_lp = clamp(options.font_size_lp + ctx.input.wheel_delta.y, CODE_MIN_FONT_SIZE_LP, CODE_MAX_FONT_SIZE_LP)
		ctx.input.wheel_delta.y = 0 // No scrolling at the same time
		ui.request_redraw(ctx)
	}

	scroll_offset_px, _, view_px, has_scroll := ui.scroll_info(ctx, editor_id)
	scroll_x_px := scroll_offset_px.x if has_scroll else 0.0
	scroll_y_px := scroll_offset_px.y if has_scroll else 0.0

	menu_action, right_clicked := kit_text_menu(kit, editor_id, state.cursor_byte != state.mark_byte, !read_only)
	menu_moves_caret           := right_clicked && state.cursor_byte == state.mark_byte // Else it is for the selection

	// Click, double click = word, triple click = line, drag
	if (signal.pressed || signal.dragging || menu_moves_caret) && signal.prev_rect.width_px > 0 {
		// Past the edge: keep scrolling and selecting while the button is held.
		edge_y_px  := clamp(ctx.input.mouse_pos_px.y, signal.prev_rect.y_px, signal.prev_rect.y_px + signal.prev_rect.height_px - 1)
		outside_px := ctx.input.mouse_pos_px.y - edge_y_px
		if signal.dragging && outside_px != 0 {
			ui.scroll_set_y(ctx, editor_id, scroll_y_px + outside_px * CODE_DRAG_SCROLL_PER_S * ctx.dt_s)
			ctx.animating = true
		}
		rel_x_px    := ctx.input.mouse_pos_px.x - (signal.prev_rect.x_px + content_x0_d) + scroll_x_px
		rel_y_px    := edge_y_px - signal.prev_rect.y_px + scroll_y_px
		target_line := clamp(int(math.floor(rel_y_px / max(line_height_px, 1.0))), 0, line_count - 1)

		line_start, line_end, line_text := code_line_read(&state.buf, target_line)
		col_bytes := ui.text_byte_for_x(ctx, font_px, line_text, rel_x_px, font_id)
		hit_byte  := line_start + col_bytes

		if menu_moves_caret {
			state.cursor_byte = hit_byte
			state.mark_byte   = hit_byte
			state.has_pref_x  = false
		} else if signal.pressed {
			if ctx.input.click_count >= 3 {
				state.mark_byte   = line_start
				state.cursor_byte = line_end
			} else if ctx.input.click_count == 2 {
				word_start, word_end := ui.utf8_word_bounds_at(line_text, col_bytes)
				state.mark_byte   = line_start + word_start
				state.cursor_byte = line_start + word_end
			} else {
				state.cursor_byte = hit_byte
				if .Shift not_in ctx.input.modifiers {
					state.mark_byte = hit_byte
				}
			}
			state.has_pref_x = false
			ui.request_redraw(ctx)
		} else if signal.dragging && ctx.input.click_count <= 1 {
			state.cursor_byte = hit_byte
			state.has_pref_x  = false
			ui.request_redraw(ctx)
		}
	}

	// In the order they were pressed.
	if (signal.focused && ctx.menu.id != editor_id) || menu_action != .None {
		from_menu  := menu_action
		page_lines := max(int(view_px.y / max(line_height_px, 1.0)) - 1, 1) if (has_scroll && view_px.y > 0) else 15

		for _ in 0 ..< base.EVENT_CAPACITY {
			input := ui.Edit_Input{ action = from_menu }
			if from_menu == .None {
				has_input: bool
				input, has_input = ui.consume_edit_input(ctx, true, ctx.events.head, ctx.events.tail)
				if !has_input do break
			}
			from_menu = .None
			ui.request_redraw(ctx)

			action     := input.action
			extend_sel := input.extend_selection
			doc_len    := base.text_buffer_len(&state.buf)
			line_count  = base.text_buffer_line_count(&state.buf)

			if action == .None {
				if read_only || input.codepoint < 32 || input.codepoint == 127 do continue
				enc_buf, enc_len := utf8.encode_rune(input.codepoint)
				sel_lo := min(state.cursor_byte, state.mark_byte)
				sel_hi := max(state.cursor_byte, state.mark_byte)
				code_apply_edit(state, sel_lo, sel_hi, string(enc_buf[:enc_len]), coalesce = true, now_ms = code_now_ms(state))
				changed = true
				continue
			}

			#partial switch action {
			case .Move_Left:
				if !extend_sel && state.cursor_byte != state.mark_byte {
					state.cursor_byte = min(state.cursor_byte, state.mark_byte)
				} else if state.cursor_byte > 0 {
					cur_line := base.text_buffer_line_from_byte(&state.buf, state.cursor_byte)
					line_start, _, line_text := code_line_read(&state.buf, cur_line)
					if state.cursor_byte > line_start {
						state.cursor_byte = line_start + ui.utf8_prev_boundary(line_text, state.cursor_byte - line_start)
					} else if cur_line > 0 {
						_, prev_end := base.text_buffer_line_range(&state.buf, cur_line - 1)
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
					cur_line := base.text_buffer_line_from_byte(&state.buf, state.cursor_byte)
					line_start, line_end, line_text := code_line_read(&state.buf, cur_line)
					if state.cursor_byte < line_end {
						state.cursor_byte = line_start + ui.utf8_next_boundary(line_text, state.cursor_byte - line_start)
					} else if cur_line + 1 < line_count {
						next_start, _ := base.text_buffer_line_range(&state.buf, cur_line + 1)
						state.cursor_byte = next_start
					}
				}
				if !extend_sel do state.mark_byte = state.cursor_byte
				state.has_pref_x      = false
				state.scroll_to_caret = true

			case .Word_Left:
				cur_line := base.text_buffer_line_from_byte(&state.buf, state.cursor_byte)
				line_start, _, line_text := code_line_read(&state.buf, cur_line)
				if state.cursor_byte > line_start {
					state.cursor_byte = line_start + ui.utf8_prev_word(line_text, state.cursor_byte - line_start)
				} else if cur_line > 0 {
					_, prev_end := base.text_buffer_line_range(&state.buf, cur_line - 1)
					state.cursor_byte = prev_end
				}
				if !extend_sel do state.mark_byte = state.cursor_byte
				state.has_pref_x      = false
				state.scroll_to_caret = true

			case .Word_Right:
				cur_line := base.text_buffer_line_from_byte(&state.buf, state.cursor_byte)
				line_start, line_end, line_text := code_line_read(&state.buf, cur_line)
				if state.cursor_byte < line_end {
					state.cursor_byte = line_start + ui.utf8_next_word(line_text, state.cursor_byte - line_start)
				} else if cur_line + 1 < line_count {
					next_start, _ := base.text_buffer_line_range(&state.buf, cur_line + 1)
					state.cursor_byte = next_start
				}
				if !extend_sel do state.mark_byte = state.cursor_byte
				state.has_pref_x      = false
				state.scroll_to_caret = true

			case .Move_Up:    code_move_vertical(ctx, state, -1, extend_sel, font_px, font_id)
			case .Move_Down:  code_move_vertical(ctx, state, +1, extend_sel, font_px, font_id)
			case .Page_Up:    code_move_vertical(ctx, state, -page_lines, extend_sel, font_px, font_id)
			case .Page_Down:  code_move_vertical(ctx, state, +page_lines, extend_sel, font_px, font_id)

			case .Line_Home:
				cur_line := base.text_buffer_line_from_byte(&state.buf, state.cursor_byte)
				line_start, _ := base.text_buffer_line_range(&state.buf, cur_line)
				state.cursor_byte = line_start
				if !extend_sel do state.mark_byte = state.cursor_byte
				state.has_pref_x      = false
				state.scroll_to_caret = true

			case .Line_End:
				cur_line := base.text_buffer_line_from_byte(&state.buf, state.cursor_byte)
				_, line_end := base.text_buffer_line_range(&state.buf, cur_line)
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

			case .Copy, .Cut:
				// Without a selection: the whole line.
				sel_lo := min(state.cursor_byte, state.mark_byte)
				sel_hi := max(state.cursor_byte, state.mark_byte)
				if sel_lo == sel_hi {
					cur_line := base.text_buffer_line_from_byte(&state.buf, state.cursor_byte)
					sel_lo, sel_hi = base.text_buffer_line_range(&state.buf, cur_line)
					if cur_line + 1 < line_count {
						sel_hi, _ = base.text_buffer_line_range(&state.buf, cur_line + 1)
					}
				}
				if sel_lo < sel_hi && ui.clipboard_set(ctx, base.text_buffer_view_range(&state.buf, sel_lo, sel_hi)) {
					if action == .Cut && !read_only {
						code_apply_edit(state, sel_lo, sel_hi, "")
						changed = true
					}
				}

			case .Paste:
				if !read_only {
					if clip, clip_ok := ui.clipboard_get(ctx, context.temp_allocator); clip_ok && len(clip) > 0 {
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
						cur_line := base.text_buffer_line_from_byte(&state.buf, state.cursor_byte)
						line_start, _, line_text := code_line_read(&state.buf, cur_line)
						del_start := state.cursor_byte - 1
						if state.cursor_byte > line_start {
							rel := state.cursor_byte - line_start
							del_start = line_start + (ui.utf8_prev_word(line_text, rel) if action == .Delete_Word_Prev else ui.utf8_prev_boundary(line_text, rel))
						} else if cur_line > 0 {
							_, prev_end := base.text_buffer_line_range(&state.buf, cur_line - 1)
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
						cur_line := base.text_buffer_line_from_byte(&state.buf, state.cursor_byte)
						line_start, line_end, line_text := code_line_read(&state.buf, cur_line)
						del_end := state.cursor_byte + 1
						if state.cursor_byte < line_end {
							rel := state.cursor_byte - line_start
							del_end = line_start + (ui.utf8_next_word(line_text, rel) if action == .Delete_Word_Next else ui.utf8_next_boundary(line_text, rel))
						} else if cur_line + 1 < line_count {
							next_start, _ := base.text_buffer_line_range(&state.buf, cur_line + 1)
							del_end = next_start
						}
						code_apply_edit(state, state.cursor_byte, del_end, "")
						changed = true
					}
				}

			case .Confirm:
				if !read_only {
					// Enter keeps the indentation.
					sel_lo   := min(state.cursor_byte, state.mark_byte)
					sel_hi   := max(state.cursor_byte, state.mark_byte)
					cur_line := base.text_buffer_line_from_byte(&state.buf, sel_lo)
					line_start, _, line_text := code_line_read(&state.buf, cur_line)
					indent_len := 0
					max_indent := min(sel_lo - line_start, len(line_text))
					for indent_len < max_indent && (line_text[indent_len] == ' ' || line_text[indent_len] == '\t') {
						indent_len += 1
					}
					code_apply_edit(state, sel_lo, sel_hi, strings.concatenate({ "\n", line_text[:indent_len] }, context.temp_allocator))
					changed = true
				}

			case .Indent, .Unindent, .Toggle_Comment:
				if !read_only {
					spaces      := "        "
					indent_text := "\t" if (.Use_Tabs in desc.flags) else spaces[:options.tab_spaces]
					sel_lo      := min(state.cursor_byte, state.mark_byte)
					sel_hi      := max(state.cursor_byte, state.mark_byte)
					many_lines  := base.text_buffer_line_from_byte(&state.buf, sel_lo) != base.text_buffer_line_from_byte(&state.buf, sel_hi)
					if action == .Indent && !many_lines {
						code_apply_edit(state, sel_lo, sel_hi, indent_text)
						changed = true
					} else {
						op := Code_Line_Op.Toggle_Comment
						if action == .Indent   do op = .Indent
						if action == .Unindent do op = .Unindent
						if code_edit_lines(state, op, indent_text, options.tab_spaces, desc.line_comment) do changed = true
					}
				}

			case .Find:
				sel_lo := min(state.cursor_byte, state.mark_byte)
				sel_hi := max(state.cursor_byte, state.mark_byte)
				if sel_hi > sel_lo && sel_hi - sel_lo <= CODE_FIND_TEXT_BYTES {
					selected := base.text_buffer_view_range(&state.buf, sel_lo, sel_hi)
					if !strings.contains_rune(selected, '\n') {
						state.find_text = base.text_buf_make(CODE_FIND_TEXT_BYTES, selected)
					}
				}
				state.find_open  = true
				state.find_focus = true
				code_find_recount(state)

			case .Find_Next: _ = code_find_step(state, +1)
			case .Find_Prev: _ = code_find_step(state, -1)

			case .Cancel:
				if state.find_open {
					state.find_open = false
				} else if state.cursor_byte != state.mark_byte {
					state.mark_byte = state.cursor_byte
				} else {
					ctx.focus_id        = base.ID_NIL
					ctx.focus_anchor_id = editor_id
				}
			}
		}
	}

	line_count         = max(base.text_buffer_line_count(&state.buf), 1)
	total_content_h_lp := f32(line_count) * line_height_lp + 24.0
	if state.scroll_to_caret && has_scroll && view_px.y > 0 {
		caret_x := code_caret_x_px(ctx, &state.buf, state.cursor_byte, font_px, font_id)
		state.max_line_width_lp = max(state.max_line_width_lp, caret_x / scale)
		ui.scroll_set_content(ctx, editor_id, { code_content_width_lp(state, gutter_w_lp), total_content_h_lp } * scale)

		caret_line := base.text_buffer_line_from_byte(&state.buf, state.cursor_byte)
		caret_y0   := f32(caret_line) * line_height_px
		caret_y1   := caret_y0 + line_height_px
		if caret_y0 < scroll_y_px {
			scroll_y_px = caret_y0
			ui.scroll_set_y(ctx, editor_id, scroll_y_px)
		} else if caret_y1 > scroll_y_px + view_px.y {
			scroll_y_px = caret_y1 - view_px.y
			ui.scroll_set_y(ctx, editor_id, scroll_y_px)
		}

		text_view_w := max(view_px.x - content_x0_d - 16.0 * scale, 1.0)
		if caret_x < scroll_x_px {
			scroll_x_px = max(caret_x - 24.0 * scale, 0)
			ui.scroll_set_x(ctx, editor_id, scroll_x_px)
		} else if caret_x > scroll_x_px + text_view_w {
			scroll_x_px = caret_x - text_view_w
			ui.scroll_set_x(ctx, editor_id, scroll_x_px)
		}
		state.scroll_to_caret = false
	}

	// Drawn by custom_draw, so it has this frame's rect and the right place in the Z-order.
	if ui.push_container(
		ctx,
		.Col,
		{
			id     = id_str,
			width  = box_width,
			height = box_height,
			flags  = { .Clickable, .Draggable, .Focusable, .Editable, .Scroll_X, .Scroll_Y, .Clip_Children },
			style  = editor_style,
		},
		loc,
	) {
		editor_box_idx := ctx.parent_stack[ctx.parent_depth - 1]
		editor_draw    := &ctx.box_draws[editor_box_idx]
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
		editor_draw.custom_draw      = code_editor_draw_callback
		editor_draw.custom_draw_data = draw_ctx

		// An empty box with the size of the whole document.
		_ = ui.push_box(ctx, {
			id   = ui.id_from_string(ctx, "__code_sizer"),
			size = { ui.size_lp(code_content_width_lp(state, gutter_w_lp)), ui.size_lp(total_content_h_lp) },
		})

		kit_scrollbar_overlay(kit, editor_id, { .Scroll_X, .Scroll_Y })
		if state.find_open do code_find_bar(kit, state, editor_id)
		ui.pop_parent(ctx)
	}

	return changed
}

@(private = "file")
code_content_width_lp :: proc(state: ^Kit_Code_Editor_State, gutter_w_lp: f32) -> f32 {
	return max(gutter_w_lp + state.max_line_width_lp + 64.0, 240.0)
}

// Find field in the top right corner (Ctrl+F).
@(private = "file")
code_find_bar :: proc(kit: UI_Kit, state: ^Kit_Code_Editor_State, editor_id: base.Id) {
	ctx := kit.ui
	editor_rect, has_rect := ui.last_rect(ctx, editor_id)
	if !has_rect do return

	scale  := ctx.dpi_scale
	margin := 8.0 * scale
	bar_w  := min(CODE_FIND_BAR_W_LP * scale, max(editor_rect.width_px - margin * 3, 0))
	bar    := base.Rect{
		x_px      = editor_rect.x_px + editor_rect.width_px - bar_w - margin * 2,
		y_px      = editor_rect.y_px + margin,
		width_px  = bar_w,
		height_px = CODE_FIND_BAR_H_LP * scale,
	}
	style := style_popover(kit.theme)
	step  := 0
	close := false

	if ui.push_container(ctx, .Row, {
		id          = "find_bar",
		pad_lp      = { 6, 5 },
		gap_lp      = 4,
		cross_align = .Center,
		flags       = { .Clickable, .Clip_Children }, // Clickable: the text below must not get its clicks
		style       = style,
	}, floating_rect = bar) {
		field_id := ui.id_from_string(ctx, "find_text")
		if state.find_focus {
			if _, laid_out := ui.last_rect(ctx, field_id); laid_out {
				ctx.focus_id          = field_id
				ctx.focus_by_keyboard = true
				state.find_focus      = false
			}
			ui.request_redraw(ctx)
		}
		if ctx.focus_id == field_id && ui.keyboard_allowed(ctx) {
			if base.input_consume_key_press(ctx.events, .Enter, {}, true)          do step = +1
			if base.input_consume_key_press(ctx.events, .Enter, { .Shift }, true) do step = -1
			if base.input_consume_key_press(ctx.events, .Escape)                   do close = true
		}
		if kit_text_field(kit, "find_text", &state.find_text, "Find") {
			code_find_recount(state)
			_ = code_find_step(state, 0)
		}
		if state.find_count_rev != state.buf.revision do code_find_recount(state)
		kit_mono_f(kit, "%d", state.find_count, tone = .Dim if state.find_count > 0 else .Accent, size_lp = 11)
		if kit_icon_button(kit, "find_prev", .Chevron_Up, { variant = .Ghost, size = .Sm, tooltip = "Previous match (Ctrl+Shift+G)" }).clicked   do step = -1
		if kit_icon_button(kit, "find_next", .Chevron_Down, { variant = .Ghost, size = .Sm, tooltip = "Next match (Ctrl+G)" }).clicked do step = +1
		if kit_icon_button(kit, "find_close", .Close, { variant = .Ghost, size = .Sm }).clicked       do close = true
		ui.pop_parent(ctx)
	}

	if step != 0 && code_find_step(state, step) do ui.request_redraw(ctx)
	if close {
		state.find_open  = false
		ctx.text_edit.id = base.ID_NIL
		ctx.focus_id     = editor_id
		ui.request_redraw(ctx)
	}
}

@(private = "file")
Code_Draw_Ctx :: struct {
	state:          ^Kit_Code_Editor_State,
	theme:          ^UI_Theme,
	desc:           Kit_Code_Desc,
	editor_id:      base.Id,
	font_id:        font.Id,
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
code_editor_draw_callback :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
	draw_ctx := cast(^Code_Draw_Ctx)user_data
	if draw_ctx == nil || draw_ctx.state == nil || draw_ctx.theme == nil do return

	state       := draw_ctx.state
	theme       := draw_ctx.theme
	desc        := draw_ctx.desc
	scale       := max(ctx.dpi_scale, 0.25)
	show_gutter := state.options.line_numbers

	ed_rect := box.rect
	ed_clip := ui.box_content_clip(ctx, box)
	if ed_clip.z <= ed_clip.x || ed_clip.w <= ed_clip.y do return

	text_clip := [4]f32{
		max(ed_clip.x, ed_rect.x_px + draw_ctx.gutter_w_px),
		ed_clip.y,
		ed_clip.z,
		ed_clip.w,
	}

	// Only a hairline tells numbers and text apart.
	if show_gutter {
		ui.push_primitive(ctx, base.Primitive_Instance{
			pos_px     = { ed_rect.x_px + draw_ctx.gutter_w_px, ed_rect.y_px },
			size_px    = { 1, ed_rect.height_px },
			clip_px    = ed_clip,
			fill_color = theme.hair,
			kind       = .Rect,
		})
	}

	visible_range := kit_list_range(ctx, draw_ctx.editor_id, draw_ctx.line_count, draw_ctx.line_height_lp, overscan_rows = 2)
	caret_line    := base.text_buffer_line_from_byte(&state.buf, state.cursor_byte)
	sel_lo        := min(state.cursor_byte, state.mark_byte)
	sel_hi        := max(state.cursor_byte, state.mark_byte)
	has_selection := sel_hi > sel_lo

	if draw_ctx.focused {
		ctx.text_input_active    = true
		ctx.text_input_pos_px    = { text_clip.x, text_clip.y }
		ctx.text_input_height_px = draw_ctx.line_height_px
	}

	spans:         [CODE_LINE_SPANS_MAX]Kit_Code_Span
	find_query    := base.text_buf_str(&state.find_text) if state.find_open else ""

	for line_idx in visible_range.first_row ..< visible_range.last_row {
		row_y_px := math.round(ed_rect.y_px + f32(line_idx) * draw_ctx.line_height_px - draw_ctx.scroll_y_px)
		line_start, line_end, line_text := code_line_read(&state.buf, line_idx)

		if state.options.current_line && line_idx == caret_line {
			ui.push_primitive(ctx, base.Primitive_Instance{
				pos_px     = { ed_rect.x_px, row_y_px },
				size_px    = { ed_rect.width_px, draw_ctx.line_height_px },
				clip_px    = ed_clip,
				fill_color = theme.hover,
				kind       = .Rect,
			})
		}

		if show_gutter {
			num_str := fmt.tprintf("%d", line_idx + 1)
			num_sz  := ui.measure_text(ctx, draw_ctx.font_px * 0.9, num_str, .Mono_400)
			num_x   := ed_rect.x_px + draw_ctx.gutter_w_px - num_sz.x - 8.0 * scale
			num_y   := row_y_px + (draw_ctx.line_height_px - num_sz.y) * 0.5
			num_col := theme.ink if line_idx == caret_line else theme.line_number
			_ = ui.draw_text(ctx, { num_x, num_y }, draw_ctx.font_px * 0.9, num_col, num_str, ed_clip, .Mono_400)
		}

		text_x0_px := ed_rect.x_px + draw_ctx.content_x0_d - draw_ctx.scroll_x_px
		text_y_px  := row_y_px + (draw_ctx.line_height_px - draw_ctx.font_px) * 0.42

		if has_selection && sel_lo <= line_end && sel_hi >= line_start {
			s0_rel := clamp(sel_lo - line_start, 0, len(line_text))
			s1_rel := clamp(sel_hi - line_start, 0, len(line_text))
			x0 := ui.text_x_for_byte(ctx, draw_ctx.font_px, line_text, s0_rel, draw_ctx.font_id)
			x1 := ui.text_x_for_byte(ctx, draw_ctx.font_px, line_text, s1_rel, draw_ctx.font_id)
			if sel_hi > line_end do x1 += draw_ctx.font_px * 0.55 // The selected newline
			if x1 > x0 {
				ui.push_primitive(ctx, base.Primitive_Instance{
					pos_px     = { text_x0_px + x0, row_y_px },
					size_px    = { x1 - x0, draw_ctx.line_height_px },
					clip_px    = text_clip,
					fill_color = base.color_with_alpha(theme.lime, 75),
					kind       = .Rect,
				})
			}
		}

		hit := code_find_index(line_text, find_query, 0)
		for _ in 0 ..< CODE_FIND_LINE_HITS_MAX {
			if hit < 0 do break
			x0 := ui.text_x_for_byte(ctx, draw_ctx.font_px, line_text, hit, draw_ctx.font_id)
			x1 := ui.text_x_for_byte(ctx, draw_ctx.font_px, line_text, hit + len(find_query), draw_ctx.font_id)
			ui.push_primitive(ctx, base.Primitive_Instance{
				pos_px       = { text_x0_px + x0, row_y_px },
				size_px      = { x1 - x0, draw_ctx.line_height_px },
				radii_px     = base.radii_all(2.0 * scale),
				borders_px   = base.borders_all(1),
				clip_px      = text_clip,
				fill_color   = base.color_with_alpha(theme.amber, 40),
				border_color = base.color_with_alpha(theme.amber, 140),
				kind         = .Rect,
			})
			hit = code_find_index(line_text, find_query, hit + len(find_query))
		}

		if len(line_text) > 0 {
			line_w_px: f32 = 0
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
						pen_x_px += ui.draw_text(ctx, { pen_x_px, text_y_px }, draw_ctx.font_px, theme.ink, gap_str, text_clip, draw_ctx.font_id)
					}
					if sp_end > sp_start {
						tok_str := line_text[sp_start:sp_end]
						pen_x_px += ui.draw_text(ctx, { pen_x_px, text_y_px }, draw_ctx.font_px, code_token_color(theme, sp.kind), tok_str, text_clip, draw_ctx.font_id)
					}
					cursor_b = sp_end
				}
				if cursor_b < len(line_text) {
					tail_str := line_text[cursor_b:]
					pen_x_px += ui.draw_text(ctx, { pen_x_px, text_y_px }, draw_ctx.font_px, theme.ink, tail_str, text_clip, draw_ctx.font_id)
				}
				line_w_px = pen_x_px - text_x0_px
			} else {
				line_w_px = ui.draw_text(ctx, { text_x0_px, text_y_px }, draw_ctx.font_px, theme.ink, line_text, text_clip, draw_ctx.font_id)
			}
			line_w_lp := line_w_px / scale
			if line_w_lp > state.max_line_width_lp {
				state.max_line_width_lp = line_w_lp
			}
		}

		if draw_ctx.focused && line_idx == caret_line {
			col_rel := clamp(state.cursor_byte - line_start, 0, len(line_text))
			caret_x := ui.text_x_for_byte(ctx, draw_ctx.font_px, line_text, col_rel, draw_ctx.font_id)
			ctx.text_input_pos_px = { math.round(text_x0_px + caret_x), row_y_px }
			ui.push_primitive(ctx, base.Primitive_Instance{
				pos_px     = { math.round(text_x0_px + caret_x), row_y_px + 2.0 * scale },
				size_px    = { max(2.0 * scale, 1.5), max(draw_ctx.line_height_px - 4.0 * scale, 4.0) },
				clip_px    = text_clip,
				fill_color = theme.lime_line,
				kind       = .Rect,
			})
		}
	}
}

@(test)
test_code_editor_typing_becomes_undo_steps :: proc(t: ^testing.T) {
	state: Kit_Code_Editor_State
	kit_code_editor_init(&state, "")
	defer kit_code_editor_shutdown(&state)

	// Fast typing is one step. A space or a pause starts the next one.
	Typed :: struct { text: string, now_ms: f64 }
	for typed, byte_idx in ([?]Typed{ { "h", 100 }, { "i", 140 }, { " ", 180 }, { "y", 1200 }, { "o", 1250 } }) {
		code_apply_edit(&state, byte_idx, byte_idx, typed.text, coalesce = true, now_ms = typed.now_ms)
	}
	for expected in ([?]string{ "hi ", "hi", "" }) {
		testing.expect(t, code_undo_step(&state, false))
		testing.expect_value(t, base.text_buffer_view_range(&state.buf, 0, base.text_buffer_len(&state.buf)), expected)
	}
	testing.expect(t, code_undo_step(&state, true))
	testing.expect_value(t, base.text_buffer_view_range(&state.buf, 0, base.text_buffer_len(&state.buf)), "hi")
}

@(test)
test_code_editor_undo_stops_at_overwritten_text :: proc(t: ^testing.T) {
	state: Kit_Code_Editor_State
	kit_code_editor_init(&state, "ABCDEFGHIJ")
	defer kit_code_editor_shutdown(&state)
	delete(state.undo_slab, state.allocator)
	state.undo_slab = make([]u8, 24, state.allocator)

	code_apply_edit(&state, 0, 10, "")
	code_apply_edit(&state, 0, 0, "0123456789")
	code_apply_edit(&state, 10, 10, "XXXXXXXXXXXX") // Wraps around, over the first edit's text

	for expected in ([?]string{ "0123456789", "" }) {
		testing.expect(t, code_undo_step(&state, false))
		testing.expect_value(t, base.text_buffer_view_range(&state.buf, 0, base.text_buffer_len(&state.buf)), expected)
	}
	head := state.undo.head
	testing.expect(t, !code_undo_step(&state, false))
	testing.expect(t, state.undo.head == head && base.text_buffer_len(&state.buf) == 0)
}
