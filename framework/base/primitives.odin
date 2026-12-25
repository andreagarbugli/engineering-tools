package base

import "core:math"
import "core:mem"

// =================================================================================================
// Primitives & Per-Frame Draw Buffer
// =================================================================================================

// Per frame. A high limit is cheap: memory grows with what is drawn.
PRIM_COUNT_INTERACTIVE_MAX :: 16_384

// Of the glyph atlas, one byte per pixel. Doubles when the text on screen does not fit.
GLYPH_ATLAS_SIZE_START_PX :: u16(1024)
GLYPH_ATLAS_SIZE_MAX_PX   :: u16(2048)
LAYER_PASS_MAX            :: 32 // Max offscreen opacity/rounded-clip layer groups per frame

Primitive_Kind :: enum u8 {
    Rect    = 0,
    Capsule = 1,
    Glyph   = 2,
    Image   = 3,
    Quad    = 4, // Four free corners, see ui.draw_quad
}

Primitive_Flag :: enum u8 {
    Hatch   = 0, // Bit n is bit n + 8 of kind_flags in HLSL
    Nearest = 1,
    Glass   = 2,
    Premultiplied = 3, // As in every render target
}
Primitive_Flags :: bit_set[Primitive_Flag; u8]

Color :: distinct u32

Primitive_Instance :: struct {
	pos_px:           [2]f32,
	size_px:          [2]f32,
	radii_px:         [4]f32, // TL, TR, BR, BL
	borders_px:       [4]f32, // Top, right, bottom, left
	clip_px:          [4]f32, // Min, max; 0 = unclipped
	uv_rect:          [4]f32,
	shadow_offset_px: [2]f32,
	shadow_blur_px:   f32,
	grad_stop:        f32, // 0 = solid, >= 1: 2 stops, between: 3 stops
	fill_color:       Color,
	fill_color_mid:   Color,
	fill_color_end:   Color,
	border_color:     Color,
	shadow_color:     Color,
	inset_color:      Color,
	inset_px:         f32,
	kind:             Primitive_Kind,  // These three are kind_flags in HLSL
	flags:            Primitive_Flags,
	tex_slot:         u16,
}
#assert(ODIN_ENDIAN == .Little)
#assert(size_of(Primitive_Instance) == 128)
#assert(size_of(Primitive_Instance) % 16 == 0)
#assert(offset_of(Primitive_Instance, kind)     == 124)
#assert(offset_of(Primitive_Instance, flags)    == 125)
#assert(offset_of(Primitive_Instance, tex_slot) == 126)

// A texture as the UI sees it, see gfx.texture_image. {} = none.
Image :: struct {
    width_px:  u32,
    height_px: u32,
    tex_slot:  u16,
    flags:     Primitive_Flags,
}

// An offscreen pass rendered into a pooled render target and composited back into its parent pass.
Layer_Pass :: struct {
	first_prim:    u32,    // Contiguous slice in Prim_Buffer.items
	prim_count:    u32,
	rect_px:       Rect,   // Integer-snapped screen bounds of this offscreen layer
	radii_px:      [4]f32, // Optional rounded-rect clip on composite
	clip_px:       [4]f32, // Parent clip rect
	opacity:       f32,    // 0..1
	composite_idx: u32,    // Placeholder PRIM_KIND_IMAGE slot inside the parent pass
	parent_pass:   i16,    // -1 = root pass
}

Prim_Buffer :: struct {
	allocator:        mem.Allocator,
	items:            []Primitive_Instance,
	count:            u32,
	dropped_count:    u32, // Past the capacity this frame
	root_count:       u32, // End of root-pass primitives when layer_pass_count > 0
	layer_passes:     [LAYER_PASS_MAX]Layer_Pass,
	layer_pass_count: u32,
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
	buffer.count            = 0
	buffer.dropped_count    = 0
	buffer.root_count       = 0
	buffer.layer_pass_count = 0
}

@(require_results)
prim_slice :: proc(buffer: ^Prim_Buffer) -> []Primitive_Instance {
	assert(buffer != nil)
	return buffer.items[:buffer.count]
}

@(require_results)
prim_root_slice :: proc(buffer: ^Prim_Buffer) -> []Primitive_Instance {
	assert(buffer != nil)
	if buffer.layer_pass_count == 0 do return buffer.items[:buffer.count]
	return buffer.items[:buffer.root_count]
}

@(require_results)
prim_layer_passes :: proc(buffer: ^Prim_Buffer) -> []Layer_Pass {
	assert(buffer != nil)
	return buffer.layer_passes[:buffer.layer_pass_count]
}

// NOTE(garbu): how much is on screen depends on the user's data, so a full buffer is not a bug: drop and count.
prim_push :: proc(buffer: ^Prim_Buffer, primitive: Primitive_Instance) {
	assert(buffer != nil)
	if int(buffer.count) >= len(buffer.items) {
		buffer.dropped_count += 1
		return
	}
	buffer.items[buffer.count] = primitive
	buffer.count += 1
}

// { min_x, min_y, max_x, max_y } in physical px. The empty value is neutral for bounds_union.
BOUNDS_EMPTY :: [4]f32{ math.F32_MAX, math.F32_MAX, -math.F32_MAX, -math.F32_MAX }

bounds_union     :: proc(a, b: [4]f32) -> [4]f32 { return { min(a.x, b.x), min(a.y, b.y), max(a.z, b.z), max(a.w, b.w) } }
bounds_intersect :: proc(a, b: [4]f32) -> [4]f32 { return { max(a.x, b.x), max(a.y, b.y), min(a.z, b.z), min(a.w, b.w) } }
bounds_overlap   :: proc(a, b: [4]f32) -> bool   { return a.x < b.z && b.x < a.z && a.y < b.w && b.y < a.w }

// How far vs_main can move the corner of a Quad out, for the soft edge around sharp tips.
QUAD_CORNER_REACH_PX :: 8

// Must cover the quad vs_main builds: too small leaves a stale piece of picture inside glass.
@(require_results)
prim_write_bounds :: proc(prim: ^Primitive_Instance) -> [4]f32 {
	bounds: [4]f32
	if prim.kind == .Capsule {
		// Two end points and half the width
		pad   := prim.radii_px.x + 1.5
		bounds = {
			min(prim.pos_px.x, prim.size_px.x) - pad, min(prim.pos_px.y, prim.size_px.y) - pad,
			max(prim.pos_px.x, prim.size_px.x) + pad, max(prim.pos_px.y, prim.size_px.y) + pad,
		}
	} else if prim.kind == .Quad {
		a, b, c, d := prim.pos_px, prim.size_px, prim.radii_px.xy, prim.radii_px.zw
		bounds = {
			min(a.x, b.x, c.x, d.x) - QUAD_CORNER_REACH_PX, min(a.y, b.y, c.y, d.y) - QUAD_CORNER_REACH_PX,
			max(a.x, b.x, c.x, d.x) + QUAD_CORNER_REACH_PX, max(a.y, b.y, c.y, d.y) + QUAD_CORNER_REACH_PX,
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

// What a glass primitive can read: ps_main bends the view inward by 18 px + 3.5 px per unit of grad_stop.
GLASS_BEND_PX :: 18.0 + 3.5

@(require_results)
prim_glass_read_bounds :: proc(prim: ^Primitive_Instance) -> [4]f32 {
	assert(prim.kind == .Image && .Glass in prim.flags)
	overshoot_px := max(prim.grad_stop * GLASS_BEND_PX - min(prim.size_px.x, prim.size_px.y), 0)
	reach_px     := prim.inset_px + overshoot_px + 1 // 1: the bilinear filter
	return {
		prim.pos_px.x - reach_px, prim.pos_px.y - reach_px,
		prim.pos_px.x + prim.size_px.x + reach_px, prim.pos_px.y + prim.size_px.y + reach_px,
	}
}

// =================================================================================================
// Colors & Geometry
// =================================================================================================

rgba8 :: proc(red, green, blue, alpha: u8) -> Color {
	return cast(Color)(u32(red) | (u32(green) << 8) | (u32(blue) << 16) | (u32(alpha) << 24))
}

hex_rgba :: proc(rgb: u32, alpha: u8 = 255) -> Color {
	red   := cast(u8)((rgb >> 16) & 0xFF)
	green := cast(u8)((rgb >> 8) & 0xFF)
	blue  := cast(u8)(rgb & 0xFF)
	return rgba8(red, green, blue, alpha)
}

color_with_alpha :: proc(color: Color, alpha: u8) -> Color {
	return Color((u32(color) & 0x00FF_FFFF) | (u32(alpha) << 24))
}

color_alpha :: proc(color: Color) -> u8 { return u8(u32(color) >> 24) }

// 0 = `a`, 1 = `b`, in gamma space like the GPU's blending.
color_mix :: proc(a, b: Color, t: f32) -> Color {
	mixed: u32
	for shift := uint(0); shift < 32; shift += 8 {
		channel_a := f32((u32(a) >> shift) & 0xFF)
		channel_b := f32((u32(b) >> shift) & 0xFF)
		mixed |= u32(math.round(channel_a + (channel_b - channel_a) * clamp(t, 0, 1))) << shift
	}
	return Color(mixed)
}

color_to_f32 :: proc(color: Color) -> [4]f32 {
	bits := u32(color)
	return { f32(bits & 0xFF), f32((bits >> 8) & 0xFF), f32((bits >> 16) & 0xFF), f32(bits >> 24) } / 255.0
}

// WCAG contrast of two opaque colors, 1 to 21.
@(require_results)
color_contrast :: proc(a, b: Color) -> f32 {
	luminance :: proc(color: Color) -> f32 {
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
color_more_readable :: proc(background, text_a, text_b: Color) -> Color {
	return text_a if color_contrast(background, text_a) >= color_contrast(background, text_b) else text_b
}

radii_all   :: proc(radius: f32) -> [4]f32 { return { radius, radius, radius, radius } }
borders_all :: proc(width_px: f32) -> [4]f32  { return { width_px, width_px, width_px, width_px } }
