package kit

import "core:fmt"
import "core:math"
import "../base"
import "../font"
import "../ui"

// =================================================================================================
// Dock Workspace UI: groups, tabs, splitters, drag & drop
// =================================================================================================

DOCK_MIN_PANE_LP                :: f32(120.0)
DOCK_PREVIEW_ANIM_SPEED         :: f32(26.0)
DOCK_PREVIEW_FILL_ALPHA         :: u8(38)
DOCK_TAB_HOVER_ALPHA            :: u8(110) // Quieter than the active tab
DOCK_ADD_POPUP_COL_WIDTH_LP     :: f32(156.0)
DOCK_SETTINGS_POPUP_WIDTH_LP    :: f32(320.0)
DOCK_SETTINGS_HEAD_H_LP         :: f32(30.0)

// Draws one view. `handled` = false shows a placeholder.
Dock_View_Draw_Proc :: #type proc(user_data: rawptr, k: Kit, view_id: string, group_idx: i32) -> (handled: bool, changed: bool)

Dock_Tab_Overflow :: enum u8 {
    Scroll_And_Menu, // Default: tab list when the tabs do not fit
    Scroll_Buttons,  // '<' and '>' buttons
    Scroll_Only,
}

Dock_Tab_Close_Mode :: enum u8 {
    Always,          // Default
    Active_Or_Hover,
    Never,
}

Dock_Tab_Style :: enum u8 {
    Underline, // Default: line under the active tab
    Pill,      // Rounded key behind it
    Folder,    // One surface with the pane
}

Dock_Splitter_Style :: enum u8 {
    Pill_Centered, // Default: short pill in the middle
    Pill_Cursor,   // Pill at the cursor
    Dots,
    Line_Inset,
}

Dock_UI_Flag :: enum u8 {
    Hide_Add_Button,
    Hide_Max_Button,
    Hide_Focus_Border,
    Highlight_Hover_Pane,
}
Dock_UI_Flags :: bit_set[Dock_UI_Flag; u8]

Dock_UI_Desc :: struct {
    tab_overflow:   Dock_Tab_Overflow,
    tab_close_mode: Dock_Tab_Close_Mode,
    tab_style:      Dock_Tab_Style,
    splitter_style: Dock_Splitter_Style,
    flags:          Dock_UI_Flags,
}

// Small icon button of the tab strip.
@(private = "file")
dock_strip_button :: proc(
    k:        Kit,
    id:       base.Id,
    icon:     font.Icon,
    box_lp:   [2]f32,
    selected  := false,
    disabled  := false,
    icon_lp:  f32 = 12.5,
    tooltip   := "",
) -> ui.Signal {
    flags := ui.Box_Flags{ .Draw_Text }
    if !disabled do flags += { .Clickable }
    sig := ui.interact(k.ui, id, flags)
    if sig.hovered do tooltip_offer(k.ui, id, sig.prev_rect, tooltip)
    style, parts := control_style(k.theme, .Ghost, control_state(sig, selected, disabled))
    style.radii_lp      = base.radii_all(k.theme.radius_item_lp)
    style.font_id       = font.ICONS
    style.font_size_lp  = icon_lp
    style.text_centered = true
    _ = ui.push_box(k.ui, {
        id    = id,
        flags = flags | (parts - { .Draw_Border }),
        size  = { ui.size_lp(box_lp.x), ui.size_lp(box_lp.y) },
        style = style,
        text  = font.icon_str(icon),
    })
    return sig
}

// Row of the add-view popup.
@(private = "file")
dock_popup_item :: proc(k: Kit, id: base.Id, text: string, strong := false) -> ui.Signal {
    flags := ui.Box_Flags{ .Clickable, .Focusable, .Draw_Text, .Clip_Children }
    sig   := ui.interact(k.ui, id, flags)
    state := control_state(sig)
    if sig.focus_visible && state == .Rest do state = .Hover
    style, parts := control_style(k.theme, .Item, state)
    style.font_id        = k.fonts[.Strong] if strong else k.fonts[.Body]
    style.font_size_lp   = k.theme.text_lp[.Control]
    style.text_vcentered = true
    _ = ui.push_box(k.ui, {
        id     = id,
        flags  = flags | parts,
        size   = { ui.size_grow(), ui.size_lp(21) },
        pad_lp = { 7, 0 },
        style  = style,
        text   = text,
    })
    return sig
}

@(private = "file")
Dock_Tab_Action :: enum u32 {
    None,
    Close,
    Close_Others,
    Split_Right,
    Split_Down,
    Maximize,
}

@(private = "file", require_results)
dock_tab_menu :: proc(k: Kit, tab_row_id: base.Id, can_close, is_alone, is_maximized: bool, desc: Dock_UI_Desc) -> Dock_Tab_Action {
    item :: proc(action: Dock_Tab_Action, label: string, icon: font.Icon, enabled: bool) -> Menu_Item {
        return { id = u32(action), label = label, icon = icon, flags = {} if enabled else { .Disabled } }
    }
    items := [?]Menu_Item{
        item(.Close, "Close", .Close, can_close),
        item(.Close_Others, "Close others", {}, can_close && !is_alone),
        {},
        item(.Split_Right, "Split right", .Split, !is_alone),
        item(.Split_Down, "Split down", .Panel_Bottom, !is_alone),
        {},
        item(.Maximize, "Restore" if is_maximized else "Maximize", .Contract if is_maximized else .Expand, .Hide_Max_Button not_in desc.flags),
    }
    return Dock_Tab_Action(context_menu(k, tab_row_id, items[:]))
}

// One tab group: surface, tab strip, body.
@(private = "file")
dock_group :: proc(
    k:            Kit,
    dock:         ^Dock_State,
    group_idx:    i32,
    on_draw_view: Dock_View_Draw_Proc = nil,
    user_data:    rawptr              = nil,
    desc:         Dock_UI_Desc        = {},
    total_tabs:   int                 = -1,
) -> (changed: bool) {
    theme := k.theme
    ctx   := k.ui
    tree  := &dock.active_tree
    group := &tree.nodes[group_idx]
    if group.kind != .Group || group.rect.width_px <= 0 || group.rect.height_px <= 0 do return false

    active_view_idx := group.tabs[group.active_tab] if group.tab_count > 0 else DOCK_VIEW_NIL
    active_info     := dock_view_by_index(dock, active_view_idx)
    active_view_id  := active_info.id if active_info != nil else ""
    is_doc          := active_info != nil && active_info.is_doc
    is_focused      := tree.focused_group == group_idx
    is_maximized    := tree.maximized_group == group_idx
    tabs_in_tree    := total_tabs if total_tabs >= 0 else dock_total_tab_count(tree)
    can_close       := tabs_in_tree > 1 && desc.tab_close_mode != .Never

    // A press inside focuses the pane, without taking the click from its content.
    if !is_focused && !dock.drag.active && ui.pointer_allowed(ctx) {
        min_px := [2]f32{ group.rect.x_px, group.rect.y_px }
        max_px := [2]f32{ group.rect.x_px + group.rect.width_px, group.rect.y_px + group.rect.height_px }
        if base.input_peek_mouse_press_in_rect(ctx.events, ctx.window, min_px, max_px) {
            tree.focused_group = group_idx
            is_focused         = true
            changed            = true
        }
    }

    pane_style := style_sheet(theme) if is_doc else style_island(theme)
    if is_focused && .Hide_Focus_Border not_in desc.flags {
        pane_style.border_color = theme.lit
    } else if .Highlight_Hover_Pane in desc.flags && ui.pointer_allowed(ctx) &&
              ctx.input.mouse_window == ctx.window &&
              base.rect_contains(group.rect, ctx.input.mouse_pos_px) {
        pane_style.border_color = theme.edge2
    }

    close_tab_idx := ui.INDEX_NONE
    keep_tab_idx  := ui.INDEX_NONE // Close the others
    split_tab_idx := ui.INDEX_NONE
    split_zone    := Dock_Drop_Zone.None
    toggle_max    := false
    group_id      := ui.id_from_int(ctx, "dock_grp", int(group_idx))

    if ui.floating_col(ctx, group.rect, { id_override = group_id, style = pane_style, flags = { .Clip_Children } }) {
        strip_style := ui.Box_Style{
            borders_px   = { 0, 0, 1, 0 },
            border_color = theme.hair,
        }
        if desc.tab_style == .Folder {
            strip_style.fill_color   = base.color_mix(pane_style.fill_color, theme.ground, 0.6) // Recessed
            strip_style.borders_px   = base.borders_all(1) // The fill covers the pane's edge: draw it again
            strip_style.border_color = pane_style.border_color
            strip_style.radii_lp     = { pane_style.radii_lp.x, pane_style.radii_lp.y, 0, 0 }
        }
        if ui.row(ctx, { id = "tabs", width = ui.size_grow(), height = ui.size_lp(DOCK_STRIP_H_LP), pad_lp = { 4, 0 }, gap_lp = 4, cross_align = .Center, style = strip_style, flags = { .Clip_Children } }) {
            scale           := ctx.dpi_scale
            tabs_scroll_id  := ui.id_from_string(ctx, "tabs_scroll")
            tabs_clip_rect, has_clip := ui.prev_rect(ctx, tabs_scroll_id)
            scroll_off_2d, content_2d, view_2d, has_scroll := ui.scroll_info(ctx, tabs_scroll_id)
            scroll_off       := scroll_off_2d.x
            content_w        := content_2d.x
            view_w           := view_2d.x
            is_overflowing   := has_scroll && content_w > view_w + 1.0
            can_scroll_left  := is_overflowing && scroll_off > 1.0
            can_scroll_right := is_overflowing && (scroll_off + view_w) < (content_w - 1.0)

            // Left: the tabs, scrolled
            if ui.scroll_row(ctx, { id = "tabs_scroll", width = ui.size_grow(), height = ui.size_lp(DOCK_STRIP_H_LP), gap_lp = 2, cross_align = .Center }) {
                for tab_idx in 0 ..< group.tab_count {
                    view_idx  := group.tabs[tab_idx]
                    info      := dock_view_by_index(dock, view_idx)
                    view_id   := info.id if info != nil else ""
                    title     := info.title if info != nil else view_id
                    is_active := tab_idx == group.active_tab

                    // Clipped rects of last frame, for .Tab_Insert.
                    tab_row_id := ui.id_from_int(ctx, view_id, (int(group_idx) << 16) | tab_idx)
                    tab_row_rect, has_tab_row := ui.prev_rect(ctx, tab_row_id)
                    tab_hit_rect, has_tab_hit := ui.prev_hit_rect(ctx, tab_row_id)
                    dock.active_tab_rects[group_idx][tab_idx] = tab_hit_rect if has_tab_hit else {}

                    if is_active && dock.pending_reveal_group == group_idx && has_clip && has_scroll {
                        if has_tab_row && tab_row_rect.width_px > 0 {
                            pad_reveal := 4.0 * scale
                            if tab_row_rect.x_px < tabs_clip_rect.x_px {
                                ui.scroll_set_x(ctx, tabs_scroll_id, scroll_off - (tabs_clip_rect.x_px - tab_row_rect.x_px) - pad_reveal)
                            } else if tab_row_rect.x_px + tab_row_rect.width_px > tabs_clip_rect.x_px + tabs_clip_rect.width_px {
                                over := (tab_row_rect.x_px + tab_row_rect.width_px) - (tabs_clip_rect.x_px + tabs_clip_rect.width_px)
                                ui.scroll_set_x(ctx, tabs_scroll_id, scroll_off + over + pad_reveal)
                            }
                            dock.pending_reveal_group = DOCK_NODE_NIL
                        } else {
                            // A new tab has no rect yet: next frame.
                            ui.request_redraw(ctx)
                        }
                    }

                    tab_row_hovered := has_tab_hit && tab_hit_rect.width_px > 0 && ui.pointer_allowed(ctx) &&
                        ctx.input.mouse_window == ctx.window &&
                        base.rect_contains(tab_hit_rect, ctx.input.mouse_pos_px)

                    if dock.drag.slot_group == group_idx && dock.drag.slot_index == tab_idx do dock_tab_slot(k, dock)

                    // Label and close button side by side, so their clicks never overlap.
                    tab_paint := dock_tab_paint_make(theme, desc.tab_style, pane_style.fill_color, is_active, is_focused, tab_row_hovered && !dock.drag.active)
                    if ui.row(ctx, {
                        id_override      = tab_row_id,
                        height           = ui.size_lp(DOCK_STRIP_H_LP),
                        pad_lp           = { 2, 0 },
                        gap_lp           = 0,
                        cross_align      = .Center,
                        custom_draw      = dock_tab_paint_draw if tab_paint != nil else nil,
                        custom_draw_data = tab_paint,
                    }) {
                        tab_flags := ui.Box_Flags{ .Clickable, .Draggable, .Draw_Text }
                        tab_id    := ui.id_from_string(ctx, "__tab_lbl")
                        tab_sig   := ui.interact(ctx, tab_id, tab_flags)
                        if tab_sig.pressed {
                            group.active_tab   = tab_idx
                            tree.focused_group = group_idx
                            changed            = true
                            if ctx.input.click_count == 2 && .Hide_Max_Button not_in desc.flags do toggle_max = true
                        }
                        if can_close && tab_row_hovered {
                            min_px := [2]f32{ tab_hit_rect.x_px, tab_hit_rect.y_px }
                            max_px := min_px + { tab_hit_rect.width_px, tab_hit_rect.height_px }
                            if _, _, middle := base.input_consume_mouse_button_in_rect(ctx.events, ctx.window, .Middle, true, min_px, max_px); middle {
                                close_tab_idx = tab_idx
                            }
                        }
                        if tab_row_hovered || ctx.menu.id == tab_row_id || ctx.focus_id == tab_row_id {
                            is_alone := group.tab_count <= 1
                            #partial switch dock_tab_menu(k, tab_row_id, can_close, is_alone, is_maximized, desc) {
                            case .Close:        close_tab_idx = tab_idx
                            case .Close_Others: keep_tab_idx = tab_idx
                            case .Split_Right:  split_tab_idx, split_zone = tab_idx, .Right
                            case .Split_Down:   split_tab_idx, split_zone = tab_idx, .Bottom
                            case .Maximize:     group.active_tab, toggle_max = tab_idx, true
                            }
                        }
                        if tab_sig.dragging && !dock.drag.active {
                            threshold_px := ui.metric_drag_threshold_lp(theme.metrics) * ctx.dpi_scale
                            dx           := tab_sig.drag_total_px.x
                            dy           := tab_sig.drag_total_px.y
                            if dx * dx + dy * dy >= threshold_px * threshold_px {
                                dock.drag = Dock_Drag_State{
                                    active    = true,
                                    src_group = group_idx,
                                    src_tab   = tab_idx,
                                    view_id   = view_id,
                                }
                                changed = true
                            }
                        }

                        is_being_dragged := dock.drag.active && dock.drag.src_group == group_idx && dock.drag.src_tab == tab_idx
                        tab_text_color   := theme.faint if is_being_dragged else (theme.ink if (is_active || tab_sig.hovered) else theme.dim)

                        _ = ui.push_box(ctx, {
                            id     = tab_id,
                            flags  = tab_flags,
                            size   = { ui.size_fit(), ui.size_lp(28) },
                            pad_lp = { 6, 0 },
                            style  = ui.Box_Style{
                                font_id       = k.fonts[.Body], // Same weight for all: picking a tab must not change its width
                                font_size_lp  = theme.text_lp[.Body],
                                text_centered = true,
                                text_color    = tab_text_color,
                            },
                            text   = title,
                        })

                        if info != nil && info.badge_count > 0 {
                            _ = ui.push_box(ctx, {
                                id    = ui.id_from_string(ctx, "__tab_n"),
                                flags = { .Draw_Text },
                                size  = { ui.size_fit(), ui.size_lp(28) },
                                style = ui.Box_Style{ font_id = k.fonts[.Mono], font_size_lp = theme.text_lp[.Small], text_centered = true, text_color = theme.dim },
                                text  = fmt.tprintf("%d", info.badge_count),
                            })
                        }
                        if info != nil && info.has_settings {
                            gear_id := ui.id_from_string(ctx, "__tab_gear")
                            if is_active {
                                if dock_strip_button(k, gear_id, .Settings, { 18, 18 }, dock.settings_popup_group == group_idx, icon_lp = 12.0, tooltip = "Settings").clicked {
                                    dock.add_popup_group      = DOCK_NODE_NIL
                                    dock.settings_popup_group = group_idx
                                    changed                   = true
                                }
                            } else {
                                // Always takes its room: picking a tab must not move the others.
                                _ = ui.push_box(ctx, { id = gear_id, size = { ui.size_lp(18), ui.size_lp(18) } })
                            }
                        }
                        if info != nil && info.modified && !(can_close && tab_row_hovered) {
                            if ui.row(ctx, { id = "__tab_dot", width = ui.size_lp(18), height = ui.size_lp(18), pad_lp = { 6, 0 }, cross_align = .Center }) {
                                _ = ui.push_box(ctx, {
                                    flags = { .Draw_Background },
                                    size  = { ui.size_lp(6), ui.size_lp(6) },
                                    style = ui.Box_Style{ fill_color = theme.ink2, radii_lp = base.radii_all(3) },
                                })
                            }
                        } else if can_close {
                            close_id := ui.id_from_string(ctx, "__tab_x")
                            if desc.tab_close_mode == .Always || is_active || tab_row_hovered {
                                takes_key := is_active && tree.focused_group == group_idx
                                if dock_strip_button(k, close_id, .Close, { 18, 18 }, icon_lp = 12.0, tooltip = "Close (Ctrl+W)" if takes_key else "Close").clicked {
                                    close_tab_idx = tab_idx
                                }
                            } else {
                                // Takes its room while hidden, or the tabs jump.
                                _ = ui.push_box(ctx, { id = close_id, size = { ui.size_lp(18), ui.size_lp(18) } })
                            }
                        }
                    }
                }
                if dock.drag.slot_group == group_idx && dock.drag.slot_index >= group.tab_count do dock_tab_slot(k, dock)
            }

            // Ticks where tabs are hidden to the left or right.
            if has_clip && (can_scroll_left || can_scroll_right) {
                tick_y := tabs_clip_rect.y_px + 6.0 * scale
                tick_h := max(tabs_clip_rect.height_px - 12.0 * scale, 4.0)
                if can_scroll_left {
                    _ = ui.push_box(ctx, {
                        id            = ui.id_from_int(ctx, "dock_ovf_l", int(group_idx)),
                        flags         = { .Floating, .Draw_Background },
                        floating_rect = { tabs_clip_rect.x_px, tick_y, max(1.0 * scale, 1.0), tick_h },
                        style         = ui.Box_Style{ fill_color = theme.lit },
                    })
                }
                if can_scroll_right {
                    _ = ui.push_box(ctx, {
                        id            = ui.id_from_int(ctx, "dock_ovf_r", int(group_idx)),
                        flags         = { .Floating, .Draw_Background },
                        floating_rect = { tabs_clip_rect.x_px + tabs_clip_rect.width_px - max(1.0 * scale, 1.0), tick_y, max(1.0 * scale, 1.0), tick_h },
                        style         = ui.Box_Style{ fill_color = theme.lit },
                    })
                }
            }

            // Right: tab list or step buttons, when the tabs do not fit
            if is_overflowing {
                switch desc.tab_overflow {
                case .Scroll_And_Menu:
                    ovf_id  := ui.id_from_int(ctx, "dock_ovf", int(group_idx))
                    ovf_sig := dock_strip_button(k, ovf_id, .Chevron_Down, { 20, 20 }, ctx.menu.id == ovf_id, tooltip = "All tabs")
                    if ovf_sig.clicked do menu_open(ctx, ovf_id, ovf_sig.prev_rect, by_mouse = false, align = .End, cursor = group.active_tab)
                    if ctx.menu.id == ovf_id {
                        items := make([]Menu_Item, group.tab_count, context.temp_allocator)
                        for &item, tab_idx in items {
                            info := dock_view_by_index(dock, group.tabs[tab_idx])
                            item  = {
                                id    = u32(tab_idx + 1),
                                label = info.title if info != nil else "",
                                flags = { .Checked } if tab_idx == group.active_tab else {},
                            }
                        }
                        if picked := menu(k, ovf_id, items); picked != 0 {
                            group.active_tab          = int(picked) - 1
                            tree.focused_group        = group_idx
                            dock.pending_reveal_group = group_idx
                            changed                   = true
                        }
                    }

                case .Scroll_Buttons:
                    step_px := max(view_w * 0.55, 80.0 * scale)
                    if dock_strip_button(k, ui.id_from_int(ctx, "dock_scrl_l", int(group_idx)), .Chevron_Left, { 18, 20 }, disabled = !can_scroll_left).clicked {
                        ui.scroll_set_x(ctx, tabs_scroll_id, scroll_off - step_px)
                        changed = true
                    }
                    if dock_strip_button(k, ui.id_from_int(ctx, "dock_scrl_r", int(group_idx)), .Chevron_Right, { 18, 20 }, disabled = !can_scroll_right).clicked {
                        ui.scroll_set_x(ctx, tabs_scroll_id, scroll_off + step_px)
                        changed = true
                    }

                case .Scroll_Only:
                }
            }

            // Right: '+' and maximize, always in reach
            if .Hide_Add_Button not_in desc.flags {
                add_open := dock.add_popup_group == group_idx
                add_sig  := dock_strip_button(k, ui.id_from_int(ctx, "dock_add", int(group_idx)), .Plus, { 22, 20 }, add_open, icon_lp = 13.5, tooltip = "Add a view")
                if add_sig.clicked {
                    dock.add_popup_group  = group_idx
                    dock.add_popup_anchor = add_sig.prev_rect
                    changed = true
                }
            }

            if .Hide_Max_Button not_in desc.flags {
                if dock_strip_button(k, ui.id_from_int(ctx, "dock_max", int(group_idx)), .Contract if is_maximized else .Expand, { 22, 20 }, is_maximized, tooltip = "Restore" if is_maximized else "Maximize").clicked {
                    toggle_max = true
                }
            }
        }

        // The id carries the view, so each tab keeps its scroll position and widget state.
        body_desc := ui.Box_Desc{ id_override = ui.id_from_int(ctx, "__body", int(active_view_idx)), width = ui.size_grow(), height = ui.size_grow() }
        if active_info == nil || !active_info.edge_to_edge {
            body_desc.pad_lp = { 12, 10 }
            body_desc.gap_lp = 8
        }
        if scroll_col(k, body_desc) {
            handled := false
            if on_draw_view != nil && len(active_view_id) > 0 {
                view_changed: bool
                handled, view_changed = on_draw_view(user_data, k, active_view_id, group_idx)
                if view_changed do changed = true
            }
            if !handled {
                if active_info != nil {
                    heading(k, active_info.title)
                    meta := k
                    meta.font         = .Mono
                    meta.font_size_lp = theme.text_lp[.Small]
                    paragraph_f(
                        meta,
                        "%s  ·  %s  ·  %s",
                        active_info.id, active_info.group, "document" if active_info.is_doc else "tool",
                        tone = .Dim,
                    )
                } else {
                    label(k, "(empty group)", .Dim)
                }
            }
        }
    }

    // Changes to the tree wait until the group is drawn.
    if close_tab_idx >= 0 {
        if dock_close_tab(tree, group_idx, close_tab_idx) {
            changed = true
        }
    } else if keep_tab_idx >= 0 {
        for tab_idx := group.tab_count - 1; tab_idx >= 0; tab_idx -= 1 {
            if tab_idx != keep_tab_idx && dock_close_tab(tree, group_idx, tab_idx) do changed = true
        }
    } else if split_tab_idx >= 0 {
        if dock_place(tree, group_idx, split_tab_idx, group_idx, split_zone) do changed = true
    } else if toggle_max {
        dock_toggle_maximize(tree, group_idx)
        changed = true
    }

    if changed {
        ui.request_redraw(ctx)
    }
    return changed
}

// Drawn after layout, so the line stays on its tab while panes are resized or tabs scroll.
@(private = "file")
Dock_Tab_Paint :: struct {
    frame:         ui.Box_Style,
    frame_inset_y: f32,
    line_color:    base.Color, // 0 = no line
    line_inset_x:  f32,
    line_on_top:   bool,
}

@(private = "file", require_results)
dock_tab_paint_make :: proc(theme: ^Theme, tab_style: Dock_Tab_Style, pane_color: base.Color, is_active, is_focused, is_hovered: bool) -> ^Dock_Tab_Paint {
    if !is_active && !is_hovered do return nil
    paint := new(Dock_Tab_Paint, context.temp_allocator)
    paint.frame.radii_lp = base.radii_all(theme.radius_key_lp)
    paint.frame_inset_y  = 3
    if !is_active {
        paint.frame.fill_color = base.color_with_alpha(theme.controls[.Ghost][.Hover].fill, DOCK_TAB_HOVER_ALPHA)
        return paint
    }
    switch tab_style {
    case .Underline:
        paint.line_color   = theme.lime_line if is_focused else theme.dim
        paint.line_inset_x = 8
    case .Pill:
        paint.frame, _       = control_style(theme, .Ghost, .Selected)
        paint.frame.radii_lp = base.radii_all(theme.radius_key_lp)
        if is_focused do paint.frame.border_color = theme.lime_line
    case .Folder:
        // Covers the hairline: tab and pane are one surface
        paint.frame_inset_y      = 0
        paint.frame.fill_color   = pane_color
        paint.frame.borders_px   = { 1, 1, 0, 1 }
        paint.frame.border_color = theme.edge2
        paint.frame.radii_lp     = {}
        paint.line_color         = theme.lime_line if is_focused else theme.lit
        paint.line_on_top        = true
    }
    return paint
}

@(private = "file")
dock_tab_paint_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
    paint := cast(^Dock_Tab_Paint)user_data
    scale := ctx.dpi_scale
    rect  := box.rect

    inset_y_px := math.round(paint.frame_inset_y * scale)
    frame_rect := base.Rect{ rect.x_px, rect.y_px + inset_y_px, rect.width_px, rect.height_px - inset_y_px * 2 }
    ui.draw_surface(ctx, frame_rect, box.clip_px, &paint.frame, ui.draw_flags_from_style(paint.frame))

    if paint.line_color != 0 {
        line_h_px  := max(math.round(2.0 * scale), 1.0)
        inset_x_px := math.round(paint.line_inset_x * scale)
        line_y_px  := rect.y_px if paint.line_on_top else rect.y_px + rect.height_px - line_h_px
        ui.push_primitive(ctx, base.Primitive_Instance{
            pos_px     = { rect.x_px + inset_x_px, line_y_px },
            size_px    = { max(rect.width_px - inset_x_px * 2, 0), line_h_px },
            clip_px    = box.clip_px,
            fill_color = paint.line_color,
            kind       = .Rect,
        })
    }
}

// The dragged tab, already where it would land.
@(private = "file")
dock_tab_slot :: proc(k: Kit, dock: ^Dock_State) {
    theme := k.theme
    info  := dock_find_view(dock, dock.drag.view_id)
    _ = ui.push_box(k.ui, {
        id    = ui.id_from_string(k.ui, "dock_tab_slot"),
        flags = { .Draw_Background, .Draw_Border, .Draw_Text, .Clip_Children },
        size  = { ui.size_lp(dock.drag.slot_width_px / k.ui.dpi_scale), ui.size_lp(24) },
        style = ui.Box_Style{
            fill_color    = base.color_with_alpha(theme.lime, DOCK_PREVIEW_FILL_ALPHA),
            border_color  = theme.lime_line,
            borders_px    = base.borders_all(1),
            radii_lp      = base.radii_all(theme.radius_key_lp),
            font_id       = k.fonts[.Strong],
            font_size_lp  = theme.text_lp[.Body],
            text_centered = true,
            text_color    = theme.ink,
            text_overflow = .Ellipsis,
        },
        text  = info.title if info != nil else dock.drag.view_id,
    })
}

// A small window with the part filled that the tab would take.
@(private = "file")
dock_guide_cell :: proc(ctx: ^ui.State, theme: ^Theme, rect: base.Rect, zone: Dock_Drop_Zone, active: bool, scale: f32) {
    glyph_color := theme.on_lime if active else theme.dim
    _ = ui.push_box(ctx, {
        id            = ui.id_from_int(ctx, "dock_guide", int(zone)),
        flags         = { .Floating, .Draw_Background, .Draw_Border, .Draw_Shadow },
        floating_rect = rect,
        style         = ui.Box_Style{
            fill_color       = theme.lime if active else theme.menu,
            border_color     = theme.lime_line if active else theme.raised_lit,
            borders_px       = base.borders_all(1),
            radii_lp         = base.radii_all(theme.radius_key_lp),
            shadow_color     = theme.pop_shadow,
            shadow_offset_lp = { 0, 2 },
            shadow_blur_lp   = 8,
        },
    })
    glyph_px := [2]f32{ math.round(18.0 * scale), math.round(14.0 * scale) }
    glyph    := base.Rect{ math.round(rect.x_px + (rect.width_px - glyph_px.x) * 0.5), math.round(rect.y_px + (rect.height_px - glyph_px.y) * 0.5), glyph_px.x, glyph_px.y }
    part     := glyph
    share    := f32(0.5) if zone <= .Bottom else 0.3
    #partial switch zone {
    case .Left, .Outer_Left:     part.width_px = math.round(glyph_px.x * share)
    case .Right, .Outer_Right:   part.width_px = math.round(glyph_px.x * share); part.x_px += glyph_px.x - part.width_px
    case .Top, .Outer_Top:       part.height_px = math.round(glyph_px.y * share)
    case .Bottom, .Outer_Bottom: part.height_px = math.round(glyph_px.y * share); part.y_px += glyph_px.y - part.height_px
    }
    _ = ui.push_box(ctx, {
        id            = ui.id_from_int(ctx, "dock_guide_part", int(zone)),
        flags         = { .Floating, .Draw_Background },
        floating_rect = part,
        style         = ui.Box_Style{ fill_color = glyph_color, radii_lp = base.radii_all(2) },
    })
    _ = ui.push_box(ctx, {
        id            = ui.id_from_int(ctx, "dock_guide_win", int(zone)),
        flags         = { .Floating, .Draw_Border },
        floating_rect = glyph,
        style         = ui.Box_Style{ border_color = glyph_color, borders_px = base.borders_all(1.25), radii_lp = base.radii_all(2.5) },
    })
}

// The whole workspace in `bounds`, with splitters, tab dragging and popups.
dock_workspace :: proc(
    k:            Kit,
    dock:         ^Dock_State,
    bounds:       base.Rect,
    gap_phys_px:  f32,
    on_draw_view: Dock_View_Draw_Proc = nil,
    user_data:    rawptr              = nil,
    desc:         Dock_UI_Desc        = {},
    on_draw_settings: Dock_View_Draw_Proc = nil, // Behind a tab's gear (Dock_View_Info.has_settings)
) -> (changed: bool) {
    theme := k.theme
    ctx   := k.ui
    tree  := &dock.active_tree
    scale := ctx.dpi_scale

    dock_solve_rects(tree, bounds, gap_phys_px)

    // Ctrl+Tab and Ctrl+Shift+Tab cycle, Ctrl+W closes.
    if ui.keyboard_allowed(ctx) && !dock.drag.active && dock_valid_node(tree.focused_group) {
        group := &tree.nodes[tree.focused_group]
        step  := 0
        if base.input_consume_key_press(ctx.events, .Tab, { .Ctrl }, true)         do step = +1
        if base.input_consume_key_press(ctx.events, .Tab, { .Ctrl, .Shift }, true) do step = -1
        if step != 0 && group.kind == .Group && group.tab_count > 1 {
            group.active_tab          = (group.active_tab + step + group.tab_count) % group.tab_count
            dock.pending_reveal_group = tree.focused_group
            changed                   = true
        }
        if desc.tab_close_mode != .Never && base.input_consume_key_press(ctx.events, .W, { ui.primary_modifier() }) {
            if dock_close_tab(tree, tree.focused_group, group.active_tab) {
                dock_solve_rects(tree, bounds, gap_phys_px)
                changed = true
            }
        }
    }

    // 1. Splitters first, so the panes follow the cursor in this frame
    splitter_sigs: [DOCK_SPLITTER_MAX]ui.Signal
    splitter_moved := false
    min_pane_px    := DOCK_MIN_PANE_LP * scale

    if !dock.drag.active {
        for split_idx in 0 ..< tree.splitter_count {
            sp    := tree.splitters[split_idx]
            sp_id := ui.id_from_int(ctx, "dock_sp", (int(sp.split_node) << 16) | sp.left_child_pos)
            sig   := ui.interact(ctx, sp_id, { .Clickable, .Draggable, .Floating })
            splitter_sigs[split_idx] = sig

            if sig.hovered || sig.dragging {
                ctx.desired_cursor = .Resize_EW if sp.axis == .Row else .Resize_NS
            }

            axis_idx := 0 if sp.axis == .Row else 1
            if sig.pressed {
                center := [2]f32{ sp.rect.x_px + sp.rect.width_px * 0.5, sp.rect.y_px + sp.rect.height_px * 0.5 }
                dock.splitter_grab_px = ctx.active_drag_start_px[axis_idx] - center[axis_idx]
                if ctx.input.click_count == 2 {
                    dock_equalize_splitter(tree, split_idx)
                    splitter_moved = true
                    changed        = true
                }
            } else if sig.dragging && ctx.input.click_count < 2 {
                cursor_axis := ctx.input.mouse_pos_px[axis_idx] - dock.splitter_grab_px
                if dock_resize_splitter_to_cursor(tree, split_idx, cursor_axis, gap_phys_px, min_pane_px) {
                    splitter_moved = true
                    changed        = true
                }
            }
        }
    }

    if splitter_moved {
        dock_solve_rects(tree, bounds, gap_phys_px)
    }

    // 2. Groups
    total_tabs := dock_total_tab_count(tree)
    for node_idx := i32(1); int(node_idx) < DOCK_NODE_CAPACITY; node_idx += 1 {
        if tree.nodes[node_idx].kind == .Group {
            if dock_group(k, dock, node_idx, on_draw_view, user_data, desc, total_tabs) {
                changed = true
            }
        }
    }

    // 3. Splitter grips, wider to grab than to see
    hit_min_px := max(gap_phys_px, 8.0 * scale)
    for split_idx in 0 ..< tree.splitter_count {
        sp    := tree.splitters[split_idx]
        sig   := splitter_sigs[split_idx]
        sp_key := (int(sp.split_node) << 16) | sp.left_child_pos
        sp_id := ui.id_from_int(ctx, "dock_sp", sp_key)

        hit_rect := sp.rect
        if sp.axis == .Row {
            extra := (hit_min_px - hit_rect.width_px) * 0.5
            if extra > 0 {
                hit_rect.x_px     -= extra
                hit_rect.width_px  = hit_min_px
            }
        } else {
            extra := (hit_min_px - hit_rect.height_px) * 0.5
            if extra > 0 {
                hit_rect.y_px      -= extra
                hit_rect.height_px  = hit_min_px
            }
        }

        _ = ui.push_box(ctx, {
            id            = sp_id,
            flags         = { .Clickable, .Draggable, .Floating },
            floating_rect = hit_rect,
        })

        if !dock.drag.active && (sig.hovered || sig.dragging) {
            grip_color := theme.lime_line if sig.dragging else theme.lit
            is_vert    := sp.axis == .Row

            switch desc.splitter_style {
            case .Pill_Centered, .Pill_Cursor:
                thick_px  := max(3.0 * scale, 2.0)
                target_l  := (48.0 if sig.dragging else (36.0 if desc.splitter_style == .Pill_Cursor else 32.0)) * scale
                margin_px := 14.0 * scale
                span_px   := sp.rect.height_px if is_vert else sp.rect.width_px
                pill_len  := min(target_l, max(span_px - margin_px * 2, 8.0 * scale))

                pill_rect: base.Rect
                if is_vert {
                    cy := sp.rect.y_px + sp.rect.height_px * 0.5
                    if desc.splitter_style == .Pill_Cursor {
                        min_cy := sp.rect.y_px + pill_len * 0.5 + margin_px
                        max_cy := sp.rect.y_px + sp.rect.height_px - pill_len * 0.5 - margin_px
                        cy = clamp(ctx.input.mouse_pos_px.y, min(min_cy, max_cy), max(min_cy, max_cy))
                    }
                    pill_rect = {
                        x_px      = sp.rect.x_px + (sp.rect.width_px - thick_px) * 0.5,
                        y_px      = cy - pill_len * 0.5,
                        width_px  = thick_px,
                        height_px = pill_len,
                    }
                } else {
                    cx := sp.rect.x_px + sp.rect.width_px * 0.5
                    if desc.splitter_style == .Pill_Cursor {
                        min_cx := sp.rect.x_px + pill_len * 0.5 + margin_px
                        max_cx := sp.rect.x_px + sp.rect.width_px - pill_len * 0.5 - margin_px
                        cx = clamp(ctx.input.mouse_pos_px.x, min(min_cx, max_cx), max(min_cx, max_cx))
                    }
                    pill_rect = {
                        x_px      = cx - pill_len * 0.5,
                        y_px      = sp.rect.y_px + (sp.rect.height_px - thick_px) * 0.5,
                        width_px  = pill_len,
                        height_px = thick_px,
                    }
                }

                _ = ui.push_box(ctx, {
                    id            = ui.id_from_int(ctx, "dock_sp_bar", sp_key),
                    flags         = { .Floating, .Draw_Background },
                    floating_rect = pill_rect,
                    style         = ui.Box_Style{
                        fill_color = grip_color,
                        radii_lp   = base.radii_all(1.5),
                    },
                })

            case .Dots:
                dot_px  := max(3.0 * scale, 2.0)
                step_px := 6.0 * scale
                cx      := sp.rect.x_px + sp.rect.width_px * 0.5
                cy      := sp.rect.y_px + sp.rect.height_px * 0.5
                for dot_idx in -1 ..= 1 {
                    off := f32(dot_idx) * step_px
                    dx  := cx - dot_px * 0.5 + (0 if is_vert else off)
                    dy  := cy - dot_px * 0.5 + (off if is_vert else 0)
                    _ = ui.push_box(ctx, {
                        id            = ui.id_from_int(ctx, "dock_sp_dot", (sp_key << 2) | (dot_idx + 1)),
                        flags         = { .Floating, .Draw_Background },
                        floating_rect = { dx, dy, dot_px, dot_px },
                        style         = ui.Box_Style{
                            fill_color = grip_color,
                            radii_lp   = base.radii_all(1.5),
                        },
                    })
                }

            case .Line_Inset:
                bar_px   := max(2.0 * scale, 1.0)
                inset_px := 12.0 * scale
                bar_rect := sp.rect
                if is_vert {
                    bar_rect.x_px     += (bar_rect.width_px - bar_px) * 0.5
                    bar_rect.width_px  = bar_px
                    trim               := min(inset_px, max(bar_rect.height_px * 0.25, 0))
                    bar_rect.y_px     += trim
                    bar_rect.height_px = max(bar_rect.height_px - trim * 2, 4.0)
                } else {
                    bar_rect.y_px     += (bar_rect.height_px - bar_px) * 0.5
                    bar_rect.height_px = bar_px
                    trim               := min(inset_px, max(bar_rect.width_px * 0.25, 0))
                    bar_rect.x_px     += trim
                    bar_rect.width_px  = max(bar_rect.width_px - trim * 2, 4.0)
                }
                _ = ui.push_box(ctx, {
                    id            = ui.id_from_int(ctx, "dock_sp_bar", sp_key),
                    flags         = { .Floating, .Draw_Background },
                    floating_rect = bar_rect,
                    style         = ui.Box_Style{
                        fill_color = theme.lime_line if sig.dragging else theme.edge2,
                        radii_lp   = base.radii_all(1.0),
                    },
                })
            }
        }
    }

    // 4. Tab dragging
    if dock.drag.active {
        src_valid := dock_valid_node(dock.drag.src_group) &&
            tree.nodes[dock.drag.src_group].kind == .Group &&
            dock.drag.src_tab >= 0 && dock.drag.src_tab < tree.nodes[dock.drag.src_group].tab_count

        if !src_valid {
            dock.drag = {}
        } else {
            src_tab_count := tree.nodes[dock.drag.src_group].tab_count
            target        := dock_hit_test_drop(
                dock, bounds, ctx.input.mouse_pos_px,
                dock.drag.src_group, dock.drag.src_tab, src_tab_count,
                gap_phys_px, scale,
            )

            // Alt+Tab releases the button too: a cancel, not a drop.
            if base.input_consume_key_press(ctx.events, .Escape) || ctx.input.focus_lost {
                dock.drag = {}
                changed   = true
            } else if .Left not_in ctx.input.mouse_down {
                if target.zone != .None {
                    _ = dock_place(
                        tree, dock.drag.src_group, dock.drag.src_tab,
                        target.target_group, target.zone, target.insert_index,
                    )
                }
                dock.drag = {}
                changed   = true
            } else {
                is_area_zone := target.zone != .None && target.zone != .Tab_Insert
                if is_area_zone {
                    if !dock.drag.preview_inited {
                        dock.drag.preview_rect   = target.preview_rect
                        dock.drag.preview_inited = true
                    } else {
                        _ = ui.anim_rect(ctx, &dock.drag.preview_rect, target.preview_rect, DOCK_PREVIEW_ANIM_SPEED)
                    }
                    _ = ui.anim_f32(ctx, &dock.drag.preview_alpha, 1.0, 24.0, 0.01)
                } else {
                    _ = ui.anim_f32(ctx, &dock.drag.preview_alpha, 0.0, 28.0, 0.01)
                    if dock.drag.preview_alpha <= 0.02 {
                        dock.drag.preview_inited = false
                    }
                }
                dock.drag.last_zone = target.zone

                // A. Preview
                if dock.drag.preview_alpha > 0.02 && dock.drag.preview_rect.width_px > 0 && dock.drag.preview_rect.height_px > 0 {
                    alpha_norm := clamp(dock.drag.preview_alpha, 0.0, 1.0)
                    _ = ui.push_box(ctx, {
                        id            = ui.id_from_string(ctx, "dock_drop_preview"),
                        flags         = { .Floating, .Draw_Background, .Draw_Border },
                        floating_rect = dock.drag.preview_rect,
                        style         = ui.Box_Style{
                            fill_color   = base.color_with_alpha(theme.lime, u8(f32(DOCK_PREVIEW_FILL_ALPHA) * alpha_norm)),
                            border_color = base.color_with_alpha(theme.lime_line, u8(255.0 * alpha_norm)),
                            borders_px   = base.borders_all(1),
                            radii_lp     = base.radii_all(theme.radius_panel_lp),
                        },
                    })
                }

                // B. The strip under the mouse opens a slot (drawn next frame by dock_group)
                info          := dock_find_view(dock, dock.drag.view_id)
                ghost_title   := info.title if info != nil else dock.drag.view_id
                ghost_font_lp := theme.text_lp[.Body]
                text_sz_px    := ui.measure_text(ctx, ghost_font_lp * scale, ghost_title, k.fonts[.Strong])
                if target.zone == .Tab_Insert || target.zone == .Center {
                    index := target.insert_index if target.zone == .Tab_Insert else tree.nodes[target.target_group].tab_count
                    if dock.drag.slot_group != target.target_group do dock.drag.slot_width_px = 0
                    if dock.drag.slot_group != target.target_group || dock.drag.slot_index != index do ui.request_redraw(ctx)
                    dock.drag.slot_group = target.target_group
                    dock.drag.slot_index = index
                    _ = ui.anim_f32(ctx, &dock.drag.slot_width_px, math.round(text_sz_px.x + 24.0 * scale), DOCK_PREVIEW_ANIM_SPEED)
                } else if dock.drag.slot_group != DOCK_NODE_NIL {
                    dock.drag.slot_group = DOCK_NODE_NIL
                    ui.request_redraw(ctx)
                }

                // C. Drop guide
                over_guide := false
                hovered    := dock_find_group_at(tree, ctx.input.mouse_pos_px, gap_phys_px * 0.75)
                if hovered != DOCK_NODE_NIL && (hovered != dock.drag.src_group || src_tab_count > 1) {
                    for zone in DOCK_PANE_ZONES {
                        if zone == .Center && hovered == dock.drag.src_group do continue
                        cell := dock_guide_cell_rect(tree.nodes[hovered].rect, zone, scale)
                        if cell.width_px <= 0 do continue
                        active     := target.zone == zone && target.target_group == hovered
                        over_guide ||= base.rect_contains(cell, ctx.input.mouse_pos_px)
                        dock_guide_cell(ctx, theme, cell, zone, active, scale)
                    }
                }
                if tree.maximized_group == DOCK_NODE_NIL && (dock_group_count(tree) > 1 || src_tab_count > 1) {
                    for zone in DOCK_OUTER_ZONES {
                        if !dock_outer_cell_in_reach(bounds, zone, ctx.input.mouse_pos_px, scale) do continue
                        cell       := dock_guide_cell_rect(bounds, zone, scale)
                        over_guide ||= base.rect_contains(cell, ctx.input.mouse_pos_px)
                        dock_guide_cell(ctx, theme, cell, zone, target.zone == zone, scale)
                    }
                }

                // D. The tab at the cursor, hidden where it covers the target
                ghost_w_px    := text_sz_px.x + 24.0 * scale
                ghost_h_px    := 28.0 * scale
                ghost_rect    := base.Rect{
                    x_px      = min(ctx.input.mouse_pos_px.x + 12.0 * scale, ctx.viewport_size_px.x - ghost_w_px - 4.0 * scale),
                    y_px      = ctx.input.mouse_pos_px.y + 8.0 * scale,
                    width_px  = ghost_w_px,
                    height_px = ghost_h_px,
                }

                if !over_guide && target.zone != .Tab_Insert do _ = ui.push_box(ctx, {
                    id            = ui.id_from_string(ctx, "dock_drag_ghost"),
                    flags         = { .Floating, .Draw_Background, .Draw_Border, .Draw_Shadow, .Draw_Text },
                    floating_rect = ghost_rect,
                    style         = ui.Box_Style{
                        fill_color       = theme.raised,
                        border_color     = theme.lime_line if target.zone != .None else theme.raised_lit,
                        borders_px       = base.borders_all(1),
                        radii_lp         = base.radii_all(theme.radius_popup_lp),
                        shadow_color     = theme.pop_shadow,
                        shadow_offset_lp = { 0, 6 },
                        shadow_blur_lp   = 18,
                        font_id          = k.fonts[.Strong],
                        font_size_lp     = ghost_font_lp,
                        text_centered    = true,
                        text_color       = theme.ink,
                    },
                    text          = ghost_title,
                })
            }
        }
    }

    // 5. Add-view popup
    if dock.add_popup_group != DOCK_NODE_NIL {
        grp_valid := dock_valid_node(dock.add_popup_group) && tree.nodes[dock.add_popup_group].kind == .Group
        if !grp_valid || dock.drag.active {
            dock.add_popup_group = DOCK_NODE_NIL
        } else {
            COLS      :: 3
            rows      := (dock.view_count + COLS - 1) / COLS
            col_w_px  := DOCK_ADD_POPUP_COL_WIDTH_LP * scale
            row_h_px  := 22.0 * scale
            pad_px    := 8.0 * scale
            header_px := 24.0 * scale
            pop_w_px  := col_w_px * COLS + pad_px * 2 + 8.0 * scale
            pop_h_px  := header_px + f32(rows) * row_h_px + pad_px * 2 + 6.0 * scale

            pop_rect := popup_rect(ctx, dock.add_popup_anchor, { pop_w_px, pop_h_px }, align = .End)

            if ui.overlay(ctx, pop_rect, {
                id     = "dock_add_popup",
                pad_lp = { 8, 8 },
                gap_lp = 4,
                style  = style_popover(theme),
                flags  = { .Clip_Children },
            }, modal = true) {
                mono(k, "ADD VIEW TO PANE", .Dim, theme.text_lp[.Caption])
                if ui.row(ctx, { id = "add_cols", width = ui.size_grow(), gap_lp = 4 }) {
                    for col in 0 ..< COLS {
                        if ui.col(ctx, { id_override = ui.id_from_int(ctx, "add_c", col), width = ui.size_grow(), gap_lp = 1 }) {
                            start := col * rows
                            end   := min(start + rows, dock.view_count)
                            for view_idx in start ..< end {
                                view_info := &dock.views[view_idx]
                                if dock_popup_item(k, ui.id_from_int(ctx, "add_v", view_idx), view_info.title, strong = view_info.is_doc).clicked {
                                    if dock_add_tab_index(tree, dock.add_popup_group, i16(view_idx)) {
                                        dock.pending_reveal_group = dock.add_popup_group
                                        changed = true
                                    }
                                    dock.add_popup_group = DOCK_NODE_NIL
                                }
                            }
                        }
                    }
                }
            }

            if popup_closes(ctx, pop_rect) {
                dock.add_popup_group = DOCK_NODE_NIL
                changed              = true
            }
        }
    }

    // 6. Settings popup: the app draws the content, the popup takes its height
    if dock.settings_popup_group != DOCK_NODE_NIL {
        settings_group := dock.settings_popup_group
        info:     ^Dock_View_Info
        tab_rect: base.Rect
        if dock_valid_node(settings_group) && tree.nodes[settings_group].kind == .Group && tree.nodes[settings_group].tab_count > 0 {
            active_tab := tree.nodes[settings_group].active_tab
            info        = dock_view_by_index(dock, tree.nodes[settings_group].tabs[active_tab])
            tab_rect    = dock.active_tab_rects[settings_group][active_tab]
        }
        if info == nil || !info.has_settings || on_draw_settings == nil || dock.drag.active {
            dock.settings_popup_group = DOCK_NODE_NIL
        } else {
            body_id := ui.id_from_string(ctx, fmt.tprintf("dock_settings_%s", info.id))
            _, body_px, _, is_measured := ui.scroll_info(ctx, body_id)

            pop_h_px := math.ceil(DOCK_SETTINGS_HEAD_H_LP * scale) + math.ceil(body_px.y)
            pop_rect := popup_rect(ctx, tab_rect, { DOCK_SETTINGS_POPUP_WIDTH_LP * scale, pop_h_px })
            if !is_measured {
                pop_rect.y_px = ctx.viewport_size_px.y // Out of sight for the frame that measures it
                ui.request_redraw(ctx)
            }

            closes := false
            if ui.overlay(ctx, pop_rect, { id = "dock_settings_popup", style = style_popover(theme), flags = { .Clip_Children } }, modal = true) {
                head_style := ui.Box_Style{ border_color = theme.menu_edge, borders_px = { 0, 0, 1, 0 } }
                if ui.row(ctx, { id = "head", width = ui.size_grow(), height = ui.size_lp(DOCK_SETTINGS_HEAD_H_LP), pad_lp = { 10, 0 }, cross_align = .Center, style = head_style }) {
                    heading(k, info.title, theme.text_lp[.Control])
                    spacer(k)
                    closes = icon_button(k, "close", .Close, { variant = .Ghost, size = .Sm }).clicked
                }
                if scroll_col(k, { id_override = body_id, width = ui.size_grow(), height = ui.size_grow() }) {
                    _, settings_changed := on_draw_settings(user_data, k, info.id, settings_group)
                    if settings_changed do changed = true
                }
            }

            // Last: a dropdown or field in there takes Escape first.
            if popup_closes(ctx, pop_rect) || closes {
                dock.settings_popup_group = DOCK_NODE_NIL
                changed                   = true
            }
        }
    }

    if changed {
        ui.request_redraw(ctx)
    }
    return changed
}
