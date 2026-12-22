package framework

import "core:mem"
import "core:strings"
import "core:testing"

// =================================================================================================
// Layer 2: Decoupled Text Buffer (Gap Buffer Backend + Incremental Line Index)
// Exposes a backend-agnostic 7-op UTF-8 byte-offset seam so Piece Table / Piece Tree / Rope can
// drop in underneath `kit_code_editor` without touching any rendering or input code.
// =================================================================================================

TEXT_BUFFER_INITIAL_GAP_BYTES :: 4096
TEXT_BUFFER_INITIAL_LINES_CAP :: 256

Text_Buffer :: struct {
	allocator:    mem.Allocator, // Document memory policy (heap, virtual.Arena, fixed mem.Arena, etc.)
	bytes:        []u8,          // Contiguous buffer: [0 ..< gap_start] + [gap_start ..< gap_end] + [gap_end ..< len]
	gap_start:    int,
	gap_end:      int,

	// Start byte offset of every line (line 0 always starts at 0). Scanned once at init, then patched by
	// every insert and delete, so typing costs O(lines after the caret) instead of a scan of the document.
	line_starts:  []u32,
	line_count:   int,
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
	buf.line_count  = 1
	buf.revision    = 1
	text_buffer_lines_inserted(buf, 0, initial)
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

// Index of the first line that starts after `byte_offset` (line_count when there is none).
@(private = "file")
text_buffer_first_line_after :: proc(buf: ^Text_Buffer, byte_offset: int) -> int {
	lo, hi := 0, buf.line_count
	for lo < hi {
		mid := (lo + hi) / 2
		if int(buf.line_starts[mid]) > byte_offset { hi = mid } else { lo = mid + 1 }
	}
	return lo
}

// `text` was inserted at `byte_offset`: later lines move down by its newlines and right by its length.
@(private = "file")
text_buffer_lines_inserted :: proc(buf: ^Text_Buffer, byte_offset: int, text: string) {
	added := strings.count(text, "\n")
	first := text_buffer_first_line_after(buf, byte_offset)

	if buf.line_count + added > len(buf.line_starts) {
		new_starts := make([]u32, max(len(buf.line_starts) * 2, buf.line_count + added), buf.allocator)
		copy(new_starts, buf.line_starts[:buf.line_count])
		delete(buf.line_starts, buf.allocator)
		buf.line_starts = new_starts
	}
	copy(buf.line_starts[first + added:], buf.line_starts[first:buf.line_count])
	buf.line_count += added
	for &start in buf.line_starts[first + added : buf.line_count] {
		start += u32(len(text))
	}

	if added == 0 do return
	next := first
	for byte_idx in 0 ..< len(text) {
		if text[byte_idx] != '\n' do continue
		buf.line_starts[next] = u32(byte_offset + byte_idx + 1)
		next += 1
	}
}

// Bytes [lo, hi) were deleted: lines whose newline was in there are gone, later ones move left.
@(private = "file")
text_buffer_lines_deleted :: proc(buf: ^Text_Buffer, lo, hi: int) {
	first := text_buffer_first_line_after(buf, lo)
	last  := text_buffer_first_line_after(buf, hi)
	copy(buf.line_starts[first:], buf.line_starts[last:buf.line_count])
	buf.line_count -= last - first
	for &start in buf.line_starts[first:buf.line_count] {
		start -= u32(hi - lo)
	}
}

// =================================================================================================
// Public 7-Op Decoupled Seam (Renderer & Editor Input ONLY Call These Procs)
// =================================================================================================

@(require_results)
text_buffer_len :: proc(buf: ^Text_Buffer) -> int {
	return len(buf.bytes) - (buf.gap_end - buf.gap_start)
}

@(require_results)
text_buffer_line_count :: proc(buf: ^Text_Buffer) -> int {
	return buf.line_count
}

// Returns [start_byte, end_byte) of `line_idx` EXCLUDING trailing '\n' (and '\r' for CRLF).
@(require_results)
text_buffer_line_range :: proc(buf: ^Text_Buffer, line_idx: int) -> (start_byte, end_byte: int) {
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
	return max(text_buffer_first_line_after(buf, clamp(byte_offset, 0, text_buffer_len(buf))) - 1, 0)
}

// Text of [start_byte, end_byte) without a length limit. Points straight into the buffer unless the gap
// cuts the range, which only the edited line sees; that one is copied. Valid until the next edit.
@(require_results)
text_buffer_view_range :: proc(
	buf: ^Text_Buffer,
	start_byte, end_byte: int,
	allocator := context.temp_allocator,
) -> string {
	total := text_buffer_len(buf)
	lo    := clamp(start_byte, 0, total)
	hi    := clamp(end_byte, lo, total)
	if hi <= buf.gap_start do return string(buf.bytes[lo:hi])
	if lo >= buf.gap_start {
		gap_len := buf.gap_end - buf.gap_start
		return string(buf.bytes[lo + gap_len : hi + gap_len])
	}
	return text_buffer_read_range(buf, lo, hi, make([]u8, hi - lo, allocator))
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
	buf.gap_start += len(text)
	buf.revision  += 1
	text_buffer_lines_inserted(buf, clamp(byte_offset, 0, text_buffer_len(buf) - len(text)), text)
}

text_buffer_delete :: proc(buf: ^Text_Buffer, start_byte, end_byte: int) {
	total := text_buffer_len(buf)
	lo    := clamp(start_byte, 0, total)
	hi    := clamp(end_byte, lo, total)
	if hi <= lo do return
	text_buffer_move_gap(buf, lo)
	buf.gap_end  += (hi - lo)
	buf.revision += 1
	text_buffer_lines_deleted(buf, lo, hi)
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

// The patched line index must equal a fresh scan of the document after any mix of edits.
@(test)
test_text_buffer_line_index_matches_full_scan :: proc(testing_ctx: ^testing.T) {
	buf: Text_Buffer
	text_buffer_init(&buf, "one\ntwo\n\nfour")
	defer text_buffer_shutdown(&buf)

	inserts := [?]string{ "a", "\n", "xy\nz", "\n\n", "long run without a newline", "\r\n" }
	rng: u32 = 0x1234_5678
	next :: proc(rng: ^u32, limit: int) -> int {
		rng^ = rng^ * 1664525 + 1013904223
		return int(rng^ >> 8) % max(limit, 1)
	}

	for _ in 0 ..< 2000 {
		total := text_buffer_len(&buf)
		if next(&rng, 3) == 0 {
			lo := next(&rng, total + 1)
			text_buffer_delete(&buf, lo, lo + next(&rng, 12))
		} else {
			text_buffer_insert(&buf, next(&rng, total + 1), inserts[next(&rng, len(inserts))])
		}

		full := text_buffer_view_range(&buf, 0, text_buffer_len(&buf))
		line := 0
		ok   := buf.line_starts[0] == 0
		for byte_idx in 0 ..< len(full) {
			if full[byte_idx] != '\n' do continue
			line += 1
			ok = ok && line < buf.line_count && int(buf.line_starts[line]) == byte_idx + 1
		}
		testing.expect(testing_ctx, ok && line + 1 == buf.line_count, "line index differs from a full scan")
		if !ok do break
		free_all(context.temp_allocator)
	}
}
