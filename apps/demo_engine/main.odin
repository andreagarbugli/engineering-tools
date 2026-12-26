package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "../../framework/app"
import "../../framework/base"
import "../../framework/font"
import "../../framework/kit"
import "../../framework/platform"
import "../../framework/ui"
import "../../examples/shared/gpu"
import "../../examples/shared/view3d"
import "../../examples/shared/view3d_ui"
import "game"

// =================================================================================================
// Demo: a small game editor. The game itself is the package game/, which does not know that an editor exists.
//
//   Edit          Changes state.scene. Undo keeps whole scenes: they are plain rows without pointers
//   Play          game.world_init copies the scene and runs the copy, so Stop has nothing to restore
//   Own window    Starts ../demo_engine_game as a process, with the scene as a pack. It follows every change
//   Export        The same exe with the pack at its end: one file to give away
//
//   main.odin      Panes and editing
//   project.odin   Files, starting and exporting the game
// =================================================================================================

VIEWS_JSON :: `{"views": [
    {"id":"scene",    "title":"Scene",      "group":"Views", "doc":true},
    {"id":"entities", "title":"Entities",   "group":"Tools", "doc":false},
    {"id":"props",    "title":"Properties", "group":"Tools", "doc":false},
    {"id":"ship",     "title":"Game exe",   "group":"Tools", "doc":false}
]}`

WORKSPACES_JSON :: `{"workspaces": {
    "Edit": {"t":"s", "d":"r", "w":1, "k":[
        {"t":"g", "w":17, "tabs":["entities"], "on":"entities"},
        {"t":"g", "w":61, "tabs":["scene"], "on":"scene"},
        {"t":"s", "d":"c", "w":22, "k":[
            {"t":"g", "w":62, "tabs":["props"], "on":"props"},
            {"t":"g", "w":38, "tabs":["ship"], "on":"ship"}
        ]}
    ]}
}}`

@(rodata)
WORKSPACE_ORDER := [?]string{"Edit"}

TOPBAR_H_LP     :: f32(40)
UNDO_STEP_MAX   :: 128
SNAP_M          :: f32(0.1)
SIZE_MIN_M      :: f32(0.05)
LEVEL_EXTENSION :: "json"
SELECTED_NONE   :: -1
SELECTED_START  :: game.ENTITY_COUNT_MAX // The start of the ball: no entity, but it moves like one

@(rodata)
ROLE_NAMES := [?]string{"Block", "Mover", "Hazard", "Coin", "Goal"}
@(rodata)
SHAPE_NAMES := [?]string{"Box", "Cylinder", "Pipe", "Sphere"}
#assert(len(ROLE_NAMES) == len(game.Role) && len(SHAPE_NAMES) == len(view3d.Shape))

Mode :: enum u8 { Edit, Playing, Paused }

// Done between two frames, because a file dialog blocks.
Command :: enum u8 { None, New, Open, Save, Save_As, Start_Player, Export }

Move :: struct {
    axis:         int, // -1 = none
    from_pos_m:   [3]f32,
    from_along_m: f64,
}

Ship :: struct {
    process:    os.Process,
    is_running: bool,
    path:       base.Text_Buf(platform.PATH_MAX),
    exe_bytes:  int,
    pack_bytes: int,
}

State :: struct {
    host:              ^app.App,
    gpu:               gpu.State,
    renderer:          game.Renderer,
    pane:              view3d_ui.Pane,
    scene_id:          base.Id,
    device_generation: u32,
    dock:              kit.Dock_State,

    scene:             game.Scene, // What is edited
    undo:              base.Undo_Tree(game.Scene), // The state after each step; the first one is the level as opened
    saved:             game.Scene,
    path:              base.Text_Buf(platform.PATH_MAX),
    selected:          int,
    move:              Move,

    mode:              Mode,
    world:             game.World, // What is shown: the scene at time 0, or the running game
    edit_camera:       view3d.Camera,
    jump_pressed:      bool,

    command:           Command,
    ship:              Ship,
    message:           base.Text_Buf(256),
}

say :: proc(state: ^State, format: string, args: ..any) {
    state.message = base.text_buf_make(256, fmt.tprintf(format, ..args))
    app.request_redraw(state.host)
}

// =================================================================================================
// Editing
// =================================================================================================

@(require_results)
scene_is_same :: proc(a, b: ^game.Scene) -> bool {
    return mem.compare_ptrs(a, b, size_of(game.Scene)) == 0
}

@(require_results)
selected_entity :: proc(state: ^State) -> ^game.Entity {
    return &state.scene.entities[state.selected] if state.selected >= 0 && state.selected < int(state.scene.count) else nil
}

@(require_results)
selected_pos :: proc(state: ^State) -> ^[3]f32 {
    if state.selected == SELECTED_START do return &state.scene.start_m
    entity := selected_entity(state)
    return &entity.pos_m if entity != nil else nil
}

scene_open :: proc(state: ^State, scene: game.Scene, path: string) {
    play_stop(state)
    state.scene    = scene
    state.saved    = scene
    state.path     = base.text_buf_make(platform.PATH_MAX, path)
    state.selected = SELECTED_NONE
    base.undo_tree_clear(&state.undo)
    base.undo_tree_push(&state.undo, scene, 0)
}

// One place for all of undo: no widget and no drag has to report what it did.
scene_commit :: proc(state: ^State) {
    is_busy := state.host.input.mouse_down != {} || state.host.ui.text_input_active
    if is_busy || scene_is_same(&state.scene, &state.undo.nodes[state.undo.head].payload) do return
    base.undo_tree_push(&state.undo, state.scene, 0)
    if state.ship.is_running do _ = live_pack_write(state)
}

@(require_results)
can_undo :: proc(state: ^State) -> bool {
    return state.undo.nodes[state.undo.head].parent != base.UNDO_NODE_SENTINEL
}

scene_undo :: proc(state: ^State, forward: bool) {
    if forward {
        if _, ok := base.undo_tree_step_redo(&state.undo); !ok do return
    } else {
        if !can_undo(state) do return
        _, _ = base.undo_tree_step_undo(&state.undo)
    }
    state.scene = state.undo.nodes[state.undo.head].payload
    if state.selected != SELECTED_START && state.selected >= int(state.scene.count) do state.selected = SELECTED_NONE
    if state.ship.is_running do _ = live_pack_write(state)
}

entity_add :: proc(state: ^State, role: game.Role) {
    target := state.pane.camera.target_m
    pos    := [3]f32{snap(f32(target.x)), snap(f32(target.y)), snap(f32(target.z))}
    size   := [3]f32{2, 2, 0.6}
    shape  := view3d.Shape.Box
    move_m: [3]f32
    period: f32
    switch role {
    case .Block:
    case .Mover:  move_m, period = {0, 0, 2}, 5
    case .Hazard: size, shape, move_m, period = {0.5, 0.5, 0.8}, .Cylinder, {3, 0, 0}, 4
    case .Coin:   size, shape = {0.6, 0.6, 0.12}, .Cylinder
    case .Goal:   size, shape = {1.8, 1.8, 0.8}, .Cylinder
    }
    idx := game.scene_add(&state.scene, ROLE_NAMES[role], role, pos, size, shape, move_m = move_m, period_s = period)
    if idx < 0 do say(state, "The scene is full: %d entities", game.ENTITY_COUNT_MAX)
    else       do state.selected = idx
}

entity_duplicate :: proc(state: ^State) {
    entity := selected_entity(state)
    if entity == nil || state.scene.count >= game.ENTITY_COUNT_MAX do return
    state.scene.entities[state.scene.count]          = entity^
    state.scene.entities[state.scene.count].pos_m.x += max(entity.size_m.x, 0.5)
    state.selected     = int(state.scene.count)
    state.scene.count += 1
}

entity_delete :: proc(state: ^State) {
    if selected_entity(state) == nil do return
    count := int(state.scene.count)
    copy(state.scene.entities[state.selected:count - 1], state.scene.entities[state.selected + 1:count])
    state.scene.entities[count - 1] = {} // Zero, so equal scenes have equal bytes
    state.scene.count -= 1
    state.selected     = SELECTED_NONE
}

@(require_results)
snap :: proc(value_m: f32) -> f32 {
    return math.round(value_m / SNAP_M) * SNAP_M
}

@(require_results)
scene_pick :: proc(state: ^State, origin_m, dir: [3]f64) -> (selected: int) {
    selected = SELECTED_NONE
    nearest := math.F64_MAX
    for &entity, idx in state.scene.entities[:state.scene.count] {
        offset_m, _ := game.entity_offset(&entity, state.world.time_s)
        from, to    := view3d.shape_ray_range(entity.shape, game.wide(entity.pos_m + offset_m), game.wide(entity.size_m), math.to_radians(f64(entity.yaw_deg)), origin_m, dir) or_continue
        if to < 0 || from >= nearest do continue
        nearest, selected = from, idx
    }
    if from, _, hit := view3d.shape_ray_range(.Sphere, game.wide(state.scene.start_m), f64(game.BALL_RADIUS_M) * 2, 0, origin_m, dir); hit && from < nearest do selected = SELECTED_START
    return selected
}

// =================================================================================================
// Play
// =================================================================================================

play_start :: proc(state: ^State) {
    if state.mode == .Edit {
        state.edit_camera = state.pane.camera
        game.world_init(&state.world, &state.scene)
    }
    state.mode           = .Playing
    state.pane.is_locked = true
    ui.set_focus(&state.host.ui, state.scene_id) // Space jumps instead of pressing the button again
}

play_stop :: proc(state: ^State) {
    if state.mode == .Edit do return
    state.mode           = .Edit
    state.pane.is_locked = false
    state.pane.camera    = state.edit_camera
}

play_advance :: proc(state: ^State) {
    if state.mode != .Playing do return
    input := &state.host.input
    keys  := input.key_down if !state.host.ui.text_input_active && .Ctrl not_in input.modifiers else {}
    game.world_advance(&state.world, game.input_from_keys(keys, state.jump_pressed), state.host.ui.dt_s)
    state.jump_pressed = false
    state.pane.camera  = game.world_camera(&state.world)
    ui.request_redraw(&state.host.ui)
}

// =================================================================================================
// Scene pane
// =================================================================================================

scene_input :: proc(state: ^State, ctx: ^ui.State, input: view3d_ui.Pane_Input) {
    pane, move := &state.pane, &state.move
    sig, view  := input.sig, input.view
    if state.mode == .Playing {
        if sig.dragging do state.world.camera_yaw -= sig.drag_delta_px.x * 0.006 / ctx.dpi_scale
        if sig.focused && base.input_consume_key_press(ctx.events, .Space) do state.jump_pressed = true
        return
    }
    if state.mode == .Paused do return // Only looking around

    pos      := selected_pos(state)
    hot_axis := -1
    if pos != nil do hot_axis = view3d_ui.handle_at(view, game.wide(pos^), sig.drag_start_px if sig.pressed else input.mouse_px, ctx.dpi_scale)
    if sig.pressed && sig.button == .Left && hot_axis >= 0 {
        origin_m, dir := view3d.view_ray(view, sig.drag_start_px)
        if along_m, ok := view3d.axis_at_ray(game.wide(pos^), view3d.AXES[hot_axis], origin_m, dir); ok {
            pane.drag = .App
            move^     = {axis = hot_axis, from_pos_m = pos^, from_along_m = along_m}
        }
    }
    if sig.dragging && move.axis >= 0 && pos != nil {
        origin_m, dir := view3d.view_ray(view, input.mouse_px)
        if along_m, ok := view3d.axis_at_ray(game.wide(move.from_pos_m), view3d.AXES[move.axis], origin_m, dir); ok {
            pos[move.axis] = snap(move.from_pos_m[move.axis] + f32(along_m - move.from_along_m))
        }
    }
    if input.clicked {
        origin_m, dir := view3d.view_ray(view, input.mouse_px)
        state.selected = scene_pick(state, origin_m, dir)
    }
    if move.axis >= 0 || (sig.hovered && pane.drag == .None && hot_axis >= 0) do ctx.desired_cursor = .Hand
    if sig.released do move.axis = -1
}

scene_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
    state    := cast(^State)user_data
    theme    := &state.host.theme
    renderer := &state.renderer
    pane, g  := &state.pane, &state.gpu
    view, clip, ok := view3d_ui.pane_view(pane, box)
    if !ok do return

    is_edit := state.mode == .Edit
    if is_edit do game.world_init(&state.world, &state.scene)
    game.renderer_prepare(renderer, &state.world, view)
    renderer.constants.grid_color   = {0.1, 0.12, 0.16, 0.5}
    renderer.constants.edge_color   = {0.12, 0.13, 0.17, 1}
    renderer.constants.accent_color = base.color_to_f32(theme.lime)
    if is_edit && selected_entity(state) != nil do renderer.batch.instances[state.selected].flags += {.Selected}

    hash := view3d.picture_hash(gpu.bytes_of(&renderer.constants), &renderer.batch, u64(is_edit))
    hash  = view3d.picture_hash(gpu.bytes_of(&renderer.game), nil, hash)
    if view3d_ui.pane_needs_picture(pane, view, hash) {
        view3d.batch_upload(&renderer.solids, g, &renderer.batch)
        if gpu.pass_begin(g, pane.target, view3d_ui.pane_size_px(view), game.SKY_LOW) {
            defer gpu.pass_end(g)
            game.renderer_draw(renderer, g)
            if is_edit { // What only the editor knows, on top of the game's own picture
                view3d.batch_draw(&renderer.solids, g, &renderer.batch, renderer.solids.edge, &renderer.solids.edge_meshes)
                view3d.grid_draw(&renderer.solids, g)
            }
        }
    }
    view3d_ui.pane_show(pane, ctx, g, view, clip)

    scale := ctx.dpi_scale
    if is_edit {
        path_draw :: proc(ctx: ^ui.State, view: view3d.View, entity: ^game.Entity, color: base.Color, clip: [4]f32) {
            if entity.period_s <= 0 || (entity.role != .Mover && entity.role != .Hazard) do return
            a, a_ok := view3d.view_px_from_world(view, game.wide(entity.pos_m))
            b, b_ok := view3d.view_px_from_world(view, game.wide(entity.pos_m + entity.move_m))
            if a_ok && b_ok do ui.draw_line(ctx, a, b, 2 * ctx.dpi_scale, color, clip, 6 * ctx.dpi_scale, 5 * ctx.dpi_scale)
        }
        for &entity in state.scene.entities[:state.scene.count] do path_draw(ctx, view, &entity, 0xFF_40_40_48, clip)
        if pos := selected_pos(state); pos != nil {
            at_m     := game.wide(pos^)
            hot_axis := state.move.axis
            if pane.drag == .None do hot_axis = view3d_ui.handle_at(view, at_m, ctx.input.mouse_pos_px, scale)
            view3d_ui.handles_draw(ctx, view, at_m, hot_axis, theme.lime, clip)
        }
    } else {
        score, message := game.world_hud(&state.world)
        hud_draw(ctx, view.rect, score, message, clip)
    }
    view3d_ui.corner_axes_draw(ctx, theme, view, clip)
}

hud_draw :: proc(ctx: ^ui.State, rect: base.Rect, score, message: string, clip: [4]f32) {
    scale := ctx.dpi_scale
    line  :: proc(ctx: ^ui.State, middle_px: [2]f32, font_px: f32, text: string, clip: [4]f32) {
        if text == "" do return
        at_px := middle_px - {ui.measure_text(ctx, font_px, text).x * 0.5, 0}
        _ = ui.draw_text(ctx, linalg.round(at_px + ctx.dpi_scale), font_px, 0xA0_00_00_00, text, clip)
        _ = ui.draw_text(ctx, linalg.round(at_px), font_px, 0xFF_FF_FF_FF, text, clip)
    }
    middle := rect.x_px + rect.width_px * 0.5
    line(ctx, {middle, rect.y_px + 14 * scale}, 16 * scale, score, clip)
    line(ctx, {middle, rect.y_px + rect.height_px - 44 * scale}, 15 * scale, message, clip)
}

scene_pane :: proc(state: ^State, k: kit.Kit) {
    id    := ui.id_from_string(k.ui, "scene_canvas")
    state.scene_id = id
    input := view3d_ui.pane_input(&state.pane, k.ui, id)
    if input.is_ready do scene_input(state, k.ui, input)
    view3d_ui.pane_box(k, id, scene_draw, state)
}

// =================================================================================================
// Panels
// =================================================================================================

entities_panel :: proc(state: ^State, k: kit.Kit) {
    ROLE_ICONS := [game.Role]font.Icon{.Block = .Cube, .Mover = .Arrow_Up, .Hazard = .Warning, .Coin = .Circle, .Goal = .Check}
    rows := make([]kit.Tree_Row, state.scene.count + 1, context.temp_allocator)
    rows[0] = {id = u64(SELECTED_START + 1), label = "Ball start", icon = .Play, icon_color = k.theme.lime_line}
    for &entity, idx in state.scene.entities[:state.scene.count] {
        rows[idx + 1] = {id = u64(idx + 1), label = base.text_buf_str(&entity.name), icon = ROLE_ICONS[entity.role], icon_color = entity.color}
    }
    if kit.row(k, {id = "add", width = ui.size_grow(), gap_lp = 4, cross_align = .Center}) {
        for name, role in ROLE_NAMES {
            if kit.icon_button(k, fmt.tprintf("add_%s", name), ROLE_ICONS[game.Role(role)], {variant = .Ghost, size = .Sm, tooltip = fmt.tprintf("Add %s", name)}).clicked do entity_add(state, game.Role(role))
        }
        kit.spacer(k)
        if kit.icon_button(k, "copy", .Copy, {variant = .Ghost, size = .Sm, tooltip = "Duplicate  (Ctrl+D)"}).clicked do entity_duplicate(state)
        if kit.icon_button(k, "delete", .Trash, {variant = .Ghost, size = .Sm, tooltip = "Delete  (Del)"}).clicked do entity_delete(state)
    }
    result := kit.tree(k, "entity_tree", rows, u64(state.selected + 1), {flags = {.Hide_Guides}})
    if result.clicked_id != 0 do state.selected = int(result.clicked_id) - 1
}

vector_row :: proc(k: kit.Kit, label: string, value: ^[3]f32, min_val := f32(-1000)) {
    kit.label(k, label, .Secondary)
    if kit.row(k, {id = label, width = ui.size_grow(), gap_lp = 4}) {
        for axis in 0 ..< 3 do _ = kit.drag(k, view3d_ui.AXIS_NAMES[axis], &value[axis], min_val, 1000, 0.02, "%.2f")
    }
}

props_panel :: proc(state: ^State, k: kit.Kit) {
    if state.selected == SELECTED_START {
        kit.heading(k, "Ball start", 13)
        vector_row(k, "Position", &state.scene.start_m)
        return
    }
    entity := selected_entity(state)
    if entity == nil {
        kit.label(k, "Level name", .Secondary)
        _ = kit.text_field(k, "level_name", &state.scene.name, "Name")
        kit.paragraph(k, "Click something in the scene or in the list. Drag to orbit, Shift or middle drag to pan, wheel to zoom.", .Dim)
        return
    }
    _ = kit.text_field(k, "name", &entity.name, "Name")
    if kit.row(k, {id = "kind", width = ui.size_grow(), gap_lp = 6}) {
        role, shape := int(entity.role), int(entity.shape)
        if kit.dropdown(k, "role", ROLE_NAMES[:], &role) {
            entity.role = game.Role(role)
            entity.color = game.ROLE_COLORS[entity.role]
        }
        if kit.dropdown(k, "shape", SHAPE_NAMES[:], &shape) do entity.shape = view3d.Shape(shape)
    }
    vector_row(k, "Position", &entity.pos_m)
    vector_row(k, "Size", &entity.size_m, SIZE_MIN_M)
    kit.label(k, "Turn", .Secondary)
    _ = kit.drag(k, "yaw", &entity.yaw_deg, -360, 360, 0.5, "%.1f", "deg")
    if entity.role == .Mover || entity.role == .Hazard {
        vector_row(k, "Goes by", &entity.move_m)
        if kit.row(k, {id = "timing", width = ui.size_grow(), gap_lp = 6}) {
            _ = kit.drag(k, "period", &entity.period_s, 0, 60, 0.02, "%.1f", "s")
            _ = kit.drag(k, "phase", &entity.phase, 0, 1, 0.005, "%.2f", "phase")
        }
    }
}

ship_panel :: proc(state: ^State, k: kit.Kit) {
    ship := &state.ship
    if kit.row(k, {id = "ship_buttons", width = ui.size_grow(), gap_lp = 6, cross_align = .Center}) {
        if kit.button(k, "Play in own window", {size = .Sm, disabled = ship.is_running}).clicked do state.command = .Start_Player
        if kit.button(k, "Export exe...", {size = .Sm}).clicked                                  do state.command = .Export
    }
    if ship.is_running {
        kit.badge(k, "Game is running", .Success)
        kit.paragraph(k, "Move a block here and look at the other window.", .Dim)
    } else {
        kit.paragraph(k, "The game is another program without this editor in it. It gets the level as a pack: raw rows, nothing to parse.", .Dim)
    }
    if ship.exe_bytes > 0 {
        kit.divider(k)
        kit.mono(k, filepath.base(base.text_buf_str(&ship.path)))
        kit.mono_f(k, "program %7.1f KB", f64(ship.exe_bytes) / 1024)
        kit.mono_f(k, "level   %7.1f KB", f64(ship.pack_bytes) / 1024)
    }
}

topbar :: proc(state: ^State, k: kit.Kit) {
    if kit.row(k, {id = "topbar", width = ui.size_grow(), height = ui.size_lp(TOPBAR_H_LP), pad_lp = {10, 0}, gap_lp = 6, cross_align = .Center}) {
        if kit.button(k, "New", {size = .Sm}).clicked                                                   do state.command = .New
        if kit.button(k, "Open...", {size = .Sm}).clicked                                               do state.command = .Open
        if kit.button(k, "Save", {size = .Sm, tooltip = "Ctrl+S"}).clicked                              do state.command = .Save
        if kit.icon_button(k, "undo", .Undo, {variant = .Ghost, size = .Sm, disabled = !can_undo(state), tooltip = "Undo  (Ctrl+Z)"}).clicked do scene_undo(state, false)
        if kit.icon_button(k, "redo", .Redo, {variant = .Ghost, size = .Sm, disabled = !base.undo_tree_can_redo(&state.undo), tooltip = "Redo  (Ctrl+Y)"}).clicked do scene_undo(state, true)
        kit.spacer(k)

        switch state.mode {
        case .Edit:
            if kit.button(k, "Play###play", {variant = .Primary, size = .Sm, min_width_lp = 64, tooltip = "F5"}).clicked do play_start(state)
        case .Playing:
            if kit.button(k, "Pause###play", {size = .Sm, min_width_lp = 64}).clicked do state.mode, state.pane.is_locked = .Paused, false
        case .Paused:
            if kit.button(k, "Continue###play", {variant = .Primary, size = .Sm, min_width_lp = 64}).clicked do play_start(state)
            if kit.button(k, "Step", {size = .Sm, tooltip = "1/120 s"}).clicked do game.world_advance(&state.world, {}, game.STEP_S)
        }
        if state.mode != .Edit && kit.button(k, "Stop", {size = .Sm, tooltip = "Esc"}).clicked do play_stop(state)
        kit.spacer(k)

        kit.label(k, base.text_buf_str(&state.message), .Dim)
        if state.mode != .Playing do view3d_ui.pane_buttons(&state.pane, k)
    }
}

draw_pane :: proc(user_data: rawptr, k: kit.Kit, view_id: string, _: i32) -> (handled: bool, changed: bool) {
    state := cast(^State)user_data
    switch view_id {
    case "scene":    scene_pane(state, k)
    case "entities": entities_panel(state, k)
    case "props":    props_panel(state, k)
    case "ship":     ship_panel(state, k)
    case:            return false, false
    }
    return true, false
}

// After the widgets: a text field takes its own Delete and Ctrl+Z first.
keys_handle :: proc(state: ^State) {
    events := &state.host.os.events
    if base.input_consume_key_press(events, .F5) {
        if state.mode == .Edit do play_start(state)
        else                   do play_stop(state)
    }
    if state.mode != .Edit {
        if base.input_consume_key_press(events, .Escape) do play_stop(state)
        if base.input_consume_key_press(events, .R)      do game.world_init(&state.world, &state.scene)
        return
    }
    if base.input_consume_key_press(events, .S, {.Ctrl})                      do state.command = .Save
    if base.input_consume_key_press(events, .Z, {.Ctrl}, allow_repeat = true) do scene_undo(state, false)
    if base.input_consume_key_press(events, .Y, {.Ctrl}, allow_repeat = true) do scene_undo(state, true)
    if base.input_consume_key_press(events, .D, {.Ctrl})                      do entity_duplicate(state)
    if base.input_consume_key_press(events, .Delete)                          do entity_delete(state)
    if base.input_consume_key_press(events, .F) {
        pos := selected_pos(state)
        view3d_ui.pane_frame(&state.pane, game.wide(pos^) if pos != nil else {5, 8, 2}, 3 if pos != nil else 13)
    }
}

demo_frame :: proc(host: ^app.App, state: ^State, k: kit.Kit) {
    if state.device_generation != host.device_generation {
        state.device_generation = host.device_generation
        if !gpu_init(state) {
            app.quit(host)
            return
        }
    }
    play_advance(state)
    topbar(state, k)
    gap_px := k.theme.gap_lp * host.ui.dpi_scale
    top_px := TOPBAR_H_LP * host.ui.dpi_scale
    bounds := base.Rect{gap_px, top_px, max(host.ui.viewport_size_px.x - gap_px * 2, 0), max(host.ui.viewport_size_px.y - top_px - gap_px, 0)}
    kit.spacer(k)
    kit.dock_workspace(k, &state.dock, bounds, gap_px, draw_pane, state)

    before := state.scene
    keys_handle(state)
    if state.mode == .Edit do scene_commit(state)
    if state.command != .None || !scene_is_same(&before, &state.scene) do ui.request_redraw(&host.ui)
}

command_run :: proc(state: ^State) {
    command := state.command
    state.command = .None
    os_state, window := &state.host.os, state.host.window
    switch command {
    case .None:
    case .New:
        scene := new(game.Scene, context.temp_allocator)
        game.scene_default(scene)
        scene_open(state, scene^, "")
    case .Open:
        path := platform.file_dialog(os_state, window, .Open, "Level", LEVEL_EXTENSION, "")
        if path == "" do break
        data, err := os.read_entire_file(path, context.temp_allocator)
        if err != nil {
            say(state, "Cannot open %s: %s", filepath.base(path), os.error_string(err))
            break
        }
        scene   := new(game.Scene, context.temp_allocator)
        problem := scene_from_json(data, scene)
        if problem != "" {
            say(state, "%s", problem)
            break
        }
        scene_open(state, scene^, path)
        say(state, "Opened %s", filepath.base(path))
    case .Save, .Save_As:
        path := fmt.tprint(base.text_buf_str(&state.path))
        if path == "" || command == .Save_As do path = platform.file_dialog(os_state, window, .Save, "Level", LEVEL_EXTENSION, path if path != "" else "level.json")
        if path == "" do break
        data, ok := scene_to_json(&state.scene)
        if !ok do break
        if err := platform.replace_file(path, data); err != nil {
            say(state, "Cannot save: %s", os.error_string(err))
            break
        }
        state.path  = base.text_buf_make(platform.PATH_MAX, path)
        state.saved = state.scene
        say(state, "Saved %s", filepath.base(path))
    case .Start_Player:
        player_start(state)
    case .Export:
        path := platform.file_dialog(os_state, window, .Save, "Game", "exe", "My game.exe")
        if path != "" do game_export(state, path)
    }
}

@(require_results)
gpu_init :: proc(state: ^State) -> (ok: bool) {
    gpu.shutdown(&state.gpu)
    gpu.init(&state.gpu, &state.host.rhi)              or_return
    game.renderer_init(&state.renderer, &state.gpu)    or_return
    return view3d_ui.pane_init_gpu(&state.pane, &state.gpu)
}

state_init :: proc(state: ^State, host: ^app.App) -> (ok: bool) {
    state.host      = host
    state.move.axis = -1
    base.undo_tree_init(&state.undo, UNDO_STEP_MAX)
    scene := new(game.Scene, context.temp_allocator)
    game.scene_default(scene)
    scene_open(state, scene^, "")
    gpu_init(state) or_return
    state.pane.camera.yaw_rad, state.pane.camera.pitch_rad = 0.7, 0.62
    view3d_ui.pane_frame(&state.pane, {5, 8, 2}, 13)

    kit.dock_init(&state.dock, transmute([]u8)string(VIEWS_JSON), transmute([]u8)string(WORKSPACES_JSON), WORKSPACE_ORDER[:])
    kit.dock_find_view(&state.dock, "scene").edge_to_edge = true
    return true
}

state_shutdown :: proc(state: ^State) {
    kit.dock_shutdown(&state.dock)
    base.undo_tree_shutdown(&state.undo)
    gpu.shutdown(&state.gpu)
}

main :: proc() {
    host := new(app.App)
    defer free(host)
    if !app.init(host, {width = ui.size_lp(1480), height = ui.size_lp(860), title = "Demo: game editor", devtools = .Always}) {
        fmt.eprintln("demo_engine: app.init failed")
        return
    }
    defer app.shutdown(host)

    state := new(State)
    defer free(state)
    if !state_init(state, host) {
        fmt.eprintln("demo_engine: no 3D renderer")
        return
    }
    defer state_shutdown(state)

    app.set_live_resize(host, proc(host: ^app.App, user_data: rawptr) {
        demo_frame(host, cast(^State)user_data, app.make_kit(host))
    }, state)
    defer app.set_live_resize(host, nil)

    for app.step(host) {
        player_poll(state)
        command_run(state)
        if app.begin_frame(host) {
            demo_frame(host, state, app.make_kit(host))
            app.end_frame(host)
        }
    }
}
