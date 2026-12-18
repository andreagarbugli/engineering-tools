package framework

// =================================================================================================
// UI Theme Tokens (from odin-app-kit/spec/theme.json) + Scalar Surface Knobs
// =================================================================================================

Theme_Kind :: enum u8 {
    Dark,
    Light,
}

UI_Theme :: struct {
    // Ground & surfaces
    ground:               Color_Rgba8_Packed,
    ground_f32:           [4]f32,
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
    on_lime:              Color_Rgba8_Packed,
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

    // Raised & tactile keys
    raised:               Color_Rgba8_Packed,
    raised_edge:          Color_Rgba8_Packed,
    raised_rule:          Color_Rgba8_Packed,
    raised_lit:           Color_Rgba8_Packed,
    face1:                Color_Rgba8_Packed,
    face2:                Color_Rgba8_Packed,
    sel1:                 Color_Rgba8_Packed,
    sel2:                 Color_Rgba8_Packed,
    hi:                   Color_Rgba8_Packed,

    key1:                 Color_Rgba8_Packed,
    key2:                 Color_Rgba8_Packed,
    key3:                 Color_Rgba8_Packed,
    key_edge:             Color_Rgba8_Packed,
    key_shadow:           Color_Rgba8_Packed,
    key_hover1:           Color_Rgba8_Packed,
    key_hover2:           Color_Rgba8_Packed,
    key_hover3:           Color_Rgba8_Packed,
    key_active1:          Color_Rgba8_Packed,
    key_active2:          Color_Rgba8_Packed,
    key_active3:          Color_Rgba8_Packed,
    key_active_inset:     Color_Rgba8_Packed,

    key_primary1:         Color_Rgba8_Packed,
    key_primary2:         Color_Rgba8_Packed,
    key_primary3:         Color_Rgba8_Packed,
    key_primary_edge:     Color_Rgba8_Packed,
    key_primary_hover1:   Color_Rgba8_Packed,
    key_primary_hover2:   Color_Rgba8_Packed,
    key_primary_hover3:   Color_Rgba8_Packed,
    key_primary_active1:  Color_Rgba8_Packed,
    key_primary_active2:  Color_Rgba8_Packed,
    key_primary_active3:  Color_Rgba8_Packed,
    key_primary_hi:       Color_Rgba8_Packed,
    key_primary_shadow:   Color_Rgba8_Packed,

    // Menus & popovers
    hover:                Color_Rgba8_Packed,
    menu:                 Color_Rgba8_Packed,
    menu_edge:            Color_Rgba8_Packed,
    menu_hover:           Color_Rgba8_Packed,
    pop_shadow:           Color_Rgba8_Packed,

    // Scalar style knobs (allows flat vs tactile look without changing shaders or widgets)
    gap_px:               f32,
    radius_panel_px:      f32,
    radius_key_px:        f32,
    radius_well_px:       f32,
    key_shadow_blur_px:   f32,
    key_shadow_offset_y:  f32,
    key_inset_px:         f32,
    well_inset_px:        f32,
    text_gamma:           f32,
}

@(require_results)
theme_make_dark :: proc() -> UI_Theme {
    return UI_Theme{
        ground              = hex_rgba(0x0e0e10),
        ground_f32          = { 0x0e / 255.0, 0x0e / 255.0, 0x10 / 255.0, 1.0 },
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
        on_lime             = hex_rgba(0x1a1a06),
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

        key1                = hex_rgba(0x36363b),
        key2                = hex_rgba(0x27272b),
        key3                = hex_rgba(0x212125),
        key_edge            = hex_rgba(0x111114),
        key_shadow          = hex_rgba(0x000000, 220),
        key_hover1          = hex_rgba(0x414148),
        key_hover2          = hex_rgba(0x2f2f35),
        key_hover3          = hex_rgba(0x27272c),
        key_active1         = hex_rgba(0x1e1e22),
        key_active2         = hex_rgba(0x242428),
        key_active3         = hex_rgba(0x2a2a30),
        key_active_inset    = hex_rgba(0x000000, 140),

        key_primary1        = hex_rgba(0xe7e85c),
        key_primary2        = hex_rgba(0xd6d743),
        key_primary3        = hex_rgba(0xc9ca36),
        key_primary_edge    = hex_rgba(0x7f8014),
        key_primary_hover1  = hex_rgba(0xefef6f),
        key_primary_hover2  = hex_rgba(0xe0e14f),
        key_primary_hover3  = hex_rgba(0xd2d340),
        key_primary_active1 = hex_rgba(0xc2c330),
        key_primary_active2 = hex_rgba(0xcccd39),
        key_primary_active3 = hex_rgba(0xd6d743),
        key_primary_hi      = rgba8(255, 255, 255, 45),
        key_primary_shadow  = hex_rgba(0x000000, 220),

        hover               = hex_rgba(0x222227),
        menu                = hex_rgba(0x1f1f23),
        menu_edge           = hex_rgba(0x34343a),
        menu_hover          = hex_rgba(0x2a2a30),
        pop_shadow          = hex_rgba(0x000000, 140),

        gap_px              = 6.0,
        radius_panel_px     = 8.0,
        radius_key_px       = 5.0,
        radius_well_px      = 5.0,
        key_shadow_blur_px  = 2.0,
        key_shadow_offset_y = 1.0,
        key_inset_px        = 1.0,
        well_inset_px       = 2.0,
        text_gamma          = 0.78,
    }
}

@(require_results)
theme_make_light :: proc() -> UI_Theme {
    t := theme_make_dark()
    t.ground             = hex_rgba(0xe4e4e1)
    t.ground_f32         = { 0xe4 / 255.0, 0xe4 / 255.0, 0xe1 / 255.0, 1.0 }
    t.isle               = hex_rgba(0xf1f1ef)
    t.sheet              = hex_rgba(0xfbfbfa)
    t.edge               = hex_rgba(0xd6d6d2)
    t.edge2              = hex_rgba(0xcdcdc8)
    t.hair               = hex_rgba(0xe2e2de)
    t.lit                = hex_rgba(0x8e8e96)

    t.ink                = hex_rgba(0x1b1b1e)
    t.ink2               = hex_rgba(0x3f3f45)
    t.dim                = hex_rgba(0x5d5d64)
    t.faint              = hex_rgba(0x8a8a90)

    t.lime_line          = hex_rgba(0x76770a)
    t.amber              = hex_rgba(0x9a5500)
    t.ok                 = hex_rgba(0x0f7f88)
    t.agent              = hex_rgba(0x5e46cc)
    t.over               = hex_rgba(0xd23f17)
    t.over_text          = hex_rgba(0xa62a09)
    t.pool_teal          = hex_rgba(0x14938d)
    t.pool_blue          = hex_rgba(0x2e64a6)
    t.pool_plum          = hex_rgba(0x7d3b5d)
    t.wire               = hex_rgba(0x9a9aa2)
    t.dots               = hex_rgba(0xd6d6d1)

    t.well               = hex_rgba(0xe6e6e2)
    t.well2              = hex_rgba(0xececea)
    t.well_edge          = hex_rgba(0xcfcfca)
    t.well_shadow        = hex_rgba(0x000000, 32)

    t.raised             = hex_rgba(0xffffff)
    t.raised_edge        = hex_rgba(0xd2d2cd)
    t.raised_rule        = hex_rgba(0xe2e2de)
    t.raised_lit         = hex_rgba(0x8e8e96)
    t.face1              = hex_rgba(0xffffff)
    t.face2              = hex_rgba(0xf4f4f2)
    t.sel1               = hex_rgba(0xe9e9e5)
    t.sel2               = hex_rgba(0xe2e2de)
    t.hi                 = rgba8(255, 255, 255, 230)

    t.key1               = hex_rgba(0xffffff)
    t.key2               = hex_rgba(0xf7f7f5)
    t.key3               = hex_rgba(0xefefec)
    t.key_edge           = hex_rgba(0xc4c4bf)
    t.key_shadow         = hex_rgba(0x000000, 32)
    t.key_hover1         = hex_rgba(0xffffff)
    t.key_hover2         = hex_rgba(0xf0f0ec)
    t.key_hover3         = hex_rgba(0xe6e6e2)
    t.key_active1        = hex_rgba(0xe2e2de)
    t.key_active2        = hex_rgba(0xe9e9e5)
    t.key_active3        = hex_rgba(0xf1f1ef)
    t.key_active_inset   = hex_rgba(0x000000, 36)
    t.key_primary_shadow = hex_rgba(0x000000, 40)

    t.hover              = hex_rgba(0xe6e6e2)
    t.menu               = hex_rgba(0xffffff)
    t.menu_edge          = hex_rgba(0xcfcfca)
    t.menu_hover         = hex_rgba(0xefefec)
    t.pop_shadow         = hex_rgba(0x000000, 40)
    t.text_gamma         = 1.0
    return t
}

// Demonstrates flat vs tactile look purely through scalar theme knobs (zero widget/shader changes).
theme_apply_flat :: proc(t: ^UI_Theme) {
    t.key1                = t.key2
    t.key3                = t.key2
    t.key_hover1          = t.key_hover2
    t.key_hover3          = t.key_hover2
    t.key_active1         = t.key_active2
    t.key_active3         = t.key_active2
    t.key_primary1        = t.key_primary2
    t.key_primary3        = t.key_primary2
    t.key_shadow_blur_px  = 0
    t.key_shadow_offset_y = 0
    t.key_inset_px        = 0
    t.well_inset_px       = 0
    t.radius_key_px       = 2.0
    t.radius_panel_px     = 4.0
}
