package framework

import "core:mem"
import "core:strings"
import "core:testing"
import "core:unicode"
import "core:unicode/utf8"

// =================================================================================================
// Semantic Editing Keymap & Single-Line UTF-8 Text Editing Engine (Zero Heap Allocs)
// Shared UTF-8 / word-boundary / hit-test helpers are also reused by `code_editor.odin`.
// =================================================================================================

UI_TEXT_EDIT_CAPACITY :: 256 // Single active text-field scratch buffer (0 heap allocs)

// Semantic text-editing actions (shared by single-line inputs & multi-line code editors; rebindable).
UI_Edit_Action :: enum u8 {
	None,
	Move_Left,
	Move_Right,
	Move_Up,
	Move_Down,
	Word_Left,
	Word_Right,
	Line_Home,
	Line_End,
	Doc_Home,
	Doc_End,
	Page_Up,
	Page_Down,
	Delete_Prev,
	Delete_Next,
	Delete_Word_Prev,
	Delete_Word_Next,
	Select_All,
	Copy,
	Cut,
	Paste,
	Undo,
	Redo,
	Confirm,
	Cancel,
	Indent,
	Unindent,
}

UI_Edit_Action_Mapper_Proc :: #type proc(
	user_data:       rawptr,
	events:          ^OS_Event_Queue,
	allow_multiline: bool,
) -> (action: UI_Edit_Action, extend_selection: bool)

UI_Text_Edit_State :: struct {
	id:          UI_Id, // UI_ID_NIL when no text field is actively being edited
	buf:         [UI_TEXT_EDIT_CAPACITY]u8,
	len:         int,
	cursor:      int, // Byte offset into buf[0..<len]
	mark:        int, // Selection anchor byte offset (equal to cursor when no selection)
	scroll_x_px: f32, // Physical px horizontal scroll inside the input box
	invalid:     bool, // Optional validation highlight (e.g. out-of-range / non-numeric)
}

UI_Text_Edit_Result :: struct {
	editing:   bool,
	changed:   bool,
	committed: bool,
	cancelled: bool,
}

@(require_results)
ui_primary_modifier :: proc() -> Key_Modifier {
	when ODIN_OS == .Darwin {
		return .Super
	} else {
		return .Ctrl
	}
}

@(require_results)
ui_default_edit_action_mapper :: proc(
	_:               rawptr,
	events:          ^OS_Event_Queue,
	allow_multiline: bool,
) -> (action: UI_Edit_Action, extend_selection: bool) {
	if events == nil do return .None, false

	primary       := Key_Modifier_Set{ui_primary_modifier()}
	shift         := Key_Modifier_Set{.Shift}
	primary_shift := primary | shift
	mask          := u32(OS_EVENT_CAPACITY - 1)

	// Single chronological FIFO pass: preserves exact keystroke ordering & avoids 35x queue rescans.
	for event_idx := events.head; event_idx != events.tail; event_idx += 1 {
		event := &events.items[event_idx & mask]
		if event.consumed || event.kind != .Key || !event.is_down do continue

		mods       := event.modifiers
		matched    := UI_Edit_Action.None
		extend_sel := false

		#partial switch event.key {
		case .Left:
			if mods == primary            { matched = .Word_Left }
			else if mods == primary_shift { matched = .Word_Left; extend_sel = true }
			else if mods == {}            { matched = .Move_Left }
			else if mods == shift         { matched = .Move_Left; extend_sel = true }

		case .Right:
			if mods == primary            { matched = .Word_Right }
			else if mods == primary_shift { matched = .Word_Right; extend_sel = true }
			else if mods == {}            { matched = .Move_Right }
			else if mods == shift         { matched = .Move_Right; extend_sel = true }

		case .Up:
			if allow_multiline {
				if mods == {}         { matched = .Move_Up }
				else if mods == shift { matched = .Move_Up; extend_sel = true }
			}

		case .Down:
			if allow_multiline {
				if mods == {}         { matched = .Move_Down }
				else if mods == shift { matched = .Move_Down; extend_sel = true }
			}

		case .Page_Up:
			if allow_multiline {
				if mods == {}         { matched = .Page_Up }
				else if mods == shift { matched = .Page_Up; extend_sel = true }
			}

		case .Page_Down:
			if allow_multiline {
				if mods == {}         { matched = .Page_Down }
				else if mods == shift { matched = .Page_Down; extend_sel = true }
			}

		case .Home:
			if !event.is_repeat {
				if allow_multiline && mods == primary            { matched = .Doc_Home }
				else if allow_multiline && mods == primary_shift { matched = .Doc_Home; extend_sel = true }
				else if mods == {}                               { matched = .Line_Home }
				else if mods == shift                            { matched = .Line_Home; extend_sel = true }
			}

		case .End:
			if !event.is_repeat {
				if allow_multiline && mods == primary            { matched = .Doc_End }
				else if allow_multiline && mods == primary_shift { matched = .Doc_End; extend_sel = true }
				else if mods == {}                               { matched = .Line_End }
				else if mods == shift                            { matched = .Line_End; extend_sel = true }
			}

		case .Tab:
			if allow_multiline {
				if mods == shift   { matched = .Unindent }
				else if mods == {} { matched = .Indent }
			}

		case .A:
			if !event.is_repeat && mods == primary { matched = .Select_All }
		case .C:
			if !event.is_repeat && mods == primary { matched = .Copy }
		case .X:
			if !event.is_repeat && mods == primary { matched = .Cut }
		case .V:
			if !event.is_repeat && mods == primary { matched = .Paste }

		case .Z:
			if allow_multiline {
				if mods == primary_shift { matched = .Redo }
				else if mods == primary  { matched = .Undo }
			}
		case .Y:
			if allow_multiline && mods == primary { matched = .Redo }

		case .Backspace:
			if mods == primary                  { matched = .Delete_Word_Prev }
			else if mods == {} || mods == shift { matched = .Delete_Prev }

		case .Delete:
			if mods == primary { matched = .Delete_Word_Next }
			else if mods == {} { matched = .Delete_Next }

		case .Enter:
			if mods == {} && (allow_multiline || !event.is_repeat) { matched = .Confirm }

		case .Escape:
			if mods == {} && !event.is_repeat { matched = .Cancel }
		}

		if matched != .None {
			event.consumed = true
			return matched, extend_sel
		}
	}

	return .None, false
}

@(require_results)
ui_consume_edit_action :: proc(
	ui:              ^UI_State,
	allow_multiline: bool = false,
) -> (action: UI_Edit_Action, extend_selection: bool) {
	assert(ui != nil)
	if ui.edit_action_mapper != nil {
		return ui.edit_action_mapper(ui.edit_action_data, ui.events, allow_multiline)
	}
	return ui_default_edit_action_mapper(nil, ui.events, allow_multiline)
}

@(private)
ui_utf8_prev_boundary :: proc(text: string, byte_pos: int) -> int {
	clamped := clamp(byte_pos, 0, len(text))
	if clamped == 0 do return 0
	_, rune_size := utf8.decode_last_rune_in_string(text[:clamped])
	return clamped - max(rune_size, 1)
}

@(private)
ui_utf8_next_boundary :: proc(text: string, byte_pos: int) -> int {
	clamped := clamp(byte_pos, 0, len(text))
	if clamped >= len(text) do return len(text)
	_, rune_size := utf8.decode_rune_in_string(text[clamped:])
	return min(clamped + max(rune_size, 1), len(text))
}

@(private)
ui_text_edit_delete_selection :: proc(edit: ^UI_Text_Edit_State) -> bool {
	if edit.cursor == edit.mark do return false
	sel_lo := min(edit.cursor, edit.mark)
	sel_hi := max(edit.cursor, edit.mark)
	tail   := edit.len - sel_hi
	if tail > 0 {
		mem.copy(&edit.buf[sel_lo], &edit.buf[sel_hi], tail)
	}
	edit.len    = sel_lo + tail
	edit.cursor = sel_lo
	edit.mark   = sel_lo
	return true
}

@(private)
ui_text_edit_insert_bytes :: proc(edit: ^UI_Text_Edit_State, bytes: []u8) -> bool {
	if len(bytes) == 0 do return false
	_ = ui_text_edit_delete_selection(edit)
	if edit.len + len(bytes) > UI_TEXT_EDIT_CAPACITY do return false

	tail := edit.len - edit.cursor
	if tail > 0 {
		mem.copy(&edit.buf[edit.cursor + len(bytes)], &edit.buf[edit.cursor], tail)
	}
	mem.copy(&edit.buf[edit.cursor], raw_data(bytes), len(bytes))
	edit.len    += len(bytes)
	edit.cursor += len(bytes)
	edit.mark    = edit.cursor
	return true
}

@(private)
ui_is_word_rune :: proc(ch: rune) -> bool {
	return unicode.is_letter(ch) || unicode.is_number(ch) || ch == '_'
}

@(private)
ui_utf8_prev_word :: proc(text: string, byte_pos: int) -> int {
	cursor := clamp(byte_pos, 0, len(text))
	for cursor > 0 {
		ch, rune_size := utf8.decode_last_rune_in_string(text[:cursor])
		if ui_is_word_rune(ch) do break
		cursor -= max(rune_size, 1)
	}
	for cursor > 0 {
		ch, rune_size := utf8.decode_last_rune_in_string(text[:cursor])
		if !ui_is_word_rune(ch) do break
		cursor -= max(rune_size, 1)
	}
	return cursor
}

@(private)
ui_utf8_next_word :: proc(text: string, byte_pos: int) -> int {
	cursor := clamp(byte_pos, 0, len(text))
	for cursor < len(text) {
		ch, rune_size := utf8.decode_rune_in_string(text[cursor:])
		if !ui_is_word_rune(ch) do break
		cursor = min(cursor + max(rune_size, 1), len(text))
	}
	for cursor < len(text) {
		ch, rune_size := utf8.decode_rune_in_string(text[cursor:])
		if ui_is_word_rune(ch) do break
		cursor = min(cursor + max(rune_size, 1), len(text))
	}
	return cursor
}

@(private)
ui_utf8_word_bounds_at :: proc(text: string, byte_pos: int) -> (start, end: int) {
	if len(text) == 0 do return 0, 0
	cursor := clamp(byte_pos, 0, len(text))
	if cursor == len(text) do cursor = ui_utf8_prev_boundary(text, cursor)

	pivot_rune, _ := utf8.decode_rune_in_string(text[cursor:])
	want_word := ui_is_word_rune(pivot_rune)

	start = cursor
	for start > 0 {
		ch, rune_size := utf8.decode_last_rune_in_string(text[:start])
		if ui_is_word_rune(ch) != want_word do break
		start -= max(rune_size, 1)
	}
	end = cursor
	for end < len(text) {
		ch, rune_size := utf8.decode_rune_in_string(text[end:])
		if ui_is_word_rune(ch) != want_word do break
		end = min(end + max(rune_size, 1), len(text))
	}
	return start, end
}

@(private)
ui_text_byte_for_x :: proc(font_px: f32, text: string, target_x_px: f32, font_id: Font_Id) -> int {
	if len(text) == 0 || target_x_px <= 0 do return 0
	prev_x: f32 = 0
	byte_pos := 0
	for byte_pos < len(text) {
		next_pos := ui_utf8_next_boundary(text, byte_pos)
		next_x   := text_measure(font_px, text[:next_pos], font_id).x
		mid_x    := (prev_x + next_x) * 0.5
		if target_x_px < mid_x do return byte_pos
		prev_x   = next_x
		byte_pos = next_pos
	}
	return len(text)
}

ui_text_edit_string :: proc(edit: ^UI_Text_Edit_State) -> string {
	return string(edit.buf[:edit.len])
}

// Drives single-line editing for widget `id` using `UI_State.text_edit` while focused.
// Caller supplies `initial_text` (loaded when focus enters) and handles `committed` / `changed`.
ui_text_edit_step :: proc(
	ui:           ^UI_State,
	id:           UI_Id,
	sig:          UI_Signal,
	initial_text: string,
	pad_x_px:     f32,
	font_size_px: f32,
	font_id:      Font_Id,
) -> (res: UI_Text_Edit_Result) {
	defer if res.changed || res.committed || res.cancelled {
		ui.needs_redraw = true
	}
	edit    := &ui.text_edit
	scale   := ui.dpi_scale
	font_px := font_size_px * scale

	// Lost focus while this widget owned `text_edit` -> commit & release.
	if edit.id == id && !sig.focused {
		res.committed = true
		edit.id       = UI_ID_NIL
		edit.invalid  = false
		return res
	}

	if !sig.focused do return res

	// Newly focused -> load initial text into active scratch buffer.
	if edit.id != id {
		init_len := min(len(initial_text), UI_TEXT_EDIT_CAPACITY)
		edit^ = UI_Text_Edit_State{
			id     = id,
			len    = init_len,
			cursor = init_len,
			mark   = 0 if !sig.pressed else init_len, // Tab-focus selects all; click places caret below
		}
		if init_len > 0 do mem.copy(&edit.buf[0], raw_data(initial_text), init_len)
	}

	res.editing = true
	text_x0_px := sig.rect.x_px + pad_x_px * scale

	// Mouse press / double-click word / triple-click all / drag selection
	if sig.pressed && sig.rect.width_px > 0 {
		rel_x := ui.input.mouse_pos_px.x - text_x0_px + edit.scroll_x_px
		pos   := ui_text_byte_for_x(font_px, ui_text_edit_string(edit), rel_x, font_id)
		if ui.input.click_count >= 3 {
			edit.mark   = 0
			edit.cursor = edit.len
		} else if ui.input.click_count == 2 {
			edit.mark, edit.cursor = ui_utf8_word_bounds_at(ui_text_edit_string(edit), pos)
		} else {
			edit.cursor = pos
			if .Shift not_in ui.input.modifiers {
				edit.mark = pos
			}
		}
		ui.needs_redraw = true
	} else if sig.dragging && sig.rect.width_px > 0 && ui.input.click_count <= 1 {
		rel_x := ui.input.mouse_pos_px.x - text_x0_px + edit.scroll_x_px
		edit.cursor = ui_text_byte_for_x(font_px, ui_text_edit_string(edit), rel_x, font_id)
	}

	// Semantic editing actions (decoupled from raw keybindings via ui_consume_edit_action)
	for _ in 0 ..< OS_EVENT_CAPACITY {
		action, extend_sel := ui_consume_edit_action(ui, allow_multiline = false)
		if action == .None do break

		#partial switch action {
		case .Word_Left:
			edit.cursor = ui_utf8_prev_word(ui_text_edit_string(edit), edit.cursor)
			if !extend_sel do edit.mark = edit.cursor
			ui.needs_redraw = true

		case .Move_Left:
			if !extend_sel && edit.cursor != edit.mark {
				edit.cursor = min(edit.cursor, edit.mark)
			} else {
				edit.cursor = ui_utf8_prev_boundary(ui_text_edit_string(edit), edit.cursor)
			}
			if !extend_sel do edit.mark = edit.cursor
			ui.needs_redraw = true

		case .Word_Right:
			edit.cursor = ui_utf8_next_word(ui_text_edit_string(edit), edit.cursor)
			if !extend_sel do edit.mark = edit.cursor
			ui.needs_redraw = true

		case .Move_Right:
			if !extend_sel && edit.cursor != edit.mark {
				edit.cursor = max(edit.cursor, edit.mark)
			} else {
				edit.cursor = ui_utf8_next_boundary(ui_text_edit_string(edit), edit.cursor)
			}
			if !extend_sel do edit.mark = edit.cursor
			ui.needs_redraw = true

		case .Line_Home:
			edit.cursor = 0
			if !extend_sel do edit.mark = 0
			ui.needs_redraw = true

		case .Line_End:
			edit.cursor = edit.len
			if !extend_sel do edit.mark = edit.len
			ui.needs_redraw = true

		case .Select_All:
			edit.mark   = 0
			edit.cursor = edit.len
			ui.needs_redraw = true

		case .Copy:
			if edit.cursor != edit.mark {
				sel_lo := min(edit.cursor, edit.mark)
				sel_hi := max(edit.cursor, edit.mark)
				_ = ui_clipboard_set(ui, string(edit.buf[sel_lo:sel_hi]))
			}

		case .Cut:
			if edit.cursor != edit.mark {
				sel_lo := min(edit.cursor, edit.mark)
				sel_hi := max(edit.cursor, edit.mark)
				_ = ui_clipboard_set(ui, string(edit.buf[sel_lo:sel_hi]))
				if ui_text_edit_delete_selection(edit) do res.changed = true
			}

		case .Paste:
			if clip, clip_ok := ui_clipboard_get(ui, context.temp_allocator); clip_ok && len(clip) > 0 {
				// Strip CR/LF so single-line inputs stay single-line.
				for ch in clip {
					if ch == '\r' || ch == '\n' do continue
					enc_buf, enc_len := utf8.encode_rune(ch)
					if ui_text_edit_insert_bytes(edit, enc_buf[:enc_len]) {
						res.changed = true
					}
				}
			}

		case .Delete_Word_Prev:
			if ui_text_edit_delete_selection(edit) {
				res.changed = true
			} else if edit.cursor > 0 {
				edit.mark = ui_utf8_prev_word(ui_text_edit_string(edit), edit.cursor)
				if ui_text_edit_delete_selection(edit) do res.changed = true
			}

		case .Delete_Prev:
			if ui_text_edit_delete_selection(edit) {
				res.changed = true
			} else if edit.cursor > 0 {
				edit.mark = ui_utf8_prev_boundary(ui_text_edit_string(edit), edit.cursor)
				if ui_text_edit_delete_selection(edit) do res.changed = true
			}

		case .Delete_Word_Next:
			if ui_text_edit_delete_selection(edit) {
				res.changed = true
			} else if edit.cursor < edit.len {
				edit.mark = ui_utf8_next_word(ui_text_edit_string(edit), edit.cursor)
				if ui_text_edit_delete_selection(edit) do res.changed = true
			}

		case .Delete_Next:
			if ui_text_edit_delete_selection(edit) {
				res.changed = true
			} else if edit.cursor < edit.len {
				edit.mark = ui_utf8_next_boundary(ui_text_edit_string(edit), edit.cursor)
				if ui_text_edit_delete_selection(edit) do res.changed = true
			}

		case .Confirm:
			res.committed = true
			res.editing   = false
			ui.focus_id   = UI_ID_NIL
			edit.id       = UI_ID_NIL
			edit.invalid  = false
			return res

		case .Cancel:
			res.cancelled = true
			res.editing   = false
			ui.focus_id   = UI_ID_NIL
			edit.id       = UI_ID_NIL
			edit.invalid  = false
			return res
		}
	}

	// Typed characters (`WM_CHAR`)
	for _ in 0 ..< OS_EVENT_CAPACITY {
		ch, char_ok := input_consume_text_char(ui.events, ui.window)
		if !char_ok do break
		enc_buf, enc_len := utf8.encode_rune(ch)
		if ui_text_edit_insert_bytes(edit, enc_buf[:enc_len]) {
			res.changed = true
		}
	}

	// Keep caret scrolled inside the visible padded box width
	inner_w_px := max(sig.rect.width_px - pad_x_px * 2 * scale, 1.0)
	caret_x_px := text_measure(font_px, string(edit.buf[:edit.cursor]), font_id).x
	if caret_x_px - edit.scroll_x_px > inner_w_px - 2 * scale {
		edit.scroll_x_px = caret_x_px - (inner_w_px - 2 * scale)
	} else if caret_x_px - edit.scroll_x_px < 0 {
		edit.scroll_x_px = caret_x_px
	}
	edit.scroll_x_px = max(edit.scroll_x_px, 0)

	return res
}

@(test)
test_ui_edit_action_and_clipboard_io_headless :: proc(testing_ctx: ^testing.T) {
	Mock_Clipboard :: struct {
		storage: [64]u8,
		length:  int,
	}
	mock_clip_get :: proc(user_data: rawptr, allocator: mem.Allocator) -> (string, bool) {
		clip := cast(^Mock_Clipboard)user_data
		if clip.length <= 0 do return "", false
		return strings.clone(string(clip.storage[:clip.length]), allocator), true
	}
	mock_clip_set :: proc(user_data: rawptr, text: string) -> bool {
		clip := cast(^Mock_Clipboard)user_data
		copy_len := min(len(text), len(clip.storage))
		copy(clip.storage[:copy_len], transmute([]u8)text[:copy_len])
		clip.length = copy_len
		return true
	}

	ui_state: UI_State
	ui_init(&ui_state)
	defer ui_shutdown(&ui_state)

	clipboard: Mock_Clipboard
	ui_state.platform_io = UI_Platform_IO{
		user_data     = &clipboard,
		clipboard_get = mock_clip_get,
		clipboard_set = mock_clip_set,
	}

	input_state: Input_State
	event_queue: OS_Event_Queue
	primary_mod := Key_Modifier_Set{ui_primary_modifier()}

	// Queue synthetic Ctrl+A, Ctrl+C, Right, Ctrl+V without any OS window
	os_event_push(&event_queue, OS_Event{kind = .Key, is_down = true, key = .A, modifiers = primary_mod})
	os_event_push(&event_queue, OS_Event{kind = .Key, is_down = true, key = .C, modifiers = primary_mod})
	os_event_push(&event_queue, OS_Event{kind = .Key, is_down = true, key = .Right})
	os_event_push(&event_queue, OS_Event{kind = .Key, is_down = true, key = .V, modifiers = primary_mod})

	ui_begin_frame(&ui_state, {}, &input_state, &event_queue, 400, 300, 1.0)
	action_1, _ := ui_consume_edit_action(&ui_state)
	action_2, _ := ui_consume_edit_action(&ui_state)
	action_3, _ := ui_consume_edit_action(&ui_state)
	action_4, _ := ui_consume_edit_action(&ui_state)
	action_5, _ := ui_consume_edit_action(&ui_state)

	testing.expect_value(testing_ctx, action_1, UI_Edit_Action.Select_All)
	testing.expect_value(testing_ctx, action_2, UI_Edit_Action.Copy)
	testing.expect_value(testing_ctx, action_3, UI_Edit_Action.Move_Right)
	testing.expect_value(testing_ctx, action_4, UI_Edit_Action.Paste)
	testing.expect_value(testing_ctx, action_5, UI_Edit_Action.None)

	// Verify Platform IO clipboard round-trip
	testing.expect(testing_ctx, ui_clipboard_set(&ui_state, "tsn_stream_01"))
	pasted, paste_ok := ui_clipboard_get(&ui_state, context.temp_allocator)
	testing.expect(testing_ctx, paste_ok)
	testing.expect_value(testing_ctx, pasted, "tsn_stream_01")
}
