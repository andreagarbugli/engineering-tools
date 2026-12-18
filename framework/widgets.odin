package framework

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"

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
// Interactive Combinator Widgets (Buttons, Switches, Tabs)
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

// Workspace pill tab inside the titlebar's sunken --well strip.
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

// =================================================================================================
// Text & Numeric Input Fields (Sunken --well, Selection, Caret, Clipboard, Validation)
// =================================================================================================

@(private = "file")
kit_text_field_raw :: proc(
    k:           UI_Kit,
    id_str:      string,
    display_val: string,
    placeholder: string,
    font_id:     Font_Id,
    width:       UI_Size,
    invalid:     bool,
    loc          := #caller_location,
) -> (res: UI_Text_Edit_Result, sig: UI_Signal) {
    t       := k.theme
    ui      := k.ui
    scale   := ui.dpi_scale
    pad_x   := f32(7)
    font_px := f32(12.0)

    flags := UI_Box_Flags{
        .Clickable, .Focusable, .Draggable, .Editable,
        .Draw_Background, .Draw_Border, .Draw_Text, .Clip_Children,
    }
    id  := ui_id_from_string(ui, id_str, loc)
    sig  = ui_interact(ui, id, flags)
    res  = ui_text_edit_step(ui, id, sig, display_val, pad_x, font_px, font_id)

    ed := &ui.text_edit
    is_editing := res.editing && ed.id == id

    shown_text := ui_text_edit_string(ed) if is_editing else display_val
    is_empty   := len(shown_text) == 0

    style := style_well(t)
    style.font_id        = font_id
    style.font_size_px   = font_px
    style.text_vcentered = true
    style.text_color     = t.faint if is_empty else t.ink
    if is_editing {
        style.text_offset_x_px = -ed.scroll_x_px / scale
        style.border_color     = t.over if (invalid || ed.invalid) else t.lime_line
    } else if invalid {
        style.border_color = t.over
    } else if sig.hovered {
        style.border_color = t.lit
    }

    _ = ui_push_box(ui, UI_Box{
        id     = id,
        flags  = flags,
        size   = { width, ui_px(24) },
        pad_px = { pad_x, 0 },
        style  = style,
        text   = placeholder if is_empty else shown_text,
    })

    // Draw translucent selection highlight + crisp 1.5 px caret while actively editing.
    if is_editing && sig.rect.width_px > 0 {
        inner_left  := sig.rect.x_px + pad_x * scale
        inner_right := max(sig.rect.x_px + sig.rect.width_px - pad_x * scale, inner_left)
        inner_top   := sig.rect.y_px + 4.0 * scale
        inner_h     := max(sig.rect.height_px - 8.0 * scale, 2.0)
        font_phys   := font_px * scale

        if ed.cursor != ed.mark {
            a  := min(ed.cursor, ed.mark)
            b  := max(ed.cursor, ed.mark)
            x0 := inner_left + text_measure(font_phys, string(ed.buf[:a]), font_id).x - ed.scroll_x_px
            x1 := inner_left + text_measure(font_phys, string(ed.buf[:b]), font_id).x - ed.scroll_x_px
            cx0 := clamp(x0, inner_left, inner_right)
            cx1 := clamp(x1, inner_left, inner_right)
            if cx1 > cx0 {
                _ = ui_push_box(ui, UI_Box{
                    id            = ui_id_from_string(ui, fmt.tprintf("%s_sel", id_str), loc),
                    flags         = { .Floating, .Draw_Background },
                    floating_rect = { cx0, inner_top, cx1 - cx0, inner_h },
                    style         = UI_Box_Style{
                        fill_color = color_with_alpha(t.lime_line, 72),
                        radii_px   = radii_all(2),
                    },
                })
            }
        }

        caret_x := inner_left + text_measure(font_phys, string(ed.buf[:ed.cursor]), font_id).x - ed.scroll_x_px
        if caret_x >= inner_left - 1.0 && caret_x <= inner_right + 1.0 {
            _ = ui_push_box(ui, UI_Box{
                id            = ui_id_from_string(ui, fmt.tprintf("%s_caret", id_str), loc),
                flags         = { .Floating, .Draw_Background },
                floating_rect = { caret_x, inner_top, max(1.5 * scale, 1.0), inner_h },
                style         = UI_Box_Style{
                    fill_color = t.over if (invalid || ed.invalid) else t.lime_line,
                },
            })
        }
    }

    return res, sig
}

// Single-line text field editing a fixed byte buffer in place (0 heap allocs).
kit_text_field :: proc(
    k:           UI_Kit,
    id_str:      string,
    buf:         []u8,
    length:      ^int,
    placeholder: string  = "",
    width:       UI_Size = { .Grow, 1.0 },
    loc          := #caller_location,
) -> (changed: bool) {
    assert(length != nil)
    cur_len := clamp(length^, 0, len(buf))
    res, _  := kit_text_field_raw(k, id_str, string(buf[:cur_len]), placeholder, .Sans_400, width, false, loc)

    if res.changed || res.committed {
        edited := ui_text_edit_string(&k.ui.text_edit)
        n      := min(len(edited), len(buf))
        if n > 0 do mem.copy(raw_data(buf), raw_data(edited), n)
        length^ = n
        changed = true
    }
    return changed
}

// Validated unsigned integer field (Mono font + live range check + optional unit suffix).
kit_u32_field :: proc(
    k:       UI_Kit,
    id_str:  string,
    value:   ^u32,
    min_val: u32     = 0,
    max_val: u32     = max(u32),
    unit:    string  = "",
    width:   UI_Size = { .Grow, 1.0 },
    loc      := #caller_location,
) -> (changed: bool) {
    assert(value != nil)
    display := fmt.tprintf("%d", value^)

    if ui_row(k.ui, { id = fmt.tprintf("%s_row", id_str), width = width, gap_px = 6, cross_align = .Center }, loc) {
        res, _ := kit_text_field_raw(k, id_str, display, "0", .Mono_400, ui_grow(), false, loc)
        if res.editing {
            raw := strings.trim_space(ui_text_edit_string(&k.ui.text_edit))
            parsed, ok := strconv.parse_u64(raw)
            k.ui.text_edit.invalid = !ok || parsed < u64(min_val) || parsed > u64(max_val)
        }
        if res.committed {
            raw := strings.trim_space(ui_text_edit_string(&k.ui.text_edit))
            if parsed, ok := strconv.parse_u64(raw); ok {
                clamped := u32(clamp(parsed, u64(min_val), u64(max_val)))
                if clamped != value^ {
                    value^  = clamped
                    changed = true
                }
            }
        }
        if len(unit) > 0 {
            kit_mono(k, unit, .Dim, 11.5)
        }
    }
    return changed
}

// Validated f32 field (Mono font + live range check + optional unit suffix).
kit_f32_field :: proc(
    k:       UI_Kit,
    id_str:  string,
    value:   ^f32,
    min_val: f32     = -1e9,
    max_val: f32     = 1e9,
    unit:    string  = "",
    width:   UI_Size = { .Grow, 1.0 },
    loc      := #caller_location,
) -> (changed: bool) {
    assert(value != nil)
    display := fmt.tprintf("%g", value^)

    if ui_row(k.ui, { id = fmt.tprintf("%s_row", id_str), width = width, gap_px = 6, cross_align = .Center }, loc) {
        res, _ := kit_text_field_raw(k, id_str, display, "0.0", .Mono_400, ui_grow(), false, loc)
        if res.editing {
            raw := strings.trim_space(ui_text_edit_string(&k.ui.text_edit))
            parsed, ok := strconv.parse_f64(raw)
            k.ui.text_edit.invalid = !ok || f32(parsed) < min_val || f32(parsed) > max_val
        }
        if res.committed {
            raw := strings.trim_space(ui_text_edit_string(&k.ui.text_edit))
            if parsed, ok := strconv.parse_f64(raw); ok {
                clamped := clamp(f32(parsed), min_val, max_val)
                if clamped != value^ {
                    value^  = clamped
                    changed = true
                }
            }
        }
        if len(unit) > 0 {
            kit_mono(k, unit, .Dim, 11.5)
        }
    }
    return changed
}

// =================================================================================================
// Draggable Scrollbar Overlay
// =================================================================================================

// Draws a sleek draggable 4 px scrollbar thumb along the right edge of a `ui_scroll_col`.
kit_scrollbar_overlay :: proc(k: UI_Kit, scroll_id: UI_Id) {
    ui := k.ui
    t  := k.theme
    scroll_y, content_h, view_h, has_scroll := ui_scroll_info(ui, scroll_id)
    if !has_scroll || content_h <= view_h || view_h <= 0 do return

    rect, has_rect := ui_last_rect(ui, scroll_id)
    if !has_rect || rect.height_px <= 8 do return

    scale      := ui.dpi_scale
    pad_y      := 4.0 * scale
    track_h    := max(rect.height_px - pad_y * 2, 1.0)
    thumb_h    := clamp(track_h * (view_h / content_h), 20.0 * scale, track_h)
    max_scroll := max(content_h - view_h, 1.0)
    thumb_y    := rect.y_px + pad_y + (track_h - thumb_h) * clamp(scroll_y / max_scroll, 0.0, 1.0)
    thumb_w    := max(4.0 * scale, 2.0)

    sb_id  := ui_id_from_string(ui, fmt.tprintf("sb_%d", u64(scroll_id)))
    sb_sig := ui_interact(ui, sb_id, { .Clickable, .Draggable, .Floating })
    if sb_sig.dragging && track_h > thumb_h {
        delta_scroll := sb_sig.drag_delta_px.y * (max_scroll / (track_h - thumb_h))
        ui_scroll_set(ui, scroll_id, scroll_y + delta_scroll)
        scroll_y = clamp(scroll_y + delta_scroll, 0, max_scroll)
        thumb_y  = rect.y_px + pad_y + (track_h - thumb_h) * (scroll_y / max_scroll)
    }

    fill_color := t.lime_line if sb_sig.dragging else (t.ink2 if sb_sig.hovered else color_with_alpha(t.lit, 180))

    _ = ui_push_box(ui, UI_Box{
        id            = sb_id,
        flags         = { .Floating, .Draw_Background },
        floating_rect = { rect.x_px + rect.width_px - thumb_w - 3.0 * scale, thumb_y, thumb_w, thumb_h },
        style         = UI_Box_Style{
            fill_color = fill_color,
            radii_px   = radii_all(2.0),
        },
    })
}
