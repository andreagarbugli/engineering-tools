#+build !js
package base

import "core:testing"

@(test)
test_text_find :: proc(t: ^testing.T) {
    Case :: struct { text, query: string, first, last: int, ok: bool }
    for c in ([?]Case{
        { "PLC_Axis_0042", "axis",  4, 8, true },
        { "aab",           "ab",    1, 3, true }, // Starts again inside the failed try
        { "Größe",         "ÖSS",   0, 0, false },
        { "Größe",         "ÖßE",   2, 7, true }, // 2 bytes per letter, but the last
        { "abc",           "abcd",  0, 0, false },
        { "",              "",      0, 0, true },
    }) {
        first, last, ok := text_find(c.text, c.query)
        testing.expectf(t, first == c.first && last == c.last && ok == c.ok, "%q in %q: %d %d %v", c.query, c.text, first, last, ok)
    }
}

@(test)
test_text_has_words :: proc(t: ^testing.T) {
    testing.expect(t, text_has_words("PLC_Axis_0042", " 42  axis "))
    testing.expect(t, !text_has_words("PLC_Axis_0042", "axis 43"))
    testing.expect(t, text_has_words("PLC_Axis_0042", " "))
}

@(test)
test_event_queue_coalesces_per_pointer_id :: proc(t: ^testing.T) {
    q: Event_Queue
    win := Window_Handle{ index = 1, gen = 1 }
    event_push(&q, { kind = .Mouse_Move, window = win, pointer_kind = .Touch, pointer_id = 1, pos_px = { 10, 10 } })
    event_push(&q, { kind = .Mouse_Move, window = win, pointer_kind = .Touch, pointer_id = 1, pos_px = { 12, 14 } })
    event_push(&q, { kind = .Mouse_Move, window = win, pointer_kind = .Touch, pointer_id = 2, pos_px = { 50, 60 } })
    testing.expect_value(t, q.tail - q.head, u32(2))
    testing.expect_value(t, q.items[0].pos_px, [2]f32{ 12, 14 })
    testing.expect_value(t, q.items[1].pointer_id, u32(2))
}

@(test)
test_spsc_ring_full_and_wrap :: proc(t: ^testing.T) {
    ring: SPSC_Ring(u32, 4)
    #assert(offset_of(ring.cons) == 0)
    #assert(offset_of(ring.prod) == CACHE_LINE_BYTES)
    #assert(offset_of(ring.items) == 2 * CACHE_LINE_BYTES)

    // All slots fill, one more fails, over several wraps.
    for cycle in u32(0) ..< 5 {
        for i in u32(0) ..< 4 {
            testing.expect(t, spsc_push(&ring, cycle * 10 + i))
        }

        testing.expect(t, !spsc_push(&ring, 999))
        for i in u32(0) ..< 4 {
            v, ok := spsc_pop(&ring)
            testing.expect(t, ok && v == cycle * 10 + i)
        }

        _, empty_ok := spsc_pop(&ring)
        testing.expect(t, !empty_ok)
    }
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

    text_buffer_insert(&buf, 5, "_one")
    text_buffer_delete(&buf, 9, 14) // Deletes "\nbeta"

    full := text_buffer_read_range(&buf, 0, text_buffer_len(&buf), scratch[:])
    testing.expect_value(testing_ctx, full, "alpha_one\r\ngamma")
    testing.expect_value(testing_ctx, text_buffer_line_count(&buf), 2)
    testing.expect_value(testing_ctx, text_buffer_line_from_byte(&buf, 11), 1)
}

// The patched index must equal a full scan after any mix of edits.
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

        full       := text_buffer_view_range(&buf, 0, text_buffer_len(&buf))
        line_count := text_buffer_line_count(&buf)
        line       := 0
        ok         := text_buffer_line_start(&buf, 0) == 0
        for byte_idx in 0 ..< len(full) {
            if full[byte_idx] != '\n' do continue
            line += 1
            ok = ok && line < line_count && text_buffer_line_start(&buf, line) == byte_idx + 1
        }
        testing.expect(testing_ctx, ok && line + 1 == line_count, "line index differs from a full scan")
        if !ok do break
        free_all(context.temp_allocator)
    }
}

@(test)
test_generic_undo_tree_branch_and_compact :: proc(testing_ctx: ^testing.T) {
    tree: Undo_Tree(int)
    undo_tree_init(&tree, capacity = 6)
    defer undo_tree_shutdown(&tree)

    _ = undo_tree_push(&tree, 10, 1.0)
    _ = undo_tree_push(&tree, 20, 2.0)
    undone, undo_ok := undo_tree_step_undo(&tree)
    testing.expect(testing_ctx, undo_ok && undone.payload == 20)

    branch_idx := undo_tree_push(&tree, 30, 3.0)
    testing.expect_value(testing_ctx, tree.nodes[branch_idx].sibling_next, u32(2))

    // Past the capacity the latest commits stay.
    for val in 40 ..= 80 {
        _ = undo_tree_push(&tree, val, f64(val))
    }
    testing.expect(testing_ctx, tree.count <= 6)
    top_node, top_ok := undo_tree_step_undo(&tree)
    testing.expect(testing_ctx, top_ok && top_node.payload == 80)
}
