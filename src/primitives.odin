package main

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

build_demo_scene :: proc(scale: f32) {
    frame_primitives_count = 0

    // 1. Rounded island card with 1 px border and soft drop shadow
    push_primitive(Primitive_Instance{
        pos_px           = { 40 * scale, 40 * scale },
        size_px          = { 260 * scale, 150 * scale },
        radii_px         = radii_all(8 * scale),
        borders_px       = borders_all(1),
        shadow_offset_px = { 0, 2 * scale },
        shadow_blur_px   = 1 * scale,
        fill_color       = hex_rgba(0x1f1f23),      // --menu
        border_color     = hex_rgba(0x34343a),      // --menu-edge
        shadow_color     = hex_rgba(0x000000, 140), // --pop-sh
    })

    // Sample IBM Plex Sans text on dark card and light canvas
    draw_text({ 56 * scale, 56 * scale },  13.0 * scale, hex_rgba(0xe8e8ea), "IBM Plex Sans 13px")
    draw_text({ 56 * scale, 80 * scale },  12.0 * scale, hex_rgba(0xb4b4b9), "Stream s1: plc1 -> festo-cell")
    draw_text({ 56 * scale, 102 * scale }, 11.5 * scale, hex_rgba(0xddde4b), "VLAN 100  PCP 6  2 ms")

    // Auto-sized badge proving text_measure() matches rendered bounds
    badge_label := "Measured key"
    badge_size  := text_measure(12.0 * scale, badge_label)
    badge_pad_x := 10.0 * scale
    badge_pad_y := 4.0 * scale
    push_primitive(Primitive_Instance{
        pos_px           = { 56 * scale, 134 * scale },
        size_px          = { badge_size.x + badge_pad_x * 2, badge_size.y + badge_pad_y * 2 },
        radii_px         = radii_all(5 * scale),
        borders_px       = borders_all(1),
        grad_stop        = 0.55,
        fill_color       = hex_rgba(0x36363b),
        fill_color_mid   = hex_rgba(0x27272b),
        fill_color_end   = hex_rgba(0x212125),
        border_color     = hex_rgba(0x111114),
        inset_color      = rgba8(255, 255, 255, 18),
        inset_px         = 1.0,
    })
    draw_text({ 56 * scale + badge_pad_x, 134 * scale + badge_pad_y }, 12.0 * scale, hex_rgba(0xe8e8ea), badge_label)

    draw_text({ 56 * scale, 210 * scale }, 13.0 * scale, hex_rgba(0x1b1b1e), "Light surface: IBM Plex Sans 13px")
    draw_text({ 56 * scale, 232 * scale }, 24.0 * scale, hex_rgba(0x1b1b1e), "Heading 24px - AV Wa To")
}
