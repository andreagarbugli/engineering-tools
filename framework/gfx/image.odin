package gfx

import "core:image"
import "core:image/png"
import "core:image/qoi"
import "core:testing"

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

@(test)
test_rhi_texture_handle_packing :: proc(t: ^testing.T) {
	handle := texture_handle_make(42, 7)
	slot, gen := texture_handle_parts(handle)
	testing.expect(t, slot == 42 && gen == 7 && handle != TEXTURE_NIL)
	_, nil_valid := texture_slot(nil, TEXTURE_NIL)
	testing.expect(t, !nil_valid)
}
