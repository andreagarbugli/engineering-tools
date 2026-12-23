package main

import "core:fmt"
import "core:time"
import fw "../../framework"
import "../../framework/base"
import "../../framework/ui"

// =================================================================================================
// Architecture Demo 2: Unidirectional Data Flow + POD Command Queue + Branching Undo_Tree
// Build & run: `.\build.bat arch_2`, then `build\debug\arch\arch_2_commands.exe`
// =================================================================================================

CMD_QUEUE_CAP :: 32
LOG_CAP       :: 8
UNDO_CAP      :: 256
UNDO_JOIN_MS  :: 500 // A slider drag is one undo step, not one per mouse move

// Pure domain document (zero UI imports; could live in a separate headless `model` package).
Link_Doc :: struct {
	generation:    u64,
	mtu_bytes:     u32,
	bandwidth_mb:  u32,
	jitter_us:     u32,
	redundancy_on: bool,
}

// Reversible POD commands (every mutation captures both `before` and `after` for O(1) undo/redo).
Cmd_Set_Mtu        :: struct { before, after: u32 }
Cmd_Set_Bandwidth  :: struct { before, after: u32 }
Cmd_Set_Jitter     :: struct { before, after: u32 }
Cmd_Set_Redundancy :: struct { before, after: bool }
Cmd_Apply_Preset   :: struct { before, after: Link_Doc, label: string }

Link_Cmd :: union {
	Cmd_Set_Mtu,
	Cmd_Set_Bandwidth,
	Cmd_Set_Jitter,
	Cmd_Set_Redundancy,
	Cmd_Apply_Preset,
}

Cmd_Queue :: struct {
	items: [CMD_QUEUE_CAP]Link_Cmd,
	count: int,
}

cmd_push :: proc(queue: ^Cmd_Queue, cmd: Link_Cmd) {
	if queue.count < CMD_QUEUE_CAP {
		queue.items[queue.count] = cmd
		queue.count += 1
	}
}

// Single deterministic reducer: `forward = true` applies `after`; `forward = false` restores `before`.
doc_reduce :: proc(doc: ^Link_Doc, cmd: Link_Cmd, forward: bool) {
	switch c in cmd {
	case Cmd_Set_Mtu:        doc.mtu_bytes     = c.after if forward else c.before
	case Cmd_Set_Bandwidth:  doc.bandwidth_mb  = c.after if forward else c.before
	case Cmd_Set_Jitter:     doc.jitter_us     = c.after if forward else c.before
	case Cmd_Set_Redundancy: doc.redundancy_on = c.after if forward else c.before
	case Cmd_Apply_Preset:
		gen := doc.generation
		doc^ = c.after if forward else c.before
		doc.generation = gen
	}
	doc.generation += 1
}

// Joins a quick change of the same slider into the last step. A step with later ones after it never changes.
doc_commit :: proc(undo: ^base.Undo_Tree(Link_Cmd), cmd: Link_Cmd, now_ms: f64) -> (joined: bool) {
	last, is_leaf := base.undo_tree_peek_leaf(undo)
	if is_leaf && now_ms - last.timestamp_ms <= UNDO_JOIN_MS {
		#partial switch &old in last.payload {
		case Cmd_Set_Mtu:       if new, same := cmd.(Cmd_Set_Mtu); same       { old.after = new.after; joined = true }
		case Cmd_Set_Bandwidth: if new, same := cmd.(Cmd_Set_Bandwidth); same { old.after = new.after; joined = true }
		case Cmd_Set_Jitter:    if new, same := cmd.(Cmd_Set_Jitter); same    { old.after = new.after; joined = true }
		}
	}
	if joined {
		last.timestamp_ms = now_ms
	} else {
		_ = base.undo_tree_push(undo, cmd, now_ms)
	}
	return joined
}

cmd_describe :: proc(cmd: Link_Cmd) -> string {
	switch c in cmd {
	case Cmd_Set_Mtu:        return fmt.tprintf("Set MTU %d -> %d B", c.before, c.after)
	case Cmd_Set_Bandwidth:  return fmt.tprintf("Set BW %d -> %d Mbps", c.before, c.after)
	case Cmd_Set_Jitter:     return fmt.tprintf("Set Jitter %d -> %d us", c.before, c.after)
	case Cmd_Set_Redundancy: return fmt.tprintf("Redundancy %v -> %v", c.before, c.after)
	case Cmd_Apply_Preset:   return fmt.tprintf("Preset '%s'", c.label)
	}
	return "Unknown"
}

App_State :: struct {
	doc:       Link_Doc,
	undo:      base.Undo_Tree(Link_Cmd),
	queue:     Cmd_Queue,
	log_ring:  [LOG_CAP]base.Text_Buf(64),
	log_count: int,
	start:     time.Tick,
}

log_push :: proc(state: ^App_State, text: string) {
	entry := base.text_buf_make(64, text)
	if state.log_count < LOG_CAP {
		state.log_ring[state.log_count] = entry
		state.log_count += 1
	} else {
		for idx in 0 ..< LOG_CAP - 1 do state.log_ring[idx] = state.log_ring[idx + 1]
		state.log_ring[LOG_CAP - 1] = entry
	}
}

// Read-only UI projection: widgets NEVER mutate `doc`; they only enqueue POD commands!
draw_ui :: proc(kit: fw.UI_Kit, doc: ^Link_Doc, undo: ^base.Undo_Tree(Link_Cmd), state: ^App_State) -> (want_undo, want_redo: bool) {
	if fw.kit_col(kit, { id = "root", width = ui.size_grow(), height = ui.size_grow(), pad_lp = { 18, 16 }, gap_lp = 12 }) {
		if fw.kit_row(kit, { id = "hdr", width = ui.size_grow(), gap_lp = 8, cross_align = .Center }) {
			fw.kit_heading(kit, "2. Unidirectional Data Flow + POD Command Queue + Undo Tree", 15.0)
			fw.kit_spacer(kit)
			fw.kit_badge(kit, fmt.tprintf("gen=%d", doc.generation), .Accent)
			fw.kit_badge(kit, fmt.tprintf("commits=%d head=%d", undo.count - 1, undo.head), .Neutral)
		}
		fw.kit_paragraph(kit, "UI treats Document as read-only and only pushes POD commands. Try editing, hitting Undo (Ctrl+Z), then editing again: the old branch stays in the Undo_Tree. A slider drag is one step. Only when all 256 steps are used, the oldest ones and the other branches go.", .Secondary)

		if fw.kit_row(kit, { id = "toolbar", width = ui.size_grow(), gap_lp = 8, cross_align = .Center, flags = { .Wrap_Children } }) {
			want_undo = fw.kit_button(kit, "Undo (Ctrl+Z)", { disabled = !base.undo_tree_can_undo(undo), size = .Sm }).clicked
			want_redo = fw.kit_button(kit, "Redo (Ctrl+Y)", { disabled = !base.undo_tree_can_redo(undo), size = .Sm }).clicked
			if fw.kit_button(kit, "Preset: Fast 1G", { variant = .Primary, size = .Sm }).clicked {
				cmd_push(&state.queue, Cmd_Apply_Preset{ before = doc^, after = { mtu_bytes = 1500, bandwidth_mb = 1000, jitter_us = 25, redundancy_on = true }, label = "Fast 1G" })
			}
			if fw.kit_button(kit, "Preset: Low-Power", { size = .Sm }).clicked {
				cmd_push(&state.queue, Cmd_Apply_Preset{ before = doc^, after = { mtu_bytes = 512, bandwidth_mb = 100, jitter_us = 400, redundancy_on = false }, label = "Low-Power" })
			}
		}

		if fw.kit_row(kit, { id = "body", width = ui.size_grow(), gap_lp = 12 }) {
			if fw.kit_card(kit, { id = "editor", width = ui.size_grow(), pad_lp = { 14, 12 }, gap_lp = 10 }) {
				fw.kit_heading(kit, "Read-Only Projection -> Command Queue", 13.0)
				mtu := doc.mtu_bytes
				if fw.kit_slider(kit, "mtu", &mtu, u32(256), u32(9000), "MTU %d B") {
					cmd_push(&state.queue, Cmd_Set_Mtu{ before = doc.mtu_bytes, after = mtu })
				}
				bw := doc.bandwidth_mb
				if fw.kit_slider(kit, "bw", &bw, u32(10), u32(10000), "BW %d Mbps") {
					cmd_push(&state.queue, Cmd_Set_Bandwidth{ before = doc.bandwidth_mb, after = bw })
				}
				jit := doc.jitter_us
				if fw.kit_slider(kit, "jit", &jit, u32(5), u32(1000), "Jitter %d us") {
					cmd_push(&state.queue, Cmd_Set_Jitter{ before = doc.jitter_us, after = jit })
				}
				red := doc.redundancy_on
				if fw.kit_switch(kit, "802.1CB Frame Replication (Redundancy)", &red).clicked {
					cmd_push(&state.queue, Cmd_Set_Redundancy{ before = doc.redundancy_on, after = red })
				}
			}

			if fw.kit_card(kit, { id = "log", width = ui.size_grow(), pad_lp = { 14, 12 }, gap_lp = 6 }) {
				fw.kit_heading(kit, "Recent Reducer Events (Deterministic)", 13.0)
				if state.log_count == 0 {
					fw.kit_mono(kit, "(no commands yet — drag a slider or click a preset)", .Dim, 11.5)
				}
				for idx in 0 ..< state.log_count {
					fw.kit_mono(kit, base.text_buf_str(&state.log_ring[idx]), .Secondary, 11.5)
				}
			}
		}
	}
	return want_undo, want_redo
}

arch_frame :: proc(host: ^fw.App, state: ^App_State) {
	state.queue.count = 0

	key_undo := base.input_consume_key_press(&host.os.events, .Z, { .Ctrl })
	key_redo := base.input_consume_key_press(&host.os.events, .Y, { .Ctrl })
	btn_undo, btn_redo := draw_ui(fw.app_kit(host), &state.doc, &state.undo, state)

	// Drain phase: all mutations happen in one deterministic place after UI projection!
	now_ms := time.duration_milliseconds(time.tick_diff(state.start, time.tick_now()))
	for idx in 0 ..< state.queue.count {
		cmd := state.queue.items[idx]
		doc_reduce(&state.doc, cmd, true)
		if doc_commit(&state.undo, cmd, now_ms) && state.log_count > 0 do state.log_count -= 1 // Its line grows with it
		log_push(state, fmt.tprintf("DO   %s", cmd_describe(state.undo.nodes[state.undo.head].payload)))
	}
	if key_undo || btn_undo {
		if node, ok := base.undo_tree_step_undo(&state.undo); ok {
			doc_reduce(&state.doc, node.payload, false)
			log_push(state, fmt.tprintf("UNDO %s", cmd_describe(node.payload)))
		}
	}
	if key_redo || btn_redo {
		if node, ok := base.undo_tree_step_redo(&state.undo); ok {
			doc_reduce(&state.doc, node.payload, true)
			log_push(state, fmt.tprintf("REDO %s", cmd_describe(node.payload)))
		}
	}
}

main :: proc() {
	host: fw.App
	if !fw.app_init(&host, { width = ui.size_lp(960), height = ui.size_lp(460), title = "Arch 2 — Unidirectional Commands & Undo Tree", options = { .Quit_On_Escape } }) {
		return
	}
	defer fw.app_shutdown(&host)

	state := App_State{
		doc   = { generation = 1, mtu_bytes = 1500, bandwidth_mb = 1000, jitter_us = 50, redundancy_on = true },
		start = time.tick_now(),
	}
	base.undo_tree_init(&state.undo, UNDO_CAP)
	defer base.undo_tree_shutdown(&state.undo)

	fw.app_run(&host, &state, arch_frame)
}
