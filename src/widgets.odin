package main

import "core:fmt"

// =================================================================================================
// Swappable Widget Kit (1-arg value UI_Kit + RAD-style UI_Box_Flags combinators)
// =================================================================================================

UI_Kit :: struct {
    ui:           ^UI_State,
    theme:        ^UI_Theme,
    font:         Font_Id,
    font_size_px: f32,
}

Kit_Tone :: enum u8 {
    Primary,
    Secondary,
    Dim,
    Accent,
}

@(require_results)
kit_make :: proc(ui: ^UI_State, theme: ^UI_Theme) -> UI_Kit {
    return UI_Kit{
        ui           = ui,
        theme        = theme,
        font         = .Sans_400,
        font_size_px = 12.5,
    }
}

@(private = "file")
kit_tone_color :: proc(t: ^UI_Theme, tone: Kit_Tone) -> Color_Rgba8_Packed {
    switch tone {
    case .Primary:   return t.ink
    case .Secondary: return t.ink2
    case .Dim:       return t.dim
    case .Accent:    return t.lime_line
    }
    return t.ink
}

// =================================================================================================
// Surface Style Presets
// =================================================================================================

@(require_results)
style_island :: proc(t: ^UI_Theme) -> UI_Box_Style {
    return UI_Box_Style{
        fill_color   = t.isle,
        border_color = t.edge,
        borders_px   = borders_all(1),
        radii_px     = radii_all(t.radius_panel_px),
    }
}

@(require_results)
style_sheet :: proc(t: ^UI_Theme) -> UI_Box_Style {
    return UI_Box_Style{
        fill_color   = t.sheet,
        border_color = t.edge2,
        borders_px   = borders_all(1),
        radii_px     = radii_all(t.radius_panel_px),
    }
}

@(require_results)
style_well :: proc(t: ^UI_Theme) -> UI_Box_Style {
    return UI_Box_Style{
        fill_color     = t.well,
        fill_color_end = t.well2,
        grad_stop      = 1.0,
        border_color   = t.well_edge,
        borders_px     = borders_all(1),
        radii_px       = radii_all(t.radius_well_px),
        inset_color    = t.well_shadow,
        inset_px       = t.well_inset_px,
    }
}

// =================================================================================================
// Typography Shorthands
// =================================================================================================

kit_label :: proc(k: UI_Kit, text: string, tone: Kit_Tone = .Primary, loc := #caller_location) {
    _ = ui_push_box(k.ui, UI_Box{
        id    = ui_id_from_string(k.ui, "", loc),
        flags = { .Draw_Text },
        size  = { ui_fit(), ui_fit() },
        text  = text,
        style = UI_Box_Style{
            text_color   = kit_tone_color(k.theme, tone),
            font_id      = k.font,
            font_size_px = k.font_size_px,
        },
    })
}

kit_heading :: proc(k: UI_Kit, text: string, size_px: f32 = 13.0, loc := #caller_location) {
    h := k
    h.font         = .Sans_600
    h.font_size_px = size_px
    kit_label(h, text, .Primary, loc)
}

kit_mono :: proc(k: UI_Kit, text: string, tone: Kit_Tone = .Dim, size_px: f32 = 11.5, loc := #caller_location) {
    m := k
    m.font         = .Mono_400
    m.font_size_px = size_px
    kit_label(m, text, tone, loc)
}

// =================================================================================================
// Interactive Combinator Widgets (Buttons, Switches, Tabs, Dock Groups)
// =================================================================================================

kit_button :: proc(
    k:            UI_Kit,
    label:        string,
    primary       := false,
    width:        UI_Size = { .Fit, 0 },
    min_width_px: f32     = 0,
    loc           := #caller_location,
) -> UI_Signal {
    t     := k.theme
    flags := UI_Box_Flags{ .Clickable, .Focusable, .Draw_Background, .Draw_Border, .Draw_Text }
    id    := ui_id_from_string(k.ui, label, loc)
    sig   := ui_interact(k.ui, id, flags)

    if !sig.active && t.key_shadow_blur_px > 0 {
        flags += { .Draw_Shadow }
    }

    style := UI_Box_Style{
        borders_px       = borders_all(1),
        radii_px         = radii_all(t.radius_key_px),
        grad_stop        = 0.55,
        shadow_offset_px = { 0, t.key_shadow_offset_y },
        shadow_blur_px   = t.key_shadow_blur_px,
        inset_px         = t.key_inset_px,
        font_id          = .Sans_500,
        font_size_px     = 12.0,
        text_centered    = true,
        text_offset_y_px = 1.0 if sig.active else 0,
    }

    if primary {
        style.fill_color     = t.key_primary1
        style.fill_color_mid = t.key_primary2
        style.fill_color_end = t.key_primary3
        style.border_color   = t.key_primary_edge
        style.shadow_color   = t.key_primary_shadow
        style.inset_color    = t.key_primary_hi
        style.text_color     = t.on_lime
        if sig.hovered {
            style.fill_color     = t.key_primary_hover1
            style.fill_color_mid = t.key_primary_hover2
            style.fill_color_end = t.key_primary_hover3
        }
        if sig.active {
            style.fill_color     = t.key_primary_active1
            style.fill_color_mid = t.key_primary_active2
            style.fill_color_end = t.key_primary_active3
            style.inset_color    = t.key_active_inset
        }
    } else {
        style.fill_color     = t.key1
        style.fill_color_mid = t.key2
        style.fill_color_end = t.key3
        style.border_color   = t.key_edge
        style.shadow_color   = t.key_shadow
        style.inset_color    = t.hi
        style.text_color     = t.ink
        if sig.hovered {
            style.fill_color     = t.key_hover1
            style.fill_color_mid = t.key_hover2
            style.fill_color_end = t.key_hover3
            style.border_color   = t.lit
        }
        if sig.active {
            style.fill_color     = t.key_active1
            style.fill_color_mid = t.key_active2
            style.fill_color_end = t.key_active3
            style.inset_color    = t.key_active_inset
        }
    }

    if sig.focused {
        style.border_color = t.lime_line
    }

    _ = ui_push_box(k.ui, UI_Box{
        id          = id,
        flags       = flags,
        size        = { width, ui_px(24) },
        min_size_px = { min_width_px, 24 },
        pad_px      = { 10, 4 },
        style       = style,
        text        = ui_display_label(label),
    })

    return sig
}

// Toggle switch composed purely from UI_Box_Flags (.Clickable | .Focusable) + a sunken track + knob.
kit_switch :: proc(k: UI_Kit, label: string, value: ^bool, loc := #caller_location) -> UI_Signal {
    assert(value != nil)
    t     := k.theme
    flags := UI_Box_Flags{ .Clickable, .Focusable }
    id    := ui_id_from_string(k.ui, label, loc)
    sig   := ui_interact(k.ui, id, flags)
    if sig.clicked {
        value^ = !value^
    }

    on := value^
    // Row container holds the pill track + text label; shares `id` for click/focus rect.
    if ui_row(k.ui, { id = label, height = ui_px(24), pad_px = { 2, 0 }, gap_px = 6, cross_align = .Center, flags = flags }, loc) {
        track_style := style_well(t)
        track_style.radii_px = radii_all(8)
        if on {
            track_style.fill_color     = t.lime
            track_style.fill_color_end = t.lime
            track_style.border_color   = t.key_primary_edge
            track_style.inset_px       = 0
        }
        if sig.focused {
            track_style.border_color = t.lime_line
        } else if sig.hovered && !on {
            track_style.border_color = t.lit
        }

        if ui_row(k.ui, { id = "track", width = ui_px(28), height = ui_px(16), pad_px = { 2, 2 }, cross_align = .Center, style = track_style }) {
            if on do ui_spacer(k.ui)
            _ = ui_push_box(k.ui, UI_Box{
                id    = ui_id_from_string(k.ui, "knob"),
                flags = { .Draw_Background },
                size  = { ui_px(12), ui_px(12) },
                style = UI_Box_Style{
                    fill_color = t.on_lime if on else t.ink2,
                    radii_px   = radii_all(6),
                },
            })
        }

        display := ui_display_label(label)
        if len(display) > 0 {
            lbl := k
            lbl.font_size_px = 12.0
            kit_label(lbl, display, .Primary if (sig.hovered || on) else .Secondary)
        }
    }

    return sig
}

// Workspace pill tab inside the titlebar's sunken --well strip (matches spec/sketch/index.html .ws).
kit_workspace_tab :: proc(k: UI_Kit, label: string, selected: bool, loc := #caller_location) -> UI_Signal {
    t     := k.theme
    flags := UI_Box_Flags{ .Clickable, .Focusable, .Draw_Text }
    id    := ui_id_from_string(k.ui, label, loc)
    sig   := ui_interact(k.ui, id, flags)

    style := UI_Box_Style{
        radii_px      = radii_all(5),
        font_id       = .Sans_500 if selected else .Sans_400,
        font_size_px  = 12.5,
        text_centered = true,
        text_color    = t.ink if (selected || sig.hovered) else t.dim,
    }
    if selected {
        flags += { .Draw_Background }
        if t.key_shadow_blur_px > 0 do flags += { .Draw_Shadow }
        style.fill_color       = t.face1
        style.fill_color_end   = t.face2
        style.grad_stop        = 1.0
        style.inset_color      = t.hi
        style.inset_px         = t.key_inset_px
        style.shadow_color     = t.key_shadow
        style.shadow_offset_px = { 0, t.key_shadow_offset_y }
        style.shadow_blur_px   = t.key_shadow_blur_px
    }
    if sig.focused {
        flags += { .Draw_Border }
        style.borders_px   = borders_all(1)
        style.border_color = t.lime_line
    }

    _ = ui_push_box(k.ui, UI_Box{
        id     = id,
        flags  = flags,
        size   = { ui_fit(), ui_px(24) },
        pad_px = { 10, 0 },
        style  = style,
        text   = ui_display_label(label),
    })
    return sig
}

// Renders one docked tab group (surface + 30 px tab strip + close × + maximize + body).
kit_dock_group :: proc(k: UI_Kit, dock: ^Dock_State, group_idx: i32) -> (changed: bool) {
    t     := k.theme
    tree  := &dock.active_tree
    group := &tree.nodes[group_idx]
    if group.kind != .Group || group.rect.width_px <= 0 || group.rect.height_px <= 0 do return false

    active_view_id := group.tabs[group.active_tab] if group.tab_count > 0 else ""
    active_info    := dock_find_view(dock, active_view_id)
    is_doc         := active_info != nil && active_info.is_doc
    is_focused     := tree.focused_group == group_idx
    is_maximized   := tree.maximized_group == group_idx
    can_close      := dock_total_tab_count(tree) > 1

    pane_style := style_sheet(t) if is_doc else style_island(t)
    if is_focused {
        pane_style.border_color = t.lit
    }

    close_tab_idx  := -1
    toggle_max     := false
    group_id_str   := fmt.tprintf("dock_grp_%d", group_idx)

    if ui_floating_col(k.ui, { id = group_id_str, floating_rect = group.rect, style = pane_style, flags = { .Clip_Children } }) {
        // 30 px tab strip with --hair bottom hairline
        strip_style := UI_Box_Style{
            borders_px   = { 0, 0, 1, 0 },
            border_color = t.hair,
        }
        if ui_row(k.ui, { id = "tabs", width = ui_grow(), height = ui_px(30), pad_px = { 4, 0 }, gap_px = 2, cross_align = .Center, style = strip_style }) {
            for ti in 0 ..< group.tab_count {
                view_id   := group.tabs[ti]
                info      := dock_find_view(dock, view_id)
                title     := info.title if info != nil else view_id
                is_active := ti == group.active_tab

                tab_frame_style := UI_Box_Style{}
                if is_active {
                    tab_frame_style.borders_px   = { 0, 0, 2, 0 }
                    tab_frame_style.border_color = t.lime_line if is_focused else t.dim
                }

                // Outer tab frame holds sibling label + close button so click rects never overlap.
                if ui_row(k.ui, {
                    id          = fmt.tprintf("tab_row_%d_%d_%s", group_idx, ti, view_id),
                    height      = ui_px(30),
                    pad_px      = { 2, 0 },
                    gap_px      = 2,
                    cross_align = .Center,
                    style       = tab_frame_style,
                }) {
                    tab_flags := UI_Box_Flags{ .Clickable, .Draw_Text }
                    tab_id    := ui_id_from_string(k.ui, fmt.tprintf("%s###tab_%d_%d_%s", title, group_idx, ti, view_id))
                    tab_sig   := ui_interact(k.ui, tab_id, tab_flags)
                    if tab_sig.pressed {
                        group.active_tab   = ti
                        tree.focused_group = group_idx
                        changed            = true
                    }

                    _ = ui_push_box(k.ui, UI_Box{
                        id     = tab_id,
                        flags  = tab_flags,
                        size   = { ui_fit(), ui_px(28) },
                        pad_px = { 6, 0 },
                        style  = UI_Box_Style{
                            font_id       = .Sans_500 if is_active else .Sans_400,
                            font_size_px  = 12.5,
                            text_centered = true,
                            text_color    = t.ink if (is_active || tab_sig.hovered) else t.dim,
                        },
                        text   = title,
                    })

                    if can_close {
                        close_flags := UI_Box_Flags{ .Clickable, .Draw_Text }
                        close_id    := ui_id_from_string(k.ui, fmt.tprintf("tab_x_%d_%d_%s", group_idx, ti, view_id))
                        close_sig   := ui_interact(k.ui, close_id, close_flags)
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
                        if close_sig.hovered {
                            close_flags += { .Draw_Background }
                            close_style.fill_color = t.face2
                        }

                        _ = ui_push_box(k.ui, UI_Box{
                            id    = close_id,
                            flags = close_flags,
                            size  = { ui_px(18), ui_px(18) },
                            style = close_style,
                            text  = "×",
                        })
                    }
                }
            }

            ui_spacer(k.ui)

            // Maximize / Restore group toggle button (crisp vector icon box, zero font dependency).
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
                width       = ui_px(22),
                height      = ui_px(20),
                pad_px      = { 6, 0 },
                cross_align = .Center,
                flags       = max_flags,
                style       = max_btn_style,
            }) {
                icon_color := t.lime_line if is_maximized else (t.ink if max_sig.hovered else t.dim)
                _ = ui_push_box(k.ui, UI_Box{
                    id    = ui_id_from_string(k.ui, fmt.tprintf("dock_max_ico_%d", group_idx)),
                    flags = { .Draw_Border } | ({ .Draw_Background } if is_maximized else {}),
                    size  = { ui_px(9), ui_px(9) },
                    style = UI_Box_Style{
                        fill_color   = t.sel2 if is_maximized else 0,
                        border_color = icon_color,
                        borders_px   = { 2, 1, 1, 1 },
                        radii_px     = radii_all(1.5),
                    },
                })
            }
        }

        // Pane body (placeholder showing view metadata until M4 views plug in)
        if ui_col(k.ui, { id = "body", width = ui_grow(), height = ui_grow(), pad_px = { 12, 10 }, gap_px = 6, flags = { .Clip_Children } }) {
            if active_info != nil {
                kit_heading(k, active_info.title, 13.0)
                kit_mono(
                    k,
                    fmt.tprintf("%s  ·  %s  ·  %s", active_info.id, active_info.group, "document" if active_info.is_doc else "tool"),
                    .Dim,
                )
            } else {
                kit_label(k, "(empty group)", .Dim)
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

    return changed
}

// Solves the headless Dock_Tree into `bounds`, handles 0-lag splitter dragging, renders all visible
// groups, and draws hovered/active splitter highlight bars on top.
kit_dock_workspace :: proc(k: UI_Kit, dock: ^Dock_State, bounds: UI_Rect, gap_phys_px: f32) -> (changed: bool) {
    t     := k.theme
    ui    := k.ui
    tree  := &dock.active_tree
    scale := ui.dpi_scale

    dock_solve_rects(tree, bounds, gap_phys_px)

    // 1. Splitter interaction BEFORE rendering groups so dragged panes track cursor with 0-frame lag.
    splitter_sigs: [DOCK_SPLITTER_MAX]UI_Signal
    splitter_moved := false
    min_pane_px    := 120.0 * scale

    for si in 0 ..< tree.splitter_count {
        sp    := tree.splitters[si]
        sp_id := ui_id_from_string(ui, fmt.tprintf("dock_sp_%d_%d", sp.split_node, sp.left_child_pos))
        sig   := ui_interact(ui, sp_id, { .Clickable, .Draggable, .Floating })
        splitter_sigs[si] = sig

        if sig.dragging {
            cursor_axis := ui.input.mouse_pos_px.x if sp.axis == .Row else ui.input.mouse_pos_px.y
            if dock_resize_splitter_to_cursor(tree, si, cursor_axis, gap_phys_px, min_pane_px) {
                splitter_moved = true
                changed        = true
            }
        }
    }

    if splitter_moved {
        dock_solve_rects(tree, bounds, gap_phys_px)
    }

    // 2. Render every live visible dock group.
    for i in 0 ..< DOCK_NODE_CAPACITY {
        if tree.nodes[i].kind == .Group {
            if kit_dock_group(k, dock, i32(i)) {
                changed = true
            }
        }
    }

    // 3. Emit floating splitter hitboxes (with a generous 8 logical px grab strip) + 2 px visual bar.
    hit_min_px := max(gap_phys_px, 8.0 * scale)
    bar_px     := max(2.0 * scale, 1.0)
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

        if sig.hovered || sig.dragging {
            bar_rect := sp.rect
            if sp.axis == .Row {
                bar_rect.x_px     += (bar_rect.width_px - bar_px) * 0.5
                bar_rect.width_px  = bar_px
            } else {
                bar_rect.y_px      += (bar_rect.height_px - bar_px) * 0.5
                bar_rect.height_px  = bar_px
            }

            _ = ui_push_box(ui, UI_Box{
                id            = ui_id_from_string(ui, fmt.tprintf("dock_sp_bar_%d_%d", sp.split_node, sp.left_child_pos)),
                flags         = { .Floating, .Draw_Background },
                floating_rect = bar_rect,
                style         = UI_Box_Style{
                    fill_color = t.lime_line if sig.dragging else t.lit,
                    radii_px   = radii_all(1.0),
                },
            })
        }
    }

    return changed
}
