package main

import "core:fmt"

// =================================================================================================
// Primitive Types & Frame Buffer
// =================================================================================================

PRIM_COUNT_INTERACTIVE_MAX :: 16_384
PRIM_COUNT_BENCH_MAX       :: 131_072

PRIM_KIND_RECT    :: 0
PRIM_KIND_CAPSULE :: 1
PRIM_KIND_GLYPH   :: 2

PRIM_FLAG_HATCH :: 1 << 8

Color_Rgba8_Packed :: distinct u32

Primitive_Instance :: struct {
    pos_px:           [2]f32,
    size_px:          [2]f32,
    radii_px:         [4]f32,             // (TL, TR, BR, BL) 16-byte aligned
    borders_px:       [4]f32,             // (Top, Right, Bottom, Left) 16-byte aligned
    clip_px:          [4]f32,             // (min_x, min_y, max_x, max_y; 0 = unclipped)
    uv_rect:          [4]f32,
    shadow_offset_px: [2]f32,             // 8-byte aligned
    shadow_blur_px:   f32,
    grad_stop:        f32,                // (0 = solid, >= 1 -> 2-stop, 0<t<1 -> 3-stop)
    fill_color:       Color_Rgba8_Packed,
    fill_color_mid:   Color_Rgba8_Packed,
    fill_color_end:   Color_Rgba8_Packed,
    border_color:     Color_Rgba8_Packed,
    shadow_color:     Color_Rgba8_Packed,
    inset_color:      Color_Rgba8_Packed,
    inset_px:         f32,
    kind_flags:       u32,
}
#assert(size_of(Primitive_Instance) == 128)
#assert(size_of(Primitive_Instance) % 16 == 0)

frame_primitives:       []Primitive_Instance
frame_primitives_count: u32

// =================================================================================================
// Color & Geometry Helpers
// =================================================================================================

rgba8 :: proc(r, g, b, a: u8) -> Color_Rgba8_Packed {
    color_packed := cast(Color_Rgba8_Packed)(u32(r) | (u32(g) << 8) | (u32(b) << 16) | (u32(a) << 24))
    return color_packed
}

hex_rgba :: proc(rgb: u32, a: u8 = 255) -> Color_Rgba8_Packed {
    r := cast(u8)((rgb >> 16) & 0xFF)
    g := cast(u8)((rgb >> 8) & 0xFF)
    b := cast(u8)(rgb & 0xFF)
    color := rgba8(r, g, b, a)
    return color
}

radii_all   :: proc(r: f32) -> [4]f32 { return { r, r, r, r } }
borders_all :: proc(b: f32) -> [4]f32 { return { b, b, b, b } }

push_primitive :: proc(p: Primitive_Instance) {
    assert(int(frame_primitives_count) < len(frame_primitives))
    frame_primitives[frame_primitives_count] = p
    frame_primitives_count += 1
}

// =================================================================================================
// Test & Bench Scenes
// =================================================================================================

build_demo_scene :: proc(app: ^App_State, scale: f32) {
    frame_primitives_count = 0

    dark := app.ui.is_dark_theme
    if dark {
        clear_color    = { 0x0e / 255.0, 0x0e / 255.0, 0x10 / 255.0, 1.0 } // --ground (dark)
        rhi_text_gamma = 0.78
    } else {
        clear_color    = { 0xe4 / 255.0, 0xe4 / 255.0, 0xe1 / 255.0, 1.0 } // --ground (light)
        rhi_text_gamma = 1.0
    }

    card_fill   := hex_rgba(dark ? 0x19191c : 0xfbfbfa) // --sheet
    card_edge   := hex_rgba(dark ? 0x2a2a2f : 0xcdcdc8) // --edge2
    ink_col     := hex_rgba(dark ? 0xe8e8ea : 0x1b1b1e) // --ink
    ink2_col    := hex_rgba(dark ? 0xb4b4b9 : 0x3f3f45) // --ink2
    accent_col  := hex_rgba(dark ? 0xddde4b : 0x76770a) // --lime-line
    shadow_col  := hex_rgba(0x000000, dark ? 140 : 40)

    // 1. Rounded sheet island card
    push_primitive(Primitive_Instance{
        pos_px           = { 40 * scale, 40 * scale },
        size_px          = { 340 * scale, 168 * scale },
        radii_px         = radii_all(8 * scale),
        borders_px       = borders_all(1),
        shadow_offset_px = { 0, 8 * scale },
        shadow_blur_px   = 18 * scale,
        fill_color       = card_fill,
        border_color     = card_edge,
        shadow_color     = shadow_col,
    })

    draw_text({ 56 * scale, 56 * scale },  13.0 * scale, ink_col,    "IBM Plex Sans 13px - Interactive UI")
    draw_text({ 56 * scale, 80 * scale },  12.0 * scale, ink2_col,   "Tab / Shift+Tab moves focus; Space or Enter clicks")
    draw_text({ 56 * scale, 102 * scale }, 11.5 * scale, accent_col, fmt.tprintf("Clicks: %d   Theme: %s", app.click_count, dark ? "Dark" : "Light"))

    // 2. Interactive buttons (hover, press, drag-off cancel, keyboard focus)
    btn_y := 134 * scale
    btn_x := 56 * scale

    count_sig, count_rect := ui_button(&app.ui, "Count +1##count", { btn_x, btn_y })
    if count_sig.clicked {
        app.click_count    += 1
        app.os.needs_redraw = true
    }

    btn_x += count_rect.width_px + 8 * scale
    theme_label := "Light Mode###theme" if dark else "Dark Mode###theme"
    theme_sig, theme_rect := ui_button(&app.ui, theme_label, { btn_x, btn_y })
    if theme_sig.clicked {
        app.ui.is_dark_theme = !app.ui.is_dark_theme
        app.os.needs_redraw  = true
    }

    btn_x += theme_rect.width_px + 8 * scale
    reset_sig, _ := ui_button(&app.ui, "Reset##reset", { btn_x, btn_y }, style = .Primary)
    if reset_sig.clicked {
        app.click_count     = 0
        app.os.needs_redraw = true
    }

    draw_text({ 56 * scale, 228 * scale }, 24.0 * scale, ink_col, "Heading 24px - AV Wa To")
}
