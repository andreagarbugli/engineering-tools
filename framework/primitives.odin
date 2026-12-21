package framework

import "core:mem"

// =================================================================================================
// Primitive Types & Per-Frame Draw Buffer (128-Byte StructuredBuffer Layout)
// =================================================================================================

PRIM_COUNT_INTERACTIVE_MAX :: 16_384

Primitive_Kind :: enum u8 {
    Rect    = 0,
    Capsule = 1,
    Glyph   = 2,
    Image   = 3,
}

Primitive_Flag :: enum u8 {
    Hatch   = 0, // bit 0 of flags -> bit 8  of HLSL kind_flags
    Nearest = 1, // bit 1 of flags -> bit 9  of HLSL kind_flags
    Glass   = 2, // bit 2 of flags -> bit 10 of HLSL kind_flags (frosted blur + liquid edge refraction)
}
Primitive_Flags :: bit_set[Primitive_Flag; u8]

Color_Rgba8_Packed :: distinct u32

Primitive_Instance :: struct {
	pos_px:           [2]f32,
	size_px:          [2]f32,
	radii_px:         [4]f32, // (TL, TR, BR, BL) 16-byte aligned
	borders_px:       [4]f32, // (Top, Right, Bottom, Left) 16-byte aligned
	clip_px:          [4]f32, // (min_x, min_y, max_x, max_y; 0 = unclipped)
	uv_rect:          [4]f32,
	shadow_offset_px: [2]f32, // 8-byte aligned
	shadow_blur_px:   f32,
	grad_stop:        f32, // (0 = solid, >= 1 -> 2-stop, 0<t<1 -> 3-stop)
	fill_color:       Color_Rgba8_Packed,
	fill_color_mid:   Color_Rgba8_Packed,
	fill_color_end:   Color_Rgba8_Packed,
	border_color:     Color_Rgba8_Packed,
	shadow_color:     Color_Rgba8_Packed,
	inset_color:      Color_Rgba8_Packed,
	inset_px:         f32,             // 120..124
	kind:             Primitive_Kind,  // 124 (bits  0..7  in HLSL uint kind_flags)
	flags:            Primitive_Flags, // 125 (bits  8..15 in HLSL uint kind_flags)
	tex_slot:         u16,             // 126 (bits 16..31 in HLSL uint kind_flags; 126 % 2 == 0 -> zero padding!)
}
#assert(ODIN_ENDIAN == .Little)
#assert(size_of(Primitive_Instance) == 128)
#assert(size_of(Primitive_Instance) % 16 == 0)
#assert(offset_of(Primitive_Instance, kind)     == 124)
#assert(offset_of(Primitive_Instance, flags)    == 125)
#assert(offset_of(Primitive_Instance, tex_slot) == 126)

// Explicit per-instance primitive draw buffer (zero package globals -> parallel-test & multi-window safe).
Prim_Buffer :: struct {
	allocator: mem.Allocator,
	items:     []Primitive_Instance,
	count:     u32,
}

prim_init :: proc(
	buffer:    ^Prim_Buffer,
	capacity:  u32 = PRIM_COUNT_INTERACTIVE_MAX,
	allocator: mem.Allocator = context.allocator,
) {
	assert(buffer != nil)
	assert(capacity > 0)
	buffer^ = Prim_Buffer{
		allocator = allocator,
		items     = make([]Primitive_Instance, capacity, allocator),
		count     = 0,
	}
}

prim_shutdown :: proc(buffer: ^Prim_Buffer) {
	assert(buffer != nil)
	delete(buffer.items, buffer.allocator)
	buffer^ = {}
}

prim_reset :: proc(buffer: ^Prim_Buffer) {
	assert(buffer != nil)
	buffer.count = 0
}

@(require_results)
prim_slice :: proc(buffer: ^Prim_Buffer) -> []Primitive_Instance {
	assert(buffer != nil)
	return buffer.items[:buffer.count]
}

prim_push :: proc(buffer: ^Prim_Buffer, primitive: Primitive_Instance) {
	assert(buffer != nil)
	assert(int(buffer.count) < len(buffer.items))
	buffer.items[buffer.count] = primitive
	buffer.count += 1
}

// =================================================================================================
// Color & Geometry Helpers
// =================================================================================================

rgba8 :: proc(red, green, blue, alpha: u8) -> Color_Rgba8_Packed {
	return cast(Color_Rgba8_Packed)(u32(red) | (u32(green) << 8) | (u32(blue) << 16) | (u32(alpha) << 24))
}

hex_rgba :: proc(rgb: u32, alpha: u8 = 255) -> Color_Rgba8_Packed {
	red   := cast(u8)((rgb >> 16) & 0xFF)
	green := cast(u8)((rgb >> 8) & 0xFF)
	blue  := cast(u8)(rgb & 0xFF)
	return rgba8(red, green, blue, alpha)
}

color_with_alpha :: proc(color: Color_Rgba8_Packed, alpha: u8) -> Color_Rgba8_Packed {
	return Color_Rgba8_Packed((u32(color) & 0x00FF_FFFF) | (u32(alpha) << 24))
}

radii_all   :: proc(radius_px: f32) -> [4]f32 { return { radius_px, radius_px, radius_px, radius_px } }
borders_all :: proc(width_px: f32) -> [4]f32  { return { width_px, width_px, width_px, width_px } }
