package main

import "base:runtime"

import "core:fmt"
import "core:mem"
import "core:time"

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

Alloc_Counter :: struct {
    backing:           mem.Allocator,
    alloc_frame_count: int,
    alloc_total_count: int,
    in_frame:          bool,
}

app_context:       runtime.Context
alloc_counter:     Alloc_Counter
cpu_last_duration: time.Duration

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
    startup_start_tick := time.tick_now()

    prim_capacity := u32(PRIM_COUNT_INTERACTIVE_MAX)

    frame_primitives = make([]Primitive_Instance, prim_capacity)
    defer delete(frame_primitives)

    assert(wm_init(Window_Desc{ 1280, 720 }))
    assert(rhi_init(prim_capacity))
    text_init()
    defer {
        text_shutdown()
        rhi_shutdown()
        wm_shutdown()
    }

    wm_window_show()
    render_frame(1)

    needs_redraw = false
    tick_now := time.tick_now()
    first_frame_ms := time.tick_diff(startup_start_tick, tick_now)
    fmt.printfln("first_frame=%0.2fms", time.duration_milliseconds(first_frame_ms))

    alloc_counter.in_frame = true
    defer { alloc_counter.in_frame = false }

    for !wm_window_should_close() {
        if !needs_redraw do wm_wait_events()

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
        rhi_resize()
        needs_resize = false
    }

    if !is_minimized {
        frame_start_tick := time.tick_now()
        {
            build_demo_scene(dpi_scale)
            draw_scene(client_width_px, client_height_px)
        }
        frame_end_tick := time.tick_now()
        cpu_last_duration = time.tick_diff(frame_start_tick, frame_end_tick)

        dxgi_swapchain->Present(sync_interval, {})
    }

    title := fmt.tprintf(
        "%dx%d @ %.0f%% | cpu %v | draws %v inst %v allocs %v",
        client_width_px, client_height_px, dpi_scale * 100,
        cpu_last_duration,
        frame_draw_count, frame_instance_count, alloc_counter.alloc_frame_count,
    )
    wm_window_set_title(title)
}
