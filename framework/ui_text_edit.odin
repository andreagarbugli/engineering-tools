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

UI_TEXT_EDIT_CAPACITY :: 1024 // Single active text-field scratch buffer (0 heap allocs)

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
	Toggle_Comment,
	Find,
	Find_Next,
	Find_Prev,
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
	max_len:     int, // Bytes the owner can store: typing stops there instead of being cut on copy-out
	cursor:      int, // Byte offset into buf[0..<len]
	mark:        int, // Selection anchor byte offset (equal to cursor when no selection)
	scroll_x_px: f32, // Physical px horizontal scroll inside the input box
	invalid:     bool, // Optional validation highlight (e.g. out-of-range / non-numeric)
	stepped:     bool, // The owner was submitted this frame

	start_buf:   [UI_TEXT_EDIT_CAPACITY]u8, // Text when editing began: Escape puts it back
	start_len:   int,
}

UI_Text_Edit_Result :: struct {
	editing:   bool,
	changed:   bool,
	committed: bool,
	cancelled: bool,
	text:      string, // Edited text for all of the above (valid until the next text field runs)
}

// One keyboard step of an editor: either a semantic action or a typed character.
UI_Edit_Input :: struct {
	action:           UI_Edit_Action, // .None -> `codepoint` holds a typed character
	extend_selection: bool,
	codepoint:        rune,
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

		case .Slash:
			if allow_multiline && !event.is_repeat && mods == primary { matched = .Toggle_Comment }
		case .F:
			if allow_multiline && !event.is_repeat && mods == primary { matched = .Find }
		case .G:
			if allow_multiline {
				if mods == primary            { matched = .Find_Next }
				else if mods == primary_shift { matched = .Find_Prev }
			}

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

// Returns the next action or typed character of the queue range [first, last), in the order the keys
// were pressed. Draining all actions first and all characters second turns a fast "a, Enter, b" into
// "Enter, a, b". The mapper scans a whole queue, so it is shown only the part before the next character.
@(require_results)
ui_consume_edit_input :: proc(
	ui:              ^UI_State,
	allow_multiline: bool,
	first, last:     u32,
) -> (input: UI_Edit_Input, ok: bool) {
	events     := ui.events
	saved_head := events.head
	saved_tail := events.tail
	defer {
		events.head = saved_head
		events.tail = saved_tail
	}

	mask     := u32(OS_EVENT_CAPACITY - 1)
	char_idx := last
	for event_idx := first; event_idx != last; event_idx += 1 {
		event := &events.items[event_idx & mask]
		if !event.consumed && event.kind == .Text_Char && event.window == ui.window {
			char_idx = event_idx
			break
		}
	}

	events.head = first
	events.tail = char_idx
	action, extend_selection := ui_consume_edit_action(ui, allow_multiline)
	if action != .None do return { action = action, extend_selection = extend_selection }, true
	if char_idx == last do return {}, false

	event := &events.items[char_idx & mask]
	event.consumed = true
	return { codepoint = event.codepoint }, true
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
	selected_len := abs(edit.cursor - edit.mark)
	if edit.len - selected_len + len(bytes) > min(edit.max_len, UI_TEXT_EDIT_CAPACITY) do return false
	_ = ui_text_edit_delete_selection(edit)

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
ui_text_byte_for_x :: proc(ui: ^UI_State, font_px: f32, text: string, target_x_px: f32, font_id: Font_Id) -> int {
	if ui == nil || ui.text == nil do return 0
	return text_byte_for_x(ui.text, font_px, text, target_x_px, font_id)
}

@(private)
ui_text_x_for_byte :: proc(ui: ^UI_State, font_px: f32, text: string, byte_pos: int, font_id: Font_Id) -> f32 {
	if ui == nil || ui.text == nil do return 0
	return text_x_for_byte(ui.text, font_px, text, byte_pos, font_id)
}

ui_text_edit_string :: proc(edit: ^UI_Text_Edit_State) -> string {
	return string(edit.buf[:edit.len])
}

// Drives single-line editing for widget `id` using `UI_State.text_edit` while focused.
// Caller supplies `initial_text` (loaded when focus enters) and reads `res.text` when the result says
// changed, committed, or cancelled.
ui_text_edit_step :: proc(
	ui:           ^UI_State,
	id:           UI_Id,
	sig:          UI_Signal,
	initial_text: string,
	pad_x_px:     f32,
	font_size_px: f32,
	font_id:      Font_Id,
	max_len:      int = UI_TEXT_EDIT_CAPACITY,
) -> (res: UI_Text_Edit_Result) {
	assert(max_len > 0 && max_len <= UI_TEXT_EDIT_CAPACITY, "text field longer than UI_TEXT_EDIT_CAPACITY")
	defer if res.changed || res.committed || res.cancelled {
		ui.needs_redraw = true
	}
	edit    := &ui.text_edit
	scale   := ui.dpi_scale
	font_px := font_size_px * scale

	owned    := edit.id == id // Already editing when the frame began
	tabbed   := ui.focus_step_event != ui.events.tail
	first    := ui.events.head
	last     := ui.events.tail
	by_mouse := false

	if !owned {
		if !sig.focused do return res
		if edit.id != UI_ID_NIL {
			// The previous owner still has to commit its text. It does so when it is submitted later in
			// this frame (or ui_end_frame frees the buffer), so this field starts editing on the next one.
			ui.needs_redraw = true
			return res
		}

		// Newly focused -> load initial text into active scratch buffer.
		init_len := min(len(initial_text), max_len)
		by_mouse  = !ui.focus_by_keyboard && ui_rect_contains(sig.rect, ui.active_drag_start_px)
		edit^ = UI_Text_Edit_State{
			id        = id,
			len       = init_len,
			max_len   = max_len,
			cursor    = init_len,
			start_len = init_len,
		}
		copy(edit.buf[:init_len], initial_text[:init_len])
		copy(edit.start_buf[:init_len], initial_text[:init_len])
		if tabbed do first = ui.focus_step_event // Typing before the Tab was meant for the previous widget
	} else if tabbed {
		last = ui.focus_step_event
	}
	edit.stepped = true

	// Focus is about to leave: commit in this same frame. Waiting for the next one loses the edit when
	// the next field takes the shared buffer, or applies it to whatever the click just selected.
	stepping_away := ui.focus_next_widget && ui.focus_id == id
	leaving       := owned && (!sig.focused || stepping_away || ui.text_edit_blur)

	res.editing = true
	text_x0_px := sig.rect.x_px + pad_x_px * scale

	// Mouse press / double-click word / triple-click all / drag selection
	if (sig.pressed || by_mouse) && sig.rect.width_px > 0 {
		rel_x := ui.active_drag_start_px.x - text_x0_px + edit.scroll_x_px
		pos   := ui_text_byte_for_x(ui, font_px, ui_text_edit_string(edit), rel_x, font_id)
		if ui.input.click_count >= 3 {
			edit.mark   = 0
			edit.cursor = edit.len
		} else if ui.input.click_count == 2 {
			edit.mark, edit.cursor = ui_utf8_word_bounds_at(ui_text_edit_string(edit), pos)
		} else {
			edit.cursor = pos
			if .Shift not_in ui.input.modifiers || by_mouse {
				edit.mark = pos
			}
		}
		ui.needs_redraw = true
	} else if sig.dragging && sig.rect.width_px > 0 && ui.input.click_count <= 1 {
		rel_x := ui.input.mouse_pos_px.x - text_x0_px + edit.scroll_x_px
		edit.cursor = ui_text_byte_for_x(ui, font_px, ui_text_edit_string(edit), rel_x, font_id)
	}

	// Editing actions and typed characters, in the order they were pressed
	accepts_keys := sig.focused || (owned && tabbed)
	for _ in 0 ..< OS_EVENT_CAPACITY {
		if !accepts_keys do break
		input, has_input := ui_consume_edit_input(ui, false, first, last)
		if !has_input do break
		extend_sel := input.extend_selection

		if input.action == .None {
			if input.codepoint < 32 || input.codepoint == 127 do continue // Already seen as an action
			enc_buf, enc_len := utf8.encode_rune(input.codepoint)
			if ui_text_edit_insert_bytes(edit, enc_buf[:enc_len]) do res.changed = true
			continue
		}

		#partial switch input.action {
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
			ui_text_edit_release(ui, id, &res)
			return res

		case .Cancel:
			copy(edit.buf[:edit.start_len], edit.start_buf[:edit.start_len])
			edit.len      = edit.start_len
			res.cancelled = true
			ui_text_edit_release(ui, id, &res)
			return res
		}
	}

	if leaving {
		res.committed = true
		blurred := ui.text_edit_blur && ui.focus_id == id
		ui.text_edit_blur = false
		if blurred {
			ui_text_edit_release(ui, id, &res)
		} else {
			res.editing = false
			res.text    = ui_text_edit_string(edit)
			edit.id     = UI_ID_NIL
		}
		return res
	}

	// Keep caret scrolled inside the visible padded box width
	inner_w_px := max(sig.rect.width_px - pad_x_px * 2 * scale, 1.0)
	caret_x_px := ui_text_x_for_byte(ui, font_px, ui_text_edit_string(edit), edit.cursor, font_id)
	if caret_x_px - edit.scroll_x_px > inner_w_px - 2 * scale {
		edit.scroll_x_px = caret_x_px - (inner_w_px - 2 * scale)
	} else if caret_x_px - edit.scroll_x_px < 0 {
		edit.scroll_x_px = caret_x_px
	}
	edit.scroll_x_px = max(edit.scroll_x_px, 0)

	ui.text_input_active    = true
	ui.text_input_pos_px    = { sig.rect.x_px + pad_x_px * scale + caret_x_px - edit.scroll_x_px, sig.rect.y_px }
	ui.text_input_height_px = sig.rect.height_px

	res.text = ui_text_edit_string(edit)
	return res
}

// Ends editing and gives up focus. Tab continues from here (see `focus_anchor_id`), not from the top.
@(private = "file")
ui_text_edit_release :: proc(ui: ^UI_State, id: UI_Id, res: ^UI_Text_Edit_Result) {
	res.editing        = false
	res.text           = ui_text_edit_string(&ui.text_edit)
	ui.text_edit.id    = UI_ID_NIL
	ui.focus_id        = UI_ID_NIL
	ui.focus_anchor_id = id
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
