package framework

/*
1. Option A (Pool Handle Ring) vs Option B (In-Place Reserve/Commit) — Which Is Better?
You actually don’t need a flag or two implementations — one SPSC_Ring($T, $N) covers all three:
By-value (spsc_push/spsc_pop): Best for small/medium PODs (Analysis_Job, OS_Event, infrequent Analysis_Report). Simplest.
Option B (spsc_reserve/spsc_commit + spsc_peek/spsc_consume): Just 4 extra procs on the same SPSC_Ring($T, $N) (in fact spsc_push/spsc_pop are 3-line wrappers around them). Best for ordered FIFO large payloads (audio/telemetry frames) — zero copy, no external pool.
Option A (SPSC_Ring(u32, N) + external slab/pool): Same SPSC_Ring instantiated with T = u32. Only needed when items must be freed out-of-order (e.g., holding onto packet #3 while releasing packets #4–#9 — a FIFO ring can’t free slot 3 out of order).
*/

import "core:sync"

// NOTE(garbu): 64 B on x86-64/most ARM64; Apple Silicon uses 128 B coherency granules.
CACHE_LINE_BYTES :: 128 when ODIN_OS == .Darwin && ODIN_ARCH == .arm64 else 64

@(private = "file")
SPSC_Consumer_Line :: struct #align(CACHE_LINE_BYTES) {
    head:        u32, // Release by the consumer, Acquire by the producer
    cached_tail: u32, // Consumer's own copy of prod.tail
}

@(private = "file")
SPSC_Producer_Line :: struct #align(CACHE_LINE_BYTES) {
    tail:        u32, // Release by the producer, Acquire by the consumer
    cached_head: u32, // Producer's own copy of cons.head
}

#assert(size_of(SPSC_Consumer_Line) == CACHE_LINE_BYTES)
#assert(size_of(SPSC_Producer_Line) == CACHE_LINE_BYTES)

// Lock-free single producer, single consumer ring. N is a power of 2, all slots are used.
SPSC_Ring :: struct($T: typeid, $N: int) where (N > 0) && ((N & (N - 1)) == 0) {
    cons:  SPSC_Consumer_Line, // One cache line per side
    prod:  SPSC_Producer_Line,
    items: [N]T,
}

// Producer thread only. False = full.
spsc_push :: proc(r: ^SPSC_Ring($T, $N), item: T) -> bool {
    tail := sync.atomic_load_explicit(&r.prod.tail, .Relaxed)
    if (tail - r.prod.cached_head) >= u32(N) {
        // Reads the other side's cache line only when the ring looks full.
        r.prod.cached_head = sync.atomic_load_explicit(&r.cons.head, .Acquire)
        if (tail - r.prod.cached_head) >= u32(N) do return false
    }

    r.items[tail & u32(N - 1)] = item
    // Release: the item is visible before the new tail.
    sync.atomic_store_explicit(&r.prod.tail, tail + 1, .Release)
    return true
}

// Consumer thread only. False = empty.
@(require_results)
spsc_pop :: proc(r: ^SPSC_Ring($T, $N)) -> (item: T, ok: bool) {
    head := sync.atomic_load_explicit(&r.cons.head, .Relaxed)
    if head == r.cons.cached_tail {
        r.cons.cached_tail = sync.atomic_load_explicit(&r.prod.tail, .Acquire)
        if head == r.cons.cached_tail do return {}, false
    }

    item = r.items[head & u32(N - 1)]
    // Release: done with the slot before the producer reuses it.
    sync.atomic_store_explicit(&r.cons.head, head + 1, .Release)
    return item, true
}

import "core:testing"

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
