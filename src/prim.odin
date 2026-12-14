package main

// =================================================================================================
// Primitive Types & Frame Buffer
// =================================================================================================

PRIM_COUNT_INTERACTIVE_MAX :: 16_384
PRIM_COUNT_BENCH_MAX       :: 131_072

Color_Rgba8_Packed :: distinct u32

Prim_Instance :: struct {
    pos_px:           [2]f32,
    size_px:          [2]f32,
    radii_px:         [4]f32,             // (TL, TR, BR, BL) 16-byte aligned
    borders_px:       [4]f32,             // (Top, Right, Bottom, Left) 16-byte aligned
    clip_px:          [4]f32,             // (min_x, min_y, max_x, max_y; 0 = unclipped)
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
    _pad:             u32,
}
#assert(size_of(Prim_Instance) == 112)
#assert(size_of(Prim_Instance) % 16 == 0)

frame_primitives:       []Prim_Instance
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

push_primitive :: proc(p: Prim_Instance) {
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
    push_primitive(Prim_Instance{
        pos_px           = { 40 * scale, 40 * scale },
        size_px          = { 260 * scale, 150 * scale },
        radii_px         = radii_all(8 * scale),
        borders_px       = borders_all(1),
        shadow_offset_px = { 0, 12 * scale },
        shadow_blur_px   = 24 * scale,
        fill_color       = hex_rgba(0x1f1f23),      // --menu
        border_color     = hex_rgba(0x34343a),      // --menu-edge
        shadow_color     = hex_rgba(0x000000, 140), // --pop-sh
    })

    // 2. Keycap with asymmetric border (1 px sides/top, 2 px bottom)
    push_primitive(Prim_Instance{
        pos_px       = { 60 * scale, 64 * scale },
        size_px      = { 54 * scale, 26 * scale },
        radii_px     = radii_all(4 * scale),
        borders_px   = { 1, 1, 2, 1 },
        fill_color   = hex_rgba(0x27272b), // --key2
        border_color = hex_rgba(0x303036), // --raised-edge
    })

    // 3. Bottom-border-only tab header strip (tests zero-width sides don't bleed border color)
    push_primitive(Prim_Instance{
        pos_px       = { 340 * scale, 40 * scale },
        size_px      = { 220 * scale, 32 * scale },
        radii_px     = { 8 * scale, 8 * scale, 0, 0 }, // rounded top, flat bottom
        borders_px   = { 0, 0, 1, 0 },                 // bottom hairline only
        fill_color   = hex_rgba(0x141416),             // --isle
        border_color = hex_rgba(0x26262a),             // --hair
    })

    // 4. Rounded lime cursor follower
    cursor_size_px := 48.0 * scale
    push_primitive(Prim_Instance{
        pos_px       = mouse_pos_px - { cursor_size_px * 0.5, cursor_size_px * 0.5 },
        size_px      = { cursor_size_px, cursor_size_px },
        radii_px     = radii_all(10 * scale),
        borders_px   = borders_all(1),
        fill_color   = hex_rgba(0xddde4b, 217), // --lime @ 85%
        border_color = hex_rgba(0x1a1a06, 255),
    })
}

build_bench_100k_scene :: proc(width_px, height_px: i32) {
    frame_primitives_count = 0

    COLS :: 400
    ROWS :: 250
    cell_w := f32(width_px) / f32(COLS)
    cell_h := f32(height_px) / f32(ROWS)

    for row in 0 ..< ROWS {
        for col in 0 ..< COLS {
            push_primitive(Prim_Instance{
                pos_px       = { f32(col) * cell_w + 1, f32(row) * cell_h + 1 },
                size_px      = { cell_w - 2, cell_h - 2 },
                radii_px     = radii_all(2),
                borders_px   = borders_all(1),
                fill_color   = hex_rgba(0x1e1e22),
                border_color = hex_rgba(0x303036),
            })
        }
    }
}
