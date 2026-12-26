package main

import "core:sync"
import "core:thread"
import "core:time"
import "../../examples/shared/latest"
import "../../framework/app"
import "../../framework/base"

// =================================================================================================
// The solver runs on its own thread as fast as it is told to, the UI as fast as the screen. Neither waits:
//
//   UI -> solver    Setup by value through a ring. The solver takes it between two steps
//   solver -> UI    The newest field, older ones are skipped (latest.Latest).
//                   The forces of every step through a ring, because a plot must not miss any
//
// The solver never calls the GPU. The UI thread uploads what it took.
// =================================================================================================

SAMPLE_COUNT_MAX :: 8192 // Power of 2, about 8 s
SETUP_COUNT_MAX  :: 64
PUBLISH_EVERY_MS :: 15
CHECK_EVERY      :: 8     // Steps between two looks at the clock and at new setups

Setup :: struct {
    body:          Body,
    reynolds:      f32,
    steps_per_s:   i32, // 0 = as fast as it goes
    run_to:        i64, // Pause = 0, play = max(i64), one step = the next one
    restart_count: u32,
}

Snapshot :: struct {
    field:         [CELL_COUNT]Field_Cell,
    step:          i64,
    steps_per_s:   f32,
    is_running:    bool,
    restart_count: u32,
}

Sample :: struct {
    step:          i64,
    drag, lift:    f32,
    restart_count: u32,
}

Worker :: struct {
    solver:        Solver, // The solver thread's own
    thread_handle: ^thread.Thread,
    wake_sema:     sync.Sema,
    stop_flag:     bool, // Atomic
    wake_app:      ^app.App,
    setups:        base.SPSC_Ring(Setup, SETUP_COUNT_MAX),
    samples:       base.SPSC_Ring(Sample, SAMPLE_COUNT_MAX),
    snapshots:     latest.Latest(Snapshot),
}

worker_init :: proc(worker: ^Worker, wake_app: ^app.App) {
    worker.wake_app = wake_app
    latest.init(&worker.snapshots)
    worker.thread_handle = thread.create_and_start_with_poly_data(worker, worker_main, name = "flow-solver")
}

// Before app.shutdown: a late wake would go to a window that is gone.
worker_shutdown :: proc(worker: ^Worker) {
    if worker.thread_handle == nil do return
    sync.atomic_store_explicit(&worker.stop_flag, true, .Release)
    sync.sema_post(&worker.wake_sema)
    thread.join(worker.thread_handle)
    thread.destroy(worker.thread_handle)
    worker.thread_handle = nil
}

// UI thread. False = the ring is full, try again next frame.
@(require_results)
worker_send :: proc(worker: ^Worker, setup: Setup) -> (ok: bool) {
    if !base.spsc_push(&worker.setups, setup) do return false
    sync.sema_post(&worker.wake_sema)
    return true
}

@(private = "file")
publish :: proc(worker: ^Worker, setup: Setup, steps_per_s: f32, is_running: bool) {
    snapshot := latest.write_begin(&worker.snapshots)
    solver_field(&worker.solver, snapshot.field[:])
    snapshot.step, snapshot.steps_per_s, snapshot.is_running, snapshot.restart_count = worker.solver.step, steps_per_s, is_running, setup.restart_count
    latest.write_end(&worker.snapshots)
    if worker.wake_app != nil do app.wake(worker.wake_app)
}

@(private = "file")
worker_main :: proc(worker: ^Worker) {
    solver := &worker.solver
    setup: Setup
    published, measured := time.tick_now(), time.tick_now()
    measured_step: i64
    steps_per_s:   f32
    solver_reset(solver)

    for !sync.atomic_load_explicit(&worker.stop_flag, .Acquire) {
        is_changed := false
        for {
            next := base.spsc_pop(&worker.setups) or_break
            if next.body != setup.body || next.reynolds != setup.reynolds do solver_set_body(solver, next.body, next.reynolds)
            if next.restart_count != setup.restart_count {
                solver_reset(solver)
                measured_step = 0
            }
            setup, is_changed = next, true
        }
        if solver.step >= setup.run_to {
            if is_changed do publish(worker, setup, 0, false)
            sync.sema_wait(&worker.wake_sema) // Paused: no CPU at all
            measured, measured_step = time.tick_now(), solver.step
            continue
        }

        count := min(CHECK_EVERY, setup.run_to - solver.step)
        for _ in 0 ..< count {
            solver_step(solver)
            c := solver_coefficients(solver, setup.body.size)
            _ = base.spsc_push(&worker.samples, Sample{solver.step, c.x, c.y, setup.restart_count}) // Full: the UI sleeps, nobody looks
        }

        // Ahead of the wanted speed: sleep instead of spin
        elapsed_s := time.duration_seconds(time.tick_since(measured))
        done      := f64(solver.step - measured_step)
        if setup.steps_per_s > 0 {
            if early_s := done / f64(setup.steps_per_s) - elapsed_s; early_s > 0.002 do time.sleep(time.Duration(early_s * f64(time.Second)))
        }
        if elapsed_s > 0.5 {
            steps_per_s = f32(done / elapsed_s)
            measured, measured_step = time.tick_now(), solver.step
        }

        is_done := solver.step >= setup.run_to
        if is_done || (latest.is_seen(&worker.snapshots) && time.duration_milliseconds(time.tick_since(published)) >= PUBLISH_EVERY_MS) {
            published = time.tick_now()
            publish(worker, setup, steps_per_s, !is_done)
        }
    }
}
