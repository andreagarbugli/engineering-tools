#+build !js
package font

import "core:c"
import "core:math"
import "core:mem"
import "core:mem/virtual"

import kbts  "vendor:kb_text_shape"
import stbtt "vendor:stb/truetype"

// =================================================================================================
// Text libraries: kb_text_shape shapes, stb_truetype reads metrics and draws glyphs
// =================================================================================================

// The only file that names them. Glyph numbers come from the font file, so each can be replaced alone.

// Only addresses, which are free: pages are added as they are used. Heavy fonts need a few MB, small ones 200 KB.
FONT_TABLES_RESERVE_BYTES :: 64 * mem.Megabyte
SHAPER_RESERVE_BYTES      :: 64 * mem.Megabyte
SHAPER_KEEP_BYTES         :: 4 * mem.Megabyte // More than this, and the shaper starts over
FONT_COMMIT_BYTES         :: 64 * mem.Kilobyte

_Font :: struct {
	stb:          stbtt.fontinfo,
	kb:           kbts.font,
	shape_ctx:    ^kbts.shape_context,
	tables_arena: virtual.Arena,
	shaper_arena: virtual.Arena,
	tables_alloc: mem.Allocator, // kb_text_shape keeps a pointer to it, and to the next
	shaper_alloc: mem.Allocator,
	face:         c.int, // Which font of a TTC file
}

// Neither library checks where the tables are, so a file that was cut short would be read past its end.
@(private = "file", require_results)
tables_fit :: proc(blob: []byte, start: int) -> bool {
	be16 :: proc(b: []byte) -> int { return int(b[0]) << 8 | int(b[1]) }
	be32 :: proc(b: []byte) -> int { return be16(b) << 16 | be16(b[2:]) }
	if start < 0 || start + 12 > len(blob) do return false
	table_count := be16(blob[start + 4:])
	if start + 12 + table_count * 16 > len(blob) do return false
	for table_idx in 0 ..< table_count {
		entry := blob[start + 12 + table_idx * 16:]
		if be32(entry[8:]) + be32(entry[12:]) > len(blob) do return false
	}
	return true
}

// Fills in the metrics. The font keeps reading from `blob`. The shaper waits for the first text: it is the slow part.
@(private, require_results)
font_open :: proc(font: ^Font, blob: []byte, face: int) -> bool {
	if face < 0 || len(blob) < 16 + face * 4 do return false // The face list of a TTC file
	start := int(stbtt.GetFontOffsetForIndex(raw_data(blob), c.int(face)))
	if !tables_fit(blob, start) || !stbtt.InitFont(&font.stb, raw_data(blob), c.int(start)) do return false

	ascent, descent, line_gap: c.int
	stbtt.GetFontVMetrics(&font.stb, &ascent, &descent, &line_gap)
	font.ascent       = f32(ascent)
	font.descent      = f32(descent)
	font.line_gap     = f32(line_gap)
	font.units_per_em = math.round(1 / stbtt.ScaleForMappingEmToPixels(&font.stb, 1)) // It only offers the inverse
	if !(font.units_per_em > 0) do return false
	font.blob = blob
	font.face = c.int(face)
	return true
}

@(private = "file")
shaper_open :: proc(font: ^Font) {
	tables_err := virtual.arena_init_static(&font.tables_arena, FONT_TABLES_RESERVE_BYTES, FONT_COMMIT_BYTES)
	shaper_err := virtual.arena_init_static(&font.shaper_arena, SHAPER_RESERVE_BYTES, FONT_COMMIT_BYTES)
	assert(tables_err == nil && shaper_err == nil)
	font.tables_alloc = virtual.arena_allocator(&font.tables_arena)
	font.shaper_alloc = virtual.arena_allocator(&font.shaper_arena)
	font.kb           = kbts.FontFromMemory(font.blob, font.face, kbts.AllocatorFromOdinAllocator(&font.tables_alloc))
	font.shaper_ready = true
	if kbts.FontIsValid(&font.kb) do shaper_start_over(font) // Else its text stays empty
}

// Keeps what makes old ids invalid.
@(private)
font_close :: proc(font: ^Font) {
	if font.shaper_ready {
		virtual.arena_destroy(&font.tables_arena)
		virtual.arena_destroy(&font.shaper_arena)
	}
	font^ = Font{ slot = font.slot, generation = font.generation }
}

@(private = "file")
shaper_start_over :: proc(font: ^Font) {
	virtual.arena_free_all(&font.shaper_arena)
	font.shape_ctx = kbts.CreateShapeContext(kbts.AllocatorFromOdinAllocator(&font.shaper_alloc))
	assert(font.shape_ctx != nil)
	_ = kbts.ShapePushFont(font.shape_ctx, &font.kb)
}

// Fills `glyphs`, and for each its byte in `text`. False: use font_glyph rune by rune.
// NOTE(garbu): the shaper crashes when it gets no memory, and with some fonts it never gives all of it back.
// So it has far more addresses than it needs, and starts over once it holds too much. An error sticks to it as well.
@(private, require_results)
font_shape :: proc(
	font:        ^Font,
	text:        string,
	glyphs:      []Shaped_Glyph,
	glyph_bytes: []u32,
) -> (count: int, advance_fu: i32, ok: bool) {
	assert(len(glyphs) == len(glyph_bytes))
	if !font.shaper_ready do shaper_open(font)
	if font.shape_ctx == nil do return 0, 0, false
	kbts.ShapeBegin(font.shape_ctx, .KBTS_DIRECTION_LTR, .DONT_KNOW)
	kbts.ShapeUtf8(font.shape_ctx, text, .SOURCE_INDEX)
	kbts.ShapeEnd(font.shape_ctx)
	if kbts.ShapeError(font.shape_ctx) == .NONE {
		for run in kbts.ShapeRun(font.shape_ctx) {
			run := run
			for shaped in kbts.GlyphIteratorNext(&run.Glyphs) {
				advance_fu += i32(shaped.AdvanceX)
				if count == len(glyphs) do continue

				cp: kbts.shape_codepoint
				source_byte := 0
				if kbts.ShapeGetShapeCodepoint(font.shape_ctx, shaped.UserIdOrCodepointIndex, &cp) {
					source_byte = clamp(int(cp.UserId), 0, len(text))
				}
				glyph_bytes[count] = u32(source_byte)
				glyphs[count]      = Shaped_Glyph{
					id        = shaped.Id,
					advance_x = i16(shaped.AdvanceX),
					offset_x  = i16(shaped.OffsetX),
					offset_y  = i16(shaped.OffsetY),
				}
				count += 1
			}
		}
	}

	ok = kbts.ShapeError(font.shape_ctx) == .NONE
	if !ok || virtual.arena_total_used(&font.shaper_arena) > SHAPER_KEEP_BYTES do shaper_start_over(font)
	if !ok do return 0, 0, false
	return count, advance_fu, true
}

// Glyph 0 = the font lacks this rune.
@(private, require_results)
font_glyph :: proc(font: ^Font, ch: rune) -> Shaped_Glyph {
	glyph_id := stbtt.FindGlyphIndex(&font.stb, ch)
	advance, left_bearing: c.int
	stbtt.GetGlyphHMetrics(&font.stb, glyph_id, &advance, &left_bearing)
	return Shaped_Glyph{ id = u16(glyph_id), advance_x = i16(advance) }
}

// In pixels from the pen on the baseline, y down. Empty for a space.
@(private, require_results)
glyph_box :: proc(font: ^Font, glyph_id: u16, scale, shift_x_px: f32) -> (x0, y0, x1, y1: i32) {
	stbtt.GetGlyphBitmapBoxSubpixel(&font.stb, c.int(glyph_id), scale, scale, shift_x_px, 0, &x0, &y0, &x1, &y1)
	return x0, y0, x1, y1
}

// Coverage, one byte per pixel, for the size of glyph_box.
@(private)
glyph_rasterize :: proc(font: ^Font, glyph_id: u16, scale, shift_x_px: f32, pixels: []u8, width_px, height_px, pitch_bytes: i32) {
	assert(width_px <= pitch_bytes && int(pitch_bytes) * int(height_px) <= len(pixels))
	stbtt.MakeGlyphBitmapSubpixel(
		&font.stb, raw_data(pixels),
		width_px, height_px, pitch_bytes,
		scale, scale, shift_x_px, 0,
		c.int(glyph_id),
	)
}
