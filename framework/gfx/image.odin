package gfx

import "core:image"
import "core:image/png"
import "core:image/qoi"
import "../base"

// =================================================================================================
// PNG & QOI Loader
// =================================================================================================

@(require_results)
image_load_from_bytes :: proc(
	rhi:    ^State,
	data:   []u8,
	filter: Texture_Filter = .Linear,
) -> (handle: Texture_Handle, ok: bool) {
	assert(rhi != nil)
	if len(data) == 0 do return TEXTURE_NIL, false

	// Registers the decoders with core:image.
	_ = png.save_to_buffer
	_ = qoi.save_to_buffer

	img, err := image.load_from_bytes(data, { .alpha_add_if_missing }, context.temp_allocator)
	if err != nil || img == nil do return TEXTURE_NIL, false
	defer image.destroy(img, context.temp_allocator)

	if img.depth != 8 || img.channels != 4 || img.width <= 0 || img.height <= 0 {
		return TEXTURE_NIL, false
	}

	return texture_create(rhi, Texture_Desc{
		width_px      = u32(img.width),
		height_px     = u32(img.height),
		filter        = filter,
		initial_rgba8 = img.pixels[:],
	})
}

when ODIN_OS != .JS {

@(require_results)
image_load_from_file :: proc(
	rhi:    ^State,
	path:   string,
	filter: Texture_Filter = .Linear,
) -> (handle: Texture_Handle, ok: bool) {
	assert(rhi != nil)
	if len(path) == 0 do return TEXTURE_NIL, false

	_ = png.save_to_buffer
	_ = qoi.save_to_buffer

	img, err := image.load_from_file(path, { .alpha_add_if_missing }, context.temp_allocator)
	if err != nil || img == nil do return TEXTURE_NIL, false
	defer image.destroy(img, context.temp_allocator)

	if img.depth != 8 || img.channels != 4 || img.width <= 0 || img.height <= 0 {
		return TEXTURE_NIL, false
	}

	return texture_create(rhi, Texture_Desc{
		width_px      = u32(img.width),
		height_px     = u32(img.height),
		filter        = filter,
		initial_rgba8 = img.pixels[:],
	})
}

// Renders offscreen and writes a PNG. Backend-independent: relies on `readback_offscreen_rgba8`.
@(require_results)
capture_png :: proc(
	rhi:       ^State,
	prims:     []base.Primitive_Instance,
	width_px:  i32,
	height_px: i32,
	out_path:  string,
) -> bool {
	assert(rhi != nil && width_px > 0 && height_px > 0)
	total_bytes := int(width_px) * int(height_px) * 4
	pixels      := make([dynamic]byte, total_bytes, context.temp_allocator)
	if !readback_offscreen_rgba8(rhi, prims, width_px, height_px, pixels[:]) do return false

	img := image.Image{
		width    = int(width_px),
		height   = int(height_px),
		channels = 4,
		depth    = 8,
		pixels   = pixels,
	}
	return png.save_to_file(out_path, &img) == nil
}

} else {
	_ :: base
}
