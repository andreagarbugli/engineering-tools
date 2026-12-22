package framework

import "core:math"
import "core:unicode"
import "core:unicode/utf8"

// =================================================================================================
// Popups: where they go and what closes them
// =================================================================================================

UI_POPUP_MARGIN_LP :: f32(6) // To the edge of the window
UI_POPUP_GAP_LP    :: f32(4) // To the anchor
UI_MENU_DEPTH_MAX  :: 4

UI_Popup_Side :: enum u8 {
    Below, // Above, when there is more room
    Right, // Left, when it does not fit
}

// Next to the anchor, flipped to the other side when it does not fit, then moved to stay in the window.
@(require_results)
ui_popup_rect :: proc(ui: ^UI_State, anchor: UI_Rect, wanted_px: [2]f32, side: UI_Popup_Side = .Below, align: UI_Align = .Start) -> UI_Rect {
    margin_px := UI_POPUP_MARGIN_LP * ui.dpi_scale
    is_point  := anchor.width_px == 0 && anchor.height_px == 0
    gap_px    := UI_POPUP_GAP_LP * ui.dpi_scale if side == .Below && !is_point else 0
    main      := 1 if side == .Below else 0
    cross     := 1 - main
    first_px  := [2]f32{ anchor.x_px, anchor.y_px }
    last_px   := first_px + { anchor.width_px, anchor.height_px }
    window_px := ui.viewport_size_px
    if anchor.x_px >= window_px.x do window_px.x = ui.boxes[UI_BOX_ROOT].clip_px.z // In DevTools, beside the app
    room_px   := window_px - margin_px * 2
    size_px   := [2]f32{ min(wanted_px.x, room_px.x), min(wanted_px.y, room_px.y) }

    after_px  := window_px[main] - margin_px - gap_px - last_px[main]
    before_px := first_px[main] - margin_px - gap_px
    is_after  := size_px[main] <= after_px || (size_px[main] > before_px && after_px >= before_px)
    if side == .Below && !is_point do size_px.y = min(size_px.y, max(after_px, before_px)) // Never over the anchor: it scrolls

    pos_px: [2]f32
    pos_px[main]  = last_px[main] + gap_px if is_after else first_px[main] - gap_px - size_px[main]
    pos_px[cross] = last_px[cross] - size_px[cross] if align == .End else first_px[cross]
    for axis in 0 ..< 2 {
        pos_px[axis] = math.round(clamp(pos_px[axis], margin_px, max(window_px[axis] - margin_px - size_px[axis], margin_px)))
    }
    return { pos_px.x, pos_px.y, size_px.x, size_px.y }
}

// Escape, or a press outside. Call it after the content, which may want the Escape itself.
@(require_results)
ui_popup_closes :: proc(ui: ^UI_State, rect: UI_Rect) -> bool {
    return input_consume_key_press(ui.events, .Escape) || ui_pressed_outside(ui, rect)
}

@(private, require_results)
ui_pressed_outside :: proc(ui: ^UI_State, rects: ..UI_Rect) -> bool {
    mask  := u32(OS_EVENT_CAPACITY - 1)
    layer := ui_layer(ui) + 1
    next_event: for event_idx := ui.events.head; event_idx != ui.events.tail; event_idx += 1 {
        event := &ui.events.items[event_idx & mask]
        if event.consumed || event.kind != .Mouse_Button || !event.is_down || event.window != ui.window do continue
        if event.ui_layer > layer do continue // DevTools, not our business
        for rect in rects {
            if ui_rect_contains(rect, event.pos_px) do continue next_event
        }
        event.consumed = event.mouse_button != .Right // That one may open the next menu
        return true
    }
    return false
}

// A right press on the box, or the menu key while it has the focus. `anchor` without a size = a point.
@(require_results)
ui_context_click :: proc(ui: ^UI_State, id: UI_Id) -> (anchor: UI_Rect, by_mouse: bool, ok: bool) {
    hit_rect, has_rect := ui_last_hit_rect(ui, id)
    if !has_rect || ui_layer(ui) < ui.context_layer_min do return {}, false, false
    if ui.active_id != UI_ID_NIL do return {}, false, false // In the middle of a drag

    mask := u32(OS_EVENT_CAPACITY - 1)
    next_event: for event_idx := ui.events.head; event_idx != ui.events.tail; event_idx += 1 {
        event := &ui.events.items[event_idx & mask]
        if event.consumed || event.kind != .Mouse_Button || !event.is_down || event.mouse_button != .Right do continue
        if event.window != ui.window || !ui_rect_contains(hit_rect, event.pos_px) do continue
        for overlay in ui.prev_overlays[:ui.prev_overlay_count] {
            if overlay.layer > ui_layer(ui) && ui_rect_contains(overlay.rect, event.pos_px) do continue next_event
        }
        event.consumed = true
        return { x_px = event.pos_px.x, y_px = event.pos_px.y }, true, true
    }

    if ui.focus_id != id || ui.menu.id != UI_ID_NIL || !ui_keyboard_allowed(ui) do return {}, false, false
    if !input_consume_key_press(ui.events, .Menu) && !input_consume_key_press(ui.events, .F10, { .Shift }) do return {}, false, false
    rect, _ := ui_last_rect(ui, id)
    return rect, false, true
}

// The open menu: only which rows are open. The items come in every frame.
UI_Menu_State :: struct {
    id:          UI_Id,                  // Of the box that owns it. 0 = closed
    anchor:      UI_Rect,
    align:       UI_Align,
    layer:       u8,                     // Of the owner
    level_count: int,                    // 1 + open submenus
    cursor:      [UI_MENU_DEPTH_MAX]int, // Highlighted row of each level, or INDEX_NONE
    by_mouse:    bool,                   // The cursor follows the mouse, else the keys
    picks_first: bool,                   // Opened by a key: start on the first row
    stepped:     bool,                   // Its owner was submitted this frame
    bar_step:    int,                    // Left or Right with nowhere to go: next title of the menu bar
    aim_px:      [2]f32,                 // Where the mouse left the row with the open submenu
    wait_s:      f32,
}

// =================================================================================================
// Menus: context menu, submenus, menu bar
// One menu is open at a time. UI_State remembers which one and its open levels; the items are passed every frame,
// so checks and greyed-out items are never out of date.
// =================================================================================================

MENU_PAD_LP       :: f32(5)
MENU_ROW_PAD_LP   :: f32(8)
MENU_GAP_LP       :: f32(8)
MENU_LEAD_LP      :: f32(16) // Check mark or icon
MENU_ARROW_LP     :: f32(12)
MENU_LINE_H_LP    :: f32(9)
MENU_MIN_W_LP     :: f32(150)
MENU_BAR_CAPACITY :: 16
MENU_SUB_OPEN_S   :: f32(0.12) // Mouse at rest on a row with a submenu
MENU_SUB_KEEP_S   :: f32(0.30) // Mouse at rest on the way to the submenu

Kit_Menu_Item_Flag :: enum u8 {
    Disabled,
    Checked,
    Danger,
}
Kit_Menu_Item_Flags :: bit_set[Kit_Menu_Item_Flag; u8]

Kit_Menu_Item :: struct {
    id:       u32,             // Returned when picked. Not needed with `children`
    label:    string,          // "" = line between groups
    shortcut: string,          // Only shown: the app handles the key
    icon:     UI_Icon,
    flags:    Kit_Menu_Item_Flags,
    children: []Kit_Menu_Item, // Submenu
}

Kit_Menu :: struct {
    title: string,
    items: []Kit_Menu_Item,
}

// `menu_id` = the box that opens it: it keeps the focus, and the menu closes when the box is gone.
kit_menu_open :: proc(ui: ^UI_State, menu_id: UI_Id, anchor: UI_Rect, by_mouse := true, align: UI_Align = .Start, cursor := INDEX_NONE) {
    assert(menu_id != UI_ID_NIL)
    ui.menu = UI_Menu_State{
        id          = menu_id,
        anchor      = anchor,
        align       = align,
        layer       = ui_layer(ui),
        level_count = 1,
        by_mouse    = by_mouse,
        picks_first = !by_mouse && cursor == INDEX_NONE,
        stepped     = true,
    }
    ui.menu.cursor    = INDEX_NONE
    ui.menu.cursor[0] = cursor
    ui.needs_redraw   = true
}

// Right click, or the menu key on the focused box. For nested boxes, call the inner one first.
@(require_results)
kit_context_menu :: proc(kit: UI_Kit, target_id: UI_Id, items: []Kit_Menu_Item) -> (picked: u32) {
    if anchor, by_mouse, ok := ui_context_click(kit.ui, target_id); ok {
        kit_menu_open(kit.ui, target_id, anchor, by_mouse)
    }
    return kit_menu(kit, target_id, items)
}

@(private = "file")
Menu_Level :: struct {
    items:    []Kit_Menu_Item,
    rect:     UI_Rect,
    box_id:   UI_Id,
    has_lead: bool, // A row has a check mark or an icon: all labels leave room for it
}

@(private = "file", require_results)
menu_can_pick :: proc(item: ^Kit_Menu_Item) -> bool {
    return len(item.label) > 0 && .Disabled not_in item.flags
}

// The next row that can be picked, around the ends. INDEX_NONE if there is none.
@(private = "file", require_results)
menu_next_row :: proc(items: []Kit_Menu_Item, from, step: int) -> int {
    count := len(items)
    start := from if from != INDEX_NONE else (count - 1 if step > 0 else 0)
    for i in 1 ..= count {
        row := ((start + i * step) % count + count) % count
        if menu_can_pick(&items[row]) do return row
    }
    return INDEX_NONE
}

@(private = "file", require_results)
menu_row_h_lp :: proc(theme: ^UI_Theme, item: ^Kit_Menu_Item) -> f32 {
    return theme.control_h_px[.Sm] if len(item.label) > 0 else MENU_LINE_H_LP
}

@(private = "file")
menu_measure :: proc(kit: UI_Kit, level: ^Menu_Level) -> (size_px: [2]f32) {
    theme, scale := kit.theme, kit.ui.dpi_scale
    label_px, shortcut_px: f32
    has_children: bool
    for &item in level.items {
        size_px.y += math.round(menu_row_h_lp(theme, &item) * scale)
        if len(item.label) == 0 do continue
        label_px        = max(label_px, ui_measure_text(kit.ui, theme.text_px[.Control] * scale, item.label, .Sans_400).x)
        has_children  ||= len(item.children) > 0
        level.has_lead ||= item.icon != {} || .Checked in item.flags
        if len(item.shortcut) > 0 {
            shortcut_px = max(shortcut_px, ui_measure_text(kit.ui, theme.text_px[.Caption] * scale, item.shortcut, .Mono_400).x)
        }
    }
    width_lp := (MENU_PAD_LP + MENU_ROW_PAD_LP) * 2
    if level.has_lead  do width_lp += MENU_LEAD_LP + MENU_GAP_LP
    if shortcut_px > 0 do width_lp += MENU_GAP_LP * 3
    if has_children    do width_lp += MENU_ARROW_LP + MENU_GAP_LP
    size_px.x  = math.ceil(max(label_px + shortcut_px + width_lp * scale, MENU_MIN_W_LP * scale))
    size_px.y += MENU_PAD_LP * scale * 2
    return size_px
}

// On the way from the row to its submenu the mouse crosses other rows. Those do not count while it stays between
// `from_px`, where it left the row, and the near edge of the submenu.
@(private = "file", require_results)
menu_is_heading_to :: proc(sub: UI_Rect, from_px, mouse_px: [2]f32) -> bool {
    near_x := sub.x_px if sub.x_px >= from_px.x else sub.x_px + sub.width_px
    span   := near_x - from_px.x
    if abs(span) < 1 do return false
    t := (mouse_px.x - from_px.x) / span
    if t <= 0 || t > 1 do return false
    top_y    := from_px.y + (sub.y_px - from_px.y) * t
    bottom_y := from_px.y + (sub.y_px + sub.height_px - from_px.y) * t
    return mouse_px.y >= top_y && mouse_px.y <= bottom_y
}

// Draws the menu if it is the open one. Returns the id of the picked item, 0 = none.
@(require_results)
kit_menu :: proc(kit: UI_Kit, menu_id: UI_Id, items: []Kit_Menu_Item, min_w_px: f32 = 0, max_h_px: f32 = 0) -> (picked: u32) {
    ui   := kit.ui
    menu := &ui.menu
    if menu.id != menu_id || len(items) == 0 do return 0

    theme, scale := kit.theme, ui.dpi_scale
    menu.stepped  = true
    menu.bar_step = 0
    if menu.picks_first {
        menu.cursor[0]   = menu_next_row(items, INDEX_NONE, +1)
        menu.picks_first = false
    }
    closes         := ui.input.focus_lost
    modal_below    := ui.cur_modal_layer
    overlays_below := ui.cur_overlay_count

    // The open levels, from the items of this frame
    levels: [UI_MENU_DEPTH_MAX]Menu_Level
    levels[0].items = items
    for depth in 1 ..< menu.level_count {
        above := levels[depth - 1].items
        row   := menu.cursor[depth - 1]
        if row < 0 || row >= len(above) || len(above[row].children) == 0 || !menu_can_pick(&above[row]) {
            menu.level_count = depth
            break
        }
        levels[depth].items = above[row].children
    }

    // Keys go to the deepest level, in the order they were pressed
    mask := u32(OS_EVENT_CAPACITY - 1)
    for event_idx := ui.events.head; event_idx != ui.events.tail && !closes && picked == 0; event_idx += 1 {
        event := &ui.events.items[event_idx & mask]
        if event.consumed || event.window != ui.window do continue

        depth  := menu.level_count - 1
        rows   := levels[depth].items
        cursor := &menu.cursor[depth]
        item: ^Kit_Menu_Item
        if cursor^ >= 0 && cursor^ < len(rows) && menu_can_pick(&rows[cursor^]) do item = &rows[cursor^]
        enters := false

        if event.kind == .Text_Char {
            for step in 1 ..= len(rows) {
                row      := (cursor^ + step) % len(rows)
                first, _ := utf8.decode_rune_in_string(rows[row].label)
                if menu_can_pick(&rows[row]) && unicode.to_lower(first) == unicode.to_lower(event.codepoint) {
                    cursor^ = row
                    break
                }
            }
        } else if event.kind == .Key && event.is_down && event.modifiers == {} {
            #partial switch event.key {
            case .Down:          cursor^ = menu_next_row(rows, cursor^, +1)
            case .Up:            cursor^ = menu_next_row(rows, cursor^, -1)
            case .Home:          cursor^ = menu_next_row(rows, INDEX_NONE, +1)
            case .End:           cursor^ = menu_next_row(rows, INDEX_NONE, -1)
            case .Enter, .Space: if item != nil { enters = len(item.children) > 0; picked = item.id if !enters else 0 }
            case .Right:         if item != nil && len(item.children) > 0 { enters = true } else { menu.bar_step = +1 }
            case .Left:          if depth > 0 { menu.level_count -= 1 } else { menu.bar_step = -1 }
            case .Escape:        if depth > 0 { menu.level_count -= 1 } else { closes = true }
            case:                continue
            }
        } else {
            continue
        }

        if enters && depth + 1 < UI_MENU_DEPTH_MAX {
            levels[depth + 1].items = item.children
            menu.cursor[depth + 1]  = menu_next_row(item.children, INDEX_NONE, +1)
            menu.level_count       += 1
        }
        event.consumed  = true
        menu.by_mouse   = false
        ui.needs_redraw = true
    }

    if picked != 0 do _, _ = input_consume_text_char(ui.events, ui.window) // Space also comes as a character: not for the text field

    // Place and draw
    mouse_px := ui.input.mouse_pos_px
    moved    := mouse_px != ui.input.prev_mouse_pos_px
    if moved || ui.input.wheel_delta != {} do menu.by_mouse = true
    over_depth, over_row := INDEX_NONE, INDEX_NONE
    is_over_menu, was_over_menu: bool
    anchor := menu.anchor
    rects: [UI_MENU_DEPTH_MAX]UI_Rect
    for depth in 0 ..< menu.level_count {
        level   := &levels[depth]
        size_px := menu_measure(kit, level)
        if depth == 0 {
            size_px.x = max(size_px.x, min_w_px)
            if max_h_px > 0 do size_px.y = min(size_px.y, max_h_px)
        }
        level.rect   = ui_popup_rect(ui, anchor, size_px, .Below, menu.align) if depth == 0 else ui_popup_rect(ui, anchor, size_px, .Right)
        level.box_id = ui_id_from_int(ui, "__menu", int(menu_id) + depth)
        rects[depth] = level.rect
        is_over_menu  ||= ui_rect_contains(level.rect, mouse_px)
        was_over_menu ||= ui_rect_contains(level.rect, ui.input.prev_mouse_pos_px)
        offset_px, _, _, _ := ui_scroll_info(ui, level.box_id)
        row_y_px := level.rect.y_px + MENU_PAD_LP * scale - offset_px.y

        if ui_overlay(ui, {
            id_override   = level.box_id,
            floating_rect = level.rect,
            pad_px        = { MENU_PAD_LP, MENU_PAD_LP },
            flags         = { .Scroll_Y },
            style         = style_popover(theme),
        }, modal = true) {
            for &item, row in level.items {
                row_h_px  := math.round(menu_row_h_lp(theme, &item) * scale)
                is_cursor := row == menu.cursor[depth]
                if is_cursor && !menu.by_mouse {
                    row_top := row_y_px - level.rect.y_px + offset_px.y - MENU_PAD_LP * scale
                    ui_scroll_show_range(ui, level.box_id, row_top, row_top + row_h_px + MENU_PAD_LP * scale * 2)
                }
                if is_cursor && depth + 1 < menu.level_count {
                    // The submenu lines up with its row and overlaps the edge a little.
                    anchor = UI_Rect{ level.rect.x_px + 3 * scale, row_y_px - MENU_PAD_LP * scale, level.rect.width_px - 6 * scale, row_h_px }
                }
                row_y_px += row_h_px
                sig := menu_draw_row(kit, level, &item, row, row_h_px / scale, is_cursor)
                if len(item.label) == 0 do continue
                if sig.hovered do over_depth, over_row = depth, row

                // Also a press on the menu bar, dragged down here and let go
                let_go := sig.clicked
                if sig.hovered && !let_go {
                    r := sig.rect
                    _, _, let_go = input_consume_mouse_button_in_rect(ui.events, ui.window, .Left, false, { r.x_px, r.y_px }, { r.x_px + r.width_px, r.y_px + r.height_px })
                }
                if let_go && menu_can_pick(&item) {
                    if len(item.children) == 0 {
                        picked = item.id
                    } else {
                        menu.cursor[depth] = row
                        menu_open_sub(ui, depth)
                    }
                }
            }
        }
    }

    // The row under the mouse
    if menu.by_mouse && picked == 0 && over_row != INDEX_NONE {
        can_pick := menu_can_pick(&levels[over_depth].items[over_row])
        if moved do menu.wait_s = 0
        if over_row == menu.cursor[over_depth] {
            menu.aim_px = mouse_px
            if menu.level_count > over_depth + 1 {
                menu.level_count            = over_depth + 2 // The submenu stays, with nothing highlighted
                menu.cursor[over_depth + 1] = INDEX_NONE
            } else if can_pick && len(levels[over_depth].items[over_row].children) > 0 {
                menu.wait_s += ui.dt_s
                ui.animating = true
                if menu.wait_s >= MENU_SUB_OPEN_S do menu_open_sub(ui, over_depth)
            }
        } else {
            has_sub := menu.level_count > over_depth + 1
            if has_sub && menu.wait_s < MENU_SUB_KEEP_S && menu_is_heading_to(rects[over_depth + 1], menu.aim_px, mouse_px) {
                menu.wait_s += ui.dt_s
                ui.animating = true
            } else {
                menu.cursor[over_depth] = over_row if can_pick else INDEX_NONE
                menu.level_count        = over_depth + 1
                menu.aim_px             = mouse_px
                menu.wait_s             = 0
                ui.needs_redraw         = true
            }
        }
    } else if menu.by_mouse && was_over_menu && !is_over_menu && menu.cursor[menu.level_count - 1] != INDEX_NONE {
        menu.cursor[menu.level_count - 1] = INDEX_NONE
        ui.needs_redraw = true
    }

    if ui_pressed_outside(ui, ..rects[:menu.level_count]) do closes = true
    if closes || picked != 0 {
        // Blocks nothing from here on. One more frame without the keys, and a text field would commit and close.
        menu.id              = UI_ID_NIL
        ui.cur_modal_layer   = modal_below
        ui.cur_overlay_count = overlays_below
        ui.needs_redraw      = true
    }
    return picked
}

@(private = "file")
menu_open_sub :: proc(ui: ^UI_State, depth: int) {
    if depth + 1 >= UI_MENU_DEPTH_MAX do return
    ui.menu.cursor[depth + 1] = INDEX_NONE
    ui.menu.level_count       = depth + 2
    ui.menu.wait_s            = 0
    ui.needs_redraw           = true
}

@(private = "file")
menu_draw_row :: proc(kit: UI_Kit, level: ^Menu_Level, item: ^Kit_Menu_Item, row: int, row_h_lp: f32, is_cursor: bool) -> (sig: UI_Signal) {
    ui, theme := kit.ui, kit.theme
    row_id    := ui_id_from_int(ui, "__row", row)
    if len(item.label) == 0 {
        if ui_col(ui, { id_override = row_id, width = size_grow(), height = size_px(row_h_lp), pad_px = { 0, math.floor(row_h_lp / 2) } }) {
            _ = ui_push_box(ui, {
                id    = ui_id_from_string(ui, "__line"),
                flags = { .Draw_Background },
                size  = { size_grow(), size_px(max(math.round(ui.dpi_scale), 1) / ui.dpi_scale) },
                style = { fill_color = theme.menu_edge },
            })
        }
        return {}
    }

    sig = ui_interact(ui, row_id, { .Clickable })
    is_disabled  := .Disabled in item.flags
    state        := UI_Control_State.Disabled if is_disabled else (.Active if sig.active else (.Hover if is_cursor else .Rest))
    style, parts := kit_control_style(theme, .Item, state)
    text_color   := style.text_color
    if .Danger in item.flags && !is_disabled do text_color = theme.over

    if ui_row(ui, {
        id_override = row_id,
        width       = size_grow(),
        height      = size_px(row_h_lp),
        pad_px      = { MENU_ROW_PAD_LP, 0 },
        gap_px      = MENU_GAP_LP,
        cross_align = .Center,
        flags       = { .Clickable } | parts,
        style       = style,
    }) {
        if level.has_lead {
            lead := UI_Icon.Check if .Checked in item.flags else item.icon
            _ = ui_push_box(ui, {
                id    = ui_id_from_string(ui, "__lead"),
                flags = { .Draw_Text } if lead != {} else {},
                size  = { size_px(MENU_LEAD_LP), size_grow() },
                text  = ui_icon_str(lead) if lead != {} else "",
                style = { font_id = .Icons, font_size_px = 14, text_centered = true, text_color = text_color },
            })
        }
        _ = ui_push_box(ui, {
            id    = ui_id_from_string(ui, "__label"),
            flags = { .Draw_Text, .Clip_Children },
            size  = { size_grow(), size_grow() },
            text  = item.label,
            style = { font_id = .Sans_400, font_size_px = theme.text_px[.Control], text_vcentered = true, text_overflow = .Ellipsis, text_color = text_color },
        })
        if len(item.shortcut) > 0 do kit_mono(kit, item.shortcut, .Dim, theme.text_px[.Caption])
        if len(item.children) > 0 do kit_icon_color(kit, .Chevron_Right, MENU_ARROW_LP, text_color if is_disabled else theme.dim)
    }
    return sig
}

// File, Edit, View... Opens on the press; with one open, the mouse or Left and Right go on to the next.
@(require_results)
kit_menu_bar :: proc(kit: UI_Kit, id_str: string, menus: []Kit_Menu, loc := #caller_location) -> (picked: u32) {
    assert(len(menus) <= MENU_BAR_CAPACITY)
    ui, theme := kit.ui, kit.theme
    ids:   [MENU_BAR_CAPACITY]UI_Id
    rects: [MENU_BAR_CAPACITY]UI_Rect
    open  := INDEX_NONE
    if kit_row(kit, { id = id_str, cross_align = .Center }, loc) {
        for menu, idx in menus {
            ids[idx] = ui_id_from_int(ui, "__title", idx)
            sig     := ui_interact(ui, ids[idx], { .Clickable })
            rects[idx] = sig.rect
            if sig.pressed {
                kit_menu_open(ui, ids[idx], sig.rect)
                ui.active_id = UI_ID_NIL // The menu gets the button-up, wherever it happens
            }
            if ui.menu.id == ids[idx] do open = idx

            style, parts := kit_control_style(theme, .Ghost, .Selected if ui.menu.id == ids[idx] else kit_control_state(sig))
            style.font_id       = .Sans_400
            style.font_size_px  = theme.text_px[.Control]
            style.text_centered = true
            _ = ui_push_box(ui, {
                id     = ids[idx],
                flags  = { .Clickable, .Draw_Text } | parts,
                size   = { size_fit(), size_px(theme.control_h_px[.Sm]) },
                pad_px = { 8, 0 },
                style  = style,
                text   = menu.title,
            })
        }
    }
    if open == INDEX_NONE && len(menus) > 0 && ui_keyboard_allowed(ui) && input_consume_key_press(ui.events, .F10) {
        kit_menu_open(ui, ids[0], rects[0], by_mouse = false)
        open = 0
    }
    if open == INDEX_NONE do return 0

    picked = kit_menu(kit, ids[open], menus[open].items)
    if ui.menu.id != ids[open] do return picked

    if ui.menu.bar_step != 0 {
        next := (open + ui.menu.bar_step + len(menus)) % len(menus)
        kit_menu_open(ui, ids[next], rects[next], by_mouse = false)
    } else if ui.input.mouse_pos_px != ui.input.prev_mouse_pos_px {
        for idx in 0 ..< len(menus) {
            if idx != open && ui_rect_contains(rects[idx], ui.input.mouse_pos_px) do kit_menu_open(ui, ids[idx], rects[idx])
        }
    }
    return picked
}

// Cut, Copy, Paste, Select all: for the text field and the code editor, which run the action themselves.
@(private, require_results)
kit_text_menu :: proc(kit: UI_Kit, id: UI_Id, has_selection: bool, can_edit := true) -> (action: UI_Edit_Action, right_clicked: bool) {
    ui := kit.ui
    if anchor, by_mouse, ok := ui_context_click(ui, id); ok {
        if by_mouse {
            ui.focus_id             = id
            ui.focus_by_keyboard    = false
            ui.active_drag_start_px = { anchor.x_px, anchor.y_px } // The caret goes there if the field was closed
        } else {
            anchor = { x_px = ui.text_input_pos_px.x, y_px = ui.text_input_pos_px.y, height_px = ui.text_input_height_px }
        }
        right_clicked = by_mouse
        kit_menu_open(ui, id, anchor, by_mouse)
    }
    items := [?]Kit_Menu_Item{
        { id = u32(UI_Edit_Action.Cut),   label = "Cut",   shortcut = "Ctrl+X", flags = {} if has_selection && can_edit else { .Disabled } },
        { id = u32(UI_Edit_Action.Copy),  label = "Copy",  shortcut = "Ctrl+C", flags = {} if has_selection else { .Disabled } },
        { id = u32(UI_Edit_Action.Paste), label = "Paste", shortcut = "Ctrl+V", flags = {} if can_edit else { .Disabled } },
        {},
        { id = u32(UI_Edit_Action.Select_All), label = "Select all", shortcut = "Ctrl+A" },
    }
    return UI_Edit_Action(kit_menu(kit, id, items[:])), right_clicked
}
