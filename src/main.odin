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

TSN_Shaper_Kind :: enum u8 {
    Strict_Priority,
    TAS_802_1Qbv,
    CBS_802_1Qav,
    ATS_802_1Qcr,
}

TSN_Stream_Name_Buf :: struct {
    data: [64]u8,
    len:  int,
}

TSN_Stream_Demo :: struct {
    name:            TSN_Stream_Name_Buf `ui:"Stream Name"`,
    period_us:       u32                 `ui:"Cycle Period,us,min=10,max=1000000"`,
    max_frame_bytes: u32                 `ui:"Max Frame,B,min=64,max=1522"`,
    pcp:             u32                 `ui:"Priority (PCP),min=0,max=7"`,
    jitter_ms:       f32                 `ui:"Max Jitter,ms,min=0.001,max=10.0"`,
    shaper:          TSN_Shaper_Kind     `ui:"Traffic Shaper"`,
    enabled:         bool                `ui:"Schedule Enabled"`,
}

App_State :: struct {
    os:                OS_State,
    input:             Input_State,
    ui:                UI_State,
    theme:             UI_Theme,
    dock:              Dock_State,
    sample_stream:     TSN_Stream_Demo,
    main_window:       OS_Window_Handle,
    last_frame_tick:   time.Tick,
    cpu_last_duration: time.Duration,
    theme_kind:        Theme_Kind,
    flat_style:        bool,
    compass_drop:      bool,
    was_minimized:     bool,
    ui_zoom:           f32,
    font_preset:       Font_Preset,
    show_hud:          bool,
}

app_context:   runtime.Context
alloc_counter: Alloc_Counter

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
// Entry Point & Frame Loop
// =================================================================================================

app_on_live_resize :: proc(user_data: rawptr, window: OS_Window_Handle) {
    app := cast(^App_State)user_data
    if window == app.main_window {
        render_frame(app, 0)
    }
}

main :: proc() {
    alloc_counter.backing = context.allocator
    context.allocator = mem.Allocator{
        procedure = counting_allocation_proc,
        data      = &alloc_counter,
    }
    app_context = context

    startup_start_tick := time.tick_now()

    app := new(App_State)
    defer free(app)
    app.theme_kind = .Dark
    app.theme      = theme_make_dark()
    default_name  := "PLC_Axis_01_Cyclic"
    copy(app.sample_stream.name.data[:], default_name)
    app.sample_stream.name.len        = len(default_name)
    app.sample_stream.period_us       = 1000
    app.sample_stream.max_frame_bytes = 256
    app.sample_stream.pcp             = 6
    app.sample_stream.jitter_ms       = 0.025
    app.sample_stream.shaper          = .TAS_802_1Qbv
    app.sample_stream.enabled         = true
    app.ui_zoom                       = 1.0
    assert(os_init(&app.os))
    defer os_shutdown(&app.os)

    main_win, win_ok := os_window_create(&app.os, OS_Window_Desc{
        width_px  = 1280,
        height_px = 720,
        title     = "Engineering Tools",
    })
    assert(win_ok)
    app.main_window = main_win

    prim_capacity := u32(PRIM_COUNT_INTERACTIVE_MAX)
    frame_primitives = make([]Primitive_Instance, prim_capacity)
    defer delete(frame_primitives)

    assert(rhi_init(os_window_native_handle(&app.os, app.main_window), prim_capacity))
    defer rhi_shutdown()

    // Initial swap chain already matches the newly created window client size.
    os_window_get(&app.os, app.main_window).needs_resize = false

    text_init()
    defer text_shutdown()

    dock_init(&app.dock)
    defer dock_shutdown(&app.dock)

    // Register modal border-drag redraw callback now that RHI & text are ready.
    app.os.on_live_resize      = app_on_live_resize
    app.os.on_live_resize_data = app
    defer app.os.on_live_resize = nil

    os_window_show(&app.os, app.main_window)
    app.last_frame_tick = time.tick_now()
    render_frame(app, 1)

    app.os.needs_redraw = false
    tick_now := time.tick_now()
    first_frame_ms := time.tick_diff(startup_start_tick, tick_now)
    fmt.printfln("first_frame=%0.2fms", time.duration_milliseconds(first_frame_ms))

    alloc_counter.in_frame = true
    defer { alloc_counter.in_frame = false }

    for !os_should_quit(&app.os) {
        if !app.os.needs_redraw do os_wait_events(&app.os)

        free_all(context.temp_allocator)
        alloc_counter.alloc_frame_count = 0

        os_pump_events(&app.os)
        input_begin_frame(&app.input, &app.os.events)
        has_modal := app.dock.drag.active || app.dock.add_popup_group >= 0 || app.ui.text_edit.id != UI_ID_NONE
        if os_should_quit(&app.os) || (!has_modal && input_consume_key_press(&app.os.events, .Escape)) {
            app.os.should_quit = true
            break
        }

        if input_consume_key_press(&app.os.events, .F11) {
            os_window_toggle_fullscreen(&app.os, app.main_window)
            app.os.needs_redraw = true
        }
        if input_consume_key_press(&app.os.events, .F3) {
            app.show_hud = !app.show_hud
            app.os.needs_redraw = true
        }
        if input_consume_key_press(&app.os.events, .F2) {
            app.font_preset = .System_Segoe if app.font_preset == .IBM_Plex else .IBM_Plex
            alloc_counter.in_frame = false
            text_set_preset(app.font_preset)
            alloc_counter.in_frame = true
            app.os.needs_redraw = true
        }

        if app.os.needs_redraw {
            app.os.needs_redraw = false
            render_frame(app, 1)
        }

        input_end_frame(&app.os.events)
    }
}

render_frame :: proc(app: ^App_State, sync_interval: u32) {
    win := os_window_get(&app.os, app.main_window)
    if win.is_minimized {
        if !app.was_minimized {
            rhi_trim()
            app.was_minimized = true
        }
        return
    }
    app.was_minimized = false

    if win.needs_resize {
        rhi_resize(win.client_width_px, win.client_height_px)
        win.needs_resize = false
    }

    frame_start_tick := time.tick_now()
    dt_s := clamp(f32(time.duration_seconds(time.tick_diff(app.last_frame_tick, frame_start_tick))), 0.001, 1.0 / 30.0)
    app.last_frame_tick = frame_start_tick
    {
        text_begin_frame()

        mod_set := Key_Modifier_Set { .Ctrl }
        if input_consume_key_press(&app.os.events, .Plus, mod_set, true) {
            app.ui_zoom = min(app.ui_zoom + 0.125, 4.0)
            app.os.needs_redraw = true
        } else if input_consume_key_press(&app.os.events, .Minus, mod_set, true) {
            app.ui_zoom = max(app.ui_zoom - 0.125, 0.75)
            app.os.needs_redraw = true
        } else if input_consume_key_press(&app.os.events, .Digit_0, mod_set) {
            app.ui_zoom = 1.0
            app.os.needs_redraw = true
        }

        for i in 0 ..< min(app.dock.template_count, 9) {
            digit_key := Key_Code(int(Key_Code.Digit_1) + i)
            if input_consume_key_press(&app.os.events, digit_key, { .Alt }) {
                dock_select_workspace(&app.dock, i)
                app.os.needs_redraw = true
                break
            }
        }

        effective_scale := win.dpi_scale * app.ui_zoom

        ui_begin_frame(
            &app.ui, &app.os, app.main_window, &app.input, &app.os.events,
            win.client_width_px, win.client_height_px, effective_scale, dt_s,
        )
        build_demo_scene(app)
        if ui_end_frame(&app.ui) {
            app.os.needs_redraw = true
        }
        os_set_cursor(&app.os, app.ui.desired_cursor)
        draw_scene(win.client_width_px, win.client_height_px)
    }
    frame_end_tick := time.tick_now()
    app.cpu_last_duration = time.tick_diff(frame_start_tick, frame_end_tick)

    dxgi_swapchain->Present(sync_interval, {})

    title := fmt.tprintf(
        "%dx%d @ %.0f%% | cpu %v | draws %v inst %v allocs %v",
        win.client_width_px, win.client_height_px, win.dpi_scale * 100,
        app.cpu_last_duration,
        frame_draw_count, frame_instance_count, alloc_counter.alloc_frame_count,
    )
    os_window_set_title(&app.os, app.main_window, title)
}
