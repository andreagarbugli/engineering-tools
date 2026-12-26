package main

import "core:fmt"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:time"
import "../../framework/base"
import "../../framework/font"
import "../../framework/gfx"
import "../../framework/platform"
import "../../examples/shared/gpu"
import "../../examples/shared/view3d"
import "../demo_engine/game"

// =================================================================================================
// The game without its editor: a window, the GPU, a font for the score, and the same package game/.
// No framework/ui, kit or app. Which level it plays, first match wins:
//
//   1. The pack at the end of this very exe    An exported game, see game_export in the editor
//   2. --watch level.pack                      Started by the editor. Loads it again when it changes
//   3. level.pack                              From the command line
//   4. The level built into the game           So the bare exe runs too
// =================================================================================================

WATCH_EVERY_MS      :: 200
MINIMIZED_WAIT_MS   :: 100
DEVICE_TRY_MAX      :: 20
DEVICE_WAIT_MS      :: 250
FRAME_S_MAX         :: f32(1.0 / 20.0)
PRIM_COUNT_MAX      :: u32(1024) // The picture and two lines of text

State :: struct {
    os:       platform.State,
    window:   base.Window_Handle,
    rhi:      gfx.State,
    text:     font.State,
    prims:    base.Prim_Buffer,
    input:    base.Input_State,

    target:   gpu.Target,
    gpu:      gpu.State,
    renderer: game.Renderer,

    scene:      game.Scene,
    world:      game.World,
    watch_path: string,
    watch_time: time.Time,
    watch_tick: time.Tick,
}

// =================================================================================================
// Level
// =================================================================================================

// Only the last bytes of the exe are read, and the pack in front of them.
@(require_results)
level_from_own_exe :: proc(scene: ^game.Scene) -> (ok: bool) {
    path, path_err := os.get_executable_path(context.temp_allocator)
    if path_err != nil do return false
    file, open_err := os.open(path)
    if open_err != nil do return false
    defer os.close(file)
    size, size_err := os.file_size(file)
    if size_err != nil || size < size_of(game.Pack_Tail) do return false

    tail: game.Pack_Tail
    tail_at := size - size_of(tail)
    if count, err := os.read_at(file, mem.ptr_to_bytes(&tail), tail_at); err != nil || count != size_of(tail) do return false
    if tail.magic != game.PACK_MAGIC || tail.version != game.PACK_VERSION                                     do return false
    if tail.pack_bytes > game.PACK_BYTES_MAX || i64(tail.pack_bytes) > tail_at                                do return false
    pack := make([]u8, int(tail.pack_bytes), context.temp_allocator)
    if count, err := os.read_at(file, pack, tail_at - i64(len(pack))); err != nil || count != len(pack) do return false
    return game.pack_read(pack, scene)
}

@(require_results)
level_from_file :: proc(path: string, scene: ^game.Scene) -> (ok: bool) {
    pack, err := os.read_entire_file(path, context.temp_allocator)
    return err == nil && game.pack_read(pack, scene)
}

level_load :: proc(state: ^State) {
    if level_from_own_exe(&state.scene) do return
    path := ""
    for argument, idx in os.args {
        if argument == "--watch" && idx + 1 < len(os.args) do state.watch_path = os.args[idx + 1]
        else if idx > 0                                    do path = argument
    }
    if path != "" && level_from_file(path, &state.scene) do return
    if path != "" do fmt.eprintfln("%s is not a level of this game", path)
    game.scene_default(&state.scene)
}

// The editor saved: take the new blocks, keep the ball, the time and the coins where they are.
level_watch :: proc(state: ^State) {
    if state.watch_path == "" do return
    if time.duration_milliseconds(time.tick_since(state.watch_tick)) < WATCH_EVERY_MS do return
    state.watch_tick = time.tick_now()
    changed, err := os.last_write_time_by_name(state.watch_path)
    if err != nil || changed == state.watch_time do return
    if !level_from_file(state.watch_path, &state.scene) do return // Still being written: the next try gets it
    state.watch_time = changed
    if platform.window_handle_is_valid(&state.os, state.window) do platform.window_set_title(&state.os, state.window, base.text_buf_str(&state.scene.name))

    old := state.world
    game.world_init(&state.world, &state.scene)
    if old.scene.count != state.scene.count do return // Rows moved: is_taken no longer fits
    fresh         := state.world
    state.world    = old
    state.world.scene, state.world.lowest_m = fresh.scene, fresh.lowest_m
}

// =================================================================================================
// Frame
// =================================================================================================

@(require_results)
gpu_init :: proc(state: ^State) -> (ok: bool) {
    gpu.shutdown(&state.gpu)
    gpu.init(&state.gpu, &state.rhi)                or_return
    game.renderer_init(&state.renderer, &state.gpu) or_return
    state.target = gpu.target_create(&state.gpu)    or_return
    return true
}

// The driver was updated or the GPU hung. The game goes on, only its GPU objects are new.
@(require_results)
gpu_recover :: proc(state: ^State) -> (ok: bool) {
    for _ in 0 ..< DEVICE_TRY_MAX {
        if gfx.recreate(&state.rhi) {
            font.reset_glyph_atlas(&state.text)
            return gpu_init(state)
        }
        time.sleep(DEVICE_WAIT_MS * time.Millisecond)
    }
    return false
}

text_draw :: proc(state: ^State, middle_px: [2]f32, font_px: f32, text: string) {
    if text == "" do return
    size_px := font.measure(&state.text, font_px, text)
    at_px   := linalg.round(middle_px - {size_px.x * 0.5, 0})
    _ = font.draw(&state.text, &state.prims, at_px + 1, font_px, 0xA0_00_00_00, text)
    _ = font.draw(&state.text, &state.prims, at_px, font_px, 0xFF_FF_FF_FF, text)
}

frame_draw :: proc(state: ^State, win: ^platform.Window) {
    size_px := [2]f32{f32(win.client_width_px), f32(win.client_height_px)}
    rect    := base.Rect{0, 0, size_px.x, size_px.y}
    view    := view3d.view_make(game.world_camera(&state.world), rect)
    g       := &state.gpu

    game.renderer_prepare(&state.renderer, &state.world, view)
    view3d.batch_upload(&state.renderer.solids, g, &state.renderer.batch)
    if gpu.pass_begin(g, state.target, {u32(size_px.x), u32(size_px.y)}, game.SKY_LOW) {
        game.renderer_draw(&state.renderer, g)
        gpu.pass_end(g)
    }

    base.prim_reset(&state.prims)
    font.begin_frame(&state.text)
    if picture, ok := gpu.target_primitive(g, state.target, rect, {}); ok do base.prim_push(&state.prims, picture)
    scale := win.dpi_scale
    score, message := game.world_hud(&state.world)
    text_draw(state, {size_px.x * 0.5, 18 * scale}, 20 * scale, score)
    text_draw(state, {size_px.x * 0.5, size_px.y - 56 * scale}, 18 * scale, message)
    font.flush_atlas(&state.text)
    gfx.submit_frame(&state.rhi, base.prim_slice(&state.prims), win.client_width_px, win.client_height_px)
}

main :: proc() {
    state := new(State)
    defer free(state)
    level_load(state)
    if state.watch_path != "" do level_watch(state)
    if state.world.scene.count == 0 do game.world_init(&state.world, &state.scene)

    if !platform.init(&state.os) do return
    defer platform.shutdown(&state.os)
    title := base.text_buf_str(&state.scene.name)
    window, window_ok := platform.window_create(&state.os, {width_lp = 1280, height_lp = 760, title = title if title != "" else "Game"})
    if !window_ok do return
    state.window = window

    base.prim_init(&state.prims, PRIM_COUNT_MAX)
    defer base.prim_shutdown(&state.prims)
    if !gfx.init(&state.rhi, platform.window_native_handle(&state.os, window), PRIM_COUNT_MAX) do return
    defer gfx.shutdown(&state.rhi)
    font.init(&state.text, {
        user_data = &state.rhi,
        reserve   = proc(user_data: rawptr, size_px: u16) -> u16 { return gfx.glyph_atlas_reserve(cast(^gfx.State)user_data, size_px) },
        upload    = proc(user_data: rawptr, x_px, y_px, width_px, height_px: u16, pixels: [^]u8, row_pitch_bytes: u32) {
            gfx.glyph_atlas_upload_rect(cast(^gfx.State)user_data, x_px, y_px, width_px, height_px, pixels, row_pitch_bytes)
        },
    })
    defer font.shutdown(&state.text)
    if !gpu_init(state) do return
    defer gpu.shutdown(&state.gpu)

    is_shown  := false
    last_tick := time.tick_now()
    for !platform.should_quit(&state.os) {
        free_all(context.temp_allocator)
        events := &state.os.events
        base.input_end_frame(events)
        platform.pump_events(&state.os)
        if platform.should_quit(&state.os) do break // The window is already gone
        base.input_begin_frame(&state.input, events)

        now  := time.tick_now()
        dt_s := min(f32(time.duration_seconds(time.tick_diff(last_tick, now))), FRAME_S_MAX)
        last_tick = now

        win := platform.window_get(&state.os, window)
        if win.is_minimized {
            _ = platform.wait_events(&state.os, MINIMIZED_WAIT_MS)
            continue
        }
        if base.input_consume_key_press(events, .Escape) do break
        if base.input_consume_key_press(events, .F11)    do platform.window_toggle_fullscreen(&state.os, window)
        if base.input_consume_key_press(events, .R)      do game.world_init(&state.world, &state.scene)
        level_watch(state)

        jump := base.input_consume_key_press(events, .Space)
        game.world_advance(&state.world, game.input_from_keys(state.input.key_down, jump), dt_s)

        if state.rhi.device_lost && !gpu_recover(state) do break
        if win.needs_resize {
            gfx.resize(&state.rhi, win.client_width_px, win.client_height_px)
            win.needs_resize = false
        }
        frame_draw(state, win)
        if gfx.present(&state.rhi, 1) == .Occluded do _ = platform.wait_events(&state.os, MINIMIZED_WAIT_MS)
        if !is_shown {
            platform.window_show(&state.os, window) // Only now: no white flash before the first picture
            is_shown = true
        }
    }
}
