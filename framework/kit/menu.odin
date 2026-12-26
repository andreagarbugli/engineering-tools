package kit

import "core:math"
import "core:unicode"
import "core:unicode/utf8"
import "../base"
import "../font"
import "../ui"

// =================================================================================================
// Popups: where they go and what closes them
// =================================================================================================

POPUP_MARGIN_LP :: f32(6) // To the edge of the window
POPUP_GAP_LP    :: f32(4) // To the anchor

Popup_Side :: enum u8 {
    Below, // Above, when there is more room
    Right, // Left, when it does not fit
}

// Next to the anchor, flipped to the other side when it does not fit, then moved to stay in the window.
@(require_results)
popup_rect :: proc(ctx: ^ui.State, anchor: base.Rect, wanted_px: [2]f32, side: Popup_Side = .Below, align: ui.Align = .Start) -> base.Rect {
    margin_px := POPUP_MARGIN_LP * ctx.dpi_scale
    is_point  := anchor.width_px == 0 && anchor.height_px == 0
    gap_px    := POPUP_GAP_LP * ctx.dpi_scale if side == .Below && !is_point else 0
    main      := 1 if side == .Below else 0
    cross     := 1 - main
    first_px  := [2]f32{ anchor.x_px, anchor.y_px }
    last_px   := first_px + { anchor.width_px, anchor.height_px }
    window_px := ctx.viewport_size_px
    if anchor.x_px >= window_px.x do window_px.x = ui.root_bounds_px(ctx).x // In DevTools, beside the app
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
popup_closes :: proc(ctx: ^ui.State, rect: base.Rect) -> bool {
    return base.input_consume_key_press(ctx.events, .Escape) || pressed_outside(ctx, rect)
}

@(private, require_results)
pressed_outside :: proc(ctx: ^ui.State, rects: ..base.Rect) -> bool {
    mask  := u32(base.EVENT_CAPACITY - 1)
    layer := ui.layer(ctx) + 1
    next_event: for event_idx := ctx.events.head; event_idx != ctx.events.tail; event_idx += 1 {
        event := &ctx.events.items[event_idx & mask]
        if event.consumed || event.kind != .Mouse_Button || !event.is_down || event.window != ctx.window do continue
        if event.ui_layer > layer do continue // DevTools, not our business
        for rect in rects {
            if base.rect_contains(rect, event.pos_px) do continue next_event
        }
        event.consumed = event.mouse_button != .Right // That one may open the next menu
        return true
    }
    return false
}

// A right press on the box, or the menu key while it has the focus. `anchor` without a size = a point.
@(require_results)
context_click :: proc(ctx: ^ui.State, id: base.Id) -> (anchor: base.Rect, by_mouse: bool, ok: bool) {
    hit_rect, has_rect := ui.prev_hit_rect(ctx, id)
    if !has_rect || ui.layer(ctx) < ctx.context_layer_min do return {}, false, false
    if ctx.active_id != base.ID_NIL do return {}, false, false // In the middle of a drag

    mask := u32(base.EVENT_CAPACITY - 1)
    next_event: for event_idx := ctx.events.head; event_idx != ctx.events.tail; event_idx += 1 {
        event := &ctx.events.items[event_idx & mask]
        if event.consumed || event.kind != .Mouse_Button || !event.is_down || event.mouse_button != .Right do continue
        if event.window != ctx.window || !base.rect_contains(hit_rect, event.pos_px) do continue
        for overlay in ctx.prev_overlays[:ctx.prev_overlay_count] {
            if overlay.layer > ui.layer(ctx) && base.rect_contains(overlay.rect, event.pos_px) do continue next_event
        }
        event.consumed = true
        return { x_px = event.pos_px.x, y_px = event.pos_px.y }, true, true
    }

    if !ui.is_focused(ctx, id) || ctx.menu.id != base.ID_NIL || !ui.keyboard_allowed(ctx) do return {}, false, false
    if !base.input_consume_key_press(ctx.events, .Menu) && !base.input_consume_key_press(ctx.events, .F10, { .Shift }) do return {}, false, false
    rect, _ := ui.prev_rect(ctx, id)
    return rect, false, true
}

// =================================================================================================
// Menus: context menu, submenus, menu bar
// One menu is open at a time. ui.State remembers which one and its open levels; the items are passed every frame,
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

Menu_Item_Flag :: enum u8 {
    Disabled,
    Checked,
    Danger,
}
Menu_Item_Flags :: bit_set[Menu_Item_Flag; u8]

Menu_Item :: struct {
    id:       u32,         // Returned when picked. Not needed with `children`
    label:    string,      // "" = line between groups
    shortcut: string,      // Only shown: the app handles the key
    icon:     font.Icon,
    flags:    Menu_Item_Flags,
    children: []Menu_Item, // Submenu
}

Menu :: struct {
    title: string,
    items: []Menu_Item,
}

@(private = "file", require_results)
menu_fade_anim_id :: proc(menu_id: base.Id, depth: int) -> base.Id {
    return base.Id(u64(menu_id) ~ (u64(depth + 1) * 0x9e3779b97f4a7c15))
}

// `menu_id` = the box that opens it: it keeps the focus, and the menu closes when the box is gone.
menu_open :: proc(ctx: ^ui.State, menu_id: base.Id, anchor: base.Rect, by_mouse := true, align: ui.Align = .Start, cursor := ui.INDEX_NONE) {
    assert(menu_id != base.ID_NIL)
    ctx.menu = ui.Menu_State{
        id          = menu_id,
        anchor      = anchor,
        align       = align,
        layer       = ui.layer(ctx),
        level_count = 1,
        by_mouse    = by_mouse,
        picks_first = !by_mouse && cursor == ui.INDEX_NONE,
        stepped     = true,
    }
    ctx.menu.cursor    = ui.INDEX_NONE
    ctx.menu.cursor[0] = cursor
    ctx.needs_redraw   = true
    ui.animate_reset(ctx, menu_fade_anim_id(menu_id, 0), 0.0)
}

// Right click, or the menu key on the focused box. For nested boxes, call the inner one first.
@(require_results)
context_menu :: proc(k: Kit, target_id: base.Id, items: []Menu_Item) -> (picked: u32) {
    if anchor, by_mouse, ok := context_click(k.ui, target_id); ok {
        menu_open(k.ui, target_id, anchor, by_mouse)
    }
    return menu(k, target_id, items)
}

@(private = "file")
Menu_Level :: struct {
    items:    []Menu_Item,
    rect:     base.Rect,
    box_id:   base.Id,
    has_lead: bool, // A row has a check mark or an icon: all labels leave room for it
}

@(private = "file", require_results)
menu_can_pick :: proc(item: ^Menu_Item) -> bool {
    return len(item.label) > 0 && .Disabled not_in item.flags
}

// The next row that can be picked, around the ends. ui.INDEX_NONE if there is none.
@(private = "file", require_results)
menu_next_row :: proc(items: []Menu_Item, from, step: int) -> int {
    count := len(items)
    start := from if from != ui.INDEX_NONE else (count - 1 if step > 0 else 0)
    for i in 1 ..= count {
        row := ((start + i * step) % count + count) % count
        if menu_can_pick(&items[row]) do return row
    }
    return ui.INDEX_NONE
}

@(private = "file", require_results)
menu_row_h_lp :: proc(theme: ^Theme, item: ^Menu_Item) -> f32 {
    return theme.control_h_lp[.Sm] if len(item.label) > 0 else MENU_LINE_H_LP
}

@(private = "file")
menu_measure :: proc(k: Kit, level: ^Menu_Level) -> (size_px: [2]f32) {
    theme, scale := k.theme, k.ui.dpi_scale
    label_px, shortcut_px: f32
    has_children: bool
    for &item in level.items {
        size_px.y += math.round(menu_row_h_lp(theme, &item) * scale)
        if len(item.label) == 0 do continue
        label_px        = max(label_px, ui.measure_text(k.ui, theme.text_lp[.Control] * scale, item.label, k.fonts[.Body]).x)
        has_children  ||= len(item.children) > 0
        level.has_lead ||= item.icon != {} || .Checked in item.flags
        if len(item.shortcut) > 0 {
            shortcut_px = max(shortcut_px, ui.measure_text(k.ui, theme.text_lp[.Caption] * scale, item.shortcut, k.fonts[.Mono]).x)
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
menu_is_heading_to :: proc(sub: base.Rect, from_px, mouse_px: [2]f32) -> bool {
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
menu :: proc(k: Kit, menu_id: base.Id, items: []Menu_Item, min_w_px: f32 = 0, max_h_px: f32 = 0) -> (picked: u32) {
    ctx  := k.ui
    menu := &ctx.menu
    if menu.id != menu_id || len(items) == 0 do return 0

    theme, scale := k.theme, ctx.dpi_scale
    menu.stepped  = true
    menu.bar_step = 0
    if menu.picks_first {
        menu.cursor[0]   = menu_next_row(items, ui.INDEX_NONE, +1)
        menu.picks_first = false
    }
    closes       := ctx.input.focus_lost
    overlay_save := ui.overlay_mark(ctx)

    // The open levels, from the items of this frame
    levels: [ui.MENU_DEPTH_MAX]Menu_Level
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
    mask := u32(base.EVENT_CAPACITY - 1)
    for event_idx := ctx.events.head; event_idx != ctx.events.tail && !closes && picked == 0; event_idx += 1 {
        event := &ctx.events.items[event_idx & mask]
        if event.consumed || event.window != ctx.window do continue

        depth  := menu.level_count - 1
        rows   := levels[depth].items
        cursor := &menu.cursor[depth]
        item: ^Menu_Item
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
            case .Home:          cursor^ = menu_next_row(rows, ui.INDEX_NONE, +1)
            case .End:           cursor^ = menu_next_row(rows, ui.INDEX_NONE, -1)
            case .Enter, .Space: if item != nil { enters = len(item.children) > 0; picked = item.id if !enters else 0 }
            case .Right:         if item != nil && len(item.children) > 0 { enters = true } else { menu.bar_step = +1 }
            case .Left:          if depth > 0 { menu.level_count -= 1 } else { menu.bar_step = -1 }
            case .Escape:        if depth > 0 { menu.level_count -= 1 } else { closes = true }
            case:                continue
            }
        } else {
            continue
        }

        if enters && depth + 1 < ui.MENU_DEPTH_MAX {
            levels[depth + 1].items = item.children
            menu.cursor[depth + 1]  = menu_next_row(item.children, ui.INDEX_NONE, +1)
            menu.level_count       += 1
        }
        event.consumed   = true
        menu.by_mouse    = false
        ctx.needs_redraw = true
    }

    if picked != 0 do _, _ = base.input_consume_text_char(ctx.events, ctx.window) // Space also comes as a character: not for the text field

    // Place and draw
    mouse_px := ctx.input.mouse_pos_px
    moved    := mouse_px != ctx.input.prev_mouse_pos_px
    if moved || ctx.input.wheel_delta != {} do menu.by_mouse = true
    over_depth, over_row := ui.INDEX_NONE, ui.INDEX_NONE
    is_over_menu, was_over_menu: bool
    anchor := menu.anchor
    rects: [ui.MENU_DEPTH_MAX]base.Rect
    for depth in 0 ..< menu.level_count {
        level   := &levels[depth]
        size_px := menu_measure(k, level)
        if depth == 0 {
            size_px.x = max(size_px.x, min_w_px)
            if max_h_px > 0 do size_px.y = min(size_px.y, max_h_px)
        }
        level.rect   = popup_rect(ctx, anchor, size_px, .Below, menu.align) if depth == 0 else popup_rect(ctx, anchor, size_px, .Right)
        level.box_id = ui.id_from_int(ctx, "__menu", int(menu_id) + depth)
        rects[depth] = level.rect
        is_over_menu  ||= base.rect_contains(level.rect, mouse_px)
        was_over_menu ||= base.rect_contains(level.rect, ctx.input.prev_mouse_pos_px)
        offset_px, _, _, _ := ui.scroll_info(ctx, level.box_id)
        row_y_px := level.rect.y_px + MENU_PAD_LP * scale - offset_px.y

        if ui.overlay(ctx, level.rect, {
            id_override = level.box_id,
            pad_lp      = { MENU_PAD_LP, MENU_PAD_LP },
            flags       = { .Scroll_Y },
            style       = style_popover(theme),
        }, modal = true) {
            menu_alpha := ui.animate_f32(ctx, menu_fade_anim_id(menu_id, depth), 1.0, 0.014, 0.0, 0.004)
            ui.set_current_layer_opacity(ctx, menu_alpha)
            for &item, row in level.items {
                row_h_px  := math.round(menu_row_h_lp(theme, &item) * scale)
                is_cursor := row == menu.cursor[depth]
                if is_cursor && !menu.by_mouse {
                    row_top := row_y_px - level.rect.y_px + offset_px.y - MENU_PAD_LP * scale
                    ui.scroll_show_range(ctx, level.box_id, row_top, row_top + row_h_px + MENU_PAD_LP * scale * 2)
                }
                if is_cursor && depth + 1 < menu.level_count {
                    // The submenu lines up with its row and overlaps the edge a little.
                    anchor = base.Rect{ level.rect.x_px + 3 * scale, row_y_px - MENU_PAD_LP * scale, level.rect.width_px - 6 * scale, row_h_px }
                }
                row_y_px += row_h_px
                sig := menu_draw_row(k, level, &item, row, row_h_px / scale, is_cursor)
                if len(item.label) == 0 do continue
                if sig.hovered do over_depth, over_row = depth, row

                // Also a press on the menu bar, dragged down here and let go
                let_go := sig.clicked
                if sig.hovered && !let_go {
                    r := sig.prev_rect
                    _, _, let_go = base.input_consume_mouse_button_in_rect(ctx.events, ctx.window, .Left, false, { r.x_px, r.y_px }, { r.x_px + r.width_px, r.y_px + r.height_px })
                }
                if let_go && menu_can_pick(&item) {
                    if len(item.children) == 0 {
                        picked = item.id
                    } else {
                        menu.cursor[depth] = row
                        menu_open_sub(ctx, depth)
                    }
                }
            }
        }
    }

    // The row under the mouse
    if menu.by_mouse && picked == 0 && over_row != ui.INDEX_NONE {
        can_pick := menu_can_pick(&levels[over_depth].items[over_row])
        if moved do menu.wait_s = 0
        if over_row == menu.cursor[over_depth] {
            menu.aim_px = mouse_px
            if menu.level_count > over_depth + 1 {
                menu.level_count            = over_depth + 2 // The submenu stays, with nothing highlighted
                menu.cursor[over_depth + 1] = ui.INDEX_NONE
            } else if can_pick && len(levels[over_depth].items[over_row].children) > 0 {
                menu.wait_s += ctx.dt_s
                ctx.animating = true
                if menu.wait_s >= MENU_SUB_OPEN_S do menu_open_sub(ctx, over_depth)
            }
        } else {
            has_sub := menu.level_count > over_depth + 1
            if has_sub && menu.wait_s < MENU_SUB_KEEP_S && menu_is_heading_to(rects[over_depth + 1], menu.aim_px, mouse_px) {
                menu.wait_s += ctx.dt_s
                ctx.animating = true
            } else {
                menu.cursor[over_depth] = over_row if can_pick else ui.INDEX_NONE
                menu.level_count        = over_depth + 1
                menu.aim_px             = mouse_px
                menu.wait_s             = 0
                ctx.needs_redraw        = true
            }
        }
    } else if menu.by_mouse && was_over_menu && !is_over_menu && menu.cursor[menu.level_count - 1] != ui.INDEX_NONE {
        menu.cursor[menu.level_count - 1] = ui.INDEX_NONE
        ctx.needs_redraw = true
    }

    if pressed_outside(ctx, ..rects[:menu.level_count]) do closes = true
    if closes || picked != 0 {
        // Blocks nothing from here on. One more frame without the keys, and a text field would commit and close.
        menu.id = base.ID_NIL
        ui.overlay_restore(ctx, overlay_save)
        ctx.needs_redraw = true
    }
    return picked
}

@(private = "file")
menu_open_sub :: proc(ctx: ^ui.State, depth: int) {
    if depth + 1 >= ui.MENU_DEPTH_MAX do return
    ctx.menu.cursor[depth + 1] = ui.INDEX_NONE
    ctx.menu.level_count       = depth + 2
    ctx.menu.wait_s            = 0
    ctx.needs_redraw           = true
    ui.animate_reset(ctx, menu_fade_anim_id(ctx.menu.id, depth + 1), 0.0)
}

@(private = "file")
menu_draw_row :: proc(k: Kit, level: ^Menu_Level, item: ^Menu_Item, row: int, row_h_lp: f32, is_cursor: bool) -> (sig: ui.Signal) {
    ctx, theme := k.ui, k.theme
    row_id     := ui.id_from_int(ctx, "__row", row)
    if len(item.label) == 0 {
        if ui.col(ctx, { id_override = row_id, width = ui.size_grow(), height = ui.size_lp(row_h_lp), pad_lp = { 0, math.floor(row_h_lp / 2) } }) {
            _  = ui.push_box(ctx, {
                id    = ui.id_from_string(ctx, "__line"),
                flags = { .Draw_Background },
                size  = { ui.size_grow(), ui.size_lp(max(math.round(ctx.dpi_scale), 1) / ctx.dpi_scale) },
                style = { fill_color = theme.menu_edge },
            })
        }
        return {}
    }

    sig = ui.interact(ctx, row_id, { .Clickable })
    is_disabled  := .Disabled in item.flags
    state        := Control_State.Disabled if is_disabled else (.Active if sig.active else (.Hover if is_cursor else .Rest))
    style, parts := control_style(theme, .Item, state)
    text_color   := style.text_color
    if .Danger in item.flags && !is_disabled do text_color = theme.over

    if ui.row(ctx, {
        id_override = row_id,
        width       = ui.size_grow(),
        height      = ui.size_lp(row_h_lp),
        pad_lp      = { MENU_ROW_PAD_LP, 0 },
        gap_lp      = MENU_GAP_LP,
        cross_align = .Center,
        flags       = { .Clickable } | parts,
        style       = style,
    }) {
        if level.has_lead {
            lead := font.Icon.Check if .Checked in item.flags else item.icon
            _ = ui.push_box(ctx, {
                id    = ui.id_from_string(ctx, "__lead"),
                flags = { .Draw_Text } if lead != {} else {},
                size  = { ui.size_lp(MENU_LEAD_LP), ui.size_grow() },
                text  = font.icon_str(lead) if lead != {} else "",
                style = { font_id = font.ICONS, font_size_lp = 14, text_centered = true, text_color = text_color },
            })
        }
        _ = ui.push_box(ctx, {
            id    = ui.id_from_string(ctx, "__label"),
            flags = { .Draw_Text, .Clip_Children },
            size  = { ui.size_grow(), ui.size_grow() },
            text  = item.label,
            style = { font_id = k.fonts[.Body], font_size_lp = theme.text_lp[.Control], text_vcentered = true, text_overflow = .Ellipsis, text_color = text_color },
        })
        if len(item.shortcut) > 0 do mono(k, item.shortcut, .Dim, theme.text_lp[.Caption])
        if len(item.children) > 0 do icon_color(k, .Chevron_Right, MENU_ARROW_LP, text_color if is_disabled else theme.dim)
    }
    return sig
}

// File, Edit, View... Opens on the press; with one open, the mouse or Left and Right go on to the next.
@(require_results)
menu_bar :: proc(k: Kit, id_str: string, menus: []Menu, loc := #caller_location) -> (picked: u32) {
    assert(len(menus) <= MENU_BAR_CAPACITY)
    ctx, theme := k.ui, k.theme
    ids:   [MENU_BAR_CAPACITY]base.Id
    rects: [MENU_BAR_CAPACITY]base.Rect
    open  := ui.INDEX_NONE
    if row(k, { id = id_str, cross_align = .Center }, loc) {
        for menu, idx in menus {
            ids[idx] = ui.id_from_int(ctx, "__title", idx)
            sig     := ui.interact(ctx, ids[idx], { .Clickable })
            rects[idx] = sig.prev_rect
            if sig.pressed {
                menu_open(ctx, ids[idx], sig.prev_rect)
                ctx.active_id = base.ID_NIL // The menu gets the button-up, wherever it happens
            }
            if ctx.menu.id == ids[idx] do open = idx

            style, parts := control_style(theme, .Ghost, .Selected if ctx.menu.id == ids[idx] else control_state(sig))
            style.font_id       = k.fonts[.Body]
            style.font_size_lp  = theme.text_lp[.Control]
            style.text_centered = true
            _ = ui.push_box(ctx, {
                id     = ids[idx],
                flags  = { .Clickable, .Draw_Text } | parts,
                size   = { ui.size_fit(), ui.size_lp(theme.control_h_lp[.Sm]) },
                pad_lp = { 8, 0 },
                style  = style,
                text   = menu.title,
            })
        }
    }
    if open == ui.INDEX_NONE && len(menus) > 0 && ui.keyboard_allowed(ctx) && base.input_consume_key_press(ctx.events, .F10) {
        menu_open(ctx, ids[0], rects[0], by_mouse = false)
        open = 0
    }
    if open == ui.INDEX_NONE do return 0

    picked = menu(k, ids[open], menus[open].items)
    if ctx.menu.id != ids[open] do return picked

    if ctx.menu.bar_step != 0 {
        next := (open + ctx.menu.bar_step + len(menus)) % len(menus)
        menu_open(ctx, ids[next], rects[next], by_mouse = false)
    } else if ctx.input.mouse_pos_px != ctx.input.prev_mouse_pos_px {
        for idx in 0 ..< len(menus) {
            if idx != open && base.rect_contains(rects[idx], ctx.input.mouse_pos_px) do menu_open(ctx, ids[idx], rects[idx])
        }
    }
    return picked
}

// Cut, Copy, Paste, Select all: for the text field and the code editor, which run the action themselves.
@(private, require_results)
text_menu :: proc(k: Kit, id: base.Id, has_selection: bool, can_edit := true) -> (action: ui.Edit_Action, right_clicked: bool) {
    ctx := k.ui
    if anchor, by_mouse, ok := context_click(ctx, id); ok {
        if by_mouse {
            ctx.focus_id             = id
            ctx.focus_by_keyboard    = false
            ctx.active_drag_start_px = { anchor.x_px, anchor.y_px } // The caret goes there if the field was closed
        } else {
            anchor = { x_px = ctx.text_input_pos_px.x, y_px = ctx.text_input_pos_px.y, height_px = ctx.text_input_height_px }
        }
        right_clicked = by_mouse
        menu_open(ctx, id, anchor, by_mouse)
    }
    items := [?]Menu_Item{
        { id = u32(ui.Edit_Action.Cut),   label = "Cut",   shortcut = "Ctrl+X", flags = {} if has_selection && can_edit else { .Disabled } },
        { id = u32(ui.Edit_Action.Copy),  label = "Copy",  shortcut = "Ctrl+C", flags = {} if has_selection else { .Disabled } },
        { id = u32(ui.Edit_Action.Paste), label = "Paste", shortcut = "Ctrl+V", flags = {} if can_edit else { .Disabled } },
        {},
        { id = u32(ui.Edit_Action.Select_All), label = "Select all", shortcut = "Ctrl+A" },
    }
    return ui.Edit_Action(menu(k, id, items[:])), right_clicked
}
