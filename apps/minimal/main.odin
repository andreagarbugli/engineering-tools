package main

import "core:fmt"
import "core:time"

import fw "../../framework"

// =================================================================================================
// Minimal Standalone App — Proves `framework/` Works With Zero Docking & Zero JSON Assets
// Build & run: `build.bat debug minimal && build\minimal.exe`
// =================================================================================================

Minimal_App :: struct {
    os:              fw.OS_State,
    input:           fw.Input_State,
    ui:              fw.UI_State,
    theme:           fw.UI_Theme,
    win:             fw.OS_Window_Handle,
    last_frame_tick: time.Tick,
    dark_mode:       bool,
    clicks:          int,
    name_buf:        [64]u8,
    name_len:        int,
}

minimal_on_live_resize :: proc(user_data: rawptr, window: fw.OS_Window_Handle) {
    app := cast(^Minimal_App)user_data
    if window == app.win do minimal_render(app, 0)
}

minimal_render :: proc(app: ^Minimal_App, sync_interval: u32) {
    win := fw.os_window_get(&app.os, app.win)
    if win.is_minimized do return
    if win.needs_resize {
        fw.rhi_resize(win.client_width_px, win.client_height_px)
        win.needs_resize = false
    }

    now  := time.tick_now()
    dt_s := clamp(f32(time.duration_seconds(time.tick_diff(app.last_frame_tick, now))), 0.001, 1.0 / 30.0)
    app.last_frame_tick = now

    fw.text_begin_frame()
    fw.prim_reset()

    app.theme = fw.theme_make_dark() if app.dark_mode else fw.theme_make_light()
    fw.rhi_set_clear_color(app.theme.ground_f32)
    fw.rhi_set_text_gamma(app.theme.text_gamma)

    fw.ui_begin_frame(
        &app.ui, &app.os, app.win, &app.input, &app.os.events,
        win.client_width_px, win.client_height_px, win.dpi_scale, dt_s,
    )

    k := fw.kit_make(&app.ui, &app.theme)
    if fw.ui_col(k.ui, { id = "root", width = fw.ui_grow(), height = fw.ui_grow(), pad_px = { 24, 24 }, gap_px = 14 }) {
        fw.kit_heading(k, "Minimal Framework Example", 16.0)
        fw.kit_label(k, "Standalone native GPU UI with zero docking or app assets.", .Secondary)

        if fw.ui_col(k.ui, { id = "card", width = fw.ui_px(360), pad_px = { 16, 14 }, gap_px = 10, style = fw.style_island(k.theme) }) {
            fw.kit_label(k, "Your Name", .Secondary)
            if fw.kit_text_field(k, "name", app.name_buf[:], &app.name_len, "Type something...") {
                app.os.needs_redraw = true
            }

            if fw.ui_row(k.ui, { id = "actions", gap_px = 10, cross_align = .Center }) {
                if fw.kit_button(k, fmt.tprintf("Clicked %d###btn", app.clicks), true).clicked {
                    app.clicks += 1
                    app.os.needs_redraw = true
                }
                if fw.kit_switch(k, "Dark Theme###dark_sw", &app.dark_mode).clicked {
                    app.os.needs_redraw = true
                }
            }
        }
    }

    if fw.ui_end_frame(&app.ui) do app.os.needs_redraw = true
    fw.os_set_cursor(&app.os, app.ui.desired_cursor)
    fw.draw_scene(win.client_width_px, win.client_height_px)
    fw.rhi_present(sync_interval)
}

main :: proc() {
    app := new(Minimal_App)
    defer free(app)
    app.dark_mode = true
    copy(app.name_buf[:], "Odin")
    app.name_len = 4

    assert(fw.os_init(&app.os))
    defer fw.os_shutdown(&app.os)

    win, ok := fw.os_window_create(&app.os, { 640, 360, "Minimal Framework Example" })
    assert(ok)
    app.win = win

    fw.prim_init(fw.PRIM_COUNT_INTERACTIVE_MAX)
    defer fw.prim_shutdown()

    assert(fw.rhi_init(fw.os_window_native_handle(&app.os, app.win), fw.PRIM_COUNT_INTERACTIVE_MAX))
    defer fw.rhi_shutdown()
    fw.os_window_get(&app.os, app.win).needs_resize = false

    fw.text_init()
    defer fw.text_shutdown()

    app.os.on_live_resize      = minimal_on_live_resize
    app.os.on_live_resize_data = app
    defer app.os.on_live_resize = nil

    fw.os_window_show(&app.os, app.win)
    app.last_frame_tick = time.tick_now()
    minimal_render(app, 1)
    app.os.needs_redraw = false

    for !fw.os_should_quit(&app.os) {
        if !app.os.needs_redraw do fw.os_wait_events(&app.os)
        free_all(context.temp_allocator)

        fw.os_pump_events(&app.os)
        fw.input_begin_frame(&app.input, &app.os.events)
        if fw.os_should_quit(&app.os) do break

        if app.os.needs_redraw {
            app.os.needs_redraw = false
            minimal_render(app, 1)
        }
        fw.input_end_frame(&app.os.events)
    }
}
