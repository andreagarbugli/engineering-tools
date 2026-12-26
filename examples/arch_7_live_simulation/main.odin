package main

import "core:fmt"
import "core:math/linalg"
import "core:sync"
import "core:thread"
import "core:time"
import "../../framework/base"
import "../../framework/ui"
import "../../framework/kit"
import "../../framework/app"
import "../shared/latest"

// =================================================================================================
// Architecture Demo 7: Live Simulation on Its Own Clock (State -> Latest, Stream -> SPSC_Ring)
// Build & run: `.\build.bat arch_7`, then `build\debug\arch\arch_7_live_simulation.exe`
// =================================================================================================
// In demo 5 the worker answers one question per edit. Here it never finishes: a heated copper rod and its controller
// run in their own time, whether or not somebody looks. Two kinds of data, two channels:
//
//   State    Only the newest counts, older ones may be skipped    latest.Latest     setup in, rod out
//   Stream   Every value counts, a plot must not miss one         base.SPSC_Ring    sensor and power out
//
// An event (the splash) must arrive exactly once, but state may be skipped. So it travels as a counter in the setup.

CELL_COUNT       :: 64
STEP_S           :: 0.005 // The solver's own step, never the UI's frame time: more would make the rod unstable
STEP_BATCH_MAX   :: 256   // Then look at the setup and the clock again
BEHIND_S_MAX     :: 0.1   // Further behind than this: drop time instead of chasing it forever
PUBLISH_EVERY_MS :: 15
SPLASH_BATCH_MAX :: 16
SAMPLE_COUNT_MAX :: 32_768 // 1.6 s at the highest speed. Power of 2
HISTORY_COUNT    :: 32_768 // Power of 2
PLOT_STEP_COUNT  :: 24_000 // 120 s of the rod's time
PLOT_POINT_MAX   :: 512

AIR_C            :: f32(20)
POWER_MAX_W      :: f32(60)
CELL_J_PER_K     :: f32(0.271) // 100 mm of 8 mm copper in 64 cells
LOSS_W_PER_K     :: f32(0.001) // To the air, per cell
FLOW_W_PER_K     :: f32(13)    // To the next cell
#assert(FLOW_W_PER_K * STEP_S / CELL_J_PER_K < 0.5) // The limit of this simple method

// Main -> simulation, always complete.
Setup :: struct {
	target_c:     f32,
	gain_w_per_k: f32,
	reset_s:      f32,
	sensor_idx:   i32,
	speed:        f32, // Rod seconds per second
	is_running:   bool,
	splash_count: u32, // Splashes since the start. The simulation does the ones it has not done yet
}

// Simulation -> main, only the newest.
Snapshot :: struct {
	cells_c:   [CELL_COUNT]f32,
	step:      i64,
	dropped_s: f32, // The computer was too slow for these
}

// Simulation -> main, one per step.
Sample :: struct {
	step:     i64,
	sensor_c: f32,
	power_w:  f32,
}

Rod :: struct {
	cells_c:    [CELL_COUNT]f32,
	integral_w: f32, // Of the controller
}

App_State :: struct {
	host:           ^app.App,
	setup:          Setup,
	sent:           Setup,

	setups:         latest.Latest(Setup),
	snapshots:      latest.Latest(Snapshot),
	samples:        base.SPSC_Ring(Sample, SAMPLE_COUNT_MAX),
	lost_count:     u32, // Atomic: samples that found the ring full
	wake_sema:      sync.Sema,
	quit_flag:      bool, // Atomic

	history:        [HISTORY_COUNT]Sample,
	history_count:  i64,
	gap_count:      i64, // Steps missing in the history. Stays 0, or something is wrong
	snapshot_count: i64,
}

// Pure: no clock, no thread, no UI. The same inputs give the same rod.
rod_step :: proc(rod: ^Rod, setup: Setup) -> (sensor_c, power_w: f32) {
	sensor_c  = rod.cells_c[setup.sensor_idx]
	error_k  := setup.target_c - sensor_c
	wanted_w := setup.gain_w_per_k * error_k + rod.integral_w
	power_w   = clamp(wanted_w, 0, POWER_MAX_W)
	// At its limit the heater cannot do more, so the integral must not grow either
	if power_w == wanted_w do rod.integral_w += setup.gain_w_per_k * error_k * STEP_S / setup.reset_s

	before := rod.cells_c
	for cell_c, idx in before {
		heat_w := (AIR_C - cell_c) * LOSS_W_PER_K
		if idx == 0             do heat_w += power_w
		if idx > 0              do heat_w += (before[idx - 1] - cell_c) * FLOW_W_PER_K
		if idx < CELL_COUNT - 1 do heat_w += (before[idx + 1] - cell_c) * FLOW_W_PER_K
		rod.cells_c[idx] = cell_c + heat_w * STEP_S / CELL_J_PER_K
	}
	return sensor_c, power_w
}

// Cold water on the middle third.
rod_splash :: proc(rod: ^Rod) {
	for &cell_c in rod.cells_c[CELL_COUNT / 3:][:CELL_COUNT / 3] do cell_c = AIR_C + (cell_c - AIR_C) * 0.4
}

simulation_proc :: proc(thr: ^thread.Thread) {
	state := cast(^App_State)thr.data
	rod:         Rod
	setup:       Setup
	step:        i64
	splash_done: u32
	dropped_s:   f32
	due_s:       f64 // Rod time that has passed on the wall clock but is not calculated yet
	rod.cells_c = AIR_C
	clock, published := time.tick_now(), time.tick_now()

	publish :: proc(state: ^App_State, rod: ^Rod, step: i64, dropped_s: f32) {
		latest.write_begin(&state.snapshots)^ = { cells_c = rod.cells_c, step = step, dropped_s = dropped_s }
		latest.write_end(&state.snapshots)
		app.wake(state.host)
	}

	for !sync.atomic_load_explicit(&state.quit_flag, .Acquire) {
		is_new := latest.take(&state.setups)
		if is_new {
			setup = latest.read(&state.setups)^
			for _ in 0 ..< min(setup.splash_count - splash_done, SPLASH_BATCH_MAX) do rod_splash(&rod)
			splash_done = setup.splash_count
		}
		if !setup.is_running {
			if is_new do publish(state, &rod, step, dropped_s)
			sync.sema_wait(&state.wake_sema) // Paused costs nothing
			clock = time.tick_now()
			continue
		}

		due_s += time.duration_seconds(time.tick_lap_time(&clock)) * f64(setup.speed)
		count := min(int(due_s / STEP_S), STEP_BATCH_MAX)
		for _ in 0 ..< count {
			sensor_c, power_w := rod_step(&rod, setup)
			step              += 1
			if !base.spsc_push(&state.samples, Sample{ step, sensor_c, power_w }) do sync.atomic_add_explicit(&state.lost_count, 1, .Relaxed)
		}
		due_s -= f64(count) * STEP_S
		if behind_s := due_s - BEHIND_S_MAX * f64(setup.speed); behind_s > STEP_S {
			due_s     -= behind_s
			dropped_s += f32(behind_s)
		}

		// Nobody has looked at the last one yet: another would be wasted
		if latest.is_seen(&state.snapshots) && time.duration_milliseconds(time.tick_since(published)) >= PUBLISH_EVERY_MS {
			published = time.tick_now()
			publish(state, &rod, step, dropped_s)
		}
		if due_s < STEP_S do time.sleep(time.Millisecond)
	}
}

// Everything the simulation has sent since the last frame.
simulation_take :: proc(state: ^App_State) {
	if latest.take(&state.snapshots) do state.snapshot_count += 1
	for _ in 0 ..< SAMPLE_COUNT_MAX {
		sample := base.spsc_pop(&state.samples) or_break
		if state.history_count > 0 {
			newest := state.history[(state.history_count - 1) & (HISTORY_COUNT - 1)]
			state.gap_count += sample.step - newest.step - 1
		}
		state.history[state.history_count & (HISTORY_COUNT - 1)] = sample
		state.history_count += 1
	}
}

simulation_send :: proc(state: ^App_State) {
	if state.setup == state.sent do return
	latest.write_begin(&state.setups)^ = state.setup // Never full: an unread one is replaced
	latest.write_end(&state.setups)
	state.sent = state.setup
	sync.sema_post(&state.wake_sema)
}

simulation_start :: proc(state: ^App_State) -> (worker: ^thread.Thread) {
	latest.init(&state.setups)
	latest.init(&state.snapshots)
	latest.read(&state.snapshots).cells_c = AIR_C // Until the first one arrives
	worker = thread.create(simulation_proc)
	worker.data = state
	thread.start(worker)
	return worker
}

// Before app.shutdown: a late wake would go to a window that is gone.
simulation_stop :: proc(state: ^App_State, worker: ^thread.Thread) {
	sync.atomic_store_explicit(&state.quit_flag, true, .Release)
	sync.sema_post(&state.wake_sema)
	thread.join(worker)
	thread.destroy(worker)
}

rod_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
	state := cast(^App_State)user_data
	theme := &state.host.theme
	clip  := ui.canvas_clip_px(box)
	rect  := box.rect
	RAMP  := [4][3]f32{ { 0.16, 0.28, 0.55 }, { 0.55, 0.24, 0.62 }, { 0.95, 0.42, 0.22 }, { 1.00, 0.88, 0.45 } }
	cell_px := rect.width_px / CELL_COUNT
	for cell_c, idx in latest.read(&state.snapshots).cells_c {
		at    := clamp((cell_c - AIR_C) / 130, 0, 0.999) * (len(RAMP) - 1)
		low   := int(at)
		rgb   := linalg.lerp(RAMP[low], RAMP[low + 1], at - f32(low)) * 255
		color := base.Color(0xFF << 24 | u32(rgb.b) << 16 | u32(rgb.g) << 8 | u32(rgb.r))
		x, y  := rect.x_px + (f32(idx) + 0.5) * cell_px, rect.y_px + rect.height_px * 0.5
		ui.draw_line(ctx, { x - cell_px * 0.5, y }, { x + cell_px * 0.5 + 1, y }, rect.height_px * 0.5, color, clip)
	}
	sensor_x := rect.x_px + (f32(state.setup.sensor_idx) + 0.5) * cell_px
	ui.draw_line(ctx, { sensor_x, rect.y_px }, { sensor_x, rect.y_px + rect.height_px }, 2 * ctx.dpi_scale, theme.ink, clip)
}

plot_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
	state := cast(^App_State)user_data
	theme := &state.host.theme
	clip  := ui.canvas_clip_px(box)
	rect  := box.rect
	last  := state.history_count
	first := max(last - min(PLOT_STEP_COUNT, HISTORY_COUNT), 0)
	y_of  :: proc(rect: base.Rect, fraction: f32) -> f32 { return rect.y_px + rect.height_px * (1 - clamp(fraction, 0, 1) * 0.96) - 1 }
	TEMPERATURE_MAX_C :: f32(150)

	target_y := y_of(rect, state.setup.target_c / TEMPERATURE_MAX_C)
	ui.draw_line(ctx, { rect.x_px, target_y }, { rect.x_px + rect.width_px, target_y }, 1, theme.dim, clip, 6, 6)
	// Always the same steps, or the curve would flicker while it moves
	stride := i64(max(PLOT_STEP_COUNT / min(int(rect.width_px / 2), PLOT_POINT_MAX - 2), 1))
	for is_power in ([2]bool{ true, false }) {
		points: [PLOT_POINT_MAX][2]f32
		count  := 0
		for at := (first + stride - 1) / stride * stride; at < last && count < len(points); at += stride {
			sample       := state.history[at & (HISTORY_COUNT - 1)]
			fraction     := sample.power_w / POWER_MAX_W if is_power else sample.sensor_c / TEMPERATURE_MAX_C
			points[count] = { rect.x_px + rect.width_px * (1 - f32(last - at) / PLOT_STEP_COUNT), y_of(rect, fraction) }
			count        += 1
		}
		if count > 1 do ui.draw_polyline(ctx, points[:count], 1.5 * ctx.dpi_scale, theme.dim if is_power else theme.lime, clip)
	}
}

arch_frame :: proc(host: ^app.App, state: ^App_State, k: kit.Kit) {
	simulation_take(state)
	setup    := &state.setup
	snapshot := latest.read(&state.snapshots)
	lost     := sync.atomic_load_explicit(&state.lost_count, .Relaxed)
	newest: Sample
	if state.history_count > 0 do newest = state.history[(state.history_count - 1) & (HISTORY_COUNT - 1)]

	if kit.col(k, { id = "root", width = ui.size_grow(), height = ui.size_grow(), pad_lp = { 18, 16 }, gap_lp = 12 }) {
		if kit.row(k, { id = "hdr", width = ui.size_grow(), gap_lp = 8, cross_align = .Center }) {
			kit.heading(k, "7. Live Simulation: Own Clock, Newest State, Gap-Free Stream", 15.0)
			kit.spacer(k)
			kit.badge(k, "RUNNING" if setup.is_running else "PAUSED", .Success if setup.is_running else .Neutral)
			kit.badge(k, fmt.tprintf("%d samples, %d gaps", state.history_count, state.gap_count), .Neutral if state.gap_count == 0 else .Danger)
		}
		kit.paragraph(k, "A controller heats a copper rod until the sensor (white line) shows the target. Move the sensor to 48: the heat arrives later, and the same controller never comes to rest. Block the UI: the rod goes on, and afterwards the curve has no hole.", .Secondary)

		if kit.row(k, { id = "cols", width = ui.size_grow(), height = ui.size_grow(), gap_lp = 12 }) {
			if kit.card(k, { id = "setup", width = ui.size_lp(300), pad_lp = { 14, 12 }, gap_lp = 8 }) {
				if kit.row(k, { id = "run", width = ui.size_grow(), gap_lp = 8 }) {
					if kit.button(k, "Pause###run" if setup.is_running else "Run###run", { variant = .Primary, size = .Sm, min_width_lp = 60 }).clicked do setup.is_running = !setup.is_running
					if kit.button(k, "Splash", { size = .Sm }).clicked do setup.splash_count += 1
					if kit.button(k, "Block UI 1 s", { size = .Sm }).clicked do time.sleep(time.Second) // On purpose: this is what a slow frame does
				}
				speeds := [3]f32{ 1, 10, 100 }
				speed  := 0
				for value, idx in speeds do if value == setup.speed do speed = idx
				if kit.segmented(k, "speed", { "1x", "10x", "100x" }, &speed) do setup.speed = speeds[speed]
				_ = kit.slider(k, "target", &setup.target_c, f32(30), f32(120), "Target %.0f °C")
				_ = kit.slider(k, "gain", &setup.gain_w_per_k, f32(0.2), f32(8), "Gain %.1f W/K")
				_ = kit.slider(k, "reset", &setup.reset_s, f32(5), f32(60), "Reset %.0f s")
				_ = kit.slider(k, "sensor", &setup.sensor_idx, i32(0), i32(CELL_COUNT - 1), "Sensor %d")
				kit.divider(k)
				kit.mono_f(k, "Rod time   %.1f s, step %d", f64(snapshot.step) * STEP_S, snapshot.step)
				kit.mono_f(k, "Snapshots  %d taken", state.snapshot_count)
				kit.mono_f(k, "Dropped    %.1f s, %d samples", snapshot.dropped_s, lost)
			}
			if kit.card(k, { id = "view", width = ui.size_grow(), height = ui.size_grow(), pad_lp = { 14, 12 }, gap_lp = 10 }) {
				kit.mono_f(k, "Sensor %.1f °C, heater %.0f W (dim curve)", newest.sensor_c, newest.power_w, tone = .Accent)
				if ui.box(k.ui, .Row, { id = "rod", flags = { .Clip_Children }, width = ui.size_grow(), height = ui.size_lp(48), custom_draw = rod_draw, custom_draw_data = state }) {}
				if ui.box(k.ui, .Row, { id = "plot", flags = { .Clip_Children }, width = ui.size_grow(), height = ui.size_grow(), custom_draw = plot_draw, custom_draw_data = state }) {}
			}
		}
	}
	simulation_send(state)
}

setup_default :: proc() -> Setup {
	return { target_c = 80, gain_w_per_k = 4, reset_s = 5, sensor_idx = 8, speed = 10, is_running = true }
}

main :: proc() {
	host: app.App
	if !app.init(&host, { width = ui.size_lp(1060), height = ui.size_lp(560), title = "Arch 7 — Live Simulation on Its Own Clock", options = { .Quit_On_Escape } }) {
		return
	}
	defer app.shutdown(&host)

	state := new(App_State) // Too big for the stack
	defer free(state)
	state.host, state.setup = &host, setup_default()
	worker := simulation_start(state)
	defer simulation_stop(state, worker)

	app.run(&host, state, { frame = arch_frame })
}
