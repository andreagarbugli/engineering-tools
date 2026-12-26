package main

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "../../framework/base"
import "../../framework/platform"
import "../../examples/shared/view3d"
import "game"

// =================================================================================================
// The project on disk, and the way from here to a game without the editor.
//
//   level.json   What people edit and git compares. Only the editor reads it
//   live.pack    Made from it at every change, for the game in its own window
//   MyGame.exe   The prebuilt player + the pack at its end. No compiler is needed to export
// =================================================================================================

PLAYER_EXE     :: "demo_engine_game.exe"
LIVE_PACK      :: "demo_engine_live.pack"
FILE_VERSION   :: 1
COMMAND_LINE_WATCH :: "--watch"

Entity_File :: struct {
    name:     string,
    role:     game.Role,
    shape:    view3d.Shape,
    pos_m:    [3]f32,
    size_m:   [3]f32,
    yaw_deg:  f32,
    move_m:   [3]f32,
    period_s: f32,
    phase:    f32,
    color:    string, // "#rrggbb"
}

Scene_File :: struct {
    version:  int,
    name:     string,
    start_m:  [3]f32,
    entities: []Entity_File,
}

@(require_results)
scene_to_json :: proc(scene: ^game.Scene, allocator := context.temp_allocator) -> (data: []u8, ok: bool) {
    file := Scene_File{version = FILE_VERSION, name = base.text_buf_str(&scene.name), start_m = scene.start_m}
    file.entities = make([]Entity_File, scene.count, allocator)
    for &entity, idx in scene.entities[:scene.count] {
        rgb := u32(entity.color)
        file.entities[idx] = {
            name = base.text_buf_str(&entity.name), role = entity.role, shape = entity.shape,
            pos_m = entity.pos_m, size_m = entity.size_m, yaw_deg = entity.yaw_deg,
            move_m = entity.move_m, period_s = entity.period_s, phase = entity.phase,
            color = fmt.aprintf("#%02x%02x%02x", rgb & 255, rgb >> 8 & 255, rgb >> 16 & 255, allocator = allocator),
        }
    }
    text, err := json.marshal(file, {pretty = true, use_spaces = true, spaces = 2, use_enum_names = true}, allocator)
    return text, err == nil
}

@(require_results)
scene_from_json :: proc(data: []u8, scene: ^game.Scene) -> (problem: string) {
    file: Scene_File
    if err := json.unmarshal(data, &file, allocator = context.temp_allocator); err != nil do return fmt.tprintf("Not a level file: %v", err)
    if file.version != FILE_VERSION                 do return fmt.tprintf("Version %d, this editor knows %d", file.version, FILE_VERSION)
    if len(file.entities) > game.ENTITY_COUNT_MAX   do return fmt.tprintf("%d entities, the most is %d", len(file.entities), game.ENTITY_COUNT_MAX)

    loaded := game.Scene{name = base.text_buf_make(32, file.name), start_m = file.start_m, count = u32(len(file.entities))}
    for entity, idx in file.entities {
        rgb, rgb_ok := u32(0x808080), len(entity.color) == 7 && entity.color[0] == '#'
        if rgb_ok {
            rgb = 0
            for digit in transmute([]u8)entity.color[1:] {
                value := strings.index_byte("0123456789abcdef", digit | 32)
                if value < 0 do return fmt.tprintf("%s: the color %s is not #rrggbb", entity.name, entity.color)
                rgb = rgb << 4 | u32(value)
            }
        }
        for axis in 0 ..< 3 do if !(entity.size_m[axis] >= SIZE_MIN_M) do return fmt.tprintf("%s: size %v", entity.name, entity.size_m)
        loaded.entities[idx] = {
            name = base.text_buf_make(24, entity.name), role = entity.role, shape = entity.shape, color = base.hex_rgba(rgb),
            pos_m = entity.pos_m, size_m = entity.size_m, yaw_deg = entity.yaw_deg,
            move_m = entity.move_m, period_s = entity.period_s, phase = entity.phase,
        }
    }
    scene^ = loaded
    return ""
}

// =================================================================================================
// To the game's own exe
// =================================================================================================

@(require_results)
exe_folder :: proc() -> string {
    path, err := os.get_executable_directory(context.temp_allocator)
    return path if err == nil else "."
}

// A game goes out as a release build, also from a debug editor. "" = it was never built.
@(require_results)
player_find :: proc() -> string {
    folder := exe_folder()
    for candidate in ([2][]string{{folder, "..", "..", "release", "demos", PLAYER_EXE}, {folder, PLAYER_EXE}}) {
        path, err := filepath.join(candidate, context.temp_allocator)
        if err == nil && os.exists(path) do return path
    }
    return ""
}

// The game in its own window, as another process: it can crash without taking the editor along.
player_start :: proc(state: ^State) {
    ship   := &state.ship
    player := player_find()
    if player == "" {
        say(state, "The game's exe is missing. Build it once: .\\build.bat release demo_engine")
        return
    }
    if !live_pack_write(state) do return
    process, err := os.process_start({command = {player, COMMAND_LINE_WATCH, live_pack_path()}})
    if err != nil {
        say(state, "The game did not start: %s", os.error_string(err))
        return
    }
    ship.process, ship.is_running = process, true
    say(state, "The game runs as process %d and follows your changes", process.pid)
}

// Asks without waiting. The handle is closed once the game has ended.
player_poll :: proc(state: ^State) {
    ship := &state.ship
    if !ship.is_running do return
    if _, err := os.process_wait(ship.process, 0); err == nil {
        ship.is_running = false
        say(state, "The game window was closed")
    }
}

@(require_results)
live_pack_path :: proc() -> string {
    path, _ := filepath.join({exe_folder(), LIVE_PACK}, context.temp_allocator)
    return path
}

// replace_file renames over the old one, so the running game never sees half a level.
live_pack_write :: proc(state: ^State) -> (ok: bool) {
    if err := platform.replace_file(live_pack_path(), game.pack_write(&state.scene)); err != nil {
        say(state, "Cannot write %s: %s", LIVE_PACK, os.error_string(err))
        return false
    }
    return true
}

// [player exe][pack][tail]. A signed game would be signed after this step: the signature covers the whole file.
game_export :: proc(state: ^State, path: string) {
    player := player_find()
    if player == "" {
        say(state, "The game's exe is missing. Build it once: .\\build.bat release demo_engine")
        return
    }
    exe, read_err := os.read_entire_file(player, context.allocator)
    if read_err != nil {
        say(state, "Cannot read %s: %s", player, os.error_string(read_err))
        return
    }
    defer delete(exe)

    pack := game.pack_write(&state.scene)
    tail := game.Pack_Tail{pack_bytes = u64(len(pack)), magic = game.PACK_MAGIC, version = game.PACK_VERSION}
    all  := make([]u8, len(exe) + len(pack) + size_of(tail))
    defer delete(all)
    copy(all, exe)
    copy(all[len(exe):], pack)
    mem.copy(raw_data(all[len(exe) + len(pack):]), &tail, size_of(tail))
    if err := platform.replace_file(path, all); err != nil {
        say(state, "Cannot write %s: %s", path, os.error_string(err))
        return
    }
    state.ship.exe_bytes, state.ship.pack_bytes = len(exe), len(pack) + size_of(tail)
    state.ship.path = base.text_buf_make(platform.PATH_MAX, path)
    say(state, "Exported %s", filepath.base(path))
}
