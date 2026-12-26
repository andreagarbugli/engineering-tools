package main

import "core:bytes"
import "core:fmt"
import "core:hash"
import "core:math"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "../../framework/base"
import "../../framework/ui"
import "../../framework/kit"
import "../../framework/app"
import "../../framework/platform"

// =================================================================================================
// Architecture Demo 8: Separate Process (File In, Pipe Out, Crash and Hang Isolation)
// Build & run: `.\build.bat arch_8`, then `build\debug\arch\arch_8_separate_process.exe`
// =================================================================================================
// The editor changes a conveyor program, a second process runs it. That one may crash or hang, the editor stays.
//
//   Editor -> runtime   A file, replaced as a whole. The same file you would ship: it also runs without the editor
//   Runtime -> editor   A pipe with lines of text: `@...` is a report, anything else goes to the log, also a crash message
//   The end             The pipe closes when the runtime ends, however it ends. So nobody has to ask again and again
//
// This is one exe with two roles, chosen by the command line. apps/demo_engine does the same with two programs.

RUNTIME_FLAG      :: "--runtime"
PACK_FILE         :: "arch_8_program.pack"
PACK_MAGIC        :: u32(0x54_4C_45_42) // "BELT"
PACK_VERSION      :: u32(1)
BELT_M            :: f32(4)
TICK_MS           :: 10
WATCH_EVERY_TICKS :: 5
SAVE_EVERY_MS     :: 100  // While a slider is dragged
SILENT_MS         :: 1000 // Without a report for so long: it hangs
PIPE_BYTES_MAX    :: 4096
MESSAGE_COUNT_MAX :: 256 // Power of 2
LOG_LINE_COUNT    :: 64  // Power of 2
LOG_LINE_SHOWN    :: 8
LOG_TEXT_MAX      :: 256 // A crash message begins with a long path

Fault :: enum u32 { None, Bad_Index, Endless_Loop }

// The document. `revision` tells which edit the runtime is working with.
Program :: struct {
	revision:    u32,
	speed_m_s:   f32,
	box_count:   i32,
	fault:       Fault,
}

Pack :: struct {
	magic:    u32,
	version:  u32,
	checksum: u32,
	program:  Program,
}
#assert(size_of(Pack) == 28)

Report :: struct {
	revision: u32,
	offset_m: f32,
}

@(require_results)
pack_write :: proc(path: string, program: Program) -> os.Error {
	pack := Pack{ magic = PACK_MAGIC, version = PACK_VERSION, program = program }
	pack.checksum = hash.crc32(mem.ptr_to_bytes(&pack.program))
	return platform.replace_file(path, mem.ptr_to_bytes(&pack)) // A reader sees the old file or the new one, never half of it
}

// A file from outside: check everything before using it.
@(require_results)
pack_read :: proc(path: string) -> (program: Program, ok: bool) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) != size_of(Pack) do return {}, false
	pack: Pack
	mem.copy(&pack, raw_data(data), size_of(Pack))
	if pack.magic != PACK_MAGIC || pack.version != PACK_VERSION        do return {}, false
	if pack.checksum != hash.crc32(mem.ptr_to_bytes(&pack.program))    do return {}, false
	if pack.program.fault > max(Fault) || pack.program.box_count < 0   do return {}, false
	return pack.program, true
}

// =================================================================================================
// The runtime: no window, no UI. It ends with the editor that started it
// =================================================================================================

runtime_main :: proc(path: string) {
	say :: proc(format: string, args: ..any) { _, _ = os.write_string(os.stdout, fmt.tprintf(format, ..args)) }

	program:  Program
	loaded:   time.Time
	offset_m: f32
	clock    := time.tick_now()
	// NOTE(garbu): a broken pipe does not tell, because Windows gives the child a copy of both ends.
	// On Linux ask whether get_ppid() has changed: process_wait works for children only.
	editor, editor_err := os.process_open(os.get_ppid())
	say("Runtime %d started\n", os.get_pid())

	for tick := 0; ; tick += 1 {
		free_all(context.temp_allocator)
		if tick % WATCH_EVERY_TICKS == 0 {
			if editor_err == nil {
				if _, err := os.process_wait(editor, 0); err != os.General_Error.Timeout do return // The editor is gone
			}
			if written, err := os.last_write_time_by_name(path); err == nil && written != loaded {
				loaded = written // Also a bad file: complain once, keep the old program
				if next, ok := pack_read(path); ok {
					program = next
				} else {
					say("The program file is damaged, revision %d goes on\n", program.revision)
				}
			}
		}

		dt_s     := f32(time.duration_seconds(time.tick_lap_time(&clock)))
		offset_m  = math.mod(offset_m + program.speed_m_s * min(dt_s, 0.1), BELT_M)
		say("@%d %.4f\n", program.revision, offset_m)

		switch program.fault {
		case .None:
		case .Bad_Index:
			box_kg := [4]f32{ 1.2, 0.8, 2.0, 1.1 }
			say("Box weighs %.1f kg\n", box_kg[program.box_count + 4])
		case .Endless_Loop:
			for do sync.cpu_relax()
		}
		time.sleep(TICK_MS * time.Millisecond)
	}
}

// =================================================================================================
// The editor's side of the runtime
// =================================================================================================

Phase :: enum u8 { Stopped, Running, Ended }

Message_Kind :: enum u8 { Report, Log, Pipe_Closed }

Message :: struct {
	kind:   Message_Kind,
	report: Report,
	text:   base.Text_Buf(LOG_TEXT_MAX),
}

App_State :: struct {
	host:         ^app.App,
	pack_path:    string,
	program:      Program,
	saved:        Program,
	saved_at:     time.Tick,

	phase:        Phase,
	is_stopping:  bool,       // The user wanted it to end
	process:      os.Process, // Main thread only
	pipe:         ^os.File,   // The reader's while it runs
	reader:       ^thread.Thread,
	messages:     base.SPSC_Ring(Message, MESSAGE_COUNT_MAX),

	report:       Report,
	report_at:    time.Tick,
	exit_code:    int,
	log:          [LOG_LINE_COUNT]base.Text_Buf(LOG_TEXT_MAX),
	log_count:    int,
}

log_line :: proc(state: ^App_State, format: string, args: ..any) {
	text := fmt.tprintf(format, ..args)
	state.log[state.log_count & (LOG_LINE_COUNT - 1)] = base.text_buf_make(LOG_TEXT_MAX, text[:min(len(text), LOG_TEXT_MAX)])
	state.log_count += 1
}

@(require_results)
report_parse :: proc(line: string) -> (report: Report, ok: bool) {
	if !strings.has_prefix(line, "@") do return {}, false
	space       := strings.index_byte(line, ' ')
	if space < 0 do return {}, false
	revision    := strconv.parse_uint(line[1:space], 10) or_return
	offset_m    := strconv.parse_f32(line[space + 1:]) or_return
	return { u32(revision), offset_m }, true
}

// Sleeps in `read` until the runtime says something. One thread per runtime, it ends with it.
reader_proc :: proc(thr: ^thread.Thread) {
	state := cast(^App_State)thr.data
	// The next report comes soon, so a full ring may lose one. Anything else must arrive.
	send :: proc(state: ^App_State, message: Message) {
		for !base.spsc_push(&state.messages, message) {
			if message.kind == .Report do return
			time.sleep(time.Millisecond)
		}
	}

	buffer: [PIPE_BYTES_MAX]u8
	used := 0
	for {
		count, err := os.read(state.pipe, buffer[used:])
		if err != nil || count <= 0 do break
		used += count
		// One read may bring half a line or many
		start := 0
		for start < used {
			length := bytes.index_byte(buffer[start:used], '\n')
			if length < 0 do break
			line   := strings.trim_space(string(buffer[start:][:length]))
			start  += length + 1
			if report, ok := report_parse(line); ok {
				send(state, { kind = .Report, report = report })
			} else if line != "" {
				send(state, { kind = .Log, text = base.text_buf_make(LOG_TEXT_MAX, line[:min(len(line), LOG_TEXT_MAX)]) })
			}
		}
		if start == 0 && used == len(buffer) do start = used // No line is that long
		copy(buffer[:], buffer[start:used])
		used -= start
		app.wake(state.host)
	}
	send(state, { kind = .Pipe_Closed })
	app.wake(state.host)
}

runtime_start :: proc(state: ^App_State) {
	assert(state.phase != .Running)
	exe, exe_err := os.get_executable_path(context.temp_allocator)
	if exe_err != nil do return
	read_end, write_end, pipe_err := os.pipe()
	if pipe_err != nil {
		log_line(state, "No pipe: %s", os.error_string(pipe_err))
		return
	}
	defer os.close(write_end) // The runtime has its own copy. With ours open the pipe would never close

	process, err := os.process_start({ command = { exe, RUNTIME_FLAG, state.pack_path }, stdout = write_end, stderr = write_end })
	if err != nil {
		log_line(state, "The runtime did not start: %s", os.error_string(err))
		os.close(read_end)
		return
	}
	state.phase, state.is_stopping      = .Running, false
	state.process, state.pipe           = process, read_end
	state.report, state.report_at       = {}, time.tick_now()
	state.reader      = thread.create(reader_proc)
	state.reader.data = state
	thread.start(state.reader)
}

// It has nothing of its own to save, so it needs no polite way. The rest happens when the pipe closes.
runtime_stop :: proc(state: ^App_State) {
	if state.phase != .Running do return
	state.is_stopping = true
	_ = os.process_kill(state.process)
}

runtime_take :: proc(state: ^App_State) {
	for _ in 0 ..< MESSAGE_COUNT_MAX {
		message := base.spsc_pop(&state.messages) or_break
		switch message.kind {
		case .Report:
			state.report, state.report_at = message.report, time.tick_now()
		case .Log:
			log_line(state, "%s", base.text_buf_str(&message.text))
		case .Pipe_Closed:
			thread.join(state.reader)
			thread.destroy(state.reader)
			os.close(state.pipe)
			result, err := os.process_wait(state.process, SILENT_MS * time.Millisecond)
			if err == os.General_Error.Timeout { // It has closed its output but goes on
				_ = os.process_kill(state.process)
				result, _ = os.process_wait(state.process)
			}
			state.phase, state.exit_code = .Stopped if state.is_stopping else .Ended, result.exit_code
			if state.is_stopping do log_line(state, "Stopped")
			else                 do log_line(state, "Ended by itself with code 0x%X", u32(result.exit_code))
		}
	}
}

// A slider gives a new value per frame, the disk does not need them all. A failed write is tried again.
program_save :: proc(state: ^App_State, k: kit.Kit) {
	if state.program == state.saved do return
	if waited_ms := time.duration_milliseconds(time.tick_since(state.saved_at)); waited_ms < SAVE_EVERY_MS {
		ui.request_wakeup_ms(k.ui, u32(SAVE_EVERY_MS - waited_ms) + 1)
		return
	}
	next          := state.program
	next.revision  = state.saved.revision + 1
	state.saved_at = time.tick_now()
	if err := pack_write(state.pack_path, next); err != nil {
		log_line(state, "Cannot write the program: %s", os.error_string(err))
		ui.request_wakeup_ms(k.ui, SAVE_EVERY_MS)
		return
	}
	state.program, state.saved = next, next
	ui.request_redraw(k.ui) // Shows the new revision
}

// =================================================================================================
// The window
// =================================================================================================

belt_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
	state := cast(^App_State)user_data
	theme := &state.host.theme
	clip  := ui.canvas_clip_px(box)
	rect  := box.rect
	y     := rect.y_px + rect.height_px * 0.7
	ui.draw_line(ctx, { rect.x_px, y }, { rect.x_px + rect.width_px, y }, 4 * ctx.dpi_scale, theme.dim, clip)
	size_px := 26 * ctx.dpi_scale
	for idx in 0 ..< state.program.box_count {
		at_m := math.mod(state.report.offset_m + f32(idx) * BELT_M / f32(state.program.box_count), BELT_M)
		x    := rect.x_px + rect.width_px * at_m / BELT_M
		ui.draw_line(ctx, { x, y - 2 * ctx.dpi_scale - size_px }, { x, y - 2 * ctx.dpi_scale }, size_px, theme.lime if state.phase == .Running else theme.dim, clip)
	}
}

arch_frame :: proc(host: ^app.App, state: ^App_State, k: kit.Kit) {
	runtime_take(state)
	program   := &state.program
	silent_ms := time.duration_milliseconds(time.tick_since(state.report_at))
	is_silent := state.phase == .Running && silent_ms > SILENT_MS
	// Whoever hangs wakes nobody: look by ourselves
	if state.phase == .Running do ui.request_wakeup_ms(k.ui, SILENT_MS / 2)

	if kit.col(k, { id = "root", width = ui.size_grow(), height = ui.size_grow(), pad_lp = { 18, 16 }, gap_lp = 12 }) {
		if kit.row(k, { id = "hdr", width = ui.size_grow(), gap_lp = 8, cross_align = .Center }) {
			kit.heading(k, "8. Separate Process: File In, Pipe Out", 15.0)
			kit.spacer(k)
			switch {
			case is_silent:               kit.badge(k, fmt.tprintf("HANGS, silent for %.0f s", silent_ms / 1000), .Danger)
			case state.phase == .Running: kit.badge(k, fmt.tprintf("RUNNING as process %d", state.process.pid), .Success)
			case state.phase == .Ended:   kit.badge(k, fmt.tprintf("CRASHED, code 0x%X", u32(state.exit_code)), .Danger)
			case:                         kit.badge(k, "STOPPED", .Neutral)
			}
			kit.badge(k, fmt.tprintf("edited %d, running %d", state.saved.revision, state.report.revision), .Neutral)
		}
		kit.paragraph(k, "Drag the speed while it runs: the runtime sees the new file and goes on where it was. Then let it crash or hang. The editor keeps working, shows the last words, and starts it again.", .Secondary)

		if kit.row(k, { id = "cols", width = ui.size_grow(), height = ui.size_grow(), gap_lp = 12 }) {
			if kit.card(k, { id = "program", width = ui.size_lp(320), pad_lp = { 14, 12 }, gap_lp = 8 }) {
				kit.heading(k, "Program (Document)", 13.0)
				_ = kit.slider(k, "speed", &program.speed_m_s, f32(0), f32(3), "%.2f m/s")
				_ = kit.slider(k, "boxes", &program.box_count, i32(1), i32(8), "%d boxes")
				fault := int(program.fault)
				if kit.segmented(k, "fault", { "Works", "Crashes", "Hangs" }, &fault) do program.fault = Fault(fault)
				kit.divider(k)
				if state.phase == .Running {
					if kit.button(k, "Stop###run", { variant = .Danger, size = .Sm }).clicked do runtime_stop(state)
				} else {
					// Not while an edit is still on its way to the disk: it would start with the old program
					if kit.button(k, "Start###run", { variant = .Primary, size = .Sm, disabled = state.program != state.saved }).clicked do runtime_start(state)
				}
			}
			if kit.card(k, { id = "view", width = ui.size_grow(), height = ui.size_grow(), pad_lp = { 14, 12 }, gap_lp = 6 }) {
				if ui.box(k.ui, .Row, { id = "belt", flags = { .Clip_Children }, width = ui.size_grow(), height = ui.size_lp(80), custom_draw = belt_draw, custom_draw_data = state }) {}
				kit.heading(k, "What the Runtime Says", 13.0)
				for number in max(state.log_count - LOG_LINE_SHOWN, 0) ..< state.log_count {
					if kit.row(k, { id = fmt.tprintf("log_%d", number), width = ui.size_grow() }) {
						kit.paragraph(k, base.text_buf_str(&state.log[number & (LOG_LINE_COUNT - 1)]), .Secondary)
					}
				}
			}
		}
	}
	program_save(state, k)
}

editor_init :: proc(state: ^App_State, host: ^app.App) {
	state.host    = host
	folder, _    := os.get_executable_directory(context.temp_allocator)
	state.pack_path, _ = filepath.join({ folder, PACK_FILE }, context.allocator)
	state.program = { speed_m_s = 0.8, box_count = 4 }
}

editor_shutdown :: proc(state: ^App_State) {
	runtime_stop(state)
	for state.phase == .Running {
		runtime_take(state)
		time.sleep(time.Millisecond)
	}
	delete(state.pack_path)
}

main :: proc() {
	if len(os.args) == 3 && os.args[1] == RUNTIME_FLAG {
		runtime_main(os.args[2])
		return
	}

	host: app.App
	if !app.init(&host, { width = ui.size_lp(1060), height = ui.size_lp(460), title = "Arch 8 — Separate Process", options = { .Quit_On_Escape } }) {
		return
	}
	defer app.shutdown(&host)

	state := new(App_State)
	defer free(state)
	editor_init(state, &host)
	defer editor_shutdown(state)

	app.run(&host, state, { frame = arch_frame })
}
