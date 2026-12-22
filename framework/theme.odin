package framework

import "core:testing"

// =================================================================================================
// UI Theme Tokens (from odin-app-kit/spec/theme.json) + Scalar Surface Knobs
// =================================================================================================

Theme_Kind :: enum u8 {
    Dark,
    Light,
}

// Optional per-theme interaction & chrome metrics (0 fields fall back to framework defaults).
UI_Metrics :: struct {
	wheel_scroll_step_px:   f32, // 0 -> UI_WHEEL_SCROLL_STEP_PX (36 px)
	scrollbar_gutter_px:    f32, // 0 -> UI_SCROLLBAR_GUTTER_PX (10 px)
	scrollbar_min_thumb_px: f32, // 0 -> UI_SCROLLBAR_MIN_THUMB_PX (20 px)
	drag_threshold_px:      f32, // 0 -> UI_DRAG_THRESHOLD_PX (6 px)
	table_x_scroll_pad_px:  f32, // 0 -> automatic (0 in .Gutter, gutter + 2 in .Overlay*)
}

@(require_results)
ui_metric_wheel_step_px :: proc(metrics: UI_Metrics) -> f32 {
	return metrics.wheel_scroll_step_px if metrics.wheel_scroll_step_px > 0 else UI_WHEEL_SCROLL_STEP_PX
}

@(require_results)
ui_metric_scrollbar_gutter_px :: proc(metrics: UI_Metrics) -> f32 {
	return metrics.scrollbar_gutter_px if metrics.scrollbar_gutter_px > 0 else UI_SCROLLBAR_GUTTER_PX
}

@(require_results)
ui_metric_scrollbar_min_thumb_px :: proc(metrics: UI_Metrics) -> f32 {
	return metrics.scrollbar_min_thumb_px if metrics.scrollbar_min_thumb_px > 0 else UI_SCROLLBAR_MIN_THUMB_PX
}

@(require_results)
ui_metric_drag_threshold_px :: proc(metrics: UI_Metrics) -> f32 {
	return metrics.drag_threshold_px if metrics.drag_threshold_px > 0 else UI_DRAG_THRESHOLD_PX
}

@(require_results)
ui_metric_table_x_scroll_pad_px :: proc(metrics: UI_Metrics, scrollbar_mode: UI_Scrollbar_Mode) -> f32 {
	if metrics.table_x_scroll_pad_px > 0 do return metrics.table_x_scroll_pad_px
	if scrollbar_mode == .Gutter do return 0.0
	return ui_metric_scrollbar_gutter_px(metrics) + 2.0
}

// What a control is for. Every button, tab and menu row takes its look from UI_Theme.controls.
UI_Control_Role :: enum u8 {
    Default,      // Raised neutral key
    Primary,      // Accent action
    Ghost,        // Transparent until hovered (toolbars, icon buttons)
    Danger,       // Destructive action
    Danger_Quiet, // Transparent until hovered, then destructive (window close)
    Tab,          // One of a set, sitting in a well (workspace tabs, segmented control)
    Item,         // Row of a popup list
}

UI_Control_State :: enum u8 {
    Rest,
    Hover,
    Active,
    Selected,
    Disabled,
}

// Colors of one control in one state. A color with alpha 0 is a part that is not drawn.
UI_Surface :: struct {
    fill:     Color_Rgba8_Packed, // Top of the vertical gradient
    fill_mid: Color_Rgba8_Packed, // At THEME_KEY_GRAD_STOP
    fill_end: Color_Rgba8_Packed, // Bottom
    border:   Color_Rgba8_Packed,
    inset:    Color_Rgba8_Packed, // 1 px line under the top edge
    shadow:   Color_Rgba8_Packed,
    text:     Color_Rgba8_Packed,
}

THEME_KEY_GRAD_STOP :: f32(0.55)
THEME_TEXT_CONTRAST_MIN :: f32(4.5) // WCAG AA for normal text

UI_Text_Role :: enum u8 {
    Caption, // Badges, table meta, HUD
    Small,   // Mono values, units, compact controls
    Control, // Buttons, fields, rows
    Body,
    Title,
}

UI_Theme :: struct {
    // Ground & surfaces
    ground:               Color_Rgba8_Packed,
    isle:                 Color_Rgba8_Packed,
    sheet:                Color_Rgba8_Packed,
    edge:                 Color_Rgba8_Packed,
    edge2:                Color_Rgba8_Packed,
    hair:                 Color_Rgba8_Packed,
    lit:                  Color_Rgba8_Packed,

    // Typography
    ink:                  Color_Rgba8_Packed,
    ink2:                 Color_Rgba8_Packed,
    dim:                  Color_Rgba8_Packed,
    faint:                Color_Rgba8_Packed,

    // Semantic accents & pools
    lime:                 Color_Rgba8_Packed,
    lime_line:            Color_Rgba8_Packed,
    lime_edge:            Color_Rgba8_Packed, // Border around a lime fill
    on_lime:              Color_Rgba8_Packed,
    focus:                Color_Rgba8_Packed, // Keyboard focus ring
    amber:                Color_Rgba8_Packed,
    ok:                   Color_Rgba8_Packed,
    agent:                Color_Rgba8_Packed,
    over:                 Color_Rgba8_Packed,
    over_text:            Color_Rgba8_Packed,
    pool_teal:            Color_Rgba8_Packed, // --tb
    pool_blue:            Color_Rgba8_Packed, // --ti
    pool_plum:            Color_Rgba8_Packed, // --tf
    wire:                 Color_Rgba8_Packed,
    dots:                 Color_Rgba8_Packed,

    // Sunken wells
    well:                 Color_Rgba8_Packed,
    well2:                Color_Rgba8_Packed,
    well_edge:            Color_Rgba8_Packed,
    well_shadow:          Color_Rgba8_Packed,

    // Raised surfaces & selection
    raised:               Color_Rgba8_Packed,
    raised_edge:          Color_Rgba8_Packed,
    raised_rule:          Color_Rgba8_Packed,
    raised_lit:           Color_Rgba8_Packed,
    face1:                Color_Rgba8_Packed,
    face2:                Color_Rgba8_Packed,
    sel1:                 Color_Rgba8_Packed,
    sel2:                 Color_Rgba8_Packed,
    hi:                   Color_Rgba8_Packed,
    hover:                Color_Rgba8_Packed, // List, tree & table row under the mouse
    zebra:                Color_Rgba8_Packed, // Every other table row
    track:                Color_Rgba8_Packed, // Scrollbar track
    bar:                  Color_Rgba8_Packed, // Scrollbar thumb

    // Menus & popovers
    menu:                 Color_Rgba8_Packed,
    menu_edge:            Color_Rgba8_Packed,
    menu_hover:           Color_Rgba8_Packed,
    pop_shadow:           Color_Rgba8_Packed,

    // Code editor
    line_number:          Color_Rgba8_Packed,
    code_keyword:         Color_Rgba8_Packed,
    code_type:            Color_Rgba8_Packed,
    code_string:          Color_Rgba8_Packed,
    code_number:          Color_Rgba8_Packed,
    code_directive:       Color_Rgba8_Packed,

    controls:             [UI_Control_Role][UI_Control_State]UI_Surface,

    // Scales (logical px)
    text_px:              [UI_Text_Role]f32,
    control_h_px:         [Kit_Size]f32,
    gap_px:               f32,
    radius_panel_px:      f32,
    radius_popup_px:      f32,
    radius_key_px:        f32,
    radius_well_px:       f32,
    radius_item_px:       f32, // Rows, menu items, small inner boxes

    // Depth knobs (0 everywhere = flat look, without touching shaders or widgets)
    key_shadow_blur_px:   f32,
    key_shadow_offset_y:  f32,
    key_inset_px:         f32,
    well_inset_px:        f32,
    text_gamma:           f32,
    metrics:              UI_Metrics,
}

// Colors a whole theme can be derived from (see theme_from_palette).
UI_Palette :: struct {
    kind:      Theme_Kind, // Dark / light base for shadows, highlights and status colors
    ground:    Color_Rgba8_Packed,
    isle:      Color_Rgba8_Packed,
    sheet:     Color_Rgba8_Packed,
    well:      Color_Rgba8_Packed,
    face:      Color_Rgba8_Packed,
    edge:      Color_Rgba8_Packed,
    ink:       Color_Rgba8_Packed,
    ink2:      Color_Rgba8_Packed,
    dim:       Color_Rgba8_Packed,
    accent:    Color_Rgba8_Packed,
    on_accent: Color_Rgba8_Packed,
    danger:    Color_Rgba8_Packed,
}

@(private = "file")
theme_key :: proc(top, mid, bottom, border, inset, shadow, text: Color_Rgba8_Packed) -> UI_Surface {
    return UI_Surface{ fill = top, fill_mid = mid, fill_end = bottom, border = border, inset = inset, shadow = shadow, text = text }
}

// Moves an accent toward the ink only as far as it takes to read on `fill`, so it keeps its hue.
@(private = "file", require_results)
theme_readable_text :: proc(theme: ^UI_Theme, text, fill: Color_Rgba8_Packed) -> Color_Rgba8_Packed {
    STEP_COUNT :: 10
    for step in 0 ..< STEP_COUNT {
        candidate := color_mix(text, theme.ink, f32(step) / STEP_COUNT)
        if color_contrast(candidate, fill) >= THEME_TEXT_CONTRAST_MIN do return candidate
    }
    return theme.ink
}

// The roles that look the same in every theme once its tokens are known, plus every Disabled state.
@(private = "file")
theme_derive_controls :: proc(theme: ^UI_Theme) {
    plain :: proc(fill, border, text: Color_Rgba8_Packed) -> UI_Surface {
        return UI_Surface{ fill = fill, fill_mid = fill, fill_end = fill, border = border, text = text }
    }
    shadow := theme.controls[.Default][.Rest].shadow
    pushed := theme.controls[.Default][.Active].inset
    lit    := color_mix(theme.over, theme.ink, 0.12)

    theme.controls[.Default][.Selected] = plain(theme.sel1, theme.lime_line, theme.ink)
    theme.controls[.Primary][.Selected] = theme.controls[.Primary][.Active]

    theme.controls[.Ghost] = {
        .Rest     = plain(0, 0, theme.ink2),
        .Hover    = plain(theme.sel1, theme.edge2, theme.ink),
        .Active   = plain(theme.controls[.Default][.Active].fill, theme.edge2, theme.ink),
        .Selected = plain(theme.face2, theme.edge2, theme_readable_text(theme, theme.lime_line, theme.face2)),
        .Disabled = plain(0, 0, theme.faint),
    }

    // White is unreadable on the bright orange of the dark theme, so take whichever text contrasts more.
    on_over := color_more_readable(theme.over, hex_rgba(0xffffff), hex_rgba(0x140603))
    theme.controls[.Danger] = {
        .Rest     = theme_key(theme.over, theme.over, theme.over, theme.over, theme.hi, shadow, on_over),
        .Hover    = theme_key(lit, lit, lit, theme.lit, theme.hi, shadow, color_more_readable(lit, hex_rgba(0xffffff), hex_rgba(0x140603))),
        .Active   = theme_key(theme.over, theme.over, theme.over, theme.over, pushed, 0, on_over),
        .Selected = theme_key(theme.over, theme.over, theme.over, theme.over, pushed, 0, on_over),
        .Disabled = {},
    }
    theme.controls[.Danger_Quiet] = {
        .Rest     = plain(0, 0, theme.ink2),
        .Hover    = plain(theme.over, theme.over, on_over),
        .Active   = plain(theme.over, theme.over, on_over),
        .Selected = plain(theme.over, theme.over, on_over),
        .Disabled = plain(0, 0, theme.faint),
    }

    face_mid := color_mix(theme.face1, theme.face2, THEME_KEY_GRAD_STOP)
    theme.controls[.Tab] = {
        .Rest     = plain(0, 0, theme.dim),
        .Hover    = plain(0, 0, theme.ink),
        .Active   = plain(0, 0, theme.ink),
        .Selected = theme_key(theme.face1, face_mid, theme.face2, 0, theme.hi, shadow, theme.ink),
        .Disabled = plain(0, 0, theme.faint),
    }
    theme.controls[.Item] = {
        .Rest     = plain(0, 0, theme.ink2),
        .Hover    = plain(theme.menu_hover, 0, theme.ink),
        .Active   = plain(theme.sel1, 0, theme.ink),
        .Selected = plain(theme.sel1, 0, theme_readable_text(theme, theme.lime_line, theme.sel1)),
        .Disabled = plain(0, 0, theme.faint),
    }

    // A disabled accent or danger button gives its color up: faded text on a bright fill is unreadable.
    off := plain(theme.isle, theme.edge2, theme.faint)
    theme.controls[.Default][.Disabled] = off
    theme.controls[.Primary][.Disabled] = off
    theme.controls[.Danger][.Disabled]  = off
}

@(require_results)
theme_make_dark :: proc() -> UI_Theme {
    theme := UI_Theme{
        ground              = hex_rgba(0x0e0e10),
        isle                = hex_rgba(0x141416),
        sheet               = hex_rgba(0x19191c),
        edge                = hex_rgba(0x222226),
        edge2               = hex_rgba(0x2a2a2f),
        hair                = hex_rgba(0x26262a),
        lit                 = hex_rgba(0x4a4a52),

        ink                 = hex_rgba(0xe8e8ea),
        ink2                = hex_rgba(0xb4b4b9),
        dim                 = hex_rgba(0x9d9da3),
        faint               = hex_rgba(0x6e6e76),

        lime                = hex_rgba(0xddde4b),
        lime_line           = hex_rgba(0xddde4b),
        lime_edge           = hex_rgba(0x7f8014),
        on_lime             = hex_rgba(0x1a1a06),
        focus               = hex_rgba(0xddde4b),
        amber               = hex_rgba(0xffb454),
        ok                  = hex_rgba(0x47c5cd),
        agent               = hex_rgba(0xc9bcff),
        over                = hex_rgba(0xf95c32),
        over_text           = hex_rgba(0xff9975),
        pool_teal           = hex_rgba(0x38a391),
        pool_blue           = hex_rgba(0x2a75ba),
        pool_plum           = hex_rgba(0x9a587f),
        wire                = hex_rgba(0x5a5a62),
        dots                = hex_rgba(0x2a2a2f),

        well                = hex_rgba(0x0c0c0e),
        well2               = hex_rgba(0x121215),
        well_edge           = hex_rgba(0x1d1d21),
        well_shadow         = hex_rgba(0x000000, 180),

        raised              = hex_rgba(0x1e1e22),
        raised_edge         = hex_rgba(0x303036),
        raised_rule         = hex_rgba(0x2a2a30),
        raised_lit          = hex_rgba(0x5a5a62),
        face1               = hex_rgba(0x2c2c31),
        face2               = hex_rgba(0x232327),
        sel1                = hex_rgba(0x26262b),
        sel2                = hex_rgba(0x212125),
        hi                  = rgba8(255, 255, 255, 18),
        hover               = hex_rgba(0x222227),
        zebra               = hex_rgba(0xffffff, 5),
        track               = hex_rgba(0x141417),
        bar                 = hex_rgba(0x4a4a55),

        menu                = hex_rgba(0x1f1f23),
        menu_edge           = hex_rgba(0x34343a),
        menu_hover          = hex_rgba(0x2a2a30),
        pop_shadow          = hex_rgba(0x000000, 140),

        line_number         = hex_rgba(0x5c5c63),
        code_keyword        = hex_rgba(0xa7b4ff),
        code_type           = hex_rgba(0x73c2fb),
        code_string         = hex_rgba(0xd7c98f),
        code_number         = hex_rgba(0x8fd8de),
        code_directive      = hex_rgba(0x64d2a3),

        text_px             = { .Caption = 10.5, .Small = 11.5, .Control = 12.0, .Body = 12.5, .Title = 13.0 },
        control_h_px        = { .Sm = 20.0, .Md = 24.0, .Lg = 30.0 },
        gap_px              = 6.0,
        radius_panel_px     = 8.0,
        radius_popup_px     = 6.0,
        radius_key_px       = 5.0,
        radius_well_px      = 5.0,
        radius_item_px      = 4.0,
        key_shadow_blur_px  = 2.0,
        key_shadow_offset_y = 1.0,
        key_inset_px        = 1.0,
        well_inset_px       = 2.0,
        text_gamma          = 0.78,
    }

    shadow, pushed := hex_rgba(0x000000, 220), hex_rgba(0x000000, 140)
    key_edge       := hex_rgba(0x111114)
    lime_hi        := rgba8(255, 255, 255, 45)
    theme.controls[.Default] = #partial {
        .Rest   = theme_key(hex_rgba(0x36363b), hex_rgba(0x27272b), hex_rgba(0x212125), key_edge, theme.hi, shadow, theme.ink),
        .Hover  = theme_key(hex_rgba(0x414148), hex_rgba(0x2f2f35), hex_rgba(0x27272c), theme.lit, theme.hi, shadow, theme.ink),
        .Active = theme_key(hex_rgba(0x1e1e22), hex_rgba(0x242428), hex_rgba(0x2a2a30), key_edge, pushed, 0, theme.ink),
    }
    theme.controls[.Primary] = #partial {
        .Rest   = theme_key(hex_rgba(0xe7e85c), hex_rgba(0xd6d743), hex_rgba(0xc9ca36), theme.lime_edge, lime_hi, shadow, theme.on_lime),
        .Hover  = theme_key(hex_rgba(0xefef6f), hex_rgba(0xe0e14f), hex_rgba(0xd2d340), theme.lime_edge, lime_hi, shadow, theme.on_lime),
        .Active = theme_key(hex_rgba(0xc2c330), hex_rgba(0xcccd39), hex_rgba(0xd6d743), theme.lime_edge, pushed, 0, theme.on_lime),
    }
    theme_derive_controls(&theme)
    return theme
}

@(require_results)
theme_make_light :: proc() -> UI_Theme {
    theme := theme_make_dark()
    theme.ground         = hex_rgba(0xe4e4e1)
    theme.isle           = hex_rgba(0xf1f1ef)
    theme.sheet          = hex_rgba(0xfbfbfa)
    theme.edge           = hex_rgba(0xd6d6d2)
    theme.edge2          = hex_rgba(0xcdcdc8)
    theme.hair           = hex_rgba(0xe2e2de)
    theme.lit            = hex_rgba(0x8e8e96)

    theme.ink            = hex_rgba(0x1b1b1e)
    theme.ink2           = hex_rgba(0x3f3f45)
    theme.dim            = hex_rgba(0x5d5d64)
    theme.faint          = hex_rgba(0x8a8a90)

    theme.lime_line      = hex_rgba(0x76770a)
    theme.focus          = hex_rgba(0x76770a)
    theme.amber          = hex_rgba(0x9a5500)
    theme.ok             = hex_rgba(0x0f7f88)
    theme.agent          = hex_rgba(0x5e46cc)
    theme.over           = hex_rgba(0xd23f17)
    theme.over_text      = hex_rgba(0xa62a09)
    theme.pool_teal      = hex_rgba(0x14938d)
    theme.pool_blue      = hex_rgba(0x2e64a6)
    theme.pool_plum      = hex_rgba(0x7d3b5d)
    theme.wire           = hex_rgba(0x9a9aa2)
    theme.dots           = hex_rgba(0xd6d6d1)

    theme.well           = hex_rgba(0xe6e6e2)
    theme.well2          = hex_rgba(0xececea)
    theme.well_edge      = hex_rgba(0xcfcfca)
    theme.well_shadow    = hex_rgba(0x000000, 32)

    theme.raised         = hex_rgba(0xffffff)
    theme.raised_edge    = hex_rgba(0xd2d2cd)
    theme.raised_rule    = hex_rgba(0xe2e2de)
    theme.raised_lit     = hex_rgba(0x8e8e96)
    theme.face1          = hex_rgba(0xffffff)
    theme.face2          = hex_rgba(0xf4f4f2)
    theme.sel1           = hex_rgba(0xe9e9e5)
    theme.sel2           = hex_rgba(0xe2e2de)
    theme.hi             = rgba8(255, 255, 255, 230)
    theme.hover          = hex_rgba(0xe6e6e2)
    theme.zebra          = hex_rgba(0x000000, 5)
    theme.track          = hex_rgba(0xe8e8e4)
    theme.bar            = hex_rgba(0xa0a0a8)

    theme.menu           = hex_rgba(0xffffff)
    theme.menu_edge      = hex_rgba(0xcfcfca)
    theme.menu_hover     = hex_rgba(0xefefec)
    theme.pop_shadow     = hex_rgba(0x000000, 40)

    theme.line_number    = hex_rgba(0x9a9aa0)
    theme.code_keyword   = hex_rgba(0x3d4fc4)
    theme.code_type      = hex_rgba(0x0b5cad)
    theme.code_string    = hex_rgba(0x7a5d00)
    theme.code_number    = hex_rgba(0x0f7480)
    theme.code_directive = hex_rgba(0x12704a)
    theme.text_gamma     = 1.0

    shadow, pushed := hex_rgba(0x000000, 32), hex_rgba(0x000000, 36)
    key_edge       := hex_rgba(0xc4c4bf)
    theme.controls[.Default] = #partial {
        .Rest   = theme_key(hex_rgba(0xffffff), hex_rgba(0xf7f7f5), hex_rgba(0xefefec), key_edge, theme.hi, shadow, theme.ink),
        .Hover  = theme_key(hex_rgba(0xffffff), hex_rgba(0xf0f0ec), hex_rgba(0xe6e6e2), theme.lit, theme.hi, shadow, theme.ink),
        .Active = theme_key(hex_rgba(0xe2e2de), hex_rgba(0xe9e9e5), hex_rgba(0xf1f1ef), key_edge, pushed, 0, theme.ink),
    }
    theme.controls[.Primary][.Rest].shadow  = hex_rgba(0x000000, 40)
    theme.controls[.Primary][.Hover].shadow = hex_rgba(0x000000, 40)
    theme.controls[.Primary][.Active].inset = pushed
    theme_derive_controls(&theme)
    return theme
}

// Builds a complete theme from a dozen colors. What the palette does not say (shadows, status and
// syntax colors, sizes) comes from the built-in theme of the same kind.
@(require_results)
theme_from_palette :: proc(palette: UI_Palette) -> UI_Theme {
    theme := theme_make_dark() if palette.kind == .Dark else theme_make_light()
    theme.ground      = palette.ground
    theme.isle        = palette.isle
    theme.sheet       = palette.sheet
    theme.edge        = palette.edge
    theme.edge2       = palette.edge
    theme.hair        = color_mix(palette.isle, palette.edge, 0.7)
    theme.lit         = color_mix(palette.edge, palette.ink, 0.35)

    theme.ink         = palette.ink
    theme.ink2        = palette.ink2
    theme.dim         = palette.dim
    theme.faint       = color_mix(palette.dim, palette.isle, 0.3)

    theme.lime        = palette.accent
    theme.lime_line   = palette.accent
    theme.lime_edge   = color_mix(palette.accent, palette.ground, 0.35)
    theme.on_lime     = palette.on_accent
    theme.focus       = palette.accent
    theme.over        = palette.danger
    theme.over_text   = color_mix(palette.danger, palette.ink, 0.35)

    theme.well        = palette.well
    theme.well2       = palette.well
    theme.well_edge   = palette.edge

    theme.raised      = palette.face
    theme.raised_edge = palette.edge
    theme.raised_rule = palette.edge
    theme.raised_lit  = theme.lit
    theme.face1       = palette.face
    theme.face2       = color_mix(palette.face, palette.isle, 0.5)
    theme.sel1        = palette.face
    theme.sel2        = palette.face
    theme.hover       = color_mix(palette.isle, palette.face, 0.6)
    theme.track       = palette.well
    theme.bar         = color_mix(palette.edge, palette.ink, 0.25)
    theme.menu        = palette.sheet
    theme.menu_edge   = palette.edge
    theme.menu_hover  = palette.face
    theme.line_number = theme.faint

    shadow  := theme.controls[.Default][.Rest].shadow
    pushed  := theme.controls[.Default][.Active].inset
    lifted  := color_mix(palette.face, palette.ink, 0.08)
    lime_up := color_mix(palette.accent, hex_rgba(0xffffff), 0.12)
    lime_dn := color_mix(palette.accent, hex_rgba(0x000000), 0.12)
    theme.controls[.Default] = #partial {
        .Rest   = theme_key(palette.face, theme.face2, palette.isle, palette.edge, theme.hi, shadow, palette.ink),
        .Hover  = theme_key(lifted, palette.face, theme.face2, theme.lit, theme.hi, shadow, palette.ink),
        .Active = theme_key(palette.well, palette.well, palette.well, palette.edge, pushed, 0, palette.ink),
    }
    theme.controls[.Primary] = #partial {
        .Rest   = theme_key(palette.accent, palette.accent, palette.accent, theme.lime_edge, 0, shadow, palette.on_accent),
        .Hover  = theme_key(lime_up, lime_up, lime_up, theme.lime_edge, 0, shadow, palette.on_accent),
        .Active = theme_key(lime_dn, lime_dn, lime_dn, theme.lime_edge, pushed, 0, palette.on_accent),
    }
    theme_derive_controls(&theme)
    return theme
}

@(require_results)
theme_is_dark :: proc(theme: ^UI_Theme) -> bool {
    WHITE :: Color_Rgba8_Packed(0xFFFF_FFFF)
    BLACK :: Color_Rgba8_Packed(0xFF00_0000)
    return color_more_readable(theme.ground, WHITE, BLACK) == WHITE
}

// Derives every corner from one number, so controls, wells, rows and panels stay in proportion.
theme_set_radius :: proc(theme: ^UI_Theme, radius_px: f32) {
    theme.radius_key_px   = radius_px
    theme.radius_well_px  = radius_px
    theme.radius_item_px  = max(radius_px - 1.0, 0)
    theme.radius_popup_px = radius_px + 1.0 if radius_px > 0 else 0
    theme.radius_panel_px = radius_px + 3.0 if radius_px > 0 else 0
}

// Radius of a fully round part (switch, badge, progress bar). Square themes have no round parts.
@(require_results)
theme_round_px :: proc(theme: ^UI_Theme, height_px: f32) -> f32 {
    return height_px * 0.5 if theme.radius_key_px > 0 else 0
}

// Turns any theme flat: one color per surface, no shadow, no inset line, tight corners.
theme_apply_flat :: proc(theme: ^UI_Theme) {
    for &states in theme.controls {
        for &surface in states {
            surface.fill     = surface.fill_mid
            surface.fill_end = surface.fill_mid
            surface.shadow   = 0
        }
    }
    theme.well2               = theme.well
    theme.key_shadow_blur_px  = 0
    theme.key_shadow_offset_y = 0
    theme.key_inset_px        = 0
    theme.well_inset_px       = 0
    theme_set_radius(theme, 2.0)
}

// Every enabled control of the built-in themes keeps readable text (WCAG AA: 4.5 to 1).
@(test)
test_theme_control_text_contrast :: proc(testing_ctx: ^testing.T) {
    themes := [2]UI_Theme{ theme_make_dark(), theme_make_light() }
    for &theme in themes {
        for states, role in theme.controls {
            for surface, state in states {
                if state == .Disabled do continue
                fills := [3]Color_Rgba8_Packed{ surface.fill, surface.fill_mid, surface.fill_end }
                for fill in fills {
                    behind := fill if color_alpha(fill) > 0 else (theme.menu if role == .Item else theme.isle)
                    ratio  := color_contrast(surface.text, behind)
                    testing.expectf(testing_ctx, ratio >= THEME_TEXT_CONTRAST_MIN, "%v / %v: text contrast is only %.2f", role, state, ratio)
                }
            }
        }
    }
}
