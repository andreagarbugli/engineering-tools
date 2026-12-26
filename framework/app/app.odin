package app

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:time"
import "../base"
import "../platform"
import "../gfx"
import "../font"
import "../ui"
import "../kit"

OCCLUDED_WAIT_MS        :: 100
IDLE_RELEASE_MS         :: 30_000 // No frame for this long: unused memory is given back
LIVE_RESIZE_MIN_MS      :: 8.0    // Cap modal drag-resize redraws at ~120 Hz
STARTUP_STEP_COUNT      :: 15     // After these, or when first idle, start-up is over
DEVICE_RECOVER_TRY_MAX  :: 20
DEVICE_RECOVER_WAIT_MS  :: 250
DROP_WARNING_PRIMS      :: 160  // Room made for the warning itself
FRAME_HASH_PRIM_MAX     :: u32(4096) // Skip hashing huge active canvas frames

// Builds in which DevTools and its key work.
Devtools_Access :: enum u8 {
    Debug_Builds,
    Always,
    Never,
}

Option :: enum u8 {
    Quit_On_Escape,    // If nothing in the UI used it
    Custom_Title_Bar,  // Draw it with title_bar
    Asks_To_Close,     // See take_close_request
    No_Driver_Threads, // Less memory, slower first start
    Show_Debug_Hud,    // Open from the start, where allowed
}
Options :: bit_set[Option; u8]

Desc :: struct {
    title:         string,
    width:         ui.Size,         // Zeroed (.Fit) -> the platform decides; .Percent and .Grow are of the free screen area
    height:        ui.Size,
    options:       Options,
    prim_capacity: u32,             // 0 -> base.PRIM_COUNT_INTERACTIVE_MAX
    ui:            ui.Desc,         // 0 -> default
    theme_kind:    kit.Theme_Kind,  // Ignored if `theme` is set
    theme:         kit.Theme,
    devtools:      Devtools_Access,
    debug_hud_key: base.Key_Code,   // .None -> .F11
}

Frame_Proc :: #type proc(host: ^App, user_data: rawptr)

Flag :: enum u8 {
    Window_Shown,
    Memory_Released,    // Already done since the last frame
    Ram_Pages_Released, // The same
    In_Live_Resize,
    Devtools_Allowed,
    In_Frame,
}
Flags :: bit_set[Flag; u8]

DEBUG_HUD_KEY_DEFAULT :: base.Key_Code.F11

App :: struct {
    os:                platform.State,
    rhi:               gfx.State,
    prims:             base.Prim_Buffer,
    text:              font.State,
    input:             base.Input_State,
    ui:                ui.State,
    theme:             kit.Theme,
    fonts:             kit.Fonts, // Zero = the built-in font. Not in the theme, which many apps make again every frame
    window:            base.Window_Handle,
    debug_hud:         Debug_Hud_State,
    debug_hud_key:     base.Key_Code,
    devtools:          Devtools_State,
    device_generation: u32, // Changed: upload your textures again

    ui_zoom:               f32,
    last_frame_tick:       time.Tick,
    last_live_resize_tick: time.Tick,
    frame_start_tick:      time.Tick,
    cpu_last_duration: time.Duration,
    frame_alloc_count: int, // Optional, for the HUD
    last_frame_hash:       u64,
    last_frame_hash_valid: bool,

    options:           Options,
    flags:             Flags,
    startup_steps:     u8, // Left until start-up counts as over

    live_resize_proc:  Frame_Proc,
    live_resize_data:  rawptr,
}

@(private = "file")
clipboard_get :: proc(user_data: rawptr, allocator: mem.Allocator) -> (string, bool) {
    host := cast(^App)user_data
    if host == nil do return "", false
    return platform.clipboard_get(&host.os, host.window, allocator)
}

@(private = "file")
clipboard_set :: proc(user_data: rawptr, text: string) -> bool {
    host := cast(^App)user_data
    if host == nil do return false
    return platform.clipboard_set(&host.os, host.window, text)
}

@(private = "file")
atlas_reserve :: proc(user_data: rawptr, size_px: u16) -> (actual_px: u16) {
    return gfx.glyph_atlas_reserve(cast(^gfx.State)user_data, size_px)
}

@(private = "file")
atlas_upload :: proc(user_data: rawptr, x_px, y_px, width_px, height_px: u16, pixels: [^]u8, row_pitch_bytes: u32) {
    gfx.glyph_atlas_upload_rect(cast(^gfx.State)user_data, x_px, y_px, width_px, height_px, pixels, row_pitch_bytes)
}

@(private = "file")
on_os_live_resize :: proc(user_data: rawptr, window: base.Window_Handle) {
    host := cast(^App)user_data
    if host == nil || window != host.window || host.live_resize_proc == nil {
        return
    }
    // A button can resize the window in the middle of a frame, so the new size waits for the next one.
    if .In_Frame in host.flags {
        host.os.needs_redraw = true
        return
    }
    now := time.tick_now()
    if host.last_live_resize_tick._nsec != 0 &&
       time.duration_milliseconds(time.tick_diff(host.last_live_resize_tick, now)) < LIVE_RESIZE_MIN_MS {
        host.os.needs_redraw = true
        return
    }
    host.last_live_resize_tick = now

    host.flags += { .In_Live_Resize }
    defer host.flags -= { .In_Live_Resize }

    // Windows runs its own loop until the edge is released, so step() does not run.
    // Leave os.events intact so WM_SIZE outside a modal drag never drops queued input events.
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    if begin_frame(host) {
        host.live_resize_proc(host, host.live_resize_data)
        end_frame(host, 0)
    }
}

// Everything the GPU held is built again; glyphs re-rasterize on use.
@(private = "file", require_results)
recover_device :: proc(host: ^App) -> bool {
    for _ in 0 ..< DEVICE_RECOVER_TRY_MAX {
        if gfx.recreate(&host.rhi) {
            font.reset_glyph_atlas(&host.text)
            win := platform.window_get(&host.os, host.window)
            win.needs_resize           = false
            host.last_frame_hash_valid = false
            host.device_generation    += 1
            return true
        }
        time.sleep(DEVICE_RECOVER_WAIT_MS * time.Millisecond) // The driver may still be restarting
    }
    return false
}

// Logical px for the OS layer. 0 = the platform decides.
@(private = "file", require_results)
window_lp :: proc(size: ui.Size, free_lp: f32) -> f32 {
    switch size.kind {
    case .Fit:      return 0
    case .Fixed_Lp: return size.value
    case .Percent:  return size.value * free_lp
    case .Grow:     return free_lp
    }
    return 0
}

@(require_results)
init :: proc(host: ^App, desc: Desc, allocator := context.allocator) -> (ok: bool) {
    assert(host != nil)
    mem.zero_item(host)
    host.ui_zoom = 1.0
    host.options = desc.options
    if desc.theme.ground != 0 {
        host.theme = desc.theme
    } else {
        host.theme = kit.theme_make_dark() if desc.theme_kind == .Dark else kit.theme_make_light()
    }

    ui.init(&host.ui, desc.ui, allocator)
    defer if !ok do ui.shutdown(&host.ui)

    if !platform.init(&host.os) do return false
    defer if !ok do platform.shutdown(&host.os)

    window_options: platform.Window_Options
    if .Custom_Title_Bar in desc.options do window_options += { .Custom_Title_Bar }
    if .Asks_To_Close    in desc.options do window_options += { .Asks_To_Close }

    free_lp := platform.screen_free_size_lp()
    win, win_ok := platform.window_create(&host.os, platform.Window_Desc{
        width_lp  = window_lp(desc.width,  free_lp.x),
        height_lp = window_lp(desc.height, free_lp.y),
        title     = desc.title if len(desc.title) > 0 else "App",
        options   = window_options,
    })
    if !win_ok do return false
    host.window = win
    host.ui.platform_io = ui.Platform_IO{
        user_data     = host,
        clipboard_get = clipboard_get,
        clipboard_set = clipboard_set,
    }

    prim_cap := desc.prim_capacity if desc.prim_capacity > 0 else u32(base.PRIM_COUNT_INTERACTIVE_MAX)
    base.prim_init(&host.prims, prim_cap, allocator)
    defer if !ok do base.prim_shutdown(&host.prims)

    if !gfx.init(&host.rhi, platform.window_native_handle(&host.os, host.window), prim_cap, .No_Driver_Threads in desc.options) do return false
    defer if !ok do gfx.shutdown(&host.rhi)

    platform.window_get(&host.os, host.window).needs_resize = false

    font.init(&host.text, { user_data = &host.rhi, reserve = atlas_reserve, upload = atlas_upload }, allocator)
    host.ui.prims   = &host.prims
    host.ui.text    = &host.text
    host.ui.metrics = host.theme.metrics

    host.os.on_live_resize      = on_os_live_resize
    host.os.on_live_resize_data = host
    host.os.needs_redraw        = true // Draw once before the window shows
    host.last_frame_tick        = time.tick_now()
    host.startup_steps          = STARTUP_STEP_COUNT
    host.debug_hud_key          = desc.debug_hud_key if desc.debug_hud_key != .None else DEBUG_HUD_KEY_DEFAULT
    if desc.devtools == .Always || (desc.devtools == .Debug_Builds && ODIN_DEBUG) {
        host.flags += { .Devtools_Allowed }
        host.debug_hud.open = .Show_Debug_Hud in desc.options
    }
    return true
}

shutdown :: proc(host: ^App) {
    assert(host != nil)
    host.os.on_live_resize      = nil
    host.os.on_live_resize_data = nil
    font.shutdown(&host.text)
    gfx.shutdown(&host.rhi)
    base.prim_shutdown(&host.prims)
    platform.shutdown(&host.os)
    ui.shutdown(&host.ui)
}

// The id table holds one box per id, so of widgets with the same id only the last one gets the mouse.
@(private = "file")
shared_id_warning :: proc(ctx: ^ui.State) -> (text: string) {
    WIDGET_FLAGS :: ui.Box_Flags{ .Clickable, .Draggable, .Focusable, .Scroll_X, .Scroll_Y, .Takes_Wheel }
    count := 0
    label := ""
    for &box, box_idx in ctx.boxes[:ctx.box_count] {
        if box.id == base.ID_NIL || box.flags & WIDGET_FLAGS == {} do continue
        rect, _ := ui.prev_rect(ctx, box.id) // After the layout: already this frame's
        if rect == box.rect do continue
        count += 1
        if label == "" do label = ctx.box_draws[box_idx].text
    }
    if count == 0 do return ""
    if label == "" do label = "name"
    return fmt.tprintf("%d widgets do not react, another one has the same id. Make it unique: \"%s##1\"", count, label)
}

// Debug builds say on screen what is wrong with a frame. The warning replaces the last shapes.
@(private = "file")
draw_debug_warning :: proc(host: ^App) {
    prims, ctx := &host.prims, &host.ui
    text := ""
    if prims.dropped_count > 0 {
        text = fmt.tprintf("Too much for one frame: %d shapes missing (app.Desc.prim_capacity is %d)", prims.dropped_count, len(prims.items))
    } else if ctx.dropped_box_count > 0 {
        text = fmt.tprintf("Too much for one frame: %d boxes missing (ui.Desc.box_capacity is %d)", ctx.dropped_box_count, len(ctx.boxes))
    } else if ctx.debug_duplicate_id_count > 0 {
        text = shared_id_warning(ctx)
    }
    if text == "" do return
    prims.count = min(prims.count, u32(max(len(prims.items) - DROP_WARNING_PRIMS, 0)))

    scale   := ctx.dpi_scale
    font_px := 13.0 * scale
    pad_px  := 8.0 * scale
    text_px := ui.measure_text(ctx, font_px, text)
    at_px   := [2]f32{ pad_px, f32(platform.window_get(&host.os, host.window).title_bar_height_px) + pad_px }
    fill    := host.theme.over
    base.prim_push(prims, { pos_px = at_px, size_px = text_px + pad_px * 2, radii_px = base.radii_all(4 * scale), fill_color = fill, kind = .Rect })
    _ = ui.draw_text(ctx, at_px + pad_px, font_px, base.color_more_readable(fill, base.rgba8(0, 0, 0, 255), base.rgba8(255, 255, 255, 255)), text)
}

// The user wants to close the window: Alt+F4, the close button or the taskbar. The app answers with quit(), or not.
@(require_results)
take_close_request :: proc(host: ^App) -> bool {
    win := platform.window_get(&host.os, host.window)
    defer win.close_requested = false
    return win.close_requested
}

// The current step is the last one.
quit :: proc(host: ^App) {
    host.os.should_quit = true
}

request_redraw :: proc(host: ^App) {
    host.os.needs_redraw = true
}

wake :: proc(host: ^App) {
    platform.wake(&host.os, host.window)
}

@(require_results)
make_kit :: proc(host: ^App) -> kit.Kit {
    return kit.create(&host.ui, &host.theme, host.fonts)
}

set_live_resize :: proc(host: ^App, frame_proc: Frame_Proc, user_data: rawptr = nil) {
    host.live_resize_proc = frame_proc
    host.live_resize_data = user_data
}

@(private = "file")
release_unused_memory :: proc(host: ^App) {
    if .Memory_Released in host.flags do return
    gfx.release_unused_memory(&host.rhi)
    host.flags += { .Memory_Released }
}

@(private = "file")
release_ram_pages :: proc(host: ^App) {
    if .Ram_Pages_Released in host.flags do return
    platform.release_ram_pages()
    host.flags += { .Ram_Pages_Released }
}

// Clears last frame's events, sleeps while idle, then reads new ones.
@(require_results)
step :: proc(host: ^App) -> bool {
    if platform.should_quit(&host.os) do return false

    base.input_end_frame(&host.os.events)

    // Most pages start-up touched are never used again.
    if host.startup_steps > 0 && .Window_Shown in host.flags {
        host.startup_steps = host.startup_steps - 1 if host.os.needs_redraw else 0
        if host.startup_steps == 0 do release_ram_pages(host)
    }

    if !host.os.needs_redraw {
        if host.ui.next_wakeup_ms > 0 {
            if !platform.wait_events(&host.os, host.ui.next_wakeup_ms) {
                host.os.needs_redraw = true
            }
        } else {
            // An idle app wakes up once, to give memory back.
            woken := .Memory_Released not_in host.flags && platform.wait_events(&host.os, IDLE_RELEASE_MS)
            if !woken {
                release_unused_memory(host)
                _ = platform.wait_events(&host.os)
            }
        }
    }

    gfx.wait_for_frame(&host.rhi)
    free_all(context.temp_allocator)
    platform.pump_events(&host.os)
    base.input_begin_frame(&host.input, &host.os.events)

    return !platform.should_quit(&host.os)
}

// False = nothing to draw (idle or minimized).
@(require_results)
begin_frame :: proc(host: ^App) -> bool {
    // Minimizing does not ask for a frame, so this comes before the test for one.
    win := platform.window_get(&host.os, host.window)
    if win.is_minimized {
        host.os.needs_redraw = false
        release_unused_memory(host)
        release_ram_pages(host)
        return false
    }

    if !host.os.needs_redraw && .In_Live_Resize not_in host.flags {
        return false
    }

    host.os.needs_redraw = false
    host.flags -= { .Memory_Released, .Ram_Pages_Released }

    if host.rhi.device_lost && !recover_device(host) {
        fmt.eprintln("app: the graphics device was lost and could not be rebuilt")
        host.os.should_quit = true
        return false
    }

    if win.needs_resize {
        gfx.resize(&host.rhi, win.client_width_px, win.client_height_px)
        win.needs_resize           = false
        host.last_frame_hash_valid = false
    }

    now := time.tick_now()
    dt_s := clamp(f32(time.duration_seconds(time.tick_diff(host.last_frame_tick, now))), 0.001, 1.0 / 30.0)
    host.last_frame_tick  = now
    host.frame_start_tick = now

    font.begin_frame(&host.text)
    base.prim_reset(&host.prims)
    host.ui.metrics          = host.theme.metrics
    host.ui.focus_ring_color = host.theme.focus

    // The app's own buttons set `open` too.
    if .Devtools_Allowed not_in host.flags do host.debug_hud.open = false
    effective_scale := win.dpi_scale * host.ui_zoom
    devtools_px     := devtools_begin_frame(host, win.client_width_px, effective_scale)
    ui.begin_frame(
        &host.ui, host.window, &host.input, &host.os.events,
        win.client_width_px - devtools_px, win.client_height_px, effective_scale, dt_s,
        win.safe_insets_px,
    )

    host.ui.boxes[ui.BOX_ROOT].clip_px.z += f32(devtools_px)

    host.flags += { .In_Frame }
    return true
}

@(private = "file")
frame_hash_mix :: #force_inline proc(h, v: u64) -> u64 {
    x := (h ~ v) * 0xbf58476d1ce4e5b9
    return x ~ (x >> 27)
}

@(private = "file", require_results)
frame_visual_hash :: proc(host: ^App, width_px, height_px: i32) -> u64 {
    h := u64(0xcbf29ce484222325)
    h = frame_hash_mix(h, (u64(u32(width_px)) << 32) | u64(u32(height_px)))
    h = frame_hash_mix(h, host.rhi.content_revision)
    h = frame_hash_mix(h, (u64(u32(host.theme.ground)) << 32) | u64(transmute(u32)host.theme.text_gamma))
    h = frame_hash_mix(h, (u64(host.prims.count) << 32) | u64(host.prims.root_count))
    h = frame_hash_mix(h, u64(host.prims.layer_pass_count))

    prims := base.prim_slice(&host.prims)
    if len(prims) > 0 {
        words := (cast([^]u64)raw_data(prims))[:len(prims) * (size_of(base.Primitive_Instance) / size_of(u64))]
        for w in words do h = frame_hash_mix(h, w)
    }
    passes := base.prim_layer_passes(&host.prims)
    for &p in passes {
        h = frame_hash_mix(h, (u64(p.first_prim) << 32) | u64(p.prim_count))
        h = frame_hash_mix(h, (u64(transmute(u32)p.rect_px.x_px) << 32) | u64(transmute(u32)p.rect_px.y_px))
        h = frame_hash_mix(h, (u64(transmute(u32)p.rect_px.width_px) << 32) | u64(transmute(u32)p.rect_px.height_px))
        h = frame_hash_mix(h, (u64(transmute(u32)p.radii_px.x) << 32) | u64(transmute(u32)p.radii_px.y))
        h = frame_hash_mix(h, (u64(transmute(u32)p.radii_px.z) << 32) | u64(transmute(u32)p.radii_px.w))
        h = frame_hash_mix(h, (u64(transmute(u32)p.opacity) << 32) | u64(p.composite_idx))
        h = frame_hash_mix(h, u64(u16(p.parent_pass)))
    }
    return h
}

end_frame :: proc(host: ^App, sync_interval: u32 = 1) {
    win := platform.window_get(&host.os, host.window)

    if .Devtools_Allowed in host.flags {
        if base.input_consume_key_press(&host.os.events, host.debug_hud_key) {
            host.debug_hud.open = !host.debug_hud.open
            host.os.needs_redraw = true
        }
        if host.devtools.width_px > 0 {
            devtools(host)
        } else if host.debug_hud.open {
            debug_hud(host)
        }
    }

    kit.tooltip_show(make_kit(host))

    // Last: fields, popups, dialogs and drags get this Escape first.
    if .Quit_On_Escape in host.options && base.input_consume_key_press(&host.os.events, .Escape) {
        host.os.should_quit = true
    }

    if ui.end_frame(&host.ui) {
        host.os.needs_redraw = true
    }
    when ODIN_DEBUG do draw_debug_warning(host)
    platform.window_set_text_input(
        &host.os, host.window, host.ui.text_input_active, host.ui.text_input_pos_px, host.ui.text_input_height_px,
    )
    if is_dark := kit.theme_is_dark(&host.theme); is_dark != (.Dark_Frame in win.flags) {
        platform.window_set_dark_frame(&host.os, host.window, is_dark)
    }
    if .Custom_Title_Bar in win.flags {
        sync_title_bar_hit_rects(host, win)
    }
    platform.set_cursor(&host.os, host.ui.desired_cursor)

    font.flush_atlas(&host.text)

    // Skip GPU submission & Present when nothing visual changed (e.g. moving mouse over static pixels).
    can_hash := host.prims.count <= FRAME_HASH_PRIM_MAX
    cur_hash := frame_visual_hash(host, win.client_width_px, win.client_height_px) if can_hash else u64(0)
    can_skip := can_hash &&
        host.last_frame_hash_valid &&
        cur_hash == host.last_frame_hash &&
        .Window_Shown in host.flags &&
        .In_Live_Resize not_in host.flags &&
        !host.debug_hud.force_redraw
    if can_skip {
        host.cpu_last_duration = time.tick_diff(host.frame_start_tick, time.tick_now())
        host.flags -= { .In_Frame }
        return
    }

    gfx.set_clear_color(&host.rhi, base.color_to_f32(host.theme.ground))
    gfx.set_text_gamma(&host.rhi, host.theme.text_gamma)
    gfx.submit_buffer(&host.rhi, &host.prims, win.client_width_px, win.client_height_px)

    host.cpu_last_duration = time.tick_diff(host.frame_start_tick, time.tick_now())
    draw_calls, instances := gfx.frame_stats(&host.rhi)
    debug_hud_record_frame(
        host,
        f32(time.duration_milliseconds(host.cpu_last_duration)),
        gfx.gpu_last_ms(&host.rhi),
        draw_calls,
        instances,
    )
    host.flags -= { .In_Frame }
    switch gfx.present(&host.rhi, sync_interval) {
    case .Ok:
        host.last_frame_hash       = cur_hash
        host.last_frame_hash_valid = can_hash
    case .Occluded:
        host.last_frame_hash_valid = false
        // No vsync to wait for: without this an animation behind a locked screen spins a core.
        _ = platform.wait_events(&host.os, OCCLUDED_WAIT_MS)
    case .Device_Lost:
        host.last_frame_hash_valid = false
        host.os.needs_redraw = true // The next begin_frame rebuilds the device
    }

    if .Window_Shown not_in host.flags {
        platform.window_show(&host.os, host.window)
        host.flags += { .Window_Shown }
    }
}

// What an app hands to run. More can follow without changing a call: nil will mean the default.
Procs :: struct($T: typeid) {
    frame: proc(host: ^App, state: ^T, k: kit.Kit), // Builds the UI of one frame. Required
}

// The loop most apps need, with live resize. For another one, call step, begin_frame and end_frame yourself.
// On Web (js_wasm32), `host` and `state` must outlive `main()` (global or heap-allocated) because `requestAnimationFrame` drives frames asynchronously.
run :: proc(host: ^App, state: ^$T, procs: Procs(T)) {
    assert(procs.frame != nil, "app.run needs a frame procedure")
    Call :: struct {
        state: ^T,
        procs: Procs(T),
    }
    // Live resize knows no T, so the state goes through a rawptr and comes back here.
    on_frame :: proc(host: ^App, user_data: rawptr) {
        call := cast(^Call)user_data
        call.procs.frame(host, call.state, make_kit(host))
    }

    when ODIN_OS == .JS {
        call := new(Call)
        call^ = Call{ state = state, procs = procs }
        js_start_loop(host, on_frame, call)
    } else {
        call := Call{ state = state, procs = procs }
        set_live_resize(host, on_frame, &call)
        defer set_live_resize(host, nil)

        for step(host) {
            if begin_frame(host) {
                on_frame(host, &call)
                end_frame(host)
            }
        }
    }
}
