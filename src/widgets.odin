package main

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
