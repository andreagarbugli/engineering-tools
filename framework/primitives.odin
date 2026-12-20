package framework

// =================================================================================================
// Primitive Types & Per-Frame Draw Buffer (128-Byte StructuredBuffer Layout)
// =================================================================================================

PRIM_COUNT_INTERACTIVE_MAX :: 16_384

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

prim_init :: proc(capacity: u32 = PRIM_COUNT_INTERACTIVE_MAX) {
    assert(capacity > 0)
    frame_primitives       = make([]Primitive_Instance, capacity)
    frame_primitives_count = 0
}

prim_shutdown :: proc() {
    delete(frame_primitives)
    frame_primitives       = nil
    frame_primitives_count = 0
}

prim_reset :: proc() {
    frame_primitives_count = 0
}

@(require_results)
prim_slice :: proc() -> []Primitive_Instance {
    return frame_primitives[:frame_primitives_count]
}

// =================================================================================================
// Color & Geometry Helpers
// =================================================================================================

rgba8 :: proc(r, g, b, a: u8) -> Color_Rgba8_Packed {
    return cast(Color_Rgba8_Packed)(u32(r) | (u32(g) << 8) | (u32(b) << 16) | (u32(a) << 24))
}

hex_rgba :: proc(rgb: u32, a: u8 = 255) -> Color_Rgba8_Packed {
    r := cast(u8)((rgb >> 16) & 0xFF)
    g := cast(u8)((rgb >> 8) & 0xFF)
    b := cast(u8)(rgb & 0xFF)
    return rgba8(r, g, b, a)
}

color_with_alpha :: proc(c: Color_Rgba8_Packed, a: u8) -> Color_Rgba8_Packed {
    return Color_Rgba8_Packed((u32(c) & 0x00FF_FFFF) | (u32(a) << 24))
}

radii_all   :: proc(r: f32) -> [4]f32 { return { r, r, r, r } }
borders_all :: proc(b: f32) -> [4]f32 { return { b, b, b, b } }

push_primitive :: proc(p: Primitive_Instance) {
    assert(int(frame_primitives_count) < len(frame_primitives))
    frame_primitives[frame_primitives_count] = p
    frame_primitives_count += 1
}
