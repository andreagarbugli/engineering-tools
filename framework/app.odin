package framework

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:time"

APP_DEFAULT_WIDTH_PX  :: f32(1280.0)
APP_DEFAULT_HEIGHT_PX :: f32(720.0)

APP_OCCLUDED_WAIT_MS        :: 100
APP_DEVICE_RECOVER_TRY_MAX  :: 20
APP_DEVICE_RECOVER_WAIT_MS  :: 250

App_Desc :: struct {
    width_px:          f32,
    height_px:         f32,
    title:             string,
    prim_capacity:     u32,        // 0 -> PRIM_COUNT_INTERACTIVE_MAX
    ui:                UI_Desc,    // 0 fields -> default UI capacities
    theme_kind:        Theme_Kind, // default .Dark (ignored if `theme.ground != 0`)
    theme:             UI_Theme,   // Optional custom user-defined theme
    show_debug_hud:    bool,       // Start with Telemetry HUD open (otherwise press F11)
    disable_debug_hud: bool,       // Completely disable built-in F11 Telemetry HUD
    debug_hud_key:     Key_Code,   // .None -> .F11
    quit_on_escape:    bool,       // Demos: an Escape that nothing in the UI used closes the window
    custom_title_bar:  bool,       // Opt-in frameless Win32 title bar (use `kit_title_bar` in frame)
}

App_Frame_Proc :: #type proc(app: ^App, user_data: rawptr)

App_Flag :: enum u8 {
    Window_Shown,
    Was_Minimized,
    In_Live_Resize,
    Disable_Debug_Hud,
    Quit_On_Escape,
    In_Frame, // Between app_begin_frame and app_end_frame
}
App_Flags :: bit_set[App_Flag; u8]

DEBUG_HUD_KEY_DEFAULT :: Key_Code.F11

App :: struct {
    os:                OS_State,
    rhi:               RHI_State,
    prims:             Prim_Buffer,
    text:              Text_State,
    input:             Input_State,
    ui:                UI_State,
    theme:             UI_Theme,
    window:            OS_Window_Handle,
    debug_hud:         Debug_Hud_State,
    debug_hud_key:     Key_Code,
    device_generation: u32, // Bumped when the GPU device was rebuilt: upload your textures again

    ui_zoom:           f32,
    last_frame_tick:   time.Tick,
    frame_start_tick:  time.Tick,
    cpu_last_duration: time.Duration,
    frame_alloc_count: int, // Optional: caller can write per-frame alloc counter here for HUD display

    flags:             App_Flags,

    live_resize_proc:  App_Frame_Proc,
    live_resize_data:  rawptr,
}

@(private = "file")
app_clipboard_get :: proc(user_data: rawptr, allocator: mem.Allocator) -> (string, bool) {
    app := cast(^App)user_data
    if app == nil do return "", false
    return os_clipboard_get(&app.os, app.window, allocator)
}

@(private = "file")
app_clipboard_set :: proc(user_data: rawptr, text: string) -> bool {
    app := cast(^App)user_data
    if app == nil do return false
    return os_clipboard_set(&app.os, app.window, text)
}

@(private = "file")
app_on_os_live_resize :: proc(user_data: rawptr, window: OS_Window_Handle) {
    app := cast(^App)user_data
    if app == nil || window != app.window || app.live_resize_proc == nil {
        return
    }
    // Maximising or going fullscreen from a button resizes the window in the middle of a frame. The
    // UI state is half built then, so the new size waits for the next normal frame.
    if .In_Frame in app.flags {
        app.os.needs_redraw = true
        return
    }
    app.flags += { .In_Live_Resize }
    defer app.flags -= { .In_Live_Resize }

    // Windows runs its own message loop until the edge is released, so app_step does not run: each
    // of these frames gives back its own temporary memory and retires the events it has seen.
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    input_begin_frame(&app.input, &app.os.events)
    if app_begin_frame(app) {
        app.live_resize_proc(app, app.live_resize_data)
        app_end_frame(app, 0)
    }
    input_end_frame(&app.os.events)
}

// The GPU can disappear at any time. Everything it held is built again; glyphs re-rasterize on use.
@(private = "file", require_results)
app_recover_device :: proc(app: ^App) -> bool {
    for _ in 0 ..< APP_DEVICE_RECOVER_TRY_MAX {
        if rhi_recreate(&app.rhi) {
            text_reset_glyph_atlas(&app.text)
            win := os_window_get(&app.os, app.window)
            win.needs_resize       = false
            app.device_generation += 1
            return true
        }
        time.sleep(APP_DEVICE_RECOVER_WAIT_MS * time.Millisecond) // The driver may still be restarting
    }
    return false
}

@(require_results)
app_init :: proc(app: ^App, desc: App_Desc, allocator := context.allocator) -> (ok: bool) {
    assert(app != nil)
    mem.zero_item(app)
    app.ui_zoom = 1.0
    if desc.theme.ground != 0 {
        app.theme = desc.theme
    } else {
        app.theme = theme_make_dark() if desc.theme_kind == .Dark else theme_make_light()
    }

    ui_init(&app.ui, desc.ui, allocator)
    defer if !ok do ui_shutdown(&app.ui)

    if !os_init(&app.os) do return false
    defer if !ok do os_shutdown(&app.os)

    win, win_ok := os_window_create(&app.os, OS_Window_Desc{
        width_px         = desc.width_px if desc.width_px > 0 else APP_DEFAULT_WIDTH_PX,
        height_px        = desc.height_px if desc.height_px > 0 else APP_DEFAULT_HEIGHT_PX,
        title            = desc.title if len(desc.title) > 0 else "App",
        custom_title_bar = desc.custom_title_bar,
    })
    if !win_ok do return false
    app.window = win
    app.ui.platform_io = UI_Platform_IO{
        user_data     = app,
        clipboard_get = app_clipboard_get,
        clipboard_set = app_clipboard_set,
    }

    prim_cap := desc.prim_capacity if desc.prim_capacity > 0 else u32(PRIM_COUNT_INTERACTIVE_MAX)
    prim_init(&app.prims, prim_cap, allocator)
    defer if !ok do prim_shutdown(&app.prims)

    if !rhi_init(&app.rhi, os_window_native_handle(&app.os, app.window), prim_cap) do return false
    defer if !ok do rhi_shutdown(&app.rhi)

    os_window_get(&app.os, app.window).needs_resize = false

    text_init(&app.text, &app.rhi, {}, allocator)
    app.ui.prims   = &app.prims
    app.ui.text    = &app.text
    app.ui.rhi     = &app.rhi
    app.ui.metrics = app.theme.metrics

    app.os.on_live_resize      = app_on_os_live_resize
    app.os.on_live_resize_data = app
    app.os.needs_redraw        = true // render first frame before showing window
    app.last_frame_tick        = time.tick_now()
    app.debug_hud_key          = desc.debug_hud_key if desc.debug_hud_key != .None else DEBUG_HUD_KEY_DEFAULT
    if desc.quit_on_escape do app.flags += { .Quit_On_Escape }
    if desc.disable_debug_hud {
        app.flags += { .Disable_Debug_Hud }
    } else if desc.show_debug_hud {
        app.debug_hud.open = true
    }
    return true
}

app_shutdown :: proc(app: ^App) {
    assert(app != nil)
    app.os.on_live_resize      = nil
    app.os.on_live_resize_data = nil
    text_shutdown(&app.text)
    rhi_shutdown(&app.rhi)
    prim_shutdown(&app.prims)
    os_shutdown(&app.os)
    ui_shutdown(&app.ui)
}

app_request_redraw :: proc(app: ^App) {
    app.os.needs_redraw = true
}

app_wake :: proc(app: ^App) {
    os_wake(&app.os, app.window)
}

@(require_results)
app_kit :: proc(app: ^App) -> UI_Kit {
    return kit_make(&app.ui, &app.theme)
}

app_set_live_resize :: proc(app: ^App, frame_proc: App_Frame_Proc, user_data: rawptr = nil) {
    app.live_resize_proc = frame_proc
    app.live_resize_data = user_data
}

// Pull-loop pump: clears previous frame's events, sleeps when idle, pumps OS & input.
@(require_results)
app_step :: proc(app: ^App) -> bool {
    if os_should_quit(&app.os) do return false

    input_end_frame(&app.os.events)
    if !app.os.needs_redraw {
        os_wait_events(&app.os)
    }

    free_all(context.temp_allocator)
    os_pump_events(&app.os)
    input_begin_frame(&app.input, &app.os.events)

    return !os_should_quit(&app.os)
}

// Returns true when a frame should actually be built (skips idle/minimized frames).
@(require_results)
app_begin_frame :: proc(app: ^App) -> bool {
    if !app.os.needs_redraw && .In_Live_Resize not_in app.flags {
        return false
    }

    app.os.needs_redraw = false

    win := os_window_get(&app.os, app.window)
    if win.is_minimized {
        if .Was_Minimized not_in app.flags {
            rhi_trim(&app.rhi)
            app.flags += { .Was_Minimized }
        }
        return false
    }

    app.flags -= { .Was_Minimized }

    if app.rhi.device_lost && !app_recover_device(app) {
        fmt.eprintln("app: the graphics device was lost and could not be rebuilt")
        app.os.should_quit = true
        return false
    }

    if win.needs_resize {
        rhi_resize(&app.rhi, win.client_width_px, win.client_height_px)
        win.needs_resize = false
    }

    now := time.tick_now()
    dt_s := clamp(f32(time.duration_seconds(time.tick_diff(app.last_frame_tick, now))), 0.001, 1.0 / 30.0)
    app.last_frame_tick  = now
    app.frame_start_tick = now

    text_begin_frame(&app.text)
    prim_reset(&app.prims)
    app.ui.metrics          = app.theme.metrics
    app.ui.focus_ring_color = app.theme.focus

    effective_scale := win.dpi_scale * app.ui_zoom
    ui_begin_frame(
        &app.ui, app.window, &app.input, &app.os.events,
        win.client_width_px, win.client_height_px, effective_scale, dt_s,
    )

    app.flags += { .In_Frame }
    return true
}

app_end_frame :: proc(app: ^App, sync_interval: u32 = 1) {
    win := os_window_get(&app.os, app.window)

    if .Disable_Debug_Hud not_in app.flags {
        if input_consume_key_press(&app.os.events, app.debug_hud_key) {
            app.debug_hud.open = !app.debug_hud.open
            app.os.needs_redraw = true
        }
        if app.debug_hud.open {
            kit_debug_hud(app)
        }
    }

    // Last in line: fields, popups, dialogs and drags had their chance at this Escape first.
    if .Quit_On_Escape in app.flags && input_consume_key_press(&app.os.events, .Escape) {
        app.os.should_quit = true
    }

    if ui_end_frame(&app.ui) {
        app.os.needs_redraw = true
    }
    os_window_set_text_input(
        &app.os, app.window, app.ui.text_input_active, app.ui.text_input_pos_px, app.ui.text_input_height_px,
    )
    if is_dark := theme_is_dark(&app.theme); is_dark != (.Dark_Frame in win.flags) {
        os_window_set_dark_frame(&app.os, app.window, is_dark)
    }
    if .Custom_Title_Bar in win.flags {
        app_sync_title_bar_hit_rects(app, win)
    }
    os_set_cursor(&app.os, app.ui.desired_cursor)

    rhi_set_clear_color(&app.rhi, color_to_f32(app.theme.ground))
    rhi_set_text_gamma(&app.rhi, app.theme.text_gamma)
    rhi_submit_frame(&app.rhi, prim_slice(&app.prims), win.client_width_px, win.client_height_px)

    app.cpu_last_duration = time.tick_diff(app.frame_start_tick, time.tick_now())
    draw_calls, instances := rhi_frame_stats(&app.rhi)
    debug_hud_record_frame(
        &app.debug_hud,
        f32(time.duration_milliseconds(app.cpu_last_duration)),
        rhi_gpu_last_ms(&app.rhi),
        draw_calls,
        instances,
    )
    app.flags -= { .In_Frame }
    switch rhi_present(&app.rhi, sync_interval) {
    case .Ok:
    case .Occluded:
        // No vsync to wait for: without this pause an animation behind a locked screen spins a core.
        os_wait_events(&app.os, APP_OCCLUDED_WAIT_MS)
    case .Device_Lost:
        app.os.needs_redraw = true // The next app_begin_frame rebuilds the device
    }

    if .Window_Shown not_in app.flags {
        os_window_show(&app.os, app.window)
        app.flags += { .Window_Shown }
    }
}

// Optional Sokol-style convenience built directly on top of the pull loop (auto live-resize!).
app_run_raw :: proc(app: ^App, frame_proc: App_Frame_Proc, user_data: rawptr = nil) {
    app_set_live_resize(app, frame_proc, user_data)
    defer app_set_live_resize(app, nil, nil)

    for app_step(app) {
        if app_begin_frame(app) {
            frame_proc(app, user_data)
            app_end_frame(app)
        }
    }
}

app_run_poly :: proc(app: ^App, data: ^$T, on_frame: proc(app: ^App, data: ^T)) {
    Trampoline :: struct {
        data:     ^T,
        on_frame: proc(app: ^App, data: ^T)
    }

    tramp := Trampoline{
        data     = data,
        on_frame = on_frame
    }
    app_run_raw(app, proc(host: ^App, raw: rawptr) {
        t := cast(^Trampoline)raw
        t.on_frame(host, t.data)
    }, &tramp)
}

app_run :: proc {
    app_run_raw,
    app_run_poly,
}
