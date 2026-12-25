#+build !js
package font

import "core:fmt"
import "core:strings"
import "core:testing"
import "../base"

@(test)
test_embedded_system_uicons_all_glyphs_present :: proc(testing_ctx: ^testing.T) {
	state: State
	init(&state)
	defer shutdown(&state)
	icon_font := font_get(&state, ICONS)

	for icon in Icon {
		testing.expectf(testing_ctx, font_glyph(icon_font, rune(icon)).id != 0, "Icon.%v (0x%04X) missing from system-uicons.ttf", icon, u32(icon))
	}
}

@(test)
test_text_state_isolated_byte_hit_and_word_wrap :: proc(testing_ctx: ^testing.T) {
	text_state: State
	init(&text_state)
	defer shutdown(&text_state)

	// A hit lands on a rune boundary.
	sample := "ab\u00e9cd" // Bytes: a 0, b 1, é 2-3, c 4, d 5
	full_w := measure(&text_state, 14.0, sample).x
	testing.expect(testing_ctx, full_w > 0)
	testing.expect_value(testing_ctx, byte_for_x(&text_state, 14.0, sample, 0.0), 0)
	testing.expect_value(testing_ctx, byte_for_x(&text_state, 14.0, sample, full_w + 20.0), len(sample))
	mid_byte := byte_for_x(&text_state, 14.0, sample, full_w * 0.5)
	testing.expect(testing_ctx, mid_byte == 2 || mid_byte == 4, "caret hit must land on valid UTF-8 boundary")

	paragraph := "alpha beta gamma delta"
	spans: [16]Line
	word_w := measure(&text_state, 14.0, "alpha beta").x + 2.0
	span_count, line_h := wrap_hard_line(&text_state, 14.0, paragraph, word_w, DEFAULT, 0, spans[:])
	testing.expect(testing_ctx, line_h > 0)
	testing.expect(testing_ctx, span_count >= 2, "paragraph should wrap onto at least 2 lines")
	testing.expect_value(testing_ctx, paragraph[spans[0].start:spans[0].end], "alpha beta")
}

@(test)
test_text_long_lines_shape_in_chunks :: proc(testing_ctx: ^testing.T) {
	text_state: State
	init(&text_state)
	defer shutdown(&text_state)

	// Longer than the shaper's memory, in every font.
	LONG_BYTES :: 40_000
	long_line := make([]u8, LONG_BYTES)
	defer delete(long_line)
	for &ch, byte_idx in long_line do ch = ' ' if byte_idx % 9 == 8 else 'a' + u8(byte_idx % 26)
	for font_id in ([?]Id{ DEFAULT, ICONS }) {
		for byte_len in ([?]int{ 127, 128, 129, 255, 256, 257, 1000, 5000, LONG_BYTES }) {
			width_px := measure(&text_state, 13.0, string(long_line[:byte_len]), font_id).x
			testing.expectf(testing_ctx, width_px > 0, "%v bytes in %v has no width", byte_len, font_id)
		}
	}

	// All advances are equal, so the caret must not drift between chunks.
	one_px := measure(&text_state, 13.0, "a").x
	line   := string(long_line[:1000])
	for byte_pos in ([?]int{ 0, 1, 127, 128, 129, 400, 999, 1000 }) {
		x_px := x_for_byte(&text_state, 13.0, line, byte_pos)
		testing.expect(testing_ctx, abs(x_px - one_px * f32(byte_pos)) < 0.5, "caret x drifted across a chunk")
		testing.expect_value(testing_ctx, byte_for_x(&text_state, 13.0, line, x_px), byte_pos)
	}

	// A chunk never cuts a rune.
	accents := strings.repeat("\u00e9", 200)
	defer delete(accents)
	chunk_count := 0
	for start := 0; start < len(accents); chunk_count += 1 {
		end := chunk_end(accents, start)
		testing.expect(testing_ctx, end > start && end - start <= SHAPE_CHUNK_BYTES)
		testing.expect(testing_ctx, end == len(accents) || accents[end] & 0xC0 != 0x80, "chunk cut a rune in half")
		start = end
	}
	testing.expect(testing_ctx, chunk_count >= 4)
}

@(test)
test_text_run_cache_swaps_banks_without_losing_live_runs :: proc(testing_ctx: ^testing.T) {
	text_state: State
	init(&text_state)
	defer shutdown(&text_state)

	// Fill the cache many times while one label stays on screen.
	expected_px := measure(&text_state, 13.0, "always visible").x
	name_buf: [32]u8
	for name_idx in 0 ..< RUN_CACHE_CAPACITY * 5 {
		name := fmt.bprintf(name_buf[:], "label %d", name_idx)
		testing.expect(testing_ctx, measure(&text_state, 13.0, name).x > 0)
		testing.expect_value(testing_ctx, measure(&text_state, 13.0, "always visible").x, expected_px)
	}
	testing.expect(testing_ctx, run_cache_count(&text_state) <= RUN_CACHE_CAPACITY * 2)
}

@(test)
test_text_draw_culls_glyphs_outside_the_clip :: proc(testing_ctx: ^testing.T) {
	text_state: State
	init(&text_state)
	defer shutdown(&text_state)
	prims: base.Prim_Buffer
	base.prim_init(&prims, 1024)
	defer base.prim_shutdown(&prims)

	line := strings.repeat("x", 600)
	defer delete(line)
	full_px := measure(&text_state, 13.0, line).x
	advance := draw(&text_state, &prims, { 0, 10 }, 13.0, 0, line, { 0, 0, 100, 40 })
	testing.expect(testing_ctx, abs(advance - full_px) < 0.5, "culling must not change the advance")
	testing.expect(testing_ctx, prims.count > 5 && prims.count < 20, "only glyphs near the clip should be emitted")

	base.prim_reset(&prims)
	_ = draw(&text_state, &prims, { 0, 200 }, 13.0, 0, line, { 0, 0, 100, 40 })
	testing.expect_value(testing_ctx, prims.count, 0)
}

@(test)
test_glyph_atlas_grows_and_keeps_its_glyphs :: proc(t: ^testing.T) {
	text_state: State
	init(&text_state)
	defer shutdown(&text_state)
	prims: base.Prim_Buffer
	base.prim_init(&prims, 256)
	defer base.prim_shutdown(&prims)

	atlas := &text_state.atlas_packer
	first_px: [2]f32
	for size_idx in 0 ..< 60 {
		base.prim_reset(&prims)
		_ = draw(&text_state, &prims, { 0, 10 }, 40 + f32(size_idx), 0, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")
		if size_idx == 0 do first_px = prims.items[0].uv_rect.xy * f32(atlas.width_px)
		if atlas.width_px > base.GLYPH_ATLAS_SIZE_START_PX do break
	}
	testing.expect_value(t, atlas.width_px, base.GLYPH_ATLAS_SIZE_START_PX * 2)

	// The very first glyph is still at its pixels, so drawing it again rasterizes nothing.
	glyph_count := text_state.glyph_cache_count
	base.prim_reset(&prims)
	_ = draw(&text_state, &prims, { 0, 10 }, 40, 0, "A")
	testing.expect_value(t, text_state.glyph_cache_count, glyph_count)
	testing.expect_value(t, prims.items[0].uv_rect.xy * f32(atlas.width_px), first_px)
}

@(test)
test_font_ids_after_unload_and_broken_files :: proc(t: ^testing.T) {
	state: State
	init(&state)
	defer shutdown(&state)
	first, ok := load(&state, ICONS_TTF)
	testing.expect(t, ok && first != DEFAULT && first != ICONS)
	icon := icon_str(.Close)
	testing.expect(t, measure(&state, 20, icon, first).x == measure(&state, 20, icon, ICONS).x)
	unload(&state, first)
	unload(&state, first) // Twice is harmless
	testing.expect(t, measure(&state, 20, icon, first).x == measure(&state, 20, icon, DEFAULT).x)
	second, _ := load(&state, DEFAULT_TTF)
	testing.expect(t, u8(second) == u8(first) && second != first)
	unload(&state, ICONS)
	testing.expect(t, measure(&state, 20, icon, ICONS).x > 0)

	// A file cut short is refused, and takes no slot.
	whole := DEFAULT_TTF
	for part in 0 ..< 400 {
		_, cut_ok := load(&state, whole[:len(whole) * part / 400])
		testing.expectf(t, !cut_ok, "%d/400 of a font was accepted", part)
	}
	room := 0
	for _ in 0 ..< FONT_COUNT_MAX {
		_ = load(&state, DEFAULT_TTF) or_break
		room += 1
	}
	testing.expect_value(t, room, FONT_COUNT_MAX - 3) // Two built in, one loaded above
}

// This once crashed: every change of alphabet takes more of the shaper's memory.
@(test)
test_text_that_changes_alphabet_all_the_time :: proc(t: ^testing.T) {
	state: State
	init(&state)
	defer shutdown(&state)
	text := strings.repeat("aП", SHAPE_CHUNK_BYTES, context.temp_allocator)
	width_px := measure(&state, 13, text).x
	testing.expect(t, width_px > measure(&state, 13, "aП").x * (SHAPE_CHUNK_BYTES - 1))
}

@(test)
test_font_fallback_chain_resolves_missing_glyphs :: proc(t: ^testing.T) {
	state: State
	init(&state)
	defer shutdown(&state)
	prims: base.Prim_Buffer
	base.prim_init(&prims, 64)
	defer base.prim_shutdown(&prims)

	mixed := fmt.tprintf("A%sB", icon_str(.Close))
	set_fallbacks(&state, DEFAULT, ICONS)

	run := shape_cached(&state, font_get(&state, DEFAULT), mixed)
	testing.expect_value(t, len(run.glyphs), 3)
	testing.expect_value(t, run.glyph_fonts[0], u8(DEFAULT))
	testing.expect_value(t, run.glyph_fonts[1], u8(ICONS))
	testing.expect_value(t, run.glyph_fonts[2], u8(DEFAULT))
	testing.expect(t, run.glyphs[1].id != 0)

	adv := draw(&state, &prims, { 0, 10 }, 16.0, 0xFFFFFFFF, mixed)
	testing.expect(t, adv > measure(&state, 16.0, "AB").x)
	testing.expect_value(t, prims.count, 3)
}
