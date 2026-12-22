package framework

import "core:c"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"

import kbts  "vendor:kb_text_shape"
import stbtt "vendor:stb/truetype"

// =================================================================================================
// Embedded IBM Plex Fonts (Read-Only .rdata) + Explicit Text_State & Shaped Atlas Cache
// =================================================================================================

// Built-in default IBM Plex fonts (immutable .rdata; any slot can be overridden in `text_init`).
FONT_SANS_400_TTF :: #load("fonts/ibm-plex-sans-latin-400.ttf")
FONT_SANS_500_TTF :: #load("fonts/ibm-plex-sans-latin-500.ttf")
FONT_SANS_600_TTF :: #load("fonts/ibm-plex-sans-latin-600.ttf")
FONT_MONO_400_TTF :: #load("fonts/ibm-plex-mono-latin-400.ttf")
FONT_MONO_500_TTF :: #load("fonts/ibm-plex-mono-latin-500.ttf")
FONT_MONO_600_TTF :: #load("fonts/ibm-plex-mono-latin-600.ttf")
// System UIcons (The Unlicense / Public Domain, 430 crisp 21x21 monochrome UI glyphs)
FONT_ICONS_TTF    :: #load("fonts/system-uicons.ttf")

GLYPH_CACHE_CAPACITY          :: 8192       // Power of 2 for bitmask probing
GLYPH_SCRATCH_MAX_PX          :: 256        // Single-glyph upload scratch (64 KB vs 4 MB full shadow)
TEXT_SHAPE_MEM_PER_FONT_BYTES :: 96 * 1024  // Fixed per-font kb_text_shape context arena
TEXT_FONT_TABLE_ARENA_BYTES   :: 256 * 1024 // Startup arena for lazy kbts.FontFromMemory
TEXT_RUN_CACHE_CAPACITY       :: 2048       // Entries per bank (power of 2); two banks -> 4096 total
TEXT_RUN_GLYPH_POOL_CAPACITY  :: 32768      // Font-unit shaped glyphs per bank
TEXT_RUN_BYTES_MAX            :: 16384      // Longest prefix of one run that gets shaped (half a bank)
TEXT_SHAPE_CHUNK_BYTES        :: 128        // Most text handed to kb_text_shape at once (see text_shape_chunk)
#assert((GLYPH_CACHE_CAPACITY & (GLYPH_CACHE_CAPACITY - 1)) == 0)
#assert((TEXT_RUN_CACHE_CAPACITY & (TEXT_RUN_CACHE_CAPACITY - 1)) == 0)
#assert(TEXT_RUN_BYTES_MAX * 2 <= TEXT_RUN_GLYPH_POOL_CAPACITY)
#assert(TEXT_RUN_BYTES_MAX <= int(max(u16))) // Shaped_Run_Entry.glyph_count is a u16

Font_Id :: enum u8 {
	Sans_400,
	Sans_500,
	Sans_600,
	Mono_400,
	Mono_500,
	Mono_600,
	Icons,
}

Text_Font :: struct {
	loaded:    bool,
	stb:       stbtt.fontinfo,
	kb:        kbts.font,
	shape_ctx: ^kbts.shape_context,
	ascent:    f32,
	descent:   f32,
	line_gap:  f32,
}

Glyph_Key :: struct {
	font_id:         Font_Id,
	subpixel_x:      u8,  // 0..3 -> 0.0, 0.25, 0.50, 0.75 px horizontal phase
	font_size_q4_px: u16, // round(font_size_px * 4) so 11.5 / 12.5 px stay exact
	glyph_index:     u16,
}

Glyph_Entry_Flag :: enum {
	Occupied,
}
Glyph_Entry_Flags :: bit_set[Glyph_Entry_Flag; u8]

Glyph_Entry :: struct {
	uv_rect:     [4]f32,
	key:         Glyph_Key,
	offset_x_px: i16,
	offset_y_px: i16,
	width_px:    u16,
	height_px:   u16,
	flags:       Glyph_Entry_Flags,
}
#assert(size_of(Glyph_Entry) == 32)

// Hot font-unit shaped glyph (8 bytes -> 8 glyphs per 64-byte cache line; reusable across sizes/DPI).
// Cold source byte offsets live in the parallel `Shaped_Run_Bank.glyph_bytes` slice so draw loops stay dense.
Shaped_Glyph :: struct {
	id:        u16,
	advance_x: i16,
	offset_x:  i16,
	offset_y:  i16,
}
#assert(size_of(Shaped_Glyph) == 8)

Shaped_Run_Key :: struct {
	hash_1:   u64,
	hash_2:   u64,
	byte_len: u32,
	font_id:  Font_Id,
}

// Packed 32-byte open-addressed entry (2 entries per 64-byte cache line, zero wasted padding).
Shaped_Run_Entry :: struct {
	hash_1:           u64,
	hash_2:           u64,
	byte_len:         u32,
	glyph_offset:     u32,
	total_advance_fu: i32,
	glyph_count:      u16,
	font_id:          Font_Id,
	occupied:         bool,
}
#assert(size_of(Shaped_Run_Entry) == 32)

// One generation of shaped runs: an open-addressed table plus the glyph pool its entries point into.
// NOTE(garbu): two banks instead of one table that is wiped when full. A full wipe re-shapes every
// visible string in the same frame (a spike); here the full bank becomes the old one, and whatever is
// still on screen is copied over on its next lookup without shaping again.
Shaped_Run_Bank :: struct {
	entries:     []Shaped_Run_Entry,
	entry_count: int,
	glyphs:      []Shaped_Glyph,
	glyph_bytes: []u32, // Parallel cold array: UTF-8 source byte offset per glyph
	glyph_used:  int,
}

// View into a bank. Stays valid across one bank swap, so a caller can hold two runs at the same time.
Shaped_Run :: struct {
	glyphs:           []Shaped_Glyph,
	glyph_bytes:      []u32,
	total_advance_fu: i32,
}

// Explicit per-context text shaper & glyph atlas state (startup-allocated slices -> stack-safe, 0 globals).
Text_State :: struct {
	allocator:         mem.Allocator,
	rhi:               ^RHI_State,
	font_table_mem:    []byte,
	font_table_arena:  mem.Arena,
	font_table_alloc:  mem.Allocator,
	shape_memory:      []byte,
	fonts:             [Font_Id]Text_Font,
	font_blobs:        [Font_Id][]byte,

	atlas_packer:      Atlas_Packer,
	atlas_generation:  u32, // Bumped on every atlas reset: UVs emitted before the bump are stale
	glyph_cache:       []Glyph_Entry,
	glyph_cache_count: int,
	glyph_scratch:     []u8,

	run_banks:         [2]Shaped_Run_Bank,
	run_bank_live:     int,
}

text_init :: proc(
	state:        ^Text_State,
	rhi:          ^RHI_State = nil,
	custom_blobs: [Font_Id][]byte = {},
	allocator:    mem.Allocator = context.allocator,
) {
	assert(state != nil)
	state^ = {}
	state.allocator = allocator
	state.rhi       = rhi

	state.font_table_mem = make([]byte, TEXT_FONT_TABLE_ARENA_BYTES, allocator)
	mem.arena_init(&state.font_table_arena, state.font_table_mem)
	state.font_table_alloc = mem.arena_allocator(&state.font_table_arena)

	state.shape_memory    = make([]byte, len(Font_Id) * TEXT_SHAPE_MEM_PER_FONT_BYTES, allocator)
	state.glyph_cache     = make([]Glyph_Entry, GLYPH_CACHE_CAPACITY, allocator)
	state.glyph_scratch   = make([]u8, GLYPH_SCRATCH_MAX_PX * GLYPH_SCRATCH_MAX_PX, allocator)
	for &bank in state.run_banks {
		bank.entries     = make([]Shaped_Run_Entry, TEXT_RUN_CACHE_CAPACITY, allocator)
		bank.glyphs      = make([]Shaped_Glyph, TEXT_RUN_GLYPH_POOL_CAPACITY, allocator)
		bank.glyph_bytes = make([]u32, TEXT_RUN_GLYPH_POOL_CAPACITY, allocator)
	}

	defaults := [Font_Id][]byte{
		.Sans_400 = FONT_SANS_400_TTF,
		.Sans_500 = FONT_SANS_500_TTF,
		.Sans_600 = FONT_SANS_600_TTF,
		.Mono_400 = FONT_MONO_400_TTF,
		.Mono_500 = FONT_MONO_500_TTF,
		.Mono_600 = FONT_MONO_600_TTF,
		.Icons    = FONT_ICONS_TTF,
	}
	for id in Font_Id {
		state.font_blobs[id] = custom_blobs[id] if len(custom_blobs[id]) > 0 else defaults[id]
	}

	text_reset_glyph_atlas(state)
}

text_shutdown :: proc(state: ^Text_State) {
	assert(state != nil)
	for &bank in state.run_banks {
		delete(bank.glyph_bytes, state.allocator)
		delete(bank.glyphs, state.allocator)
		delete(bank.entries, state.allocator)
	}
	delete(state.glyph_scratch, state.allocator)
	delete(state.glyph_cache, state.allocator)
	delete(state.shape_memory, state.allocator)
	delete(state.font_table_mem, state.allocator)
	state^ = {}
}

text_reset_glyph_atlas :: proc(state: ^Text_State) {
	assert(state != nil)
	state.atlas_packer = Atlas_Packer{
		width_px  = GLYPH_ATLAS_SIZE_PX,
		height_px = GLYPH_ATLAS_SIZE_PX,
	}
	mem.zero_slice(state.glyph_cache)
	state.glyph_cache_count  = 0
	state.atlas_generation  += 1
}

@(require_results)
text_run_cache_count :: proc(state: ^Text_State) -> int {
	return state.run_banks[0].entry_count + state.run_banks[1].entry_count
}

text_begin_frame :: proc(state: ^Text_State) {
	assert(state != nil)
	if state.atlas_packer.next_y_px > (GLYPH_ATLAS_SIZE_PX * 7) / 8 ||
	   state.glyph_cache_count >= (GLYPH_CACHE_CAPACITY * 3) / 4 {
		text_reset_glyph_atlas(state)
	}
}

// Lazily initializes a font out of pre-allocated startup arenas (0 frame heap allocs, fast startup).
@(private = "file")
text_ensure_font :: proc(state: ^Text_State, font_id: Font_Id) -> ^Text_Font {
	font := &state.fonts[font_id]
	if font.loaded do return font

	blob := state.font_blobs[font_id]

	stb_ok := stbtt.InitFont(&font.stb, raw_data(blob), 0)
	assert(stb_ok != false)

	ascent, descent, line_gap: c.int
	stbtt.GetFontVMetrics(&font.stb, &ascent, &descent, &line_gap)
	font.ascent   = f32(ascent)
	font.descent  = f32(descent)
	font.line_gap = f32(line_gap)

	font.kb = kbts.FontFromMemory(
		blob, 0,
		kbts.AllocatorFromOdinAllocator(&state.font_table_alloc),
	)
	assert(kbts.FontIsValid(&font.kb) != false)

	text_place_shape_context(state, font, font_id)

	font.loaded = true
	return font
}

@(private = "file")
text_place_shape_context :: proc(state: ^Text_State, font: ^Text_Font, font_id: Font_Id) {
	offset    := int(font_id) * TEXT_SHAPE_MEM_PER_FONT_BYTES
	mem_slice := state.shape_memory[offset : offset + TEXT_SHAPE_MEM_PER_FONT_BYTES]
	font.shape_ctx = kbts.PlaceShapeContextFixedMemory(mem_slice)
	assert(font.shape_ctx != nil)
	_ = kbts.ShapePushFont(font.shape_ctx, &font.kb)
}

@(private = "file")
text_run_key :: proc(font_id: Font_Id, text: string) -> Shaped_Run_Key {
	// Dual 64-bit hash (FNV-1a + DJB2-xor) makes accidental collisions practically impossible.
	hash_1: u64 = 0xcbf29ce484222325 ~ u64(font_id)
	hash_2: u64 = 0x517cc1b727220a95 ~ (u64(font_id) << 7)
	for byte_idx in 0 ..< len(text) {
		ch_byte := u64(text[byte_idx])
		hash_1   = (hash_1 ~ ch_byte) * 0x100000001b3
		hash_2   = ((hash_2 << 5) + hash_2) ~ (ch_byte * 0x9e3779b97f4a7c15)
	}
	return Shaped_Run_Key{
		hash_1   = hash_1,
		hash_2   = hash_2,
		byte_len = u32(len(text)),
		font_id  = font_id,
	}
}

@(private = "file")
text_run_matches_key :: proc(entry: ^Shaped_Run_Entry, key: Shaped_Run_Key) -> bool {
	return entry.hash_1 == key.hash_1 &&
	       entry.hash_2 == key.hash_2 &&
	       entry.byte_len == key.byte_len &&
	       entry.font_id == key.font_id
}

@(private = "file")
text_run_bank_find :: proc(bank: ^Shaped_Run_Bank, key: Shaped_Run_Key) -> ^Shaped_Run_Entry {
	mask := u64(TEXT_RUN_CACHE_CAPACITY - 1)
	slot := (key.hash_1 ~ (key.hash_2 >> 17)) & mask
	for _ in 0 ..< TEXT_RUN_CACHE_CAPACITY {
		entry := &bank.entries[slot]
		if !entry.occupied do return nil
		if text_run_matches_key(entry, key) do return entry
		slot = (slot + 1) & mask
	}
	return nil
}

@(private = "file")
text_run_bank_insert :: proc(bank: ^Shaped_Run_Bank, key: Shaped_Run_Key, glyph_start: int, total_advance_fu: i32) {
	assert(bank.entry_count < TEXT_RUN_CACHE_CAPACITY)
	mask := u64(TEXT_RUN_CACHE_CAPACITY - 1)
	slot := (key.hash_1 ~ (key.hash_2 >> 17)) & mask
	for _ in 0 ..< TEXT_RUN_CACHE_CAPACITY {
		if !bank.entries[slot].occupied do break
		slot = (slot + 1) & mask
	}
	bank.entries[slot] = Shaped_Run_Entry{
		hash_1           = key.hash_1,
		hash_2           = key.hash_2,
		byte_len         = key.byte_len,
		glyph_offset     = u32(glyph_start),
		total_advance_fu = total_advance_fu,
		glyph_count      = u16(bank.glyph_used - glyph_start),
		font_id          = key.font_id,
		occupied         = true,
	}
	bank.entry_count += 1
}

@(private = "file")
text_run_view :: proc(bank: ^Shaped_Run_Bank, glyph_start, glyph_count: int, total_advance_fu: i32) -> Shaped_Run {
	return Shaped_Run{
		glyphs           = bank.glyphs[glyph_start:][:glyph_count],
		glyph_bytes      = bank.glyph_bytes[glyph_start:][:glyph_count],
		total_advance_fu = total_advance_fu,
	}
}

@(private = "file")
text_run_push_glyph :: proc(bank: ^Shaped_Run_Bank, glyph: Shaped_Glyph, source_byte: int) {
	if bank.glyph_used >= len(bank.glyphs) do return
	bank.glyphs[bank.glyph_used]      = glyph
	bank.glyph_bytes[bank.glyph_used] = u32(source_byte)
	bank.glyph_used += 1
}

// End of the chunk starting at `start`: after the last space that fits, or at a rune boundary when
// there is none. Kerning only gets lost between the two sides of a cut, so cut at a space if possible.
@(private, require_results)
text_chunk_end :: proc(text: string, start: int) -> int {
	end := min(start + TEXT_SHAPE_CHUNK_BYTES, len(text))
	if end == len(text) do return end
	for cut := end; cut > start; cut -= 1 {
		if text[cut - 1] == ' ' do return cut
	}
	for cut := end; cut > start; cut -= 1 {
		if text[cut] & 0xC0 != 0x80 do return cut
	}
	return end // Not UTF-8: any cut is as good as another
}

// Shapes text[start:end] into `bank` and returns its advance in font units.
// NOTE(garbu): the shaper works out of fixed memory, and a whole long line (~250 characters) does not
// fit. An out-of-memory error also sticks to the context, so on failure the context is rebuilt and the
// chunk falls back to one glyph per rune: no kerning, but the text is still there.
@(private = "file")
text_shape_chunk :: proc(
	state:      ^Text_State,
	bank:       ^Shaped_Run_Bank,
	font:       ^Text_Font,
	font_id:    Font_Id,
	text:       string,
	start, end: int,
) -> (advance_fu: i32) {
	glyph_start := bank.glyph_used

	kbts.ShapeBegin(font.shape_ctx, .KBTS_DIRECTION_LTR, .DONT_KNOW)
	kbts.ShapeUtf8(font.shape_ctx, text[start:end], .SOURCE_INDEX)
	kbts.ShapeEnd(font.shape_ctx)
	if kbts.ShapeError(font.shape_ctx) == .NONE {
		for run in kbts.ShapeRun(font.shape_ctx) {
			run := run
			for shaped in kbts.GlyphIteratorNext(&run.Glyphs) {
				source_byte := start
				cp: kbts.shape_codepoint
				if kbts.ShapeGetShapeCodepoint(font.shape_ctx, shaped.UserIdOrCodepointIndex, &cp) {
					source_byte = clamp(start + int(cp.UserId), start, end)
				}
				text_run_push_glyph(bank, Shaped_Glyph{
					id        = shaped.Id,
					advance_x = i16(shaped.AdvanceX),
					offset_x  = i16(shaped.OffsetX),
					offset_y  = i16(shaped.OffsetY),
				}, source_byte)
				advance_fu += i32(shaped.AdvanceX)
			}
		}
	}
	if kbts.ShapeError(font.shape_ctx) == .NONE do return advance_fu

	text_place_shape_context(state, font, font_id)
	bank.glyph_used = glyph_start
	advance_fu      = 0
	for ch, rune_offset in text[start:end] {
		glyph_id := stbtt.FindGlyphIndex(&font.stb, ch)
		advance, left_bearing: c.int
		stbtt.GetGlyphHMetrics(&font.stb, glyph_id, &advance, &left_bearing)
		text_run_push_glyph(bank, Shaped_Glyph{ id = u16(glyph_id), advance_x = i16(advance) }, start + rune_offset)
		advance_fu += i32(advance)
	}
	return advance_fu
}

@(private = "file")
text_shape_cached :: proc(
	state:   ^Text_State,
	font:    ^Text_Font,
	font_id: Font_Id,
	text:    string,
) -> Shaped_Run {
	key  := text_run_key(font_id, text)
	live := &state.run_banks[state.run_bank_live]
	if hit := text_run_bank_find(live, key); hit != nil {
		return text_run_view(live, int(hit.glyph_offset), int(hit.glyph_count), hit.total_advance_fu)
	}

	// Past TEXT_RUN_BYTES_MAX the tail is not shaped (nothing on screen is that wide). Cut at a rune.
	shape_len := len(text)
	if shape_len > TEXT_RUN_BYTES_MAX {
		shape_len = TEXT_RUN_BYTES_MAX
		for shape_len > 0 && text[shape_len] & 0xC0 == 0x80 do shape_len -= 1
	}

	old     := &state.run_banks[1 - state.run_bank_live]
	old_hit := text_run_bank_find(old, key)
	if live.entry_count >= (TEXT_RUN_CACHE_CAPACITY * 3) / 4 || live.glyph_used + shape_len + 16 > len(live.glyphs) {
		mem.zero_slice(old.entries)
		old.entry_count     = 0
		old.glyph_used      = 0
		state.run_bank_live = 1 - state.run_bank_live
		live, old           = old, live
		old_hit             = nil // It was in the bank that just got cleared
	}

	glyph_start      := live.glyph_used
	total_advance_fu := i32(0)
	if old_hit != nil {
		count := int(old_hit.glyph_count)
		from  := int(old_hit.glyph_offset)
		copy(live.glyphs[glyph_start:], old.glyphs[from:][:count])
		copy(live.glyph_bytes[glyph_start:], old.glyph_bytes[from:][:count])
		live.glyph_used += count
		total_advance_fu = old_hit.total_advance_fu
	} else {
		for start := 0; start < shape_len; {
			end := text_chunk_end(text[:shape_len], start)
			total_advance_fu += text_shape_chunk(state, live, font, font_id, text, start, end)
			start = end
		}
	}
	text_run_bank_insert(live, key, glyph_start, total_advance_fu)
	return text_run_view(live, glyph_start, live.glyph_used - glyph_start, total_advance_fu)
}

glyph_key_hash :: proc(key: Glyph_Key) -> u64 {
	hash_val := u64(key.glyph_index)
	hash_val |= u64(key.font_size_q4_px) << 16
	hash_val |= u64(key.subpixel_x)      << 32
	hash_val |= u64(key.font_id)         << 40
	hash_val  = (hash_val ~ (hash_val >> 30)) * 0xbf58476d1ce4e5b9
	hash_val  = (hash_val ~ (hash_val >> 27)) * 0x94d049bb133111eb
	return hash_val ~ (hash_val >> 31)
}

@(private = "file")
glyph_cache_get_or_rasterize :: proc(
	state: ^Text_State,
	font:  ^stbtt.fontinfo,
	key:   Glyph_Key,
	scale: f32,
) -> ^Glyph_Entry {
	mask := u64(GLYPH_CACHE_CAPACITY - 1)
	slot := glyph_key_hash(key) & mask

	for _ in 0 ..< GLYPH_CACHE_CAPACITY {
		entry := &state.glyph_cache[slot]

		if .Occupied not_in entry.flags {
			// Guard against table saturation if many tiny glyphs are rasterized inside one frame.
			if state.glyph_cache_count >= (GLYPH_CACHE_CAPACITY * 3) / 4 {
				text_reset_glyph_atlas(state)
				slot  = glyph_key_hash(key) & mask
				entry = &state.glyph_cache[slot]
			}

			shift_x_px := f32(key.subpixel_x) * 0.25
			box_x0, box_y0, box_x1, box_y1: c.int
			stbtt.GetGlyphBitmapBoxSubpixel(
				font, c.int(key.glyph_index),
				scale, scale, shift_x_px, 0,
				&box_x0, &box_y0, &box_x1, &box_y1,
			)

			glyph_width_px  := box_x1 - box_x0
			glyph_height_px := box_y1 - box_y0

			uv_rect: [4]f32
			if glyph_width_px > 0 && glyph_height_px > 0 {
				// +1 px zeroed gutter prevents neighboring atlas glyphs from bleeding into each other.
				upload_w_px := u16(glyph_width_px + 1)
				upload_h_px := u16(glyph_height_px + 1)
				if int(upload_w_px) > GLYPH_SCRATCH_MAX_PX || int(upload_h_px) > GLYPH_SCRATCH_MAX_PX {
					// Display text zoomed past the scratch size: leave a gap instead of taking the app down.
					entry^ = Glyph_Entry{ key = key, flags = { .Occupied } }
					state.glyph_cache_count += 1
					return entry
				}

				atlas_x_px, atlas_y_px, packed_ok := atlas_packer_alloc(&state.atlas_packer, upload_w_px, upload_h_px)
				if !packed_ok {
					text_reset_glyph_atlas(state)
					slot  = glyph_key_hash(key) & mask
					entry = &state.glyph_cache[slot]
					atlas_x_px, atlas_y_px, packed_ok = atlas_packer_alloc(&state.atlas_packer, upload_w_px, upload_h_px)
					assert(packed_ok, "single glyph larger than entire atlas")
				}

				pitch := int(upload_w_px)
				mem.zero(&state.glyph_scratch[0], pitch * int(upload_h_px))
				stbtt.MakeGlyphBitmapSubpixel(
					font, &state.glyph_scratch[0],
					glyph_width_px, glyph_height_px, c.int(pitch),
					scale, scale, shift_x_px, 0,
					c.int(key.glyph_index),
				)

				if state.rhi != nil {
					rhi_glyph_atlas_upload_rect(
						state.rhi,
						atlas_x_px, atlas_y_px, upload_w_px, upload_h_px,
						&state.glyph_scratch[0], u32(pitch),
					)
				}

				inv_atlas_size := 1.0 / f32(GLYPH_ATLAS_SIZE_PX)
				uv_rect = {
					f32(atlas_x_px) * inv_atlas_size,
					f32(atlas_y_px) * inv_atlas_size,
					f32(atlas_x_px + u16(glyph_width_px)) * inv_atlas_size,
					f32(atlas_y_px + u16(glyph_height_px)) * inv_atlas_size,
				}
			}

			entry^ = Glyph_Entry{
				uv_rect     = uv_rect,
				key         = key,
				offset_x_px = i16(box_x0),
				offset_y_px = i16(box_y0),
				width_px    = u16(max(glyph_width_px, 0)),
				height_px   = u16(max(glyph_height_px, 0)),
				flags       = { .Occupied },
			}
			state.glyph_cache_count += 1
			return entry
		}

		if entry.key == key {
			return entry
		}

		slot = (slot + 1) & mask
	}

	panic("glyph cache table full")
}

@(require_results)
text_measure :: proc(
	state:        ^Text_State,
	font_size_px: f32,
	text:         string,
	font_id:      Font_Id = .Sans_400,
) -> [2]f32 {
	if state == nil do return { 0, font_size_px }

	font           := text_ensure_font(state, font_id)
	scale          := stbtt.ScaleForMappingEmToPixels(&font.stb, font_size_px)
	line_height_px := (font.ascent - font.descent) * scale

	if len(text) == 0 {
		return { 0, line_height_px }
	}

	run := text_shape_cached(state, font, font_id, text)
	return { f32(run.total_advance_fu) * scale, line_height_px }
}

// O(glyphs) caret hit-test: maps a horizontal pixel offset to the nearest UTF-8 byte boundary
// using a single shaped-run lookup (zero prefix re-shaping, zero cache thrashing).
@(require_results)
text_byte_for_x :: proc(
	state:        ^Text_State,
	font_size_px: f32,
	text:         string,
	target_x_px:  f32,
	font_id:      Font_Id = .Sans_400,
) -> int {
	if state == nil || len(text) == 0 || target_x_px <= 0 do return 0

	font        := text_ensure_font(state, font_id)
	scale       := stbtt.ScaleForMappingEmToPixels(&font.stb, font_size_px)
	run         := text_shape_cached(state, font, font_id, text)

	pen_x_px := f32(0)
	for glyph, glyph_idx in run.glyphs {
		adv_px := f32(glyph.advance_x) * scale
		if target_x_px < pen_x_px + adv_px * 0.5 {
			return int(run.glyph_bytes[glyph_idx])
		}
		pen_x_px += adv_px
	}
	return len(text)
}

// Inverse of `text_byte_for_x`: caret x offset in physical px of byte `byte_pos`.
// NOTE(garbu): use this and not `text_measure(text[:byte_pos])`. The prefix is a new string at every
// caret position, so measuring it shapes the line again and adds one run-cache entry per keystroke.
@(require_results)
text_x_for_byte :: proc(
	state:        ^Text_State,
	font_size_px: f32,
	text:         string,
	byte_pos:     int,
	font_id:      Font_Id = .Sans_400,
) -> f32 {
	if state == nil || len(text) == 0 || byte_pos <= 0 do return 0

	font       := text_ensure_font(state, font_id)
	scale      := stbtt.ScaleForMappingEmToPixels(&font.stb, font_size_px)
	run        := text_shape_cached(state, font, font_id, text)
	advance_fu := i32(0)
	for glyph, glyph_idx in run.glyphs {
		if int(run.glyph_bytes[glyph_idx]) >= byte_pos do break
		advance_fu += i32(glyph.advance_x)
	}
	return f32(advance_fu) * scale
}

// O(glyphs) word-wrapping for a single hard line (no embedded '\n'): shapes once and splits on
// whitespace boundaries (falling back to rune boundaries for single words wider than avail_width_px).
@(require_results)
text_wrap_hard_line :: proc(
	state:          ^Text_State,
	font_size_px:   f32,
	hard_line:      string,
	avail_width_px: f32,
	font_id:        Font_Id,
	base_offset:    u32,
	out_spans:      []UI_Text_Line,
	char_only:      bool = false,
) -> (span_count: int, line_height_px: f32) {
	if state == nil || len(out_spans) == 0 do return 0, font_size_px

	font           := text_ensure_font(state, font_id)
	scale          := stbtt.ScaleForMappingEmToPixels(&font.stb, font_size_px)
	line_height_px  = (font.ascent - font.descent) * scale

	if len(hard_line) == 0 {
		out_spans[0] = UI_Text_Line{ start = base_offset, end = base_offset }
		return 1, line_height_px
	}

	run         := text_shape_cached(state, font, font_id, hard_line)
	glyphs      := run.glyphs
	glyph_bytes := run.glyph_bytes

	if len(glyphs) == 0 || f32(run.total_advance_fu) * scale <= avail_width_px {
		out_spans[0] = UI_Text_Line{ start = base_offset, end = base_offset + u32(len(hard_line)) }
		return 1, line_height_px
	}

	line_start_glyph    := 0
	line_start_byte     := u32(0)
	line_width_px       := f32(0)
	has_word_break      := false
	prev_was_space      := false
	break_word_end_byte := u32(0)
	break_next_glyph    := 0
	glyph_idx           := 0

	max_steps := len(glyphs) * 2 + 4
	for _ in 0 ..< max_steps {
		if glyph_idx >= len(glyphs) || span_count >= len(out_spans) do break

		byte_pos := int(glyph_bytes[glyph_idx])
		is_space := !char_only && byte_pos < len(hard_line) && (hard_line[byte_pos] == ' ' || hard_line[byte_pos] == '\t')
		adv_px   := f32(glyphs[glyph_idx].advance_x) * scale

		if !is_space && line_width_px + adv_px > avail_width_px && glyph_idx > line_start_glyph {
			if has_word_break {
				out_spans[span_count] = UI_Text_Line{
					start = base_offset + line_start_byte,
					end   = base_offset + break_word_end_byte,
				}
				span_count += 1

				next_glyph := break_next_glyph
				for next_glyph < len(glyphs) {
					next_byte := int(glyph_bytes[next_glyph])
					if next_byte >= len(hard_line) || (hard_line[next_byte] != ' ' && hard_line[next_byte] != '\t') {
						break
					}
					next_glyph += 1
				}
				line_start_glyph = next_glyph
				glyph_idx        = next_glyph
				line_start_byte  = glyph_bytes[next_glyph] if next_glyph < len(glyphs) else u32(len(hard_line))
			} else {
				// Long single word or char-wrap -> break right before current glyph.
				cut_byte := u32(byte_pos)
				if cut_byte <= line_start_byte {
					glyph_idx += 1
					cut_byte   = glyph_bytes[glyph_idx] if glyph_idx < len(glyphs) else u32(len(hard_line))
				}
				out_spans[span_count] = UI_Text_Line{
					start = base_offset + line_start_byte,
					end   = base_offset + cut_byte,
				}
				span_count       += 1
				line_start_glyph  = glyph_idx
				line_start_byte   = cut_byte
			}

			line_width_px       = 0
			has_word_break      = false
			prev_was_space      = false
			break_word_end_byte = 0
			break_next_glyph    = line_start_glyph
			continue
		}

		line_width_px += adv_px
		if is_space {
			if !prev_was_space && u32(byte_pos) > line_start_byte {
				has_word_break      = true
				break_word_end_byte = u32(byte_pos)
			}
			break_next_glyph = glyph_idx + 1
			prev_was_space   = true
		} else {
			prev_was_space = false
		}
		glyph_idx += 1
	}

	if line_start_glyph < len(glyphs) && span_count < len(out_spans) {
		out_spans[span_count] = UI_Text_Line{
			start = base_offset + line_start_byte,
			end   = base_offset + u32(len(hard_line)),
		}
		span_count += 1
	}

	return span_count, line_height_px
}

@(private = "file")
text_emit_glyphs :: proc(
	state:           ^Text_State,
	prims:           ^Prim_Buffer,
	font:            ^Text_Font,
	font_id:         Font_Id,
	glyphs:          []Shaped_Glyph,
	start_x_px:      f32,
	baseline_y_px:   f32,
	scale:           f32,
	font_size_q4_px: u16,
	color:           Color_Rgba8_Packed,
	clip_px:         [4]f32,
) -> f32 {
	// Cull against the clip before touching the atlas: a long line in a narrow pane would otherwise
	// rasterize, upload and draw glyphs nobody sees. One em of slack covers bearings and accents.
	has_clip := clip_px.z > clip_px.x && clip_px.w > clip_px.y
	slack_px := f32(font_size_q4_px) * 0.25
	is_above := has_clip && baseline_y_px + slack_px < clip_px.y
	is_below := has_clip && baseline_y_px - slack_px * 1.5 > clip_px.w

	pen_x_px := start_x_px
	for shaped in glyphs {
		glyph_x_px := pen_x_px + f32(shaped.offset_x) * scale
		if is_above || is_below || (has_clip && (glyph_x_px + slack_px < clip_px.x || glyph_x_px - slack_px > clip_px.z)) {
			pen_x_px += f32(shaped.advance_x) * scale
			continue
		}
		glyph_y_px := baseline_y_px - f32(shaped.offset_y) * scale // TrueType Y-up -> screen Y-down

		glyph_x_q4 := math.floor(glyph_x_px * 4.0 + 0.5)
		subpixel_x := u8(i32(glyph_x_q4) & 3)
		base_x_px  := math.floor(glyph_x_q4 / 4.0)

		key := Glyph_Key{
			font_id         = font_id,
			subpixel_x      = subpixel_x,
			font_size_q4_px = font_size_q4_px,
			glyph_index     = shaped.id,
		}
		entry := glyph_cache_get_or_rasterize(state, &font.stb, key, scale)
		if entry.width_px > 0 && entry.height_px > 0 {
			prim_push(prims, Primitive_Instance{
				pos_px     = { base_x_px + f32(entry.offset_x_px), math.round(glyph_y_px) + f32(entry.offset_y_px) },
				size_px    = { f32(entry.width_px), f32(entry.height_px) },
				clip_px    = clip_px,
				uv_rect    = entry.uv_rect,
				fill_color = color,
				kind       = .Glyph,
			})
		}

		pen_x_px += f32(shaped.advance_x) * scale
	}
	return pen_x_px
}

// Draws shaped text and returns its horizontal advance in physical px (eliminates redundant text_measure calls).
text_draw :: proc(
	state:        ^Text_State,
	prims:        ^Prim_Buffer,
	pos_px:       [2]f32,
	font_size_px: f32,
	color:        Color_Rgba8_Packed,
	text:         string,
	clip_px:      [4]f32  = {},
	font_id:      Font_Id = .Sans_400,
) -> (advance_x_px: f32) {
	if state == nil || prims == nil || len(text) == 0 do return 0

	font            := text_ensure_font(state, font_id)
	scale           := stbtt.ScaleForMappingEmToPixels(&font.stb, font_size_px) // Matches CSS font-size
	baseline_y_px   := math.round(pos_px.y + font.ascent * scale)
	run             := text_shape_cached(state, font, font_id, text)
	font_size_q4_px := u16(math.round(font_size_px * 4.0))

	end_x_px := text_emit_glyphs(state, prims, font, font_id, run.glyphs, pos_px.x, baseline_y_px, scale, font_size_q4_px, color, clip_px)
	return end_x_px - pos_px.x
}

// O(glyphs) ellipsized text drawing reusing the already-shaped run (zero prefix re-shaping / cache thrash).
text_draw_ellipsis :: proc(
	state:          ^Text_State,
	prims:          ^Prim_Buffer,
	pos_px:         [2]f32,
	avail_width_px: f32,
	font_size_px:   f32,
	color:          Color_Rgba8_Packed,
	text:           string,
	clip_px:        [4]f32  = {},
	font_id:        Font_Id = .Sans_400,
	middle:         bool    = false,
) {
	if state == nil || prims == nil || len(text) == 0 || avail_width_px <= 0 do return

	ELLIPSIS_STR :: "..."
	font            := text_ensure_font(state, font_id)
	scale           := stbtt.ScaleForMappingEmToPixels(&font.stb, font_size_px)
	baseline_y_px   := math.round(pos_px.y + font.ascent * scale)
	font_size_q4_px := u16(math.round(font_size_px * 4.0))

	// Both views stay valid even if the second lookup swaps banks (see Shaped_Run_Bank).
	run          := text_shape_cached(state, font, font_id, text)
	ell_run      := text_shape_cached(state, font, font_id, ELLIPSIS_STR)
	glyphs       := run.glyphs
	ell_glyphs   := ell_run.glyphs
	ell_width_px := f32(ell_run.total_advance_fu) * scale

	if avail_width_px <= ell_width_px {
		_ = text_emit_glyphs(state, prims, font, font_id, ell_glyphs, pos_px.x, baseline_y_px, scale, font_size_q4_px, color, clip_px)
		return
	}

	budget_px := avail_width_px - ell_width_px
	if !middle {
		fit_count := 0
		used_px   := f32(0)
		for fit_count < len(glyphs) {
			next_adv_px := f32(glyphs[fit_count].advance_x) * scale
			if used_px + next_adv_px > budget_px do break
			used_px   += next_adv_px
			fit_count += 1
		}
		pen_x_px := text_emit_glyphs(state, prims, font, font_id, glyphs[:fit_count], pos_px.x, baseline_y_px, scale, font_size_q4_px, color, clip_px)
		_ = text_emit_glyphs(state, prims, font, font_id, ell_glyphs, pen_x_px, baseline_y_px, scale, font_size_q4_px, color, clip_px)
	} else {
		half_budget_px := budget_px * 0.5
		head_count := 0
		head_px    := f32(0)
		for head_count < len(glyphs) {
			next_adv_px := f32(glyphs[head_count].advance_x) * scale
			if head_px + next_adv_px > half_budget_px do break
			head_px    += next_adv_px
			head_count += 1
		}
		tail_start := len(glyphs)
		tail_px    := f32(0)
		for tail_start > head_count {
			prev_adv_px := f32(glyphs[tail_start - 1].advance_x) * scale
			if tail_px + prev_adv_px > half_budget_px do break
			tail_px    += prev_adv_px
			tail_start -= 1
		}
		pen_x_px := text_emit_glyphs(state, prims, font, font_id, glyphs[:head_count], pos_px.x, baseline_y_px, scale, font_size_q4_px, color, clip_px)
		pen_x_px  = text_emit_glyphs(state, prims, font, font_id, ell_glyphs, pen_x_px, baseline_y_px, scale, font_size_q4_px, color, clip_px)
		_ = text_emit_glyphs(state, prims, font, font_id, glyphs[tail_start:], pen_x_px, baseline_y_px, scale, font_size_q4_px, color, clip_px)
	}
}

@(test)
test_text_state_isolated_byte_hit_and_word_wrap :: proc(testing_ctx: ^testing.T) {
	text_state: Text_State
	text_init(&text_state)
	defer text_shutdown(&text_state)

	// 1. O(glyphs) hit-testing with multi-byte UTF-8 matches exact byte boundaries
	sample := "ab\u00e9cd" // 'a'(0), 'b'(1), 'é'(2..4), 'c'(4), 'd'(5)
	full_w := text_measure(&text_state, 14.0, sample, .Mono_400).x
	testing.expect(testing_ctx, full_w > 0)
	testing.expect_value(testing_ctx, text_byte_for_x(&text_state, 14.0, sample, 0.0, .Mono_400), 0)
	testing.expect_value(testing_ctx, text_byte_for_x(&text_state, 14.0, sample, full_w + 20.0, .Mono_400), len(sample))
	mid_byte := text_byte_for_x(&text_state, 14.0, sample, full_w * 0.5, .Mono_400)
	testing.expect(testing_ctx, mid_byte == 2 || mid_byte == 4, "caret hit must land on valid UTF-8 boundary")

	// 2. O(glyphs) word-wrapping splits cleanly on whitespace and long words
	paragraph := "alpha beta gamma delta"
	spans: [16]UI_Text_Line
	word_w := text_measure(&text_state, 14.0, "alpha beta", .Mono_400).x + 2.0
	span_count, line_h := text_wrap_hard_line(&text_state, 14.0, paragraph, word_w, .Mono_400, 0, spans[:])
	testing.expect(testing_ctx, line_h > 0)
	testing.expect(testing_ctx, span_count >= 2, "paragraph should wrap onto at least 2 lines")
	testing.expect_value(testing_ctx, paragraph[spans[0].start:spans[0].end], "alpha beta")
}

@(test)
test_text_long_lines_shape_in_chunks :: proc(testing_ctx: ^testing.T) {
	text_state: Text_State
	text_init(&text_state)
	defer text_shutdown(&text_state)

	// A line far past what the shaper's fixed memory takes at once, for every embedded font.
	LONG_BYTES :: 40_000
	long_line := make([]u8, LONG_BYTES)
	defer delete(long_line)
	for &ch, byte_idx in long_line do ch = ' ' if byte_idx % 9 == 8 else 'a' + u8(byte_idx % 26)
	for font_id in Font_Id {
		for byte_len in ([?]int{ 127, 128, 129, 255, 256, 257, 1000, 5000, LONG_BYTES }) {
			width_px := text_measure(&text_state, 13.0, string(long_line[:byte_len]), font_id).x
			testing.expectf(testing_ctx, width_px > 0, "%v bytes in %v has no width", byte_len, font_id)
		}
	}

	// Mono: every glyph has the same advance, so chunking must not change the width of a line.
	one_px   := text_measure(&text_state, 13.0, "a", .Mono_400).x
	width_px := text_measure(&text_state, 13.0, string(long_line[:1000]), .Mono_400).x
	testing.expect(testing_ctx, abs(width_px - one_px * 1000) < 0.5, "chunked mono line has the wrong width")

	// Source offsets stay line-relative past the first chunk, both ways.
	line := string(long_line[:1000])
	for byte_pos in ([?]int{ 0, 1, 127, 128, 129, 400, 999, 1000 }) {
		x_px := text_x_for_byte(&text_state, 13.0, line, byte_pos, .Mono_400)
		testing.expect(testing_ctx, abs(x_px - one_px * f32(byte_pos)) < 0.5, "caret x drifted across a chunk")
		testing.expect_value(testing_ctx, text_byte_for_x(&text_state, 13.0, line, x_px, .Mono_400), byte_pos)
	}

	// A chunk never cuts a rune in half, with or without a space to cut at.
	accents := strings.repeat("\u00e9", 200)
	defer delete(accents)
	chunk_count := 0
	for start := 0; start < len(accents); chunk_count += 1 {
		end := text_chunk_end(accents, start)
		testing.expect(testing_ctx, end > start && end - start <= TEXT_SHAPE_CHUNK_BYTES)
		testing.expect(testing_ctx, end == len(accents) || accents[end] & 0xC0 != 0x80, "chunk cut a rune in half")
		start = end
	}
	testing.expect(testing_ctx, chunk_count >= 4)
}

@(test)
test_text_run_cache_swaps_banks_without_losing_live_runs :: proc(testing_ctx: ^testing.T) {
	text_state: Text_State
	text_init(&text_state)
	defer text_shutdown(&text_state)

	// Fill the cache many times over while one string is looked up all along, as a visible label is.
	expected_px := text_measure(&text_state, 13.0, "always visible", .Sans_400).x
	name_buf: [32]u8
	for name_idx in 0 ..< TEXT_RUN_CACHE_CAPACITY * 5 {
		name := fmt.bprintf(name_buf[:], "label %d", name_idx)
		testing.expect(testing_ctx, text_measure(&text_state, 13.0, name, .Sans_400).x > 0)
		testing.expect_value(testing_ctx, text_measure(&text_state, 13.0, "always visible", .Sans_400).x, expected_px)
	}
	testing.expect(testing_ctx, text_run_cache_count(&text_state) <= TEXT_RUN_CACHE_CAPACITY * 2)
}

@(test)
test_text_draw_culls_glyphs_outside_the_clip :: proc(testing_ctx: ^testing.T) {
	text_state: Text_State
	text_init(&text_state)
	defer text_shutdown(&text_state)
	prims: Prim_Buffer
	prim_init(&prims, 1024)
	defer prim_shutdown(&prims)

	line := strings.repeat("x", 600)
	defer delete(line)
	full_px := text_measure(&text_state, 13.0, line, .Mono_400).x
	advance := text_draw(&text_state, &prims, { 0, 10 }, 13.0, 0, line, { 0, 0, 100, 40 }, .Mono_400)
	testing.expect(testing_ctx, abs(advance - full_px) < 0.5, "culling must not change the advance")
	testing.expect(testing_ctx, prims.count > 5 && prims.count < 20, "only glyphs near the clip should be emitted")

	prim_reset(&prims)
	_ = text_draw(&text_state, &prims, { 0, 200 }, 13.0, 0, line, { 0, 0, 100, 40 }, .Mono_400)
	testing.expect_value(testing_ctx, prims.count, 0)
}
