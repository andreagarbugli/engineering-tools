package framework

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:time"
import "base"
import "platform"
import "gfx"
import "font"
import "ui"
import "kit"

APP_OCCLUDED_WAIT_MS        :: 100
APP_IDLE_RELEASE_MS         :: 30_000 // No frame for this long: unused memory is given back
APP_STARTUP_STEP_COUNT      :: 15     // After these, or when first idle, start-up is over
APP_DEVICE_RECOVER_TRY_MAX  :: 20
APP_DEVICE_RECOVER_WAIT_MS  :: 250
APP_DROP_WARNING_PRIMS      :: 160 // Room made for the warning itself

// Builds in which DevTools and its key work.
Devtools_Access :: enum u8 {
    Debug_Builds,
    Always,
    Never,
}

App_Option :: enum u8 {
    Quit_On_Escape,    // If nothing in the UI used it
    Custom_Title_Bar,  // Draw it with kit_title_bar
    Asks_To_Close,     // See app_take_close_request
    No_Driver_Threads, // Less memory, slower first start
    Show_Debug_Hud,    // Open from the start, where allowed
}
App_Options :: bit_set[App_Option; u8]

App_Desc :: struct {
    title:         string,
    width:         ui.Size,         // Zeroed (.Fit) -> the platform decides; .Percent and .Grow are of the free screen area
    height:        ui.Size,
    options:       App_Options,
    prim_capacity: u32,             // 0 -> base.PRIM_COUNT_INTERACTIVE_MAX
    ui:            ui.Desc,         // 0 -> default
    theme_kind:    kit.Theme_Kind,  // Ignored if `theme` is set
    theme:         kit.Theme,
    fonts:         [font.Id][]byte, // Empty -> the built-in font
    devtools:      Devtools_Access,
    debug_hud_key: base.Key_Code,   // .None -> .F11
}

App_Frame_Proc :: #type proc(app: ^App, user_data: rawptr)

App_Flag :: enum u8 {
    Window_Shown,
    Memory_Released,    // Already done since the last frame
    Ram_Pages_Released, // The same
    In_Live_Resize,
    Devtools_Allowed,
    In_Frame,
}
App_Flags :: bit_set[App_Flag; u8]

DEBUG_HUD_KEY_DEFAULT :: base.Key_Code.F11

App :: struct {
    os:                platform.State,
    rhi:               gfx.State,
    prims:             base.Prim_Buffer,
    text:              font.State,
    input:             base.Input_State,
    ui:                ui.State,
    theme:             kit.Theme,
    window:            base.Window_Handle,
    debug_hud:         Debug_Hud_State,
    debug_hud_key:     base.Key_Code,
    devtools:          Devtools_State,
    device_generation: u32, // Changed: upload your textures again

    ui_zoom:           f32,
    last_frame_tick:   time.Tick,
    frame_start_tick:  time.Tick,
    cpu_last_duration: time.Duration,
    frame_alloc_count: int, // Optional, for the HUD

    options:           App_Options,
    flags:             App_Flags,
    startup_steps:     u8, // Left until start-up counts as over

    live_resize_proc:  App_Frame_Proc,
    live_resize_data:  rawptr,
}

@(private = "file")
app_clipboard_get :: proc(user_data: rawptr, allocator: mem.Allocator) -> (string, bool) {
    app := cast(^App)user_data
    if app == nil do return "", false
    return platform.clipboard_get(&app.os, app.window, allocator)
}

@(private = "file")
app_clipboard_set :: proc(user_data: rawptr, text: string) -> bool {
    app := cast(^App)user_data
    if app == nil do return false
    return platform.clipboard_set(&app.os, app.window, text)
}

@(private = "file")
app_atlas_reserve :: proc(user_data: rawptr, size_px: u16) -> (actual_px: u16) {
    return gfx.glyph_atlas_reserve(cast(^gfx.State)user_data, size_px)
}

@(private = "file")
app_atlas_upload :: proc(user_data: rawptr, x_px, y_px, width_px, height_px: u16, pixels: [^]u8, row_pitch_bytes: u32) {
    gfx.glyph_atlas_upload_rect(cast(^gfx.State)user_data, x_px, y_px, width_px, height_px, pixels, row_pitch_bytes)
}

@(private = "file")
app_on_os_live_resize :: proc(user_data: rawptr, window: base.Window_Handle) {
    app := cast(^App)user_data
    if app == nil || window != app.window || app.live_resize_proc == nil {
        return
    }
    // A button can resize the window in the middle of a frame, so the new size waits for the next one.
    if .In_Frame in app.flags {
        app.os.needs_redraw = true
        return
    }
    app.flags += { .In_Live_Resize }
    defer app.flags -= { .In_Live_Resize }

    // Windows runs its own loop until the edge is released, so app_step does not run.
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    base.input_begin_frame(&app.input, &app.os.events)
    if app_begin_frame(app) {
        app.live_resize_proc(app, app.live_resize_data)
        app_end_frame(app, 0)
    }
    base.input_end_frame(&app.os.events)
}

// Everything the GPU held is built again; glyphs re-rasterize on use.
@(private = "file", require_results)
app_recover_device :: proc(app: ^App) -> bool {
    for _ in 0 ..< APP_DEVICE_RECOVER_TRY_MAX {
        if gfx.recreate(&app.rhi) {
            font.reset_glyph_atlas(&app.text)
            win := platform.window_get(&app.os, app.window)
            win.needs_resize       = false
            app.device_generation += 1
            return true
        }
        time.sleep(APP_DEVICE_RECOVER_WAIT_MS * time.Millisecond) // The driver may still be restarting
    }
    return false
}

// Logical px for the OS layer. 0 = the platform decides.
@(private = "file", require_results)
app_window_lp :: proc(size: ui.Size, free_lp: f32) -> f32 {
    switch size.kind {
    case .Fit:      return 0
    case .Fixed_Lp: return size.value
    case .Percent:  return size.value * free_lp
    case .Grow:     return free_lp
    }
    return 0
}

@(require_results)
app_init :: proc(app: ^App, desc: App_Desc, allocator := context.allocator) -> (ok: bool) {
    assert(app != nil)
    mem.zero_item(app)
    app.ui_zoom = 1.0
    app.options = desc.options
    if desc.theme.ground != 0 {
        app.theme = desc.theme
    } else {
        app.theme = kit.theme_make_dark() if desc.theme_kind == .Dark else kit.theme_make_light()
    }

    ui.init(&app.ui, desc.ui, allocator)
    defer if !ok do ui.shutdown(&app.ui)

    if !platform.init(&app.os) do return false
    defer if !ok do platform.shutdown(&app.os)

    window_options: platform.Window_Options
    if .Custom_Title_Bar in desc.options do window_options += { .Custom_Title_Bar }
    if .Asks_To_Close    in desc.options do window_options += { .Asks_To_Close }

    free_lp := platform.screen_free_size_lp()
    win, win_ok := platform.window_create(&app.os, platform.Window_Desc{
        width_lp  = app_window_lp(desc.width,  free_lp.x),
        height_lp = app_window_lp(desc.height, free_lp.y),
        title     = desc.title if len(desc.title) > 0 else "App",
        options   = window_options,
    })
    if !win_ok do return false
    app.window = win
    app.ui.platform_io = ui.Platform_IO{
        user_data     = app,
        clipboard_get = app_clipboard_get,
        clipboard_set = app_clipboard_set,
    }

    prim_cap := desc.prim_capacity if desc.prim_capacity > 0 else u32(base.PRIM_COUNT_INTERACTIVE_MAX)
    base.prim_init(&app.prims, prim_cap, allocator)
    defer if !ok do base.prim_shutdown(&app.prims)

    if !gfx.init(&app.rhi, platform.window_native_handle(&app.os, app.window), prim_cap, .No_Driver_Threads in desc.options) do return false
    defer if !ok do gfx.shutdown(&app.rhi)

    platform.window_get(&app.os, app.window).needs_resize = false

    font.init(&app.text, { user_data = &app.rhi, reserve = app_atlas_reserve, upload = app_atlas_upload }, desc.fonts, allocator)
    app.ui.prims   = &app.prims
    app.ui.text    = &app.text
    app.ui.metrics = app.theme.metrics

    app.os.on_live_resize      = app_on_os_live_resize
    app.os.on_live_resize_data = app
    app.os.needs_redraw        = true // Draw once before the window shows
    app.last_frame_tick        = time.tick_now()
    app.startup_steps          = APP_STARTUP_STEP_COUNT
    app.debug_hud_key          = desc.debug_hud_key if desc.debug_hud_key != .None else DEBUG_HUD_KEY_DEFAULT
    if desc.devtools == .Always || (desc.devtools == .Debug_Builds && ODIN_DEBUG) {
        app.flags += { .Devtools_Allowed }
        app.debug_hud.open = .Show_Debug_Hud in desc.options
    }
    return true
}

app_shutdown :: proc(app: ^App) {
    assert(app != nil)
    app.os.on_live_resize      = nil
    app.os.on_live_resize_data = nil
    font.shutdown(&app.text)
    gfx.shutdown(&app.rhi)
    base.prim_shutdown(&app.prims)
    platform.shutdown(&app.os)
    ui.shutdown(&app.ui)
}

// Debug builds say on screen that a frame did not fit. The warning replaces the last shapes.
@(private = "file")
app_draw_drop_warning :: proc(app: ^App) {
    prims, ctx := &app.prims, &app.ui
    if prims.dropped_count == 0 && ctx.dropped_box_count == 0 do return

    text := fmt.tprintf("Too much for one frame: %d boxes missing (ui.Desc.box_capacity is %d)", ctx.dropped_box_count, len(ctx.boxes))
    if prims.dropped_count > 0 {
        text = fmt.tprintf("Too much for one frame: %d shapes missing (App_Desc.prim_capacity is %d)", prims.dropped_count, len(prims.items))
    }
    prims.count = min(prims.count, u32(max(len(prims.items) - APP_DROP_WARNING_PRIMS, 0)))

    scale   := ctx.dpi_scale
    font_px := 13.0 * scale
    pad_px  := 8.0 * scale
    text_px := ui.measure_text(ctx, font_px, text, .Sans_500)
    at_px   := [2]f32{ pad_px, f32(platform.window_get(&app.os, app.window).title_bar_height_px) + pad_px }
    fill    := app.theme.over
    base.prim_push(prims, { pos_px = at_px, size_px = text_px + pad_px * 2, radii_px = base.radii_all(4 * scale), fill_color = fill, kind = .Rect })
    _ = ui.draw_text(ctx, at_px + pad_px, font_px, base.color_more_readable(fill, base.rgba8(0, 0, 0, 255), base.rgba8(255, 255, 255, 255)), text, font_id = .Sans_500)
}

// The user wants to close the window: Alt+F4, the close button or the taskbar. The app answers with app_quit, or not.
@(require_results)
app_take_close_request :: proc(app: ^App) -> bool {
    win := platform.window_get(&app.os, app.window)
    defer win.close_requested = false
    return win.close_requested
}

// The current step is the last one.
app_quit :: proc(app: ^App) {
    app.os.should_quit = true
}

app_request_redraw :: proc(app: ^App) {
    app.os.needs_redraw = true
}

app_wake :: proc(app: ^App) {
    platform.wake(&app.os, app.window)
}

@(require_results)
app_kit :: proc(app: ^App) -> kit.Kit {
    return kit.create(&app.ui, &app.theme)
}

app_set_live_resize :: proc(app: ^App, frame_proc: App_Frame_Proc, user_data: rawptr = nil) {
    app.live_resize_proc = frame_proc
    app.live_resize_data = user_data
}

@(private = "file")
app_release_unused_memory :: proc(app: ^App) {
    if .Memory_Released in app.flags do return
    gfx.release_unused_memory(&app.rhi)
    app.flags += { .Memory_Released }
}

@(private = "file")
app_release_ram_pages :: proc(app: ^App) {
    if .Ram_Pages_Released in app.flags do return
    platform.release_ram_pages()
    app.flags += { .Ram_Pages_Released }
}

// Clears last frame's events, sleeps while idle, then reads new ones.
@(require_results)
app_step :: proc(app: ^App) -> bool {
    if platform.should_quit(&app.os) do return false

    base.input_end_frame(&app.os.events)

    // Most pages start-up touched are never used again.
    if app.startup_steps > 0 && .Window_Shown in app.flags {
        app.startup_steps = app.startup_steps - 1 if app.os.needs_redraw else 0
        if app.startup_steps == 0 do app_release_ram_pages(app)
    }

    if !app.os.needs_redraw {
        // An idle app wakes up once, to give memory back.
        woken := .Memory_Released not_in app.flags && platform.wait_events(&app.os, APP_IDLE_RELEASE_MS)
        if !woken {
            app_release_unused_memory(app)
            _ = platform.wait_events(&app.os)
        }
    }

    free_all(context.temp_allocator)
    platform.pump_events(&app.os)
    base.input_begin_frame(&app.input, &app.os.events)

    return !platform.should_quit(&app.os)
}

// False = nothing to draw (idle or minimized).
@(require_results)
app_begin_frame :: proc(app: ^App) -> bool {
    // Minimizing does not ask for a frame, so this comes before the test for one.
    win := platform.window_get(&app.os, app.window)
    if win.is_minimized {
        app.os.needs_redraw = false
        app_release_unused_memory(app)
        app_release_ram_pages(app)
        return false
    }

    if !app.os.needs_redraw && .In_Live_Resize not_in app.flags {
        return false
    }

    app.os.needs_redraw = false
    app.flags -= { .Memory_Released, .Ram_Pages_Released }

    if app.rhi.device_lost && !app_recover_device(app) {
        fmt.eprintln("app: the graphics device was lost and could not be rebuilt")
        app.os.should_quit = true
        return false
    }

    if win.needs_resize {
        gfx.resize(&app.rhi, win.client_width_px, win.client_height_px)
        win.needs_resize = false
    }

    now := time.tick_now()
    dt_s := clamp(f32(time.duration_seconds(time.tick_diff(app.last_frame_tick, now))), 0.001, 1.0 / 30.0)
    app.last_frame_tick  = now
    app.frame_start_tick = now

    font.begin_frame(&app.text)
    base.prim_reset(&app.prims)
    app.ui.metrics          = app.theme.metrics
    app.ui.focus_ring_color = app.theme.focus

    // The app's own buttons set `open` too.
    if .Devtools_Allowed not_in app.flags do app.debug_hud.open = false
    effective_scale := win.dpi_scale * app.ui_zoom
    devtools_px     := devtools_begin_frame(app, win.client_width_px, effective_scale)
    ui.begin_frame(
        &app.ui, app.window, &app.input, &app.os.events,
        win.client_width_px - devtools_px, win.client_height_px, effective_scale, dt_s,
    )

    app.ui.boxes[ui.BOX_ROOT].clip_px.z += f32(devtools_px)

    app.flags += { .In_Frame }
    return true
}

app_end_frame :: proc(app: ^App, sync_interval: u32 = 1) {
    win := platform.window_get(&app.os, app.window)

    if .Devtools_Allowed in app.flags {
        if base.input_consume_key_press(&app.os.events, app.debug_hud_key) {
            app.debug_hud.open = !app.debug_hud.open
            app.os.needs_redraw = true
        }
        if app.devtools.width_px > 0 {
            kit_devtools(app)
        } else if app.debug_hud.open {
            kit_debug_hud(app)
        }
    }

    kit.tooltip_show(app_kit(app))

    // Last: fields, popups, dialogs and drags get this Escape first.
    if .Quit_On_Escape in app.options && base.input_consume_key_press(&app.os.events, .Escape) {
        app.os.should_quit = true
    }

    if ui.end_frame(&app.ui) {
        app.os.needs_redraw = true
    }
    when ODIN_DEBUG do app_draw_drop_warning(app)
    platform.window_set_text_input(
        &app.os, app.window, app.ui.text_input_active, app.ui.text_input_pos_px, app.ui.text_input_height_px,
    )
    if is_dark := kit.theme_is_dark(&app.theme); is_dark != (.Dark_Frame in win.flags) {
        platform.window_set_dark_frame(&app.os, app.window, is_dark)
    }
    if .Custom_Title_Bar in win.flags {
        app_sync_title_bar_hit_rects(app, win)
    }
    platform.set_cursor(&app.os, app.ui.desired_cursor)

    gfx.set_clear_color(&app.rhi, base.color_to_f32(app.theme.ground))
    gfx.set_text_gamma(&app.rhi, app.theme.text_gamma)
    gfx.submit_frame(&app.rhi, base.prim_slice(&app.prims), win.client_width_px, win.client_height_px)

    app.cpu_last_duration = time.tick_diff(app.frame_start_tick, time.tick_now())
    draw_calls, instances := gfx.frame_stats(&app.rhi)
    debug_hud_record_frame(
        &app.debug_hud,
        f32(time.duration_milliseconds(app.cpu_last_duration)),
        gfx.gpu_last_ms(&app.rhi),
        draw_calls,
        instances,
    )
    app.flags -= { .In_Frame }
    switch gfx.present(&app.rhi, sync_interval) {
    case .Ok:
    case .Occluded:
        // No vsync to wait for: without this an animation behind a locked screen spins a core.
        _ = platform.wait_events(&app.os, APP_OCCLUDED_WAIT_MS)
    case .Device_Lost:
        app.os.needs_redraw = true // The next app_begin_frame rebuilds the device
    }

    if .Window_Shown not_in app.flags {
        platform.window_show(&app.os, app.window)
        app.flags += { .Window_Shown }
    }
}

// The pull loop as a callback, with live resize.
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
