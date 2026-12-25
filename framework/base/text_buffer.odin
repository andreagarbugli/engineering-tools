package base

import "core:mem"
import "core:strings"

// =================================================================================================
// Text Buffer: gap buffer with a line index. The editor only uses the procs of the public part below.
// =================================================================================================

TEXT_BUFFER_INITIAL_GAP_BYTES :: 4096
TEXT_BUFFER_INITIAL_LINES_CAP :: 256

Text_Buffer :: struct {
	allocator:      mem.Allocator,
	bytes:          []u8,          // [0, gap_start) + gap + [gap_end, len)
	gap_start:      int,
	gap_end:        int,

	// Gap-buffered line index: O(1) edits at the caret even in 100k+ line files.
	// [0, line_gap_start) holds byte offsets from start;
	// [line_gap_end, cap) holds (total_len - byte_offset) from end (invariant to edits before it).
	line_starts:    []u32,
	line_gap_start: int,
	line_gap_end:   int,
	revision:       u64,
}

text_buffer_init :: proc(
	buf: ^Text_Buffer,
	initial: string = "",
	allocator := context.allocator,
) {
	assert(buf != nil)
	assert(u64(len(initial)) <= u64(max(u32)), "Text_Buffer exceeds u32 byte offset range")
	buf^ = {}
	buf.allocator = allocator

	cap_bytes := max(len(initial) + TEXT_BUFFER_INITIAL_GAP_BYTES, TEXT_BUFFER_INITIAL_GAP_BYTES)
	buf.bytes = make([]u8, cap_bytes, allocator)
	if len(initial) > 0 {
		copy(buf.bytes[:len(initial)], transmute([]u8)initial)
	}
	buf.gap_start = len(initial)
	buf.gap_end   = cap_bytes

	added       := strings.count(initial, "\n")
	line_cap    := max(TEXT_BUFFER_INITIAL_LINES_CAP, added + 1 + TEXT_BUFFER_INITIAL_LINES_CAP)
	buf.line_starts    = make([]u32, line_cap, allocator)
	buf.line_starts[0] = 0
	buf.line_gap_start = 1
	buf.line_gap_end   = line_cap
	if added > 0 {
		for byte_idx in 0 ..< len(initial) {
			if initial[byte_idx] != '\n' do continue
			buf.line_starts[buf.line_gap_start] = u32(byte_idx + 1)
			buf.line_gap_start += 1
		}
	}
	buf.revision = 1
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

@(private, require_results)
text_buffer_line_start :: proc(buf: ^Text_Buffer, line_idx: int) -> int {
	if line_idx < buf.line_gap_start do return int(buf.line_starts[line_idx])
	return text_buffer_len(buf) - int(buf.line_starts[line_idx + (buf.line_gap_end - buf.line_gap_start)])
}

@(private = "file")
text_buffer_move_line_gap :: proc(buf: ^Text_Buffer, target_line, total_len: int) {
	count := text_buffer_line_count(buf)
	pos   := clamp(target_line, 1, count)
	for buf.line_gap_start > pos {
		buf.line_gap_start -= 1
		buf.line_gap_end   -= 1
		buf.line_starts[buf.line_gap_end] = u32(total_len) - buf.line_starts[buf.line_gap_start]
	}
	for buf.line_gap_start < pos {
		buf.line_starts[buf.line_gap_start] = u32(total_len) - buf.line_starts[buf.line_gap_end]
		buf.line_gap_start += 1
		buf.line_gap_end   += 1
	}
}

@(private = "file")
text_buffer_ensure_line_gap :: proc(buf: ^Text_Buffer, needed_lines: int) {
	if buf.line_gap_end - buf.line_gap_start >= needed_lines do return

	old_cap  := len(buf.line_starts)
	tail_len := old_cap - buf.line_gap_end
	new_cap  := max(old_cap * 2, old_cap + needed_lines + TEXT_BUFFER_INITIAL_LINES_CAP)

	new_starts := make([]u32, new_cap, buf.allocator)
	copy(new_starts[:buf.line_gap_start], buf.line_starts[:buf.line_gap_start])
	new_gap_end := new_cap - tail_len
	if tail_len > 0 {
		copy(new_starts[new_gap_end:], buf.line_starts[buf.line_gap_end:])
	}
	delete(buf.line_starts, buf.allocator)
	buf.line_starts  = new_starts
	buf.line_gap_end = new_gap_end
}

// line_count when there is none.
@(private = "file")
text_buffer_first_line_after :: proc(buf: ^Text_Buffer, byte_offset: int) -> int {
	lo, hi := 0, text_buffer_line_count(buf)
	for lo < hi {
		mid := (lo + hi) / 2
		if text_buffer_line_start(buf, mid) > byte_offset { hi = mid } else { lo = mid + 1 }
	}
	return lo
}

// =================================================================================================
// Public
// =================================================================================================

@(require_results)
text_buffer_len :: proc(buf: ^Text_Buffer) -> int {
	return len(buf.bytes) - (buf.gap_end - buf.gap_start)
}

@(require_results)
text_buffer_line_count :: proc(buf: ^Text_Buffer) -> int {
	return len(buf.line_starts) - (buf.line_gap_end - buf.line_gap_start)
}

// Without the newline ("\n" or "\r\n").
@(require_results)
text_buffer_line_range :: proc(buf: ^Text_Buffer, line_idx: int) -> (start_byte, end_byte: int) {
	count := text_buffer_line_count(buf)
	assert(line_idx >= 0 && line_idx < count)
	start_byte = text_buffer_line_start(buf, line_idx)
	if line_idx + 1 < count {
		end_byte = text_buffer_line_start(buf, line_idx + 1) - 1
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

// Binary search.
@(require_results)
text_buffer_line_from_byte :: proc(buf: ^Text_Buffer, byte_offset: int) -> int {
	return max(text_buffer_first_line_after(buf, clamp(byte_offset, 0, text_buffer_len(buf))) - 1, 0)
}

// Points into the buffer, or to a copy when the gap cuts the range. Valid until the next edit.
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
	old_total := text_buffer_len(buf)
	assert(u64(old_total) + u64(len(text)) <= u64(max(u32)), "Text_Buffer exceeds u32 byte offset range")
	pos   := clamp(byte_offset, 0, old_total)
	first := text_buffer_first_line_after(buf, pos)
	text_buffer_move_line_gap(buf, first, old_total)

	text_buffer_move_gap(buf, pos)
	text_buffer_ensure_gap(buf, len(text))
	copy(buf.bytes[buf.gap_start : buf.gap_start + len(text)], transmute([]u8)text)
	buf.gap_start += len(text)
	buf.revision  += 1

	added := strings.count(text, "\n")
	if added > 0 {
		text_buffer_ensure_line_gap(buf, added)
		for byte_idx in 0 ..< len(text) {
			if text[byte_idx] != '\n' do continue
			buf.line_starts[buf.line_gap_start] = u32(pos + byte_idx + 1)
			buf.line_gap_start += 1
		}
	}
}

text_buffer_delete :: proc(buf: ^Text_Buffer, start_byte, end_byte: int) {
	old_total := text_buffer_len(buf)
	lo        := clamp(start_byte, 0, old_total)
	hi        := clamp(end_byte, lo, old_total)
	if hi <= lo do return

	first := text_buffer_first_line_after(buf, lo)
	last  := text_buffer_first_line_after(buf, hi)
	text_buffer_move_line_gap(buf, first, old_total)
	buf.line_gap_end += (last - first)

	text_buffer_move_gap(buf, lo)
	buf.gap_end  += (hi - lo)
	buf.revision += 1
}
