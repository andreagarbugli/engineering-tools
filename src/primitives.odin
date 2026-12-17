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
    draw_text({ 56 * scale, 210 * scale }, 13.0 * scale, hex_rgba(0x1b1b1e), "Light surface: IBM Plex Sans 13px")
    draw_text({ 56 * scale, 232 * scale }, 24.0 * scale, hex_rgba(0x1b1b1e), "Heading 24px - AV Wa To")

//     // 2. Keycap with asymmetric border (1 px sides/top, 2 px bottom)
//     push_primitive(Primitive_Instance{
//         pos_px       = { 60 * scale, 64 * scale },
//         size_px      = { 54 * scale, 26 * scale },
//         radii_px     = radii_all(4 * scale),
//         borders_px   = { 1, 1, 2, 1 },
//         fill_color   = hex_rgba(0x27272b), // --key2
//         border_color = hex_rgba(0x303036), // --raised-edge
//     })
//
//     // 3. Bottom-border-only tab header strip (tests zero-width sides don't bleed border color)
//     push_primitive(Primitive_Instance{
//         pos_px       = { 340 * scale, 40 * scale },
//         size_px      = { 220 * scale, 32 * scale },
//         radii_px     = { 8 * scale, 8 * scale, 0, 0 }, // rounded top, flat bottom
//         borders_px   = { 0, 0, 1, 0 },                 // bottom hairline only
//         fill_color   = hex_rgba(0x141416),             // --isle
//         border_color = hex_rgba(0x26262a),             // --hair
//     })
//
//     // 4. 3-stop .key button (--key1 -> --key2 @ 55% -> --key3, --hi top highlight, --key-sh shadow)
//     push_primitive(Primitive_Instance{
//         pos_px           = { 60 * scale, 110 * scale },
//         size_px          = { 96 * scale, 26 * scale },
//         radii_px         = radii_all(5 * scale),
//         borders_px       = borders_all(1),
//         shadow_offset_px = { 0, 1 * scale },
//         shadow_blur_px   = 2 * scale,
//         grad_stop        = 0.55,
//         fill_color       = hex_rgba(0x36363b),      // --key1
//         fill_color_mid   = hex_rgba(0x27272b),      // --key2
//         fill_color_end   = hex_rgba(0x212125),      // --key3
//         border_color     = hex_rgba(0x111114),      // --key-edge
//         shadow_color     = hex_rgba(0x000000, 220), // --key-sh
//         inset_color      = rgba8(255, 255, 255, 18), // --hi (7% white)
//         inset_px         = 1.0,
//     })
//
//     // 5. 3-stop .key.go primary lime button
//     push_primitive(Primitive_Instance{
//         pos_px           = { 166 * scale, 110 * scale },
//         size_px          = { 96 * scale, 26 * scale },
//         radii_px         = radii_all(5 * scale),
//         borders_px       = borders_all(1),
//         shadow_offset_px = { 0, 1 * scale },
//         shadow_blur_px   = 2 * scale,
//         grad_stop        = 0.55,
//         fill_color       = hex_rgba(0xe7e85c),
//         fill_color_mid   = hex_rgba(0xd6d743),
//         fill_color_end   = hex_rgba(0xc9ca36),
//         border_color     = hex_rgba(0x7f8014),
//         shadow_color     = hex_rgba(0x000000, 220),
//         inset_color      = rgba8(255, 255, 255, 45),
//         inset_px         = 1.0,
//     })
//
//     // 6. 2-stop .w input well (--well -> --well2 + --well-sh dark top inset shadow)
//     push_primitive(Primitive_Instance{
//         pos_px         = { 340 * scale, 90 * scale },
//         size_px        = { 140 * scale, 26 * scale },
//         radii_px       = radii_all(4 * scale),
//         borders_px     = borders_all(1),
//         grad_stop      = 1.0,
//         fill_color     = hex_rgba(0x0c0c0e),      // --well
//         fill_color_end = hex_rgba(0x121215),      // --well2
//         border_color   = hex_rgba(0x1d1d21),      // --well-edge
//         inset_color    = hex_rgba(0x000000, 180), // --well-sh
//         inset_px       = 2.5 * scale,
//     })
//
//     // 7. Per-instance clip_px test: container + overflowing teal bar clipped cleanly at container edge
//     clip_box_x := 340 * scale
//     clip_box_y := 134 * scale
//     clip_box_w := 140 * scale
//     clip_box_h := 36 * scale
//     push_primitive(Primitive_Instance{
//         pos_px       = { clip_box_x, clip_box_y },
//         size_px      = { clip_box_w, clip_box_h },
//         radii_px     = radii_all(6 * scale),
//         borders_px   = borders_all(1),
//         fill_color   = hex_rgba(0x141416),
//         border_color = hex_rgba(0x2a2a2f),
//     })
//     push_primitive(Primitive_Instance{
//         pos_px     = { clip_box_x + 40 * scale, clip_box_y + 8 * scale },
//         size_px    = { 180 * scale, 20 * scale }, // intentionally overflows right edge!
//         radii_px   = radii_all(4 * scale),
//         clip_px    = { clip_box_x + 1, clip_box_y + 1, clip_box_x + clip_box_w - 1, clip_box_y + clip_box_h - 1 },
//         fill_color = hex_rgba(0x38a391), // --tb teal
//     })
//
//     // 8. Hatched --over bar (past-limit warning fill)
//     push_primitive(Primitive_Instance{
//         pos_px       = { 340 * scale, 184 * scale },
//         size_px      = { 220 * scale, 22 * scale },
//         radii_px     = radii_all(4 * scale),
//         borders_px   = borders_all(1),
//         fill_color   = hex_rgba(0xf95c32), // --over
//         border_color = hex_rgba(0xff9975), // --over-text
//         kind_flags   = PRIM_KIND_RECT | PRIM_FLAG_HATCH,
//     })
//
//     // 9. Capsule wire segments (active lime wire + grey wire)
//     push_primitive(Primitive_Instance{
//         pos_px     = { 40 * scale, 240 * scale },
//         size_px    = { 190 * scale, 290 * scale },
//         radii_px   = { 1.25 * scale, 0, 0, 0 }, // half-width -> 2.5 px wire
//         fill_color = hex_rgba(0xddde4b),        // --lime-line
//         kind_flags = PRIM_KIND_CAPSULE,
//     })
//     push_primitive(Primitive_Instance{
//         pos_px     = { 190 * scale, 290 * scale },
//         size_px    = { 340 * scale, 250 * scale },
//         radii_px   = { 1.0 * scale, 0, 0, 0 },  // 2 px wire
//         fill_color = hex_rgba(0x5a5a62),        // --wire
//         kind_flags = PRIM_KIND_CAPSULE,
//     })
//
//     // 10. Rounded lime cursor follower (last so it draws on top in painter's order)
//     cursor_size_px := 48.0 * scale
//     push_primitive(Primitive_Instance{
//         pos_px       = mouse_pos_px - { cursor_size_px * 0.5, cursor_size_px * 0.5 },
//         size_px      = { cursor_size_px, cursor_size_px },
//         radii_px     = radii_all(10 * scale),
//         borders_px   = borders_all(1),
//         fill_color   = hex_rgba(0xddde4b, 217), // --lime @ 85%
//         border_color = hex_rgba(0x1a1a06, 255),
//     })
//
//     push_primitive(Primitive_Instance{
//         pos_px = { 79 * scale, 69 * scale },
//         size_px = { 16 * scale, 16 * scale },
//         uv_rect = { 0, 0, 1, 1 },
//         fill_color = hex_rgba(0xe8e8ea),
//         kind_flags = PRIM_KIND_GLYPH,
//     })
//     push_primitive(Primitive_Instance{
//         pos_px = { 380 * scale, 380 * scale },
//         size_px = { 48 * scale, 48 * scale },
//         uv_rect = { 0, 0, 1, 1 },
//         fill_color = hex_rgba(0xddde4b),
//         kind_flags = PRIM_KIND_GLYPH,
//     })
}
