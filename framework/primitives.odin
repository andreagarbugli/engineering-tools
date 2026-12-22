package framework

import "core:math"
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
    Premultiplied = 3, // bit 3 -> bit 11: the texture holds premultiplied colour (every render target does)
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
	allocator:     mem.Allocator,
	items:         []Primitive_Instance,
	count:         u32,
	dropped_count: u32, // Primitives past capacity this frame (shown in the HUD)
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
	buffer.count         = 0
	buffer.dropped_count = 0
}

@(require_results)
prim_slice :: proc(buffer: ^Prim_Buffer) -> []Primitive_Instance {
	assert(buffer != nil)
	return buffer.items[:buffer.count]
}

// NOTE(garbu): how much is on screen depends on the user's data and window size, so running out is an
// operating condition and not a bug. Drop and count it: a missing glyph beats losing unsaved work.
prim_push :: proc(buffer: ^Prim_Buffer, primitive: Primitive_Instance) {
	assert(buffer != nil)
	if int(buffer.count) >= len(buffer.items) {
		buffer.dropped_count += 1
		return
	}
	buffer.items[buffer.count] = primitive
	buffer.count += 1
}

// Bounds are { min_x, min_y, max_x, max_y } in physical px. The empty value is neutral for bounds_union.
BOUNDS_EMPTY :: [4]f32{ math.F32_MAX, math.F32_MAX, -math.F32_MAX, -math.F32_MAX }

bounds_union     :: proc(a, b: [4]f32) -> [4]f32 { return { min(a.x, b.x), min(a.y, b.y), max(a.z, b.z), max(a.w, b.w) } }
bounds_intersect :: proc(a, b: [4]f32) -> [4]f32 { return { max(a.x, b.x), max(a.y, b.y), min(a.z, b.z), min(a.w, b.w) } }
bounds_overlap   :: proc(a, b: [4]f32) -> bool   { return a.x < b.z && b.x < a.z && a.y < b.w && b.y < a.w }

// Every pixel this primitive can change. Has to cover the quad vs_main builds: too large costs a scene
// copy, too small leaves a stale piece of picture inside a glass surface.
@(require_results)
prim_write_bounds :: proc(prim: ^Primitive_Instance) -> [4]f32 {
	bounds: [4]f32
	if prim.kind == .Capsule {
		// pos_px and size_px are the two end points, radii_px.x the half width
		pad   := prim.radii_px.x + 1.5
		bounds = {
			min(prim.pos_px.x, prim.size_px.x) - pad, min(prim.pos_px.y, prim.size_px.y) - pad,
			max(prim.pos_px.x, prim.size_px.x) + pad, max(prim.pos_px.y, prim.size_px.y) + pad,
		}
	} else {
		box_min := prim.pos_px
		box_max := prim.pos_px + prim.size_px
		bounds   = { box_min.x - 1, box_min.y - 1, box_max.x + 1, box_max.y + 1 }
		if prim.shadow_blur_px > 0 {
			pad       := prim.shadow_blur_px + 1
			shadow_min := box_min + prim.shadow_offset_px - pad
			shadow_max := box_max + prim.shadow_offset_px + pad
			bounds      = bounds_union(bounds, { shadow_min.x, shadow_min.y, shadow_max.x, shadow_max.y })
		}
	}
	if prim.clip_px.z > prim.clip_px.x && prim.clip_px.w > prim.clip_px.y {
		bounds = bounds_intersect(bounds, prim.clip_px)
	}
	return bounds if bounds.z > bounds.x && bounds.w > bounds.y else BOUNDS_EMPTY
}

// Every pixel a glass primitive can read. The rim bends the view inward (18 px, plus 3.5 px of colour
// fringe, per unit of grad_stop in ps_main), so it leaves the box only when the box is smaller than that.
GLASS_BEND_PX :: 18.0 + 3.5

@(require_results)
prim_glass_read_bounds :: proc(prim: ^Primitive_Instance) -> [4]f32 {
	assert(prim.kind == .Image && .Glass in prim.flags)
	overshoot_px := max(prim.grad_stop * GLASS_BEND_PX - min(prim.size_px.x, prim.size_px.y), 0)
	reach_px     := prim.inset_px + overshoot_px + 1 // 1: the bilinear filter reads one texel further
	return {
		prim.pos_px.x - reach_px, prim.pos_px.y - reach_px,
		prim.pos_px.x + prim.size_px.x + reach_px, prim.pos_px.y + prim.size_px.y + reach_px,
	}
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

color_alpha :: proc(color: Color_Rgba8_Packed) -> u8 { return u8(u32(color) >> 24) }

// 0 = `a`, 1 = `b`. Mixed in gamma space, like every blend on the GPU here.
color_mix :: proc(a, b: Color_Rgba8_Packed, t: f32) -> Color_Rgba8_Packed {
	mixed: u32
	for shift := uint(0); shift < 32; shift += 8 {
		channel_a := f32((u32(a) >> shift) & 0xFF)
		channel_b := f32((u32(b) >> shift) & 0xFF)
		mixed |= u32(math.round(channel_a + (channel_b - channel_a) * clamp(t, 0, 1))) << shift
	}
	return Color_Rgba8_Packed(mixed)
}

color_to_f32 :: proc(color: Color_Rgba8_Packed) -> [4]f32 {
	bits := u32(color)
	return { f32(bits & 0xFF), f32((bits >> 8) & 0xFF), f32((bits >> 16) & 0xFF), f32(bits >> 24) } / 255.0
}

// WCAG contrast ratio of two opaque colors: 1 (same) to 21 (black on white).
@(require_results)
color_contrast :: proc(a, b: Color_Rgba8_Packed) -> f32 {
	luminance :: proc(color: Color_Rgba8_Packed) -> f32 {
		rgba   := color_to_f32(color)
		linear: [3]f32
		for channel in 0 ..< 3 {
			value := rgba[channel]
			linear[channel] = value / 12.92 if value <= 0.04045 else math.pow((value + 0.055) / 1.055, 2.4)
		}
		return linear.r * 0.2126 + linear.g * 0.7152 + linear.b * 0.0722
	}
	luma_a, luma_b := luminance(a), luminance(b)
	return (max(luma_a, luma_b) + 0.05) / (min(luma_a, luma_b) + 0.05)
}

@(require_results)
color_more_readable :: proc(background, text_a, text_b: Color_Rgba8_Packed) -> Color_Rgba8_Packed {
	return text_a if color_contrast(background, text_a) >= color_contrast(background, text_b) else text_b
}

radii_all   :: proc(radius_px: f32) -> [4]f32 { return { radius_px, radius_px, radius_px, radius_px } }
borders_all :: proc(width_px: f32) -> [4]f32  { return { width_px, width_px, width_px, width_px } }
