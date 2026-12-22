package framework

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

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

Kit_Button_Variant :: UI_Control_Role

Kit_Size :: enum u8 {
    Md, // Default
    Sm, // Compact toolbars
    Lg, // Prominent
}

Kit_Button_Desc :: struct {
    variant:      Kit_Button_Variant,
    size:         Kit_Size,
    width:        UI_Size, // zero value = .Fit
    min_width_px: f32,
    disabled:     bool,
    selected:     bool, // Toggled on (open menu, active mode)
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
        font_size_px = theme.text_px[.Body],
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

// Menus, popups and tooltips: raised above everything with a soft shadow.
@(require_results)
style_popover :: proc(theme: ^UI_Theme) -> UI_Box_Style {
    return UI_Box_Style{
        fill_color       = theme.menu,
        border_color     = theme.menu_edge,
        borders_px       = borders_all(1),
        radii_px         = radii_all(theme.radius_popup_px),
        shadow_color     = theme.pop_shadow,
        shadow_offset_px = { 0, 8 },
        shadow_blur_px   = 18,
    }
}

// Fields set in `over` replace those of `base`, so a card can change one color and keep the rest.
// A zero field means "not set": to remove a part, set its color to a transparent one.
@(require_results)
style_override :: proc(base, over: UI_Box_Style) -> UI_Box_Style {
    style := base
    if over.fill_color != 0 {
        // The base gradient belongs to the base color
        style.fill_color     = over.fill_color
        style.fill_color_mid = over.fill_color_mid
        style.fill_color_end = over.fill_color_end
        style.grad_stop      = over.grad_stop
    }
    if over.border_color != 0      do style.border_color     = over.border_color
    if over.borders_px != {}       do style.borders_px       = over.borders_px
    if over.radii_px != {}         do style.radii_px         = over.radii_px
    if over.shadow_color != 0      do style.shadow_color     = over.shadow_color
    if over.shadow_offset_px != {} do style.shadow_offset_px = over.shadow_offset_px
    if over.shadow_blur_px != 0    do style.shadow_blur_px   = over.shadow_blur_px
    if over.inset_color != 0       do style.inset_color      = over.inset_color
    if over.inset_px != 0          do style.inset_px         = over.inset_px
    style.flags += over.flags
    return style
}

@(private)
kit_control_state :: proc(sig: UI_Signal, selected := false, disabled := false) -> UI_Control_State {
    if disabled    do return .Disabled
    if sig.active  do return .Active
    if selected    do return .Selected
    if sig.hovered do return .Hover
    return .Rest
}

// Turns one cell of the theme's control table into a box style and the parts to draw.
@(private)
kit_control_style :: proc(
    theme: ^UI_Theme,
    role:  UI_Control_Role,
    state: UI_Control_State,
) -> (style: UI_Box_Style, parts: UI_Box_Flags) {
    surface := theme.controls[role][state]
    style = UI_Box_Style{
        fill_color       = surface.fill,
        fill_color_mid   = surface.fill_mid,
        fill_color_end   = surface.fill_end,
        grad_stop        = THEME_KEY_GRAD_STOP,
        border_color     = surface.border,
        borders_px       = borders_all(1),
        radii_px         = radii_all(theme.radius_item_px if role == .Item else theme.radius_key_px),
        inset_color      = surface.inset,
        inset_px         = theme.key_inset_px,
        shadow_color     = surface.shadow,
        shadow_offset_px = { 0, theme.key_shadow_offset_y },
        shadow_blur_px   = theme.key_shadow_blur_px,
        text_color       = surface.text,
        text_overflow    = .Ellipsis,
    }
    if color_alpha(surface.fill) > 0   do parts += { .Draw_Background }
    if color_alpha(surface.border) > 0 do parts += { .Draw_Border }
    if color_alpha(surface.shadow) > 0 && theme.key_shadow_blur_px > 0 do parts += { .Draw_Shadow }
    return style, parts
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
    card_desc.style  = style_override(style_island(kit.theme), desc.style)
    card_desc.flags += { .Clip_Children }
    return ui_push_container(kit.ui, .Col, card_desc, loc)
}

@(deferred_in_out = kit_pop_container)
kit_well :: proc(kit: UI_Kit, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    well_desc := desc
    well_desc.style  = style_override(style_well(kit.theme), desc.style)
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

// `size_px` = 0 takes the size from the theme's text scale (here and in kit_mono).
kit_heading :: proc(kit: UI_Kit, text: string, size_px: f32 = 0, loc := #caller_location) {
    heading_kit := kit
    heading_kit.font         = .Sans_600
    heading_kit.font_size_px = size_px if size_px > 0 else kit.theme.text_px[.Title]
    kit_label(heading_kit, text, .Primary, loc)
}

kit_heading_f :: proc(
    kit:       UI_Kit,
    format:    string,
    args:      ..any,
    size_px:   f32 = 0,
    allocator  := context.temp_allocator,
    loc        := #caller_location,
) {
    kit_heading(kit, fmt.aprintf(format, ..args, allocator = allocator), size_px, loc)
}

kit_mono :: proc(kit: UI_Kit, text: string, tone: Kit_Tone = .Dim, size_px: f32 = 0, loc := #caller_location) {
    mono_kit := kit
    mono_kit.font         = .Mono_400
    mono_kit.font_size_px = size_px if size_px > 0 else kit.theme.text_px[.Small]
    kit_label(mono_kit, text, tone, loc)
}

kit_mono_f :: proc(
    kit:       UI_Kit,
    format:    string,
    args:      ..any,
    tone:      Kit_Tone = .Dim,
    size_px:   f32      = 0,
    allocator  := context.temp_allocator,
    loc        := #caller_location,
) {
    kit_mono(kit, fmt.aprintf(format, ..args, allocator = allocator), tone, size_px, loc)
}

// =================================================================================================
// Interactive Combinator Widgets (Buttons, Switches, Tabs)
// =================================================================================================

@(private = "file", rodata)
KIT_BUTTON_PAD_PX := [Kit_Size][2]f32{ .Sm = { 7, 2 }, .Md = { 10, 4 }, .Lg = { 14, 6 } }

@(private = "file", rodata)
KIT_BUTTON_TEXT := [Kit_Size]UI_Text_Role{ .Sm = .Small, .Md = .Control, .Lg = .Title }

// Body of every text and icon button: interaction, look from the control table, focus ring.
@(private)
kit_button_box :: proc(
    kit:       UI_Kit,
    id:        UI_Id,
    text:      string,
    font_id:   Font_Id,
    font_px:   f32,
    width:     UI_Size,
    pad_px:    [2]f32,
    desc:      Kit_Button_Desc,
) -> UI_Signal {
    theme := kit.theme
    flags := UI_Box_Flags{ .Draw_Text, .Clip_Children }
    if !desc.disabled do flags += { .Clickable, .Focusable }
    sig := ui_interact(kit.ui, id, flags)

    style, parts := kit_control_style(theme, desc.variant, kit_control_state(sig, desc.selected, desc.disabled))
    style.font_id          = font_id
    style.font_size_px     = font_px
    style.text_centered    = !desc.align_left
    style.text_vcentered   = desc.align_left
    style.text_offset_y_px = 1.0 if sig.active else 0

    height_px := theme.control_h_px[desc.size]
    _ = ui_push_box(kit.ui, {
        id          = id,
        flags       = flags | parts | ({ .Focus_Ring } if sig.focus_visible else {}),
        size        = { width, size_px(height_px) },
        min_size_px = { desc.min_width_px, height_px },
        pad_px      = pad_px,
        style       = style,
        text        = text,
    })
    return sig
}

kit_button :: proc(
    kit:   UI_Kit,
    label: string,
    desc:  Kit_Button_Desc = {},
    loc    := #caller_location,
) -> UI_Signal {
    return kit_button_box(
        kit, ui_id_from_string(kit.ui, label, loc), ui_display_label(label),
        .Sans_500, kit.theme.text_px[KIT_BUTTON_TEXT[desc.size]], desc.width, KIT_BUTTON_PAD_PX[desc.size], desc,
    )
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
    if ui_row(kit.ui, { id = label, height = size_px(theme.control_h_px[.Md]), pad_px = { 2, 0 }, gap_px = 6, cross_align = .Center, flags = flags }, loc) {
        track_style := style_well(theme)
        track_style.radii_px = radii_all(theme_round_px(theme, 16))
        if on {
            track_style.fill_color     = theme.lime
            track_style.fill_color_end = theme.lime
            track_style.border_color   = theme.lime_edge
            track_style.inset_px       = 0
        } else if sig.hovered {
            track_style.border_color = theme.lit
        }

        if ui_row(kit.ui, {
            id          = "track",
            width       = size_px(28),
            height      = size_px(16),
            pad_px      = { 2, 2 },
            cross_align = .Center,
            flags       = { .Focus_Ring } if sig.focus_visible else {},
            style       = track_style,
        }) {
            if on do ui_spacer(kit.ui)
            _ = ui_push_box(kit.ui, {
                id    = ui_id_from_string(kit.ui, "knob"),
                flags = { .Draw_Background },
                size  = { size_px(12), size_px(12) },
                style = UI_Box_Style{
                    fill_color = theme.on_lime if on else theme.ink2,
                    radii_px   = radii_all(theme_round_px(theme, 12)),
                },
            })
        }

        display := ui_display_label(label)
        if len(display) > 0 {
            lbl := kit
            lbl.font_size_px = theme.text_px[.Control]
            kit_label(lbl, display, .Primary if (sig.hovered || on) else .Secondary)
        }
    }

    return sig
}

// Workspace pill tab inside the titlebar's sunken --well strip.
kit_workspace_tab :: proc(kit: UI_Kit, label: string, selected: bool, loc := #caller_location) -> UI_Signal {
    return kit_button_box(
        kit, ui_id_from_string(kit.ui, label, loc), ui_display_label(label),
        .Sans_500 if selected else .Sans_400, kit.theme.text_px[.Body], size_fit(), { 10, 0 },
        { variant = .Tab, selected = selected },
    )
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
    max_len:     int,
    loc          := #caller_location,
) -> (res: UI_Text_Edit_Result, sig: UI_Signal) {
    theme   := kit.theme
    ui      := kit.ui
    scale   := ui.dpi_scale
    pad_x   := f32(7)
    font_px := theme.text_px[.Control]

    flags := UI_Box_Flags{
        .Clickable, .Focusable, .Draggable, .Editable,
        .Draw_Background, .Draw_Border, .Draw_Text, .Clip_Children,
    }
    id  := ui_id_from_string(ui, id_str, loc)
    sig  = ui_interact(ui, id, flags)
    res  = ui_text_edit_step(ui, id, sig, display_val, pad_x, font_px, font_id, max_len)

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
        size   = { width, size_px(theme.control_h_px[.Md]) },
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
            x0     := inner_left + ui_text_x_for_byte(ui, font_phys, shown_text, sel_lo, font_id) - ed.scroll_x_px
            x1     := inner_left + ui_text_x_for_byte(ui, font_phys, shown_text, sel_hi, font_id) - ed.scroll_x_px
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

        caret_x := inner_left + ui_text_x_for_byte(ui, font_phys, shown_text, ed.cursor, font_id) - ed.scroll_x_px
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
    res, _  := kit_text_field_raw(kit, id_str, string(buf[:cur_len]), placeholder, .Sans_400, width, false, len(buf), loc)

    // Every keystroke is applied live, so leaving the field with nothing typed is not a change.
    if (res.changed || res.committed || res.cancelled) && res.text != string(buf[:cur_len]) {
        copy(buf, res.text)
        length^ = len(res.text)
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

KIT_NUMBER_TEXT_MAX :: 64 // Longest text a numeric field accepts (bytes)

// Shortest decimal text that parses back to the same number. "%g" prints the f64 an f32 was widened
// to, so 0.1 shows up as 0.10000000149.
@(require_results)
kit_float_string :: proc(value: $T, allocator := context.temp_allocator) -> string where intrinsics.type_is_float(T) {
    buf: [KIT_NUMBER_TEXT_MAX]u8
    magnitude := abs(value)
    format    := u8('f') if magnitude == 0 || (magnitude >= 1e-4 && magnitude < 1e7) else u8('g')
    return strings.clone(strconv.write_float(buf[:], f64(value), format, -1, size_of(T) * 8, {}), allocator)
}

// Validated integer field for any integer type (Mono font + live range check + optional unit suffix).
kit_int_field :: proc(
    kit:     UI_Kit,
    id_str:  string,
    value:   ^$T,
    min_val: T       = min(T),
    max_val: T       = max(T),
    unit:    string  = "",
    width:   UI_Size = { .Grow, 1.0 },
    loc      := #caller_location,
) -> (changed: bool) where intrinsics.type_is_integer(T) {
    assert(value != nil)
    // i128 holds the whole range of every integer type, so typing "-1" or a 20-digit number is seen
    // as out of range instead of wrapping around.
    committed, parsed := kit_number_field_raw(
        kit, id_str, fmt.tprintf("%d", value^), "0", unit, width, loc, i128(min_val), i128(max_val),
        proc(text: string) -> (i128, bool) { return strconv.parse_i128(text) },
    )
    if committed && T(parsed) != value^ {
        value^  = T(parsed)
        changed = true
    }
    return changed
}

// Validated f32 / f64 field (Mono font + live range check + optional unit suffix).
kit_float_field :: proc(
    kit:     UI_Kit,
    id_str:  string,
    value:   ^$T,
    min_val: T       = -1e9,
    max_val: T       = 1e9,
    unit:    string  = "",
    width:   UI_Size = { .Grow, 1.0 },
    loc      := #caller_location,
) -> (changed: bool) where intrinsics.type_is_float(T) {
    assert(value != nil)
    // Range-check in f64: narrowing first would round 1000.00001 down to an accepted 1000.
    committed, parsed := kit_number_field_raw(
        kit, id_str, kit_float_string(value^), "0.0", unit, width, loc, f64(min_val), f64(max_val),
        proc(text: string) -> (f64, bool) {
            parsed, ok := strconv.parse_f64(text)
            return parsed, ok && parsed == parsed // "nan" parses, but it is not a value anyone can enter
        },
    )
    if committed && T(parsed) != value^ {
        value^  = T(parsed)
        changed = true
    }
    return changed
}

@(private = "file")
kit_number_field_raw :: proc(
    kit:              UI_Kit,
    id_str:           string,
    display:          string,
    placeholder:      string,
    unit:             string,
    width:            UI_Size,
    loc:              runtime.Source_Code_Location,
    min_val, max_val: $W,
    parse:            proc(text: string) -> (W, bool),
) -> (committed: bool, value: W) {
    if ui_row(kit.ui, { id = fmt.tprintf("%s_row", id_str), width = width, gap_px = 6, cross_align = .Center }, loc) {
        res, _ := kit_text_field_raw(kit, id_str, display, placeholder, .Mono_400, size_grow(), false, KIT_NUMBER_TEXT_MAX, loc)
        if res.editing || res.committed {
            parsed, ok := parse(strings.trim_space(res.text))
            if res.editing do kit.ui.text_edit.invalid = !ok || parsed < min_val || parsed > max_val
            if res.committed && ok {
                value     = clamp(parsed, min_val, max_val)
                committed = true
            }
        }
        if len(unit) > 0 {
            kit_mono(kit, unit)
        }
    }
    return committed, value
}

// =================================================================================================
// Draggable Scrollbar Overlay
// =================================================================================================

UI_SCROLLBAR_MIN_THUMB_PX :: f32(20.0)
UI_SCROLLBAR_HIT_PX       :: f32(12.0) // Grab strip along the edge: the thumb itself is too thin to aim at

// Draws draggable vertical and/or horizontal scrollbars respecting `ui.scrollbar_mode`:
// - .Overlay_Auto_Hide: macOS/VS Code floating pill that fades smoothly when idle
// - .Overlay:           always-visible floating pill
// - .Gutter:            recessed track strip inside reserved layout gutter (zero overlap)
kit_scrollbar_overlay :: proc(kit: UI_Kit, scroll_id: UI_Id, flags: UI_Box_Flags = { .Scroll_Y }) {
    ui    := kit.ui
    entry := ui_scroll_entry_ptr(ui, scroll_id)
    if entry == nil do return
    rect, has_rect := ui_last_rect(ui, scroll_id)
    if !has_rect do return

    size := [2]f32{ rect.width_px, rect.height_px }
    show: [2]bool
    for axis in 0 ..< 2 {
        scrolls := (.Scroll_X if axis == 0 else .Scroll_Y) in flags
        show[axis] = scrolls && entry.content_px[axis] > entry.view_px[axis] + 0.5 && entry.view_px[axis] > 0 && size[axis] > 8
    }
    if !show[0] && !show[1] do return

    // Interact first, so a drag keeps an auto-hiding bar fully visible.
    bar_ids := [2]UI_Id{ ui_id_from_int(ui, "sb_x", int(scroll_id)), ui_id_from_int(ui, "sb_y", int(scroll_id)) }
    sigs: [2]UI_Signal
    for axis in 0 ..< 2 {
        if show[axis] do sigs[axis] = ui_interact(ui, bar_ids[axis], { .Clickable, .Draggable })
    }

    alpha: f32 = 1.0
    if ui.scrollbar_mode == .Overlay_Auto_Hide {
        container_hovered := ui_pointer_allowed(ui) &&
            ui.input.mouse_window == ui.window &&
            ui_rect_contains(rect, ui.input.mouse_pos_px)
        want_visible := container_hovered || sigs[0].active || sigs[1].active
        target_alpha := f32(1.0) if want_visible else f32(0.0)
        fade_speed   := f32(18.0) if want_visible else f32(4.5)
        _ = ui_anim_f32(ui, &entry.thumb_alpha, target_alpha, fade_speed, 0.01)
        alpha = clamp(entry.thumb_alpha, 0.0, 1.0)
    } else {
        entry.thumb_alpha = 1.0
    }

    for axis in 0 ..< 2 {
        if show[axis] do kit_scrollbar_axis(kit, scroll_id, entry, rect, axis, show[1 - axis], alpha, bar_ids[axis], sigs[axis])
    }
}

// One bar. `axis` 0 is horizontal, 1 vertical; `across` is the other one.
@(private = "file")
kit_scrollbar_axis :: proc(
    kit:        UI_Kit,
    scroll_id:  UI_Id,
    entry:      ^UI_Scroll_Entry,
    rect:       UI_Rect,
    axis:       int,
    both_shown: bool,
    alpha:      f32,
    bar_id:     UI_Id,
    sig:        UI_Signal,
) {
    ui        := kit.ui
    theme     := kit.theme
    scale     := ui.dpi_scale
    across    := 1 - axis
    is_gutter := ui.scrollbar_mode == .Gutter
    gutter_px := ui_metric_scrollbar_gutter_px(theme.metrics) * scale
    strip_px  := gutter_px if is_gutter else UI_SCROLLBAR_HIT_PX * scale
    thumb_px  := max((5.0 if is_gutter else 4.0) * scale, 2.0)
    pad_px    := (2.0 if is_gutter else 4.0) * scale
    corner_px := (gutter_px if is_gutter else 8.0 * scale) if both_shown else 0

    rect_pos  := [2]f32{ rect.x_px, rect.y_px }
    rect_size := [2]f32{ rect.width_px, rect.height_px }
    make_rect :: proc(pos, size: [2]f32) -> UI_Rect { return { pos.x, pos.y, size.x, size.y } }

    track_start := rect_pos[axis] + pad_px
    track_len   := max(rect_size[axis] - pad_px * 2 - corner_px, 1.0)
    min_len     := min(ui_metric_scrollbar_min_thumb_px(theme.metrics) * scale, track_len)
    thumb_len   := clamp(track_len * (entry.view_px[axis] / entry.content_px[axis]), min_len, track_len)
    travel      := track_len - thumb_len
    max_scroll  := max(entry.content_px[axis] - entry.view_px[axis], 1.0)
    thumb_start := track_start + travel * clamp(entry.offset_px[axis] / max_scroll, 0.0, 1.0)

    if sig.active && travel > 0 {
        // Keep the grabbed point of the thumb under the mouse. A press on the empty track jumps there first.
        if sig.pressed {
            press_px := ui.active_drag_start_px[axis]
            on_thumb := press_px >= thumb_start && press_px <= thumb_start + thumb_len
            ui.drag_start_value = f64(press_px - thumb_start) if on_thumb else f64(thumb_len * 0.5)
        }
        wanted_px := ui.input.mouse_pos_px[axis] - f32(ui.drag_start_value) - track_start
        offset_px := wanted_px / travel * max_scroll
        if axis == 0 { ui_scroll_set_x(ui, scroll_id, offset_px) } else { ui_scroll_set_y(ui, scroll_id, offset_px) }
        thumb_start = track_start + travel * clamp(entry.offset_px[axis] / max_scroll, 0.0, 1.0)
    }

    strip_pos, strip_size := rect_pos, rect_size
    strip_pos[across]   += rect_size[across] - strip_px
    strip_size[across]   = strip_px
    strip_size[axis]    -= corner_px
    strip_style := UI_Box_Style{}
    if is_gutter {
        strip_style.fill_color   = theme.track
        strip_style.border_color = theme.hair
        strip_style.borders_px   = { 1, 0, 0, 0 } if axis == 0 else { 0, 0, 0, 1 }
    }
    _ = ui_push_box(ui, {
        id            = bar_id,
        flags         = { .Floating, .Clickable, .Draggable } | ({ .Draw_Background, .Draw_Border } if is_gutter else {}),
        floating_rect = make_rect(strip_pos, strip_size),
        style         = strip_style,
    })
    if alpha <= 0.02 && !is_gutter do return

    thumb_pos, thumb_size: [2]f32
    thumb_pos[axis]     = thumb_start
    thumb_size[axis]    = thumb_len
    thumb_size[across]  = thumb_px
    thumb_pos[across]   = rect_pos[across] + rect_size[across] - thumb_px - ((gutter_px - thumb_px) * 0.5 if is_gutter else 3.0 * scale)
    color              := theme.lime_line if sig.active else (theme.ink2 if sig.hovered else theme.bar)
    _ = ui_push_box(ui, {
        id            = ui_id_from_int(ui, "sb_thumb", int(bar_id)),
        flags         = { .Floating, .Draw_Background },
        floating_rect = make_rect(thumb_pos, thumb_size),
        style         = UI_Box_Style{
            fill_color = color_with_alpha(color, u8(255.0 * alpha)),
            radii_px   = radii_all(theme_round_px(theme, thumb_px / scale)),
        },
    })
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
            id    = ui_id_from_string(kit.ui, "", loc),
            flags = { .Draw_Background },
            size  = { size_grow(), size_px(1) },
            style = UI_Box_Style{ fill_color = theme.hair },
        })
        return
    }
    if ui_row(kit.ui, { width = size_grow(), gap_px = 8, cross_align = .Center }, loc) {
        _ = ui_push_box(kit.ui, {
            id    = ui_id_from_string(kit.ui, "__dl"),
            flags = { .Draw_Background },
            size  = { size_grow(), size_px(1) },
            style = UI_Box_Style{ fill_color = theme.hair },
        })
        kit_mono(kit, label, .Dim, theme.text_px[.Caption])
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
        text_color = theme.over_text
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
            radii_px      = radii_all(theme_round_px(theme, 18)),
            font_id       = .Mono_500,
            font_size_px  = theme.text_px[.Caption],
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
    track_style.radii_px = radii_all(theme_round_px(theme, height_px))

    track_id := ui_id_from_string(kit.ui, "", loc)
    if ui_row(kit.ui, { width = width, height = size_px(height_px), flags = { .Clip_Children }, style = track_style }, loc) {
        if clamped > 0.0 {
            _ = ui_push_box(kit.ui, {
                id    = ui_id_from_string(kit.ui, "__fill"),
                flags = { .Draw_Background },
                size  = { size_percent(clamped), size_grow() },
                style = UI_Box_Style{
                    fill_color = theme.lime,
                    radii_px   = radii_all(theme_round_px(theme, height_px)),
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
                        font_size_px  = theme.text_px[.Caption],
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
        check_style.radii_px      = radii_all(theme.radius_item_px)
        check_style.font_id       = .Icons
        check_style.font_size_px  = 13.0
        check_style.text_centered = true
        if is_lit {
            check_style.fill_color     = theme.lime
            check_style.fill_color_end = theme.lime
            check_style.border_color   = theme.lime_edge
            check_style.inset_px       = 0
            check_style.text_color     = theme.on_lime
        } else if signal.hovered {
            check_style.border_color = theme.lit
        }

        mark := ui_icon_str(.Minus if indeterminate else .Check) if is_lit else ""
        _ = ui_push_box(kit.ui, {
            id    = ui_id_from_string(kit.ui, "__chk"),
            flags = { .Draw_Background, .Draw_Border } | ({ .Draw_Text } if is_lit else {}) | ({ .Focus_Ring } if signal.focus_visible else {}),
            size  = { size_px(16), size_px(16) },
            style = check_style,
            text  = mark,
        })

        display := ui_display_label(label)
        if len(display) > 0 {
            lbl := kit
            lbl.font_size_px = theme.text_px[.Control]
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
    well_style.radii_px = radii_all(theme.radius_popup_px)

    if ui_row(kit.ui, { id = id_str, pad_px = { 2, 2 }, gap_px = 2, cross_align = .Center, style = well_style }, loc) {
        for opt_idx in 0 ..< len(options) {
            is_active := selected^ == opt_idx
            sig := kit_button_box(
                kit, ui_id_from_int(kit.ui, "__seg", opt_idx), options[opt_idx],
                .Sans_500 if is_active else .Sans_400, theme.text_px[.Small], size_fit(), { 9, 0 },
                { variant = .Tab, size = .Sm, selected = is_active },
            )
            if sig.clicked && !is_active {
                selected^ = opt_idx
                changed   = true
            }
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
        radii_px     = radii_all(theme.radius_item_px),
        borders_px   = { 0, 0, 1, 0 },
        border_color = theme.hair,
    }
    if hdr_sig.hovered {
        hdr_style.fill_color = theme.hover
    }
    hdr_flags := UI_Box_Flags{ .Clickable, .Focusable } | ({ .Focus_Ring } if hdr_sig.focus_visible else {})
    if ui_row(kit.ui, { id = label, width = size_grow(), height = size_px(theme.control_h_px[.Md]), pad_px = { 4, 0 }, gap_px = 6, cross_align = .Center, flags = hdr_flags, style = hdr_style }, loc) {
        kit_icon_color(kit, .Chevron_Down if open^ else .Chevron_Right, 13.0, theme.lime_line if open^ else theme.dim)
        kit_heading(kit, ui_display_label(label), theme.text_px[.Control])
    }

    if !open^ do return false
    return ui_push_container(kit.ui, .Col, {
        id     = fmt.tprintf("%s_body", label),
        width  = size_grow(),
        pad_px = { 10, 6 },
        gap_px = 6,
    }, loc)
}

// Keys of a focused slider or scrubber: arrows step, Page keys step by ten, Home / End jump.
@(private = "file")
kit_value_keys :: proc(ui: ^UI_State, focused: bool) -> (steps: f64, to_min, to_max: bool) {
    if !focused do return
    for _ in 0 ..< OS_EVENT_CAPACITY {
        if input_consume_key_press(ui.events, .Right, {}, true) || input_consume_key_press(ui.events, .Up, {}, true) {
            steps += 1
        } else if input_consume_key_press(ui.events, .Left, {}, true) || input_consume_key_press(ui.events, .Down, {}, true) {
            steps -= 1
        } else if input_consume_key_press(ui.events, .Page_Up, {}, true) {
            steps += 10
        } else if input_consume_key_press(ui.events, .Page_Down, {}, true) {
            steps -= 10
        } else {
            break
        }
    }
    to_min = input_consume_key_press(ui.events, .Home)
    to_max = input_consume_key_press(ui.events, .End)
    return steps, to_min, to_max
}

@(private = "file")
kit_value_set :: proc(ui: ^UI_State, value: ^$T, raw: f64, min_val, max_val: T) -> (changed: bool) {
    // Compare before converting: f64(max(u64)) rounds up to a number that no longer fits a u64.
    new_val: T
    if raw <= f64(min_val) {
        new_val = min_val
    } else if raw >= f64(max_val) {
        new_val = max_val
    } else {
        new_val = T(math.round(raw)) when intrinsics.type_is_integer(T) else T(raw)
    }
    if new_val == value^ do return false
    value^ = new_val
    ui.needs_redraw = true
    return true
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
        // The whole row height takes the mouse, not just the 6 px line drawn in the middle of it.
        flags := UI_Box_Flags{ .Clickable, .Draggable, .Focusable }
        id    := ui_id_from_string(ui, id_str, loc)
        sig   := ui_interact(ui, id, flags)
        if sig.active && sig.rect.width_px > 1.0 {
            norm_f := clamp(f64(ui.input.mouse_pos_px.x - sig.rect.x_px) / f64(sig.rect.width_px), 0.0, 1.0)
            if kit_value_set(ui, value, min_f + norm_f * (max_f - min_f), min_val, max_val) do changed = true
        }
        if sig.active || sig.hovered do ui.desired_cursor = .Hand

        steps, to_min, to_max := kit_value_keys(ui, sig.focused)
        key_step := 1.0 when intrinsics.type_is_integer(T) else (max_f - min_f) / 100.0
        if steps != 0 && kit_value_set(ui, value, f64(value^) + steps * key_step, min_val, max_val) do changed = true
        if to_min && kit_value_set(ui, value, min_f, min_val, max_val) do changed = true
        if to_max && kit_value_set(ui, value, max_f, min_val, max_val) do changed = true

        norm := f32(clamp((f64(value^) - min_f) / (max_f - min_f), 0.0, 1.0))
        if ui_row(ui, { id_override = id, width = size_grow(), height = size_px(22), cross_align = .Center, flags = flags }) {
            track_style := style_well(theme)
            track_style.radii_px = radii_all(theme_round_px(theme, 6))
            if ui_row(ui, { id = "__strack", width = size_grow(), height = size_px(6), style = track_style }) {
                if norm > 0.0 {
                    _ = ui_push_box(ui, {
                        id    = ui_id_from_string(ui, "__sfill"),
                        flags = { .Draw_Background },
                        size  = { size_percent(norm), size_grow() },
                        style = UI_Box_Style{
                            fill_color = theme.lime,
                            radii_px   = radii_all(theme_round_px(theme, 6)),
                        },
                    })
                }
            }
            if sig.rect.width_px > 0 {
                thumb_sz := 14.0 * scale
                thumb_x  := sig.rect.x_px + norm * sig.rect.width_px - thumb_sz * 0.5
                thumb_y  := sig.rect.y_px + (sig.rect.height_px - thumb_sz) * 0.5
                _ = ui_push_box(ui, {
                    id            = ui_id_from_string(ui, "__sthumb"),
                    flags         = { .Floating, .Draw_Background, .Draw_Border } | ({ .Focus_Ring } if sig.focus_visible else {}),
                    floating_rect = { thumb_x, thumb_y, thumb_sz, thumb_sz },
                    style         = UI_Box_Style{
                        fill_color   = theme.ink if (sig.active || sig.hovered) else theme.face1,
                        border_color = theme.lime_line if sig.active else theme.lit,
                        borders_px   = borders_all(1.5),
                        radii_px     = radii_all(theme_round_px(theme, 14)),
                    },
                })
            }
        }
        default_fmt := "%d" when intrinsics.type_is_integer(T) else "%.2f"
        active_fmt  := format if len(format) > 0 else default_fmt
        kit_mono_f(kit, active_fmt, value^, tone = .Primary if sig.active else .Secondary)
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
    theme := kit.theme
    ui    := kit.ui
    flags := UI_Box_Flags{ .Clickable, .Draggable, .Focusable }
    id    := ui_id_from_string(ui, id_str, loc)
    sig   := ui_interact(ui, id, flags)

    // Accumulate per-frame movement: scaling the total distance would make the value jump the moment
    // Shift goes down. The accumulator keeps fractions, so slow drags of an integer still move it.
    if sig.pressed do ui.drag_start_value = f64(value^)
    if sig.dragging {
        fine := 0.1 if (.Shift in ui.input.modifiers) else 1.0
        ui.drag_start_value += f64(sig.drag_delta_px.x) / f64(max(ui.dpi_scale, 0.25)) * speed * fine
        ui.drag_start_value  = clamp(ui.drag_start_value, f64(min_val), f64(max_val))
        if kit_value_set(ui, value, ui.drag_start_value, min_val, max_val) do changed = true
    }
    if sig.active || sig.hovered do ui.desired_cursor = .Resize_EW

    steps, _, _ := kit_value_keys(ui, sig.focused)
    key_step := max(speed, 1.0) when intrinsics.type_is_integer(T) else speed
    if steps != 0 && kit_value_set(ui, value, f64(value^) + steps * key_step, min_val, max_val) do changed = true

    style := style_well(theme)
    style.font_id       = .Mono_400
    style.font_size_px  = theme.text_px[.Control]
    style.text_centered = true
    style.text_color    = theme.lime_line if sig.active else theme.ink
    if sig.active {
        style.border_color = theme.lime_line
    } else if sig.hovered {
        style.border_color = theme.lit
    }

    default_fmt := "%d" when intrinsics.type_is_integer(T) else "%.2f"
    active_fmt  := format if len(format) > 0 else default_fmt
    formatted   := fmt.tprintf(active_fmt, value^)
    _ = ui_push_box(ui, {
        id     = id,
        flags  = flags | { .Draw_Background, .Draw_Border, .Draw_Text, .Clip_Children } | ({ .Focus_Ring } if sig.focus_visible else {}),
        size   = { width, size_px(theme.control_h_px[.Md]) },
        pad_px = { 8, 0 },
        style  = style,
        text   = formatted if len(unit) == 0 else fmt.tprintf("%s %s", formatted, unit),
    })
    return changed
}

KIT_DROPDOWN_MIN_W_PX     :: f32(96.0)
KIT_DROPDOWN_MAX_H_PX     :: f32(240.0)
KIT_DROPDOWN_MEASURED_MAX :: 32 // Options measured to size a .Fit dropdown

// Public dropdown select with floating modal `ui_overlay` menu (0 caller popup state needed).
// Keys: Down / Up / Space / Enter open it; arrows, Home, End or the first letter move; Enter picks.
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
    font_px := theme.text_px[.Control]
    cur_idx := clamp(selected^, 0, len(options) - 1)

    drop_id := ui_id_from_string(ui, id_str, loc)
    flags   := UI_Box_Flags{ .Clickable, .Focusable, .Clip_Children }
    sig     := ui_interact(ui, drop_id, flags)
    opens   := sig.clicked
    if sig.focused && !opens {
        opens = input_consume_key_press(ui.events, .Down) || input_consume_key_press(ui.events, .Up)
    }
    just_opened := opens && ui.open_popup_id != drop_id
    if just_opened {
        ui.open_popup_id = drop_id
        ui.popup_cursor  = cur_idx
        ui.needs_redraw  = true
    }
    is_open := ui.open_popup_id == drop_id

    // A .Fit dropdown is as wide as its widest option, so it neither collapses nor moves when picking.
    PAD_X      :: f32(10.0)
    CHEVRON_W  :: f32(14.0)
    box_width  := width
    if width.kind == .Fit {
        text_w: f32
        for option in options[:min(len(options), KIT_DROPDOWN_MEASURED_MAX)] {
            text_w = max(text_w, ui_measure_text(ui, font_px * scale, option, .Sans_500).x / scale)
        }
        box_width = size_px(math.ceil(text_w) + PAD_X * 2 + CHEVRON_W + 6)
    }

    style, parts := kit_control_style(theme, .Default, kit_control_state(sig, is_open))
    if ui_row(ui, {
        id_override = drop_id,
        width       = box_width,
        height      = size_px(theme.control_h_px[.Md]),
        min_size_px = { KIT_DROPDOWN_MIN_W_PX, 0 },
        pad_px      = { PAD_X, 0 },
        gap_px      = 6,
        cross_align = .Center,
        flags       = flags | parts | ({ .Focus_Ring } if sig.focus_visible else {}),
        style       = style,
    }) {
        _ = ui_push_box(ui, {
            id    = ui_id_from_string(ui, "__dd_label"),
            flags = { .Draw_Text, .Clip_Children },
            size  = { size_grow(), size_grow() },
            text  = options[cur_idx],
            style = UI_Box_Style{
                font_id        = .Sans_500,
                font_size_px   = font_px,
                text_vcentered = true,
                text_overflow  = .Ellipsis,
                text_color     = style.text_color,
            },
        })
        kit_icon_color(kit, .Chevron_Down, CHEVRON_W, theme.dim)
    }

    if !is_open || sig.rect.width_px <= 0 do return false

    item_h_px := theme.control_h_px[.Sm]
    ITEM_GAP  :: f32(2.0)
    list_h    := f32(len(options)) * (item_h_px + ITEM_GAP) - ITEM_GAP
    margin_px := 4.0 * scale
    anchor    := sig.rect
    pop_w     := max(anchor.width_px, 140.0 * scale)
    pop_h     := min(list_h + 10.0, KIT_DROPDOWN_MAX_H_PX) * scale
    pop_x     := clamp(anchor.x_px, margin_px, max(ui.viewport_size_px.x - pop_w - margin_px, margin_px))
    pop_y     := anchor.y_px + anchor.height_px + 2.0 * scale
    if pop_y + pop_h > ui.viewport_size_px.y - margin_px {
        pop_y = max(anchor.y_px - pop_h - 2.0 * scale, margin_px)
    }
    pop_rect := UI_Rect{ x_px = pop_x, y_px = pop_y, width_px = pop_w, height_px = pop_h }

    picked := INDEX_NONE
    closes := input_consume_press_outside_rect(ui.events, ui.window, pop_rect)
    if ui_overlay(ui, {
        id            = fmt.tprintf("%s_pop", id_str),
        floating_rect = pop_rect,
        pad_px        = { 5, 5 },
        gap_px        = ITEM_GAP,
        flags         = { .Scroll_Y },
        style         = style_popover(theme),
    }, modal = true) {
        list_id     := ui.boxes[ui.parent_stack[ui.parent_depth - 1]].id
        cursor_prev := ui.popup_cursor
        for _ in 0 ..< OS_EVENT_CAPACITY {
            if input_consume_key_press(ui.events, .Down, {}, true) {
                ui.popup_cursor += 1
            } else if input_consume_key_press(ui.events, .Up, {}, true) {
                ui.popup_cursor -= 1
            } else if input_consume_key_press(ui.events, .Home) {
                ui.popup_cursor = 0
            } else if input_consume_key_press(ui.events, .End) {
                ui.popup_cursor = len(options) - 1
            } else if letter, has_letter := input_consume_text_char(ui.events, ui.window); has_letter {
                for step in 1 ..= len(options) {
                    idx := (ui.popup_cursor + step) % len(options)
                    first, _ := utf8.decode_rune_in_string(options[idx])
                    if unicode.to_lower(first) == unicode.to_lower(letter) {
                        ui.popup_cursor = idx
                        break
                    }
                }
            } else {
                break
            }
            ui.popup_cursor = clamp(ui.popup_cursor, 0, len(options) - 1)
        }
        if input_consume_key_press(ui.events, .Enter) || input_consume_key_press(ui.events, .Space) do picked = ui.popup_cursor
        if input_consume_key_press(ui.events, .Escape) do closes = true

        if ui.popup_cursor != cursor_prev || just_opened {
            row_top := f32(ui.popup_cursor) * (item_h_px + ITEM_GAP) * scale
            ui_scroll_show_range(ui, list_id, row_top, row_top + (item_h_px + 10.0) * scale)
        }

        for option, opt_idx in options {
            item_id  := ui_id_from_int(ui, "__opt", opt_idx)
            item_sig := ui_interact(ui, item_id, { .Clickable })
            if item_sig.hovered && ui.input.mouse_pos_px != ui.input.prev_mouse_pos_px do ui.popup_cursor = opt_idx
            if item_sig.clicked do picked = opt_idx

            is_cursor := opt_idx == ui.popup_cursor
            state     := kit_control_state(item_sig, opt_idx == cur_idx && !is_cursor)
            if is_cursor && state != .Active do state = .Hover
            item_style, item_parts := kit_control_style(theme, .Item, state)
            item_style.font_id        = .Sans_500 if opt_idx == cur_idx else .Sans_400
            item_style.font_size_px   = font_px
            item_style.text_vcentered = true
            if opt_idx == cur_idx do item_style.text_color = theme.lime_line
            _ = ui_push_box(ui, {
                id     = item_id,
                flags  = { .Clickable, .Draw_Text, .Clip_Children } | item_parts,
                size   = { size_grow(), size_px(item_h_px) },
                pad_px = { 7, 0 },
                style  = item_style,
                text   = option,
            })
        }
    }

    if picked >= 0 {
        closes    = true
        changed   = picked != selected^
        selected^ = picked
    }
    if closes {
        ui.open_popup_id = UI_ID_NIL
        ui.needs_redraw  = true
    }
    return changed
}

KIT_TOOLTIP_DELAY_S :: f32(0.35)

// Floating cursor-anchored tooltip (clamped inside viewport bounds). Shows once the mouse has rested
// for a moment, so crossing a toolbar does not flash one tooltip per button.
kit_tooltip :: proc(kit: UI_Kit, show: bool, text: string, loc := #caller_location) {
    if !show || len(text) == 0 do return
    theme  := kit.theme
    ui     := kit.ui
    scale  := ui.dpi_scale
    tip_id := ui_id_from_string(ui, "__tooltip", loc)

    if ui.tooltip_id != tip_id {
        ui.tooltip_id     = tip_id
        ui.tooltip_wait_s = 0
    }
    ui.tooltip_seen    = true
    ui.tooltip_wait_s += ui.dt_s
    if ui.tooltip_wait_s < KIT_TOOLTIP_DELAY_S {
        ui.animating = true // Keep frames coming until the delay has passed
        return
    }

    font_px := theme.text_px[.Small] * scale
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

    tip_style := style_popover(theme)
    tip_style.shadow_offset_px = { 0, 4 }
    tip_style.shadow_blur_px   = 12
    tip_style.font_id          = .Sans_400
    tip_style.font_size_px     = theme.text_px[.Small]
    tip_style.text_centered    = true
    tip_style.text_color       = theme.ink
    ui_push_parent(ui, UI_BOX_ROOT)
    defer ui_pop_parent(ui)
    _ = ui_push_box(ui, {
        id            = tip_id,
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
    flags:        Primitive_Flags,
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

    scale := max(ui.dpi_scale, 0.25)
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
        flags        = ctx.flags,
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
    tex_w, tex_h, _, valid := rhi_texture_info(rhi, handle)
    tex_slot, _ := rhi_texture_slot(rhi, handle)

    width  := desc.width  if desc.width.kind  != .Fit else size_px(f32(tex_w) if valid else 32.0)
    height := desc.height if desc.height.kind != .Fit else size_px(f32(tex_h) if valid else 32.0)
    uv     := desc.uv_rect
    if uv == {} do uv = { 0, 0, 1, 1 }

    ctx := new(Kit_Image_Draw_Ctx, context.temp_allocator)
    ctx^ = Kit_Image_Draw_Ctx{
        tex_slot     = tex_slot,
        flags        = rhi_texture_prim_flags(rhi, handle) + ({ .Nearest } if desc.force_nearest else {}),
        uv_rect      = uv,
        radii_px     = desc.radii_px,
        border_px    = desc.border_px,
        border_color = desc.border_color if desc.border_color != 0 else kit.theme.edge2,
        tint         = desc.tint if desc.tint != 0 else rgba8(255, 255, 255, 255),
    }

    _ = ui_push_box(kit.ui, {
        id               = ui_id_from_string(kit.ui, "", loc),
        size             = { width, height },
        custom_draw      = kit_image_draw_callback,
        custom_draw_data = ctx,
    })
}
