package font

import "core:math"
import "core:mem"
import "core:unicode/utf8"
import "../base"

// =================================================================================================
// Text: fonts, shaping, glyph atlas
// =================================================================================================

// Both are public domain (The Unlicense). An app can give its own in init().
DEFAULT_TTF :: #load("fonts/APL386.ttf") // github.com/abrudz/APL386: monospace, one weight
ICONS_TTF   :: #load("fonts/system-uicons.ttf")

GLYPH_CACHE_CAPACITY    :: 16384      // Power of 2
GLYPH_SCRATCH_MAX_PX    :: 256        // Largest glyph
SUBPIXEL_X_MAX_SIZE_PX  :: f32(20.0)  // Above this size, 1x horizontal snapping saves 4x atlas space
RUN_CACHE_CAPACITY      :: 2048       // Per bank, power of 2
RUN_GLYPH_POOL_CAPACITY :: 32768      // Per bank
RUN_BYTES_MAX           :: 16384      // What is longer is not shaped
SHAPE_CHUNK_BYTES       :: 128        // Longer text is shaped in pieces
#assert((GLYPH_CACHE_CAPACITY & (GLYPH_CACHE_CAPACITY - 1)) == 0)
#assert((RUN_CACHE_CAPACITY & (RUN_CACHE_CAPACITY - 1)) == 0)
#assert(RUN_BYTES_MAX * 2 <= RUN_GLYPH_POOL_CAPACITY)
#assert(RUN_BYTES_MAX <= int(max(u16))) // Shaped_Run_Entry.glyph_count is a u16
#assert(GLYPH_SCRATCH_MAX_PX <= int(base.GLYPH_ATLAS_SIZE_START_PX)) // An empty atlas takes any glyph

// Slot in the low byte, generation in the high one. Zero is the built-in font, so a style without a font still shows text.
Id      :: distinct u16
DEFAULT :: Id(0)
ICONS   :: Id(1) // The font of the `Icon` names

FONT_COUNT_MAX    :: 32
FONT_FALLBACK_MAX :: 4

// Bytes [start, end) of the whole text.
Line :: struct {
	start: u32,
	end:   u32,
}

// Sorted, non-overlapping byte ranges inside one line for `draw_colored`.
Color_Span :: struct {
	start: u32,
	end:   u32,
	color: base.Color,
}

Font :: struct {
	blob:           []byte, // Empty: a free slot
	slot:           u8,
	generation:     u8,
	shaper_ready:   bool,
	ascent:         f32, // In font units, as descent and line_gap
	descent:        f32,
	line_gap:       f32,
	units_per_em:   f32,
	fallbacks:      [FONT_FALLBACK_MAX]Id,
	fallback_count: u8,
	using impl:     _Font,
}

Glyph_Key :: struct {
	font_slot:       u8,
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

@(private = "file")
Shaped_Run_Key :: struct {
	hash_1:    u64,
	hash_2:    u64,
	byte_len:  u32,
	font_slot: u8,
}

// 32 bytes, 2 per cache line.
Shaped_Run_Entry :: struct {
	hash_1:           u64,
	hash_2:           u64,
	byte_len:         u32,
	glyph_offset:     u32,
	total_advance_fu: i32,
	glyph_count:      u16,
	font_slot:        u8,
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
	glyph_fonts: []u8,  // Font slot that produced each glyph (primary or fallback)
	glyph_used:  int,
}

// Valid across one bank swap, so a caller can hold two.
@(private = "file")
Shaped_Run :: struct {
	glyphs:           []Shaped_Glyph,
	glyph_bytes:      []u32,
	glyph_fonts:      []u8,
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
	fonts:             [FONT_COUNT_MAX]Font,

	atlas_packer:      base.Atlas_Packer,
	atlas_generation:  u32, // Changed: UVs emitted before are stale
	atlas_pixels:      []u8, // CPU mirror when atlas_io.upload != nil; flushed once per frame
	atlas_dirty_y0:    u16,
	atlas_dirty_y1:    u16,
	glyph_cache:       []Glyph_Entry,
	glyph_cache_count: int,
	glyph_scratch:     []u8,

	run_banks:         [2]Shaped_Run_Bank,
	run_bank_live:     int,
}

init :: proc(
	state:        ^State,
	atlas_io:     Glyph_Atlas_IO = {},
	allocator:    mem.Allocator = context.allocator,
) {
	assert(state != nil)
	assert((atlas_io.reserve == nil) == (atlas_io.upload == nil))
	state^ = {}
	state.allocator = allocator
	state.atlas_io  = atlas_io

	state.glyph_cache   = make([]Glyph_Entry, GLYPH_CACHE_CAPACITY, allocator)
	state.glyph_scratch = make([]u8, GLYPH_SCRATCH_MAX_PX * GLYPH_SCRATCH_MAX_PX, allocator)
	for &bank in state.run_banks {
		bank.entries     = make([]Shaped_Run_Entry, RUN_CACHE_CAPACITY, allocator)
		bank.glyphs      = make([]Shaped_Glyph, RUN_GLYPH_POOL_CAPACITY, allocator)
		bank.glyph_bytes = make([]u32, RUN_GLYPH_POOL_CAPACITY, allocator)
		bank.glyph_fonts = make([]u8, RUN_GLYPH_POOL_CAPACITY, allocator)
	}

	for &font, slot in state.fonts do font.slot = u8(slot)
	ok := font_open(&state.fonts[0], DEFAULT_TTF, 0) && font_open(&state.fonts[1], ICONS_TTF, 0)
	assert(ok)

	reset_glyph_atlas(state)
}

shutdown :: proc(state: ^State) {
	assert(state != nil)
	for &bank in state.run_banks {
		delete(bank.glyph_fonts, state.allocator)
		delete(bank.glyph_bytes, state.allocator)
		delete(bank.glyphs, state.allocator)
		delete(bank.entries, state.allocator)
	}
	delete(state.glyph_scratch, state.allocator)
	delete(state.glyph_cache, state.allocator)
	delete(state.atlas_pixels, state.allocator)
	for &font in state.fonts do font_close(&font)
	state^ = {}
}

// Glyphs are rasterized again as they are drawn.
reset_glyph_atlas :: proc(state: ^State) {
	assert(state != nil)
	size_px := max(state.atlas_packer.width_px, base.GLYPH_ATLAS_SIZE_START_PX)
	if state.atlas_io.reserve != nil do size_px = state.atlas_io.reserve(state.atlas_io.user_data, size_px) // Also after a lost device
	state.atlas_packer = base.Atlas_Packer{ width_px = size_px, height_px = size_px }
	if state.atlas_io.upload != nil {
		want_bytes := int(size_px) * int(size_px)
		if len(state.atlas_pixels) != want_bytes {
			delete(state.atlas_pixels, state.allocator)
			state.atlas_pixels = make([]u8, want_bytes, state.allocator)
		} else {
			mem.zero_slice(state.atlas_pixels)
		}
	}
	state.atlas_dirty_y0     = max(u16)
	state.atlas_dirty_y1     = 0
	mem.zero_slice(state.glyph_cache)
	state.glyph_cache_count  = 0
	state.atlas_generation  += 1
}

// False at the largest size. No glyph moves, only the UVs change.
@(private = "file", require_results)
grow_glyph_atlas :: proc(state: ^State) -> bool {
	old_size_px := state.atlas_packer.width_px
	size_px     := old_size_px * 2
	if size_px > base.GLYPH_ATLAS_SIZE_MAX_PX do return false
	if state.atlas_io.reserve != nil && state.atlas_io.reserve(state.atlas_io.user_data, size_px) < size_px do return false

	if state.atlas_io.upload != nil {
		new_pixels := make([]u8, int(size_px) * int(size_px), state.allocator)
		old_w      := int(old_size_px)
		new_w      := int(size_px)
		for row_y in 0 ..< old_w {
			copy(new_pixels[row_y * new_w :][:old_w], state.atlas_pixels[row_y * old_w :][:old_w])
		}
		delete(state.atlas_pixels, state.allocator)
		state.atlas_pixels = new_pixels
	}

	state.atlas_packer.width_px  = size_px
	state.atlas_packer.height_px = size_px
	for &entry in state.glyph_cache do entry.uv_rect *= 0.5
	state.atlas_generation += 1
	return true
}

// Uploads all newly rasterized glyph rows in one GPU call. Call right before gfx.submit_*.
flush_atlas :: proc(state: ^State) {
	if state == nil || state.atlas_io.upload == nil do return
	if state.atlas_dirty_y1 <= state.atlas_dirty_y0 do return
	width_px := state.atlas_packer.width_px
	y0       := state.atlas_dirty_y0
	height   := state.atlas_dirty_y1 - y0
	state.atlas_io.upload(
		state.atlas_io.user_data,
		0, y0, width_px, height,
		&state.atlas_pixels[int(y0) * int(width_px)],
		u32(width_px),
	)
	state.atlas_dirty_y0 = max(u16)
	state.atlas_dirty_y1 = 0
}

@(require_results)
run_cache_count :: proc(state: ^State) -> int {
	return state.run_banks[0].entry_count + state.run_banks[1].entry_count
}

begin_frame :: proc(state: ^State) {
	assert(state != nil)
	is_full := int(state.atlas_packer.next_y_px) > (int(state.atlas_packer.height_px) * 7) / 8 ||
	           state.atlas_packer.shelf_count >= (base.ATLAS_SHELF_COUNT_MAX * 7) / 8
	if is_full && grow_glyph_atlas(state) do is_full = false
	if is_full || state.glyph_cache_count >= (GLYPH_CACHE_CAPACITY * 3) / 4 {
		reset_glyph_atlas(state)
	}
}

// A TTF, OTF or TTC file, whose bytes must live until unload. False: not a font, or no room for one more.
@(require_results)
load :: proc(state: ^State, blob: []byte, face := 0) -> (id: Id, ok: bool) {
	for &font in state.fonts {
		if len(font.blob) > 0 do continue
		if !font_open(&font, blob, face) do return DEFAULT, false
		font.generation = max(font.generation + 1, 1) // Never 0: that is for the built-in ones
		return Id(u16(font.generation) << 8 | u16(font.slot)), true
	}
	return DEFAULT, false
}

// Text that still asks for it gets the built-in font. Best between frames: glyphs already drawn in this one turn wrong.
unload :: proc(state: ^State, id: Id) {
	font := font_get(state, id)
	if font.generation == 0 do return // Built in, or already gone
	font_close(font)

	// Both caches know a font only by its slot.
	reset_glyph_atlas(state)
	for &bank in state.run_banks {
		mem.zero_slice(bank.entries)
		bank.entry_count = 0
		bank.glyph_used  = 0
	}
}

// Configures fallback fonts (tried in order when the primary font lacks a rune). Clears the run cache.
set_fallbacks :: proc(state: ^State, id: Id, fallbacks: ..Id) {
	assert(state != nil)
	f := font_get(state, id)
	f.fallback_count = u8(min(len(fallbacks), FONT_FALLBACK_MAX))
	for idx in 0 ..< int(f.fallback_count) {
		f.fallbacks[idx] = fallbacks[idx]
	}
	for &bank in state.run_banks {
		mem.zero_slice(bank.entries)
		bank.entry_count = 0
		bank.glyph_used  = 0
	}
}

@(private)
font_get :: proc(state: ^State, id: Id) -> ^Font {
	slot, generation := u8(id), u8(id >> 8)
	if int(slot) >= FONT_COUNT_MAX do return &state.fonts[0]
	font := &state.fonts[slot]
	if len(font.blob) == 0 || font.generation != generation do return &state.fonts[0]
	return font
}

@(private = "file")
run_key :: proc(font_slot: u8, text: string) -> Shaped_Run_Key {
	// Two 64-bit word-at-a-time hashes: collisions are practically impossible.
	n      := len(text)
	hash_1 := u64(0xcbf29ce484222325) ~ u64(font_slot) ~ (u64(n) * 0x9e3779b97f4a7c15)
	hash_2 := u64(0x517cc1b727220a95) ~ (u64(font_slot) << 7) ~ (u64(n) * 0xbf58476d1ce4e5b9)
	ptr    := raw_data(text)
	offset := 0
	for ; offset + 8 <= n; offset += 8 {
		word := (^u64)(uintptr(ptr) + uintptr(offset))^
		hash_1 = (hash_1 ~ word) * 0xbf58476d1ce4e5b9
		hash_1 ~= hash_1 >> 27
		hash_2 = (hash_2 ~ (word * 0x9e3779b97f4a7c15)) * 0x94d049bb133111eb
		hash_2 ~= hash_2 >> 31
	}
	if offset < n {
		tail: u64
		shift: uint
		for ; offset < n; offset += 1 {
			tail |= u64(text[offset]) << shift
			shift += 8
		}
		hash_1 = (hash_1 ~ tail) * 0xbf58476d1ce4e5b9
		hash_1 ~= hash_1 >> 27
		hash_2 = (hash_2 ~ (tail * 0x9e3779b97f4a7c15)) * 0x94d049bb133111eb
		hash_2 ~= hash_2 >> 31
	}
	return Shaped_Run_Key{
		hash_1    = hash_1,
		hash_2    = hash_2,
		byte_len  = u32(n),
		font_slot = font_slot,
	}
}

@(private = "file")
run_matches_key :: proc(entry: ^Shaped_Run_Entry, key: Shaped_Run_Key) -> bool {
	return entry.hash_1 == key.hash_1 &&
	       entry.hash_2 == key.hash_2 &&
	       entry.byte_len == key.byte_len &&
	       entry.font_slot == key.font_slot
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
		font_slot        = key.font_slot,
		occupied         = true,
	}
	bank.entry_count += 1
}

@(private = "file")
run_view :: proc(bank: ^Shaped_Run_Bank, glyph_start, glyph_count: int, total_advance_fu: i32) -> Shaped_Run {
	return Shaped_Run{
		glyphs           = bank.glyphs[glyph_start:][:glyph_count],
		glyph_bytes      = bank.glyph_bytes[glyph_start:][:glyph_count],
		glyph_fonts      = bank.glyph_fonts[glyph_start:][:glyph_count],
		total_advance_fu = total_advance_fu,
	}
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

// Returns the advance in font units (normalized to `font.units_per_em`, including fallback glyphs).
@(private = "file")
shape_chunk :: proc(
	state:      ^State,
	bank:       ^Shaped_Run_Bank,
	font:       ^Font,
	text:       string,
	start, end: int,
) -> (advance_fu: i32) {
	glyphs      := bank.glyphs[bank.glyph_used:]
	glyph_bytes := bank.glyph_bytes[bank.glyph_used:]
	glyph_fonts := bank.glyph_fonts[bank.glyph_used:]
	count, shaped_fu, ok := font_shape(font, text[start:end], glyphs, glyph_bytes)
	advance_fu = shaped_fu
	if !ok {
		// One glyph per rune: no kerning, but text.
		for ch, rune_offset in text[start:end] {
			glyph := font_glyph(font, ch)
			advance_fu += i32(glyph.advance_x)
			if count == len(glyphs) do continue
			glyphs[count]      = glyph
			glyph_bytes[count] = u32(rune_offset)
			count += 1
		}
	}
	for glyph_idx in 0 ..< count {
		glyph_bytes[glyph_idx] += u32(start)
		glyph_fonts[glyph_idx]  = font.slot
		if glyphs[glyph_idx].id != 0 || font.fallback_count == 0 do continue

		src_byte := int(glyph_bytes[glyph_idx])
		if src_byte >= len(text) do continue
		ch, _ := utf8.decode_rune_in_string(text[src_byte:])
		for fb_idx in 0 ..< int(font.fallback_count) {
			fb := font_get(state, font.fallbacks[fb_idx])
			if fb.slot == font.slot do continue
			fb_glyph := font_glyph(fb, ch)
			if fb_glyph.id == 0 do continue

			// Scale fallback advance into primary font units so measure/caret math stays exact.
			ratio      := font.units_per_em / fb.units_per_em
			scaled_adv := i16(clamp(math.round(f32(fb_glyph.advance_x) * ratio), f32(min(i16)), f32(max(i16))))
			advance_fu += i32(scaled_adv) - i32(glyphs[glyph_idx].advance_x)
			glyphs[glyph_idx]      = { id = fb_glyph.id, advance_x = scaled_adv }
			glyph_fonts[glyph_idx] = fb.slot
			break
		}
	}
	bank.glyph_used += count
	return advance_fu
}

@(private)
shape_cached :: proc(
	state: ^State,
	font:  ^Font,
	text:  string,
) -> Shaped_Run {
	// Nothing on screen is wider. Cut at a rune before hashing so multi-MB strings stay O(RUN_BYTES_MAX).
	shape_len := len(text)
	if shape_len > RUN_BYTES_MAX {
		shape_len = RUN_BYTES_MAX
		for shape_len > 0 && text[shape_len] & 0xC0 == 0x80 do shape_len -= 1
	}
	shaped_text := text[:shape_len]

	key  := run_key(font.slot, shaped_text)
	live := &state.run_banks[state.run_bank_live]
	if hit := run_bank_find(live, key); hit != nil {
		return run_view(live, int(hit.glyph_offset), int(hit.glyph_count), hit.total_advance_fu)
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
		copy(live.glyph_fonts[glyph_start:], old.glyph_fonts[from:][:count])
		live.glyph_used += count
		total_advance_fu = old_hit.total_advance_fu
	} else {
		for start := 0; start < shape_len; {
			end := chunk_end(shaped_text, start)
			total_advance_fu += shape_chunk(state, live, font, shaped_text, start, end)
			start = end
		}
	}
	run_bank_insert(live, key, glyph_start, total_advance_fu)
	return run_view(live, glyph_start, live.glyph_used - glyph_start, total_advance_fu)
}

@(private = "file")
glyph_key_hash :: proc(key: Glyph_Key) -> u64 {
	hash_val := u64(key.glyph_index)
	hash_val |= u64(key.font_size_q4_px) << 16
	hash_val |= u64(key.subpixel_x)      << 32
	hash_val |= u64(key.font_slot)       << 40
	hash_val  = (hash_val ~ (hash_val >> 30)) * 0xbf58476d1ce4e5b9
	hash_val  = (hash_val ~ (hash_val >> 27)) * 0x94d049bb133111eb
	return hash_val ~ (hash_val >> 31)
}

@(private = "file")
glyph_cache_get_or_rasterize :: proc(
	state: ^State,
	font:  ^Font,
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
			box_x0, box_y0, box_x1, box_y1 := glyph_box(font, key.glyph_index, scale, shift_x_px)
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

				if state.atlas_io.upload != nil {
					atlas_w := int(state.atlas_packer.width_px)
					dst_off := int(atlas_y_px) * atlas_w + int(atlas_x_px)
					glyph_rasterize(
						font, key.glyph_index, scale, shift_x_px,
						state.atlas_pixels[dst_off:],
						glyph_width_px, glyph_height_px, i32(atlas_w),
					)
					state.atlas_dirty_y0 = min(state.atlas_dirty_y0, atlas_y_px)
					state.atlas_dirty_y1 = max(state.atlas_dirty_y1, atlas_y_px + upload_h_px)
				} else {
					pitch := int(upload_w_px)
					mem.zero(&state.glyph_scratch[0], pitch * int(upload_h_px))
					glyph_rasterize(font, key.glyph_index, scale, shift_x_px, state.glyph_scratch, glyph_width_px, glyph_height_px, i32(pitch))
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

@(private = "file", require_results)
font_size_q4 :: proc(font_size_px: f32) -> u16 {
	return u16(clamp(math.round(font_size_px * 4.0), 1.0, f32(max(u16))))
}

@(require_results)
line_height :: proc(state: ^State, font_size_px: f32, font_id: Id = DEFAULT) -> f32 {
	if state == nil do return font_size_px
	font  := font_get(state, font_id)
	scale := font_size_px / font.units_per_em
	return (font.ascent - font.descent) * scale
}

@(require_results)
measure :: proc(
	state:        ^State,
	font_size_px: f32,
	text:         string,
	font_id:      Id = DEFAULT,
) -> [2]f32 {
	if state == nil do return { 0, font_size_px }

	font           := font_get(state, font_id)
	scale          := font_size_px / font.units_per_em
	line_height_px := (font.ascent - font.descent) * scale

	if len(text) == 0 {
		return { 0, line_height_px }
	}

	run := shape_cached(state, font, text)
	return { f32(run.total_advance_fu) * scale, line_height_px }
}

// The rune boundary nearest to `x`.
@(require_results)
byte_for_x :: proc(
	state:        ^State,
	font_size_px: f32,
	text:         string,
	target_x_px:  f32,
	font_id:      Id = DEFAULT,
) -> int {
	if state == nil || len(text) == 0 || target_x_px <= 0 do return 0

	font        := font_get(state, font_id)
	scale       := font_size_px / font.units_per_em
	run         := shape_cached(state, font, text)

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
	font_id:      Id = DEFAULT,
) -> f32 {
	if state == nil || len(text) == 0 || byte_pos <= 0 do return 0

	font       := font_get(state, font_id)
	scale      := font_size_px / font.units_per_em
	run        := shape_cached(state, font, text)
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

	font           := font_get(state, font_id)
	scale          := font_size_px / font.units_per_em
	line_height_px  = (font.ascent - font.descent) * scale

	if len(hard_line) == 0 {
		out_spans[0] = Line{ start = base_offset, end = base_offset }
		return 1, line_height_px
	}

	run         := shape_cached(state, font, hard_line)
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
	glyphs:          []Shaped_Glyph,
	glyph_fonts:     []u8,
	start_x_px:      f32,
	baseline_y_px:   f32,
	font_size_px:    f32,
	scale:           f32,
	font_size_q4_px: u16,
	color:           base.Color,
	clip_px:         [4]f32,
) -> f32 {
	// Cull before touching the atlas, or a long line fills it with glyphs nobody sees. One em of slack.
	has_clip      := clip_px.z > clip_px.x && clip_px.w > clip_px.y
	slack_px      := f32(font_size_q4_px) * 0.25
	use_subpixel  := slack_px <= SUBPIXEL_X_MAX_SIZE_PX
	is_above      := has_clip && baseline_y_px + slack_px < clip_px.y
	is_below      := has_clip && baseline_y_px - slack_px * 1.5 > clip_px.w

	pen_x_px := start_x_px
	for shaped, glyph_idx in glyphs {
		glyph_x_px := pen_x_px + f32(shaped.offset_x) * scale
		if is_above || is_below || (has_clip && (glyph_x_px + slack_px < clip_px.x || glyph_x_px - slack_px > clip_px.z)) {
			pen_x_px += f32(shaped.advance_x) * scale
			continue
		}
		glyph_y_px := baseline_y_px - f32(shaped.offset_y) * scale // Up in the font, down on the screen

		subpixel_x: u8
		base_x_px:  f32
		if use_subpixel {
			glyph_x_q4 := math.floor(glyph_x_px * 4.0 + 0.5)
			subpixel_x  = u8(i32(glyph_x_q4) & 3)
			base_x_px   = math.floor(glyph_x_q4 / 4.0)
		} else {
			subpixel_x = 0
			base_x_px  = math.round(glyph_x_px)
		}

		g_font  := font
		g_scale := scale
		if len(glyph_fonts) > glyph_idx && glyph_fonts[glyph_idx] != font.slot {
			g_font  = &state.fonts[glyph_fonts[glyph_idx]]
			g_scale = font_size_px / g_font.units_per_em
		}

		key := Glyph_Key{
			font_slot       = g_font.slot,
			subpixel_x      = subpixel_x,
			font_size_q4_px = font_size_q4_px,
			glyph_index     = shaped.id,
		}
		entry := glyph_cache_get_or_rasterize(state, g_font, key, g_scale)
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

// Draws a single rune directly without string allocation, hashing, or shaping (fast path for icons).
draw_rune :: proc(
	state:        ^State,
	prims:        ^base.Prim_Buffer,
	pos_px:       [2]f32,
	font_size_px: f32,
	color:        base.Color,
	ch:           rune,
	clip_px:      [4]f32 = {},
	font_id:      Id     = DEFAULT,
) -> (advance_x_px: f32) {
	if state == nil || prims == nil || font_size_px <= 0 do return 0
	font            := font_get(state, font_id)
	scale           := font_size_px / font.units_per_em
	baseline_y_px   := math.round(pos_px.y + font.ascent * scale)
	glyph           := font_glyph(font, ch)
	glyphs          := [1]Shaped_Glyph{ glyph }
	font_size_q4_px := font_size_q4(font_size_px)
	end_x_px        := emit_glyphs(state, prims, font, glyphs[:], nil, pos_px.x, baseline_y_px, font_size_px, scale, font_size_q4_px, color, clip_px)
	return end_x_px - pos_px.x
}

// Shapes one line once and colors each glyph by sorted `spans`. Eliminates per-token shaping thrash.
draw_colored :: proc(
	state:         ^State,
	prims:         ^base.Prim_Buffer,
	pos_px:        [2]f32,
	font_size_px:  f32,
	default_color: base.Color,
	text:          string,
	spans:         []Color_Span,
	clip_px:       [4]f32 = {},
	font_id:       Id     = DEFAULT,
) -> (advance_x_px: f32) {
	if state == nil || prims == nil || len(text) == 0 do return 0
	if len(spans) == 0 do return draw(state, prims, pos_px, font_size_px, default_color, text, clip_px, font_id)

	font            := font_get(state, font_id)
	scale           := font_size_px / font.units_per_em
	baseline_y_px   := math.round(pos_px.y + font.ascent * scale)
	run             := shape_cached(state, font, text)
	font_size_q4_px := font_size_q4(font_size_px)

	has_clip     := clip_px.z > clip_px.x && clip_px.w > clip_px.y
	slack_px     := f32(font_size_q4_px) * 0.25
	use_subpixel := slack_px <= SUBPIXEL_X_MAX_SIZE_PX
	is_above     := has_clip && baseline_y_px + slack_px < clip_px.y
	is_below     := has_clip && baseline_y_px - slack_px * 1.5 > clip_px.w

	pen_x_px := pos_px.x
	span_idx := 0
	for shaped, glyph_idx in run.glyphs {
		glyph_x_px := pen_x_px + f32(shaped.offset_x) * scale
		if is_above || is_below || (has_clip && (glyph_x_px + slack_px < clip_px.x || glyph_x_px - slack_px > clip_px.z)) {
			pen_x_px += f32(shaped.advance_x) * scale
			continue
		}

		src_byte := run.glyph_bytes[glyph_idx]
		for span_idx < len(spans) && spans[span_idx].end <= src_byte {
			span_idx += 1
		}
		color := default_color
		if span_idx < len(spans) && src_byte >= spans[span_idx].start && src_byte < spans[span_idx].end {
			color = spans[span_idx].color
		}

		glyph_y_px := baseline_y_px - f32(shaped.offset_y) * scale
		subpixel_x: u8
		base_x_px:  f32
		if use_subpixel {
			glyph_x_q4 := math.floor(glyph_x_px * 4.0 + 0.5)
			subpixel_x  = u8(i32(glyph_x_q4) & 3)
			base_x_px   = math.floor(glyph_x_q4 / 4.0)
		} else {
			subpixel_x = 0
			base_x_px  = math.round(glyph_x_px)
		}

		g_font  := font
		g_scale := scale
		if run.glyph_fonts[glyph_idx] != font.slot {
			g_font  = &state.fonts[run.glyph_fonts[glyph_idx]]
			g_scale = font_size_px / g_font.units_per_em
		}

		key := Glyph_Key{
			font_slot       = g_font.slot,
			subpixel_x      = subpixel_x,
			font_size_q4_px = font_size_q4_px,
			glyph_index     = shaped.id,
		}
		entry := glyph_cache_get_or_rasterize(state, g_font, key, g_scale)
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
	return pen_x_px - pos_px.x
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
	font_id:      Id     = DEFAULT,
) -> (advance_x_px: f32) {
	if state == nil || prims == nil || len(text) == 0 do return 0

	font            := font_get(state, font_id)
	scale           := font_size_px / font.units_per_em // As CSS font-size
	baseline_y_px   := math.round(pos_px.y + font.ascent * scale)
	run             := shape_cached(state, font, text)
	font_size_q4_px := font_size_q4(font_size_px)

	end_x_px := emit_glyphs(state, prims, font, run.glyphs, run.glyph_fonts, pos_px.x, baseline_y_px, font_size_px, scale, font_size_q4_px, color, clip_px)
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
	font_id:        Id     = DEFAULT,
	middle:         bool   = false,
) {
	if state == nil || prims == nil || len(text) == 0 || avail_width_px <= 0 do return

	ELLIPSIS_STR :: "..."
	font            := font_get(state, font_id)
	scale           := font_size_px / font.units_per_em
	baseline_y_px   := math.round(pos_px.y + font.ascent * scale)
	font_size_q4_px := font_size_q4(font_size_px)

	// Both stay valid if the second lookup swaps banks.
	run          := shape_cached(state, font, text)
	ell_run      := shape_cached(state, font, ELLIPSIS_STR)
	glyphs       := run.glyphs
	glyph_fonts  := run.glyph_fonts
	ell_glyphs   := ell_run.glyphs
	ell_fonts    := ell_run.glyph_fonts
	ell_width_px := f32(ell_run.total_advance_fu) * scale

	if avail_width_px <= ell_width_px {
		_ = emit_glyphs(state, prims, font, ell_glyphs, ell_fonts, pos_px.x, baseline_y_px, font_size_px, scale, font_size_q4_px, color, clip_px)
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
		pen_x_px := emit_glyphs(state, prims, font, glyphs[:fit_count], glyph_fonts[:fit_count], pos_px.x, baseline_y_px, font_size_px, scale, font_size_q4_px, color, clip_px)
		_ = emit_glyphs(state, prims, font, ell_glyphs, ell_fonts, pen_x_px, baseline_y_px, font_size_px, scale, font_size_q4_px, color, clip_px)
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
		pen_x_px := emit_glyphs(state, prims, font, glyphs[:head_count], glyph_fonts[:head_count], pos_px.x, baseline_y_px, font_size_px, scale, font_size_q4_px, color, clip_px)
		pen_x_px  = emit_glyphs(state, prims, font, ell_glyphs, ell_fonts, pen_x_px, baseline_y_px, font_size_px, scale, font_size_q4_px, color, clip_px)
		_ = emit_glyphs(state, prims, font, glyphs[tail_start:], glyph_fonts[tail_start:], pen_x_px, baseline_y_px, font_size_px, scale, font_size_q4_px, color, clip_px)
	}
}
