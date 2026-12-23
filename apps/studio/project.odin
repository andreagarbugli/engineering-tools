package main

import "core:encoding/json"
import "core:fmt"
import "core:hash/xxhash"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"

import "../../framework/base"
import "../../framework/platform"
import "../../framework/ui"
import "../../framework/kit"
import "../../framework/app"

// =================================================================================================
// Project file: JSON with a line per stream and per line of script, so git shows what changed
// =================================================================================================

PROJECT_FORMAT    :: "haze-project"
PROJECT_VERSION   :: u32(1) // Raise it when an older Haze would read the file wrongly
PROJECT_EXTENSION :: "haze"

Project_Header :: struct {
	format:  string,
	version: u32,
}

Project_File :: struct {
	script:  []string,
	notes:   []string,
	streams: []Stream_Record,
}

Stream_Record :: struct {
	id:              u32, // The slot: stays the same when others come and go
	name:            string,
	period_us:       u32,
	max_frame_bytes: u32,
	pcp:             u32,
	jitter_ms:       f32,
	shaper:          TSN_Shaper_Kind,
	enabled:         bool,
}

Project_State :: struct {
	path:            base.Text_Buf(platform.PATH_MAX), // "" = never saved
	saved_revisions: [3]u64,                           // Model, script, notes
	saved_hash:      u64,                              // Of the text that project_write makes
}

stream_from_record :: proc(record: ^Stream_Record) -> TSN_Stream {
	return {
		name            = base.text_buf_make(64, record.name),
		period_us       = record.period_us,
		max_frame_bytes = record.max_frame_bytes,
		pcp             = record.pcp,
		jitter_ms       = record.jitter_ms,
		shaper          = record.shaper,
		enabled         = record.enabled,
	}
}

project_revisions :: proc(state: ^App_State) -> [3]u64 {
	return {state.model.revision, state.script_editor.buf.revision, state.notes_editor.buf.revision}
}

project_name :: proc(state: ^App_State) -> string {
	path := base.text_buf_str(&state.project.path)
	return filepath.stem(path) if len(path) > 0 else "Untitled"
}

@(require_results)
project_write :: proc(state: ^App_State, allocator: mem.Allocator) -> (data: []u8, ok: bool) {
	out := strings.builder_make(0, 1 << 20, allocator)
	fmt.sbprintf(&out, "{{\n\"format\": \"%s\",\n\"version\": %d,\n", PROJECT_FORMAT, PROJECT_VERSION)
	project_write_lines(&out, "script", &state.script_editor.buf)
	project_write_lines(&out, "notes", &state.notes_editor.buf)

	strings.write_string(&out, "\"streams\": [")
	separator := "\n"
	for &slot, slot_idx in state.model.streams {
		if !slot.occupied do continue
		stream := &slot.data
		record := Stream_Record {
			id              = u32(slot_idx),
			name            = base.text_buf_str(&stream.name),
			period_us       = stream.period_us,
			max_frame_bytes = stream.max_frame_bytes,
			pcp             = stream.pcp,
			jitter_ms       = stream.jitter_ms,
			shaper          = stream.shaper,
			enabled         = stream.enabled,
		}
		strings.write_string(&out, separator)
		if json.marshal_to_builder(&out, record, {use_enum_names = true}) != nil do return nil, false
		separator = ",\n"
	}
	strings.write_string(&out, "\n]\n}\n")
	return out.buf[:], true
}

@(private = "file")
project_write_lines :: proc(out: ^strings.Builder, key: string, buf: ^base.Text_Buffer) {
	fmt.sbprintf(out, "\"%s\": [", key)
	for line_idx in 0 ..< base.text_buffer_line_count(buf) {
		start_byte, end_byte := base.text_buffer_line_range(buf, line_idx)
		strings.write_string(out, ",\n" if line_idx > 0 else "\n")
		_ = json.marshal_to_builder(out, base.text_buffer_view_range(buf, start_byte, end_byte))
	}
	strings.write_string(out, "\n],\n")
}

// Checks everything before the open project is touched. `problem` is for the user, "" = fine.
@(require_results)
project_read :: proc(data: []u8, stream_capacity: int, allocator: mem.Allocator) -> (file: Project_File, problem: string) {
	header: Project_Header
	if json.unmarshal(data, &header, allocator = allocator) != nil || header.format != PROJECT_FORMAT {
		return {}, "It is not a Haze project, or it is damaged."
	}
	if header.version > PROJECT_VERSION do return {}, "It was made by a newer version of Haze."
	if err := json.unmarshal(data, &file, allocator = allocator); err != nil {
		if wrong, is_value := err.(json.Unsupported_Type_Error); is_value {
			return {}, fmt.tprintf("The value of \"%s\" in line %d is wrong.", wrong.field, wrong.token.pos.line)
		}
		return {}, "It is damaged."
	}

	is_used := make([]bool, stream_capacity, allocator)
	for &record in file.streams {
		if int(record.id) >= stream_capacity do return {}, fmt.tprintf("Stream %d is over the limit of %d.", record.id, stream_capacity)
		if is_used[record.id]                do return {}, fmt.tprintf("Stream %d is in it twice.", record.id)
		if len(record.name) > 64             do return {}, fmt.tprintf("The name of stream %d is too long.", record.id)
		if label := kit.field_out_of_range(stream_from_record(&record)); len(label) > 0 {
			return {}, fmt.tprintf("The \"%s\" of stream %d is outside its limits.", label, record.id)
		}
		is_used[record.id] = true
	}
	return file, ""
}

project_set :: proc(state: ^App_State, file: Project_File, path: string, allocator: mem.Allocator) {
	model_load(&state.model, file.streams)
	kit.code_editor_set_text(&state.script_editor, strings.join(file.script, "\n", allocator))
	kit.code_editor_set_text(&state.notes_editor, strings.join(file.notes, "\n", allocator))
	// Not the hash of the file: git or an editor may have changed its line endings.
	data, _ := project_write(state, allocator)
	project_mark_saved(state, path, data)
}

project_mark_saved :: proc(state: ^App_State, path: string, data: []u8) {
	state.project.path            = base.text_buf_make(platform.PATH_MAX, path)
	state.project.saved_revisions = project_revisions(state)
	state.project.saved_hash      = xxhash.XXH3_64(data)
}

// =================================================================================================
// Open, save, leave. All of it between frames: the file dialogs block.
// =================================================================================================

Studio_Leave :: enum u8 {
	None,
	Exit,
	New,
	Open,
}

Studio_Answer :: enum u8 {
	None,
	Save,
	Discard,
}

studio_save :: proc(state: ^App_State, ask_path := false) -> (ok: bool) {
	path := strings.clone(base.text_buf_str(&state.project.path), context.temp_allocator) // project_mark_saved writes that buffer
	if ask_path || len(path) == 0 {
		path = platform.file_dialog(&state.host.os, state.host.window, .Save, "Haze project", PROJECT_EXTENSION, path)
		if len(path) == 0 do return false // Cancelled
	}
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	data, written := project_write(state, virtual.arena_allocator(&arena))
	if !written {
		studio_show_problem(state, "Cannot save", "A value in it is not a number.")
		return false
	}
	if err := platform.replace_file(path, data); err != nil {
		reason := "The folder does not exist." if err == os.General_Error.Not_Exist else os.error_string(err)
		studio_show_problem(state, fmt.tprintf("Cannot save %s", filepath.base(path)), reason)
		return false
	}
	project_mark_saved(state, path, data)
	return true
}

studio_open :: proc(state: ^App_State, path: string) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)
	title     := fmt.tprintf("Cannot open %s", filepath.base(path))
	if len(path) > platform.PATH_MAX {
		studio_show_problem(state, title, "Its path is too long.")
		return
	}
	data, err := os.read_entire_file(path, allocator)
	if err != nil {
		studio_show_problem(state, title, os.error_string(err))
		return
	}
	file, problem := project_read(data, len(state.model.streams), allocator)
	if len(problem) > 0 {
		studio_show_problem(state, title, problem)
		return
	}
	project_set(state, file, path, allocator)
}

// Revisions go up on an undo too, so when they differ the text decides.
studio_has_changes :: proc(state: ^App_State) -> bool {
	if project_revisions(state) == state.project.saved_revisions do return false
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	data, ok := project_write(state, virtual.arena_allocator(&arena))
	return !ok || xxhash.XXH3_64(data) != state.project.saved_hash
}

// Asks first when something would be lost.
studio_leave :: proc(state: ^App_State, leave: Studio_Leave) {
	state.leaving = leave
	if !studio_has_changes(state) do studio_leave_now(state)
}

studio_leave_now :: proc(state: ^App_State) {
	leave := state.leaving
	state.leaving = .None
	switch leave {
	case .None:
	case .Exit: app.quit(&state.host)
	case .New:  project_set(state, {}, "", context.temp_allocator)
	case .Open:
		path := platform.file_dialog(&state.host.os, state.host.window, .Open, "Haze project", PROJECT_EXTENSION, "")
		if len(path) > 0 do studio_open(state, path)
	}
}

studio_take_answer :: proc(state: ^App_State) {
	answer := state.answer
	state.answer = .None
	if answer == .None || (answer == .Save && !studio_save(state)) do return // Not saved: the question stays
	studio_leave_now(state)
	app.request_redraw(&state.host)
}

studio_show_problem :: proc(state: ^App_State, title, text: string) {
	state.problem_title = base.text_buf_make(128, title)
	state.problem       = base.text_buf_make(256, text)
	app.request_redraw(&state.host)
}

QUESTION_SIZE_LP :: [2]f32{400, 132}

studio_question_panel :: proc(state: ^App_State, k: kit.Kit) {
	has_problem := state.problem.len > 0
	if !has_problem && state.leaving == .None do return
	ctx, t := k.ui, k.theme
	rect   := studio_centered_rect(ctx, QUESTION_SIZE_LP)
	title  := base.text_buf_str(&state.problem_title) if has_problem else fmt.tprintf("Save the changes to %s?", project_name(state))
	text   := base.text_buf_str(&state.problem) if has_problem else "They are lost if you don't."

	closes := false
	if ui.overlay(ctx, rect, {id = "question", pad_lp = {18, 16}, gap_lp = 8, style = kit.style_popover(t), flags = {.Clip_Children}}, modal = true) {
		kit.heading(k, title, t.text_lp[.Body])
		kit.paragraph(k, text, .Secondary)
		kit.spacer(k)
		if kit.row(k, {id = "buttons", width = ui.size_grow(), gap_lp = 8, cross_align = .Center}) {
			kit.spacer(k)
			if has_problem {
				if kit.button(k, "OK", {variant = .Primary}).clicked do closes = true
			} else {
				if kit.button(k, "Save", {variant = .Primary}).clicked do state.answer = .Save
				if kit.button(k, "Don't save").clicked                 do state.answer = .Discard
				if kit.button(k, "Cancel").clicked                     do closes = true
			}
		}
	}
	if base.input_consume_key_press(ctx.events, .Enter) {
		if has_problem do closes = true
		else           do state.answer = .Save
	}
	if base.input_consume_key_press(ctx.events, .Escape) do closes = true
	if closes {
		if has_problem do state.problem = {}
		else           do state.leaving = .None
	}
	if closes || state.answer != .None do ui.request_redraw(ctx)
}
