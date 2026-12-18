package main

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

// Renders one docked tab group (surface + 30 px tab strip + close × + maximize + body).
kit_dock_group :: proc(k: UI_Kit, dock: ^Dock_State, group_idx: i32, sample: ^TSN_Stream_Demo = nil) -> (changed: bool) {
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
    allow_bg       := dock.add_popup_group < 0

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

                // Cache last-frame physical rect of this tab slot for tab-strip reorder hit-testing.
                tab_row_id_str := fmt.tprintf("tab_row_%d_%d_%s", group_idx, ti, view_id)
                if tr, ok := ui_last_rect(k.ui, ui_id_from_string(k.ui, tab_row_id_str)); ok {
                    dock.active_tab_rects[group_idx][ti] = tr
                }

                // Outer tab frame holds sibling label + close button so click rects never overlap.
                if ui_row(k.ui, {
                    id          = tab_row_id_str,
                    height      = ui_px(30),
                    pad_px      = { 2, 0 },
                    gap_px      = 2,
                    cross_align = .Center,
                    style       = tab_frame_style,
                }) {
                    tab_flags := UI_Box_Flags{ .Clickable, .Draggable, .Draw_Text }
                    tab_id    := ui_id_from_string(k.ui, fmt.tprintf("%s###tab_%d_%d_%s", title, group_idx, ti, view_id))
                    tab_sig   := ui_interact(k.ui, tab_id, tab_flags) if allow_bg else {}
                    if tab_sig.pressed {
                        group.active_tab   = ti
                        tree.focused_group = group_idx
                        changed            = true
                    }
                    if tab_sig.dragging && !dock.drag.active {
                        threshold_px := 6.0 * k.ui.dpi_scale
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
                        size   = { ui_fit(), ui_px(28) },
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
                        close_flags := UI_Box_Flags{ .Clickable, .Draw_Text }
                        close_id    := ui_id_from_string(k.ui, fmt.tprintf("tab_x_%d_%d_%s", group_idx, ti, view_id))
                        close_sig   := ui_interact(k.ui, close_id, close_flags) if allow_bg else {}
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

            // "+" Add View catalogue popover button
            add_open  := dock.add_popup_group == group_idx
            add_flags := UI_Box_Flags{ .Clickable, .Draw_Text }
            add_id    := ui_id_from_string(k.ui, fmt.tprintf("dock_add_%d", group_idx))
            add_sig   := ui_interact(k.ui, add_id, add_flags) if allow_bg else {}
            if add_sig.clicked {
                if add_open {
                    dock.add_popup_group = -1
                } else {
                    dock.add_popup_group     = group_idx
                    dock.add_popup_anchor_px = { add_sig.rect.x_px + add_sig.rect.width_px, add_sig.rect.y_px + add_sig.rect.height_px }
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
                size  = { ui_px(22), ui_px(20) },
                style = add_style,
                text  = "+",
            })

            // Maximize / Restore group toggle button (crisp vector icon box, zero font dependency).
            max_id_str := fmt.tprintf("dock_max_%d", group_idx)
            max_flags  := UI_Box_Flags{ .Clickable }
            max_id     := ui_id_from_string(k.ui, max_id_str)
            max_sig    := ui_interact(k.ui, max_id, max_flags) if allow_bg else {}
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

        // Pane body (live text-field demo in "props" Inspector; metadata placeholder elsewhere)
        if ui_col(k.ui, { id = "body", width = ui_grow(), height = ui_grow(), pad_px = { 12, 10 }, gap_px = 8, flags = { .Clip_Children } }) {
            if active_info != nil && active_info.id == "props" && sample != nil {
                kit_heading(k, "Stream Properties", 13.0)
                kit_mono(k, "TSN_Stream_Demo  ·  Enter to commit, Esc to cancel", .Dim, 11.0)

                if ui_col(k.ui, { id = "prop_name_c", width = ui_grow(), gap_px = 3 }) {
                    kit_label(k, "Stream Name", .Secondary)
                    if kit_text_field(k, "tf_name", sample.name.data[:], &sample.name.len, "Enter stream name...") {
                        changed = true
                    }
                }
                if ui_col(k.ui, { id = "prop_per_c", width = ui_grow(), gap_px = 3 }) {
                    kit_label(k, "Cycle Period (10 .. 1000000)", .Secondary)
                    if kit_u32_field(k, "tf_period", &sample.period_us, 10, 1_000_000, "us") {
                        changed = true
                    }
                }
                if ui_col(k.ui, { id = "prop_jit_c", width = ui_grow(), gap_px = 3 }) {
                    kit_label(k, "Max Jitter (0.001 .. 10.0)", .Secondary)
                    if kit_f32_field(k, "tf_jitter", &sample.jitter_ms, 0.001, 10.0, "ms") {
                        changed = true
                    }
                }
                if kit_switch(k, "Schedule Enabled###sw_en", &sample.enabled).clicked {
                    changed = true
                }
            } else if active_info != nil {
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

// Draws one raised outer-edge pill or compass button with a crisp mini-layout vector glyph inside.
@(private = "file")
kit_draw_drop_button :: proc(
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

    // Crisp inner indicator bar showing which half/edge/center this target docks into.
    pad := 6.0 * scale
    in_r := UI_Rect{
        rect.x_px + pad,
        rect.y_px + pad,
        max(rect.width_px - pad * 2, 2),
        max(rect.height_px - pad * 2, 2),
    }
    glyph := in_r
    #partial switch zone {
    case .Left, .Outer_Left:
        glyph = { in_r.x_px, in_r.y_px, max(in_r.width_px * 0.45, 3 * scale), in_r.height_px }
    case .Right, .Outer_Right:
        w := max(in_r.width_px * 0.45, 3 * scale)
        glyph = { in_r.x_px + in_r.width_px - w, in_r.y_px, w, in_r.height_px }
    case .Top, .Outer_Top:
        glyph = { in_r.x_px, in_r.y_px, in_r.width_px, max(in_r.height_px * 0.45, 3 * scale) }
    case .Bottom, .Outer_Bottom:
        h := max(in_r.height_px * 0.45, 3 * scale)
        glyph = { in_r.x_px, in_r.y_px + in_r.height_px - h, in_r.width_px, h }
    case .Center:
        glyph = in_r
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
// groups, and handles animated tab drag-and-drop (`.Hybrid` or `.Compass` drop-target UI).
kit_dock_workspace :: proc(
    k:           UI_Kit,
    dock:        ^Dock_State,
    bounds:      UI_Rect,
    gap_phys_px: f32,
    drop_mode:   Dock_Drop_Mode   = .Hybrid,
    sample:      ^TSN_Stream_Demo = nil,
) -> (changed: bool) {
    t     := k.theme
    ui    := k.ui
    tree  := &dock.active_tree
    scale := ui.dpi_scale

    dock_solve_rects(tree, bounds, gap_phys_px)

    // 1. Splitter interaction BEFORE rendering groups so dragged panes track cursor with 0-frame lag.
    splitter_sigs: [DOCK_SPLITTER_MAX]UI_Signal
    splitter_moved := false
    min_pane_px    := 120.0 * scale

    if !dock.drag.active && dock.add_popup_group < 0 {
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
    for i in 0 ..< DOCK_NODE_CAPACITY {
        if tree.nodes[i].kind == .Group {
            if kit_dock_group(k, dock, i32(i), sample) {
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

        if !dock.drag.active && (sig.hovered || sig.dragging) {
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

    // 4. Active tab drag-and-drop: animated preview + outer pills / compass + ghost + release commit.
    if dock.drag.active {
        src_valid := dock.drag.src_group >= 0 && int(dock.drag.src_group) < DOCK_NODE_CAPACITY &&
            tree.nodes[dock.drag.src_group].kind == .Group &&
            dock.drag.src_tab >= 0 && dock.drag.src_tab < tree.nodes[dock.drag.src_group].tab_count

        if !src_valid {
            dock.drag = {}
        } else {
            src_tab_count := tree.nodes[dock.drag.src_group].tab_count
            target        := dock_hit_test_drop(
                dock, bounds, ui.input.mouse_pos_px,
                dock.drag.src_group, dock.drag.src_tab, src_tab_count,
                drop_mode, gap_phys_px, scale,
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
                        _ = ui_anim_rect(ui, &dock.drag.preview_rect, target.preview_rect, 26.0)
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

                // C. 4 centered outer-workspace edge pills (shown in BOTH `.Hybrid` & `.Compass` modes)
                can_outer := tree.maximized_group < 0 && (dock_group_count(tree) > 1 || src_tab_count > 1)
                if can_outer {
                    outer_zones := [4]Dock_Drop_Zone{ .Outer_Left, .Outer_Right, .Outer_Top, .Outer_Bottom }
                    for oz in outer_zones {
                        pill := dock_outer_pill_rect(bounds, oz, scale)
                        kit_draw_drop_button(ui, t, pill, oz, target.zone == oz, scale)
                    }
                }

                // D. 5-button Docking Compass inside the hovered pane (`.Compass` mode only)
                if drop_mode == .Compass && target.hovered_group >= 0 {
                    hg := target.hovered_group
                    if !(hg == dock.drag.src_group && src_tab_count <= 1) {
                        hr            := tree.nodes[hg].rect
                        compass_zones := [5]Dock_Drop_Zone{ .Center, .Left, .Right, .Top, .Bottom }
                        for cz in compass_zones {
                            if cz == .Center && hg == dock.drag.src_group do continue
                            btn := dock_compass_button_rect(hr, cz, scale)
                            kit_draw_drop_button(ui, t, btn, cz, target.zone == cz && target.target_group == hg, scale)
                        }
                    }
                }

                // E. Floating raised tab ghost pill tracking the cursor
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
    if dock.add_popup_group >= 0 {
        grp_valid := int(dock.add_popup_group) < DOCK_NODE_CAPACITY && tree.nodes[dock.add_popup_group].kind == .Group
        if !grp_valid || dock.drag.active {
            dock.add_popup_group = -1
        } else if input_consume_key_press(ui.events, .Escape) {
            dock.add_popup_group = -1
            changed              = true
        } else {
            COLS       :: 3
            rows       := (dock.view_count + COLS - 1) / COLS
            col_w_px   := 156.0 * scale
            row_h_px   := 22.0 * scale
            pad_px     := 8.0 * scale
            header_px  := 24.0 * scale
            pop_w_px   := col_w_px * COLS + pad_px * 2 + 8.0 * scale
            pop_h_px   := header_px + f32(rows) * row_h_px + pad_px * 2 + 6.0 * scale

            pop_x := clamp(dock.add_popup_anchor_px.x - pop_w_px, 8.0 * scale, max(ui.viewport_size_px.x - pop_w_px - 8.0 * scale, 8.0 * scale))
            pop_y := clamp(dock.add_popup_anchor_px.y + 4.0 * scale, 8.0 * scale, max(ui.viewport_size_px.y - pop_h_px - 8.0 * scale, 8.0 * scale))
            pop_rect := UI_Rect{ pop_x, pop_y, pop_w_px, pop_h_px }

            // Clicking outside the popover (after items had first chance) dismisses it cleanly.
            if dock.add_popup_group >= 0 {
                pop_style := UI_Box_Style{
                    fill_color       = t.menu,
                    border_color     = t.menu_edge,
                    borders_px       = borders_all(1),
                    radii_px         = radii_all(8),
                    shadow_color     = t.pop_shadow,
                    shadow_offset_px = { 0, 10 },
                    shadow_blur_px   = 26,
                }

                if ui_floating_col(ui, {
                    id            = "dock_add_popup",
                    floating_rect = pop_rect,
                    pad_px        = { 8, 8 },
                    gap_px        = 4,
                    style         = pop_style,
                    flags         = { .Clip_Children },
                }) {
                    kit_mono(k, "ADD VIEW TO PANE", .Dim, 10.5)
                    if ui_row(ui, { id = "add_cols", width = ui_grow(), gap_px = 4 }) {
                        for col in 0 ..< COLS {
                            if ui_col(ui, { id = fmt.tprintf("add_c_%d", col), width = ui_grow(), gap_px = 1 }) {
                                start := col * rows
                                end   := min(start + rows, dock.view_count)
                                for vi in start ..< end {
                                    v := &dock.views[vi]
                                    item_flags := UI_Box_Flags{ .Clickable, .Draw_Text }
                                    item_id    := ui_id_from_string(ui, fmt.tprintf("add_v_%s", v.id))
                                    item_sig   := ui_interact(ui, item_id, item_flags)
                                    if item_sig.clicked {
                                        if dock_add_tab(tree, dock.add_popup_group, v.id) {
                                            changed = true
                                        }
                                        dock.add_popup_group = -1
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
                                        size   = { ui_grow(), ui_px(21) },
                                        pad_px = { 6, 3 },
                                        style  = item_style,
                                        text   = v.title,
                                    })
                                }
                            }
                        }
                    }
                }

                if dock.add_popup_group >= 0 {
                    if down_pos, _, ok := input_consume_mouse_button(ui.events, ui.window, .Left, true); ok {
                        if !ui_rect_contains(pop_rect, down_pos) {
                            dock.add_popup_group = -1
                            changed              = true
                        }
                    }
                }
            }
        }
    }

    return changed
}
