package framework

import "core:mem"
import "core:unicode"
import "core:unicode/utf8"
import "base"
import "font"

// =================================================================================================
// Editing Keys & Single-Line Text Editing (parts also used by code_editor.odin)
// =================================================================================================

UI_TEXT_EDIT_CAPACITY :: 1024 // One field at a time

// Fields and the code editor share these.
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
	events:          ^base.Event_Queue,
	allow_multiline: bool,
) -> (action: UI_Edit_Action, extend_selection: bool)

UI_Text_Edit_State :: struct {
	id:          base.Id, // 0 = nothing is edited
	buf:         [UI_TEXT_EDIT_CAPACITY]u8,
	len:         int,
	max_len:     int, // Typing stops here
	cursor:      int,
	mark:        int, // Other end of the selection
	scroll_x_px: f32,
	invalid:     bool, // Out of range, not a number
	stepped:     bool, // The owner was submitted this frame

	start_buf:   [UI_TEXT_EDIT_CAPACITY]u8, // For Escape
	start_len:   int,
}

UI_Text_Edit_Result :: struct {
	editing:   bool,
	changed:   bool,
	committed: bool,
	cancelled: bool,
	text:      string, // Valid until the next text field runs
}

// An action or a typed character.
UI_Edit_Input :: struct {
	action:           UI_Edit_Action, // .None -> `codepoint`
	extend_selection: bool,
	codepoint:        rune,
}

@(require_results)
ui_primary_modifier :: proc() -> base.Key_Modifier {
	when ODIN_OS == .Darwin {
		return .Super
	} else {
		return .Ctrl
	}
}

@(require_results)
ui_default_edit_action_mapper :: proc(
	_:               rawptr,
	events:          ^base.Event_Queue,
	allow_multiline: bool,
) -> (action: UI_Edit_Action, extend_selection: bool) {
	if events == nil do return .None, false

	primary       := base.Key_Modifier_Set{ui_primary_modifier()}
	shift         := base.Key_Modifier_Set{.Shift}
	primary_shift := primary | shift
	mask          := u32(base.EVENT_CAPACITY - 1)

	// One pass over the queue keeps the order of the keys.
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

// In the order they were pressed, or a fast "a, Enter, b" becomes "Enter, a, b".
// The mapper scans a whole queue, so it only sees the part before the next character.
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

	mask     := u32(base.EVENT_CAPACITY - 1)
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
ui_text_byte_for_x :: proc(ui: ^UI_State, font_px: f32, text: string, target_x_px: f32, font_id: font.Id) -> int {
	if ui == nil || ui.text == nil do return 0
	return font.byte_for_x(ui.text, font_px, text, target_x_px, font_id)
}

@(private)
ui_text_x_for_byte :: proc(ui: ^UI_State, font_px: f32, text: string, byte_pos: int, font_id: font.Id) -> f32 {
	if ui == nil || ui.text == nil do return 0
	return font.x_for_byte(ui.text, font_px, text, byte_pos, font_id)
}

ui_text_edit_string :: proc(edit: ^UI_Text_Edit_State) -> string {
	return string(edit.buf[:edit.len])
}

// `initial_text` is loaded when the field gets the focus. Read `res.text` when it changed, committed or cancelled.
ui_text_edit_step :: proc(
	ui:           ^UI_State,
	id:           base.Id,
	sig:          UI_Signal,
	initial_text: string,
	pad_x_lp:     f32,
	font_size_lp: f32,
	font_id:      font.Id,
	max_len:      int = UI_TEXT_EDIT_CAPACITY,
	menu_action:  UI_Edit_Action = .None, // From kit_text_menu
) -> (res: UI_Text_Edit_Result) {
	assert(max_len > 0 && max_len <= UI_TEXT_EDIT_CAPACITY, "text field longer than UI_TEXT_EDIT_CAPACITY")
	defer if res.changed || res.committed || res.cancelled {
		ui.needs_redraw = true
	}
	edit    := &ui.text_edit
	scale   := ui.dpi_scale
	font_px := font_size_lp * scale

	owned    := edit.id == id
	tabbed   := ui.focus_step_event != ui.events.tail
	first    := ui.events.head
	last     := ui.events.tail
	by_mouse := false

	if !owned {
		if !sig.focused do return res
		if edit.id != base.ID_NIL {
			// The previous owner still has to commit its text this frame: start on the next one.
			ui.needs_redraw = true
			return res
		}

		init_len := min(len(initial_text), max_len)
		by_mouse  = !ui.focus_by_keyboard && base.rect_contains(sig.prev_rect, ui.active_drag_start_px)
		edit^ = UI_Text_Edit_State{
			id        = id,
			len       = init_len,
			max_len   = max_len,
			cursor    = init_len,
			start_len = init_len,
		}
		copy(edit.buf[:init_len], initial_text[:init_len])
		copy(edit.start_buf[:init_len], initial_text[:init_len])
		if tabbed do first = ui.focus_step_event // Typing before the Tab was for the previous widget
	} else if tabbed {
		last = ui.focus_step_event
	}
	edit.stepped = true

	// Commit in this frame: on the next one another field has the buffer, or a click changed the selection.
	stepping_away := ui.focus_next_widget && ui.focus_id == id
	leaving       := owned && (!sig.focused || stepping_away || ui.text_edit_blur)

	res.editing = true
	text_x0_px := sig.prev_rect.x_px + pad_x_lp * scale

	// Click, double click = word, triple click = all, drag
	if (sig.pressed || by_mouse) && sig.prev_rect.width_px > 0 {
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
	} else if sig.dragging && sig.prev_rect.width_px > 0 && ui.input.click_count <= 1 {
		rel_x := ui.input.mouse_pos_px.x - text_x0_px + edit.scroll_x_px
		edit.cursor = ui_text_byte_for_x(ui, font_px, ui_text_edit_string(edit), rel_x, font_id)
	}

	// In the order they were pressed.
	accepts_keys := (sig.focused && ui.menu.id != id) || (owned && tabbed)
	from_menu    := menu_action
	for _ in 0 ..< base.EVENT_CAPACITY {
		input := UI_Edit_Input{ action = from_menu }
		if from_menu == .None {
			if !accepts_keys do break
			has_input: bool
			input, has_input = ui_consume_edit_input(ui, false, first, last)
			if !has_input do break
		}
		from_menu   = .None
		extend_sel := input.extend_selection

		if input.action == .None {
			if input.codepoint < 32 || input.codepoint == 127 do continue // Already an action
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
				// A single line stays one.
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
			edit.id     = base.ID_NIL
		}
		return res
	}

	// Keep the caret in view.
	inner_w_px := max(sig.prev_rect.width_px - pad_x_lp * 2 * scale, 1.0)
	caret_x_px := ui_text_x_for_byte(ui, font_px, ui_text_edit_string(edit), edit.cursor, font_id)
	if caret_x_px - edit.scroll_x_px > inner_w_px - 2 * scale {
		edit.scroll_x_px = caret_x_px - (inner_w_px - 2 * scale)
	} else if caret_x_px - edit.scroll_x_px < 0 {
		edit.scroll_x_px = caret_x_px
	}
	edit.scroll_x_px = max(edit.scroll_x_px, 0)

	ui.text_input_active    = true
	ui.text_input_pos_px    = { sig.prev_rect.x_px + pad_x_lp * scale + caret_x_px - edit.scroll_x_px, sig.prev_rect.y_px }
	ui.text_input_height_px = sig.prev_rect.height_px

	res.text = ui_text_edit_string(edit)
	return res
}

// Tab goes on from here, not from the top (see `focus_anchor_id`).
@(private = "file")
ui_text_edit_release :: proc(ui: ^UI_State, id: base.Id, res: ^UI_Text_Edit_Result) {
	res.editing        = false
	res.text           = ui_text_edit_string(&ui.text_edit)
	ui.text_edit.id    = base.ID_NIL
	ui.focus_id        = base.ID_NIL
	ui.focus_anchor_id = id
}
