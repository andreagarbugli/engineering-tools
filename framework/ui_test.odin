package framework

import "core:fmt"
import "core:testing"

// =================================================================================================
// UI tests without a window or a GPU: rules that are easy to break and hard to see on screen
// =================================================================================================

@(private = "file")
Test_Rig :: struct {
    ui:     UI_State,
    input:  Input_State,
    events: OS_Event_Queue,
    theme:  UI_Theme,
}

@(private = "file") TEST_WINDOW :: OS_Window_Handle{ index = 1, gen = 1 } // Never opened, only compared
@(private = "file") TEST_W_PX   :: i32(800)
@(private = "file") TEST_H_PX   :: i32(600)

@(private = "file")
rig_make :: proc(desc: UI_Desc = {}) -> ^Test_Rig {
    rig := new(Test_Rig)
    ui_init(&rig.ui, desc)
    rig.theme      = theme_make_dark()
    rig.ui.metrics = rig.theme.metrics
    return rig
}

@(private = "file")
rig_destroy :: proc(rig: ^Test_Rig) {
    ui_shutdown(&rig.ui)
    free(rig)
}

@(private = "file")
rig_begin :: proc(rig: ^Test_Rig) -> UI_Kit {
    input_begin_frame(&rig.input, &rig.events)
    ui_begin_frame(&rig.ui, TEST_WINDOW, &rig.input, &rig.events, TEST_W_PX, TEST_H_PX, 1.0)
    return kit_make(&rig.ui, &rig.theme)
}

@(private = "file")
rig_end :: proc(rig: ^Test_Rig) {
    _ = ui_end_frame(&rig.ui)
    input_end_frame(&rig.events)
}

@(private = "file")
rig_move :: proc(rig: ^Test_Rig, pos_px: [2]f32) {
    os_event_push(&rig.events, OS_Event{ kind = .Mouse_Move, window = TEST_WINDOW, pos_px = pos_px })
}

@(private = "file")
rig_button :: proc(rig: ^Test_Rig, pos_px: [2]f32, is_down: bool, button: Mouse_Button = .Left) {
    os_event_push(&rig.events, OS_Event{ kind = .Mouse_Button, window = TEST_WINDOW, mouse_button = button, is_down = is_down, pos_px = pos_px })
}

@(private = "file")
rig_wheel :: proc(rig: ^Test_Rig, pos_px: [2]f32, notches: f32) {
    os_event_push(&rig.events, OS_Event{ kind = .Mouse_Wheel, window = TEST_WINDOW, pos_px = pos_px, wheel_delta = { 0, notches } })
}

@(private = "file")
rig_key :: proc(rig: ^Test_Rig, key: Key_Code, modifiers: Key_Modifier_Set = {}) {
    os_event_push(&rig.events, OS_Event{ kind = .Key, window = TEST_WINDOW, key = key, is_down = true, modifiers = modifiers })
    os_event_push(&rig.events, OS_Event{ kind = .Key, window = TEST_WINDOW, key = key, modifiers = modifiers })
}

@(private = "file")
rig_type :: proc(rig: ^Test_Rig, text: string) {
    for ch in text do os_event_push(&rig.events, OS_Event{ kind = .Text_Char, window = TEST_WINDOW, codepoint = ch })
}

@(test)
test_input_queue_keeps_the_button_up_after_many_moves :: proc(t: ^testing.T) {
    queue: OS_Event_Queue
    for step in 0 ..< OS_EVENT_CAPACITY * 2 {
        os_event_push(&queue, OS_Event{ kind = .Mouse_Move, window = TEST_WINDOW, pos_px = { f32(step), 0 } })
    }
    os_event_push(&queue, OS_Event{ kind = .Mouse_Button, window = TEST_WINDOW, mouse_button = .Left })
    testing.expect_value(t, queue.tail - queue.head, u32(2))
}

@(test)
test_ui_too_many_boxes_are_skipped_and_counted :: proc(t: ^testing.T) {
    rig := rig_make({ box_capacity = 32, cache_capacity = 64 })
    defer rig_destroy(rig)
    kit := rig_begin(rig)
    for i in 0 ..< 100 {
        if kit_row(kit, { id = fmt.tprintf("row_%d", i), width = size_px(10), height = size_px(10) }) do _ = kit_button(kit, "Press")
    }
    rig_end(rig)
    testing.expect(t, rig.ui.dropped_box_count > 0)
    testing.expect_value(t, rig.ui.parent_depth, 1) // Only the root is left open
}

@(test)
test_ui_layout_wraps_and_reports_mistakes :: proc(t: ^testing.T) {
    rig := rig_make()
    defer rig_destroy(rig)
    prims: Prim_Buffer
    prim_init(&prims, 256)
    defer prim_shutdown(&prims)
    rig.ui.prims       = &prims
    rig.ui.debug_flags = { .Highlight_Overflow, .Highlight_Duplicate_Ids }

    kit := rig_begin(rig)
    ids: [4]UI_Id
    if kit_row(kit, { id = "wrap", width = size_px(200), gap_px = 8, flags = { .Wrap_Children } }) {
        for &id, i in ids {
            id = ui_id_from_int(kit.ui, "item", i)
            _ = ui_push_box(kit.ui, { id = id, size = { size_px(80), size_px(24) } })
        }
    }
    rig_end(rig)
    first, _ := ui_last_rect(&rig.ui, ids[0])
    third, _ := ui_last_rect(&rig.ui, ids[2])
    testing.expect(t, third.y_px > first.y_px && third.x_px == first.x_px)
    testing.expect_value(t, rig.ui.debug_overflow_count, 0)
    testing.expect_value(t, rig.ui.debug_duplicate_id_count, 0)

    kit = rig_begin(rig)
    if kit_row(kit, { id = "spill", width = size_px(100), height = size_px(40) }) {
        for width_px in ([?]f32{ 160, 20 }) {
            _ = ui_push_box(kit.ui, { id = ui_id_from_string(kit.ui, "same"), size = { size_px(width_px), size_px(20) } })
        }
    }
    rig_end(rig)
    testing.expect(t, rig.ui.debug_overflow_count >= 1)
    testing.expect_value(t, rig.ui.debug_duplicate_id_count, 1)
}

@(test)
test_ui_pointer_goes_to_the_topmost_box :: proc(t: ^testing.T) {
    rig := rig_make()
    defer rig_destroy(rig)
    Clicks :: struct { below, above: int }
    frame :: proc(rig: ^Test_Rig, clicks: ^Clicks) {
        kit := rig_begin(rig)
        if kit_button(kit, "Below", { width = size_px(200) }).clicked do clicks.below += 1
        if ui_overlay(kit.ui, { id = "panel", floating_rect = { 0, 0, 100, 24 } }) {
            if kit_button(kit, "Above", { width = size_px(60) }).clicked do clicks.above += 1
        }
        rig_end(rig)
    }
    clicks: Clicks
    for _ in 0 ..< 2 do frame(rig, &clicks)

    // On the panel's button, then on the empty part of the panel
    for pos in ([?][2]f32{ { 5, 5 }, { 90, 12 } }) {
        rig_move(rig, pos)
        rig_button(rig, pos, true)
        frame(rig, &clicks)
        rig_button(rig, pos, false)
        frame(rig, &clicks)
    }
    testing.expect_value(t, clicks, Clicks{ above = 1 })
}

@(test)
test_field_never_loses_an_edit :: proc(t: ^testing.T) {
    Scene :: struct { number: f32, period: u32, ids: [2]UI_Id }
    frame :: proc(rig: ^Test_Rig, scene: ^Scene) {
        kit := rig_begin(rig)
        if kit_col(kit, { id = "fields", width = size_px(300) }) {
            _ = kit_float_field(kit, "number", &scene.number, 0, 1000)
            _ = kit_int_field(kit, "period", &scene.period, 10, 1_000_000)
        }
        count := 0
        for box in rig.ui.boxes[1:rig.ui.box_count] {
            if .Focusable not_in box.flags || count == len(scene.ids) do continue
            scene.ids[count] = box.id
            count += 1
        }
        rig_end(rig)
    }
    click :: proc(rig: ^Test_Rig, scene: ^Scene, pos_px: [2]f32) {
        rig_move(rig, pos_px)
        rig_button(rig, pos_px, true)
        frame(rig, scene)
        rig_button(rig, pos_px, false)
        frame(rig, scene)
    }
    rig := rig_make()
    defer rig_destroy(rig)
    scene := Scene{ number = 1.5, period = 100 }
    for _ in 0 ..< 2 do frame(rig, &scene)
    rect, _   := ui_last_rect(&rig.ui, scene.ids[0])
    number_px := [2]f32{ rect.x_px + rect.width_px * 0.5, rect.y_px + rect.height_px * 0.5 }

    // Everything arrives in one slow frame: keys and letters keep their order, and Tab moves on in between.
    click(rig, &scene, number_px)
    rig_key(rig, .A, { ui_primary_modifier() })
    rig_type(rig, "425")
    rig_key(rig, .Left)
    rig_type(rig, ".")
    rig_key(rig, .Tab)
    rig_type(rig, "777")
    for _ in 0 ..< 3 do frame(rig, &scene)
    testing.expect_value(t, scene.number, 42.5)
    testing.expect_value(t, rig.ui.focus_id, scene.ids[1])
    rig_key(rig, .Enter)
    for _ in 0 ..< 2 do frame(rig, &scene)
    testing.expect(t, scene.period != 100)

    // A click elsewhere keeps the edit, Escape does not.
    click(rig, &scene, number_px)
    rig_key(rig, .A, { ui_primary_modifier() })
    rig_type(rig, "7")
    frame(rig, &scene)
    click(rig, &scene, { 700, 500 })
    testing.expect_value(t, scene.number, 7)
    click(rig, &scene, number_px)
    rig_key(rig, .A, { ui_primary_modifier() })
    rig_type(rig, "9")
    rig_key(rig, .Escape)
    for _ in 0 ..< 2 do frame(rig, &scene)
    testing.expect_value(t, scene.number, 7)
}

@(private = "file", rodata)
TEST_SUBMENU := [?]Kit_Menu_Item{ { id = 11, label = "Alpha" }, { id = 12, label = "Beta" }, { id = 13, label = "Gamma" } }

// Right click on a box of 300 x 400
@(private = "file")
rig_menu_frame :: proc(rig: ^Test_Rig) -> (picked: u32) {
    kit    := rig_begin(rig)
    box_id := ui_id_from_string(kit.ui, "target")
    items  := [?]Kit_Menu_Item{
        { id = 1, label = "Open" },
        {},
        { id = 2, label = "Off", flags = { .Disabled } },
        { label = "More", children = TEST_SUBMENU[:] },
        { id = 3, label = "Move" },
        { id = 4, label = "Quit" },
    }
    _ = ui_push_box(kit.ui, { id = box_id, size = { size_px(300), size_px(400) } })
    picked = kit_context_menu(kit, box_id, items[:])
    rig_end(rig)
    return picked
}

@(private = "file")
rig_menu_row :: proc(rig: ^Test_Rig, label: string) -> (center_px: [2]f32) {
    for box_idx in 0 ..< rig.ui.box_count {
        rect := rig.ui.boxes[box_idx].rect
        if rig.ui.box_draws[box_idx].text == label do center_px = { rect.x_px + rect.width_px / 2, rect.y_px + rect.height_px / 2 }
    }
    return center_px
}

@(test)
test_menu_submenu_waits_for_a_diagonal_mouse :: proc(t: ^testing.T) {
    rig := rig_make()
    defer rig_destroy(rig)
    menu := &rig.ui.menu
    _ = rig_menu_frame(rig)
    rig_button(rig, { 100, 100 }, true, .Right)
    _ = rig_menu_frame(rig)
    more_px := rig_menu_row(rig, "More")
    rig_move(rig, more_px)
    for _ in 0 ..< 20 do _ = rig_menu_frame(rig)
    testing.expect_value(t, menu.level_count, 2)
    testing.expect(t, !rig.ui.animating && !rig.ui.needs_redraw) // Open and at rest: idle

    // Over "Move" and "Quit" to the last row of the submenu
    gamma_px := rig_menu_row(rig, "Gamma")
    for step in 1 ..= 12 {
        rig_move(rig, more_px + (gamma_px - more_px) * (f32(step) / 12))
        _ = rig_menu_frame(rig)
        testing.expect_value(t, menu.cursor[0], 3)
    }
    testing.expect_value(t, menu.cursor[1], 2)

    // Straight down is not on the way
    rig_move(rig, more_px)
    _ = rig_menu_frame(rig)
    rig_move(rig, { more_px.x - 40, rig_menu_row(rig, "Move").y })
    _ = rig_menu_frame(rig)
    testing.expect_value(t, menu.cursor[0], 4)
    testing.expect_value(t, menu.level_count, 1)
}

@(test)
test_menu_takes_keys_in_the_order_pressed :: proc(t: ^testing.T) {
    rig := rig_make()
    defer rig_destroy(rig)
    _ = rig_menu_frame(rig)
    rig_button(rig, { 100, 100 }, true, .Right)
    _ = rig_menu_frame(rig)
    for key in ([?]Key_Code{ .Down, .Down, .Right, .Down, .Enter }) do rig_key(rig, key) // All in one slow frame
    testing.expect_value(t, rig_menu_frame(rig), 12)
    testing.expect_value(t, rig.ui.menu.id, UI_ID_NIL)
}

@(test)
test_menu_leaves_the_text_field_open :: proc(t: ^testing.T) {
    rig := rig_make()
    defer rig_destroy(rig)
    buf := text_buf_make(32, "hello")
    frame :: proc(rig: ^Test_Rig, buf: ^Text_Buf(32)) {
        kit := rig_begin(rig)
        _ = kit_text_field(kit, "field", buf, width = size_px(200))
        rig_end(rig)
    }
    frame(rig, &buf)
    rig_button(rig, { 50, 10 }, true)
    rig_button(rig, { 50, 10 }, false)
    for _ in 0 ..< 2 do frame(rig, &buf)
    rig_key(rig, .A, { .Ctrl })
    frame(rig, &buf)
    rig_button(rig, { 50, 10 }, true, .Right)
    for _ in 0 ..< 3 do frame(rig, &buf)
    testing.expect(t, rig.ui.menu.id != UI_ID_NIL && rig.ui.menu.id == rig.ui.text_edit.id)

    cut_px := rig_menu_row(rig, "Cut")
    rig_move(rig, cut_px)
    rig_button(rig, cut_px, true)
    frame(rig, &buf)
    rig_button(rig, cut_px, false)
    frame(rig, &buf)
    testing.expect_value(t, buf.len, 0) // The whole selection, so it was still there

    // Still being edited, and the space that picks a row is not typed
    rig_type(rig, "a")
    frame(rig, &buf)
    rig_key(rig, .Menu)
    rig_type(rig, "s")
    rig_key(rig, .Space)
    rig_type(rig, " ")
    for _ in 0 ..< 2 do frame(rig, &buf)
    testing.expect_value(t, text_buf_str(&buf), "a")
    testing.expect(t, rig.ui.text_edit.mark != rig.ui.text_edit.cursor) // Select all
}

@(test)
test_inspector_edits_every_number_type :: proc(t: ^testing.T) {
    Numbers :: struct {
        a: i8, b: i16, c: i32, d: i64, e: u8, f: u16, g: u32, h: u64, i: f32, j: f64,
    }
    frame :: proc(rig: ^Test_Rig, numbers: ^Numbers) {
        kit := rig_begin(rig)
        if kit_col(kit, { id = "col", width = size_px(300) }) do _ = kit_inspect_struct(kit, numbers)
        rig_end(rig)
    }
    rig := rig_make()
    defer rig_destroy(rig)
    numbers: Numbers
    for _ in 0 ..< 2 do frame(rig, &numbers)
    for text in ([?]string{ "-7", "-300", "-70000", "-5000000000", "200", "60000", "4000000000", "18446744073709551615", "0.5", "0.1" }) {
        rig_key(rig, .Tab)
        frame(rig, &numbers) // Tab opens the field with everything selected
        rig_type(rig, text)
        rig_key(rig, .Enter)
        for _ in 0 ..< 2 do frame(rig, &numbers)
    }
    testing.expect_value(t, numbers, Numbers{ -7, -300, -70000, -5_000_000_000, 200, 60000, 4_000_000_000, max(u64), 0.5, 0.1 })
}

@(test)
test_canvas_holds_the_point_under_the_pointer :: proc(t: ^testing.T) {
    Scene :: struct { view: Canvas_View, sig: UI_Signal }
    frame :: proc(rig: ^Test_Rig, scene: ^Scene) {
        ui := rig_begin(rig).ui
        id := ui_id_from_string(ui, "canvas")
        scene.sig = canvas_input(ui, id, &scene.view, { zoom_min = 0.1, zoom_max = 8 })
        _ = ui_push_box(ui, { id = id, flags = CANVAS_FLAGS, size = { size_px(600), size_px(400) } })
        rig_end(rig)
    }
    holds :: proc(scene: Scene, world: [2]f64, pos_px: [2]f32) -> bool {
        off := canvas_to_world(canvas_map(scene.view, scene.sig.rect, 1), pos_px) - world
        return abs(off.x) < 1e-6 && abs(off.y) < 1e-6
    }
    rig := rig_make()
    defer rig_destroy(rig)
    scene: Scene
    from, to := [2]f32{ 300, 250 }, [2]f32{ 410, 180 }
    rig_move(rig, from)
    for _ in 0 ..< 2 do frame(rig, &scene)
    held := canvas_to_world(canvas_map(scene.view, scene.sig.rect, 1), from)

    // Pan, and zoom while panning
    rig_button(rig, from, true, .Middle)
    frame(rig, &scene)
    rig_move(rig, to)
    rig_wheel(rig, to, 3)
    frame(rig, &scene)
    testing.expect(t, scene.view.lp_per_unit.x > 1.7 && holds(scene, held, to))
    rig_button(rig, to, false, .Middle)
    frame(rig, &scene)

    // Zoom in and out again, then on past the limit: the view must not start to slide
    for step in 0 ..< 100 {
        rig_wheel(rig, to, 1 if step < 30 else -1)
        frame(rig, &scene)
        testing.expect(t, holds(scene, held, to))
    }
    testing.expect(t, abs(scene.view.lp_per_unit.x - 0.1) < 1e-9)
}

@(test)
test_canvas_is_exact_an_hour_in_at_one_ns_per_px :: proc(t: ^testing.T) {
    HOUR_NS :: f64(3600e9)
    m := canvas_map({ origin = { HOUR_NS, 0 }, lp_per_unit = 1 }, { 0, 0, 600, 400 }, 1)
    for ns in 0 ..< 600 do testing.expect(t, abs(canvas_to_px(m, { HOUR_NS + f64(ns), 0 }).x - f32(ns)) < 0.01)
    lo_px, hi_px, visible := canvas_span_px(m, .Row, 0, HOUR_NS * 2) // Cut near the edges
    testing.expect(t, visible && lo_px == -64 && hi_px == 664)
}

// Which glass primitives need a copy of the scene, and of which part.
@(private = "file")
glass_copies :: proc(prims: []Primitive_Instance) -> (at: bit_set[0 ..< 64; u64], regions: [RHI_SCENE_COPY_COUNT_MAX][4]f32) {
    plan: Scene_Copy_Plan
    for prim, prim_idx in prims {
        if .Glass not_in prim.flags do continue
        region := scene_copy_before_glass(&plan, prims, u32(prim_idx), { 1000, 800 }) or_continue
        regions[plan.copy_count - 1] = region
        at += { prim_idx }
    }
    return at, regions
}

@(test)
test_glass_copies_only_when_something_new_is_behind_it :: proc(t: ^testing.T) {
    rect  :: proc(x, y, w, h: f32) -> Primitive_Instance { return { pos_px = { x, y }, size_px = { w, h }, fill_color = rgba8(255, 255, 255, 255), kind = .Rect } }
    glass :: proc(x, y, w, h: f32) -> Primitive_Instance { return { pos_px = { x, y }, size_px = { w, h }, inset_px = 10, kind = .Image, flags = { .Glass }, tex_slot = RHI_TEXTURE_SLOT_SCENE } }

    apart := [?]Primitive_Instance{ rect(0, 0, 1000, 800), glass(100, 100, 200, 200), rect(120, 120, 50, 20), glass(400, 100, 200, 200), glass(100, 400, 200, 200) }
    at, regions := glass_copies(apart[:])
    testing.expect_value(t, at, bit_set[0 ..< 64; u64]{ 1 })
    testing.expect_value(t, regions[0], [4]f32{ 89, 89, 611, 611 }) // The blur reaches 10 px out, the filter one more

    stacked := [?]Primitive_Instance{ rect(0, 0, 1000, 800), glass(100, 100, 200, 200), glass(250, 250, 200, 200), glass(400, 400, 200, 200) }
    at, _ = glass_copies(stacked[:])
    testing.expect_value(t, at, bit_set[0 ..< 64; u64]{ 1, 2, 3 })

    many: [20]Primitive_Instance
    for &prim, prim_idx in many do prim = glass(100 + f32(prim_idx) * 10, 100, 200, 200)
    at, _ = glass_copies(many[:])
    testing.expect_value(t, card(at), RHI_SCENE_COPY_COUNT_MAX)
}

@(test)
test_rhi_prims_room_doubles_up_to_the_capacity :: proc(t: ^testing.T) {
    testing.expect_value(t, rhi_prims_room(RHI_PRIMS_ROOM_START, 131_072), RHI_PRIMS_ROOM_START)
    testing.expect_value(t, rhi_prims_room(RHI_PRIMS_ROOM_START + 1, 131_072), RHI_PRIMS_ROOM_START * 2)
    testing.expect_value(t, rhi_prims_room(90_000, 100_000), 100_000)
    testing.expect_value(t, rhi_prims_room(10, 500), 500)
}

@(test)
test_glyph_atlas_grows_and_keeps_its_glyphs :: proc(t: ^testing.T) {
    text_state: Text_State
    text_init(&text_state)
    defer text_shutdown(&text_state)
    prims: Prim_Buffer
    prim_init(&prims, 256)
    defer prim_shutdown(&prims)

    atlas := &text_state.atlas_packer
    first_px: [2]f32
    for size_idx in 0 ..< 60 {
        prim_reset(&prims)
        _ = text_draw(&text_state, &prims, { 0, 10 }, 40 + f32(size_idx), 0, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz", {}, .Sans_600)
        if size_idx == 0 do first_px = prims.items[0].uv_rect.xy * f32(atlas.width_px)
        if atlas.width_px > GLYPH_ATLAS_SIZE_START_PX do break
    }
    testing.expect_value(t, atlas.width_px, GLYPH_ATLAS_SIZE_START_PX * 2)

    // The very first glyph is still at its pixels, so drawing it again rasterizes nothing.
    glyph_count := text_state.glyph_cache_count
    prim_reset(&prims)
    _ = text_draw(&text_state, &prims, { 0, 10 }, 40, 0, "A", {}, .Sans_600)
    testing.expect_value(t, text_state.glyph_cache_count, glyph_count)
    testing.expect_value(t, prims.items[0].uv_rect.xy * f32(atlas.width_px), first_px)
}
