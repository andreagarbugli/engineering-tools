package main

import "core:fmt"

// =================================================================================================
// Swappable Widget Kit (built on generic UI_Box_Style + ui_interact + UI_Theme)
// =================================================================================================

Widget_Tone :: enum u8 {
    Primary,
    Secondary,
    Dim,
    Accent,
}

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

widget_label :: proc(
    ui:           ^UI_State,
    t:            ^UI_Theme,
    text:         string,
    font_size_px: f32         = 12.5,
    tone:         Widget_Tone = .Primary,
    font:         Font_Id     = .Sans_400,
    loc           := #caller_location,
) {
    color: Color_Rgba8_Packed
    switch tone {
    case .Primary:   color = t.ink
    case .Secondary: color = t.ink2
    case .Dim:       color = t.dim
    case .Accent:    color = t.lime_line
    }

    _ = ui_push_box(ui, UI_Box{
        id   = ui_id_from_string(ui, "", loc),
        size = { ui_fit(), ui_fit() },
        text = text,
        style = UI_Box_Style{
            text_color   = color,
            font_id      = font,
            font_size_px = font_size_px,
           },
    })
}

widget_button :: proc(
    ui:           ^UI_State,
    t:            ^UI_Theme,
    label:        string,
    primary       := false,
    width:        UI_Size = { .Fit, 0 },
    min_width_px: f32     = 0,
    loc           := #caller_location,
) -> UI_Signal {
    id  := ui_id_from_string(ui, label, loc)
    sig := ui_interact(ui, id, focusable = true)

    style := UI_Box_Style{
        borders_px       = borders_all(1),
        radii_px         = radii_all(t.radius_key_px),
        grad_stop        = 0.55,
        shadow_offset_px = { 0, 0 if sig.active else t.key_shadow_offset_y },
        shadow_blur_px   = 0 if sig.active else t.key_shadow_blur_px,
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

    _ = ui_push_box(ui, UI_Box{
        id          = id,
        size        = { width, ui_px(24) },
        min_size_px = { min_width_px, 24 },
        pad_px      = { 10, 4 },
        style       = style,
        text        = ui_display_label(label),
    })

    return sig
}

// Workspace pill tab inside the titlebar's sunken --well strip (matches spec/sketch/index.html .ws).
widget_workspace_tab :: proc(
    ui:       ^UI_State,
    t:        ^UI_Theme,
    label:    string,
    selected: bool,
    loc       := #caller_location,
) -> UI_Signal {
    id  := ui_id_from_string(ui, label, loc)
    sig := ui_interact(ui, id, focusable = true)

    style := UI_Box_Style{
        radii_px      = radii_all(5),
        font_id       = .Sans_500 if selected else .Sans_400,
        font_size_px  = 12.5,
        text_centered = true,
        text_color    = t.ink if (selected || sig.hovered) else t.dim,
    }
    if selected {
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
        style.borders_px   = borders_all(1)
        style.border_color = t.lime_line
    }

    _ = ui_push_box(ui, UI_Box{
        id     = id,
        size   = { ui_fit(), ui_px(24) },
        pad_px = { 10, 0 },
        style  = style,
        text   = ui_display_label(label),
    })
    return sig
}

// Renders one docked tab group (surface + 30 px tab strip + active tab underline + placeholder body).
widget_dock_group :: proc(
    ui:         ^UI_State,
    t:          ^UI_Theme,
    dock:       ^Dock_State,
    group_idx:  i32,
) -> (changed: bool) {
    tree  := &dock.active_tree
    group := &tree.nodes[group_idx]
    if group.kind != .Group || group.rect.width_px <= 0 || group.rect.height_px <= 0 do return false

    active_view_id := group.tabs[group.active_tab] if group.tab_count > 0 else ""
    active_info    := dock_find_view(dock, active_view_id)
    is_doc         := active_info != nil && active_info.is_doc
    is_focused     := tree.focused_group == group_idx

    pane_style := style_sheet(t) if is_doc else style_island(t)
    if is_focused {
        pane_style.border_color = t.lit
    }

    group_id_str := fmt.tprintf("dock_grp_%d", group_idx)
    {
        ui_floating_col(ui, group_id_str, rect_px = group.rect, style = pane_style, clip = true)

        // 30 px tab strip with --hair bottom hairline
        strip_style := UI_Box_Style{
            borders_px   = { 0, 0, 1, 0 },
            border_color = t.hair,
        }
        {
            ui_row(ui, "tabs", width = ui_grow(), height = ui_px(30), pad = { 4, 0 }, gap = 2, cross_align = .Center, style = strip_style)

            for ti in 0 ..< group.tab_count {
                view_id   := group.tabs[ti]
                info      := dock_find_view(dock, view_id)
                title     := info.title if info != nil else view_id
                is_active := ti == group.active_tab

                tab_id_str := fmt.tprintf("%s###tab_%d_%d", title, group_idx, ti)
                tab_id     := ui_id_from_string(ui, tab_id_str)
                tab_sig    := ui_interact(ui, tab_id, focusable = false)
                if tab_sig.pressed {
                    group.active_tab   = ti
                    tree.focused_group = group_idx
                    changed            = true
                }

                tab_style := UI_Box_Style{
                    font_id       = .Sans_500 if is_active else .Sans_400,
                    font_size_px  = 12.5,
                    text_centered = true,
                    text_color    = t.ink if (is_active || tab_sig.hovered) else t.dim,
                }
                if is_active {
                    tab_style.borders_px   = { 0, 0, 2, 0 }
                    tab_style.border_color = t.lime_line if is_focused else t.dim
                }

                _ = ui_push_box(ui, UI_Box{
                    id     = tab_id,
                    size   = { ui_fit(), ui_px(30) },
                    pad_px = { 10, 0 },
                    style  = tab_style,
                    text   = title,
                })
            }
        }

        // Pane body (placeholder showing view metadata until M4 views plug in)
        {
            ui_col(ui, "body", width = ui_grow(), height = ui_grow(), pad = { 12, 10 }, gap = 6, clip = true)
            if active_info != nil {
                widget_label(ui, t, active_info.title, font_size_px = 13.0, tone = .Primary, font = .Sans_600)
                widget_label(
                    ui, t,
                    fmt.tprintf("%s  ·  %s  ·  %s", active_info.id, active_info.group, "document" if active_info.is_doc else "tool"),
                    font_size_px = 11.5, tone = .Dim, font = .Mono_400,
                )
            } else {
                widget_label(ui, t, "(empty group)", font_size_px = 12.0, tone = .Dim)
            }
        }
    }

    return changed
}
