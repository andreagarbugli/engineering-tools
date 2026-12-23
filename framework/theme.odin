package framework

import "core:testing"
import "base"
import "ui"

// =================================================================================================
// Theme (tokens from odin-app-kit/spec/theme.json)
// =================================================================================================

Theme_Kind :: enum u8 {
    Dark,
    Light,
}

// Every button, tab and menu row takes its look from UI_Theme.controls.
UI_Control_Role :: enum u8 {
    Default,
    Primary,      // Accent
    Ghost,        // Nothing until hovered
    Danger,
    Danger_Quiet, // Nothing until hovered (window close)
    Tab,          // One of a set, in a well
    Item,         // In a popup list
}

UI_Control_State :: enum u8 {
    Rest,
    Hover,
    Active,
    Selected,
    Disabled,
}

// Alpha 0 = not drawn.
UI_Surface :: struct {
    fill:     base.Color, // Top
    fill_mid: base.Color, // At THEME_KEY_GRAD_STOP
    fill_end: base.Color, // Bottom
    border:   base.Color,
    inset:    base.Color, // Line under the top edge
    shadow:   base.Color,
    text:     base.Color,
}

THEME_KEY_GRAD_STOP :: f32(0.55)
THEME_TEXT_CONTRAST_MIN :: f32(4.5) // WCAG AA

UI_Text_Role :: enum u8 {
    Caption,
    Small,
    Control,
    Body,
    Title,
}

UI_Theme :: struct {
    // Surfaces
    ground:               base.Color,
    isle:                 base.Color,
    sheet:                base.Color,
    edge:                 base.Color,
    edge2:                base.Color,
    hair:                 base.Color,
    lit:                  base.Color,

    // Text
    ink:                  base.Color,
    ink2:                 base.Color,
    dim:                  base.Color,
    faint:                base.Color,

    // Accents
    lime:                 base.Color,
    lime_line:            base.Color,
    lime_edge:            base.Color,
    on_lime:              base.Color,
    focus:                base.Color,
    amber:                base.Color,
    ok:                   base.Color,
    agent:                base.Color,
    over:                 base.Color,
    over_text:            base.Color,
    pool_teal:            base.Color, // --tb
    pool_blue:            base.Color, // --ti
    pool_plum:            base.Color, // --tf
    wire:                 base.Color,
    dots:                 base.Color,

    // Wells
    well:                 base.Color,
    well2:                base.Color,
    well_edge:            base.Color,
    well_shadow:          base.Color,

    // Raised & selected
    raised:               base.Color,
    raised_edge:          base.Color,
    raised_rule:          base.Color,
    raised_lit:           base.Color,
    face1:                base.Color,
    face2:                base.Color,
    sel1:                 base.Color,
    sel2:                 base.Color,
    hi:                   base.Color,
    hover:                base.Color, // Row under the mouse
    zebra:                base.Color, // Every other table row
    track:                base.Color, // Scrollbar
    bar:                  base.Color, // Scrollbar thumb

    // Menus
    menu:                 base.Color,
    menu_edge:            base.Color,
    menu_hover:           base.Color,
    pop_shadow:           base.Color,

    // Code
    line_number:          base.Color,
    code_keyword:         base.Color,
    code_type:            base.Color,
    code_string:          base.Color,
    code_number:          base.Color,
    code_directive:       base.Color,

    controls:             [UI_Control_Role][UI_Control_State]UI_Surface,

    // Logical px
    text_lp:              [UI_Text_Role]f32,
    control_h_lp:         [Kit_Size]f32,
    gap_lp:               f32,
    radius_panel_lp:      f32,
    radius_popup_lp:      f32,
    radius_key_lp:        f32,
    radius_well_lp:       f32,
    radius_item_lp:       f32, // Rows and small inner boxes

    // 0 = flat
    key_shadow_blur_lp:   f32,
    key_shadow_offset_y:  f32,
    key_inset_lp:         f32,
    well_inset_lp:        f32,
    text_gamma:           f32,
    metrics:              ui.Metrics,
}

// See theme_from_palette.
UI_Palette :: struct {
    kind:      Theme_Kind, // Base for shadows, highlights and status colors
    ground:    base.Color,
    isle:      base.Color,
    sheet:     base.Color,
    well:      base.Color,
    face:      base.Color,
    edge:      base.Color,
    ink:       base.Color,
    ink2:      base.Color,
    dim:       base.Color,
    accent:    base.Color,
    on_accent: base.Color,
    danger:    base.Color,
}

@(private = "file")
theme_key :: proc(top, mid, bottom, border, inset, shadow, text: base.Color) -> UI_Surface {
    return UI_Surface{ fill = top, fill_mid = mid, fill_end = bottom, border = border, inset = inset, shadow = shadow, text = text }
}

// Only as far as needed to read on `fill`, so it keeps its hue.
@(private = "file", require_results)
theme_readable_text :: proc(theme: ^UI_Theme, text, fill: base.Color) -> base.Color {
    STEP_COUNT :: 10
    for step in 0 ..< STEP_COUNT {
        candidate := base.color_mix(text, theme.ink, f32(step) / STEP_COUNT)
        if base.color_contrast(candidate, fill) >= THEME_TEXT_CONTRAST_MIN do return candidate
    }
    return theme.ink
}

// What follows from the tokens in every theme, and every .Disabled state.
@(private)
theme_derive_controls :: proc(theme: ^UI_Theme) {
    plain :: proc(fill, border, text: base.Color) -> UI_Surface {
        return UI_Surface{ fill = fill, fill_mid = fill, fill_end = fill, border = border, text = text }
    }
    shadow := theme.controls[.Default][.Rest].shadow
    pushed := theme.controls[.Default][.Active].inset
    lit    := base.color_mix(theme.over, theme.ink, 0.12)

    theme.controls[.Default][.Selected] = plain(theme.sel1, theme.lime_line, theme.ink)
    theme.controls[.Primary][.Selected] = theme.controls[.Primary][.Active]

    theme.controls[.Ghost] = {
        .Rest     = plain(0, 0, theme.ink2),
        .Hover    = plain(theme.sel1, theme.edge2, theme.ink),
        .Active   = plain(theme.controls[.Default][.Active].fill, theme.edge2, theme.ink),
        .Selected = plain(theme.face2, theme.edge2, theme_readable_text(theme, theme.lime_line, theme.face2)),
        .Disabled = plain(0, 0, theme.faint),
    }

    // White is unreadable on the dark theme's orange: take what contrasts more.
    on_over := base.color_more_readable(theme.over, base.hex_rgba(0xffffff), base.hex_rgba(0x140603))
    theme.controls[.Danger] = {
        .Rest     = theme_key(theme.over, theme.over, theme.over, theme.over, theme.hi, shadow, on_over),
        .Hover    = theme_key(lit, lit, lit, theme.lit, theme.hi, shadow, base.color_more_readable(lit, base.hex_rgba(0xffffff), base.hex_rgba(0x140603))),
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

    face_mid := base.color_mix(theme.face1, theme.face2, THEME_KEY_GRAD_STOP)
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

    // Disabled loses its accent: faded text on a bright fill is unreadable.
    off := plain(theme.isle, theme.edge2, theme.faint)
    theme.controls[.Default][.Disabled] = off
    theme.controls[.Primary][.Disabled] = off
    theme.controls[.Danger][.Disabled]  = off
}

@(require_results)
theme_make_dark :: proc() -> UI_Theme {
    theme := UI_Theme{
        ground              = base.hex_rgba(0x0e0e10),
        isle                = base.hex_rgba(0x141416),
        sheet               = base.hex_rgba(0x19191c),
        edge                = base.hex_rgba(0x222226),
        edge2               = base.hex_rgba(0x2a2a2f),
        hair                = base.hex_rgba(0x26262a),
        lit                 = base.hex_rgba(0x4a4a52),

        ink                 = base.hex_rgba(0xe8e8ea),
        ink2                = base.hex_rgba(0xb4b4b9),
        dim                 = base.hex_rgba(0x9d9da3),
        faint               = base.hex_rgba(0x6e6e76),

        lime                = base.hex_rgba(0xddde4b),
        lime_line           = base.hex_rgba(0xddde4b),
        lime_edge           = base.hex_rgba(0x7f8014),
        on_lime             = base.hex_rgba(0x1a1a06),
        focus               = base.hex_rgba(0xddde4b),
        amber               = base.hex_rgba(0xffb454),
        ok                  = base.hex_rgba(0x47c5cd),
        agent               = base.hex_rgba(0xc9bcff),
        over                = base.hex_rgba(0xf95c32),
        over_text           = base.hex_rgba(0xff9975),
        pool_teal           = base.hex_rgba(0x38a391),
        pool_blue           = base.hex_rgba(0x2a75ba),
        pool_plum           = base.hex_rgba(0x9a587f),
        wire                = base.hex_rgba(0x5a5a62),
        dots                = base.hex_rgba(0x2a2a2f),

        well                = base.hex_rgba(0x0c0c0e),
        well2               = base.hex_rgba(0x121215),
        well_edge           = base.hex_rgba(0x1d1d21),
        well_shadow         = base.hex_rgba(0x000000, 180),

        raised              = base.hex_rgba(0x1e1e22),
        raised_edge         = base.hex_rgba(0x303036),
        raised_rule         = base.hex_rgba(0x2a2a30),
        raised_lit          = base.hex_rgba(0x5a5a62),
        face1               = base.hex_rgba(0x2c2c31),
        face2               = base.hex_rgba(0x232327),
        sel1                = base.hex_rgba(0x26262b),
        sel2                = base.hex_rgba(0x212125),
        hi                  = base.rgba8(255, 255, 255, 18),
        hover               = base.hex_rgba(0x222227),
        zebra               = base.hex_rgba(0xffffff, 5),
        track               = base.hex_rgba(0x141417),
        bar                 = base.hex_rgba(0x4a4a55),

        menu                = base.hex_rgba(0x1f1f23),
        menu_edge           = base.hex_rgba(0x34343a),
        menu_hover          = base.hex_rgba(0x2a2a30),
        pop_shadow          = base.hex_rgba(0x000000, 140),

        line_number         = base.hex_rgba(0x5c5c63),
        code_keyword        = base.hex_rgba(0xa7b4ff),
        code_type           = base.hex_rgba(0x73c2fb),
        code_string         = base.hex_rgba(0xd7c98f),
        code_number         = base.hex_rgba(0x8fd8de),
        code_directive      = base.hex_rgba(0x64d2a3),

        text_lp             = { .Caption = 10.5, .Small = 11.5, .Control = 12.0, .Body = 12.5, .Title = 13.0 },
        control_h_lp        = { .Sm = 20.0, .Md = 24.0, .Lg = 30.0 },
        gap_lp              = 6.0,
        radius_panel_lp     = 8.0,
        radius_popup_lp     = 6.0,
        radius_key_lp       = 5.0,
        radius_well_lp      = 5.0,
        radius_item_lp      = 4.0,
        key_shadow_blur_lp  = 2.0,
        key_shadow_offset_y = 1.0,
        key_inset_lp        = 1.0,
        well_inset_lp       = 2.0,
        text_gamma          = 0.78,
    }

    shadow, pushed := base.hex_rgba(0x000000, 220), base.hex_rgba(0x000000, 140)
    key_edge       := base.hex_rgba(0x111114)
    lime_hi        := base.rgba8(255, 255, 255, 45)
    theme.controls[.Default] = #partial {
        .Rest   = theme_key(base.hex_rgba(0x36363b), base.hex_rgba(0x27272b), base.hex_rgba(0x212125), key_edge, theme.hi, shadow, theme.ink),
        .Hover  = theme_key(base.hex_rgba(0x414148), base.hex_rgba(0x2f2f35), base.hex_rgba(0x27272c), theme.lit, theme.hi, shadow, theme.ink),
        .Active = theme_key(base.hex_rgba(0x1e1e22), base.hex_rgba(0x242428), base.hex_rgba(0x2a2a30), key_edge, pushed, 0, theme.ink),
    }
    theme.controls[.Primary] = #partial {
        .Rest   = theme_key(base.hex_rgba(0xe7e85c), base.hex_rgba(0xd6d743), base.hex_rgba(0xc9ca36), theme.lime_edge, lime_hi, shadow, theme.on_lime),
        .Hover  = theme_key(base.hex_rgba(0xefef6f), base.hex_rgba(0xe0e14f), base.hex_rgba(0xd2d340), theme.lime_edge, lime_hi, shadow, theme.on_lime),
        .Active = theme_key(base.hex_rgba(0xc2c330), base.hex_rgba(0xcccd39), base.hex_rgba(0xd6d743), theme.lime_edge, pushed, 0, theme.on_lime),
    }
    theme_derive_controls(&theme)
    return theme
}

@(require_results)
theme_make_light :: proc() -> UI_Theme {
    theme := theme_make_dark()
    theme.ground         = base.hex_rgba(0xe4e4e1)
    theme.isle           = base.hex_rgba(0xf1f1ef)
    theme.sheet          = base.hex_rgba(0xfbfbfa)
    theme.edge           = base.hex_rgba(0xd6d6d2)
    theme.edge2          = base.hex_rgba(0xcdcdc8)
    theme.hair           = base.hex_rgba(0xe2e2de)
    theme.lit            = base.hex_rgba(0x8e8e96)

    theme.ink            = base.hex_rgba(0x1b1b1e)
    theme.ink2           = base.hex_rgba(0x3f3f45)
    theme.dim            = base.hex_rgba(0x5d5d64)
    theme.faint          = base.hex_rgba(0x8a8a90)

    theme.lime_line      = base.hex_rgba(0x76770a)
    theme.focus          = base.hex_rgba(0x76770a)
    theme.amber          = base.hex_rgba(0x9a5500)
    theme.ok             = base.hex_rgba(0x0f7f88)
    theme.agent          = base.hex_rgba(0x5e46cc)
    theme.over           = base.hex_rgba(0xd23f17)
    theme.over_text      = base.hex_rgba(0xa62a09)
    theme.pool_teal      = base.hex_rgba(0x14938d)
    theme.pool_blue      = base.hex_rgba(0x2e64a6)
    theme.pool_plum      = base.hex_rgba(0x7d3b5d)
    theme.wire           = base.hex_rgba(0x9a9aa2)
    theme.dots           = base.hex_rgba(0xd6d6d1)

    theme.well           = base.hex_rgba(0xe6e6e2)
    theme.well2          = base.hex_rgba(0xececea)
    theme.well_edge      = base.hex_rgba(0xcfcfca)
    theme.well_shadow    = base.hex_rgba(0x000000, 32)

    theme.raised         = base.hex_rgba(0xffffff)
    theme.raised_edge    = base.hex_rgba(0xd2d2cd)
    theme.raised_rule    = base.hex_rgba(0xe2e2de)
    theme.raised_lit     = base.hex_rgba(0x8e8e96)
    theme.face1          = base.hex_rgba(0xffffff)
    theme.face2          = base.hex_rgba(0xf4f4f2)
    theme.sel1           = base.hex_rgba(0xe9e9e5)
    theme.sel2           = base.hex_rgba(0xe2e2de)
    theme.hi             = base.rgba8(255, 255, 255, 230)
    theme.hover          = base.hex_rgba(0xe6e6e2)
    theme.zebra          = base.hex_rgba(0x000000, 5)
    theme.track          = base.hex_rgba(0xe8e8e4)
    theme.bar            = base.hex_rgba(0xa0a0a8)

    theme.menu           = base.hex_rgba(0xffffff)
    theme.menu_edge      = base.hex_rgba(0xcfcfca)
    theme.menu_hover     = base.hex_rgba(0xefefec)
    theme.pop_shadow     = base.hex_rgba(0x000000, 40)

    theme.line_number    = base.hex_rgba(0x9a9aa0)
    theme.code_keyword   = base.hex_rgba(0x3d4fc4)
    theme.code_type      = base.hex_rgba(0x0b5cad)
    theme.code_string    = base.hex_rgba(0x7a5d00)
    theme.code_number    = base.hex_rgba(0x0f7480)
    theme.code_directive = base.hex_rgba(0x12704a)
    theme.text_gamma     = 1.0

    shadow, pushed := base.hex_rgba(0x000000, 32), base.hex_rgba(0x000000, 36)
    key_edge       := base.hex_rgba(0xc4c4bf)
    theme.controls[.Default] = #partial {
        .Rest   = theme_key(base.hex_rgba(0xffffff), base.hex_rgba(0xf7f7f5), base.hex_rgba(0xefefec), key_edge, theme.hi, shadow, theme.ink),
        .Hover  = theme_key(base.hex_rgba(0xffffff), base.hex_rgba(0xf0f0ec), base.hex_rgba(0xe6e6e2), theme.lit, theme.hi, shadow, theme.ink),
        .Active = theme_key(base.hex_rgba(0xe2e2de), base.hex_rgba(0xe9e9e5), base.hex_rgba(0xf1f1ef), key_edge, pushed, 0, theme.ink),
    }
    theme.controls[.Primary][.Rest].shadow  = base.hex_rgba(0x000000, 40)
    theme.controls[.Primary][.Hover].shadow = base.hex_rgba(0x000000, 40)
    theme.controls[.Primary][.Active].inset = pushed
    theme_derive_controls(&theme)
    return theme
}

// A dozen colors; the rest comes from the built-in theme of the same kind.
@(require_results)
theme_from_palette :: proc(palette: UI_Palette) -> UI_Theme {
    theme := theme_make_dark() if palette.kind == .Dark else theme_make_light()
    theme.ground      = palette.ground
    theme.isle        = palette.isle
    theme.sheet       = palette.sheet
    theme.edge        = palette.edge
    theme.edge2       = palette.edge
    theme.hair        = base.color_mix(palette.isle, palette.edge, 0.7)
    theme.lit         = base.color_mix(palette.edge, palette.ink, 0.35)

    theme.ink         = palette.ink
    theme.ink2        = palette.ink2
    theme.dim         = palette.dim
    theme.faint       = base.color_mix(palette.dim, palette.isle, 0.3)

    theme.lime        = palette.accent
    theme.lime_line   = palette.accent
    theme.lime_edge   = base.color_mix(palette.accent, palette.ground, 0.35)
    theme.on_lime     = palette.on_accent
    theme.focus       = palette.accent
    theme.over        = palette.danger
    theme.over_text   = base.color_mix(palette.danger, palette.ink, 0.35)

    theme.well        = palette.well
    theme.well2       = palette.well
    theme.well_edge   = palette.edge

    theme.raised      = palette.face
    theme.raised_edge = palette.edge
    theme.raised_rule = palette.edge
    theme.raised_lit  = theme.lit
    theme.face1       = palette.face
    theme.face2       = base.color_mix(palette.face, palette.isle, 0.5)
    theme.sel1        = palette.face
    theme.sel2        = palette.face
    theme.hover       = base.color_mix(palette.isle, palette.face, 0.6)
    theme.track       = palette.well
    theme.bar         = base.color_mix(palette.edge, palette.ink, 0.25)
    theme.menu        = palette.sheet
    theme.menu_edge   = palette.edge
    theme.menu_hover  = palette.face
    theme.line_number = theme.faint

    shadow  := theme.controls[.Default][.Rest].shadow
    pushed  := theme.controls[.Default][.Active].inset
    lifted  := base.color_mix(palette.face, palette.ink, 0.08)
    lime_up := base.color_mix(palette.accent, base.hex_rgba(0xffffff), 0.12)
    lime_dn := base.color_mix(palette.accent, base.hex_rgba(0x000000), 0.12)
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
    WHITE :: base.Color(0xFFFF_FFFF)
    BLACK :: base.Color(0xFF00_0000)
    return base.color_more_readable(theme.ground, WHITE, BLACK) == WHITE
}

// One number for all corners keeps them in proportion.
theme_set_radius :: proc(theme: ^UI_Theme, radius_lp: f32) {
    theme.radius_key_lp   = radius_lp
    theme.radius_well_lp  = radius_lp
    theme.radius_item_lp  = max(radius_lp - 1.0, 0)
    theme.radius_popup_lp = radius_lp + 1.0 if radius_lp > 0 else 0
    theme.radius_panel_lp = radius_lp + 3.0 if radius_lp > 0 else 0
}

// Fully round (switch, badge), unless the theme is square.
@(require_results)
theme_round_lp :: proc(theme: ^UI_Theme, height_lp: f32) -> f32 {
    return height_lp * 0.5 if theme.radius_key_lp > 0 else 0
}

// No gradient, shadow or inset line, tight corners.
theme_apply_flat :: proc(theme: ^UI_Theme) {
    for &states in theme.controls {
        for &surface in states {
            surface.fill     = surface.fill_mid
            surface.fill_end = surface.fill_mid
            surface.shadow   = 0
        }
    }
    theme.well2               = theme.well
    theme.key_shadow_blur_lp  = 0
    theme.key_shadow_offset_y = 0
    theme.key_inset_lp        = 0
    theme.well_inset_lp       = 0
    theme_set_radius(theme, 2.0)
}

// WCAG AA for every enabled control.
@(test)
test_theme_control_text_contrast :: proc(testing_ctx: ^testing.T) {
    themes := [2]UI_Theme{ theme_make_dark(), theme_make_light() }
    for &theme in themes {
        for states, role in theme.controls {
            for surface, state in states {
                if state == .Disabled do continue
                fills := [3]base.Color{ surface.fill, surface.fill_mid, surface.fill_end }
                for fill in fills {
                    behind := fill if base.color_alpha(fill) > 0 else (theme.menu if role == .Item else theme.isle)
                    ratio  := base.color_contrast(surface.text, behind)
                    testing.expectf(testing_ctx, ratio >= THEME_TEXT_CONTRAST_MIN, "%v / %v: text contrast is only %.2f", role, state, ratio)
                }
            }
        }
    }
}
