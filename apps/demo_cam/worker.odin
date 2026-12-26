package main

import "core:sync"
import "core:thread"
import "../../examples/shared/latest"
import "../../framework/app"
import "../../framework/base"

// =================================================================================================
// Cutting the stock again takes longer than a frame, at least in a debug build. So it is a job for another thread:
//
//   UI -> worker    What to cut and up to when, by value. More than one waiting: only the newest counts
//   worker -> UI    The finished stock with the setup it was made from. It may be one drag step behind, never half done
//
// A job that has begun is finished. Stopping it for each newer one would show nothing at all until the mouse rests.
// =================================================================================================

JOB_COUNT_MAX :: 16 // Power of 2

Job :: struct {
    setup:  Setup,
    time_s: f32,
}

Machined :: struct {
    heights_mm: [STOCK_NX * STOCK_NY]f32,
    count:      [2]int,
    cell_mm:    f32,
    low_mm:     [2]f32,
    top_mm:     f32,
    tool_mm:    [3]f32,
    job:        Job, // What it is the answer to
    left_mm3:   f32,
    lost_mm3:   f32,
    is_judged:  bool, // The two above are set
}

Worker :: struct {
    path:          Path,  // Both the worker thread's own
    stock:         Stock,
    setup:         Setup, // What path was made from
    thread_handle: ^thread.Thread,
    wake_sema:     sync.Sema,
    stop_flag:     bool, // Atomic
    wake_app:      ^app.App,
    jobs:          base.SPSC_Ring(Job, JOB_COUNT_MAX),
    results:       latest.Latest(Machined),
}

worker_init :: proc(worker: ^Worker, wake_app: ^app.App) {
    worker.wake_app = wake_app
    latest.init(&worker.results)
    worker.thread_handle = thread.create_and_start_with_poly_data(worker, worker_main, name = "cam-stock")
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
worker_send :: proc(worker: ^Worker, job: Job) -> (ok: bool) {
    if !base.spsc_push(&worker.jobs, job) do return false
    sync.sema_post(&worker.wake_sema)
    return true
}

@(private = "file")
publish :: proc(worker: ^Worker, job: Job, left_mm3: f32 = 0, lost_mm3: f32 = 0, is_judged := false) {
    stock, result := &worker.stock, latest.write_begin(&worker.results)
    result.heights_mm = stock.heights_mm
    result.count, result.cell_mm, result.low_mm, result.top_mm, result.tool_mm = stock.count, stock.cell_mm, stock.low_mm, stock.top_mm, stock.tool_mm
    result.job, result.left_mm3, result.lost_mm3, result.is_judged             = job, left_mm3, lost_mm3, is_judged
    latest.write_end(&worker.results)
    app.wake(worker.wake_app)
}

@(private = "file")
worker_main :: proc(worker: ^Worker) {
    for {
        sync.sema_wait(&worker.wake_sema)
        if sync.atomic_load_explicit(&worker.stop_flag, .Acquire) do break
        job, has_job := base.spsc_pop(&worker.jobs) // None: already taken together with an earlier one
        for has_job {
            for newer in base.spsc_pop(&worker.jobs) do job = newer
            if job.setup != worker.setup {
                worker.setup = job.setup
                path_make(&worker.path, &worker.setup.part, worker.setup.tool)
            }
            end_s := path_duration_s(&worker.path)
            stock_run(&worker.stock, &worker.setup.part, &worker.path, min(job.time_s, end_s))
            publish(worker, job)

            // The verdict is for a hand that rests: only if nothing newer waits
            newer, has_newer := base.spsc_pop(&worker.jobs)
            if !has_newer && job.time_s >= end_s {
                left_mm3, lost_mm3 := stock_compare(&worker.stock, &worker.setup.part)
                publish(worker, job, left_mm3, lost_mm3, true)
            }
            job, has_job = newer, has_newer
        }
    }
}
