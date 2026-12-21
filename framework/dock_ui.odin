package framework

import "core:fmt"

// =================================================================================================
// Dock Workspace UI Chrome (Groups, Tabs, Splitters, Animated Drag-Drop, & Add-View Popover)
// =================================================================================================

DOCK_DRAG_THRESHOLD_PX          :: f32(6.0)
DOCK_MIN_PANE_PX                :: f32(120.0)
DOCK_PREVIEW_ANIM_SPEED         :: f32(26.0)
DOCK_ADD_POPUP_COL_WIDTH_PX     :: f32(156.0)
DOCK_OVERFLOW_POPUP_MAX_H_PX    :: f32(320.0)

// Generic callback invoked by `kit_dock_group` to render any docked view's contents.
// Returns `handled = true` if the view drew itself (`false` falls back to metadata placeholder).
Dock_View_Draw_Proc :: #type proc(user_data: rawptr, k: UI_Kit, view_id: string, group_idx: i32) -> (handled: bool, changed: bool)

Dock_Tab_Overflow :: enum u8 {
    Scroll_And_Menu, // Default: wheel scroll + pinned '▾' tab-list dropdown when overflowing
    Scroll_Buttons,  // Wheel scroll + pinned '<' / '>' step buttons when overflowing
    Scroll_Only,     // Wheel scroll only (minimal chrome)
}

Dock_Tab_Close_Mode :: enum u8 {
    Always,          // Default: always show '×' on every tab
    Active_Or_Hover, // Cleaner (VS Code / Chrome style): show '×' on active or hovered tab
    Never,           // Hide '×' buttons (fixed-layout workspaces / dashboards)
}

Dock_Tab_Style :: enum u8 {
    Underline, // Default: 2 px accent underline on active tab
    Pill,      // Soft rounded pill behind active tab
    Folder,    // Classic attached folder-tab top/side border
}

Dock_Splitter_Style :: enum u8 {
    Pill_Centered, // Default: short 32x3 px rounded grip pill centered in gap (48 px + lime on drag)
    Pill_Cursor,   // Short 36x3 px pill anchored to cursor along the splitter axis
    Dots,          // 3-dot centered tactile grip (• • •)
    Line_Inset,    // Subtle 2 px line trimmed back from rounded island corners
}

Dock_UI_Flag :: enum u8 {
    Hide_Add_Button,
    Hide_Max_Button,
    Hide_Focus_Border,    // Default off -> focused pane gets calm `t.lit` border
    Highlight_Hover_Pane, // Default off -> opt-in subtle border lift on hovered pane
}
Dock_UI_Flags :: bit_set[Dock_UI_Flag; u8]

Dock_UI_Desc :: struct {
    tab_overflow:   Dock_Tab_Overflow,
    tab_close_mode: Dock_Tab_Close_Mode,
    tab_style:      Dock_Tab_Style,
    splitter_style: Dock_Splitter_Style,
    flags:          Dock_UI_Flags,
}

// Renders one docked tab group (surface + 30 px tab strip + close × + '+' + maximize + scrollable body).
kit_dock_group :: proc(
    k:            UI_Kit,
    dock:         ^Dock_State,
    group_idx:    i32,
    on_draw_view: Dock_View_Draw_Proc = nil,
    user_data:    rawptr              = nil,
    desc:         Dock_UI_Desc        = {},
) -> (changed: bool) {
    t     := k.theme
    tree  := &dock.active_tree
    group := &tree.nodes[group_idx]
    if group.kind != .Group || group.rect.width_px <= 0 || group.rect.height_px <= 0 do return false

    active_view_id := group.tabs[group.active_tab] if group.tab_count > 0 else ""
    active_info    := dock_find_view(dock, active_view_id)
    is_doc         := active_info != nil && active_info.is_doc
    is_focused     := tree.focused_group == group_idx
    is_maximized   := tree.maximized_group == group_idx
    can_close      := dock_total_tab_count(tree) > 1 && desc.tab_close_mode != .Never

    // Clicking anywhere inside an unfocused pane focuses it without stealing clicks from children.
    if !is_focused && !dock.drag.active && ui_pointer_allowed(k.ui) {
        min_px := [2]f32{ group.rect.x_px, group.rect.y_px }
        max_px := [2]f32{ group.rect.x_px + group.rect.width_px, group.rect.y_px + group.rect.height_px }
        if input_peek_mouse_press_in_rect(k.ui.events, k.ui.window, min_px, max_px) {
            tree.focused_group = group_idx
            is_focused         = true
            changed            = true
        }
    }

    pane_style := style_sheet(t) if is_doc else style_island(t)
    if is_focused && .Hide_Focus_Border not_in desc.flags {
        pane_style.border_color = t.lit
    } else if .Highlight_Hover_Pane in desc.flags && ui_pointer_allowed(k.ui) &&
              k.ui.input.mouse_window == k.ui.window &&
              ui_rect_contains(group.rect, k.ui.input.mouse_pos_px) {
        pane_style.border_color = t.edge2
    }

    close_tab_idx  := INDEX_NONE
    toggle_max     := false
    group_id_str   := fmt.tprintf("dock_grp_%d", group_idx)

    if ui_floating_col(k.ui, { id = group_id_str, floating_rect = group.rect, style = pane_style, flags = { .Clip_Children } }) {
        // 30 px tab strip with --hair bottom hairline
        strip_style := UI_Box_Style{
            borders_px   = { 0, 0, 1, 0 },
            border_color = t.hair,
        }
        if ui_row(k.ui, { id = "tabs", width = size_grow(), height = size_px(30), pad_px = { 4, 0 }, gap_px = 4, cross_align = .Center, style = strip_style, flags = { .Clip_Children } }) {
            scale          := k.ui.dpi_scale
            tabs_scroll_id := ui_id_from_string(k.ui, "tabs_scroll")
            tabs_clip_rect, has_clip := ui_last_rect(k.ui, tabs_scroll_id)
            scroll_off_2d, content_2d, view_2d, has_scroll := ui_scroll_info(k.ui, tabs_scroll_id)
            scroll_off       := scroll_off_2d.x
            content_w        := content_2d.x
            view_w           := view_2d.x
            is_overflowing   := has_scroll && content_w > view_w + 1.0
            can_scroll_left  := is_overflowing && scroll_off > 1.0
            can_scroll_right := is_overflowing && (scroll_off + view_w) < (content_w - 1.0)

            // Left: clipped horizontally-scrollable tab strip (takes all remaining width; never crowds actions).
            if ui_scroll_row(k.ui, { id = "tabs_scroll", width = size_grow(), height = size_px(30), gap_px = 2, cross_align = .Center }) {
                for ti in 0 ..< group.tab_count {
                    view_id   := group.tabs[ti]
                    info      := dock_find_view(dock, view_id)
                    title     := info.title if info != nil else view_id
                    is_active := ti == group.active_tab

                    tab_row_h_px    := f32(30)
                    tab_frame_style := UI_Box_Style{}
                    if is_active {
                        switch desc.tab_style {
                        case .Underline:
                            tab_frame_style.borders_px   = { 0, 0, 2, 0 }
                            tab_frame_style.border_color = t.lime_line if is_focused else t.dim
                        case .Pill:
                            tab_row_h_px                   = 24
                            tab_frame_style.fill_color     = t.face1
                            tab_frame_style.fill_color_end = t.face2
                            tab_frame_style.grad_stop      = 1.0
                            tab_frame_style.borders_px     = borders_all(1)
                            tab_frame_style.border_color   = t.lime_line if is_focused else t.edge2
                            tab_frame_style.radii_px       = radii_all(5)
                        case .Folder:
                            tab_frame_style.fill_color   = t.sheet if is_doc else t.isle
                            tab_frame_style.borders_px   = { 1, 1, 0, 1 }
                            tab_frame_style.border_color = t.lit if is_focused else t.edge2
                            tab_frame_style.radii_px     = { 5, 5, 0, 0 }
                        }
                    }

                    // Cache last-frame clipped hit rect for safe .Tab_Insert hit-testing (computed by ui_layout_solve).
                    tab_row_id_str := fmt.tprintf("tab_row_%d_%d_%s", group_idx, ti, view_id)
                    tab_row_id     := ui_id_from_string(k.ui, tab_row_id_str)
                    tab_row_rect, has_tab_row := ui_last_rect(k.ui, tab_row_id)
                    tab_hit_rect, has_tab_hit := ui_last_hit_rect(k.ui, tab_row_id)
                    dock.active_tab_rects[group_idx][ti] = tab_hit_rect if has_tab_hit else {}

                    // Auto-scroll active tab into view when requested (e.g., '+' add or '▾' jump).
                    if is_active && dock.pending_reveal_group == group_idx && has_clip && has_scroll {
                        if has_tab_row && tab_row_rect.width_px > 0 {
                            pad_reveal := 4.0 * scale
                            if tab_row_rect.x_px < tabs_clip_rect.x_px {
                                ui_scroll_set_x(k.ui, tabs_scroll_id, scroll_off - (tabs_clip_rect.x_px - tab_row_rect.x_px) - pad_reveal)
                            } else if tab_row_rect.x_px + tab_row_rect.width_px > tabs_clip_rect.x_px + tabs_clip_rect.width_px {
                                over := (tab_row_rect.x_px + tab_row_rect.width_px) - (tabs_clip_rect.x_px + tabs_clip_rect.width_px)
                                ui_scroll_set_x(k.ui, tabs_scroll_id, scroll_off + over + pad_reveal)
                            }
                            dock.pending_reveal_group = DOCK_NODE_NIL
                        } else {
                            // Newly added tab has no cached rect yet; wait 1 layout frame so we scroll accurately.
                            ui_request_redraw(k.ui)
                        }
                    }

                    tab_row_hovered := has_tab_hit && tab_hit_rect.width_px > 0 && ui_pointer_allowed(k.ui) &&
                        k.ui.input.mouse_window == k.ui.window &&
                        ui_rect_contains(tab_hit_rect, k.ui.input.mouse_pos_px)

                    // Outer tab frame holds sibling label + close button so click rects never overlap.
                    if ui_row(k.ui, {
                        id          = tab_row_id_str,
                        height      = size_px(tab_row_h_px),
                        pad_px      = { 2, 0 },
                        gap_px      = 2,
                        cross_align = .Center,
                        style       = tab_frame_style,
                    }) {
                        tab_flags := UI_Box_Flags{ .Clickable, .Draggable, .Draw_Text }
                        tab_id    := ui_id_from_string(k.ui, fmt.tprintf("%s###tab_%d_%d_%s", title, group_idx, ti, view_id))
                        tab_sig   := ui_interact(k.ui, tab_id, tab_flags)
                        if tab_sig.pressed {
                            group.active_tab   = ti
                            tree.focused_group = group_idx
                            changed            = true
                        }
                        if tab_sig.dragging && !dock.drag.active {
                            threshold_px := DOCK_DRAG_THRESHOLD_PX * k.ui.dpi_scale
                            dx           := tab_sig.drag_total_px.x
                            dy           := tab_sig.drag_total_px.y
                            if dx * dx + dy * dy >= threshold_px * threshold_px {
                                dock.drag = Dock_Drag_State{
                                    active    = true,
                                    src_group = group_idx,
                                    src_tab   = ti,
                                    view_id   = view_id,
                                }
                                changed = true
                            }
                        }

                        is_being_dragged := dock.drag.active && dock.drag.src_group == group_idx && dock.drag.src_tab == ti
                        tab_text_color   := t.faint if is_being_dragged else (t.ink if (is_active || tab_sig.hovered) else t.dim)

                        _ = ui_push_box(k.ui, UI_Box{
                            id     = tab_id,
                            flags  = tab_flags,
                            size   = { size_fit(), size_px(28) },
                            pad_px = { 6, 0 },
                            style  = UI_Box_Style{
                                font_id       = .Sans_500 if is_active else .Sans_400,
                                font_size_px  = 12.5,
                                text_centered = true,
                                text_color    = tab_text_color,
                            },
                            text   = title,
                        })

                        if can_close {
                            show_close  := desc.tab_close_mode == .Always || is_active || tab_row_hovered
                            close_flags := UI_Box_Flags{ .Clickable, .Draw_Text } if show_close else UI_Box_Flags{}
                            close_id    := ui_id_from_string(k.ui, fmt.tprintf("tab_x_%d_%d_%s", group_idx, ti, view_id))
                            close_sig   := ui_interact(k.ui, close_id, close_flags) if show_close else {}
                            if close_sig.clicked {
                                close_tab_idx = ti
                            }

                            close_style := UI_Box_Style{
                                font_id       = .Sans_500,
                                font_size_px  = 12.0,
                                text_centered = true,
                                text_color    = t.ink if close_sig.hovered else t.dim,
                                radii_px      = radii_all(4),
                            }
                            if close_sig.hovered && show_close {
                                close_flags += { .Draw_Background }
                                close_style.fill_color = t.face2
                            }

                            // Reserve stable 18 px slot even when hidden in Active_Or_Hover so tabs never jitter.
                            _ = ui_push_box(k.ui, UI_Box{
                                id    = close_id,
                                flags = close_flags,
                                size  = { size_px(18), size_px(18) },
                                style = close_style,
                                text  = "×" if show_close else "",
                            })
                        }
                    }
                }
            }

            // Subtle 1 px edge ticks when hidden tabs lie off the left or right of `tabs_scroll`.
            if has_clip && (can_scroll_left || can_scroll_right) {
                tick_y := tabs_clip_rect.y_px + 6.0 * scale
                tick_h := max(tabs_clip_rect.height_px - 12.0 * scale, 4.0)
                if can_scroll_left {
                    _ = ui_push_box(k.ui, UI_Box{
                        id            = ui_id_from_string(k.ui, fmt.tprintf("dock_ovf_l_%d", group_idx)),
                        flags         = { .Floating, .Draw_Background },
                        floating_rect = { tabs_clip_rect.x_px, tick_y, max(1.0 * scale, 1.0), tick_h },
                        style         = UI_Box_Style{ fill_color = t.lit },
                    })
                }
                if can_scroll_right {
                    _ = ui_push_box(k.ui, UI_Box{
                        id            = ui_id_from_string(k.ui, fmt.tprintf("dock_ovf_r_%d", group_idx)),
                        flags         = { .Floating, .Draw_Background },
                        floating_rect = { tabs_clip_rect.x_px + tabs_clip_rect.width_px - max(1.0 * scale, 1.0), tick_y, max(1.0 * scale, 1.0), tick_h },
                        style         = UI_Box_Style{ fill_color = t.lit },
                    })
                }
            }

            // Right: conditional overflow control ('▾' tab-list menu or '<'/'>' step buttons).
            if is_overflowing {
                switch desc.tab_overflow {
                case .Scroll_And_Menu:
                    ovf_open  := dock.overflow_popup_group == group_idx
                    ovf_flags := UI_Box_Flags{ .Clickable, .Draw_Text }
                    ovf_id    := ui_id_from_string(k.ui, fmt.tprintf("dock_ovf_%d", group_idx))
                    ovf_sig   := ui_interact(k.ui, ovf_id, ovf_flags)
                    if ovf_sig.clicked {
                        if ovf_open {
                            dock.overflow_popup_group = DOCK_NODE_NIL
                        } else {
                            dock.add_popup_group          = DOCK_NODE_NIL
                            dock.overflow_popup_group     = group_idx
                            dock.overflow_popup_anchor_px = { ovf_sig.rect.x_px + ovf_sig.rect.width_px, ovf_sig.rect.y_px + ovf_sig.rect.height_px }
                        }
                        changed = true
                    }

                    ovf_style := UI_Box_Style{
                        font_id       = .Sans_500,
                        font_size_px  = 11.5,
                        text_centered = true,
                        text_color    = t.lime_line if ovf_open else (t.ink if ovf_sig.hovered else t.ink2),
                        radii_px      = radii_all(4),
                    }
                    if ovf_sig.hovered || ovf_open {
                        ovf_flags += { .Draw_Background }
                        ovf_style.fill_color = t.face2
                    }
                    _ = ui_push_box(k.ui, UI_Box{
                        id    = ovf_id,
                        flags = ovf_flags,
                        size  = { size_px(20), size_px(20) },
                        style = ovf_style,
                        text  = "▾",
                    })

                case .Scroll_Buttons:
                    step_px := max(view_w * 0.55, 80.0 * scale)

                    left_flags := UI_Box_Flags{ .Draw_Text } | ({ .Clickable } if can_scroll_left else {})
                    left_id    := ui_id_from_string(k.ui, fmt.tprintf("dock_scrl_l_%d", group_idx))
                    left_sig   := ui_interact(k.ui, left_id, left_flags) if can_scroll_left else {}
                    if left_sig.clicked {
                        ui_scroll_set_x(k.ui, tabs_scroll_id, scroll_off - step_px)
                        changed = true
                    }
                    left_style := UI_Box_Style{
                        font_id       = .Sans_500,
                        font_size_px  = 12.0,
                        text_centered = true,
                        text_color    = t.faint if !can_scroll_left else (t.ink if left_sig.hovered else t.dim),
                        radii_px      = radii_all(4),
                    }
                    if left_sig.hovered && can_scroll_left {
                        left_flags += { .Draw_Background }
                        left_style.fill_color = t.face2
                    }
                    _ = ui_push_box(k.ui, UI_Box{
                        id    = left_id,
                        flags = left_flags,
                        size  = { size_px(18), size_px(20) },
                        style = left_style,
                        text  = "<",
                    })

                    right_flags := UI_Box_Flags{ .Draw_Text } | ({ .Clickable } if can_scroll_right else {})
                    right_id    := ui_id_from_string(k.ui, fmt.tprintf("dock_scrl_r_%d", group_idx))
                    right_sig   := ui_interact(k.ui, right_id, right_flags) if can_scroll_right else {}
                    if right_sig.clicked {
                        ui_scroll_set_x(k.ui, tabs_scroll_id, scroll_off + step_px)
                        changed = true
                    }
                    right_style := UI_Box_Style{
                        font_id       = .Sans_500,
                        font_size_px  = 12.0,
                        text_centered = true,
                        text_color    = t.faint if !can_scroll_right else (t.ink if right_sig.hovered else t.dim),
                        radii_px      = radii_all(4),
                    }
                    if right_sig.hovered && can_scroll_right {
                        right_flags += { .Draw_Background }
                        right_style.fill_color = t.face2
                    }
                    _ = ui_push_box(k.ui, UI_Box{
                        id    = right_id,
                        flags = right_flags,
                        size  = { size_px(18), size_px(20) },
                        style = right_style,
                        text  = ">",
                    })

                case .Scroll_Only:
                }
            }

            // Right: always-pinned actions ('+' and Maximize stay reachable regardless of tab overflow).
            if .Hide_Add_Button not_in desc.flags {
                add_open  := dock.add_popup_group == group_idx
                add_flags := UI_Box_Flags{ .Clickable, .Draw_Text }
                add_id    := ui_id_from_string(k.ui, fmt.tprintf("dock_add_%d", group_idx))
                add_sig   := ui_interact(k.ui, add_id, add_flags)
                if add_sig.clicked {
                    if add_open {
                        dock.add_popup_group = DOCK_NODE_NIL
                    } else {
                        dock.overflow_popup_group = DOCK_NODE_NIL
                        dock.add_popup_group      = group_idx
                        dock.add_popup_anchor_px  = { add_sig.rect.x_px + add_sig.rect.width_px, add_sig.rect.y_px + add_sig.rect.height_px }
                    }
                    changed = true
                }

                add_style := UI_Box_Style{
                    font_id       = .Sans_500,
                    font_size_px  = 13.5,
                    text_centered = true,
                    text_color    = t.lime_line if add_open else (t.ink if add_sig.hovered else t.dim),
                    radii_px      = radii_all(4),
                }
                if add_sig.hovered || add_open {
                    add_flags += { .Draw_Background }
                    add_style.fill_color = t.face2
                }
                _ = ui_push_box(k.ui, UI_Box{
                    id    = add_id,
                    flags = add_flags,
                    size  = { size_px(22), size_px(20) },
                    style = add_style,
                    text  = "+",
                })
            }

            if .Hide_Max_Button not_in desc.flags {
                max_id_str := fmt.tprintf("dock_max_%d", group_idx)
                max_flags  := UI_Box_Flags{ .Clickable }
                max_id     := ui_id_from_string(k.ui, max_id_str)
                max_sig    := ui_interact(k.ui, max_id, max_flags)
                if max_sig.clicked {
                    toggle_max = true
                }

                max_btn_style := UI_Box_Style{ radii_px = radii_all(4) }
                if max_sig.hovered || is_maximized {
                    max_btn_style.fill_color = t.face2
                }
                if ui_row(k.ui, {
                    id          = max_id_str,
                    width       = size_px(22),
                    height      = size_px(20),
                    pad_px      = { 6, 0 },
                    cross_align = .Center,
                    flags       = max_flags,
                    style       = max_btn_style,
                }) {
                    icon_color := t.lime_line if is_maximized else (t.ink if max_sig.hovered else t.dim)
                    _ = ui_push_box(k.ui, UI_Box{
                        id    = ui_id_from_string(k.ui, fmt.tprintf("dock_max_ico_%d", group_idx)),
                        flags = { .Draw_Border } | ({ .Draw_Background } if is_maximized else {}),
                        size  = { size_px(9), size_px(9) },
                        style = UI_Box_Style{
                            fill_color   = t.sel2 if is_maximized else 0,
                            border_color = icon_color,
                            borders_px   = { 2, 1, 1, 1 },
                            radii_px     = radii_all(1.5),
                        },
                    })
                }
            }
        }

        // Scrollable pane body (dispatches to app's `on_draw_view`, falling back to metadata header).
        if kit_scroll_col(k, { id = "body", width = size_grow(), height = size_grow(), pad_px = { 12, 10 }, gap_px = 8 }) {
            handled := false
            if on_draw_view != nil && len(active_view_id) > 0 {
                view_changed: bool
                handled, view_changed = on_draw_view(user_data, k, active_view_id, group_idx)
                if view_changed do changed = true
            }
            if !handled {
                if active_info != nil {
                    kit_heading(k, active_info.title, 13.0)
                    meta := k
                    meta.font         = .Mono_400
                    meta.font_size_px = 11.5
                    kit_paragraph_f(
                        meta,
                        "%s  ·  %s  ·  %s",
                        active_info.id, active_info.group, "document" if active_info.is_doc else "tool",
                        tone = .Dim,
                    )
                } else {
                    kit_label(k, "(empty group)", .Dim)
                }
            }
        }
    }

    // Apply structural tree mutations after UI emission so iteration stays clean.
    if close_tab_idx >= 0 {
        if dock_close_tab(tree, group_idx, close_tab_idx) {
            changed = true
        }
    } else if toggle_max {
        dock_toggle_maximize(tree, group_idx)
        changed = true
    }

    if changed {
        ui_request_redraw(k.ui)
    }
    return changed
}

// Draws one centered outer-workspace edge pill with a crisp mini-edge vector glyph inside.
@(private = "file")
kit_draw_outer_drop_pill :: proc(
    ui:     ^UI_State,
    t:      ^UI_Theme,
    rect:   UI_Rect,
    zone:   Dock_Drop_Zone,
    active: bool,
    scale:  f32,
) {
    bg     := t.sel2 if active else t.raised
    border := t.lime_line if active else t.raised_lit
    accent := t.lime_line if active else t.dim

    _ = ui_push_box(ui, UI_Box{
        id            = ui_id_from_string(ui, fmt.tprintf("dock_drop_btn_%d", int(zone))),
        flags         = { .Floating, .Draw_Background, .Draw_Border, .Draw_Shadow },
        floating_rect = rect,
        style         = UI_Box_Style{
            fill_color       = bg,
            border_color     = border,
            borders_px       = borders_all(max(1.5 * scale, 1.0) if active else 1.0),
            radii_px         = radii_all(5),
            shadow_color     = t.pop_shadow,
            shadow_offset_px = { 0, 4 },
            shadow_blur_px   = 12,
        },
    })

    pad  := 6.0 * scale
    in_r := UI_Rect{
        rect.x_px + pad,
        rect.y_px + pad,
        max(rect.width_px - pad * 2, 2),
        max(rect.height_px - pad * 2, 2),
    }
    glyph := in_r
    #partial switch zone {
    case .Outer_Left:
        glyph = { in_r.x_px, in_r.y_px, max(in_r.width_px * 0.45, 3 * scale), in_r.height_px }
    case .Outer_Right:
        w := max(in_r.width_px * 0.45, 3 * scale)
        glyph = { in_r.x_px + in_r.width_px - w, in_r.y_px, w, in_r.height_px }
    case .Outer_Top:
        glyph = { in_r.x_px, in_r.y_px, in_r.width_px, max(in_r.height_px * 0.45, 3 * scale) }
    case .Outer_Bottom:
        h := max(in_r.height_px * 0.45, 3 * scale)
        glyph = { in_r.x_px, in_r.y_px + in_r.height_px - h, in_r.width_px, h }
    }

    _ = ui_push_box(ui, UI_Box{
        id            = ui_id_from_string(ui, fmt.tprintf("dock_drop_ico_%d", int(zone))),
        flags         = { .Floating, .Draw_Background },
        floating_rect = glyph,
        style         = UI_Box_Style{
            fill_color = accent,
            radii_px   = radii_all(1.5),
        },
    })
}

// Solves the headless Dock_Tree into `bounds`, handles 0-lag splitter dragging, renders all visible
// groups, handles animated tab drag-and-drop, and renders the "+" Add-View popover.
kit_dock_workspace :: proc(
    k:            UI_Kit,
    dock:         ^Dock_State,
    bounds:       UI_Rect,
    gap_phys_px:  f32,
    on_draw_view: Dock_View_Draw_Proc = nil,
    user_data:    rawptr              = nil,
    desc:         Dock_UI_Desc        = {},
) -> (changed: bool) {
    t     := k.theme
    ui    := k.ui
    tree  := &dock.active_tree
    scale := ui.dpi_scale

    dock_solve_rects(tree, bounds, gap_phys_px)

    // 1. Splitter interaction BEFORE rendering groups so dragged panes track cursor with 0-frame lag.
    splitter_sigs: [DOCK_SPLITTER_MAX]UI_Signal
    splitter_moved := false
    min_pane_px    := DOCK_MIN_PANE_PX * scale

    if !dock.drag.active {
        for si in 0 ..< tree.splitter_count {
            sp    := tree.splitters[si]
            sp_id := ui_id_from_string(ui, fmt.tprintf("dock_sp_%d_%d", sp.split_node, sp.left_child_pos))
            sig   := ui_interact(ui, sp_id, { .Clickable, .Draggable, .Floating })
            splitter_sigs[si] = sig

            if sig.hovered || sig.dragging {
                ui.desired_cursor = .Resize_EW if sp.axis == .Row else .Resize_NS
            }

            if sig.dragging {
                cursor_axis := ui.input.mouse_pos_px.x if sp.axis == .Row else ui.input.mouse_pos_px.y
                if dock_resize_splitter_to_cursor(tree, si, cursor_axis, gap_phys_px, min_pane_px) {
                    splitter_moved = true
                    changed        = true
                }
            }
        }
    }

    if splitter_moved {
        dock_solve_rects(tree, bounds, gap_phys_px)
    }

    // 2. Render every live visible dock group.
    for node_idx := i32(1); int(node_idx) < DOCK_NODE_CAPACITY; node_idx += 1 {
        if tree.nodes[node_idx].kind == .Group {
            if kit_dock_group(k, dock, node_idx, on_draw_view, user_data, desc) {
                changed = true
            }
        }
    }

    // 3. Emit floating splitter hitboxes (with a generous 8 logical px grab strip) + styled grip handle.
    hit_min_px := max(gap_phys_px, 8.0 * scale)
    for si in 0 ..< tree.splitter_count {
        sp    := tree.splitters[si]
        sig   := splitter_sigs[si]
        sp_id := ui_id_from_string(ui, fmt.tprintf("dock_sp_%d_%d", sp.split_node, sp.left_child_pos))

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

        _ = ui_push_box(ui, UI_Box{
            id            = sp_id,
            flags         = { .Clickable, .Draggable, .Floating },
            floating_rect = hit_rect,
        })

        if !dock.drag.active && (sig.hovered || sig.dragging) {
            grip_color := t.lime_line if sig.dragging else t.lit
            is_vert    := sp.axis == .Row // Row split separates left/right panes with a vertical bar

            switch desc.splitter_style {
            case .Pill_Centered, .Pill_Cursor:
                thick_px  := max(3.0 * scale, 2.0)
                target_l  := (48.0 if sig.dragging else (36.0 if desc.splitter_style == .Pill_Cursor else 32.0)) * scale
                margin_px := 14.0 * scale
                span_px   := sp.rect.height_px if is_vert else sp.rect.width_px
                pill_len  := min(target_l, max(span_px - margin_px * 2, 8.0 * scale))

                pill_rect: UI_Rect
                if is_vert {
                    cy := sp.rect.y_px + sp.rect.height_px * 0.5
                    if desc.splitter_style == .Pill_Cursor {
                        min_cy := sp.rect.y_px + pill_len * 0.5 + margin_px
                        max_cy := sp.rect.y_px + sp.rect.height_px - pill_len * 0.5 - margin_px
                        cy = clamp(ui.input.mouse_pos_px.y, min(min_cy, max_cy), max(min_cy, max_cy))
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
                        cx = clamp(ui.input.mouse_pos_px.x, min(min_cx, max_cx), max(min_cx, max_cx))
                    }
                    pill_rect = {
                        x_px      = cx - pill_len * 0.5,
                        y_px      = sp.rect.y_px + (sp.rect.height_px - thick_px) * 0.5,
                        width_px  = pill_len,
                        height_px = thick_px,
                    }
                }

                _ = ui_push_box(ui, UI_Box{
                    id            = ui_id_from_string(ui, fmt.tprintf("dock_sp_bar_%d_%d", sp.split_node, sp.left_child_pos)),
                    flags         = { .Floating, .Draw_Background },
                    floating_rect = pill_rect,
                    style         = UI_Box_Style{
                        fill_color = grip_color,
                        radii_px   = radii_all(1.5),
                    },
                })

            case .Dots:
                dot_px  := max(3.0 * scale, 2.0)
                step_px := 6.0 * scale
                cx      := sp.rect.x_px + sp.rect.width_px * 0.5
                cy      := sp.rect.y_px + sp.rect.height_px * 0.5
                for di in -1 ..= 1 {
                    off := f32(di) * step_px
                    dx  := cx - dot_px * 0.5 + (0 if is_vert else off)
                    dy  := cy - dot_px * 0.5 + (off if is_vert else 0)
                    _ = ui_push_box(ui, UI_Box{
                        id            = ui_id_from_string(ui, fmt.tprintf("dock_sp_dot_%d_%d_%d", sp.split_node, sp.left_child_pos, di + 1)),
                        flags         = { .Floating, .Draw_Background },
                        floating_rect = { dx, dy, dot_px, dot_px },
                        style         = UI_Box_Style{
                            fill_color = grip_color,
                            radii_px   = radii_all(1.5),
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
                _ = ui_push_box(ui, UI_Box{
                    id            = ui_id_from_string(ui, fmt.tprintf("dock_sp_bar_%d_%d", sp.split_node, sp.left_child_pos)),
                    flags         = { .Floating, .Draw_Background },
                    floating_rect = bar_rect,
                    style         = UI_Box_Style{
                        fill_color = t.lime_line if sig.dragging else t.edge2,
                        radii_px   = radii_all(1.0),
                    },
                })
            }
        }
    }

    // 4. Active tab drag-and-drop: animated preview + outer edge pills + ghost + release commit.
    if dock.drag.active {
        src_valid := dock_valid_node(dock.drag.src_group) &&
            tree.nodes[dock.drag.src_group].kind == .Group &&
            dock.drag.src_tab >= 0 && dock.drag.src_tab < tree.nodes[dock.drag.src_group].tab_count

        if !src_valid {
            dock.drag = {}
        } else {
            src_tab_count := tree.nodes[dock.drag.src_group].tab_count
            target        := dock_hit_test_drop(
                dock, bounds, ui.input.mouse_pos_px,
                dock.drag.src_group, dock.drag.src_tab, src_tab_count,
                gap_phys_px, scale,
            )

            if input_consume_key_press(ui.events, .Escape) {
                dock.drag = {}
                changed   = true
            } else if .Left not_in ui.input.mouse_down {
                if target.zone != .None {
                    _ = dock_place(
                        tree, dock.drag.src_group, dock.drag.src_tab,
                        target.target_group, target.zone, target.insert_index,
                    )
                }
                dock.drag = {}
                changed   = true
            } else {
                // Smoothly animate area drop preview rect & opacity (idle-safe via ui_anim_*).
                is_area_zone := target.zone != .None && target.zone != .Tab_Insert
                if is_area_zone {
                    if !dock.drag.preview_inited {
                        dock.drag.preview_rect   = target.preview_rect
                        dock.drag.preview_inited = true
                    } else {
                        _ = ui_anim_rect(ui, &dock.drag.preview_rect, target.preview_rect, DOCK_PREVIEW_ANIM_SPEED)
                    }
                    _ = ui_anim_f32(ui, &dock.drag.preview_alpha, 1.0, 24.0, 0.01)
                } else {
                    _ = ui_anim_f32(ui, &dock.drag.preview_alpha, 0.0, 28.0, 0.01)
                    if dock.drag.preview_alpha <= 0.02 {
                        dock.drag.preview_inited = false
                    }
                }
                dock.drag.last_zone = target.zone

                // A. Translucent animated area preview rect
                if dock.drag.preview_alpha > 0.02 && dock.drag.preview_rect.width_px > 0 && dock.drag.preview_rect.height_px > 0 {
                    a := clamp(dock.drag.preview_alpha, 0.0, 1.0)
                    _ = ui_push_box(ui, UI_Box{
                        id            = ui_id_from_string(ui, "dock_drop_preview"),
                        flags         = { .Floating, .Draw_Background, .Draw_Border },
                        floating_rect = dock.drag.preview_rect,
                        style         = UI_Box_Style{
                            fill_color   = color_with_alpha(t.lime_line, u8(48.0 * a)),
                            border_color = color_with_alpha(t.lime_line, u8(255.0 * a)),
                            borders_px   = borders_all(max(2.0 * scale, 1.0)),
                            radii_px     = radii_all(t.radius_panel_px),
                        },
                    })
                }

                // B. Crisp vertical insertion bar when hovering any tab strip (`.Tab_Insert`)
                if target.zone == .Tab_Insert {
                    _ = ui_push_box(ui, UI_Box{
                        id            = ui_id_from_string(ui, "dock_tab_insert_bar"),
                        flags         = { .Floating, .Draw_Background },
                        floating_rect = target.preview_rect,
                        style         = UI_Box_Style{
                            fill_color = t.lime_line,
                            radii_px   = radii_all(1.5),
                        },
                    })
                }

                // C. 4 centered outer-workspace edge pills
                can_outer := tree.maximized_group == DOCK_NODE_NIL && (dock_group_count(tree) > 1 || src_tab_count > 1)
                if can_outer {
                    outer_zones := [4]Dock_Drop_Zone{ .Outer_Left, .Outer_Right, .Outer_Top, .Outer_Bottom }
                    for oz in outer_zones {
                        pill := dock_outer_pill_rect(bounds, oz, scale)
                        kit_draw_outer_drop_pill(ui, t, pill, oz, target.zone == oz, scale)
                    }
                }

                // D. Floating raised tab ghost pill tracking the cursor
                info          := dock_find_view(dock, dock.drag.view_id)
                ghost_title   := info.title if info != nil else dock.drag.view_id
                ghost_font_px := f32(12.5)
                text_sz_px    := text_measure(ghost_font_px * scale, ghost_title, .Sans_500)
                ghost_w_px    := text_sz_px.x + 24.0 * scale
                ghost_h_px    := 28.0 * scale
                ghost_rect    := UI_Rect{
                    x_px      = ui.input.mouse_pos_px.x + 12.0 * scale,
                    y_px      = ui.input.mouse_pos_px.y - ghost_h_px * 0.5,
                    width_px  = ghost_w_px,
                    height_px = ghost_h_px,
                }

                _ = ui_push_box(ui, UI_Box{
                    id            = ui_id_from_string(ui, "dock_drag_ghost"),
                    flags         = { .Floating, .Draw_Background, .Draw_Border, .Draw_Shadow, .Draw_Text },
                    floating_rect = ghost_rect,
                    style         = UI_Box_Style{
                        fill_color       = t.raised,
                        border_color     = t.lime_line if target.zone != .None else t.raised_lit,
                        borders_px       = borders_all(1),
                        radii_px         = radii_all(6),
                        shadow_color     = t.pop_shadow,
                        shadow_offset_px = { 0, 6 },
                        shadow_blur_px   = 18,
                        font_id          = .Sans_500,
                        font_size_px     = ghost_font_px,
                        text_centered    = true,
                        text_color       = t.ink,
                    },
                    text          = ghost_title,
                })
            }
        }
    }

    // 5. Raised "+" Add-View catalogue popover (3-column compact grid, clamped to viewport).
    if dock.add_popup_group != DOCK_NODE_NIL {
        grp_valid := dock_valid_node(dock.add_popup_group) && tree.nodes[dock.add_popup_group].kind == .Group
        if !grp_valid || dock.drag.active {
            dock.add_popup_group = DOCK_NODE_NIL
        } else if input_consume_key_press(ui.events, .Escape) {
            dock.add_popup_group = DOCK_NODE_NIL
            changed              = true
        } else {
            COLS      :: 3
            rows      := (dock.view_count + COLS - 1) / COLS
            col_w_px  := DOCK_ADD_POPUP_COL_WIDTH_PX * scale
            row_h_px  := 22.0 * scale
            pad_px    := 8.0 * scale
            header_px := 24.0 * scale
            pop_w_px  := col_w_px * COLS + pad_px * 2 + 8.0 * scale
            pop_h_px  := header_px + f32(rows) * row_h_px + pad_px * 2 + 6.0 * scale

            pop_x := clamp(dock.add_popup_anchor_px.x - pop_w_px, 8.0 * scale, max(ui.viewport_size_px.x - pop_w_px - 8.0 * scale, 8.0 * scale))
            pop_y := clamp(dock.add_popup_anchor_px.y + 4.0 * scale, 8.0 * scale, max(ui.viewport_size_px.y - pop_h_px - 8.0 * scale, 8.0 * scale))
            pop_rect := UI_Rect{ pop_x, pop_y, pop_w_px, pop_h_px }

            pop_style := UI_Box_Style{
                fill_color       = t.menu,
                border_color     = t.menu_edge,
                borders_px       = borders_all(1),
                radii_px         = radii_all(8),
                shadow_color     = t.pop_shadow,
                shadow_offset_px = { 0, 10 },
                shadow_blur_px   = 26,
            }

            if ui_overlay(ui, {
                id            = "dock_add_popup",
                floating_rect = pop_rect,
                pad_px        = { 8, 8 },
                gap_px        = 4,
                style         = pop_style,
                flags         = { .Clip_Children },
            }, modal = true) {
                kit_mono(k, "ADD VIEW TO PANE", .Dim, 10.5)
                if ui_row(ui, { id = "add_cols", width = size_grow(), gap_px = 4 }) {
                    for col in 0 ..< COLS {
                        if ui_col(ui, { id = fmt.tprintf("add_c_%d", col), width = size_grow(), gap_px = 1 }) {
                            start := col * rows
                            end   := min(start + rows, dock.view_count)
                            for vi in start ..< end {
                                v := &dock.views[vi]
                                item_flags := UI_Box_Flags{ .Clickable, .Draw_Text }
                                item_id    := ui_id_from_string(ui, fmt.tprintf("add_v_%s", v.id))
                                item_sig   := ui_interact(ui, item_id, item_flags)
                                if item_sig.clicked {
                                    if dock_add_tab(tree, dock.add_popup_group, v.id) {
                                        dock.pending_reveal_group = dock.add_popup_group
                                        changed = true
                                    }
                                    dock.add_popup_group = DOCK_NODE_NIL
                                }

                                item_style := UI_Box_Style{
                                    font_id      = .Sans_500 if v.is_doc else .Sans_400,
                                    font_size_px = 11.5,
                                    text_color   = t.ink if item_sig.hovered else (t.ink2 if v.is_doc else t.dim),
                                    radii_px     = radii_all(4),
                                }
                                if item_sig.hovered {
                                    item_flags += { .Draw_Background }
                                    item_style.fill_color = t.menu_hover
                                }

                                _ = ui_push_box(ui, UI_Box{
                                    id     = item_id,
                                    flags  = item_flags,
                                    size   = { size_grow(), size_px(21) },
                                    pad_px = { 6, 3 },
                                    style  = item_style,
                                    text   = v.title,
                                })
                            }
                        }
                    }
                }
            }

            // Clicking outside the popover (after items had first chance) dismisses it cleanly.
            if dock.add_popup_group != DOCK_NODE_NIL {
                if down_pos, _, ok := input_consume_mouse_button(ui.events, ui.window, .Left, true); ok {
                    if !ui_rect_contains(pop_rect, down_pos) {
                        dock.add_popup_group = DOCK_NODE_NIL
                        changed              = true
                    }
                }
            }
        }
    }

    // 6. Raised "▾" Overflow tab-list popover (jump directly to any hidden tab & auto-reveal).
    if dock.overflow_popup_group != DOCK_NODE_NIL {
        og := dock.overflow_popup_group
        grp_valid := dock_valid_node(og) && tree.nodes[og].kind == .Group && tree.nodes[og].tab_count > 0
        if !grp_valid || dock.drag.active {
            dock.overflow_popup_group = DOCK_NODE_NIL
        } else if input_consume_key_press(ui.events, .Escape) {
            dock.overflow_popup_group = DOCK_NODE_NIL
            changed                   = true
        } else {
            g         := &tree.nodes[og]
            row_h_px  := 24.0 * scale
            pad_px    := 6.0 * scale
            pop_w_px  := 200.0 * scale
            pop_h_px  := min(f32(g.tab_count) * row_h_px + pad_px * 2 + 20.0 * scale, DOCK_OVERFLOW_POPUP_MAX_H_PX * scale)

            pop_x := clamp(dock.overflow_popup_anchor_px.x - pop_w_px, 8.0 * scale, max(ui.viewport_size_px.x - pop_w_px - 8.0 * scale, 8.0 * scale))
            pop_y := clamp(dock.overflow_popup_anchor_px.y + 4.0 * scale, 8.0 * scale, max(ui.viewport_size_px.y - pop_h_px - 8.0 * scale, 8.0 * scale))
            pop_rect := UI_Rect{ pop_x, pop_y, pop_w_px, pop_h_px }

            pop_style := UI_Box_Style{
                fill_color       = t.menu,
                border_color     = t.menu_edge,
                borders_px       = borders_all(1),
                radii_px         = radii_all(8),
                shadow_color     = t.pop_shadow,
                shadow_offset_px = { 0, 10 },
                shadow_blur_px   = 26,
            }

            if ui_overlay(ui, {
                id            = "dock_overflow_popup",
                floating_rect = pop_rect,
                pad_px        = { 6, 6 },
                gap_px        = 2,
                style         = pop_style,
                flags         = { .Clip_Children },
            }, modal = true) {
                kit_mono_f(k, "OPEN TABS (%d)", g.tab_count, tone = .Dim, size_px = 10.5)
                if ui_scroll_col(ui, { id = "ovf_list", width = size_grow(), height = size_grow(), gap_px = 1 }) {
                    for ti in 0 ..< g.tab_count {
                        view_id   := g.tabs[ti]
                        info      := dock_find_view(dock, view_id)
                        title     := info.title if info != nil else view_id
                        is_active := ti == g.active_tab

                        item_flags := UI_Box_Flags{ .Clickable, .Draw_Text }
                        item_id    := ui_id_from_string(ui, fmt.tprintf("ovf_t_%d_%s", ti, view_id))
                        item_sig   := ui_interact(ui, item_id, item_flags)
                        if item_sig.clicked {
                            g.active_tab              = ti
                            tree.focused_group        = og
                            dock.pending_reveal_group = og
                            dock.overflow_popup_group = DOCK_NODE_NIL
                            changed                   = true
                        }

                        item_style := UI_Box_Style{
                            font_id        = .Sans_500 if is_active else .Sans_400,
                            font_size_px   = 12.0,
                            text_vcentered = true,
                            text_color     = t.lime_line if is_active else (t.ink if item_sig.hovered else t.ink2),
                            radii_px       = radii_all(4),
                        }
                        if item_sig.hovered || is_active {
                            item_flags += { .Draw_Background }
                            item_style.fill_color = t.menu_hover if item_sig.hovered else t.sel1
                        }

                        _ = ui_push_box(ui, UI_Box{
                            id     = item_id,
                            flags  = item_flags,
                            size   = { size_grow(), size_px(22) },
                            pad_px = { 8, 0 },
                            style  = item_style,
                            text   = title,
                        })
                    }
                }
            }

            // Clicking outside dismisses the overflow popover cleanly.
            if dock.overflow_popup_group != DOCK_NODE_NIL {
                if down_pos, _, ok := input_consume_mouse_button(ui.events, ui.window, .Left, true); ok {
                    if !ui_rect_contains(pop_rect, down_pos) {
                        dock.overflow_popup_group = DOCK_NODE_NIL
                        changed                   = true
                    }
                }
            }
        }
    }

    if changed {
        ui_request_redraw(k.ui)
    }
    return changed
}
