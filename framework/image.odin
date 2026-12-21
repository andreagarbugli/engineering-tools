package framework

import "core:image"
import "core:image/png"
import "core:image/qoi"
import "core:testing"

// =================================================================================================
// Pure-Odin Image Loader (PNG & QOI -> Generational RHI_Texture_Handle, Zero C/STB Dependencies)
// =================================================================================================

@(require_results)
image_load_from_bytes :: proc(
	rhi:    ^RHI_State,
	data:   []u8,
	filter: RHI_Texture_Filter = .Linear,
) -> (handle: RHI_Texture_Handle, ok: bool) {
	assert(rhi != nil)
	if len(data) == 0 do return RHI_TEXTURE_NIL, false

	// Ensure PNG & QOI decoders are registered with core:image.
	_ = png.save_to_buffer
	_ = qoi.save_to_buffer

	img, err := image.load_from_bytes(data, { .alpha_add_if_missing }, context.temp_allocator)
	if err != nil || img == nil do return RHI_TEXTURE_NIL, false
	defer image.destroy(img, context.temp_allocator)

	if img.depth != 8 || img.channels != 4 || img.width <= 0 || img.height <= 0 {
		return RHI_TEXTURE_NIL, false
	}

	return rhi_texture_create(rhi, RHI_Texture_Desc{
		width_px      = u32(img.width),
		height_px     = u32(img.height),
		filter        = filter,
		initial_rgba8 = img.pixels[:],
	})
}

@(require_results)
image_load_from_file :: proc(
	rhi:    ^RHI_State,
	path:   string,
	filter: RHI_Texture_Filter = .Linear,
) -> (handle: RHI_Texture_Handle, ok: bool) {
	assert(rhi != nil)
	if len(path) == 0 do return RHI_TEXTURE_NIL, false

	_ = png.save_to_buffer
	_ = qoi.save_to_buffer

	img, err := image.load_from_file(path, { .alpha_add_if_missing }, context.temp_allocator)
	if err != nil || img == nil do return RHI_TEXTURE_NIL, false
	defer image.destroy(img, context.temp_allocator)

	if img.depth != 8 || img.channels != 4 || img.width <= 0 || img.height <= 0 {
		return RHI_TEXTURE_NIL, false
	}

	return rhi_texture_create(rhi, RHI_Texture_Desc{
		width_px      = u32(img.width),
		height_px     = u32(img.height),
		filter        = filter,
		initial_rgba8 = img.pixels[:],
	})
}

@(test)
test_rhi_texture_handle_and_pure_odin_png_qoi_roundtrip :: proc(testing_ctx: ^testing.T) {
	// 1. Generational RHI_Texture_Handle bit-packing & 0-sentinel invariants
	handle := rhi_texture_handle_make(42, 7)
	slot, gen := rhi_texture_handle_parts(handle)
	testing.expect_value(testing_ctx, slot, u16(42))
	testing.expect_value(testing_ctx, gen, u16(7))
	testing.expect(testing_ctx, handle != RHI_TEXTURE_NIL)

	nil_slot, nil_valid := rhi_texture_slot(nil, RHI_TEXTURE_NIL)
	testing.expect_value(testing_ctx, nil_slot, u16(0))
	testing.expect(testing_ctx, !nil_valid)

	// 2. Pure-Odin PNG + QOI encode -> core:image.load_from_bytes round-trip (zero GPU / zero C deps)
	WIDTH  :: 4
	HEIGHT :: 4
	raw_pixels := make([dynamic]byte, WIDTH * HEIGHT * 4)
	defer delete(raw_pixels)
	for pixel_idx in 0 ..< (WIDTH * HEIGHT) {
		raw_pixels[pixel_idx * 4 + 0] = u8((pixel_idx * 17) & 0xFF)
		raw_pixels[pixel_idx * 4 + 1] = u8((pixel_idx * 43) & 0xFF)
		raw_pixels[pixel_idx * 4 + 2] = u8((pixel_idx * 89) & 0xFF)
		raw_pixels[pixel_idx * 4 + 3] = 255
	}
	src_img := image.Image{
		width    = WIDTH,
		height   = HEIGHT,
		channels = 4,
		depth    = 8,
		pixels   = raw_pixels,
	}

	png_buf: [dynamic]u8
	defer delete(png_buf)
	testing.expect(testing_ctx, png.save_to_buffer(&png_buf, &src_img) == nil)
	decoded_png, png_err := image.load_from_bytes(png_buf[:], { .alpha_add_if_missing })
	testing.expect(testing_ctx, png_err == nil && decoded_png != nil)
	defer image.destroy(decoded_png)
	testing.expect_value(testing_ctx, decoded_png.width, WIDTH)
	testing.expect_value(testing_ctx, decoded_png.height, HEIGHT)
	testing.expect_value(testing_ctx, decoded_png.channels, 4)
	testing.expect_value(testing_ctx, decoded_png.pixels[0], raw_pixels[0])

	qoi_buf: [dynamic]u8
	defer delete(qoi_buf)
	testing.expect(testing_ctx, qoi.save_to_buffer(&qoi_buf, &src_img) == nil)
	decoded_qoi, qoi_err := image.load_from_bytes(qoi_buf[:], { .alpha_add_if_missing })
	testing.expect(testing_ctx, qoi_err == nil && decoded_qoi != nil)
	defer image.destroy(decoded_qoi)
	testing.expect_value(testing_ctx, decoded_qoi.width, WIDTH)
	testing.expect_value(testing_ctx, decoded_qoi.height, HEIGHT)
	testing.expect_value(testing_ctx, decoded_qoi.pixels[15 * 4 + 2], raw_pixels[15 * 4 + 2])
}
