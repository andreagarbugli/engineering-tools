package framework

import "core:mem"
import "core:slice"
import "core:testing"

// =================================================================================================
// Layer 2: Decoupled Text Buffer (Gap Buffer Backend + Lazy Line Index)
// Exposes a backend-agnostic 6-op UTF-8 byte-offset seam so Piece Table / Piece Tree / Rope can
// drop in underneath `kit_code_editor` without touching any rendering or input code.
// =================================================================================================

TEXT_BUFFER_INITIAL_GAP_BYTES :: 4096
TEXT_BUFFER_INITIAL_LINES_CAP :: 256

Text_Buffer :: struct {
	allocator:    mem.Allocator, // Document memory policy (heap, virtual.Arena, fixed mem.Arena, etc.)
	bytes:        []u8,          // Contiguous buffer: [0 ..< gap_start] + [gap_start ..< gap_end] + [gap_end ..< len]
	gap_start:    int,
	gap_end:      int,

	// Cached start byte offset of every line (rebuilt lazily when dirty; line 0 always starts at 0)
	line_starts:  []u32,
	line_count:   int,
	lines_dirty:  bool,
	revision:     u64,
}

text_buffer_init :: proc(
	buf: ^Text_Buffer,
	initial: string = "",
	allocator := context.allocator,
) {
	assert(buf != nil)
	buf^ = {}
	buf.allocator = allocator

	cap_bytes := max(len(initial) + TEXT_BUFFER_INITIAL_GAP_BYTES, TEXT_BUFFER_INITIAL_GAP_BYTES)
	buf.bytes = make([]u8, cap_bytes, allocator)
	if len(initial) > 0 {
		copy(buf.bytes[:len(initial)], transmute([]u8)initial)
	}
	buf.gap_start   = len(initial)
	buf.gap_end     = cap_bytes
	buf.line_starts = make([]u32, TEXT_BUFFER_INITIAL_LINES_CAP, allocator)
	buf.lines_dirty = true
	buf.revision    = 1
}

text_buffer_shutdown :: proc(buf: ^Text_Buffer) {
	if buf.bytes != nil       do delete(buf.bytes, buf.allocator)
	if buf.line_starts != nil do delete(buf.line_starts, buf.allocator)
	buf^ = {}
}

@(private = "file")
text_buffer_move_gap :: proc(buf: ^Text_Buffer, target_byte: int) {
	pos := clamp(target_byte, 0, text_buffer_len(buf))
	if pos < buf.gap_start {
		move_len := buf.gap_start - pos
		buf.gap_end   -= move_len
		buf.gap_start -= move_len
		mem.copy(&buf.bytes[buf.gap_end], &buf.bytes[pos], move_len)
	} else if pos > buf.gap_start {
		move_len := pos - buf.gap_start
		mem.copy(&buf.bytes[buf.gap_start], &buf.bytes[buf.gap_end], move_len)
		buf.gap_start += move_len
		buf.gap_end   += move_len
	}
}

@(private = "file")
text_buffer_ensure_gap :: proc(buf: ^Text_Buffer, needed_bytes: int) {
	if buf.gap_end - buf.gap_start >= needed_bytes do return

	old_cap  := len(buf.bytes)
	tail_len := old_cap - buf.gap_end
	new_cap  := max(old_cap * 2, old_cap + needed_bytes + TEXT_BUFFER_INITIAL_GAP_BYTES)

	new_bytes := make([]u8, new_cap, buf.allocator)
	if buf.gap_start > 0 {
		copy(new_bytes[:buf.gap_start], buf.bytes[:buf.gap_start])
	}
	new_gap_end := new_cap - tail_len
	if tail_len > 0 {
		copy(new_bytes[new_gap_end:], buf.bytes[buf.gap_end:])
	}
	delete(buf.bytes, buf.allocator)
	buf.bytes   = new_bytes
	buf.gap_end = new_gap_end
}

@(private = "file")
text_buffer_push_line_start :: proc(buf: ^Text_Buffer, byte_offset: u32) {
	if buf.line_count >= len(buf.line_starts) {
		new_cap    := max(len(buf.line_starts) * 2, TEXT_BUFFER_INITIAL_LINES_CAP)
		new_starts := make([]u32, new_cap, buf.allocator)
		copy(new_starts[:buf.line_count], buf.line_starts[:buf.line_count])
		delete(buf.line_starts, buf.allocator)
		buf.line_starts = new_starts
	}
	buf.line_starts[buf.line_count] = byte_offset
	buf.line_count += 1
}

@(private = "file")
text_buffer_ensure_lines :: proc(buf: ^Text_Buffer) {
	if !buf.lines_dirty do return
	buf.line_count = 0
	text_buffer_push_line_start(buf, 0)

	// Scan prefix [0 ..< gap_start]
	for byte_idx in 0 ..< buf.gap_start {
		if buf.bytes[byte_idx] == '\n' {
			text_buffer_push_line_start(buf, u32(byte_idx + 1))
		}
	}
	// Scan suffix [gap_end ..< len(bytes)] mapped back to logical offsets
	gap_len := buf.gap_end - buf.gap_start
	for raw_idx in buf.gap_end ..< len(buf.bytes) {
		if buf.bytes[raw_idx] == '\n' {
			logical_next := u32(raw_idx - gap_len + 1)
			text_buffer_push_line_start(buf, logical_next)
		}
	}
	buf.lines_dirty = false
}

// =================================================================================================
// Public 6-Op Decoupled Seam (Renderer & Editor Input ONLY Call These Procs)
// =================================================================================================

@(require_results)
text_buffer_len :: proc(buf: ^Text_Buffer) -> int {
	return len(buf.bytes) - (buf.gap_end - buf.gap_start)
}

@(require_results)
text_buffer_line_count :: proc(buf: ^Text_Buffer) -> int {
	text_buffer_ensure_lines(buf)
	return buf.line_count
}

// Returns [start_byte, end_byte) of `line_idx` EXCLUDING trailing '\n' (and '\r' for CRLF).
@(require_results)
text_buffer_line_range :: proc(buf: ^Text_Buffer, line_idx: int) -> (start_byte, end_byte: int) {
	text_buffer_ensure_lines(buf)
	assert(line_idx >= 0 && line_idx < buf.line_count)
	start_byte = int(buf.line_starts[line_idx])
	if line_idx + 1 < buf.line_count {
		end_byte = int(buf.line_starts[line_idx + 1]) - 1 // Strip '\n'
	} else {
		end_byte = text_buffer_len(buf)
	}
	if end_byte > start_byte {
		tail_byte: [1]u8
		_ = text_buffer_read_range(buf, end_byte - 1, end_byte, tail_byte[:])
		if tail_byte[0] == '\r' do end_byte -= 1
	}
	return start_byte, end_byte
}

// Binary search: UTF-8 byte offset -> 0-based line index in O(log L).
@(require_results)
text_buffer_line_from_byte :: proc(buf: ^Text_Buffer, byte_offset: int) -> int {
	text_buffer_ensure_lines(buf)
	target := u32(clamp(byte_offset, 0, text_buffer_len(buf)))
	idx, found := slice.binary_search(buf.line_starts[:buf.line_count], target)
	if found do return idx
	return max(idx - 1, 0)
}

// Copies logical byte range [start_byte, end_byte) into `dst` (hides gap boundary completely).
@(require_results)
text_buffer_read_range :: proc(buf: ^Text_Buffer, start_byte, end_byte: int, dst: []u8) -> string {
	total := text_buffer_len(buf)
	lo    := clamp(start_byte, 0, total)
	hi    := clamp(end_byte, lo, total)
	want  := min(hi - lo, len(dst))
	if want <= 0 do return ""

	written := 0
	if lo < buf.gap_start {
		head_end := min(lo + want, buf.gap_start)
		head_len := head_end - lo
		copy(dst[:head_len], buf.bytes[lo:head_end])
		written = head_len
	}
	rem := want - written
	if rem > 0 {
		suffix_logical := max(lo, buf.gap_start) - buf.gap_start
		raw_start      := buf.gap_end + suffix_logical
		copy(dst[written : written + rem], buf.bytes[raw_start : raw_start + rem])
		written += rem
	}
	return string(dst[:written])
}

text_buffer_insert :: proc(buf: ^Text_Buffer, byte_offset: int, text: string) {
	if len(text) == 0 do return
	text_buffer_move_gap(buf, byte_offset)
	text_buffer_ensure_gap(buf, len(text))
	copy(buf.bytes[buf.gap_start : buf.gap_start + len(text)], transmute([]u8)text)
	buf.gap_start  += len(text)
	buf.lines_dirty = true
	buf.revision   += 1
}

text_buffer_delete :: proc(buf: ^Text_Buffer, start_byte, end_byte: int) {
	total := text_buffer_len(buf)
	lo    := clamp(start_byte, 0, total)
	hi    := clamp(end_byte, lo, total)
	if hi <= lo do return
	text_buffer_move_gap(buf, lo)
	buf.gap_end    += (hi - lo)
	buf.lines_dirty = true
	buf.revision   += 1
}

@(test)
test_gap_text_buffer_ops_and_lines :: proc(testing_ctx: ^testing.T) {
	buf: Text_Buffer
	text_buffer_init(&buf, "alpha\nbeta\r\ngamma")
	defer text_buffer_shutdown(&buf)

	testing.expect_value(testing_ctx, text_buffer_line_count(&buf), 3)

	scratch: [128]u8
	s1, e1 := text_buffer_line_range(&buf, 1)
	testing.expect_value(testing_ctx, text_buffer_read_range(&buf, s1, e1, scratch[:]), "beta")

	// Insert in middle (moves gap backward), then delete across a newline
	text_buffer_insert(&buf, 5, "_one")
	text_buffer_delete(&buf, 9, 14) // Deletes "\nbeta"

	full := text_buffer_read_range(&buf, 0, text_buffer_len(&buf), scratch[:])
	testing.expect_value(testing_ctx, full, "alpha_one\r\ngamma")
	testing.expect_value(testing_ctx, text_buffer_line_count(&buf), 2)
	testing.expect_value(testing_ctx, text_buffer_line_from_byte(&buf, 11), 1)
}
