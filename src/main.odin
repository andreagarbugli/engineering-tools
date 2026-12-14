package main

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "vendor:directx/d3d11"
import stbi "vendor:stb/image"

// =================================================================================================
// Constants & Limits
// =================================================================================================

SHOT_WIDTH_PX        :: 1440
SHOT_HEIGHT_PX       :: 900
BENCH_WIDTH_PX       :: 2560
BENCH_HEIGHT_PX      :: 1440
BENCH_FRAMES_DEFAULT :: 2000
BENCH_WARMUP_FRAMES  :: 10

// =================================================================================================
// Types & App State
// =================================================================================================

Run_Mode :: enum {
    Interactive,
    Shot,
    Bench,
}

Alloc_Counter :: struct {
    backing:           mem.Allocator,
    alloc_frame_count: int,
    alloc_total_count: int,
    in_frame:          bool,
}

app_context:      runtime.Context
alloc_counter:    Alloc_Counter
cpu_last_time_ms: f64

// =================================================================================================
// Allocation Counter
// =================================================================================================

counting_allocation_proc :: proc(
    allocator_data: rawptr,
    mode:           mem.Allocator_Mode,
    size_bytes:     int,
    alignment:      int,
    old_memory:     rawptr,
    old_size_bytes: int,
    loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
    counter := cast(^Alloc_Counter)allocator_data
    #partial switch mode {
    case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
        counter.alloc_frame_count += 1
        counter.alloc_total_count += 1
        if counter.in_frame {
            fmt.eprintfln("HEAP ALLOC IN FRAME: %v (%d bytes)", loc, size_bytes)
        }
    }
    return counter.backing.procedure(
        counter.backing.data, mode, size_bytes, alignment, old_memory, old_size_bytes, loc,
    )
}

// =================================================================================================
// Entry Point & Run Modes
// =================================================================================================

main :: proc() {
    alloc_counter.backing = context.allocator
    context.allocator = mem.Allocator{
        procedure = counting_allocation_proc,
        data      = &alloc_counter,
    }
    app_context = context

    os_init()
    startup_start_sec := os_time_now_sec()

    // Parse CLI flags:
    //   --shot <workspace> <dark|light> <out.png>
    //   --bench <scene> [--frames N]
    run_mode := Run_Mode.Interactive
    shot_path := ""
    bench_scene := ""
    bench_frame_count := BENCH_FRAMES_DEFAULT

    args := os.args
    for i := 1; i < len(args); i += 1 {
        if args[i] == "--shot" && i + 3 < len(args) {
            run_mode = .Shot
            shot_path = args[i + 3]
            i += 3
        } else if args[i] == "--bench" && i + 1 < len(args) {
            run_mode = .Bench
            bench_scene = args[i + 1]
            i += 1
        } else if args[i] == "--frames" && i + 1 < len(args) {
            parsed_count, ok := strconv.parse_int(args[i + 1])
            if ok && parsed_count > 0 {
                bench_frame_count = parsed_count
            }
            i += 1
        }
    }

    prim_capacity := u32(PRIM_COUNT_BENCH_MAX) if run_mode == .Bench else u32(PRIM_COUNT_INTERACTIVE_MAX)
    frame_primitives = make([]Prim_Instance, prim_capacity)
    defer delete(frame_primitives)

    assert(wm_init())
    assert(rhi_init(prim_capacity))
    defer {
        rhi_shutdown()
        wm_shutdown()
    }

    switch run_mode {
    case .Shot:
        run_shot_mode(shot_path)
    case .Bench:
        run_bench_mode(bench_scene, bench_frame_count, startup_start_sec)
    case .Interactive:
        run_interactive_mode(startup_start_sec)
    }
}

run_shot_mode :: proc(out_path: string) {
    assert(len(out_path) > 0)

    target := rhi_offscreen_target_create(SHOT_WIDTH_PX, SHOT_HEIGHT_PX)
    defer rhi_offscreen_target_destroy(&target)

    staging_desc := d3d11.TEXTURE2D_DESC{
        Width          = SHOT_WIDTH_PX,
        Height         = SHOT_HEIGHT_PX,
        MipLevels      = 1,
        ArraySize      = 1,
        Format         = .R8G8B8A8_UNORM,
        SampleDesc     = { Count = 1 },
        Usage          = .STAGING,
        BindFlags      = {},
        CPUAccessFlags = { .READ },
    }
    staging_tex: ^d3d11.ITexture2D
    hr := d3d_device->CreateTexture2D(&staging_desc, nil, &staging_tex)
    assert(hr >= 0)
    defer staging_tex->Release()

    build_demo_scene(1.0)
    draw_scene(target.rtv, SHOT_WIDTH_PX, SHOT_HEIGHT_PX)
    d3d_device_context->CopyResource(staging_tex, target.texture)

    mapped: d3d11.MAPPED_SUBRESOURCE
    hr = d3d_device_context->Map(staging_tex, 0, .READ, {}, &mapped)
    assert(hr >= 0)
    defer d3d_device_context->Unmap(staging_tex, 0)

    out_cstr := strings.clone_to_cstring(out_path, context.temp_allocator)
    ok := stbi.write_png(out_cstr, SHOT_WIDTH_PX, SHOT_HEIGHT_PX, 4, mapped.pData, c.ptrdiff_t(mapped.RowPitch))
    assert(ok != 0)

    fmt.printfln("wrote %s (%dx%d)", out_path, SHOT_WIDTH_PX, SHOT_HEIGHT_PX)
}

run_bench_mode :: proc(scene_name: string, frame_count: int, startup_start_sec: f64) {
    assert(frame_count > 0)

    target := rhi_offscreen_target_create(BENCH_WIDTH_PX, BENCH_HEIGHT_PX)
    defer rhi_offscreen_target_destroy(&target)

    // Pre-allocate sample buffers before the measured loop so steady state stays at 0 heap allocs.
    cpu_samples_ms := make([]f64, frame_count)
    defer delete(cpu_samples_ms)
    gpu_samples_ms := make([dynamic]f64, 0, frame_count)
    defer delete(gpu_samples_ms)

    startup_alloc_count := alloc_counter.alloc_total_count

    for _ in 0 ..< BENCH_WARMUP_FRAMES {
        if scene_name == "100k" {
            build_bench_100k_scene(BENCH_WIDTH_PX, BENCH_HEIGHT_PX)
        } else {
            build_demo_scene(1.0)
        }
        gpu_timer_begin()
        draw_scene(target.rtv, BENCH_WIDTH_PX, BENCH_HEIGHT_PX)
        _, _ = gpu_timer_end(wait_for_oldest = true)
    }
    first_frame_ms := (os_time_now_sec() - startup_start_sec) * 1000.0

    alloc_frame_max := 0
    alloc_counter.in_frame = true
    for frame_index in 0 ..< frame_count {
        free_all(context.temp_allocator)
        alloc_counter.alloc_frame_count = 0

        frame_start_sec := os_time_now_sec()
        if scene_name == "100k" {
            build_bench_100k_scene(BENCH_WIDTH_PX, BENCH_HEIGHT_PX)
        } else {
            build_demo_scene(1.0)
        }
        gpu_timer_begin()
        draw_scene(target.rtv, BENCH_WIDTH_PX, BENCH_HEIGHT_PX)
        cpu_samples_ms[frame_index] = (os_time_now_sec() - frame_start_sec) * 1000.0

        // Read back the oldest in-flight slot outside the CPU timer so CPU measures submission only.
        if gpu_ms, ok := gpu_timer_end(wait_for_oldest = true); ok {
            append(&gpu_samples_ms, gpu_ms)
        }

        if alloc_counter.alloc_frame_count > alloc_frame_max {
            alloc_frame_max = alloc_counter.alloc_frame_count
        }
    }
    alloc_counter.in_frame = false

    slice.sort(cpu_samples_ms)
    slice.sort(gpu_samples_ms[:])

    cpu_p50_ms := cpu_samples_ms[len(cpu_samples_ms) * 50 / 100]
    cpu_p99_ms := cpu_samples_ms[len(cpu_samples_ms) * 99 / 100]
    cpu_max_ms := cpu_samples_ms[len(cpu_samples_ms) - 1]

    gpu_p50_ms, gpu_p99_ms, gpu_max_ms: f64
    if len(gpu_samples_ms) > 0 {
        gpu_p50_ms = gpu_samples_ms[len(gpu_samples_ms) * 50 / 100]
        gpu_p99_ms = gpu_samples_ms[len(gpu_samples_ms) * 99 / 100]
        gpu_max_ms = gpu_samples_ms[len(gpu_samples_ms) - 1]
    }

    fmt.printfln(
        "bench %s (%d frames @ %dx%d) | first_frame=%.2fms | startup_allocs=%d frame_allocs_max=%d",
        scene_name, frame_count, BENCH_WIDTH_PX, BENCH_HEIGHT_PX,
        first_frame_ms, startup_alloc_count, alloc_frame_max,
    )
    fmt.printfln(
        "  CPU: p50=%.3fms p99=%.3fms max=%.3fms | GPU (%d samples): p50=%.3fms p99=%.3fms max=%.3fms",
        cpu_p50_ms, cpu_p99_ms, cpu_max_ms,
        len(gpu_samples_ms), gpu_p50_ms, gpu_p99_ms, gpu_max_ms,
    )
}

run_interactive_mode :: proc(startup_start_sec: f64) {
    wm_window_show()

    // Render frame 0 immediately to measure startup-to-first-frame latency.
    render_frame(1)
    needs_redraw = false
    first_frame_ms := (os_time_now_sec() - startup_start_sec) * 1000.0
    fmt.printfln(
        "first_frame=%.2fms | startup_allocs=%d",
        first_frame_ms, alloc_counter.alloc_total_count,
    )

    alloc_counter.in_frame = true
    defer { alloc_counter.in_frame = false }

    for !wm_window_should_close() {
        if !needs_redraw {
            wm_wait_events()
        }

        free_all(context.temp_allocator)
        alloc_counter.alloc_frame_count = 0

        wm_process_events()
        if wm_window_should_close() do break

        if needs_redraw {
            render_frame(1)
            needs_redraw = false
        }
    }
}

render_frame :: proc(sync_interval: u32) {
    if !is_minimized && needs_resize {
        d3d_device_context->OMSetRenderTargets(0, nil, nil)
        if swapchain_rtv != nil {
            swapchain_rtv->Release()
            swapchain_rtv = nil
        }

        hr := dxgi_swapchain->ResizeBuffers(0, u32(client_width_px), u32(client_height_px), .UNKNOWN, {})
        assert(hr >= 0)

        rhi_swapchain_create_rtv()
        needs_resize = false
    }

    if !is_minimized {
        frame_start_sec := os_time_now_sec()
        build_demo_scene(dpi_scale)
        gpu_timer_begin()
        draw_scene(swapchain_rtv, client_width_px, client_height_px)
        if gpu_ms, ok := gpu_timer_end(wait_for_oldest = false); ok {
            gpu_last_time_ms = gpu_ms
        }
        cpu_last_time_ms = (os_time_now_sec() - frame_start_sec) * 1000.0

        dxgi_swapchain->Present(sync_interval, {})
    }

    title := fmt.tprintf(
        "%dx%d @ %.0f%% | cpu %.2fms gpu %.2fms | draws %d inst %d allocs %d",
        client_width_px, client_height_px, dpi_scale * 100,
        cpu_last_time_ms, gpu_last_time_ms,
        frame_draw_count, frame_instance_count, alloc_counter.alloc_frame_count,
    )
    wm_window_set_title(title)
}
