package main

import "core:fmt"
import "core:math"
import "core:sync"
import "core:thread"
import "core:time"
import fw "../../framework"
import "../../framework/base"
import "../../framework/ui"

// =================================================================================================
// Architecture Demo 5: Lock-Free Generation-Stamped Snapshot Worker + SPSC_Ring + app_wake
// Build & run: `.\build.bat arch_5`, then `build\debug\arch\arch_5_async_snapshot.exe`
// =================================================================================================

BUCKET_COUNT :: 8

// Immutable POD snapshot shipped Main -> Worker (zero locks, zero shared mutable pointers!).
Solve_Job :: struct {
	source_gen:  u64,
	iterations:  u32,
	seed:        u32,
	target_load: f32,
}

// Immutable POD result shipped Worker -> Main (main shows each one: `source_gen < doc_gen` means outdated).
Solve_Result :: struct {
	source_gen:   u64,
	elapsed_ms:   f32,
	peak_bucket:  f32,
	avg_bucket:   f32,
	bucket_loads: [BUCKET_COUNT]f32,
}

App_State :: struct {
	host:            ^fw.App,

	// Main-owned document parameters
	doc_gen:         u64,
	iterations:      u32,
	seed:            u32,
	target_load:     f32,

	// Async tracking (main thread only)
	submitted_gen:   u64,
	active:          Solve_Result,
	jobs_completed:  u32,

	// Lock-free channels, a semaphore the worker sleeps on, shutdown flag
	jobs_in:         base.SPSC_Ring(Solve_Job, 16),
	results_out:     base.SPSC_Ring(Solve_Result, 16),
	wake_sema:       sync.Sema,
	quit_flag:       bool,
}

// Background worker: pure compute on POD snapshot, wakes sleeping UI loop via `app_wake`!
solver_worker_proc :: proc(thr: ^thread.Thread) {
	state := cast(^App_State)thr.data
	for {
		sync.sema_wait(&state.wake_sema) // No timer: an idle worker costs nothing
		if sync.atomic_load_explicit(&state.quit_flag, .Acquire) do break
		job, has_job := base.spsc_pop(&state.jobs_in)
		if !has_job do continue // Already taken with an earlier one
		// Coalesce bursty slider drags: if newer jobs are already queued, jump straight to latest!
		for {
			if newer, ok := base.spsc_pop(&state.jobs_in); ok {
				job = newer
			} else {
				break
			}
		}

		t0 := time.tick_now()
		buckets: [BUCKET_COUNT]f32
		acc := f32(job.seed) * 0.13 + 0.5
		iters := clamp(job.iterations, 50_000, 12_000_000)
		for step in u32(0) ..< iters {
			acc = math.sin(acc * 1.07 + f32(step & 255) * 0.013) * 0.5 + 0.5
			if (step & 1023) == 0 {
				b := int((step >> 10) % BUCKET_COUNT)
				buckets[b] = clamp(buckets[b] * 0.85 + acc * job.target_load * 0.25, 0.0, 1.0)
			}
		}
		peak: f32 = 0
		sum:  f32 = 0
		for val in buckets {
			peak = max(peak, val)
			sum += val
		}

		res := Solve_Result{
			source_gen   = job.source_gen,
			elapsed_ms   = f32(time.duration_milliseconds(time.tick_diff(t0, time.tick_now()))),
			peak_bucket  = peak,
			avg_bucket   = sum / f32(BUCKET_COUNT),
			bucket_loads = buckets,
		}
		_ = base.spsc_push(&state.results_out, res)
		fw.app_wake(state.host) // Wakes idle Win32 message loop immediately!
	}
}

arch_frame :: proc(host: ^fw.App, state: ^App_State) {
	// 1. Take every result, also an outdated one. During a drag all of them are: dropping those would freeze the view.
	for {
		res, ok := base.spsc_pop(&state.results_out)
		if !ok do break
		state.jobs_completed += 1
		state.active          = res // Results come in the order of the jobs
	}

	kit   := fw.app_kit(host)
	busy  := state.active.source_gen != state.doc_gen

	if fw.kit_col(kit, { id = "root", width = ui.size_grow(), height = ui.size_grow(), pad_lp = { 18, 16 }, gap_lp = 12 }) {
		if fw.kit_row(kit, { id = "hdr", width = ui.size_grow(), gap_lp = 8, cross_align = .Center }) {
			fw.kit_heading(kit, "5. Lock-Free Snapshot Worker + SPSC_Ring + app_wake", 15.0)
			fw.kit_spacer(kit)
			fw.kit_badge(kit, "SOLVING..." if busy else "SYNCED", .Warn if busy else .Success)
			fw.kit_badge(kit, fmt.tprintf("doc=%d shown=%d", state.doc_gen, state.active.source_gen), .Neutral)
		}
		fw.kit_paragraph(kit, "Drag sliders aggressively — even with a heavy 6M-iteration worker pass, the UI stays 100% responsive with zero mutexes. Worker coalesces bursts, tags results with `source_gen` (an older one shows as outdated until the next arrives), and wakes the idle UI via PostMessageW.", .Secondary)

		if fw.kit_row(kit, { id = "cols", width = ui.size_grow(), gap_lp = 12 }) {
			if fw.kit_card(kit, { id = "inputs", width = ui.size_grow(), pad_lp = { 14, 12 }, gap_lp = 10 }) {
				fw.kit_heading(kit, "Document Inputs (Push Snapshot on Edit)", 13.0)
				if fw.kit_slider(kit, "iters", &state.iterations, u32(500_000), u32(8_000_000), "%d iters") {
					state.doc_gen += 1
				}
				if fw.kit_slider(kit, "seed", &state.seed, u32(1), u32(100), "Seed #%d") {
					state.doc_gen += 1
				}
				if fw.kit_slider(kit, "load", &state.target_load, f32(0.2), f32(1.4), "Load %.2fx") {
					state.doc_gen += 1
				}
				fw.kit_mono_f(kit, "Worker last solve: %.1f ms  |  Completed: %d", state.active.elapsed_ms, state.jobs_completed, tone = .Dim, size_lp = 11.5)
			}

			if fw.kit_card(kit, { id = "out", width = ui.size_grow(), pad_lp = { 14, 12 }, gap_lp = 6 }) {
				fw.kit_heading(kit, "Active Swapped Result (Zero Locks)", 13.0)
				fw.kit_mono_f(kit, "Avg %.0f%%  |  Peak %.0f%%  |  From gen #%d%s", state.active.avg_bucket * 100, state.active.peak_bucket * 100, state.active.source_gen, " (outdated)" if busy else "", tone = .Dim if busy else .Accent, size_lp = 11.5)
				for val, idx in state.active.bucket_loads {
					if fw.kit_row(kit, { id = fmt.tprintf("bk_%d", idx), width = ui.size_grow() }) {
						fw.kit_progress_bar(kit, val, fmt.tprintf("Lane %d: %.0f%%", idx, val * 100))
					}
				}
			}
		}
	}

	// 2. Submit latest snapshot whenever `doc_gen` advanced
	if state.submitted_gen != state.doc_gen {
		job := Solve_Job{
			source_gen  = state.doc_gen,
			iterations  = state.iterations,
			seed        = state.seed,
			target_load = state.target_load,
		}
		if base.spsc_push(&state.jobs_in, job) {
			state.submitted_gen = state.doc_gen
			sync.sema_post(&state.wake_sema)
		}
	}
}

main :: proc() {
	host: fw.App
	if !fw.app_init(&host, { width = ui.size_lp(960), height = ui.size_lp(500), title = "Arch 5 — Lock-Free Async Snapshot Worker", options = { .Quit_On_Escape } }) {
		return
	}
	defer fw.app_shutdown(&host)

	state := App_State{
		host        = &host,
		doc_gen     = 1,
		iterations  = 2_500_000,
		seed        = 17,
		target_load = 0.85,
	}

	worker := thread.create(solver_worker_proc)
	worker.data = &state
	thread.start(worker)
	defer {
		sync.atomic_store_explicit(&state.quit_flag, true, .Release)
		sync.sema_post(&state.wake_sema)
		thread.join(worker)
		thread.destroy(worker)
	}

	fw.app_run(&host, &state, arch_frame)
}
