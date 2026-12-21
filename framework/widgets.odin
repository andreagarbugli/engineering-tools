package framework

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:math"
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

Kit_Button_Variant :: enum u8 {
    Default, // Tactile neutral key
    Primary, // Accent (--lime) action
    Ghost,   // Transparent until hovered (toolbar / icon actions)
    Danger,  // Destructive (--over) action
}

Kit_Size :: enum u8 {
    Md, // 24 px default
    Sm, // 20 px compact
    Lg, // 30 px prominent
}

Kit_Button_Desc :: struct {
    variant:      Kit_Button_Variant,
    size:         Kit_Size,
    width:        UI_Size, // zero value = .Fit
    min_width_px: f32,
    disabled:     bool,
    align_left:   bool,
}

// Fixed-capacity UTF-8 text buffer (0 heap allocs; works with kit_text_field & kit_inspect_struct).
Text_Buf :: struct($N: int) {
    data: [N]u8,
    len:  int,
}

@(require_results)
text_buf_make :: proc($N: int, initial: string = "") -> (b: Text_Buf(N)) {
    n := min(len(initial), N)
    if n > 0 do copy(b.data[:], initial[:n])
    b.len = n
    return b
}

@(require_results)
text_buf_str :: proc(b: ^Text_Buf($N)) -> string {
    assert(b != nil)
    return string(b.data[:clamp(b.len, 0, N)])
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

@(private)
kit_tone_color :: proc(theme: ^UI_Theme, tone: Kit_Tone) -> Color_Rgba8_Packed {
    switch tone {
    case .Primary:   return theme.ink
    case .Secondary: return theme.ink2
    case .Dim:       return theme.dim
    case .Accent:    return theme.lime_line
    }
    return theme.ink
}

// =================================================================================================
// Surface Style Presets
// =================================================================================================

@(require_results)
style_island :: proc(theme: ^UI_Theme) -> UI_Box_Style {
    return UI_Box_Style{
        fill_color   = theme.isle,
        border_color = theme.edge,
        borders_px   = borders_all(1),
        radii_px     = radii_all(theme.radius_panel_px),
    }
}

@(require_results)
style_sheet :: proc(theme: ^UI_Theme) -> UI_Box_Style {
    return UI_Box_Style{
        fill_color   = theme.sheet,
        border_color = theme.edge2,
        borders_px   = borders_all(1),
        radii_px     = radii_all(theme.radius_panel_px),
    }
}

@(require_results)
style_well :: proc(theme: ^UI_Theme) -> UI_Box_Style {
    return UI_Box_Style{
        fill_color     = theme.well,
        fill_color_end = theme.well2,
        grad_stop      = 1.0,
        border_color   = theme.well_edge,
        borders_px     = borders_all(1),
        radii_px       = radii_all(theme.radius_well_px),
        inset_color    = theme.well_shadow,
        inset_px       = theme.well_inset_px,
    }
}

// =================================================================================================
// Kit Layout Containers (Single-Handle `kit` Wrappers Over UI Core)
// =================================================================================================

@(private = "file")
kit_pop_container :: proc(kit: UI_Kit, _: UI_Box_Desc, _: runtime.Source_Code_Location, entered: bool) {
    if !entered do return
    box_idx := kit.ui.parent_stack[kit.ui.parent_depth - 1]
    box_id  := kit.ui.boxes[box_idx].id
    flags   := kit.ui.boxes[box_idx].flags
    ui_pop_parent(kit.ui)

    if (.Scroll_Y in flags || .Scroll_X in flags) && .Hide_Scrollbars not_in flags {
        kit_scrollbar_overlay(kit, box_id, flags)
    }
}

@(deferred_in_out = kit_pop_container)
kit_row :: proc(kit: UI_Kit, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    return ui_push_container(kit.ui, .Row, desc, loc)
}

@(deferred_in_out = kit_pop_container)
kit_col :: proc(kit: UI_Kit, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    return ui_push_container(kit.ui, .Col, desc, loc)
}

@(deferred_in_out = kit_pop_container)
kit_card :: proc(kit: UI_Kit, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    card_desc := desc
    if card_desc.style == {} do card_desc.style = style_island(kit.theme)
    card_desc.flags += { .Clip_Children }
    return ui_push_container(kit.ui, .Col, card_desc, loc)
}

@(deferred_in_out = kit_pop_container)
kit_well :: proc(kit: UI_Kit, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    well_desc := desc
    if well_desc.style == {} do well_desc.style = style_well(kit.theme)
    well_desc.flags += { .Clip_Children }
    return ui_push_container(kit.ui, well_desc.axis, well_desc, loc)
}

@(deferred_in_out = kit_pop_container)
kit_scroll_col :: proc(kit: UI_Kit, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    scroll_desc := desc
    scroll_desc.flags += { .Scroll_Y }
    return ui_push_container(kit.ui, .Col, scroll_desc, loc)
}

@(deferred_in_out = kit_pop_container)
kit_scroll_row :: proc(kit: UI_Kit, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    scroll_desc := desc
    scroll_desc.flags += { .Scroll_X }
    return ui_push_container(kit.ui, .Row, scroll_desc, loc)
}

kit_spacer :: proc(kit: UI_Kit, weight: f32 = 1.0, loc := #caller_location) {
    ui_spacer(kit.ui, weight, loc)
}

// =================================================================================================
// Typography Shorthands
// =================================================================================================

kit_label :: proc(kit: UI_Kit, text: string, tone: Kit_Tone = .Primary, loc := #caller_location) {
    _ = ui_push_box(kit.ui, {
        id    = ui_id_from_string(kit.ui, "", loc),
        flags = { .Draw_Text },
        size  = { size_fit(), size_fit() },
        text  = text,
        style = UI_Box_Style{
            text_color   = kit_tone_color(kit.theme, tone),
            font_id      = kit.font,
            font_size_px = kit.font_size_px,
        },
    })
}

kit_label_f :: proc(
    kit:       UI_Kit,
    format:    string,
    args:      ..any,
    tone:      Kit_Tone = .Primary,
    allocator  := context.temp_allocator,
    loc        := #caller_location,
) {
    kit_label(kit, fmt.aprintf(format, ..args, allocator = allocator), tone, loc)
}

kit_paragraph :: proc(
    kit:      UI_Kit,
    text:     string,
    tone:     Kit_Tone         = .Secondary,
    overflow: UI_Text_Overflow = .Wrap_Word,
    loc       := #caller_location,
) {
    _ = ui_push_box(kit.ui, {
        id    = ui_id_from_string(kit.ui, "", loc),
        flags = { .Draw_Text },
        size  = { size_grow(), size_fit() },
        text  = text,
        style = UI_Box_Style{
            text_color    = kit_tone_color(kit.theme, tone),
            font_id       = kit.font,
            font_size_px  = kit.font_size_px,
            text_overflow = overflow,
        },
    })
}

kit_paragraph_f :: proc(
    kit:       UI_Kit,
    format:    string,
    args:      ..any,
    tone:      Kit_Tone         = .Secondary,
    overflow:  UI_Text_Overflow = .Wrap_Word,
    allocator  := context.temp_allocator,
    loc        := #caller_location,
) {
    kit_paragraph(kit, fmt.aprintf(format, ..args, allocator = allocator), tone, overflow, loc)
}

kit_heading :: proc(kit: UI_Kit, text: string, size_px: f32 = 13.0, loc := #caller_location) {
    heading_kit := kit
    heading_kit.font         = .Sans_600
    heading_kit.font_size_px = size_px
    kit_label(heading_kit, text, .Primary, loc)
}

kit_heading_f :: proc(
    kit:       UI_Kit,
    format:    string,
    args:      ..any,
    size_px:   f32 = 13.0,
    allocator  := context.temp_allocator,
    loc        := #caller_location,
) {
    kit_heading(kit, fmt.aprintf(format, ..args, allocator = allocator), size_px, loc)
}

kit_mono :: proc(kit: UI_Kit, text: string, tone: Kit_Tone = .Dim, size_px: f32 = 11.5, loc := #caller_location) {
    mono_kit := kit
    mono_kit.font         = .Mono_400
    mono_kit.font_size_px = size_px
    kit_label(mono_kit, text, tone, loc)
}

kit_mono_f :: proc(
    kit:       UI_Kit,
    format:    string,
    args:      ..any,
    tone:      Kit_Tone = .Dim,
    size_px:   f32      = 11.5,
    allocator  := context.temp_allocator,
    loc        := #caller_location,
) {
    kit_mono(kit, fmt.aprintf(format, ..args, allocator = allocator), tone, size_px, loc)
}

// =================================================================================================
// Interactive Combinator Widgets (Buttons, Switches, Tabs)
// =================================================================================================

kit_button :: proc(
    kit:   UI_Kit,
    label: string,
    desc:  Kit_Button_Desc = {},
    loc    := #caller_location,
) -> UI_Signal {
    theme := kit.theme
    flags := UI_Box_Flags{ .Draw_Text, .Clip_Children }
    if !desc.disabled {
        flags += { .Clickable, .Focusable }
    }
    id  := ui_id_from_string(kit.ui, label, loc)
    sig := ui_interact(kit.ui, id, flags)

    height_px: f32 = 24
    pad_px         := [2]f32{ 10, 4 }
    font_px:   f32 = 12.0
    switch desc.size {
    case .Sm:
        height_px = 20
        pad_px    = { 7, 2 }
        font_px   = 11.5
    case .Md:
        height_px = 24
        pad_px    = { 10, 4 }
        font_px   = 12.0
    case .Lg:
        height_px = 30
        pad_px    = { 14, 6 }
        font_px   = 13.0
    }

    style := UI_Box_Style{
        borders_px       = borders_all(1),
        radii_px         = radii_all(theme.radius_key_px),
        grad_stop        = 0.55,
        shadow_offset_px = { 0, theme.key_shadow_offset_y },
        shadow_blur_px   = theme.key_shadow_blur_px,
        inset_px         = theme.key_inset_px,
        font_id          = .Sans_500,
        font_size_px     = font_px,
        text_centered    = !desc.align_left,
        text_vcentered   = desc.align_left,
        text_overflow    = .Ellipsis,
        text_offset_y_px = 1.0 if sig.active else 0,
    }

    switch desc.variant {
    case .Primary:
        flags += { .Draw_Background, .Draw_Border }
        if !sig.active && !desc.disabled && theme.key_shadow_blur_px > 0 {
            flags += { .Draw_Shadow }
        }
        style.fill_color     = theme.key_primary1
        style.fill_color_mid = theme.key_primary2
        style.fill_color_end = theme.key_primary3
        style.border_color   = theme.key_primary_edge
        style.shadow_color   = theme.key_primary_shadow
        style.inset_color    = theme.key_primary_hi
        style.text_color     = theme.on_lime
        if sig.hovered {
            style.fill_color     = theme.key_primary_hover1
            style.fill_color_mid = theme.key_primary_hover2
            style.fill_color_end = theme.key_primary_hover3
        }
        if sig.active {
            style.fill_color     = theme.key_primary_active1
            style.fill_color_mid = theme.key_primary_active2
            style.fill_color_end = theme.key_primary_active3
            style.inset_color    = theme.key_active_inset
        }

    case .Default:
        flags += { .Draw_Background, .Draw_Border }
        if !sig.active && !desc.disabled && theme.key_shadow_blur_px > 0 {
            flags += { .Draw_Shadow }
        }
        style.fill_color     = theme.key1
        style.fill_color_mid = theme.key2
        style.fill_color_end = theme.key3
        style.border_color   = theme.key_edge
        style.shadow_color   = theme.key_shadow
        style.inset_color    = theme.hi
        style.text_color     = theme.ink
        if sig.hovered {
            style.fill_color     = theme.key_hover1
            style.fill_color_mid = theme.key_hover2
            style.fill_color_end = theme.key_hover3
            style.border_color   = theme.lit
        }
        if sig.active {
            style.fill_color     = theme.key_active1
            style.fill_color_mid = theme.key_active2
            style.fill_color_end = theme.key_active3
            style.inset_color    = theme.key_active_inset
        }

    case .Ghost:
        style.inset_px   = 0
        style.text_color = theme.ink if (sig.hovered || sig.active) else theme.ink2
        if sig.hovered || sig.active {
            flags += { .Draw_Background, .Draw_Border }
            style.fill_color     = theme.key_active1 if sig.active else theme.sel1
            style.fill_color_mid = style.fill_color
            style.fill_color_end = style.fill_color
            style.border_color   = theme.lit if sig.hovered else theme.edge2
        }

    case .Danger:
        flags += { .Draw_Background, .Draw_Border }
        if !sig.active && !desc.disabled && theme.key_shadow_blur_px > 0 {
            flags += { .Draw_Shadow }
        }
        style.fill_color     = theme.over
        style.fill_color_mid = theme.over
        style.fill_color_end = theme.over
        style.border_color   = theme.over
        style.shadow_color   = theme.key_shadow
        style.inset_color    = theme.hi
        style.text_color     = rgba8(255, 255, 255, 245)
        if sig.hovered {
            style.border_color = theme.lit
        }
        if sig.active {
            style.inset_color = theme.key_active_inset
        }
    }

    if desc.disabled {
        style.text_color = theme.dim
    }
    if sig.focused {
        flags += { .Draw_Border }
        style.border_color = theme.lime_line
    }

    _ = ui_push_box(kit.ui, {
        id          = id,
        flags       = flags,
        size        = { desc.width, size_px(height_px) },
        min_size_px = { desc.min_width_px, height_px },
        pad_px      = pad_px,
        style       = style,
        text        = ui_display_label(label),
    })

    return sig
}

kit_button_f :: proc(
    kit:       UI_Kit,
    format:    string,
    args:      ..any,
    desc:      Kit_Button_Desc = {},
    allocator  := context.temp_allocator,
    loc        := #caller_location,
) -> UI_Signal {
    return kit_button(kit, fmt.aprintf(format, ..args, allocator = allocator), desc, loc)
}

// Toggle switch composed purely from UI_Box_Flags (.Clickable | .Focusable) + a sunken track + knob.
kit_switch :: proc(kit: UI_Kit, label: string, value: ^bool, loc := #caller_location) -> UI_Signal {
    assert(value != nil)
    theme := kit.theme
    flags := UI_Box_Flags{ .Clickable, .Focusable }
    id    := ui_id_from_string(kit.ui, label, loc)
    sig   := ui_interact(kit.ui, id, flags)
    if sig.clicked {
        value^ = !value^
    }

    on := value^
    // Row container holds the pill track + text label; shares `id` for click/focus rect.
    if ui_row(kit.ui, { id = label, height = size_px(24), pad_px = { 2, 0 }, gap_px = 6, cross_align = .Center, flags = flags }, loc) {
        track_style := style_well(theme)
        track_style.radii_px = radii_all(8)
        if on {
            track_style.fill_color     = theme.lime
            track_style.fill_color_end = theme.lime
            track_style.border_color   = theme.key_primary_edge
            track_style.inset_px       = 0
        }
        if sig.focused {
            track_style.border_color = theme.lime_line
        } else if sig.hovered && !on {
            track_style.border_color = theme.lit
        }

        if ui_row(kit.ui, { id = "track", width = size_px(28), height = size_px(16), pad_px = { 2, 2 }, cross_align = .Center, style = track_style }) {
            if on do ui_spacer(kit.ui)
            _ = ui_push_box(kit.ui, {
                id    = ui_id_from_string(kit.ui, "knob"),
                flags = { .Draw_Background },
                size  = { size_px(12), size_px(12) },
                style = UI_Box_Style{
                    fill_color = theme.on_lime if on else theme.ink2,
                    radii_px   = radii_all(6),
                },
            })
        }

        display := ui_display_label(label)
        if len(display) > 0 {
            lbl := kit
            lbl.font_size_px = 12.0
            kit_label(lbl, display, .Primary if (sig.hovered || on) else .Secondary)
        }
    }

    return sig
}

// Workspace pill tab inside the titlebar's sunken --well strip.
kit_workspace_tab :: proc(kit: UI_Kit, label: string, selected: bool, loc := #caller_location) -> UI_Signal {
    theme := kit.theme
    flags := UI_Box_Flags{ .Clickable, .Focusable, .Draw_Text }
    id    := ui_id_from_string(kit.ui, label, loc)
    sig   := ui_interact(kit.ui, id, flags)

    style := UI_Box_Style{
        radii_px      = radii_all(5),
        font_id       = .Sans_500 if selected else .Sans_400,
        font_size_px  = 12.5,
        text_centered = true,
        text_color    = theme.ink if (selected || sig.hovered) else theme.dim,
    }
    if selected {
        flags += { .Draw_Background }
        if theme.key_shadow_blur_px > 0 do flags += { .Draw_Shadow }
        style.fill_color       = theme.face1
        style.fill_color_end   = theme.face2
        style.grad_stop        = 1.0
        style.inset_color      = theme.hi
        style.inset_px         = theme.key_inset_px
        style.shadow_color     = theme.key_shadow
        style.shadow_offset_px = { 0, theme.key_shadow_offset_y }
        style.shadow_blur_px   = theme.key_shadow_blur_px
    }
    if sig.focused {
        flags += { .Draw_Border }
        style.borders_px   = borders_all(1)
        style.border_color = theme.lime_line
    }

    _ = ui_push_box(kit.ui, {
        id     = id,
        flags  = flags,
        size   = { size_fit(), size_px(24) },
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
    kit:         UI_Kit,
    id_str:      string,
    display_val: string,
    placeholder: string,
    font_id:     Font_Id,
    width:       UI_Size,
    invalid:     bool,
    loc          := #caller_location,
) -> (res: UI_Text_Edit_Result, sig: UI_Signal) {
    theme   := kit.theme
    ui      := kit.ui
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

    style := style_well(theme)
    style.font_id        = font_id
    style.font_size_px   = font_px
    style.text_vcentered = true
    style.text_color     = theme.faint if is_empty else theme.ink
    if is_editing {
        style.text_offset_x_px = -ed.scroll_x_px / scale
        style.border_color     = theme.over if (invalid || ed.invalid) else theme.lime_line
    } else if invalid {
        style.border_color = theme.over
    } else if sig.hovered {
        style.border_color = theme.lit
    }

    _ = ui_push_box(ui, {
        id     = id,
        flags  = flags,
        size   = { width, size_px(24) },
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
            sel_lo := min(ed.cursor, ed.mark)
            sel_hi := max(ed.cursor, ed.mark)
            x0     := inner_left + ui_measure_text(ui, font_phys, string(ed.buf[:sel_lo]), font_id).x - ed.scroll_x_px
            x1     := inner_left + ui_measure_text(ui, font_phys, string(ed.buf[:sel_hi]), font_id).x - ed.scroll_x_px
            cx0    := clamp(x0, inner_left, inner_right)
            cx1    := clamp(x1, inner_left, inner_right)
            if cx1 > cx0 {
                _ = ui_push_box(ui, {
                    id            = ui_id_from_string(ui, fmt.tprintf("%s_sel", id_str), loc),
                    flags         = { .Floating, .Draw_Background },
                    floating_rect = { cx0, inner_top, cx1 - cx0, inner_h },
                    style         = UI_Box_Style{
                        fill_color = color_with_alpha(theme.lime_line, 72),
                        radii_px   = radii_all(2),
                    },
                })
            }
        }

        caret_x := inner_left + ui_measure_text(ui, font_phys, string(ed.buf[:ed.cursor]), font_id).x - ed.scroll_x_px
        if caret_x >= inner_left - 1.0 && caret_x <= inner_right + 1.0 {
            _ = ui_push_box(ui, {
                id            = ui_id_from_string(ui, fmt.tprintf("%s_caret", id_str), loc),
                flags         = { .Floating, .Draw_Background },
                floating_rect = { caret_x, inner_top, max(1.5 * scale, 1.0), inner_h },
                style         = UI_Box_Style{
                    fill_color = theme.over if (invalid || ed.invalid) else theme.lime_line,
                },
            })
        }
    }

    return res, sig
}

// Single-line text field editing a fixed byte buffer in place (0 heap allocs).
kit_text_field_slice :: proc(
    kit:         UI_Kit,
    id_str:      string,
    buf:         []u8,
    length:      ^int,
    placeholder: string  = "",
    width:       UI_Size = { .Grow, 1.0 },
    loc          := #caller_location,
) -> (changed: bool) {
    assert(length != nil)
    cur_len := clamp(length^, 0, len(buf))
    res, _  := kit_text_field_raw(kit, id_str, string(buf[:cur_len]), placeholder, .Sans_400, width, false, loc)

    if res.changed || res.committed {
        edited   := ui_text_edit_string(&kit.ui.text_edit)
        copy_len := min(len(edited), len(buf))
        if copy_len > 0 do mem.copy(raw_data(buf), raw_data(edited), copy_len)
        length^ = copy_len
        changed = true
    }
    return changed
}

kit_text_field_buf :: proc(
    kit:         UI_Kit,
    id_str:      string,
    buf:         ^Text_Buf($N),
    placeholder: string  = "",
    width:       UI_Size = { .Grow, 1.0 },
    loc          := #caller_location,
) -> bool {
    assert(buf != nil)
    return kit_text_field_slice(kit, id_str, buf.data[:], &buf.len, placeholder, width, loc)
}

kit_text_field :: proc{
    kit_text_field_buf,
    kit_text_field_slice,
}

// Validated unsigned integer field (Mono font + live range check + optional unit suffix).
kit_u32_field :: proc(
    kit:     UI_Kit,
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

    if ui_row(kit.ui, { id = fmt.tprintf("%s_row", id_str), width = width, gap_px = 6, cross_align = .Center }, loc) {
        res, _ := kit_text_field_raw(kit, id_str, display, "0", .Mono_400, size_grow(), false, loc)
        if res.editing {
            raw := strings.trim_space(ui_text_edit_string(&kit.ui.text_edit))
            parsed, ok := strconv.parse_u64(raw)
            kit.ui.text_edit.invalid = !ok || parsed < u64(min_val) || parsed > u64(max_val)
        }
        if res.committed {
            raw := strings.trim_space(ui_text_edit_string(&kit.ui.text_edit))
            if parsed, ok := strconv.parse_u64(raw); ok {
                clamped := u32(clamp(parsed, u64(min_val), u64(max_val)))
                if clamped != value^ {
                    value^  = clamped
                    changed = true
                }
            }
        }
        if len(unit) > 0 {
            kit_mono(kit, unit, .Dim, 11.5)
        }
    }
    return changed
}

// Validated f32 field (Mono font + live range check + optional unit suffix).
kit_f32_field :: proc(
    kit:     UI_Kit,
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

    if ui_row(kit.ui, { id = fmt.tprintf("%s_row", id_str), width = width, gap_px = 6, cross_align = .Center }, loc) {
        res, _ := kit_text_field_raw(kit, id_str, display, "0.0", .Mono_400, size_grow(), false, loc)
        if res.editing {
            raw := strings.trim_space(ui_text_edit_string(&kit.ui.text_edit))
            parsed, ok := strconv.parse_f64(raw)
            kit.ui.text_edit.invalid = !ok || f32(parsed) < min_val || f32(parsed) > max_val
        }
        if res.committed {
            raw := strings.trim_space(ui_text_edit_string(&kit.ui.text_edit))
            if parsed, ok := strconv.parse_f64(raw); ok {
                clamped := clamp(f32(parsed), min_val, max_val)
                if clamped != value^ {
                    value^  = clamped
                    changed = true
                }
            }
        }
        if len(unit) > 0 {
            kit_mono(kit, unit, .Dim, 11.5)
        }
    }
    return changed
}

// =================================================================================================
// Draggable Scrollbar Overlay
// =================================================================================================

UI_SCROLLBAR_MIN_THUMB_PX :: f32(20.0)

// Draws draggable vertical and/or horizontal scrollbars respecting `ui.scrollbar_mode`:
// - .Overlay_Auto_Hide: macOS/VS Code floating pill that fades smoothly when idle
// - .Overlay:           always-visible floating pill
// - .Gutter:            recessed track strip inside reserved layout gutter (zero overlap)
kit_scrollbar_overlay :: proc(kit: UI_Kit, scroll_id: UI_Id, flags: UI_Box_Flags = { .Scroll_Y }) {
    ui    := kit.ui
    theme := kit.theme
    entry := ui_scroll_entry_ptr(ui, scroll_id)
    if entry == nil do return

    offset  := entry.offset_px
    content := entry.content_px
    view    := entry.view_px

    rect, has_rect := ui_last_rect(ui, scroll_id)
    if !has_rect do return

    show_y := .Scroll_Y in flags && content.y > view.y + 0.5 && view.y > 0 && rect.height_px > 8
    show_x := .Scroll_X in flags && content.x > view.x + 0.5 && view.x > 0 && rect.width_px > 8
    if !show_y && !show_x do return

    scale        := ui.dpi_scale
    is_gutter    := ui.scrollbar_mode == .Gutter
    gutter_px    := ui_metric_scrollbar_gutter_px(theme.metrics) * scale
    min_thumb_px := ui_metric_scrollbar_min_thumb_px(theme.metrics) * scale
    pad          := (2.0 * scale) if is_gutter else (4.0 * scale)
    corner_gap   := (gutter_px if is_gutter else (8.0 * scale)) if (show_y && show_x) else 0
    thumb_th     := max((5.0 if is_gutter else 4.0) * scale, 2.0)

    // Pre-interact with thumb IDs so dragging keeps Overlay_Auto_Hide visible at 100% opacity.
    sb_y_id  := ui_id_from_int(ui, "sb_y", int(scroll_id))
    sb_x_id  := ui_id_from_int(ui, "sb_x", int(scroll_id))
    sb_y_sig := ui_interact(ui, sb_y_id, { .Clickable, .Draggable, .Floating }) if show_y else {}
    sb_x_sig := ui_interact(ui, sb_x_id, { .Clickable, .Draggable, .Floating }) if show_x else {}

    alpha: f32 = 1.0
    if ui.scrollbar_mode == .Overlay_Auto_Hide {
        container_hovered := ui_pointer_allowed(ui) &&
            ui.input.mouse_window == ui.window &&
            ui_rect_contains(rect, ui.input.mouse_pos_px)
        want_visible := container_hovered || sb_y_sig.hovered || sb_y_sig.dragging || sb_x_sig.hovered || sb_x_sig.dragging
        target_alpha := f32(1.0) if want_visible else f32(0.0)
        fade_speed   := f32(18.0) if want_visible else f32(4.5)
        _ = ui_anim_f32(ui, &entry.thumb_alpha, target_alpha, fade_speed, 0.01)
        alpha = clamp(entry.thumb_alpha, 0.0, 1.0)
    } else {
        entry.thumb_alpha = 1.0
    }

    if show_y {
        track_h    := max(rect.height_px - pad * 2 - corner_gap, 1.0)
        thumb_h    := clamp(track_h * (view.y / content.y), min_thumb_px, track_h)
        max_scroll := max(content.y - view.y, 1.0)
        scroll_y   := offset.y
        thumb_y    := rect.y_px + pad + (track_h - thumb_h) * clamp(scroll_y / max_scroll, 0.0, 1.0)

        if sb_y_sig.dragging && track_h > thumb_h {
            delta_scroll := sb_y_sig.drag_delta_px.y * (max_scroll / (track_h - thumb_h))
            ui_scroll_set_y(ui, scroll_id, scroll_y + delta_scroll)
            scroll_y = clamp(scroll_y + delta_scroll, 0, max_scroll)
            thumb_y  = rect.y_px + pad + (track_h - thumb_h) * (scroll_y / max_scroll)
        }

        if is_gutter {
            _ = ui_push_box(ui, {
                id            = ui_id_from_int(ui, "sb_yt", int(scroll_id)),
                flags         = { .Floating, .Draw_Background, .Draw_Border },
                floating_rect = { rect.x_px + rect.width_px - gutter_px, rect.y_px, gutter_px, rect.height_px },
                style         = UI_Box_Style{
                    fill_color   = theme.face1,
                    border_color = theme.hair,
                    borders_px   = { 0, 0, 0, 1 },
                },
            })
        }

        if alpha > 0.02 || is_gutter {
            base_color  := theme.lime_line if sb_y_sig.dragging else (theme.ink2 if sb_y_sig.hovered else theme.lit)
            base_alpha  := u8(255) if (sb_y_sig.dragging || sb_y_sig.hovered) else u8(180)
            fill_color  := color_with_alpha(base_color, u8(f32(base_alpha) * alpha))
            thumb_x_pos := (rect.x_px + rect.width_px - (gutter_px + thumb_th) * 0.5) if is_gutter else (rect.x_px + rect.width_px - thumb_th - 3.0 * scale)
            _ = ui_push_box(ui, {
                id            = sb_y_id,
                flags         = { .Floating, .Draw_Background },
                floating_rect = { thumb_x_pos, thumb_y, thumb_th, thumb_h },
                style         = UI_Box_Style{
                    fill_color = fill_color,
                    radii_px   = radii_all(2.5),
                },
            })
        } else {
            // Keep invisible hit-rect registered for hover/drag wake-up in Auto-Hide mode.
            _ = ui_push_box(ui, {
                id            = sb_y_id,
                flags         = { .Floating },
                floating_rect = { rect.x_px + rect.width_px - thumb_th - 3.0 * scale, thumb_y, thumb_th, thumb_h },
            })
        }
    }

    if show_x {
        track_w    := max(rect.width_px - pad * 2 - corner_gap, 1.0)
        thumb_w    := clamp(track_w * (view.x / content.x), min_thumb_px, track_w)
        max_scroll := max(content.x - view.x, 1.0)
        scroll_x   := offset.x
        thumb_x    := rect.x_px + pad + (track_w - thumb_w) * clamp(scroll_x / max_scroll, 0.0, 1.0)

        if sb_x_sig.dragging && track_w > thumb_w {
            delta_scroll := sb_x_sig.drag_delta_px.x * (max_scroll / (track_w - thumb_w))
            ui_scroll_set_x(ui, scroll_id, scroll_x + delta_scroll)
            scroll_x = clamp(scroll_x + delta_scroll, 0, max_scroll)
            thumb_x  = rect.x_px + pad + (track_w - thumb_w) * (scroll_x / max_scroll)
        }

        if is_gutter {
            _ = ui_push_box(ui, {
                id            = ui_id_from_int(ui, "sb_xt", int(scroll_id)),
                flags         = { .Floating, .Draw_Background, .Draw_Border },
                floating_rect = { rect.x_px, rect.y_px + rect.height_px - gutter_px, rect.width_px - (gutter_px if show_y else 0), gutter_px },
                style         = UI_Box_Style{
                    fill_color   = theme.face1,
                    border_color = theme.hair,
                    borders_px   = { 1, 0, 0, 0 },
                },
            })
        }

        if alpha > 0.02 || is_gutter {
            base_color  := theme.lime_line if sb_x_sig.dragging else (theme.ink2 if sb_x_sig.hovered else theme.lit)
            base_alpha  := u8(255) if (sb_x_sig.dragging || sb_x_sig.hovered) else u8(180)
            fill_color  := color_with_alpha(base_color, u8(f32(base_alpha) * alpha))
            thumb_y_pos := (rect.y_px + rect.height_px - (gutter_px + thumb_th) * 0.5) if is_gutter else (rect.y_px + rect.height_px - thumb_th - 3.0 * scale)
            _ = ui_push_box(ui, {
                id            = sb_x_id,
                flags         = { .Floating, .Draw_Background },
                floating_rect = { thumb_x, thumb_y_pos, thumb_w, thumb_th },
                style         = UI_Box_Style{
                    fill_color = fill_color,
                    radii_px   = radii_all(2.5),
                },
            })
        } else {
            _ = ui_push_box(ui, {
                id            = sb_x_id,
                flags         = { .Floating },
                floating_rect = { thumb_x, rect.y_px + rect.height_px - thumb_th - 3.0 * scale, thumb_w, thumb_th },
            })
        }
    }
}

// =================================================================================================
// Tier-1 Atomic Controls: Divider, Badge, Progress Bar, Checkbox, Segmented, Section, Slider,
// Drag Scrubber, Dropdown, & Tooltip
// =================================================================================================

// Horizontal 1 px hairline divider (with optional centered dim label).
kit_divider :: proc(kit: UI_Kit, label: string = "", loc := #caller_location) {
    theme := kit.theme
    if len(label) == 0 {
        _ = ui_push_box(kit.ui, {
            id    = ui_id_from_string(kit.ui, "__div", loc),
            flags = { .Draw_Background },
            size  = { size_grow(), size_px(1) },
            style = UI_Box_Style{ fill_color = theme.hair },
        })
        return
    }
    if ui_row(kit.ui, { id = "__div_lbl", width = size_grow(), gap_px = 8, cross_align = .Center }, loc) {
        _ = ui_push_box(kit.ui, {
            id    = ui_id_from_string(kit.ui, "__dl"),
            flags = { .Draw_Background },
            size  = { size_grow(), size_px(1) },
            style = UI_Box_Style{ fill_color = theme.hair },
        })
        kit_mono(kit, label, .Dim, 10.5)
        _ = ui_push_box(kit.ui, {
            id    = ui_id_from_string(kit.ui, "__dr"),
            flags = { .Draw_Background },
            size  = { size_grow(), size_px(1) },
            style = UI_Box_Style{ fill_color = theme.hair },
        })
    }
}

Kit_Badge_Tone :: enum u8 {
    Neutral,
    Accent,
    Success,
    Warn,
    Danger,
}

// Compact rounded status pill (`OK`, `WARN`, `ERR`, `802.1Qbv`).
kit_badge :: proc(kit: UI_Kit, text: string, tone: Kit_Badge_Tone = .Neutral, loc := #caller_location) {
    theme      := kit.theme
    bg_color   := theme.face1
    edge_color := theme.edge2
    text_color := theme.ink2
    switch tone {
    case .Neutral:
    case .Accent:
        bg_color   = color_with_alpha(theme.lime, 36)
        edge_color = theme.lime_line
        text_color = theme.lime_line
    case .Success:
        bg_color   = color_with_alpha(theme.ok, 36)
        edge_color = theme.ok
        text_color = theme.ok
    case .Warn:
        bg_color   = color_with_alpha(theme.amber, 36)
        edge_color = theme.amber
        text_color = theme.amber
    case .Danger:
        bg_color   = color_with_alpha(theme.over, 40)
        edge_color = theme.over
        text_color = theme.over
    }

    _ = ui_push_box(kit.ui, {
        id     = ui_id_from_string(kit.ui, text, loc),
        flags  = { .Draw_Background, .Draw_Border, .Draw_Text },
        size   = { size_fit(), size_px(18) },
        pad_px = { 7, 0 },
        text   = text,
        style  = UI_Box_Style{
            fill_color    = bg_color,
            border_color  = edge_color,
            borders_px    = borders_all(1),
            radii_px      = radii_all(9),
            font_id       = .Mono_500,
            font_size_px  = 10.5,
            text_centered = true,
            text_color    = text_color,
        },
    })
}

// Sunken horizontal progress bar with accent fill and optional centered mono label.
kit_progress_bar :: proc(
    kit:       UI_Kit,
    fraction:  f32,
    label:     string  = "",
    width:     UI_Size = { .Grow, 1.0 },
    height_px: f32     = 18.0,
    loc        := #caller_location,
) {
    theme   := kit.theme
    clamped := clamp(fraction, 0.0, 1.0)
    track_style := style_well(theme)
    track_style.radii_px = radii_all(height_px * 0.5)

    track_id := ui_id_from_string(kit.ui, "__prog", loc)
    if ui_row(kit.ui, { id = "__prog", width = width, height = size_px(height_px), flags = { .Clip_Children }, style = track_style }, loc) {
        if clamped > 0.0 {
            _ = ui_push_box(kit.ui, {
                id    = ui_id_from_string(kit.ui, "__fill"),
                flags = { .Draw_Background },
                size  = { size_percent(clamped), size_grow() },
                style = UI_Box_Style{
                    fill_color = theme.lime,
                    radii_px   = radii_all(height_px * 0.5),
                },
            })
        }
        if len(label) > 0 {
            if rect, has_rect := ui_last_rect(kit.ui, track_id); has_rect {
                _ = ui_push_box(kit.ui, {
                    id            = ui_id_from_string(kit.ui, "__plbl"),
                    flags         = { .Floating, .Draw_Text },
                    floating_rect = rect,
                    text          = label,
                    style         = UI_Box_Style{
                        font_id       = .Mono_500,
                        font_size_px  = 10.5,
                        text_centered = true,
                        text_color    = theme.on_lime if clamped > 0.52 else theme.ink,
                    },
                })
            }
        }
    }
}

// Checkbox with optional indeterminate (`-`) state for partial multi-selection.
kit_checkbox :: proc(
    kit:           UI_Kit,
    label:         string,
    value:         ^bool,
    indeterminate: bool = false,
    loc            := #caller_location,
) -> UI_Signal {
    assert(value != nil)
    theme  := kit.theme
    flags  := UI_Box_Flags{ .Clickable, .Focusable }
    box_id := ui_id_from_string(kit.ui, label, loc)
    signal := ui_interact(kit.ui, box_id, flags)
    if signal.clicked {
        value^ = !value^
    }

    checked := value^
    is_lit  := checked || indeterminate
    if ui_row(kit.ui, { id = label, height = size_px(22), pad_px = { 2, 0 }, gap_px = 7, cross_align = .Center, flags = flags }, loc) {
        check_style := style_well(theme)
        check_style.radii_px      = radii_all(4)
        check_style.font_id       = .Mono_600
        check_style.font_size_px  = 11.0
        check_style.text_centered = true
        if is_lit {
            check_style.fill_color   = theme.lime
            check_style.border_color = theme.key_primary_edge
            check_style.inset_px     = 0
            check_style.text_color   = theme.on_lime
        }
        if signal.focused {
            check_style.border_color = theme.lime_line
        } else if signal.hovered && !is_lit {
            check_style.border_color = theme.lit
        }

        mark := "-" if indeterminate else ("v" if checked else "")
        _ = ui_push_box(kit.ui, {
            id    = ui_id_from_string(kit.ui, "__chk"),
            flags = { .Draw_Background, .Draw_Border } | ({ .Draw_Text } if len(mark) > 0 else {}),
            size  = { size_px(16), size_px(16) },
            style = check_style,
            text  = mark,
        })

        display := ui_display_label(label)
        if len(display) > 0 {
            lbl := kit
            lbl.font_size_px = 12.0
            kit_label(lbl, display, .Primary if (signal.hovered || is_lit) else .Secondary)
        }
    }
    return signal
}

// Mutually-exclusive pill control inside a sunken well (replaces repeated mode-button loops).
kit_segmented :: proc(
    kit:      UI_Kit,
    id_str:   string,
    options:  []string,
    selected: ^int,
    loc       := #caller_location,
) -> (changed: bool) {
    assert(selected != nil)
    theme := kit.theme
    well_style := style_well(theme)
    well_style.radii_px = radii_all(6)

    if ui_row(kit.ui, { id = id_str, pad_px = { 2, 2 }, gap_px = 2, cross_align = .Center, style = well_style }, loc) {
        for opt_idx in 0 ..< len(options) {
            is_active := selected^ == opt_idx
            btn_flags := UI_Box_Flags{ .Clickable, .Focusable, .Draw_Text }
            btn_id    := ui_id_from_int(kit.ui, "__seg", opt_idx)
            btn_sig   := ui_interact(kit.ui, btn_id, btn_flags)
            if btn_sig.clicked && !is_active {
                selected^ = opt_idx
                changed   = true
            }

            btn_style := UI_Box_Style{
                radii_px      = radii_all(4),
                font_id       = .Sans_500 if is_active else .Sans_400,
                font_size_px  = 11.5,
                text_centered = true,
                text_color    = theme.ink if (is_active || btn_sig.hovered) else theme.dim,
            }
            if is_active {
                btn_flags             += { .Draw_Background }
                btn_style.fill_color   = theme.face1
                btn_style.fill_color_end = theme.face2
                btn_style.grad_stop    = 1.0
                btn_style.inset_color  = theme.hi
                btn_style.inset_px     = theme.key_inset_px
            }
            _ = ui_push_box(kit.ui, {
                id     = btn_id,
                flags  = btn_flags,
                size   = { size_fit(), size_px(20) },
                pad_px = { 9, 0 },
                style  = btn_style,
                text   = options[opt_idx],
            })
        }
    }
    return changed
}

@(private = "file")
kit_section_pop :: proc(kit: UI_Kit, _: string, _: ^bool, _: runtime.Source_Code_Location, entered: bool) {
    if entered do ui_pop_parent(kit.ui)
}

// Collapsible accordion section (`if fw.kit_section(kit, "Timing", &open) { ... }`).
@(deferred_in_out = kit_section_pop)
kit_section :: proc(
    kit:   UI_Kit,
    label: string,
    open:  ^bool,
    loc    := #caller_location,
) -> bool {
    assert(open != nil)
    theme   := kit.theme
    hdr_id  := ui_id_from_string(kit.ui, label, loc)
    hdr_sig := ui_interact(kit.ui, hdr_id, { .Clickable, .Focusable })
    if hdr_sig.clicked {
        open^ = !open^
    }

    hdr_style := UI_Box_Style{
        radii_px     = radii_all(4),
        borders_px   = { 0, 0, 1, 0 },
        border_color = theme.hair,
    }
    if hdr_sig.hovered {
        hdr_style.fill_color = theme.face1
    }
    if ui_row(kit.ui, { id = label, width = size_grow(), height = size_px(24), pad_px = { 4, 0 }, gap_px = 6, cross_align = .Center, flags = { .Clickable, .Focusable }, style = hdr_style }, loc) {
        _ = ui_push_box(kit.ui, {
            id    = ui_id_from_string(kit.ui, "__sec_chev"),
            flags = { .Draw_Text },
            size  = { size_px(14), size_px(16) },
            text  = "v" if open^ else ">",
            style = UI_Box_Style{
                font_id       = .Mono_500,
                font_size_px  = 10.5,
                text_centered = true,
                text_color    = theme.lime_line if open^ else theme.dim,
            },
        })
        kit_heading(kit, ui_display_label(label), 12.0)
    }

    if !open^ do return false
    return ui_push_container(kit.ui, .Col, {
        id     = fmt.tprintf("%s_body", label),
        width  = size_grow(),
        pad_px = { 10, 6 },
        gap_px = 6,
    }, loc)
}

// Generic horizontal numeric slider supporting any float or integer type (`f32`, `f64`, `int`, `u32`, etc.).
kit_slider :: proc(
    kit:     UI_Kit,
    id_str:  string,
    value:   ^$T,
    min_val: T,
    max_val: T,
    format:  string  = "",
    width:   UI_Size = { .Grow, 1.0 },
    loc      := #caller_location,
) -> (changed: bool) where intrinsics.type_is_numeric(T) {
    assert(value != nil && max_val > min_val)
    theme := kit.theme
    ui    := kit.ui
    scale := ui.dpi_scale
    min_f := f64(min_val)
    max_f := f64(max_val)

    if ui_row(ui, { id = fmt.tprintf("%s_row", id_str), width = width, height = size_px(22), gap_px = 8, cross_align = .Center }, loc) {
        track_id  := ui_id_from_string(ui, id_str, loc)
        track_sig := ui_interact(ui, track_id, { .Clickable, .Draggable, .Focusable })
        if track_sig.pressed || track_sig.dragging {
            if track_sig.rect.width_px > 1.0 {
                norm_f  := clamp(f64(ui.input.mouse_pos_px.x - track_sig.rect.x_px) / f64(track_sig.rect.width_px), 0.0, 1.0)
                raw_val := min_f + norm_f * (max_f - min_f)
                new_val: T
                when intrinsics.type_is_integer(T) {
                    new_val = T(clamp(math.round(raw_val), min_f, max_f))
                } else {
                    new_val = T(clamp(raw_val, min_f, max_f))
                }
                if new_val != value^ {
                    value^  = new_val
                    changed = true
                }
            }
            ui.desired_cursor = .Hand
        } else if track_sig.hovered {
            ui.desired_cursor = .Hand
        }

        norm := f32(clamp((f64(value^) - min_f) / (max_f - min_f), 0.0, 1.0))
        track_style := style_well(theme)
        track_style.radii_px = radii_all(3)
        if ui_row(ui, { id = id_str, width = size_grow(), height = size_px(6), flags = { .Clickable, .Draggable, .Focusable }, style = track_style }, loc) {
            if norm > 0.0 {
                _ = ui_push_box(ui, {
                    id    = ui_id_from_string(ui, "__sfill"),
                    flags = { .Draw_Background },
                    size  = { size_percent(norm), size_grow() },
                    style = UI_Box_Style{
                        fill_color = theme.lime,
                        radii_px   = radii_all(3),
                    },
                })
            }
            if track_sig.rect.width_px > 0 {
                thumb_sz := 14.0 * scale
                thumb_x  := track_sig.rect.x_px + norm * track_sig.rect.width_px - thumb_sz * 0.5
                thumb_y  := track_sig.rect.y_px + (track_sig.rect.height_px - thumb_sz) * 0.5
                _ = ui_push_box(ui, {
                    id            = ui_id_from_string(ui, "__sthumb"),
                    flags         = { .Floating, .Draw_Background, .Draw_Border },
                    floating_rect = { thumb_x, thumb_y, thumb_sz, thumb_sz },
                    style         = UI_Box_Style{
                        fill_color   = theme.ink if (track_sig.dragging || track_sig.hovered) else theme.face1,
                        border_color = theme.lime_line if (track_sig.dragging || track_sig.focused) else theme.lit,
                        borders_px   = borders_all(1.5),
                        radii_px     = radii_all(7),
                    },
                })
            }
        }
        default_fmt := "%d" when intrinsics.type_is_integer(T) else "%.2f"
        active_fmt  := format if len(format) > 0 else default_fmt
        kit_mono_f(kit, active_fmt, value^, tone = .Primary if track_sig.dragging else .Secondary, size_px = 11.5)
    }
    return changed
}

// Generic Blender/ImGui-style horizontal drag scrubber supporting any float or integer type (Shift = 0.1x fine).
kit_drag :: proc(
    kit:     UI_Kit,
    id_str:  string,
    value:   ^$T,
    min_val: T       = min(T),
    max_val: T       = max(T),
    speed:   f64     = 0.05,
    format:  string  = "",
    unit:    string  = "",
    width:   UI_Size = { .Grow, 1.0 },
    loc      := #caller_location,
) -> (changed: bool) where intrinsics.type_is_numeric(T) {
    assert(value != nil)
    theme  := kit.theme
    ui     := kit.ui
    box_id := ui_id_from_string(ui, id_str, loc)
    signal := ui_interact(ui, box_id, { .Clickable, .Draggable, .Focusable })
    min_f  := f64(min_val)
    max_f  := f64(max_val)

    if signal.pressed {
        ui.drag_start_value = f64(value^)
    }
    if signal.dragging {
        step_scale := speed * (0.1 if (.Shift in ui.input.modifiers) else 1.0)
        delta_px   := f64(signal.drag_total_px.x) / f64(max(ui.dpi_scale, 0.25))
        raw_val    := clamp(ui.drag_start_value + delta_px * step_scale, min_f, max_f)
        new_val: T
        when intrinsics.type_is_integer(T) {
            new_val = T(clamp(math.round(raw_val), min_f, max_f))
        } else {
            new_val = T(raw_val)
        }
        if new_val != value^ {
            value^  = new_val
            changed = true
        }
        ui.desired_cursor = .Resize_EW
    } else if signal.hovered {
        ui.desired_cursor = .Resize_EW
    }

    box_style := style_well(theme)
    box_style.font_id       = .Mono_400
    box_style.font_size_px  = 12.0
    box_style.text_centered = true
    box_style.text_color    = theme.lime_line if signal.dragging else theme.ink
    if signal.dragging || signal.focused {
        box_style.border_color = theme.lime_line
    } else if signal.hovered {
        box_style.border_color = theme.lit
    }

    default_fmt := "%d" when intrinsics.type_is_integer(T) else "%.2f"
    active_fmt  := format if len(format) > 0 else default_fmt
    formatted   := fmt.tprintf(active_fmt, value^)
    display     := formatted if len(unit) == 0 else fmt.tprintf("%s %s", formatted, unit)
    _ = ui_push_box(ui, {
        id     = box_id,
        flags  = { .Clickable, .Draggable, .Focusable, .Draw_Background, .Draw_Border, .Draw_Text, .Clip_Children },
        size   = { width, size_px(24) },
        pad_px = { 8, 0 },
        style  = box_style,
        text   = display,
    })
    return changed
}

// Public dropdown select with floating modal `ui_overlay` menu (0 caller popup state needed).
kit_dropdown :: proc(
    kit:      UI_Kit,
    id_str:   string,
    options:  []string,
    selected: ^int,
    width:    UI_Size = { .Grow, 1.0 },
    loc       := #caller_location,
) -> (changed: bool) {
    assert(selected != nil)
    if len(options) == 0 do return false

    theme   := kit.theme
    ui      := kit.ui
    scale   := ui.dpi_scale
    drop_id := ui_id_from_string(ui, id_str, loc)
    is_open := ui.open_popup_id == drop_id

    cur_idx   := clamp(selected^, 0, len(options) - 1)
    cur_label := fmt.tprintf("%s  v###%s", options[cur_idx], id_str)
    if kit_button(kit, cur_label, { variant = .Default, width = width, align_left = true }, loc).clicked {
        ui.open_popup_id = UI_ID_NIL if is_open else drop_id
        is_open = ui.open_popup_id == drop_id
    }

    if is_open {
        if input_consume_key_press(ui.events, .Escape) {
            ui.open_popup_id = UI_ID_NIL
            return false
        }

        if anchor, has_anchor := ui_last_rect(ui, ui_id_from_string(ui, cur_label, loc)); has_anchor {
            item_h_px := 24.0 * scale
            pop_w     := max(anchor.width_px, 140.0 * scale)
            pop_h     := min(f32(len(options)) * item_h_px + 8.0 * scale, 240.0 * scale)
            pop_x     := clamp(anchor.x_px, 4.0 * scale, max(ui.viewport_size_px.x - pop_w - 4.0 * scale, 4.0 * scale))
            pop_y     := anchor.y_px + anchor.height_px + 2.0 * scale
            if pop_y + pop_h > ui.viewport_size_px.y - 4.0 * scale {
                pop_y = max(anchor.y_px - pop_h - 2.0 * scale, 4.0 * scale)
            }
            pop_rect := UI_Rect{ x_px = pop_x, y_px = pop_y, width_px = pop_w, height_px = pop_h }

            // Click outside closes popup cleanly
            if !ui_rect_contains(pop_rect, ui.input.mouse_pos_px) && !ui_rect_contains(anchor, ui.input.mouse_pos_px) {
                if _, _, clicked_out := input_consume_mouse_button(ui.events, ui.window, .Left, true); clicked_out {
                    ui.open_popup_id = UI_ID_NIL
                    return false
                }
            }

            pop_style := UI_Box_Style{
                fill_color       = theme.menu,
                border_color     = theme.menu_edge,
                borders_px       = borders_all(1),
                radii_px         = radii_all(6),
                shadow_color     = theme.pop_shadow,
                shadow_offset_px = { 0, 8 },
                shadow_blur_px   = 18,
            }
            if ui_overlay(ui, { id = fmt.tprintf("%s_pop", id_str), floating_rect = pop_rect, pad_px = { 4, 4 }, gap_px = 2, flags = { .Scroll_Y }, style = pop_style }, modal = true) {
                for opt_idx in 0 ..< len(options) {
                    opt_active := opt_idx == cur_idx
                    variant: Kit_Button_Variant = .Primary if opt_active else .Ghost
                    if kit_button_f(kit, "%s###dd_opt_%d", options[opt_idx], opt_idx, desc = { variant = variant, size = .Sm, width = size_grow(), align_left = true }).clicked {
                        if opt_idx != selected^ {
                            selected^ = opt_idx
                            changed   = true
                        }
                        ui.open_popup_id = UI_ID_NIL
                    }
                }
            }
        }
    }
    return changed
}

// Floating cursor-anchored tooltip (clamped inside viewport bounds).
kit_tooltip :: proc(kit: UI_Kit, show: bool, text: string, loc := #caller_location) {
    if !show || len(text) == 0 do return
    theme   := kit.theme
    ui      := kit.ui
    scale   := ui.dpi_scale
    font_px := 11.5 * scale
    text_sz := ui_measure_text(ui, font_px, text, .Sans_400)
    pad_x   := 8.0 * scale
    pad_y   := 5.0 * scale
    tip_w   := math.ceil(text_sz.x) + pad_x * 2.0
    tip_h   := math.ceil(text_sz.y) + pad_y * 2.0

    tip_x := clamp(ui.input.mouse_pos_px.x + 12.0 * scale, 4.0 * scale, max(ui.viewport_size_px.x - tip_w - 4.0 * scale, 4.0 * scale))
    tip_y := ui.input.mouse_pos_px.y + 18.0 * scale
    if tip_y + tip_h > ui.viewport_size_px.y - 4.0 * scale {
        tip_y = max(ui.input.mouse_pos_px.y - tip_h - 8.0 * scale, 4.0 * scale)
    }

    tip_style := UI_Box_Style{
        fill_color       = theme.menu,
        border_color     = theme.menu_edge,
        borders_px       = borders_all(1),
        radii_px         = radii_all(5),
        shadow_color     = theme.pop_shadow,
        shadow_offset_px = { 0, 4 },
        shadow_blur_px   = 12,
        font_id          = .Sans_400,
        font_size_px     = 11.5,
        text_centered    = true,
        text_color       = theme.ink,
    }
    ui_push_parent(ui, UI_BOX_ROOT)
    defer ui_pop_parent(ui)
    _ = ui_push_box(ui, {
        id            = ui_id_from_string(ui, "__tooltip", loc),
        flags         = { .Floating, .Draw_Background, .Draw_Border, .Draw_Shadow, .Draw_Text },
        layer         = UI_LAYER_COUNT - 1, // Topmost layer (above modals & dropdowns)
        floating_rect = { tip_x, tip_y, tip_w, tip_h },
        style         = tip_style,
        text          = text,
    })
}

Kit_Image_Desc :: struct {
    width:         UI_Size,
    height:        UI_Size,
    uv_rect:       [4]f32,           // {0,0,0,0} -> full {0,0,1,1} (set sub-rect for sprite/icon atlases)
    radii_px:      f32,              // Logical corner radius
    border_px:     f32,              // Optional 1 px border
    border_color:  Color_Rgba8_Packed,
    tint:          Color_Rgba8_Packed, // 0 -> opaque white (untinted)
    force_nearest: bool,               // Override texture filter to crisp pixel-grid nearest sampling
}

@(private = "file")
Kit_Image_Draw_Ctx :: struct {
    tex_slot:     u16,
    nearest:      bool,
    uv_rect:      [4]f32,
    radii_px:     f32,
    border_px:    f32,
    border_color: Color_Rgba8_Packed,
    tint:         Color_Rgba8_Packed,
}

@(private = "file")
kit_image_draw_callback :: proc(ui: ^UI_State, box: ^UI_Box, user_data: rawptr) {
    ctx := cast(^Kit_Image_Draw_Ctx)user_data
    if ctx == nil do return

    scale      := max(ui.dpi_scale, 0.25)
    prim_flags := Primitive_Flags{ .Nearest } if ctx.nearest else Primitive_Flags{}

    ui_push_primitive(ui, Primitive_Instance{
        pos_px       = { box.rect.x_px, box.rect.y_px },
        size_px      = { box.rect.width_px, box.rect.height_px },
        radii_px     = radii_all(ctx.radii_px * scale),
        borders_px   = borders_all(ctx.border_px) if ctx.border_px > 0 else {},
        clip_px      = box.clip_px,
        uv_rect      = ctx.uv_rect,
        fill_color   = ctx.tint,
        border_color = ctx.border_color,
        kind         = .Image,
        flags        = prim_flags,
        tex_slot     = ctx.tex_slot,
    })
}

kit_image :: proc(
    kit:    UI_Kit,
    handle: RHI_Texture_Handle,
    desc:   Kit_Image_Desc = {},
    loc     := #caller_location,
) {
    rhi := kit.ui.rhi
    tex_w, tex_h, filter, valid := rhi_texture_info(rhi, handle)
    tex_slot, _ := rhi_texture_slot(rhi, handle)

    width  := desc.width  if desc.width.kind  != .Fit else size_px(f32(tex_w) if valid else 32.0)
    height := desc.height if desc.height.kind != .Fit else size_px(f32(tex_h) if valid else 32.0)
    uv     := desc.uv_rect
    if uv == {} do uv = { 0, 0, 1, 1 }

    ctx := new(Kit_Image_Draw_Ctx, context.temp_allocator)
    ctx^ = Kit_Image_Draw_Ctx{
        tex_slot     = tex_slot,
        nearest      = desc.force_nearest || filter == .Nearest,
        uv_rect      = uv,
        radii_px     = desc.radii_px,
        border_px    = desc.border_px,
        border_color = desc.border_color if desc.border_color != 0 else kit.theme.edge2,
        tint         = desc.tint if desc.tint != 0 else rgba8(255, 255, 255, 255),
    }

    _ = ui_push_box(kit.ui, {
        id               = ui_id_from_string(kit.ui, "__img", loc),
        size             = { width, height },
        custom_draw      = kit_image_draw_callback,
        custom_draw_data = ctx,
    })
}
