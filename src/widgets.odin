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

// Renders one docked tab group (surface + 30 px tab strip + active tab underline + placeholder body).
kit_dock_group :: proc(k: UI_Kit, dock: ^Dock_State, group_idx: i32) -> (changed: bool) {
    t     := k.theme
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

                tab_flags := UI_Box_Flags{ .Clickable, .Draw_Text }
                tab_id    := ui_id_from_string(k.ui, fmt.tprintf("%s###tab_%d_%d", title, group_idx, ti))
                tab_sig   := ui_interact(k.ui, tab_id, tab_flags)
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
                    tab_flags += { .Draw_Border }
                    tab_style.borders_px   = { 0, 0, 2, 0 }
                    tab_style.border_color = t.lime_line if is_focused else t.dim
                }

                _ = ui_push_box(k.ui, UI_Box{
                    id     = tab_id,
                    flags  = tab_flags,
                    size   = { ui_fit(), ui_px(30) },
                    pad_px = { 10, 0 },
                    style  = tab_style,
                    text   = title,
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

    return changed
}
