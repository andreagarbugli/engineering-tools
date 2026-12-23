package font

import "core:c"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"

import kbts  "vendor:kb_text_shape"
import stbtt "vendor:stb/truetype"
import "../base"

// =================================================================================================
// Text: embedded IBM Plex fonts, shaping, glyph atlas
// =================================================================================================

// Any of them can be replaced in init().
SANS_400_TTF :: #load("fonts/ibm-plex-sans-latin-400.ttf")
SANS_500_TTF :: #load("fonts/ibm-plex-sans-latin-500.ttf")
SANS_600_TTF :: #load("fonts/ibm-plex-sans-latin-600.ttf")
MONO_400_TTF :: #load("fonts/ibm-plex-mono-latin-400.ttf")
MONO_500_TTF :: #load("fonts/ibm-plex-mono-latin-500.ttf")
MONO_600_TTF :: #load("fonts/ibm-plex-mono-latin-600.ttf")
ICONS_TTF    :: #load("fonts/system-uicons.ttf")

GLYPH_CACHE_CAPACITY     :: 8192       // Power of 2
GLYPH_SCRATCH_MAX_PX     :: 256        // Largest glyph
SHAPE_MEM_PER_FONT_BYTES :: 96 * 1024
FONT_TABLE_ARENA_BYTES   :: 256 * 1024
RUN_CACHE_CAPACITY       :: 2048       // Per bank, power of 2
RUN_GLYPH_POOL_CAPACITY  :: 32768      // Per bank
RUN_BYTES_MAX            :: 16384      // What is longer is not shaped
SHAPE_CHUNK_BYTES        :: 128        // See shape_chunk
#assert((GLYPH_CACHE_CAPACITY & (GLYPH_CACHE_CAPACITY - 1)) == 0)
#assert((RUN_CACHE_CAPACITY & (RUN_CACHE_CAPACITY - 1)) == 0)
#assert(RUN_BYTES_MAX * 2 <= RUN_GLYPH_POOL_CAPACITY)
#assert(RUN_BYTES_MAX <= int(max(u16))) // Shaped_Run_Entry.glyph_count is a u16
#assert(GLYPH_SCRATCH_MAX_PX <= int(base.GLYPH_ATLAS_SIZE_START_PX)) // An empty atlas takes any glyph

Id :: enum u8 {
	Sans_400,
	Sans_500,
	Sans_600,
	Mono_400,
	Mono_500,
	Mono_600,
	Icons,
}

// Bytes [start, end) of the whole text.
Line :: struct {
	start: u32,
	end:   u32,
}

Font :: struct {
	loaded:    bool,
	stb:       stbtt.fontinfo,
	kb:        kbts.font,
	shape_ctx: ^kbts.shape_context,
	ascent:    f32,
	descent:   f32,
	line_gap:  f32,
}

Glyph_Key :: struct {
	font_id:         Id,
	subpixel_x:      u8,  // Quarter pixels, 0 to 3
	font_size_q4_px: u16, // font_size_px * 4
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

// In font units, so it serves every size. 8 fit in a cache line; the byte offsets are in `glyph_bytes`.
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
	font_id:  Id,
}

// 32 bytes, 2 per cache line.
Shaped_Run_Entry :: struct {
	hash_1:           u64,
	hash_2:           u64,
	byte_len:         u32,
	glyph_offset:     u32,
	total_advance_fu: i32,
	glyph_count:      u16,
	font_id:          Id,
	occupied:         bool,
}
#assert(size_of(Shaped_Run_Entry) == 32)

// NOTE(garbu): two banks, not one that is wiped when full: that shapes every visible string again in one frame.
// Here the full bank becomes the old one, and what is still on screen is copied over when it is looked up.
Shaped_Run_Bank :: struct {
	entries:     []Shaped_Run_Entry,
	entry_count: int,
	glyphs:      []Shaped_Glyph,
	glyph_bytes: []u32, // Source byte of each glyph
	glyph_used:  int,
}

// Valid across one bank swap, so a caller can hold two.
Shaped_Run :: struct {
	glyphs:           []Shaped_Glyph,
	glyph_bytes:      []u32,
	total_advance_fu: i32,
}

// Where glyph pixels go. Keeps State free of gfx.State; both nil = nowhere (tests).
Glyph_Atlas_IO :: struct {
	user_data: rawptr,
	reserve:   proc(user_data: rawptr, size_px: u16) -> (actual_px: u16), // Keeps the pixels there are
	upload:    proc(user_data: rawptr, x_px, y_px, width_px, height_px: u16, pixels: [^]u8, row_pitch_bytes: u32),
}

State :: struct {
	allocator:         mem.Allocator,
	atlas_io:          Glyph_Atlas_IO,
	font_table_mem:    []byte,
	font_table_arena:  mem.Arena,
	font_table_alloc:  mem.Allocator,
	shape_memory:      []byte,
	fonts:             [Id]Font,
	font_blobs:        [Id][]byte,

	atlas_packer:      base.Atlas_Packer,
	atlas_generation:  u32, // Changed: UVs emitted before are stale
	glyph_cache:       []Glyph_Entry,
	glyph_cache_count: int,
	glyph_scratch:     []u8,

	run_banks:         [2]Shaped_Run_Bank,
	run_bank_live:     int,
}

init :: proc(
	state:        ^State,
	atlas_io:     Glyph_Atlas_IO = {},
	custom_blobs: [Id][]byte = {},
	allocator:    mem.Allocator = context.allocator,
) {
	assert(state != nil)
	assert((atlas_io.reserve == nil) == (atlas_io.upload == nil))
	state^ = {}
	state.allocator = allocator
	state.atlas_io  = atlas_io

	state.font_table_mem = make([]byte, FONT_TABLE_ARENA_BYTES, allocator)
	mem.arena_init(&state.font_table_arena, state.font_table_mem)
	state.font_table_alloc = mem.arena_allocator(&state.font_table_arena)

	state.shape_memory    = make([]byte, len(Id) * SHAPE_MEM_PER_FONT_BYTES, allocator)
	state.glyph_cache     = make([]Glyph_Entry, GLYPH_CACHE_CAPACITY, allocator)
	state.glyph_scratch   = make([]u8, GLYPH_SCRATCH_MAX_PX * GLYPH_SCRATCH_MAX_PX, allocator)
	for &bank in state.run_banks {
		bank.entries     = make([]Shaped_Run_Entry, RUN_CACHE_CAPACITY, allocator)
		bank.glyphs      = make([]Shaped_Glyph, RUN_GLYPH_POOL_CAPACITY, allocator)
		bank.glyph_bytes = make([]u32, RUN_GLYPH_POOL_CAPACITY, allocator)
	}

	defaults := [Id][]byte{
		.Sans_400 = SANS_400_TTF,
		.Sans_500 = SANS_500_TTF,
		.Sans_600 = SANS_600_TTF,
		.Mono_400 = MONO_400_TTF,
		.Mono_500 = MONO_500_TTF,
		.Mono_600 = MONO_600_TTF,
		.Icons    = ICONS_TTF,
	}
	for id in Id {
		state.font_blobs[id] = custom_blobs[id] if len(custom_blobs[id]) > 0 else defaults[id]
	}

	reset_glyph_atlas(state)
}

shutdown :: proc(state: ^State) {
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

// Glyphs are rasterized again as they are drawn.
reset_glyph_atlas :: proc(state: ^State) {
	assert(state != nil)
	size_px := max(state.atlas_packer.width_px, base.GLYPH_ATLAS_SIZE_START_PX)
	if state.atlas_io.reserve != nil do size_px = state.atlas_io.reserve(state.atlas_io.user_data, size_px) // Also after a lost device
	state.atlas_packer = base.Atlas_Packer{ width_px = size_px, height_px = size_px }
	mem.zero_slice(state.glyph_cache)
	state.glyph_cache_count  = 0
	state.atlas_generation  += 1
}

// False at the largest size. No glyph moves, only the UVs change.
@(private = "file", require_results)
grow_glyph_atlas :: proc(state: ^State) -> bool {
	size_px := state.atlas_packer.width_px * 2
	if size_px > base.GLYPH_ATLAS_SIZE_MAX_PX do return false
	if state.atlas_io.reserve != nil && state.atlas_io.reserve(state.atlas_io.user_data, size_px) < size_px do return false

	state.atlas_packer.width_px  = size_px
	state.atlas_packer.height_px = size_px
	for &entry in state.glyph_cache do entry.uv_rect *= 0.5
	state.atlas_generation += 1
	return true
}

@(require_results)
run_cache_count :: proc(state: ^State) -> int {
	return state.run_banks[0].entry_count + state.run_banks[1].entry_count
}

begin_frame :: proc(state: ^State) {
	assert(state != nil)
	is_full := int(state.atlas_packer.next_y_px) > (int(state.atlas_packer.height_px) * 7) / 8
	if is_full && grow_glyph_atlas(state) do is_full = false
	if is_full || state.glyph_cache_count >= (GLYPH_CACHE_CAPACITY * 3) / 4 {
		reset_glyph_atlas(state)
	}
}

// On first use, from memory reserved at startup.
@(private = "file")
ensure_font :: proc(state: ^State, font_id: Id) -> ^Font {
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

	place_shape_context(state, font, font_id)

	font.loaded = true
	return font
}

@(private = "file")
place_shape_context :: proc(state: ^State, font: ^Font, font_id: Id) {
	offset    := int(font_id) * SHAPE_MEM_PER_FONT_BYTES
	mem_slice := state.shape_memory[offset : offset + SHAPE_MEM_PER_FONT_BYTES]
	font.shape_ctx = kbts.PlaceShapeContextFixedMemory(mem_slice)
	assert(font.shape_ctx != nil)
	_ = kbts.ShapePushFont(font.shape_ctx, &font.kb)
}

@(private = "file")
run_key :: proc(font_id: Id, text: string) -> Shaped_Run_Key {
	// Two 64-bit hashes: collisions are practically impossible.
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
run_matches_key :: proc(entry: ^Shaped_Run_Entry, key: Shaped_Run_Key) -> bool {
	return entry.hash_1 == key.hash_1 &&
	       entry.hash_2 == key.hash_2 &&
	       entry.byte_len == key.byte_len &&
	       entry.font_id == key.font_id
}

@(private = "file")
run_bank_find :: proc(bank: ^Shaped_Run_Bank, key: Shaped_Run_Key) -> ^Shaped_Run_Entry {
	mask := u64(RUN_CACHE_CAPACITY - 1)
	slot := (key.hash_1 ~ (key.hash_2 >> 17)) & mask
	for _ in 0 ..< RUN_CACHE_CAPACITY {
		entry := &bank.entries[slot]
		if !entry.occupied do return nil
		if run_matches_key(entry, key) do return entry
		slot = (slot + 1) & mask
	}
	return nil
}

@(private = "file")
run_bank_insert :: proc(bank: ^Shaped_Run_Bank, key: Shaped_Run_Key, glyph_start: int, total_advance_fu: i32) {
	assert(bank.entry_count < RUN_CACHE_CAPACITY)
	mask := u64(RUN_CACHE_CAPACITY - 1)
	slot := (key.hash_1 ~ (key.hash_2 >> 17)) & mask
	for _ in 0 ..< RUN_CACHE_CAPACITY {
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
run_view :: proc(bank: ^Shaped_Run_Bank, glyph_start, glyph_count: int, total_advance_fu: i32) -> Shaped_Run {
	return Shaped_Run{
		glyphs           = bank.glyphs[glyph_start:][:glyph_count],
		glyph_bytes      = bank.glyph_bytes[glyph_start:][:glyph_count],
		total_advance_fu = total_advance_fu,
	}
}

@(private = "file")
run_push_glyph :: proc(bank: ^Shaped_Run_Bank, glyph: Shaped_Glyph, source_byte: int) {
	if bank.glyph_used >= len(bank.glyphs) do return
	bank.glyphs[bank.glyph_used]      = glyph
	bank.glyph_bytes[bank.glyph_used] = u32(source_byte)
	bank.glyph_used += 1
}

// After the last space that fits, else at a rune boundary. Kerning is only lost at the cut.
@(private, require_results)
chunk_end :: proc(text: string, start: int) -> int {
	end := min(start + SHAPE_CHUNK_BYTES, len(text))
	if end == len(text) do return end
	for cut := end; cut > start; cut -= 1 {
		if text[cut - 1] == ' ' do return cut
	}
	for cut := end; cut > start; cut -= 1 {
		if text[cut] & 0xC0 != 0x80 do return cut
	}
	return end // Not UTF-8: cut anywhere
}

// Returns the advance in font units.
// NOTE(garbu): the shaper has fixed memory, too little for a long line, and an error sticks to its context.
// So on failure the context is rebuilt and this chunk gets one glyph per rune: no kerning, but text.
@(private = "file")
shape_chunk :: proc(
	state:      ^State,
	bank:       ^Shaped_Run_Bank,
	font:       ^Font,
	font_id:    Id,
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
				run_push_glyph(bank, Shaped_Glyph{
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

	place_shape_context(state, font, font_id)
	bank.glyph_used = glyph_start
	advance_fu      = 0
	for ch, rune_offset in text[start:end] {
		glyph_id := stbtt.FindGlyphIndex(&font.stb, ch)
		advance, left_bearing: c.int
		stbtt.GetGlyphHMetrics(&font.stb, glyph_id, &advance, &left_bearing)
		run_push_glyph(bank, Shaped_Glyph{ id = u16(glyph_id), advance_x = i16(advance) }, start + rune_offset)
		advance_fu += i32(advance)
	}
	return advance_fu
}

@(private = "file")
shape_cached :: proc(
	state:   ^State,
	font:    ^Font,
	font_id: Id,
	text:    string,
) -> Shaped_Run {
	key  := run_key(font_id, text)
	live := &state.run_banks[state.run_bank_live]
	if hit := run_bank_find(live, key); hit != nil {
		return run_view(live, int(hit.glyph_offset), int(hit.glyph_count), hit.total_advance_fu)
	}

	// Nothing on screen is wider. Cut at a rune.
	shape_len := len(text)
	if shape_len > RUN_BYTES_MAX {
		shape_len = RUN_BYTES_MAX
		for shape_len > 0 && text[shape_len] & 0xC0 == 0x80 do shape_len -= 1
	}

	old     := &state.run_banks[1 - state.run_bank_live]
	old_hit := run_bank_find(old, key)
	if live.entry_count >= (RUN_CACHE_CAPACITY * 3) / 4 || live.glyph_used + shape_len + 16 > len(live.glyphs) {
		mem.zero_slice(old.entries)
		old.entry_count     = 0
		old.glyph_used      = 0
		state.run_bank_live = 1 - state.run_bank_live
		live, old           = old, live
		old_hit             = nil // It was in the bank just cleared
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
			end := chunk_end(text[:shape_len], start)
			total_advance_fu += shape_chunk(state, live, font, font_id, text, start, end)
			start = end
		}
	}
	run_bank_insert(live, key, glyph_start, total_advance_fu)
	return run_view(live, glyph_start, live.glyph_used - glyph_start, total_advance_fu)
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
	state: ^State,
	font:  ^stbtt.fontinfo,
	key:   Glyph_Key,
	scale: f32,
) -> ^Glyph_Entry {
	mask := u64(GLYPH_CACHE_CAPACITY - 1)
	slot := glyph_key_hash(key) & mask

	for _ in 0 ..< GLYPH_CACHE_CAPACITY {
		entry := &state.glyph_cache[slot]

		if .Occupied not_in entry.flags {
			// Many small glyphs in one frame could fill the table.
			if state.glyph_cache_count >= (GLYPH_CACHE_CAPACITY * 3) / 4 {
				reset_glyph_atlas(state)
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
				// 1 px of nothing, so neighbours do not bleed in.
				upload_w_px := u16(glyph_width_px + 1)
				upload_h_px := u16(glyph_height_px + 1)
				if int(upload_w_px) > GLYPH_SCRATCH_MAX_PX || int(upload_h_px) > GLYPH_SCRATCH_MAX_PX {
					// Larger than the scratch: leave a gap.
					entry^ = Glyph_Entry{ key = key, flags = { .Occupied } }
					state.glyph_cache_count += 1
					return entry
				}

				atlas_x_px, atlas_y_px, packed_ok := base.atlas_packer_alloc(&state.atlas_packer, upload_w_px, upload_h_px)
				if !packed_ok && grow_glyph_atlas(state) {
					atlas_x_px, atlas_y_px, packed_ok = base.atlas_packer_alloc(&state.atlas_packer, upload_w_px, upload_h_px)
				}
				if !packed_ok {
					reset_glyph_atlas(state)
					slot  = glyph_key_hash(key) & mask
					entry = &state.glyph_cache[slot]
					atlas_x_px, atlas_y_px, packed_ok = base.atlas_packer_alloc(&state.atlas_packer, upload_w_px, upload_h_px)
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

				if state.atlas_io.upload != nil {
					state.atlas_io.upload(
						state.atlas_io.user_data,
						atlas_x_px, atlas_y_px, upload_w_px, upload_h_px,
						&state.glyph_scratch[0], u32(pitch),
					)
				}

				inv_atlas_size := 1.0 / f32(state.atlas_packer.width_px)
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
measure :: proc(
	state:        ^State,
	font_size_px: f32,
	text:         string,
	font_id:      Id = .Sans_400,
) -> [2]f32 {
	if state == nil do return { 0, font_size_px }

	font           := ensure_font(state, font_id)
	scale          := stbtt.ScaleForMappingEmToPixels(&font.stb, font_size_px)
	line_height_px := (font.ascent - font.descent) * scale

	if len(text) == 0 {
		return { 0, line_height_px }
	}

	run := shape_cached(state, font, font_id, text)
	return { f32(run.total_advance_fu) * scale, line_height_px }
}

// The rune boundary nearest to `x`.
@(require_results)
byte_for_x :: proc(
	state:        ^State,
	font_size_px: f32,
	text:         string,
	target_x_px:  f32,
	font_id:      Id = .Sans_400,
) -> int {
	if state == nil || len(text) == 0 || target_x_px <= 0 do return 0

	font        := ensure_font(state, font_id)
	scale       := stbtt.ScaleForMappingEmToPixels(&font.stb, font_size_px)
	run         := shape_cached(state, font, font_id, text)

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

// Caret position of `byte_pos`.
// NOTE(garbu): not measure(text[:byte_pos]): that shapes a new string for every caret position.
@(require_results)
x_for_byte :: proc(
	state:        ^State,
	font_size_px: f32,
	text:         string,
	byte_pos:     int,
	font_id:      Id = .Sans_400,
) -> f32 {
	if state == nil || len(text) == 0 || byte_pos <= 0 do return 0

	font       := ensure_font(state, font_id)
	scale      := stbtt.ScaleForMappingEmToPixels(&font.stb, font_size_px)
	run        := shape_cached(state, font, font_id, text)
	advance_fu := i32(0)
	for glyph, glyph_idx in run.glyphs {
		if int(run.glyph_bytes[glyph_idx]) >= byte_pos do break
		advance_fu += i32(glyph.advance_x)
	}
	return f32(advance_fu) * scale
}

// One line without '
// '. Breaks at spaces, or inside a word that is too long.
@(require_results)
wrap_hard_line :: proc(
	state:          ^State,
	font_size_px:   f32,
	hard_line:      string,
	avail_width_px: f32,
	font_id:        Id,
	base_offset:    u32,
	out_spans:      []Line,
	char_only:      bool = false,
) -> (span_count: int, line_height_px: f32) {
	if state == nil || len(out_spans) == 0 do return 0, font_size_px

	font           := ensure_font(state, font_id)
	scale          := stbtt.ScaleForMappingEmToPixels(&font.stb, font_size_px)
	line_height_px  = (font.ascent - font.descent) * scale

	if len(hard_line) == 0 {
		out_spans[0] = Line{ start = base_offset, end = base_offset }
		return 1, line_height_px
	}

	run         := shape_cached(state, font, font_id, hard_line)
	glyphs      := run.glyphs
	glyph_bytes := run.glyph_bytes

	if len(glyphs) == 0 || f32(run.total_advance_fu) * scale <= avail_width_px {
		out_spans[0] = Line{ start = base_offset, end = base_offset + u32(len(hard_line)) }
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
				out_spans[span_count] = Line{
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
				// Break before this glyph.
				cut_byte := u32(byte_pos)
				if cut_byte <= line_start_byte {
					glyph_idx += 1
					cut_byte   = glyph_bytes[glyph_idx] if glyph_idx < len(glyphs) else u32(len(hard_line))
				}
				out_spans[span_count] = Line{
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
		out_spans[span_count] = Line{
			start = base_offset + line_start_byte,
			end   = base_offset + u32(len(hard_line)),
		}
		span_count += 1
	}

	return span_count, line_height_px
}

@(private = "file")
emit_glyphs :: proc(
	state:           ^State,
	prims:           ^base.Prim_Buffer,
	font:            ^Font,
	font_id:         Id,
	glyphs:          []Shaped_Glyph,
	start_x_px:      f32,
	baseline_y_px:   f32,
	scale:           f32,
	font_size_q4_px: u16,
	color:           base.Color,
	clip_px:         [4]f32,
) -> f32 {
	// Cull before touching the atlas, or a long line fills it with glyphs nobody sees. One em of slack.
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
		glyph_y_px := baseline_y_px - f32(shaped.offset_y) * scale // Up in the font, down on the screen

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
			base.prim_push(prims, base.Primitive_Instance{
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

// Returns the advance in physical px.
draw :: proc(
	state:        ^State,
	prims:        ^base.Prim_Buffer,
	pos_px:       [2]f32,
	font_size_px: f32,
	color:        base.Color,
	text:         string,
	clip_px:      [4]f32 = {},
	font_id:      Id     = .Sans_400,
) -> (advance_x_px: f32) {
	if state == nil || prims == nil || len(text) == 0 do return 0

	font            := ensure_font(state, font_id)
	scale           := stbtt.ScaleForMappingEmToPixels(&font.stb, font_size_px) // As CSS font-size
	baseline_y_px   := math.round(pos_px.y + font.ascent * scale)
	run             := shape_cached(state, font, font_id, text)
	font_size_q4_px := u16(math.round(font_size_px * 4.0))

	end_x_px := emit_glyphs(state, prims, font, font_id, run.glyphs, pos_px.x, baseline_y_px, scale, font_size_q4_px, color, clip_px)
	return end_x_px - pos_px.x
}

draw_ellipsis :: proc(
	state:          ^State,
	prims:          ^base.Prim_Buffer,
	pos_px:         [2]f32,
	avail_width_px: f32,
	font_size_px:   f32,
	color:          base.Color,
	text:           string,
	clip_px:        [4]f32 = {},
	font_id:        Id     = .Sans_400,
	middle:         bool   = false,
) {
	if state == nil || prims == nil || len(text) == 0 || avail_width_px <= 0 do return

	ELLIPSIS_STR :: "..."
	font            := ensure_font(state, font_id)
	scale           := stbtt.ScaleForMappingEmToPixels(&font.stb, font_size_px)
	baseline_y_px   := math.round(pos_px.y + font.ascent * scale)
	font_size_q4_px := u16(math.round(font_size_px * 4.0))

	// Both stay valid if the second lookup swaps banks.
	run          := shape_cached(state, font, font_id, text)
	ell_run      := shape_cached(state, font, font_id, ELLIPSIS_STR)
	glyphs       := run.glyphs
	ell_glyphs   := ell_run.glyphs
	ell_width_px := f32(ell_run.total_advance_fu) * scale

	if avail_width_px <= ell_width_px {
		_ = emit_glyphs(state, prims, font, font_id, ell_glyphs, pos_px.x, baseline_y_px, scale, font_size_q4_px, color, clip_px)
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
		pen_x_px := emit_glyphs(state, prims, font, font_id, glyphs[:fit_count], pos_px.x, baseline_y_px, scale, font_size_q4_px, color, clip_px)
		_ = emit_glyphs(state, prims, font, font_id, ell_glyphs, pen_x_px, baseline_y_px, scale, font_size_q4_px, color, clip_px)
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
		pen_x_px := emit_glyphs(state, prims, font, font_id, glyphs[:head_count], pos_px.x, baseline_y_px, scale, font_size_q4_px, color, clip_px)
		pen_x_px  = emit_glyphs(state, prims, font, font_id, ell_glyphs, pen_x_px, baseline_y_px, scale, font_size_q4_px, color, clip_px)
		_ = emit_glyphs(state, prims, font, font_id, glyphs[tail_start:], pen_x_px, baseline_y_px, scale, font_size_q4_px, color, clip_px)
	}
}

@(test)
test_text_state_isolated_byte_hit_and_word_wrap :: proc(testing_ctx: ^testing.T) {
	text_state: State
	init(&text_state)
	defer shutdown(&text_state)

	// A hit lands on a rune boundary.
	sample := "ab\u00e9cd" // Bytes: a 0, b 1, é 2-3, c 4, d 5
	full_w := measure(&text_state, 14.0, sample, .Mono_400).x
	testing.expect(testing_ctx, full_w > 0)
	testing.expect_value(testing_ctx, byte_for_x(&text_state, 14.0, sample, 0.0, .Mono_400), 0)
	testing.expect_value(testing_ctx, byte_for_x(&text_state, 14.0, sample, full_w + 20.0, .Mono_400), len(sample))
	mid_byte := byte_for_x(&text_state, 14.0, sample, full_w * 0.5, .Mono_400)
	testing.expect(testing_ctx, mid_byte == 2 || mid_byte == 4, "caret hit must land on valid UTF-8 boundary")

	paragraph := "alpha beta gamma delta"
	spans: [16]Line
	word_w := measure(&text_state, 14.0, "alpha beta", .Mono_400).x + 2.0
	span_count, line_h := wrap_hard_line(&text_state, 14.0, paragraph, word_w, .Mono_400, 0, spans[:])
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
	for font_id in Id {
		for byte_len in ([?]int{ 127, 128, 129, 255, 256, 257, 1000, 5000, LONG_BYTES }) {
			width_px := measure(&text_state, 13.0, string(long_line[:byte_len]), font_id).x
			testing.expectf(testing_ctx, width_px > 0, "%v bytes in %v has no width", byte_len, font_id)
		}
	}

	// All advances are equal, so the caret must not drift between chunks.
	one_px := measure(&text_state, 13.0, "a", .Mono_400).x
	line   := string(long_line[:1000])
	for byte_pos in ([?]int{ 0, 1, 127, 128, 129, 400, 999, 1000 }) {
		x_px := x_for_byte(&text_state, 13.0, line, byte_pos, .Mono_400)
		testing.expect(testing_ctx, abs(x_px - one_px * f32(byte_pos)) < 0.5, "caret x drifted across a chunk")
		testing.expect_value(testing_ctx, byte_for_x(&text_state, 13.0, line, x_px, .Mono_400), byte_pos)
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
	expected_px := measure(&text_state, 13.0, "always visible", .Sans_400).x
	name_buf: [32]u8
	for name_idx in 0 ..< RUN_CACHE_CAPACITY * 5 {
		name := fmt.bprintf(name_buf[:], "label %d", name_idx)
		testing.expect(testing_ctx, measure(&text_state, 13.0, name, .Sans_400).x > 0)
		testing.expect_value(testing_ctx, measure(&text_state, 13.0, "always visible", .Sans_400).x, expected_px)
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
	full_px := measure(&text_state, 13.0, line, .Mono_400).x
	advance := draw(&text_state, &prims, { 0, 10 }, 13.0, 0, line, { 0, 0, 100, 40 }, .Mono_400)
	testing.expect(testing_ctx, abs(advance - full_px) < 0.5, "culling must not change the advance")
	testing.expect(testing_ctx, prims.count > 5 && prims.count < 20, "only glyphs near the clip should be emitted")

	base.prim_reset(&prims)
	_ = draw(&text_state, &prims, { 0, 200 }, 13.0, 0, line, { 0, 0, 100, 40 }, .Mono_400)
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
		_ = draw(&text_state, &prims, { 0, 10 }, 40 + f32(size_idx), 0, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz", {}, .Sans_600)
		if size_idx == 0 do first_px = prims.items[0].uv_rect.xy * f32(atlas.width_px)
		if atlas.width_px > base.GLYPH_ATLAS_SIZE_START_PX do break
	}
	testing.expect_value(t, atlas.width_px, base.GLYPH_ATLAS_SIZE_START_PX * 2)

	// The very first glyph is still at its pixels, so drawing it again rasterizes nothing.
	glyph_count := text_state.glyph_cache_count
	base.prim_reset(&prims)
	_ = draw(&text_state, &prims, { 0, 10 }, 40, 0, "A", {}, .Sans_600)
	testing.expect_value(t, text_state.glyph_cache_count, glyph_count)
	testing.expect_value(t, prims.items[0].uv_rect.xy * f32(atlas.width_px), first_px)
}
