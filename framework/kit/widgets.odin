package kit

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
_ :: strconv; _ :: strings // Used by polymorphic slider/field procs
import "core:time"
import "../base"
import "../font"
import "../ui"

// =================================================================================================
// Widget Kit
// =================================================================================================

Kit :: struct {
    ui:           ^ui.State,
    theme:        ^Theme,
    fonts:        Fonts,     // Change it in a copy of the kit for another look in one area
    font:         Font_Role, // Of label and paragraph
    font_size_lp: f32,
}

// Which font a text gets. A weight is just another file.
Font_Role :: enum u8 {
    Body,
    Strong,  // Buttons, the picked tab
    Heading, // Titles, table headers
    Mono,    // Numbers and code
}
Fonts :: [Font_Role]font.Id // Zero = the built-in font

Tone :: enum u8 {
    Primary,
    Secondary,
    Dim,
    Accent,
}

Button_Variant :: Control_Role

Control_Size :: enum u8 {
    Md,
    Sm,
    Lg,
}

Button_Desc :: struct {
    variant:      Button_Variant,
    size:         Control_Size,
    width:        ui.Size, // Zero = .Fit
    min_width_lp: f32,
    disabled:     bool,
    selected:     bool, // Open menu, active mode
    align_left:   bool,
    tooltip:      string,
}

@(require_results)
create :: proc(ctx: ^ui.State, theme: ^Theme, fonts: Fonts = {}) -> Kit {
    return Kit{
        ui           = ctx,
        theme        = theme,
        fonts        = fonts,
        font_size_lp = theme.text_lp[.Body],
    }
}

@(private)
tone_color :: proc(theme: ^Theme, tone: Tone) -> base.Color {
    switch tone {
    case .Primary:   return theme.ink
    case .Secondary: return theme.ink2
    case .Dim:       return theme.dim
    case .Accent:    return theme.lime_line
    }
    return theme.ink
}

// =================================================================================================
// Surface Styles
// =================================================================================================

@(require_results)
style_island :: proc(theme: ^Theme) -> ui.Box_Style {
    return ui.Box_Style{
        fill_color   = theme.isle,
        border_color = theme.edge,
        borders_px   = base.borders_all(1),
        radii_lp     = base.radii_all(theme.radius_panel_lp),
    }
}

@(require_results)
style_sheet :: proc(theme: ^Theme) -> ui.Box_Style {
    return ui.Box_Style{
        fill_color   = theme.sheet,
        border_color = theme.edge2,
        borders_px   = base.borders_all(1),
        radii_lp     = base.radii_all(theme.radius_panel_lp),
    }
}

@(require_results)
style_well :: proc(theme: ^Theme) -> ui.Box_Style {
    return ui.Box_Style{
        fill_color     = theme.well,
        fill_color_end = theme.well2,
        grad_stop      = 1.0,
        border_color   = theme.well_edge,
        borders_px     = base.borders_all(1),
        radii_lp       = base.radii_all(theme.radius_well_lp),
        inset_color    = theme.well_shadow,
        inset_lp       = theme.well_inset_lp,
    }
}

@(require_results)
style_popover :: proc(theme: ^Theme) -> ui.Box_Style {
    return ui.Box_Style{
        fill_color       = theme.menu,
        border_color     = theme.menu_edge,
        borders_px       = base.borders_all(1),
        radii_lp         = base.radii_all(theme.radius_popup_lp),
        shadow_color     = theme.pop_shadow,
        shadow_offset_lp = { 0, 8 },
        shadow_blur_lp   = 18,
    }
}

// Fields set in `over` win. 0 = not set: to remove a part, give it a transparent color.
@(require_results)
style_override :: proc(base, over: ui.Box_Style) -> ui.Box_Style {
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
    if over.radii_lp != {}         do style.radii_lp         = over.radii_lp
    if over.shadow_color != 0      do style.shadow_color     = over.shadow_color
    if over.shadow_offset_lp != {} do style.shadow_offset_lp = over.shadow_offset_lp
    if over.shadow_blur_lp != 0    do style.shadow_blur_lp   = over.shadow_blur_lp
    if over.inset_color != 0       do style.inset_color      = over.inset_color
    if over.inset_lp != 0          do style.inset_lp         = over.inset_lp
    style.flags += over.flags
    return style
}

@(private)
control_state :: proc(sig: ui.Signal, selected := false, disabled := false) -> Control_State {
    if disabled    do return .Disabled
    if sig.active  do return .Active
    if selected    do return .Selected
    if sig.hovered do return .Hover
    return .Rest
}

// One cell of the theme's control table as a box style and the parts to draw.
control_style :: proc(
    theme: ^Theme,
    role:  Control_Role,
    state: Control_State,
) -> (style: ui.Box_Style, parts: ui.Box_Flags) {
    surface := theme.controls[role][state]
    style = ui.Box_Style{
        fill_color       = surface.fill,
        fill_color_mid   = surface.fill_mid,
        fill_color_end   = surface.fill_end,
        grad_stop        = THEME_KEY_GRAD_STOP,
        border_color     = surface.border,
        borders_px       = base.borders_all(1),
        radii_lp         = base.radii_all(theme.radius_item_lp if role == .Item else theme.radius_key_lp),
        inset_color      = surface.inset,
        inset_lp         = theme.key_inset_lp,
        shadow_color     = surface.shadow,
        shadow_offset_lp = { 0, theme.key_shadow_offset_y },
        shadow_blur_lp   = theme.key_shadow_blur_lp,
        text_color       = surface.text,
        text_overflow    = .Ellipsis,
    }
    if base.color_alpha(surface.fill) > 0   do parts += { .Draw_Background }
    if base.color_alpha(surface.border) > 0 do parts += { .Draw_Border }
    if base.color_alpha(surface.shadow) > 0 && theme.key_shadow_blur_lp > 0 do parts += { .Draw_Shadow }
    return style, parts
}

// =================================================================================================
// Layout Containers
// =================================================================================================

@(private = "file")
pop_container :: proc(k: Kit, _: ui.Box_Desc, _: runtime.Source_Code_Location, entered: bool) {
    if !entered do return
    box    := ui.current_box(k.ui)
    box_id := box.id
    flags  := box.flags
    ui.pop_parent(k.ui)

    if (.Scroll_Y in flags || .Scroll_X in flags) && .Hide_Scrollbars not_in flags {
        scrollbar_overlay(k, box_id, flags)
    }
}

@(deferred_in_out = pop_container)
row :: proc(k: Kit, desc: ui.Box_Desc = {}, loc := #caller_location) -> bool {
    return ui.push_container(k.ui, .Row, desc, loc)
}

@(deferred_in_out = pop_container)
col :: proc(k: Kit, desc: ui.Box_Desc = {}, loc := #caller_location) -> bool {
    return ui.push_container(k.ui, .Col, desc, loc)
}

@(deferred_in_out = pop_container)
card :: proc(k: Kit, desc: ui.Box_Desc = {}, loc := #caller_location) -> bool {
    card_desc := desc
    card_desc.style  = style_override(style_island(k.theme), desc.style)
    card_desc.flags += { .Clip_Children }
    return ui.push_container(k.ui, .Col, card_desc, loc)
}

@(deferred_in_out = pop_container)
well :: proc(k: Kit, desc: ui.Box_Desc = {}, loc := #caller_location) -> bool {
    well_desc := desc
    well_desc.style  = style_override(style_well(k.theme), desc.style)
    well_desc.flags += { .Clip_Children }
    return ui.push_container(k.ui, .Col, well_desc, loc)
}

@(deferred_in_out = pop_container)
scroll_col :: proc(k: Kit, desc: ui.Box_Desc = {}, loc := #caller_location) -> bool {
    scroll_desc := desc
    scroll_desc.flags += { .Scroll_Y }
    return ui.push_container(k.ui, .Col, scroll_desc, loc)
}

@(deferred_in_out = pop_container)
scroll_row :: proc(k: Kit, desc: ui.Box_Desc = {}, loc := #caller_location) -> bool {
    scroll_desc := desc
    scroll_desc.flags += { .Scroll_X }
    return ui.push_container(k.ui, .Row, scroll_desc, loc)
}

spacer :: proc(k: Kit, weight: f32 = 1.0, loc := #caller_location) {
    ui.spacer(k.ui, weight, loc)
}

// =================================================================================================
// Text
// =================================================================================================

label :: proc(k: Kit, text: string, tone: Tone = .Primary, loc := #caller_location) {
    _ = ui.push_box(k.ui, {
        id    = ui.id_from_string(k.ui, "", loc),
        flags = { .Draw_Text },
        size  = { ui.size_fit(), ui.size_fit() },
        text  = text,
        style = ui.Box_Style{
            text_color   = tone_color(k.theme, tone),
            font_id      = k.fonts[k.font],
            font_size_lp = k.font_size_lp,
        },
    })
}

label_f :: proc(
    k:         Kit,
    format:    string,
    args:      ..any,
    tone:      Tone = .Primary,
    allocator  := context.temp_allocator,
    loc        := #caller_location,
) {
    label(k, fmt.aprintf(format, ..args, allocator = allocator), tone, loc)
}

paragraph :: proc(
    k:        Kit,
    text:     string,
    tone:     Tone             = .Secondary,
    overflow: ui.Text_Overflow = .Wrap_Word,
    loc       := #caller_location,
) {
    _ = ui.push_box(k.ui, {
        id    = ui.id_from_string(k.ui, "", loc),
        flags = { .Draw_Text },
        size  = { ui.size_grow(), ui.size_fit() },
        text  = text,
        style = ui.Box_Style{
            text_color    = tone_color(k.theme, tone),
            font_id       = k.fonts[k.font],
            font_size_lp  = k.font_size_lp,
            text_overflow = overflow,
        },
    })
}

paragraph_f :: proc(
    k:         Kit,
    format:    string,
    args:      ..any,
    tone:      Tone             = .Secondary,
    overflow:  ui.Text_Overflow = .Wrap_Word,
    allocator  := context.temp_allocator,
    loc        := #caller_location,
) {
    paragraph(k, fmt.aprintf(format, ..args, allocator = allocator), tone, overflow, loc)
}

// `size_lp` = 0 takes the theme's size, here and in mono().
heading :: proc(k: Kit, text: string, size_lp: f32 = 0, loc := #caller_location) {
    heading_kit := k
    heading_kit.font         = .Heading
    heading_kit.font_size_lp = size_lp if size_lp > 0 else k.theme.text_lp[.Title]
    label(heading_kit, text, .Primary, loc)
}

heading_f :: proc(
    k:         Kit,
    format:    string,
    args:      ..any,
    size_lp:   f32 = 0,
    allocator  := context.temp_allocator,
    loc        := #caller_location,
) {
    heading(k, fmt.aprintf(format, ..args, allocator = allocator), size_lp, loc)
}

// Next to a toggle or checkbox. A "##id" at the end is not shown.
@(private = "file")
control_label :: proc(k: Kit, text: string, tone: Tone, loc := #caller_location) {
    display := ui.display_label(text)
    if len(display) == 0 do return
    label_kit := k
    label_kit.font_size_lp = k.theme.text_lp[.Control]
    label(label_kit, display, tone, loc)
}

mono :: proc(k: Kit, text: string, tone: Tone = .Dim, size_lp: f32 = 0, loc := #caller_location) {
    mono_kit := k
    mono_kit.font         = .Mono
    mono_kit.font_size_lp = size_lp if size_lp > 0 else k.theme.text_lp[.Small]
    label(mono_kit, text, tone, loc)
}

mono_f :: proc(
    k:         Kit,
    format:    string,
    args:      ..any,
    tone:      Tone = .Dim,
    size_lp:   f32  = 0,
    allocator  := context.temp_allocator,
    loc        := #caller_location,
) {
    mono(k, fmt.aprintf(format, ..args, allocator = allocator), tone, size_lp, loc)
}

// =================================================================================================
// Buttons, Switches & Tabs
// =================================================================================================

@(private = "file", rodata)
BUTTON_PAD_LP := [Control_Size][2]f32{ .Sm = { 7, 2 }, .Md = { 10, 4 }, .Lg = { 14, 6 } }

@(private = "file", rodata)
BUTTON_TEXT := [Control_Size]Text_Role{ .Sm = .Small, .Md = .Control, .Lg = .Title }

// Behind every text and icon button.
@(private)
button_box :: proc(
    k:         Kit,
    id:        base.Id,
    text:      string,
    font_id:   font.Id,
    font_lp:   f32,
    width:     ui.Size,
    pad_lp:    [2]f32,
    desc:      Button_Desc,
) -> ui.Signal {
    theme := k.theme
    flags := ui.Box_Flags{ .Draw_Text, .Clip_Children }
    if !desc.disabled do flags += { .Clickable, .Focusable }
    sig := ui.interact(k.ui, id, flags)

    style, parts := control_style(theme, desc.variant, control_state(sig, desc.selected, desc.disabled))
    style.font_id          = font_id
    style.font_size_lp     = font_lp
    style.text_centered    = !desc.align_left
    style.text_vcentered   = desc.align_left
    style.text_offset_y_lp = 1.0 if sig.active else 0

    if sig.hovered do tooltip_offer(k.ui, id, sig.prev_rect, desc.tooltip)

    height_lp := theme.control_h_lp[desc.size]
    _ = ui.push_box(k.ui, {
        id          = id,
        flags       = flags | parts | ({ .Focus_Ring } if sig.focus_visible else {}),
        size        = { width, ui.size_lp(height_lp) },
        min_size_lp = { desc.min_width_lp, height_lp },
        pad_lp      = pad_lp,
        style       = style,
        text        = text,
    })
    return sig
}

button :: proc(
    k:     Kit,
    label: string,
    desc:  Button_Desc = {},
    loc    := #caller_location,
) -> ui.Signal {
    return button_box(
        k, ui.id_from_string(k.ui, label, loc), ui.display_label(label),
        k.fonts[.Strong], k.theme.text_lp[BUTTON_TEXT[desc.size]], desc.width, BUTTON_PAD_LP[desc.size], desc,
    )
}

button_f :: proc(
    k:         Kit,
    format:    string,
    args:      ..any,
    desc:      Button_Desc = {},
    allocator  := context.temp_allocator,
    loc        := #caller_location,
) -> ui.Signal {
    return button(k, fmt.aprintf(format, ..args, allocator = allocator), desc, loc)
}

toggle :: proc(k: Kit, label: string, value: ^bool, loc := #caller_location) -> ui.Signal {
    assert(value != nil)
    theme := k.theme
    flags := ui.Box_Flags{ .Clickable, .Focusable }
    id    := ui.id_from_string(k.ui, label, loc)
    sig   := ui.interact(k.ui, id, flags)
    if sig.clicked {
        value^ = !value^
    }

    on := value^
    // Track and label share `id`, so both click.
    if ui.row(k.ui, { id = label, height = ui.size_lp(theme.control_h_lp[.Md]), pad_lp = { 2, 0 }, gap_lp = 6, cross_align = .Center, flags = flags }, loc) {
        track_style := style_well(theme)
        track_style.radii_lp = base.radii_all(theme_round_lp(theme, 16))
        if on {
            track_style.fill_color     = theme.lime
            track_style.fill_color_end = theme.lime
            track_style.border_color   = theme.lime_edge
            track_style.inset_lp       = 0
        } else if sig.hovered {
            track_style.border_color = theme.lit
        }

        if ui.row(k.ui, {
            id          = "track",
            width       = ui.size_lp(28),
            height      = ui.size_lp(16),
            pad_lp      = { 2, 2 },
            cross_align = .Center,
            flags       = { .Focus_Ring } if sig.focus_visible else {},
            style       = track_style,
        }) {
            if on do ui.spacer(k.ui)
            _ = ui.push_box(k.ui, {
                id    = ui.id_from_string(k.ui, "knob"),
                flags = { .Draw_Background },
                size  = { ui.size_lp(12), ui.size_lp(12) },
                style = ui.Box_Style{
                    fill_color = theme.on_lime if on else theme.ink2,
                    radii_lp   = base.radii_all(theme_round_lp(theme, 12)),
                },
            })
        }

        control_label(k, label, .Primary if (sig.hovered || on) else .Secondary)
    }

    return sig
}

// Workspace tab in the title bar.
workspace_tab :: proc(k: Kit, label: string, selected: bool, loc := #caller_location) -> ui.Signal {
    return button_box(
        k, ui.id_from_string(k.ui, label, loc), ui.display_label(label),
        k.fonts[.Strong] if selected else k.fonts[.Body], k.theme.text_lp[.Body], ui.size_fit(), { 10, 0 },
        { variant = .Tab, selected = selected },
    )
}

// =================================================================================================
// Text & Number Fields
// =================================================================================================

@(private = "file")
Text_Field_Draw :: struct {
    caret_px:        f32, // From where the text begins
    mark_px:         f32, // The other end of the selection
    caret_color:     base.Color,
    selection_color: base.Color,
}

// Selection and caret, below the text. Drawn after the layout, so they are where the field is now.
@(private = "file")
text_field_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
    field    := cast(^Text_Field_Draw)user_data
    scale    := ctx.dpi_scale
    left_px  := box.rect.x_px + box.pad_lp.x * scale
    right_px := max(box.rect.x_px + box.rect.width_px - box.pad_lp.x * scale, left_px)
    top_px   := box.rect.y_px + 4.0 * scale
    high_px  := max(box.rect.height_px - 8.0 * scale, 2.0)

    from_px := clamp(left_px + min(field.caret_px, field.mark_px), left_px, right_px)
    to_px   := clamp(left_px + max(field.caret_px, field.mark_px), left_px, right_px)
    if to_px > from_px {
        style := ui.Box_Style{ fill_color = field.selection_color, radii_lp = base.radii_all(2) }
        ui.draw_surface(ctx, { from_px, top_px, to_px - from_px, high_px }, box.clip_px, &style, { .Draw_Background })
    }
    caret_px := left_px + field.caret_px
    if caret_px >= left_px - 1.0 && caret_px <= right_px + 1.0 {
        style := ui.Box_Style{ fill_color = field.caret_color }
        ui.draw_surface(ctx, { caret_px, top_px, max(1.5 * scale, 1.0), high_px }, box.clip_px, &style, { .Draw_Background })
    }
}

@(private)
text_field_raw :: proc(
    k:           Kit,
    id_str:      string,
    display_val: string,
    placeholder: string,
    font_id:     font.Id,
    width:       ui.Size,
    invalid:     bool,
    max_len:     int,
    loc          := #caller_location,
) -> (res: ui.Text_Edit_Result, sig: ui.Signal) {
    theme   := k.theme
    ctx     := k.ui
    scale   := ctx.dpi_scale
    pad_x   := f32(7)
    font_lp := theme.text_lp[.Control]

    flags := ui.Box_Flags{
        .Clickable, .Focusable, .Draggable, .Editable,
        .Draw_Background, .Draw_Border, .Draw_Text, .Clip_Children,
    }
    id  := ui.id_from_string(ctx, id_str, loc)
    sig  = ui.interact(ctx, id, flags)
    has_selection  := ctx.text_edit.id == id && ctx.text_edit.cursor != ctx.text_edit.mark
    menu_action, _ := text_menu(k, id, has_selection)
    res  = ui.text_edit_step(ctx, id, sig, display_val, pad_x, font_lp, font_id, max_len, menu_action)

    ed := &ctx.text_edit
    is_editing := res.editing && ed.id == id

    shown_text := ui.text_edit_string(ed) if is_editing else display_val
    is_empty   := len(shown_text) == 0

    style := style_well(theme)
    style.font_id        = font_id
    style.font_size_lp   = font_lp
    style.text_vcentered = true
    style.text_color     = theme.faint if is_empty else theme.ink
    if is_editing {
        style.text_offset_x_lp = -ed.scroll_x_px / scale
        style.border_color     = theme.over if (invalid || ed.invalid) else theme.lime_line
    } else if invalid {
        style.border_color = theme.over
    } else if sig.hovered {
        style.border_color = theme.lit
    }

    field: ^Text_Field_Draw
    if is_editing {
        font_px := font_lp * scale
        field    = new(Text_Field_Draw, context.temp_allocator)
        field^   = Text_Field_Draw{
            caret_px        = ui.text_x_for_byte(ctx, font_px, shown_text, ed.cursor, font_id) - ed.scroll_x_px,
            mark_px         = ui.text_x_for_byte(ctx, font_px, shown_text, ed.mark, font_id) - ed.scroll_x_px,
            caret_color     = theme.over if (invalid || ed.invalid) else theme.lime_line,
            selection_color = base.color_with_alpha(theme.lime_line, 72),
        }
    }
    _ = ui.push_box(ctx, {
        id               = id,
        flags            = flags,
        size             = { width, ui.size_lp(theme.control_h_lp[.Md]) },
        pad_lp           = { pad_x, 0 },
        style            = style,
        text             = placeholder if is_empty else shown_text,
        custom_draw      = text_field_draw if is_editing else nil,
        custom_draw_data = field,
    })

    return res, sig
}

// Edits the buffer in place.
text_field_slice :: proc(
    k:           Kit,
    id_str:      string,
    buf:         []u8,
    length:      ^int,
    placeholder: string  = "",
    width:       ui.Size = { .Grow, 1.0 },
    loc          := #caller_location,
) -> (changed: bool) {
    assert(length != nil)
    cur_len := clamp(length^, 0, len(buf))
    res, _  := text_field_raw(k, id_str, string(buf[:cur_len]), placeholder, k.fonts[.Body], width, false, len(buf), loc)

    // Every key is applied live, so leaving without typing is not a change.
    if (res.changed || res.committed || res.cancelled) && res.text != string(buf[:cur_len]) {
        copy(buf, res.text)
        length^ = len(res.text)
        changed = true
    }
    return changed
}

text_field_buf :: proc(
    k:           Kit,
    id_str:      string,
    buf:         ^base.Text_Buf($N),
    placeholder: string  = "",
    width:       ui.Size = { .Grow, 1.0 },
    loc          := #caller_location,
) -> bool {
    assert(buf != nil)
    return text_field_slice(k, id_str, buf.data[:], &buf.len, placeholder, width, loc)
}

text_field :: proc{
    text_field_buf,
    text_field_slice,
}

NUMBER_TEXT_MAX :: 64 // In bytes

// Shortest text that parses back to the same number. "%g" shows an f32 0.1 as 0.10000000149.
@(require_results)
float_string :: proc(value: $T, allocator := context.temp_allocator) -> string where intrinsics.type_is_float(T) {
    buf: [NUMBER_TEXT_MAX]u8
    magnitude := abs(value)
    format    := u8('f') if magnitude == 0 || (magnitude >= 1e-4 && magnitude < 1e7) else u8('g')
    return strings.clone(strconv.write_float(buf[:], f64(value), format, -1, size_of(T) * 8, {}), allocator)
}

int_field :: proc(
    k:       Kit,
    id_str:  string,
    value:   ^$T,
    min_val: T       = min(T),
    max_val: T       = max(T),
    unit:    string  = "",
    width:   ui.Size = { .Grow, 1.0 },
    loc      := #caller_location,
) -> (changed: bool) where intrinsics.type_is_integer(T) {
    assert(value != nil)
    // i128 holds every integer type, so "-1" or 20 digits are out of range instead of wrapping.
    val_buf: [NUMBER_TEXT_MAX]u8
    display := fmt.bprintf(val_buf[:], "%d", value^)
    committed, parsed := number_field_raw(
        k, id_str, display, "0", unit, width, loc, i128(min_val), i128(max_val),
        proc(text: string) -> (i128, bool) { return strconv.parse_i128(text) },
    )
    if committed && T(parsed) != value^ {
        value^  = T(parsed)
        changed = true
    }
    return changed
}

float_field :: proc(
    k:       Kit,
    id_str:  string,
    value:   ^$T,
    min_val: T       = -1e9,
    max_val: T       = 1e9,
    unit:    string  = "",
    width:   ui.Size = { .Grow, 1.0 },
    loc      := #caller_location,
) -> (changed: bool) where intrinsics.type_is_float(T) {
    assert(value != nil)
    // In f64: as f32, 1000.00001 rounds to an accepted 1000.
    committed, parsed := number_field_raw(
        k, id_str, float_string(value^), "0.0", unit, width, loc, f64(min_val), f64(max_val),
        proc(text: string) -> (f64, bool) {
            parsed, ok := strconv.parse_f64(text)
            return parsed, ok && parsed == parsed // Parses as "nan"
        },
    )
    if committed && T(parsed) != value^ {
        value^  = T(parsed)
        changed = true
    }
    return changed
}

@(private = "file")
number_field_raw :: proc(
    k:                Kit,
    id_str:           string,
    display:          string,
    placeholder:      string,
    unit:             string,
    width:            ui.Size,
    loc:              runtime.Source_Code_Location,
    min_val, max_val: $W,
    parse:            proc(text: string) -> (W, bool),
) -> (committed: bool, value: W) {
    row_id := ui.id_from_int(k.ui, id_str, 0x4E46, loc) if len(id_str) > 0 else ui.id_from_string(k.ui, "", loc)
    if ui.row(k.ui, { id_override = row_id, width = width, gap_lp = 6, cross_align = .Center }, loc) {
        res, _ := text_field_raw(k, id_str, display, placeholder, k.fonts[.Mono], ui.size_grow(), false, NUMBER_TEXT_MAX, loc)
        if res.editing || res.committed {
            parsed, ok := parse(strings.trim_space(res.text))
            if res.editing do k.ui.text_edit.invalid = !ok || parsed < min_val || parsed > max_val
            if res.committed && ok {
                value     = clamp(parsed, min_val, max_val)
                committed = true
            }
        }
        if len(unit) > 0 {
            mono(k, unit)
        }
    }
    return committed, value
}

// =================================================================================================
// Scrollbars
// =================================================================================================

SCROLLBAR_HIT_LP       :: f32(12.0) // The thumb itself is too thin to aim at

// See `ui.State.scrollbar_mode`.
scrollbar_overlay :: proc(k: Kit, scroll_id: base.Id, flags: ui.Box_Flags = { .Scroll_Y }) {
    ctx   := k.ui
    entry := ui.scroll_entry_ptr(ctx, scroll_id)
    if entry == nil do return
    rect, has_rect := ui.prev_rect(ctx, scroll_id)
    if !has_rect do return

    size := [2]f32{ rect.width_px, rect.height_px }
    show: [2]bool
    for axis in 0 ..< 2 {
        scrolls := (.Scroll_X if axis == 0 else .Scroll_Y) in flags
        show[axis] = scrolls && entry.content_px[axis] > entry.view_px[axis] + 0.5 && entry.view_px[axis] > 0 && size[axis] > 8
    }
    if !show[0] && !show[1] do return

    // Before drawing, so a drag keeps an auto-hiding bar visible.
    bar_ids := [2]base.Id{ ui.id_from_int(ctx, "sb_x", int(scroll_id)), ui.id_from_int(ctx, "sb_y", int(scroll_id)) }
    sigs: [2]ui.Signal
    for axis in 0 ..< 2 {
        if show[axis] do sigs[axis] = ui.interact(ctx, bar_ids[axis], { .Clickable, .Draggable })
    }

    alpha: f32 = 1.0
    if ctx.scrollbar_mode == .Overlay_Auto_Hide {
        container_hovered := ui.pointer_allowed(ctx) &&
            ctx.input.mouse_window == ctx.window &&
            base.rect_contains(rect, ctx.input.mouse_pos_px)
        want_visible := container_hovered || sigs[0].active || sigs[1].active
        target_alpha := f32(1.0) if want_visible else f32(0.0)
        fade_speed   := f32(18.0) if want_visible else f32(4.5)
        _ = ui.anim_f32(ctx, &entry.thumb_alpha, target_alpha, fade_speed, 0.01)
        alpha = clamp(entry.thumb_alpha, 0.0, 1.0)
    } else {
        entry.thumb_alpha = 1.0
    }

    for axis in 0 ..< 2 {
        if show[axis] do scrollbar_axis(k, scroll_id, entry, rect, axis, show[1 - axis], alpha, bar_ids[axis], sigs[axis])
    }
}

// `axis` 0 is horizontal, 1 vertical; `across` is the other one.
@(private = "file")
scrollbar_axis :: proc(
    k:          Kit,
    scroll_id:  base.Id,
    entry:      ^ui.Scroll_Entry,
    rect:       base.Rect,
    axis:       int,
    both_shown: bool,
    alpha:      f32,
    bar_id:     base.Id,
    sig:        ui.Signal,
) {
    ctx       := k.ui
    theme     := k.theme
    scale     := ctx.dpi_scale
    across    := 1 - axis
    is_gutter := ctx.scrollbar_mode == .Gutter
    gutter_px := ui.metric_scrollbar_gutter_lp(theme.metrics) * scale
    strip_px  := gutter_px if is_gutter else SCROLLBAR_HIT_LP * scale
    thumb_px  := max((5.0 if is_gutter else 4.0) * scale, 2.0)
    pad_px    := (2.0 if is_gutter else 4.0) * scale
    corner_px := (gutter_px if is_gutter else 8.0 * scale) if both_shown else 0

    rect_pos  := [2]f32{ rect.x_px, rect.y_px }
    rect_size := [2]f32{ rect.width_px, rect.height_px }
    make_rect :: proc(pos, size: [2]f32) -> base.Rect { return { pos.x, pos.y, size.x, size.y } }

    track_start := rect_pos[axis] + pad_px
    track_len   := max(rect_size[axis] - pad_px * 2 - corner_px, 1.0)
    min_len     := min(ui.metric_scrollbar_min_thumb_lp(theme.metrics) * scale, track_len)
    thumb_len   := clamp(track_len * (entry.view_px[axis] / entry.content_px[axis]), min_len, track_len)
    travel      := track_len - thumb_len
    max_scroll  := max(entry.content_px[axis] - entry.view_px[axis], 1.0)
    thumb_start := track_start + travel * clamp(entry.offset_px[axis] / max_scroll, 0.0, 1.0)

    if sig.active && travel > 0 {
        // The grabbed point stays under the mouse. A press on the empty track jumps there first.
        if sig.pressed {
            press_px := ctx.active_drag_start_px[axis]
            on_thumb := press_px >= thumb_start && press_px <= thumb_start + thumb_len
            ctx.drag_start_value = f64(press_px - thumb_start) if on_thumb else f64(thumb_len * 0.5)
        }
        wanted_px := ctx.input.mouse_pos_px[axis] - f32(ctx.drag_start_value) - track_start
        offset_px := wanted_px / travel * max_scroll
        if axis == 0 { ui.scroll_set_x(ctx, scroll_id, offset_px) } else { ui.scroll_set_y(ctx, scroll_id, offset_px) }
        thumb_start = track_start + travel * clamp(entry.offset_px[axis] / max_scroll, 0.0, 1.0)
    }

    strip_pos, strip_size := rect_pos, rect_size
    strip_pos[across]   += rect_size[across] - strip_px
    strip_size[across]   = strip_px
    strip_size[axis]    -= corner_px
    strip_style := ui.Box_Style{}
    if is_gutter {
        strip_style.fill_color   = theme.track
        strip_style.border_color = theme.hair
        strip_style.borders_px   = { 1, 0, 0, 0 } if axis == 0 else { 0, 0, 0, 1 }
    }
    _ = ui.push_box(ctx, {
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
    _ = ui.push_box(ctx, {
        id            = ui.id_from_int(ctx, "sb_thumb", int(bar_id)),
        flags         = { .Floating, .Draw_Background },
        floating_rect = make_rect(thumb_pos, thumb_size),
        style         = ui.Box_Style{
            fill_color = base.color_with_alpha(color, u8(255.0 * alpha)),
            radii_lp   = base.radii_all(theme_round_lp(theme, thumb_px / scale)),
        },
    })
}

// =================================================================================================
// Divider, Badge, Progress, Checkbox, Segmented, Section, Slider, Drag, Dropdown & Tooltip
// =================================================================================================

divider :: proc(k: Kit, label: string = "", loc := #caller_location) {
    theme := k.theme
    if len(label) == 0 {
        _ = ui.push_box(k.ui, {
            id    = ui.id_from_string(k.ui, "", loc),
            flags = { .Draw_Background },
            size  = { ui.size_grow(), ui.size_lp(1) },
            style = ui.Box_Style{ fill_color = theme.hair },
        })
        return
    }
    if ui.row(k.ui, { width = ui.size_grow(), gap_lp = 8, cross_align = .Center }, loc) {
        _ = ui.push_box(k.ui, {
            id    = ui.id_from_string(k.ui, "__dl"),
            flags = { .Draw_Background },
            size  = { ui.size_grow(), ui.size_lp(1) },
            style = ui.Box_Style{ fill_color = theme.hair },
        })
        mono(k, label, .Dim, theme.text_lp[.Caption])
        _ = ui.push_box(k.ui, {
            id    = ui.id_from_string(k.ui, "__dr"),
            flags = { .Draw_Background },
            size  = { ui.size_grow(), ui.size_lp(1) },
            style = ui.Box_Style{ fill_color = theme.hair },
        })
    }
}

Badge_Tone :: enum u8 {
    Neutral,
    Accent,
    Success,
    Warn,
    Danger,
}

badge :: proc(k: Kit, text: string, tone: Badge_Tone = .Neutral, loc := #caller_location) {
    theme      := k.theme
    bg_color   := theme.face1
    edge_color := theme.edge2
    text_color := theme.ink2
    switch tone {
    case .Neutral:
    case .Accent:
        bg_color   = base.color_with_alpha(theme.lime, 36)
        edge_color = theme.lime_line
        text_color = theme.lime_line
    case .Success:
        bg_color   = base.color_with_alpha(theme.ok, 36)
        edge_color = theme.ok
        text_color = theme.ok
    case .Warn:
        bg_color   = base.color_with_alpha(theme.amber, 36)
        edge_color = theme.amber
        text_color = theme.amber
    case .Danger:
        bg_color   = base.color_with_alpha(theme.over, 40)
        edge_color = theme.over
        text_color = theme.over_text
    }

    _ = ui.push_box(k.ui, {
        id     = ui.id_from_string(k.ui, text, loc),
        flags  = { .Draw_Background, .Draw_Border, .Draw_Text },
        size   = { ui.size_fit(), ui.size_lp(18) },
        pad_lp = { 7, 0 },
        text   = text,
        style  = ui.Box_Style{
            fill_color    = bg_color,
            border_color  = edge_color,
            borders_px    = base.borders_all(1),
            radii_lp      = base.radii_all(theme_round_lp(theme, 18)),
            font_id       = k.fonts[.Mono],
            font_size_lp  = theme.text_lp[.Caption],
            text_centered = true,
            text_color    = text_color,
        },
    })
}

progress_bar :: proc(
    k:         Kit,
    fraction:  f32,
    label:     string  = "",
    width:     ui.Size = { .Grow, 1.0 },
    height_lp: f32     = 18.0,
    loc        := #caller_location,
) {
    theme   := k.theme
    clamped := clamp(fraction, 0.0, 1.0)
    style   := style_well(theme)
    style.radii_lp      = base.radii_all(theme_round_lp(theme, height_lp))
    style.font_id       = k.fonts[.Mono]
    style.font_size_lp  = theme.text_lp[.Caption]
    style.text_centered = true
    style.text_color    = theme.on_lime if clamped > 0.52 else theme.ink

    fill := new(Progress_Draw, context.temp_allocator)
    fill^ = Progress_Draw{ norm = clamped, look = { fill_color = theme.lime, radii_lp = style.radii_lp } }
    _ = ui.push_box(k.ui, {
        id               = ui.id_from_string(k.ui, "", loc),
        flags            = { .Clip_Children, .Draw_Text } | ui.draw_flags_from_style(style),
        size             = { width, ui.size_lp(height_lp) },
        style            = style,
        text             = label,
        custom_draw      = progress_draw,
        custom_draw_data = fill,
    })
}

@(private = "file")
Progress_Draw :: struct {
    norm: f32, // 0 to 1
    look: ui.Box_Style,
}

@(private = "file")
progress_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
    fill := cast(^Progress_Draw)user_data
    if fill.norm <= 0 do return
    rect := box.rect
    rect.width_px = math.round(rect.width_px * fill.norm)
    ui.draw_surface(ctx, rect, ui.box_content_clip(ctx, box), &fill.look, { .Draw_Background })
}

// `-` when only some are checked.
checkbox :: proc(
    k:             Kit,
    label:         string,
    value:         ^bool,
    indeterminate: bool = false,
    loc            := #caller_location,
) -> ui.Signal {
    assert(value != nil)
    theme  := k.theme
    flags  := ui.Box_Flags{ .Clickable, .Focusable }
    box_id := ui.id_from_string(k.ui, label, loc)
    signal := ui.interact(k.ui, box_id, flags)
    if signal.clicked {
        value^ = !value^
    }

    checked := value^
    is_lit  := checked || indeterminate
    if ui.row(k.ui, { id = label, height = ui.size_lp(22), pad_lp = { 2, 0 }, gap_lp = 7, cross_align = .Center, flags = flags }, loc) {
        check_style := style_well(theme)
        check_style.radii_lp      = base.radii_all(theme.radius_item_lp)
        check_style.font_id       = font.ICONS
        check_style.font_size_lp  = 13.0
        check_style.text_centered = true
        if is_lit {
            check_style.fill_color     = theme.lime
            check_style.fill_color_end = theme.lime
            check_style.border_color   = theme.lime_edge
            check_style.inset_lp       = 0
            check_style.text_color     = theme.on_lime
        } else if signal.hovered {
            check_style.border_color = theme.lit
        }

        mark := font.icon_str(.Minus if indeterminate else .Check) if is_lit else ""
        _ = ui.push_box(k.ui, {
            id    = ui.id_from_string(k.ui, "__chk"),
            flags = { .Draw_Background, .Draw_Border } | ({ .Draw_Text } if is_lit else {}) | ({ .Focus_Ring } if signal.focus_visible else {}),
            size  = { ui.size_lp(16), ui.size_lp(16) },
            style = check_style,
            text  = mark,
        })

        control_label(k, label, .Primary if (signal.hovered || is_lit) else .Secondary)
    }
    return signal
}

// One of a few, in a well.
segmented :: proc(
    k:        Kit,
    id_str:   string,
    options:  []string,
    selected: ^int,
    loc       := #caller_location,
) -> (changed: bool) {
    assert(selected != nil)
    theme := k.theme
    well_style := style_well(theme)
    well_style.radii_lp = base.radii_all(theme.radius_popup_lp)

    if ui.row(k.ui, { id = id_str, pad_lp = { 2, 2 }, gap_lp = 2, cross_align = .Center, style = well_style }, loc) {
        for opt_idx in 0 ..< len(options) {
            is_active := selected^ == opt_idx
            sig := button_box(
                k, ui.id_from_int(k.ui, "__seg", opt_idx), options[opt_idx],
                k.fonts[.Strong] if is_active else k.fonts[.Body], theme.text_lp[.Small], ui.size_fit(), { 9, 0 },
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
section_pop :: proc(k: Kit, _: string, _: ^bool, _: runtime.Source_Code_Location, entered: bool) {
    if entered do ui.pop_parent(k.ui)
}

// `if section(k, "Timing", &open) { ... }`
@(deferred_in_out = section_pop)
section :: proc(
    k:     Kit,
    label: string,
    open:  ^bool,
    loc    := #caller_location,
) -> bool {
    assert(open != nil)
    theme   := k.theme
    hdr_id  := ui.id_from_string(k.ui, label, loc)
    hdr_sig := ui.interact(k.ui, hdr_id, { .Clickable, .Focusable })
    if hdr_sig.clicked {
        open^ = !open^
    }

    hdr_style := ui.Box_Style{
        radii_lp     = base.radii_all(theme.radius_item_lp),
        borders_px   = { 0, 0, 1, 0 },
        border_color = theme.hair,
    }
    if hdr_sig.hovered {
        hdr_style.fill_color = theme.hover
    }
    hdr_flags := ui.Box_Flags{ .Clickable, .Focusable } | ({ .Focus_Ring } if hdr_sig.focus_visible else {})
    if ui.row(k.ui, { id = label, width = ui.size_grow(), height = ui.size_lp(theme.control_h_lp[.Md]), pad_lp = { 4, 0 }, gap_lp = 6, cross_align = .Center, flags = hdr_flags, style = hdr_style }, loc) {
        icon_color(k, .Chevron_Down if open^ else .Chevron_Right, 13.0, theme.lime_line if open^ else theme.dim)
        heading(k, ui.display_label(label), theme.text_lp[.Control])
    }

    if !open^ do return false
    return ui.push_container(k.ui, .Col, {
        id     = fmt.tprintf("%s_body", label),
        width  = ui.size_grow(),
        pad_lp = { 10, 6 },
        gap_lp = 6,
    }, loc)
}

// Arrows step, Page keys step by ten, Home and End jump.
@(private = "file")
value_keys :: proc(ctx: ^ui.State, focused: bool) -> (steps: f64, to_min, to_max: bool) {
    if !focused do return
    for _ in 0 ..< base.EVENT_CAPACITY {
        if base.input_consume_key_press(ctx.events, .Right, {}, true) || base.input_consume_key_press(ctx.events, .Up, {}, true) {
            steps += 1
        } else if base.input_consume_key_press(ctx.events, .Left, {}, true) || base.input_consume_key_press(ctx.events, .Down, {}, true) {
            steps -= 1
        } else if base.input_consume_key_press(ctx.events, .Page_Up, {}, true) {
            steps += 10
        } else if base.input_consume_key_press(ctx.events, .Page_Down, {}, true) {
            steps -= 10
        } else {
            break
        }
    }
    to_min = base.input_consume_key_press(ctx.events, .Home)
    to_max = base.input_consume_key_press(ctx.events, .End)
    return steps, to_min, to_max
}

@(private = "file")
value_set :: proc(ctx: ^ui.State, value: ^$T, raw: f64, min_val, max_val: T) -> (changed: bool) {
    // Compare before converting: f64(max(u64)) no longer fits a u64.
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
    ctx.needs_redraw = true
    return true
}

SLIDER_TRACK_H_LP :: f32(6.0)
SLIDER_THUMB_LP   :: f32(14.0)

@(private = "file")
Slider_Draw :: struct {
    norm:           f32, // 0 to 1
    track:          ui.Box_Style,
    fill:           ui.Box_Style,
    thumb:          ui.Box_Style,
    has_focus_ring: bool,
}

// After the layout, so the thumb is on the track of this frame.
@(private = "file")
slider_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
    look     := cast(^Slider_Draw)user_data
    scale    := ctx.dpi_scale
    middle_y := box.rect.y_px + box.rect.height_px * 0.5
    half_px  := SLIDER_TRACK_H_LP * 0.5 * scale

    track := base.Rect{ x_px = box.rect.x_px, y_px = math.round(middle_y - half_px), width_px = box.rect.width_px }
    track.height_px = math.round(middle_y + half_px) - track.y_px
    ui.draw_surface(ctx, track, box.clip_px, &look.track, ui.draw_flags_from_style(look.track))
    if look.norm > 0 {
        fill := track
        fill.width_px = math.round(track.width_px * look.norm)
        ui.draw_surface(ctx, fill, box.clip_px, &look.fill, { .Draw_Background })
    }

    thumb_px := SLIDER_THUMB_LP * scale
    thumb    := base.Rect{ track.x_px + track.width_px * look.norm - thumb_px * 0.5, middle_y - thumb_px * 0.5, thumb_px, thumb_px }
    ui.draw_surface(ctx, thumb, box.clip_px, &look.thumb, { .Draw_Background, .Draw_Border })
    if look.has_focus_ring do ui.draw_focus_ring(ctx, thumb, look.thumb.radii_lp, box.clip_px)
}

// `step` > 0 snaps, counted from `min_val`. Same `value_w_lp` = tracks of the same length.
slider :: proc(
    k:       Kit,
    id_str:  string,
    value:   ^$T,
    min_val: T,
    max_val: T,
    format:  string  = "",
    width:   ui.Size = { .Grow, 1.0 },
    step:    f64     = 0,
    value_w_lp: f32  = 0, // Room for the number, at least for `min_val` and `max_val`
    loc      := #caller_location,
) -> (changed: bool) where intrinsics.type_is_numeric(T) {
    assert(value != nil && max_val > min_val && step >= 0)
    theme := k.theme
    ctx   := k.ui
    scale := ctx.dpi_scale
    min_f := f64(min_val)
    max_f := f64(max_val)

    row_id := ui.id_from_int(ctx, id_str, 0x511D, loc) if len(id_str) > 0 else ui.id_from_string(ctx, "", loc)
    if ui.row(ctx, { id_override = row_id, width = width, height = ui.size_lp(22), gap_lp = 8, cross_align = .Center }, loc) {
        // The whole row takes the mouse, not only the 6 px line.
        flags := ui.Box_Flags{ .Clickable, .Draggable, .Focusable }
        id    := ui.id_from_string(ctx, id_str, loc)
        sig   := ui.interact(ctx, id, flags)
        if sig.active && sig.prev_rect.width_px > 1.0 {
            norm_f := clamp(f64(ctx.input.mouse_pos_px.x - sig.prev_rect.x_px) / f64(sig.prev_rect.width_px), 0.0, 1.0)
            offset_f := norm_f * (max_f - min_f)
            if step > 0 do offset_f = math.round(offset_f / step) * step
            if value_set(ctx, value, min_f + offset_f, min_val, max_val) do changed = true
        }
        if sig.active || sig.hovered do ctx.desired_cursor = .Hand

        steps, to_min, to_max := value_keys(ctx, sig.focused)
        key_step := 1.0 when intrinsics.type_is_integer(T) else (max_f - min_f) / 100.0
        if step > 0 do key_step = step
        if steps != 0 && value_set(ctx, value, f64(value^) + steps * key_step, min_val, max_val) do changed = true
        if to_min && value_set(ctx, value, min_f, min_val, max_val) do changed = true
        if to_max && value_set(ctx, value, max_f, min_val, max_val) do changed = true

        norm := f32(clamp((f64(value^) - min_f) / (max_f - min_f), 0.0, 1.0))
        look := new(Slider_Draw, context.temp_allocator)
        look^ = Slider_Draw{
            norm           = norm,
            track          = style_well(theme),
            fill           = { fill_color = theme.lime, radii_lp = base.radii_all(theme_round_lp(theme, SLIDER_TRACK_H_LP)) },
            thumb          = {
                fill_color   = theme.ink if (sig.active || sig.hovered) else theme.face1,
                border_color = theme.lime_line if sig.active else theme.lit,
                borders_px   = base.borders_all(1.5),
                radii_lp     = base.radii_all(theme_round_lp(theme, SLIDER_THUMB_LP)),
            },
            has_focus_ring = sig.focus_visible,
        }
        look.track.radii_lp = look.fill.radii_lp
        _ = ui.push_box(ctx, {
            id               = id,
            flags            = flags,
            size             = { ui.size_grow(), ui.size_lp(22) },
            custom_draw      = slider_draw,
            custom_draw_data = look,
        })
        default_fmt := "%d" when intrinsics.type_is_integer(T) else "%.2f"
        active_fmt  := format if len(format) > 0 else default_fmt
        val_buf: [NUMBER_TEXT_MAX]u8
        val_str     := fmt.bprintf(val_buf[:], active_fmt, value^)
        font_lp     := theme.text_lp[.Small]
        val_width_lp := value_w_lp
        if val_width_lp <= 0 {
            min_buf, max_buf: [NUMBER_TEXT_MAX]u8
            font_px := font_lp * scale
            w_px    := max(
                ui.measure_text(ctx, font_px, fmt.bprintf(min_buf[:], active_fmt, min_val), k.fonts[.Mono]).x,
                ui.measure_text(ctx, font_px, fmt.bprintf(max_buf[:], active_fmt, max_val), k.fonts[.Mono]).x,
            )
            val_width_lp = math.ceil(w_px) / scale
        }
        _ = ui.push_box(ctx, {
            id    = ui.id_from_string(ctx, "__svalue"),
            flags = { .Draw_Text },
            size  = { ui.size_lp(val_width_lp), ui.size_lp(22) },
            text  = val_str,
            style = ui.Box_Style{
                font_id        = k.fonts[.Mono],
                font_size_lp   = font_lp,
                text_vcentered = true,
                text_right     = true,
                text_color     = tone_color(theme, .Primary if sig.active else .Secondary),
            },
        })
    }
    return changed
}

// Drag sideways to change, Shift = 0.1x.
drag :: proc(
    k:       Kit,
    id_str:  string,
    value:   ^$T,
    min_val: T       = min(T),
    max_val: T       = max(T),
    speed:   f64     = 0.05,
    format:  string  = "",
    unit:    string  = "",
    width:   ui.Size = { .Grow, 1.0 },
    loc      := #caller_location,
) -> (changed: bool) where intrinsics.type_is_numeric(T) {
    assert(value != nil)
    theme := k.theme
    ctx   := k.ui
    flags := ui.Box_Flags{ .Clickable, .Draggable, .Focusable }
    id    := ui.id_from_string(ctx, id_str, loc)
    sig   := ui.interact(ctx, id, flags)

    // Added up per frame: scaling the whole distance would jump when Shift goes down.
    // Fractions are kept, so slow drags of an integer still move it.
    if sig.pressed do ctx.drag_start_value = f64(value^)
    if sig.dragging {
        fine := 0.1 if (.Shift in ctx.input.modifiers) else 1.0
        ctx.drag_start_value += f64(sig.drag_delta_px.x) / f64(max(ctx.dpi_scale, 0.25)) * speed * fine
        ctx.drag_start_value  = clamp(ctx.drag_start_value, f64(min_val), f64(max_val))
        if value_set(ctx, value, ctx.drag_start_value, min_val, max_val) do changed = true
    }
    if sig.active || sig.hovered do ctx.desired_cursor = .Resize_EW

    steps, _, _ := value_keys(ctx, sig.focused)
    key_step := max(speed, 1.0) when intrinsics.type_is_integer(T) else speed
    if steps != 0 && value_set(ctx, value, f64(value^) + steps * key_step, min_val, max_val) do changed = true

    style := style_well(theme)
    style.font_id       = k.fonts[.Mono]
    style.font_size_lp  = theme.text_lp[.Control]
    style.text_centered = true
    style.text_color    = theme.lime_line if sig.active else theme.ink
    if sig.active {
        style.border_color = theme.lime_line
    } else if sig.hovered {
        style.border_color = theme.lit
    }

    default_fmt := "%d" when intrinsics.type_is_integer(T) else "%.2f"
    active_fmt  := format if len(format) > 0 else default_fmt
    val_buf, full_buf: [NUMBER_TEXT_MAX]u8
    formatted   := fmt.bprintf(val_buf[:], active_fmt, value^)
    display_str := formatted if len(unit) == 0 else fmt.bprintf(full_buf[:], "%s %s", formatted, unit)
    _ = ui.push_box(ctx, {
        id     = id,
        flags  = flags | { .Draw_Background, .Draw_Border, .Draw_Text, .Clip_Children } | ({ .Focus_Ring } if sig.focus_visible else {}),
        size   = { width, ui.size_lp(theme.control_h_lp[.Md]) },
        pad_lp = { 8, 0 },
        style  = style,
        text   = display_str,
    })
    return changed
}

DROPDOWN_MIN_W_LP     :: f32(96.0)
DROPDOWN_MAX_H_LP     :: f32(240.0)
DROPDOWN_MEASURED_MAX :: 32 // To size a .Fit dropdown

// Keys: Down, Up, Space, Enter open it; arrows, Home, End, first letter move; Enter picks.
dropdown :: proc(
    k:        Kit,
    id_str:   string,
    options:  []string,
    selected: ^int,
    width:    ui.Size = { .Grow, 1.0 },
    loc       := #caller_location,
) -> (changed: bool) {
    assert(selected != nil)
    if len(options) == 0 do return false

    theme   := k.theme
    ctx     := k.ui
    scale   := ctx.dpi_scale
    font_lp := theme.text_lp[.Control]
    cur_idx := clamp(selected^, 0, len(options) - 1)

    drop_id := ui.id_from_string(ctx, id_str, loc)
    flags   := ui.Box_Flags{ .Clickable, .Focusable, .Clip_Children }
    sig     := ui.interact(ctx, drop_id, flags)
    opens   := sig.clicked
    if sig.focused && !opens && ctx.menu.id != drop_id {
        opens = base.input_consume_key_press(ctx.events, .Down) || base.input_consume_key_press(ctx.events, .Up)
    }
    if opens do menu_open(ctx, drop_id, sig.prev_rect, by_mouse = false, cursor = cur_idx)
    is_open := ctx.menu.id == drop_id

    // As wide as the widest option, so picking does not move it.
    PAD_X      :: f32(10.0)
    CHEVRON_W  :: f32(14.0)
    box_width  := width
    if width.kind == .Fit {
        text_w: f32
        for option in options[:min(len(options), DROPDOWN_MEASURED_MAX)] {
            text_w = max(text_w, ui.measure_text(ctx, font_lp * scale, option, k.fonts[.Strong]).x / scale)
        }
        box_width = ui.size_lp(math.ceil(text_w) + PAD_X * 2 + CHEVRON_W + 6)
    }

    style, parts := control_style(theme, .Default, control_state(sig, is_open))
    if ui.row(ctx, {
        id_override = drop_id,
        width       = box_width,
        height      = ui.size_lp(theme.control_h_lp[.Md]),
        min_size_lp = { DROPDOWN_MIN_W_LP, 0 },
        pad_lp      = { PAD_X, 0 },
        gap_lp      = 6,
        cross_align = .Center,
        flags       = flags | parts | ({ .Focus_Ring } if sig.focus_visible else {}),
        style       = style,
    }) {
        _ = ui.push_box(ctx, {
            id    = ui.id_from_string(ctx, "__dd_label"),
            flags = { .Draw_Text, .Clip_Children },
            size  = { ui.size_grow(), ui.size_grow() },
            text  = options[cur_idx],
            style = ui.Box_Style{
                font_id        = k.fonts[.Strong],
                font_size_lp   = font_lp,
                text_vcentered = true,
                text_overflow  = .Ellipsis,
                text_color     = style.text_color,
            },
        })
        icon_color(k, .Chevron_Down, CHEVRON_W, theme.dim)
    }

    if !is_open do return false

    items := make([]Menu_Item, len(options), context.temp_allocator)
    for option, idx in options {
        items[idx] = { id = u32(idx + 1), label = option, flags = { .Checked } if idx == cur_idx else {} }
    }
    picked := int(menu(k, drop_id, items, sig.prev_rect.width_px, DROPDOWN_MAX_H_LP * scale)) - 1
    if picked < 0 do return false

    changed   = picked != selected^
    selected^ = picked
    return changed
}

TOOLTIP_DELAY_S :: f32(0.45)
TOOLTIP_WARM_MS :: 400 // So soon after another one there is no delay: moving along a toolbar
TOOLTIP_PAD_LP  :: [2]f32{ 7, 4 }

// For what is under the mouse now. Buttons have `tooltip` in their desc, and cut-off text needs nothing.
tooltip_offer :: proc(ctx: ^ui.State, id: base.Id, anchor: base.Rect, text: string) {
    if len(text) == 0 do return
    ctx.tooltip.id     = id
    ctx.tooltip.anchor = anchor
    ctx.tooltip.text   = text
}

// Below the mouse, for something that is not a box.
tooltip :: proc(k: Kit, show: bool, text: string, loc := #caller_location) {
    if !show do return
    mouse_px := k.ui.input.mouse_pos_px
    tooltip_offer(k.ui, ui.id_from_string(k.ui, "__tooltip", loc), { mouse_px.x, mouse_px.y, 1, 16 * k.ui.dpi_scale }, text)
}

// Last in the frame.
tooltip_show :: proc(k: Kit) {
    ctx, theme, scale := k.ui, k.theme, k.ui.dpi_scale
    tip    := &ctx.tooltip
    is_cut := tip.id == base.ID_NIL && tip.cut_id != base.ID_NIL
    if is_cut do tooltip_offer(ctx, tip.cut_id, tip.cut_rect, base.text_buf_str(&tip.cut_text))

    if tip.id != tip.timed_id {
        is_warm       := time.duration_milliseconds(time.tick_since(tip.shown_at)) < TOOLTIP_WARM_MS
        tip.timed_id   = tip.id
        tip.wait_s     = TOOLTIP_DELAY_S if is_warm else 0
        tip.wait_start = time.tick_now()
        tip.muted      = false
        ui.animate_reset(ctx, base.Id(0x5449505f46414445), 0.35 if is_warm else 0.0)
    }
    if ctx.active_id != base.ID_NIL do tip.muted = true // Also while something is dragged over it
    if tip.id == base.ID_NIL || tip.muted do return
    tip.wait_s += ctx.dt_s
    elapsed_s  := max(tip.wait_s, f32(time.duration_seconds(time.tick_since(tip.wait_start))))
    if elapsed_s < TOOLTIP_DELAY_S {
        remain_ms := u32(math.ceil((TOOLTIP_DELAY_S - elapsed_s) * 1000.0))
        ui.request_wakeup_ms(ctx, max(remain_ms, 1))
        return
    }
    tip.shown_at = time.tick_now()

    style := style_popover(theme)
    style.shadow_offset_lp = { 0, 4 }
    style.shadow_blur_lp   = 12
    style.font_id          = tip.cut_font_id if is_cut else k.fonts[.Body]
    style.font_size_lp     = tip.cut_font_lp if is_cut else theme.text_lp[.Small]
    style.text_centered    = true
    style.text_color       = theme.ink

    text_px := ui.measure_text(ctx, style.font_size_lp * scale, tip.text, style.font_id)
    pad_px  := TOOLTIP_PAD_LP * scale
    size_px := [2]f32{ math.ceil(text_px.x), math.ceil(text_px.y) } + pad_px * 2
    rect: base.Rect
    if is_cut {
        // Over the cut-off text, letter on letter, as if the box had room for it.
        middle_px := tip.anchor.y_px + tip.anchor.height_px * 0.5
        rect       = popup_rect(ctx, { x_px = tip.anchor.x_px - pad_px.x, y_px = middle_px - size_px.y * 0.5 }, size_px)
    } else {
        centered      := tip.anchor
        centered.x_px += (tip.anchor.width_px - size_px.x) * 0.5
        rect           = popup_rect(ctx, centered, size_px)
    }

    ui.push_parent(ctx, ui.BOX_ROOT)
    defer ui.pop_parent(ctx)
    tip_box := ui.push_box(ctx, {
        id            = ui.id_from_string(ctx, "__tooltip"),
        flags         = { .Floating, .Draw_Background, .Draw_Border, .Draw_Shadow, .Draw_Text, .Clip_Children },
        layer         = ui.LAYER_COUNT - 1,
        floating_rect = rect,
        style         = style,
        text          = tip.text,
    })
    fade_alpha := ui.animate_f32(ctx, base.Id(0x5449505f46414445), 1.0, 0.024, 0.0, 0.004)
    ui.set_box_layer_opacity(ctx, tip_box, fade_alpha)
}

// =================================================================================================
// Icons & Images
// =================================================================================================

icon :: proc(
    k:            Kit,
    icon:         font.Icon,
    icon_size_lp: f32  = 15.0,
    tone:         Tone = .Secondary,
    loc           := #caller_location,
) {
    icon_color(k, icon, icon_size_lp, tone_color(k.theme, tone), loc)
}

icon_color :: proc(
    k:            Kit,
    icon:         font.Icon,
    icon_size_lp: f32,
    color:        base.Color,
    loc           := #caller_location,
) {
    box_size := max(icon_size_lp, 12.0)
    _ = ui.push_box(k.ui, {
        id    = ui.id_from_string(k.ui, "", loc),
        flags = { .Draw_Text },
        size  = { ui.size_lp(box_size), ui.size_lp(box_size) },
        text  = font.icon_str(icon),
        style = ui.Box_Style{
            font_id       = font.ICONS,
            font_size_lp  = icon_size_lp,
            text_centered = true,
            text_color    = color,
        },
    })
}

icon_button :: proc(
    k:            Kit,
    id_str:       string,
    icon:         font.Icon,
    desc:         Button_Desc = { variant = .Ghost, size = .Sm },
    icon_size_lp: f32         = 14.0,
    loc           := #caller_location,
) -> ui.Signal {
    width := desc.width if desc.width.kind != .Fit else ui.size_lp(k.theme.control_h_lp[desc.size])
    return button_box(
        k, ui.id_from_string(k.ui, id_str, loc), font.icon_str(icon), font.ICONS, icon_size_lp, width, { 0, 0 }, desc,
    )
}

Image_Desc :: struct {
    width:         ui.Size,
    height:        ui.Size,
    uv_rect:       [4]f32,           // 0 -> the whole texture
    radii_lp:      f32,
    border_px:     f32,              // Not scaled, like borders_px
    border_color:  base.Color,
    tint:          base.Color, // 0 -> untinted
    force_nearest: bool,       // Sharp pixels
}

@(private = "file")
Image_Draw_Ctx :: struct {
    tex_slot:     u16,
    flags:        base.Primitive_Flags,
    uv_rect:      [4]f32,
    radii_lp:     f32,
    border_px:    f32,
    border_color: base.Color,
    tint:         base.Color,
}

@(private = "file")
image_draw_callback :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
    draw_ctx := cast(^Image_Draw_Ctx)user_data
    if draw_ctx == nil do return

    scale := max(ctx.dpi_scale, 0.25)
    ui.push_primitive(ctx, base.Primitive_Instance{
        pos_px       = { box.rect.x_px, box.rect.y_px },
        size_px      = { box.rect.width_px, box.rect.height_px },
        radii_px     = base.radii_all(draw_ctx.radii_lp * scale),
        borders_px   = base.borders_all(draw_ctx.border_px) if draw_ctx.border_px > 0 else {},
        clip_px      = box.clip_px,
        uv_rect      = draw_ctx.uv_rect,
        fill_color   = draw_ctx.tint,
        border_color = draw_ctx.border_color,
        kind         = .Image,
        flags        = draw_ctx.flags,
        tex_slot     = draw_ctx.tex_slot,
    })
}

image :: proc(
    k:     Kit,
    image: base.Image,
    desc:  Image_Desc = {},
    loc    := #caller_location,
) {
    width  := desc.width  if desc.width.kind  != .Fit else ui.size_lp(f32(image.width_px) if image.width_px > 0 else 32.0)
    height := desc.height if desc.height.kind != .Fit else ui.size_lp(f32(image.height_px) if image.height_px > 0 else 32.0)
    uv     := desc.uv_rect
    if uv == {} do uv = { 0, 0, 1, 1 }

    draw_ctx := new(Image_Draw_Ctx, context.temp_allocator)
    draw_ctx^ = Image_Draw_Ctx{
        tex_slot     = image.tex_slot,
        flags        = image.flags + ({ .Nearest } if desc.force_nearest else {}),
        uv_rect      = uv,
        radii_lp     = desc.radii_lp,
        border_px    = desc.border_px,
        border_color = desc.border_color if desc.border_color != 0 else k.theme.edge2,
        tint         = desc.tint if desc.tint != 0 else base.rgba8(255, 255, 255, 255),
    }

    _ = ui.push_box(k.ui, {
        id               = ui.id_from_string(k.ui, "", loc),
        size             = { width, height },
        custom_draw      = image_draw_callback,
        custom_draw_data = draw_ctx,
    })
}
