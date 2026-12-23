package main

import "core:fmt"
import "core:sync"
import "core:thread"
import "core:time"
import fw "../../framework"
import "../../framework/base"
import "../../framework/ui"

// =================================================================================================
// Architecture Demo 6: All 5 Patterns Combined (Layers + Commands + SoA + Schema UI + Async Worker)
// Build & run: `.\build.bat arch_6`, then `build\debug\arch\arch_6_combined.exe`
// =================================================================================================

LINK_CAP :: 32

Shaper_Kind :: enum u8 { Best_Effort, CBS_Qav, TAS_Qbv }

Link_Handle :: struct { slot: u16, gen: u16 }

// Schema-tagged POD record edited via reflection (`kit_inspect_struct`)
Link_Spec :: struct {
	name:      base.Text_Buf(24) `ui:"Link Name"`,
	shaper:    Shaper_Kind     `ui:"TSN Shaper"`,
	rate_mbps: f32             `ui:"Rate,Mbps,min=1,max=400"`,
	jitter_us: f32             `ui:"Max Jitter,us,min=1,max=500"`,
	enabled:   bool            `ui:"Enabled"`,
}

// LAYER 1: Document — Generational Hot/Cold SoA Table + monotonic `generation`
Link_Doc :: struct {
	generation:  u64,
	alive:       [LINK_CAP]bool,
	gen:         [LINK_CAP]u16,
	rate_mbps:   [LINK_CAP]f32,  // Hot SoA (scanned by solver)
	jitter_us:   [LINK_CAP]f32,  // Hot SoA
	enabled:     [LINK_CAP]bool, // Hot SoA
	shaper:      [LINK_CAP]Shaper_Kind,
	name:        [LINK_CAP]base.Text_Buf(24), // Cold (UI list & inspector only)
	next_serial: int,
}

// LAYER 2: Derived Result (computed lock-free on background thread, tagged by `source_gen`)
Solve_Job :: struct {
	source_gen: u64,
	count:      int,
	rates:      [LINK_CAP]f32,
	jitters:    [LINK_CAP]f32,
}

Solve_Result :: struct {
	source_gen: u64,
	total_mbps: f32,
	tight_warn: int,
	overloaded: bool,
	solve_ms:   f32,
}

// LAYER 3: View State (ticks + active handle; never invalidates Document/Derived!)
View_State :: struct {
	active:       Link_Handle,
	checked_gen:  [LINK_CAP]u16, // Ticked = the generation of the slot, so a tick ends with its link
	only_enabled: bool,
}

// Reversible POD Command Union (Unidirectional Data Flow -> Undo_Tree)
Cmd_Edit_Link   :: struct { slot: u16, before, after: Link_Spec }
Cmd_Spawn_Link  :: struct { slot: u16, spec: Link_Spec }
Cmd_Delete_Link :: struct { slot: u16, spec: Link_Spec }
Studio_Cmd      :: union  { Cmd_Edit_Link, Cmd_Spawn_Link, Cmd_Delete_Link }

Studio_State :: struct {
	host:          ^fw.App,
	doc:           Link_Doc,
	derived:       Solve_Result,
	view:          View_State,
	undo:          base.Undo_Tree(Studio_Cmd),
	queue:         [16]Studio_Cmd,
	queue_count:   int,
	submitted_gen: u64,
	jobs_in:       base.SPSC_Ring(Solve_Job, 8),
	results_out:   base.SPSC_Ring(Solve_Result, 8),
	wake_sema:     sync.Sema,
	quit_flag:     bool,
	start:         time.Tick,
}

doc_read_spec :: proc(doc: ^Link_Doc, slot: u16) -> Link_Spec {
	return { doc.name[slot], doc.shaper[slot], doc.rate_mbps[slot], doc.jitter_us[slot], doc.enabled[slot] }
}

doc_write_spec :: proc(doc: ^Link_Doc, slot: u16, spec: Link_Spec) {
	doc.name[slot]      = spec.name
	doc.shaper[slot]    = spec.shaper
	doc.rate_mbps[slot] = spec.rate_mbps
	doc.jitter_us[slot] = spec.jitter_us
	doc.enabled[slot]   = spec.enabled
}

doc_valid :: proc(doc: ^Link_Doc, h: Link_Handle) -> bool {
	return h.slot > 0 && int(h.slot) < LINK_CAP && doc.alive[h.slot] && doc.gen[h.slot] == h.gen
}

doc_reduce :: proc(doc: ^Link_Doc, cmd: Studio_Cmd, forward: bool) {
	switch c in cmd {
	case Cmd_Edit_Link:
		if doc.alive[c.slot] do doc_write_spec(doc, c.slot, c.after if forward else c.before)
	case Cmd_Spawn_Link:
		if forward {
			doc.alive[c.slot] = true
			doc.gen[c.slot]   = max(doc.gen[c.slot], 1)
			doc_write_spec(doc, c.slot, c.spec)
		} else {
			doc.alive[c.slot] = false
			doc.gen[c.slot]  += 1
		}
	case Cmd_Delete_Link:
		if forward {
			doc.alive[c.slot] = false
			doc.gen[c.slot]  += 1
		} else {
			doc.alive[c.slot] = true
			doc.gen[c.slot]  += 1
			doc_write_spec(doc, c.slot, c.spec)
		}
	}
	doc.generation += 1
}

// Dynamic schema rule: Best_Effort links hide jitter_us!
link_rule_proc :: proc(user_data: rawptr, field_name: string) -> fw.Kit_Field_Rule {
	spec := cast(^Link_Spec)user_data
	if spec.shaper == .Best_Effort && field_name == "jitter_us" {
		return { hidden = true }
	}
	return {}
}

worker_proc :: proc(thr: ^thread.Thread) {
	st := cast(^Studio_State)thr.data
	for {
		sync.sema_wait(&st.wake_sema)
		if sync.atomic_load_explicit(&st.quit_flag, .Acquire) do break
		job, ok := base.spsc_pop(&st.jobs_in)
		if !ok do continue // Already taken with an earlier one
		for {
			newer, nok := base.spsc_pop(&st.jobs_in)
			if !nok do break
			job = newer
		}
		t0 := time.tick_now()
		total: f32 = 0
		warns     := 0
		for idx in 0 ..< job.count {
			total += job.rates[idx]
			if job.jitters[idx] < 40.0 do warns += 1
		}
		res := Solve_Result{
			source_gen = job.source_gen,
			total_mbps = total,
			tight_warn = warns,
			overloaded = total > 1000.0,
			solve_ms   = f32(time.duration_milliseconds(time.tick_diff(t0, time.tick_now()))),
		}
		_ = base.spsc_push(&st.results_out, res)
		fw.app_wake(st.host)
	}
}

studio_frame :: proc(host: ^fw.App, st: ^Studio_State) {
	// 1. Take every result, also an outdated one, or a drag shows none
	for {
		res, ok := base.spsc_pop(&st.results_out)
		if !ok do break
		st.derived = res
	}
	is_outdated := st.derived.source_gen != st.doc.generation

	st.queue_count = 0
	kit      := fw.app_kit(host)
	do_undo  := base.input_consume_key_press(&host.os.events, .Z, { .Ctrl })
	do_redo  := base.input_consume_key_press(&host.os.events, .Y, { .Ctrl })

	// 2. Pure read-only UI projection -> emits POD commands into `st.queue`
	if fw.kit_col(kit, { id = "root", width = ui.size_grow(), height = ui.size_grow(), pad_lp = { 16, 14 }, gap_lp = 10 }) {
		if fw.kit_row(kit, { id = "hdr", width = ui.size_grow(), gap_lp = 8, cross_align = .Center }) {
			fw.kit_heading(kit, "6. All 5 Patterns Combined — Mini Industrial Link Studio", 15.0)
			fw.kit_spacer(kit)
			fw.kit_badge(kit, fmt.tprintf("gen=%d | 1G=%.0f%%%s", st.doc.generation, st.derived.total_mbps * 0.1, "..." if is_outdated else ""), .Danger if st.derived.overloaded else .Success)
			fw.kit_badge(kit, fmt.tprintf("Tight<40us: %d", st.derived.tight_warn), .Warn if st.derived.tight_warn > 0 else .Neutral)
		}

		if fw.kit_row(kit, { id = "bar", width = ui.size_grow(), gap_lp = 8, cross_align = .Center, flags = { .Wrap_Children } }) {
			if fw.kit_button(kit, "+ Add Link", { variant = .Primary, size = .Sm }).clicked {
				for slot in u16(1) ..< u16(LINK_CAP) {
					if !st.doc.alive[slot] {
						st.doc.next_serial += 1
						spec := Link_Spec{ base.text_buf_make(24, fmt.tprintf("Axis_Link_%02d", st.doc.next_serial)), .TAS_Qbv, 140, 25, true }
						if st.queue_count < len(st.queue) {
							st.queue[st.queue_count] = Cmd_Spawn_Link{ slot = slot, spec = spec }
							st.queue_count += 1
						}
						st.view.active = { slot = slot, gen = max(st.doc.gen[slot], 1) }
						break
					}
				}
			}
			if fw.kit_button(kit, "Delete Active", { disabled = !doc_valid(&st.doc, st.view.active), variant = .Danger, size = .Sm }).clicked {
				slot := st.view.active.slot
				if st.queue_count < len(st.queue) {
					st.queue[st.queue_count] = Cmd_Delete_Link{ slot = slot, spec = doc_read_spec(&st.doc, slot) }
					st.queue_count += 1
				}
			}
			if fw.kit_button(kit, "Undo", { disabled = !base.undo_tree_can_undo(&st.undo), size = .Sm }).clicked do do_undo = true
			if fw.kit_button(kit, "Redo", { disabled = !base.undo_tree_can_redo(&st.undo), size = .Sm }).clicked do do_redo = true
			fw.kit_switch(kit, "Enabled Only (View)", &st.view.only_enabled)
		}

		if fw.kit_row(kit, { id = "body", width = ui.size_grow(), height = ui.size_grow(), gap_lp = 12 }) {
			// Left: Generational Hot/Cold Table with View Filter & Checkboxes
			if fw.kit_card(kit, { id = "list", width = ui.size_grow(), height = ui.size_grow(), pad_lp = { 12, 10 }, gap_lp = 6, flags = { .Scroll_Y } }) {
				fw.kit_heading(kit, "Links (Hot/Cold SoA)", 13.0)
				for slot in u16(1) ..< u16(LINK_CAP) {
					if !st.doc.alive[slot] || (st.view.only_enabled && !st.doc.enabled[slot]) do continue
					is_act := st.view.active.slot == slot && st.view.active.gen == st.doc.gen[slot]
					chk    := st.view.checked_gen[slot] == st.doc.gen[slot]
					if fw.kit_row(kit, { id = fmt.tprintf("r_%d", slot), width = ui.size_grow(), gap_lp = 8, cross_align = .Center }) {
						if fw.kit_checkbox(kit, fmt.tprintf("##c_%d", slot), &chk).clicked {
							st.view.checked_gen[slot] = st.doc.gen[slot] if chk else 0
						}
						lbl := fmt.tprintf("%s###b_%d", base.text_buf_str(&st.doc.name[slot]), slot)
						if fw.kit_button(kit, lbl, { variant = .Ghost, size = .Sm, selected = is_act }).clicked {
							st.view.active = { slot = slot, gen = st.doc.gen[slot] }
						}
						fw.kit_spacer(kit)
						fw.kit_mono_f(kit, "%.0fM | %v", st.doc.rate_mbps[slot], st.doc.shaper[slot], tone = .Secondary, size_lp = 11.0)
					}
				}
			}

			// Right: Schema-Driven Inspector (writes POD Cmd_Edit_Link via draft)
			if fw.kit_card(kit, { id = "insp", width = ui.size_lp(340), height = ui.size_grow(), pad_lp = { 14, 12 }, gap_lp = 8 }) {
				fw.kit_heading(kit, "Schema Inspector -> Cmd", 13.0)
				if doc_valid(&st.doc, st.view.active) {
					slot  := st.view.active.slot
					draft := doc_read_spec(&st.doc, slot)
					if fw.kit_inspect_struct(kit, &draft, "link", link_rule_proc, &draft) && st.queue_count < len(st.queue) {
						st.queue[st.queue_count] = Cmd_Edit_Link{ slot = slot, before = doc_read_spec(&st.doc, slot), after = draft }
						st.queue_count += 1
					}
				} else {
					fw.kit_mono(kit, "Select or add a link to inspect.", .Dim, 11.5)
				}
			}
		}
	}

	// 3. Single deterministic reduce + Undo_Tree commit
	now_ms := time.duration_milliseconds(time.tick_diff(st.start, time.tick_now()))
	for idx in 0 ..< st.queue_count {
		doc_reduce(&st.doc, st.queue[idx], true)
		_ = base.undo_tree_push(&st.undo, st.queue[idx], now_ms)
	}
	if do_undo {
		if node, ok := base.undo_tree_step_undo(&st.undo); ok do doc_reduce(&st.doc, node.payload, false)
	}
	if do_redo {
		if node, ok := base.undo_tree_step_redo(&st.undo); ok do doc_reduce(&st.doc, node.payload, true)
	}

	// 4. Ship hot-only SoA snapshot to lock-free worker whenever `doc.generation` bumped
	if st.submitted_gen != st.doc.generation {
		job := Solve_Job{ source_gen = st.doc.generation }
		for slot in u16(1) ..< u16(LINK_CAP) {
			if st.doc.alive[slot] && st.doc.enabled[slot] {
				job.rates[job.count]   = st.doc.rate_mbps[slot]
				job.jitters[job.count] = st.doc.jitter_us[slot]
				job.count             += 1
			}
		}
		if base.spsc_push(&st.jobs_in, job) {
			st.submitted_gen = st.doc.generation
			sync.sema_post(&st.wake_sema)
		}
	}
}

main :: proc() {
	host: fw.App
	if !fw.app_init(&host, { width = ui.size_lp(980), height = ui.size_lp(540), title = "Arch 6 — All 5 Patterns Combined", options = { .Quit_On_Escape } }) do return
	defer fw.app_shutdown(&host)

	st := Studio_State{ host = &host, start = time.tick_now() }
	base.undo_tree_init(&st.undo, 256)
	defer base.undo_tree_shutdown(&st.undo)

	doc_reduce(&st.doc, Cmd_Spawn_Link{ 1, { base.text_buf_make(24, "PLC_Servo_01"), .TAS_Qbv, 280, 20, true } }, true)
	doc_reduce(&st.doc, Cmd_Spawn_Link{ 2, { base.text_buf_make(24, "Cam_Vision_02"), .CBS_Qav, 340, 85, true } }, true)
	doc_reduce(&st.doc, Cmd_Spawn_Link{ 3, { base.text_buf_make(24, "Diag_Telemetry"), .Best_Effort, 120, 250, true } }, true)
	st.doc.next_serial = 3
	st.view.active     = { slot = 1, gen = 1 }

	worker := thread.create(worker_proc)
	worker.data = &st
	thread.start(worker)
	defer {
		sync.atomic_store_explicit(&st.quit_flag, true, .Release)
		sync.sema_post(&st.wake_sema)
		thread.join(worker)
		thread.destroy(worker)
	}

	fw.app_run(&host, &st, studio_frame)
}
