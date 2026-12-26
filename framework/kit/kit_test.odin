#+build !js
package kit

import "core:fmt"
import "core:testing"
import "../base"
import "../ui"

// =================================================================================================
// UI tests without a window or a GPU: rules that are easy to break and hard to see on screen
// =================================================================================================

@(private = "file")
Test_Rig :: struct {
    ui:     ui.State,
    input:  base.Input_State,
    events: base.Event_Queue,
    theme:  Theme,
}

@(private = "file") TEST_WINDOW :: base.Window_Handle{ index = 1, gen = 1 } // Never opened, only compared
@(private = "file") TEST_W_PX   :: i32(800)
@(private = "file") TEST_H_PX   :: i32(600)

@(private = "file")
rig_make :: proc(desc: ui.Desc = {}) -> ^Test_Rig {
    rig := new(Test_Rig)
    ui.init(&rig.ui, desc)
    rig.theme      = theme_make_dark()
    rig.ui.metrics = rig.theme.metrics
    return rig
}

@(private = "file")
rig_destroy :: proc(rig: ^Test_Rig) {
    ui.shutdown(&rig.ui)
    free(rig)
}

@(private = "file")
rig_begin :: proc(rig: ^Test_Rig) -> Kit {
    base.input_begin_frame(&rig.input, &rig.events)
    ui.begin_frame(&rig.ui, TEST_WINDOW, &rig.input, &rig.events, TEST_W_PX, TEST_H_PX, 1.0)
    return create(&rig.ui, &rig.theme)
}

@(private = "file")
rig_end :: proc(rig: ^Test_Rig) -> (needs_redraw: bool) {
    needs_redraw = ui.end_frame(&rig.ui)
    base.input_end_frame(&rig.events)
    return
}

@(private = "file")
rig_move :: proc(rig: ^Test_Rig, pos_px: [2]f32) {
    base.event_push(&rig.events, base.Event{ kind = .Mouse_Move, window = TEST_WINDOW, pos_px = pos_px })
}

@(private = "file")
rig_button :: proc(rig: ^Test_Rig, pos_px: [2]f32, is_down: bool, button: base.Mouse_Button = .Left) {
    base.event_push(&rig.events, base.Event{ kind = .Mouse_Button, window = TEST_WINDOW, mouse_button = button, is_down = is_down, pos_px = pos_px })
}

@(private = "file")
rig_wheel :: proc(rig: ^Test_Rig, pos_px: [2]f32, notches: f32) {
    base.event_push(&rig.events, base.Event{ kind = .Mouse_Wheel, window = TEST_WINDOW, pos_px = pos_px, wheel_delta = { 0, notches } })
}

@(private = "file")
rig_key :: proc(rig: ^Test_Rig, key: base.Key_Code, modifiers: base.Key_Modifier_Set = {}) {
    base.event_push(&rig.events, base.Event{ kind = .Key, window = TEST_WINDOW, key = key, is_down = true, modifiers = modifiers })
    base.event_push(&rig.events, base.Event{ kind = .Key, window = TEST_WINDOW, key = key, modifiers = modifiers })
}

@(private = "file")
rig_type :: proc(rig: ^Test_Rig, text: string) {
    for ch in text do base.event_push(&rig.events, base.Event{ kind = .Text_Char, window = TEST_WINDOW, codepoint = ch })
}

@(test)
test_input_queue_keeps_the_button_up_after_many_moves :: proc(t: ^testing.T) {
    queue: base.Event_Queue
    for step in 0 ..< base.EVENT_CAPACITY * 2 {
        base.event_push(&queue, base.Event{ kind = .Mouse_Move, window = TEST_WINDOW, pos_px = { f32(step), 0 } })
    }
    base.event_push(&queue, base.Event{ kind = .Mouse_Button, window = TEST_WINDOW, mouse_button = .Left })
    testing.expect_value(t, queue.tail - queue.head, u32(2))
}

@(test)
test_ui_too_many_boxes_are_skipped_and_counted :: proc(t: ^testing.T) {
    rig := rig_make({ box_capacity = 32, cache_capacity = 64 })
    defer rig_destroy(rig)
    k := rig_begin(rig)
    for i in 0 ..< 100 {
        if row(k, { id = fmt.tprintf("row_%d", i), width = ui.size_lp(10), height = ui.size_lp(10) }) do _ = button(k, "Press")
    }
    rig_end(rig)
    testing.expect(t, rig.ui.dropped_box_count > 0)
    testing.expect_value(t, rig.ui.parent_depth, 1) // Only the root is left open
}

@(test)
test_ui_layout_wraps_and_reports_mistakes :: proc(t: ^testing.T) {
    rig := rig_make()
    defer rig_destroy(rig)
    prims: base.Prim_Buffer
    base.prim_init(&prims, 256)
    defer base.prim_shutdown(&prims)
    rig.ui.prims       = &prims
    rig.ui.debug_flags = { .Highlight_Overflow, .Highlight_Duplicate_Ids }

    k := rig_begin(rig)
    ids: [4]base.Id
    if row(k, { id = "wrap", width = ui.size_lp(200), gap_lp = 8, flags = { .Wrap_Children } }) {
        for &id, i in ids {
            id = ui.id_from_int(k.ui, "item", i)
            _ = ui.push_box(k.ui, { id = id, size = { ui.size_lp(80), ui.size_lp(24) } })
        }
    }
    rig_end(rig)
    first, _ := ui.prev_rect(&rig.ui, ids[0])
    third, _ := ui.prev_rect(&rig.ui, ids[2])
    testing.expect(t, third.y_px > first.y_px && third.x_px == first.x_px)
    testing.expect_value(t, rig.ui.debug_overflow_count, 0)
    testing.expect_value(t, rig.ui.debug_duplicate_id_count, 0)

    k = rig_begin(rig)
    if row(k, { id = "spill", width = ui.size_lp(100), height = ui.size_lp(40) }) {
        for width_lp in ([?]f32{ 160, 20 }) {
            _ = ui.push_box(k.ui, { id = ui.id_from_string(k.ui, "same"), size = { ui.size_lp(width_lp), ui.size_lp(20) } })
        }
    }
    rig_end(rig)
    testing.expect(t, rig.ui.debug_overflow_count >= 1)
    testing.expect_value(t, rig.ui.debug_duplicate_id_count, 1)
}

@(test)
test_ui_asks_for_one_more_frame_after_a_move :: proc(t: ^testing.T) {
    rig := rig_make()
    defer rig_destroy(rig)
    prims: base.Prim_Buffer
    base.prim_init(&prims, 256)
    defer base.prim_shutdown(&prims)
    rig.ui.prims = &prims

    slider_frame :: proc(rig: ^Test_Rig, width_lp: f32) -> (needs_redraw: bool) {
        @(static) value: f32 = 1
        base.prim_reset(rig.ui.prims)
        k := rig_begin(rig)
        if col(k, { id = "panel", width = ui.size_lp(width_lp) }) do _ = slider(k, "value", &value, 0, 1)
        return rig_end(rig)
    }
    for _ in 0 ..< 4 do slider_frame(rig, 300)
    testing.expect(t, !slider_frame(rig, 300), "nothing moves: idle")
    testing.expect(t, slider_frame(rig, 200), "the track moved under its old hit rect")
    for prim in base.prim_slice(&prims) do testing.expect(t, prim.pos_px.x + prim.size_px.x <= 200, "the thumb is a frame late")
    testing.expect(t, !slider_frame(rig, 200))

    // This layout depends on its own result and never comes to rest.
    is_quiet: bool
    for _ in 0 ..< 4 {
        k  := rig_begin(rig)
        id := ui.id_from_string(k.ui, "swing")
        rect, _ := ui.prev_rect(k.ui, id)
        _ = ui.push_box(k.ui, { id = id, size = { ui.size_lp(100 if rect.width_px > 150 else 200), ui.size_lp(20) } })
        is_quiet = !rig_end(rig)
    }
    testing.expect(t, is_quiet, "a swinging layout must not redraw forever")
}

@(test)
test_ui_scroll_table_forgets_only_the_oldest :: proc(t: ^testing.T) {
    rig := rig_make({ scroll_capacity = 64 })
    defer rig_destroy(rig)
    KEPT  :: 64 - 64 / 4
    COUNT :: 1000
    list_id := base.Id(12345)
    for i in 1 ..= COUNT {
        k := rig_begin(rig)
        for id in ([2]base.Id{ list_id, base.Id(i) }) {
            ui.scroll_set_content(k.ui, id, { 0, 5000 })
            ui.scroll_set_y(k.ui, id, 77 if id == list_id else f32(i))
        }
        rig_end(rig)
    }
    offset_px, _, _, _ := ui.scroll_info(&rig.ui, list_id)
    testing.expect_value(t, offset_px.y, 77) // Used in every frame
    for i in 1 ..= COUNT {
        entry_px, _, _, found := ui.scroll_info(&rig.ui, base.Id(i))
        testing.expect_value(t, found, i > COUNT - (KEPT - 1))
        if found do testing.expect_value(t, entry_px.y, f32(i))
    }
}

@(test)
test_ui_pointer_goes_to_the_topmost_box :: proc(t: ^testing.T) {
    rig := rig_make()
    defer rig_destroy(rig)
    Clicks :: struct { below, above: int }
    frame :: proc(rig: ^Test_Rig, clicks: ^Clicks) {
        k := rig_begin(rig)
        if button(k, "Below", { width = ui.size_lp(200) }).clicked do clicks.below += 1
        if ui.overlay(k.ui, { 0, 0, 100, 24 }, { id = "panel" }) {
            if button(k, "Above", { width = ui.size_lp(60) }).clicked do clicks.above += 1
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
    Scene :: struct { number: f32, period: u32, ids: [2]base.Id }
    frame :: proc(rig: ^Test_Rig, scene: ^Scene) {
        k := rig_begin(rig)
        if col(k, { id = "fields", width = ui.size_lp(300) }) {
            _ = float_field(k, "number", &scene.number, 0, 1000)
            _ = int_field(k, "period", &scene.period, 10, 1_000_000)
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
    rect, _   := ui.prev_rect(&rig.ui, scene.ids[0])
    number_px := [2]f32{ rect.x_px + rect.width_px * 0.5, rect.y_px + rect.height_px * 0.5 }

    // Everything arrives in one slow frame: keys and letters keep their order, and Tab moves on in between.
    click(rig, &scene, number_px)
    rig_key(rig, .A, { ui.primary_modifier() })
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
    rig_key(rig, .A, { ui.primary_modifier() })
    rig_type(rig, "7")
    frame(rig, &scene)
    click(rig, &scene, { 700, 500 })
    testing.expect_value(t, scene.number, 7)
    click(rig, &scene, number_px)
    rig_key(rig, .A, { ui.primary_modifier() })
    rig_type(rig, "9")
    rig_key(rig, .Escape)
    for _ in 0 ..< 2 do frame(rig, &scene)
    testing.expect_value(t, scene.number, 7)
}

@(private = "file", rodata)
TEST_SUBMENU := [?]Menu_Item{ { id = 11, label = "Alpha" }, { id = 12, label = "Beta" }, { id = 13, label = "Gamma" } }

// Right click on a box of 300 x 400
@(private = "file")
rig_menu_frame :: proc(rig: ^Test_Rig) -> (picked: u32) {
    k      := rig_begin(rig)
    box_id := ui.id_from_string(k.ui, "target")
    items  := [?]Menu_Item{
        { id = 1, label = "Open" },
        {},
        { id = 2, label = "Off", flags = { .Disabled } },
        { label = "More", children = TEST_SUBMENU[:] },
        { id = 3, label = "Move" },
        { id = 4, label = "Quit" },
    }
    _ = ui.push_box(k.ui, { id = box_id, size = { ui.size_lp(300), ui.size_lp(400) } })
    picked = context_menu(k, box_id, items[:])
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
test_inspector_edits_every_number_type :: proc(t: ^testing.T) {
    Numbers :: struct {
        a: i8, b: i16, c: i32, d: i64, e: u8, f: u16, g: u32, h: u64, i: f32, j: f64,
    }
    frame :: proc(rig: ^Test_Rig, numbers: ^Numbers) {
        k := rig_begin(rig)
        if col(k, { id = "col", width = ui.size_lp(300) }) do _ = inspect_struct(k, numbers)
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
    Scene :: struct { view: ui.Canvas_View, sig: ui.Signal }
    frame :: proc(rig: ^Test_Rig, scene: ^Scene) {
        ctx := rig_begin(rig).ui
        id := ui.id_from_string(ctx, "canvas")
        scene.sig = ui.canvas_input(ctx, id, &scene.view, { lp_per_unit_min = 0.1, lp_per_unit_max = 8 })
        _ = ui.push_box(ctx, { id = id, flags = ui.CANVAS_FLAGS, size = { ui.size_lp(600), ui.size_lp(400) } })
        rig_end(rig)
    }
    holds :: proc(scene: Scene, world: [2]f64, pos_px: [2]f32) -> bool {
        off := ui.canvas_world_from_px(ui.canvas_transform_make(scene.view, scene.sig.prev_rect, 1), pos_px) - world
        return abs(off.x) < 1e-6 && abs(off.y) < 1e-6
    }
    rig := rig_make()
    defer rig_destroy(rig)
    scene: Scene
    from, to := [2]f32{ 300, 250 }, [2]f32{ 410, 180 }
    rig_move(rig, from)
    for _ in 0 ..< 2 do frame(rig, &scene)
    held := ui.canvas_world_from_px(ui.canvas_transform_make(scene.view, scene.sig.prev_rect, 1), from)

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

// The switch shows only under the mouse, and the rows swap while it is held down.
@(test)
test_table_switch_stays_with_its_row :: proc(t: ^testing.T) {
    rig := rig_make()
    defer rig_destroy(rig)
    state: Table_State
    table_init(&state, { { title = "On", width_lp = 100 } })
    is_on: [3]bool
    order := [3]int{ 0, 1, 2 }
    row_px := [2]f32{ 18, TABLE_DEFAULT_HEADER_HEIGHT_LP + TABLE_DEFAULT_ROW_HEIGHT_LP * 1.5 }
    for frame in 0 ..< 8 {
        switch frame {
        case 1: rig_move(rig, row_px)
        case 3: rig_button(rig, row_px, true)
        case 6:
            rig_button(rig, row_px, false)
            order = { 1, 0, 2 }
        }
        k := rig_begin(rig)
        if table(k, "table", &state, len(order)) {
            for item, row_idx in order {
                if table_row(k, &state, row_idx, false, u64(item + 1)) {
                    if !state.row_hovered do continue
                    if table_cell_box(k, &state, 0) do toggle(k, "##on", &is_on[item])
                }
            }
        }
        rig_end(rig)
    }
    testing.expect_value(t, is_on, [3]bool{ false, true, false })
}

@(test)
test_list_goes_to_a_new_row_and_finds_it_by_right_click :: proc(t: ^testing.T) {
    rig := rig_make()
    defer rig_destroy(rig)
    state: Table_State
    table_init(&state, { { title = "Name", width_lp = 100 } })
    items := [?]Menu_Item{ { id = 1, label = "Open" } }
    frame :: proc(rig: ^Test_Rig, state: ^Table_State, items: []Menu_Item, row_count: int, shows := ui.INDEX_NONE) -> (pressed_row: int) {
        k := rig_begin(rig)
        if shows != ui.INDEX_NONE do _ = list_show_row(k.ui, state.body_id, shows, row_count, state.active_row_h_lp)
        if table(k, "table", state, row_count) {
            for row_idx in state.range.first_row ..< state.range.last_row {
                if table_row(k, state, row_idx, false) do table_cell_f(k, state, 0, "row %d", row_idx)
            }
        }
        _, pressed_row = list_menu(k, state.body_id, state.active_row_h_lp, ui.INDEX_NONE, row_count, items)
        rig_end(rig)
        return pressed_row
    }

    for _ in 0 ..< 2 do _ = frame(rig, &state, items[:], 3)
    rig_button(rig, { 50, 400 }, true, .Right) // Below the last row
    testing.expect_value(t, frame(rig, &state, items[:], 3), ui.INDEX_NONE)
    testing.expect(t, rig.ui.menu.id == base.ID_NIL)

    _ = frame(rig, &state, items[:], 100, shows = 80)
    row_px := rig_menu_row(rig, "row 80")
    testing.expect(t, row_px.y > 0 && row_px.y < f32(TEST_H_PX))
    rig_button(rig, row_px, true, .Right)
    testing.expect_value(t, frame(rig, &state, items[:], 100), 80)
    testing.expect(t, rig.ui.menu.id == state.body_id)
}

@(test)
test_tree_filter_keeps_the_parents :: proc(t: ^testing.T) {
    rows := [?]Tree_Row{
        { id = 1, label = "World",  depth = 0, flags = { .HasChildren } },
        { id = 2, label = "House",  depth = 1, flags = { .HasChildren } },
        { id = 3, label = "Door",   depth = 2 },
        { id = 4, label = "Garden", depth = 1, flags = { .HasChildren } },
        { id = 5, label = "Tree",   depth = 2 },
        { id = 6, label = "Door",   depth = 1 },
        { id = 7, label = "Sky",    depth = 0 },
    }
    found, match_count := tree_filter(rows[:], "door")
    testing.expect_value(t, match_count, 2)
    testing.expect_value(t, len(found), 4)
    for label, idx in ([4]string{ "World", "House", "Door", "Door" }) do testing.expect_value(t, found[idx].label, label)
    testing.expect_value(t, tree_match(found, "door", 2), 3) // House is only a parent
    testing.expect_value(t, tree_match(found, "door", 6), 6)
}

@(test)
test_search_keeps_every_key :: proc(t: ^testing.T) {
    rig := rig_make()
    defer rig_destroy(rig)
    search: Search
    list_id: base.Id
    frame :: proc(rig: ^Test_Rig, search: ^Search, list_id: ^base.Id) -> (result: Search_Result) {
        k       := rig_begin(rig)
        list_id^ = ui.id_from_string(k.ui, "list")
        _        = ui.focusable(k.ui, list_id^)
        result   = search_bar(k, "search", search, list_id^, 1)
        _        = ui.push_box(k.ui, { id = list_id^, size = { ui.size_lp(300), ui.size_lp(300) } })
        rig_end(rig)
        return result
    }

    // All in one frame, as after a slow one
    _ = frame(rig, &search, &list_id)
    rig_key(rig, .F, { ui.primary_modifier() })
    rig_type(rig, "door")
    rig_key(rig, .Enter)
    result := frame(rig, &search, &list_id)
    testing.expect_value(t, base.text_buf_str(&search.text), "door")
    testing.expect(t, result.changed && result.entered)
    testing.expect_value(t, rig.ui.focus_id, list_id)

    // Again: the old text is replaced. A click elsewhere is not Enter.
    rig_key(rig, .F, { ui.primary_modifier() })
    _ = frame(rig, &search, &list_id)
    rig_type(rig, "sky")
    _ = frame(rig, &search, &list_id)
    testing.expect_value(t, base.text_buf_str(&search.text), "sky")
    rig_button(rig, { 700, 500 }, true)
    testing.expect(t, !frame(rig, &search, &list_id).entered)

    rig_key(rig, .F, { ui.primary_modifier() })
    _ = frame(rig, &search, &list_id)
    rig_key(rig, .Escape)
    result = frame(rig, &search, &list_id)
    testing.expect(t, result.closed && result.changed && !search.is_open)
    testing.expect_value(t, rig.ui.focus_id, list_id)
}

@(test)
test_text_marks_do_not_overlap :: proc(t: ^testing.T) {
    ranges, count, matched := text_mark_ranges("Axis_0042", "42 0 004 axis")
    testing.expect(t, matched)
    testing.expect_value(t, count, 3)
    testing.expect_value(t, ranges[0], [2]int{ 0, 4 })
    testing.expect_value(t, ranges[1], [2]int{ 5, 8 }) // 004, with the 0 inside it
    testing.expect_value(t, ranges[2], [2]int{ 8, 9 }) // What is left of 42
}

@(test)
test_ui_layer_group_nested_passes_and_zero_opacity_culling :: proc(t: ^testing.T) {
    rig := rig_make()
    defer rig_destroy(rig)

    prims: base.Prim_Buffer
    base.prim_init(&prims, 64)
    defer base.prim_shutdown(&prims)
    rig.ui.prims = &prims

    k := rig_begin(rig)
    ctx := k.ui
    if ui.layer_group(ctx, 0.5, base.radii_all(8), .Col, { id = "outer", width = ui.size_lp(200), height = ui.size_lp(120), style = { fill_color = k.theme.isle } }) {
        if ui.layer_group(ctx, 0.25, {}, .Col, { id = "inner", width = ui.size_lp(80), height = ui.size_lp(40), style = { fill_color = k.theme.lime } }) {
            if ui.box(ctx, .Col, { id = "nested_leaf", width = ui.size_lp(40), height = ui.size_lp(20), style = { fill_color = k.theme.over } }) {}
        }
    }
    if ui.layer_group(ctx, 0.0, {}, .Col, { id = "hidden", width = ui.size_lp(100), height = ui.size_lp(40), style = { fill_color = k.theme.over } }) {
        if ui.box(ctx, .Col, { id = "culled_leaf", width = ui.size_lp(40), height = ui.size_lp(20), style = { fill_color = k.theme.over } }) {}
    }
    _ = rig_end(rig)

    passes := base.prim_layer_passes(&prims)
    testing.expect_value(t, len(passes), 2)
    // Pass 0 is outer (parent -1), Pass 1 is inner (parent 0). Hidden 0% group creates no pass.
    testing.expect_value(t, passes[0].parent_pass, i16(-1))
    testing.expect_value(t, passes[1].parent_pass, i16(0))
    testing.expect(t, abs(passes[0].opacity - 0.5) < 0.01 && passes[0].radii_px == base.radii_all(8))
    testing.expect(t, abs(passes[1].opacity - 0.25) < 0.01)
    // Root has 1 composite placeholder for outer; outer has its rect + 1 composite placeholder for inner.
    testing.expect_value(t, len(base.prim_root_slice(&prims)), 1)
    testing.expect_value(t, passes[0].prim_count, u32(2))
    testing.expect_value(t, passes[1].prim_count, u32(2)) // Inner background + nested_leaf
}

@(test)
test_ui_animate_and_spring_converge_and_settle_idle :: proc(t: ^testing.T) {
    rig := rig_make()
    defer rig_destroy(rig)

    exp_id    := base.Id(0x1111_0001)
    spring_id := base.Id(0x1111_0002)
    ui.animate_reset(&rig.ui, exp_id, 0.0)
    ui.animate_reset(&rig.ui, spring_id, 0.0)

    val_exp, val_spr: f32
    settled_idle := false
    for step_idx in 0 ..< 120 {
        _ = rig_begin(rig)
        val_exp = ui.animate_f32(&rig.ui, exp_id, 1.0, 0.03)
        val_spr = ui.spring_f32(&rig.ui, spring_id, 1.0, 320.0, 34.0)
        needs_redraw := rig_end(rig)
        if step_idx > 5 && !needs_redraw {
            settled_idle = true
            break
        }
    }
    testing.expect(t, settled_idle, "animations must snap and stop requesting redraws")
    testing.expect_value(t, val_exp, f32(1.0))
    testing.expect_value(t, val_spr, f32(1.0))
}

@(test)
test_ui_smooth_wheel_and_touch_kinetic_scroll :: proc(t: ^testing.T) {
    rig := rig_make()
    defer rig_destroy(rig)

    list_id := base.Id(0x2222_0001)
    run_frame :: proc(rig: ^Test_Rig, list_id: base.Id) -> bool {
        k := rig_begin(rig)
        if ui.scroll_col(k.ui, { id_override = list_id, width = ui.size_lp(300), height = ui.size_lp(200) }) {
            ui.scroll_set_content(k.ui, list_id, { 300, 2000 })
            if ui.box(k.ui, .Col, { id = "tall", width = ui.size_lp(300), height = ui.size_lp(2000) }) {}
        }
        return rig_end(rig)
    }

    _ = run_frame(rig, list_id) // Establish layout rects
    rig_move(rig, { 100, 100 })
    rig_wheel(rig, { 100, 100 }, -2) // Scroll down 2 notches = 72 lp

    _ = run_frame(rig, list_id)
    off1, _, _, _ := ui.scroll_info(&rig.ui, list_id)
    testing.expect(t, off1.y > 0 && off1.y < 72.0, "wheel scroll should ease smoothly rather than jumping instantly")

    for _ in 0 ..< 40 {
        _ = run_frame(rig, list_id)
    }
    off_end, _, _, _ := ui.scroll_info(&rig.ui, list_id)
    testing.expect(t, abs(off_end.y - 72.0) < 0.5, "smooth wheel scroll should converge to target")

    // Touch drag upward on a clickable row: crosses slop, scrolls without clicking the row, then coasts on release.
    row_id := base.Id(0x2222_0002)
    run_row_frame :: proc(rig: ^Test_Rig, list_id, row_id: base.Id) -> (clicked: bool) {
        k := rig_begin(rig)
        if ui.scroll_col(k.ui, { id_override = list_id, width = ui.size_lp(300), height = ui.size_lp(200) }) {
            ui.scroll_set_content(k.ui, list_id, { 300, 2000 })
            sig := ui.interact(k.ui, row_id, { .Clickable })
            clicked = sig.clicked
            if ui.box(k.ui, .Col, { id_override = row_id, width = ui.size_lp(300), height = ui.size_lp(2000), flags = { .Clickable } }) {}
        }
        _ = rig_end(rig)
        return clicked
    }
    _ = run_row_frame(rig, list_id, row_id)

    base.event_push(&rig.events, { kind = .Mouse_Button, window = TEST_WINDOW, pointer_kind = .Touch, pointer_id = 7, mouse_button = .Left, is_down = true, pos_px = { 100, 150 } })
    _ = run_row_frame(rig, list_id, row_id)
    // First move crosses 6 lp slop; second move scrolls further and builds kinetic velocity.
    base.event_push(&rig.events, { kind = .Mouse_Move, window = TEST_WINDOW, pointer_kind = .Touch, pointer_id = 7, pos_px = { 100, 130 } })
    _ = run_row_frame(rig, list_id, row_id)
    base.event_push(&rig.events, { kind = .Mouse_Move, window = TEST_WINDOW, pointer_kind = .Touch, pointer_id = 7, pos_px = { 100, 70 } })
    _ = run_row_frame(rig, list_id, row_id)
    off_drag, _, _, _ := ui.scroll_info(&rig.ui, list_id)
    testing.expect(t, off_drag.y > off_end.y + 50.0, "touch drag should move scroll offset 1:1")

    base.event_push(&rig.events, { kind = .Mouse_Button, window = TEST_WINDOW, pointer_kind = .Touch, pointer_id = 7, mouse_button = .Left, is_down = false, pos_px = { 100, 70 } })
    drag_clicked := run_row_frame(rig, list_id, row_id)
    testing.expect(t, !drag_clicked, "scrolling with touch must not also click the row underneath")
    _ = run_row_frame(rig, list_id, row_id)
    off_coast, _, _, _ := ui.scroll_info(&rig.ui, list_id)
    testing.expect(t, off_coast.y > off_drag.y + 1.0, "touch release should coast with kinetic inertia")

    // Clean touch tap (< 6 lp movement) still clicks the row normally.
    ui.scroll_set_y(&rig.ui, list_id, 0)
    _ = run_row_frame(rig, list_id, row_id)
    base.event_push(&rig.events, { kind = .Mouse_Button, window = TEST_WINDOW, pointer_kind = .Touch, pointer_id = 8, mouse_button = .Left, is_down = true, pos_px = { 100, 100 } })
    _ = run_row_frame(rig, list_id, row_id)
    base.event_push(&rig.events, { kind = .Mouse_Button, window = TEST_WINDOW, pointer_kind = .Touch, pointer_id = 8, mouse_button = .Left, is_down = false, pos_px = { 100, 102 } })
    tap_clicked := run_row_frame(rig, list_id, row_id)
    testing.expect(t, tap_clicked, "clean touch tap should still click the row")
}

@(test)
test_canvas_pinch_zooms_anchored_at_pointer :: proc(t: ^testing.T) {
    rig := rig_make()
    defer rig_destroy(rig)

    view := ui.Canvas_View{ origin_world = { 0, 0 }, lp_per_unit = { 1.0, 1.0 } }
    canvas_id := base.Id(0x3333_0001)

    step_canvas :: proc(rig: ^Test_Rig, canvas_id: base.Id, view: ^ui.Canvas_View) {
        k := rig_begin(rig)
        _ = ui.canvas_input(k.ui, canvas_id, view, { lp_per_unit_min = 0.1, lp_per_unit_max = 10.0 })
        _ = ui.push_box(k.ui, { id = canvas_id, flags = { .Clickable, .Draggable, .Takes_Wheel }, size = { ui.size_lp(600), ui.size_lp(400) } })
        _ = rig_end(rig)
    }

    step_canvas(rig, canvas_id, &view)
    anchor_px := [2]f32{ 300, 200 }
    rig_move(rig, anchor_px)
    step_canvas(rig, canvas_id, &view)

    before_world := ui.canvas_world_from_px(ui.canvas_transform_make(view, { 0, 0, 600, 400 }, 1.0), anchor_px)
    base.event_push(&rig.events, { kind = .Pinch, window = TEST_WINDOW, pointer_kind = .Touch, pos_px = anchor_px, pinch_scale = 1.5 })
    step_canvas(rig, canvas_id, &view)

    testing.expect(t, abs(view.lp_per_unit.x - 1.5) < 0.01 && abs(view.lp_per_unit.y - 1.5) < 0.01)
    after_px := ui.canvas_px_from_world(ui.canvas_transform_make(view, { 0, 0, 600, 400 }, 1.0), before_world)
    testing.expect(t, abs(after_px.x - anchor_px.x) < 0.5 && abs(after_px.y - anchor_px.y) < 0.5)
}

@(test)
test_code_editor_typing_becomes_undo_steps :: proc(t: ^testing.T) {
    state: Code_Editor_State
    code_editor_init(&state, "")
    defer code_editor_shutdown(&state)

    // Fast typing is one step. A space or a pause starts the next one.
    Typed :: struct { text: string, now_ms: f64 }
    for typed, byte_idx in ([?]Typed{ { "h", 100 }, { "i", 140 }, { " ", 180 }, { "y", 1200 }, { "o", 1250 } }) {
        code_apply_edit(&state, byte_idx, byte_idx, typed.text, coalesce = true, now_ms = typed.now_ms)
    }
    for expected in ([?]string{ "hi ", "hi", "" }) {
        testing.expect(t, code_undo_step(&state, false))
        testing.expect_value(t, base.text_buffer_view_range(&state.buf, 0, base.text_buffer_len(&state.buf)), expected)
    }
    testing.expect(t, code_undo_step(&state, true))
    testing.expect_value(t, base.text_buffer_view_range(&state.buf, 0, base.text_buffer_len(&state.buf)), "hi")
}

@(test)
test_code_editor_undo_stops_at_overwritten_text :: proc(t: ^testing.T) {
    state: Code_Editor_State
    code_editor_init(&state, "ABCDEFGHIJ")
    defer code_editor_shutdown(&state)
    delete(state.undo_slab, state.allocator)
    state.undo_slab = make([]u8, 24, state.allocator)

    code_apply_edit(&state, 0, 10, "")
    code_apply_edit(&state, 0, 0, "0123456789")
    code_apply_edit(&state, 10, 10, "XXXXXXXXXXXX") // Wraps around, over the first edit's text

    for expected in ([?]string{ "0123456789", "" }) {
        testing.expect(t, code_undo_step(&state, false))
        testing.expect_value(t, base.text_buffer_view_range(&state.buf, 0, base.text_buffer_len(&state.buf)), expected)
    }
    head := state.undo.head
    testing.expect(t, !code_undo_step(&state, false))
    testing.expect(t, state.undo.head == head && base.text_buffer_len(&state.buf) == 0)
}

@(test)
test_kit_list_range :: proc(testing_ctx: ^testing.T) {
    empty_range := list_range_compute(0, 400, 0, 24)
    testing.expect_value(testing_ctx, empty_range.first_row, 0)
    testing.expect_value(testing_ctx, empty_range.last_row, 0)

    // 120,000 px / 24 px = row 5000
    mid_range := list_range_compute(120_000, 240, 10_000, 24, overscan_rows = 2)
    testing.expect_value(testing_ctx, mid_range.first_row, 4998)
    testing.expect_value(testing_ctx, mid_range.last_row, 5013)
    testing.expect_value(testing_ctx, mid_range.top_spacer_lp, f32(4998 * 24))
    testing.expect_value(testing_ctx, mid_range.bot_spacer_lp, f32((10_000 - 5013) * 24))
}

// WCAG AA for every enabled control.
@(test)
test_theme_control_text_contrast :: proc(testing_ctx: ^testing.T) {
    themes := [2]Theme{ theme_make_dark(), theme_make_light() }
    for &theme in themes {
        for states, role in theme.controls {
            for surface, state in states {
                if state == .Disabled do continue
                fills := [3]base.Color{ surface.fill, surface.fill_mid, surface.fill_end }
                for fill in fills {
                    behind := fill if base.color_alpha(fill) > 0 else (theme.menu if role == .Item else theme.isle)
                    ratio  := base.color_contrast(surface.text, behind)
                    testing.expectf(testing_ctx, ratio >= THEME_TEXT_CONTRAST_MIN, "%v / %v: text contrast is only %.2f", role, state, ratio)
                }
            }
        }
    }
}
