package main

import "core:fmt"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import fw "../../framework"
import "../../framework/base"

WORKER_MAX_DIAGNOSTICS :: 32

Stream_Timing_Snap :: struct {
    id:              Stream_Id,
    name:            base.Text_Buf(64),
    period_us:       u32,
    max_frame_bytes: u32,
    pcp:             u32,
    jitter_ms:       f32,
    shaper:          TSN_Shaper_Kind,
    enabled:         bool,
}

Analysis_Job :: struct {
    generation: u64,
    count:      u32,
}

Diagnostic_Severity :: enum u8 { Info, Warn, Error }

Analysis_Diagnostic :: struct {
    severity: Diagnostic_Severity,
    stream:   Stream_Id,
    message:  base.Text_Buf(96),
}

Analysis_Report :: struct {
    generation:      u64,
    stream_count:    u32,
    enabled_count:   u32,
    pass_count:      u32,
    warn_count:      u32,
    fail_count:      u32,
    utilization_pct: f32,
    compute_ms:      f32,
    diag_count:      u32,
    diags:           [WORKER_MAX_DIAGNOSTICS]Analysis_Diagnostic,
}

Analysis_Worker :: struct {
    thread_handle: ^thread.Thread,
    wake_sema:     sync.Sema,
    stop_flag:     bool, // Atomic
    wake_app:      ^fw.App,

    // One job at a time, one buffer
    snap_buf:      []Stream_Timing_Snap,
    in_flight:     bool,
    submitted_rev: u64,

    jobs:          base.SPSC_Ring(Analysis_Job, 4),
    results:       base.SPSC_Ring(Analysis_Report, 4),
    latest_report: Analysis_Report,
    has_report:    bool,
}

worker_init :: proc(w: ^Analysis_Worker, wake_app: ^fw.App, capacity := MODEL_STREAM_CAPACITY_DEFAULT) {
    w^ = {}
    w.wake_app      = wake_app
    w.snap_buf      = make([]Stream_Timing_Snap, capacity)
    w.thread_handle = thread.create_and_start_with_poly_data(w, worker_thread_main, name = "tsn-analysis")
}

// Before fw.app_shutdown, or platform.wake wakes a destroyed window.
worker_shutdown :: proc(w: ^Analysis_Worker) {
    if w.thread_handle != nil {
        sync.atomic_store_explicit(&w.stop_flag, true, .Release)
        sync.sema_post(&w.wake_sema)
        thread.join(w.thread_handle)
        thread.destroy(w.thread_handle)
        w.thread_handle = nil
    }
    delete(w.snap_buf)
    w^ = {}
}

// Once per frame: takes finished reports, starts a new pass if the model changed.
worker_pump :: proc(w: ^Analysis_Worker, m: ^Project_Model) -> (got_new_report: bool) {
    for {
        report, ok := base.spsc_pop(&w.results)
        if !ok do break
        w.in_flight     = false
        w.latest_report = report
        w.has_report    = true
        got_new_report  = true
    }

    if !w.in_flight && m.revision != w.submitted_rev {
        count := min(m.active_count, u32(len(w.snap_buf)))
        for i in u32(0) ..< count {
            id   := m.active_ids[i]
            slot := &m.streams[id.index]
            w.snap_buf[i] = Stream_Timing_Snap{
                id              = id,
                name            = slot.data.name,
                period_us       = slot.data.period_us,
                max_frame_bytes = slot.data.max_frame_bytes,
                pcp             = slot.data.pcp,
                jitter_ms       = slot.data.jitter_ms,
                shaper          = slot.data.shaper,
                enabled         = slot.data.enabled,
            }
        }
        if base.spsc_push(&w.jobs, Analysis_Job{ generation = m.revision, count = count }) {
            w.in_flight     = true
            w.submitted_rev = m.revision
            sync.sema_post(&w.wake_sema)
        }
    }
    return got_new_report
}

@(private = "file")
worker_thread_main :: proc(w: ^Analysis_Worker) {
    for {
        sync.sema_wait(&w.wake_sema)
        if sync.atomic_load_explicit(&w.stop_flag, .Acquire) do break

        for {
            job, ok := base.spsc_pop(&w.jobs)
            if !ok do break

            t0 := time.tick_now()
            report := worker_run_checks(w.snap_buf[:job.count], job.generation)
            report.compute_ms = f32(time.duration_milliseconds(time.tick_diff(t0, time.tick_now())))

            _ = base.spsc_push(&w.results, report)
            if w.wake_app != nil {
                fw.app_wake(w.wake_app)
            }
            free_all(context.temp_allocator)
        }
    }
}

@(private = "file")
worker_run_checks :: proc(snaps: []Stream_Timing_Snap, generation: u64) -> Analysis_Report {
    rep: Analysis_Report
    rep.generation   = generation
    rep.stream_count = u32(len(snaps))

    total_bps := f64(0)
    LINK_BPS  :: f64(1_000_000_000.0) // 1 Gbit/s

    for &s in snaps {
        if !s.enabled do continue
        rep.enabled_count += 1

        // Preamble 8 + header and FCS 18 + gap 12 = 38 bytes
        wire_bits := f64(s.max_frame_bytes + 38) * 8.0
        period_s  := max(f64(s.period_us) * 1e-6, 1e-6)
        total_bps += wire_bits / period_s

        half_period_ms := f32(s.period_us) * 0.0005
        if s.jitter_ms > half_period_ms {
            rep.fail_count += 1
            worker_add_diag(&rep, .Error, s.id, "%s: jitter %.3fms > %.3fms half-period",
                base.text_buf_str(&s.name), s.jitter_ms, half_period_ms)
        } else if s.shaper == .Strict_Priority && s.pcp >= 6 && s.jitter_ms < 0.05 {
            rep.warn_count += 1
            worker_add_diag(&rep, .Warn, s.id, "%s: tight jitter on Strict Priority (use TAS)",
                base.text_buf_str(&s.name))
        } else {
            rep.pass_count += 1
        }
    }

    rep.utilization_pct = f32((total_bps / LINK_BPS) * 100.0)
    return rep
}

@(private = "file")
worker_add_diag :: proc(rep: ^Analysis_Report, sev: Diagnostic_Severity, id: Stream_Id, format: string, args: ..any) {
    if rep.diag_count >= WORKER_MAX_DIAGNOSTICS do return
    msg := fmt.tprintf(format, ..args)
    rep.diags[rep.diag_count] = Analysis_Diagnostic{
        severity = sev,
        stream   = id,
        message  = base.text_buf_make(96, msg),
    }
    rep.diag_count += 1
}

@(test)
test_worker_checks_and_roundtrip :: proc(t: ^testing.T) {
    m: Project_Model
    model_init(&m, capacity = 64, seed_count = 40)
    defer model_shutdown(&m)

    w: Analysis_Worker
    worker_init(&w, wake_app = nil, capacity = 64)
    defer worker_shutdown(&w)

    _ = worker_pump(&w, &m)
    for _ in 0 ..< 200 {
        if worker_pump(&w, &m) do break
        time.sleep(1 * time.Millisecond)
    }

    testing.expect(t, w.has_report)
    testing.expect_value(t, w.latest_report.generation, m.revision)
    testing.expect_value(t, w.latest_report.stream_count, u32(40))
    testing.expect(t, w.latest_report.fail_count > 0) // From the seeded jitter
    testing.expect(t, w.latest_report.utilization_pct > 0)
}
