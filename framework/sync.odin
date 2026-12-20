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
    head:        u32, // Written by consumer (Release), read by producer (Acquire)
    cached_tail: u32, // Consumer-private shadow of prod.tail (fills free padding)
}

@(private = "file")
SPSC_Producer_Line :: struct #align(CACHE_LINE_BYTES) {
    tail:        u32, // Written by producer (Release), read by consumer (Acquire)
    cached_head: u32, // Producer-private shadow of cons.head (fills free padding)
}

#assert(size_of(SPSC_Consumer_Line) == CACHE_LINE_BYTES)
#assert(size_of(SPSC_Producer_Line) == CACHE_LINE_BYTES)

// Cache-line-isolated lock-free SPSC ring (N must be a power of 2; uses all N slots).
SPSC_Ring :: struct($T: typeid, $N: int) where (N > 0) && ((N & (N - 1)) == 0) {
    cons:  SPSC_Consumer_Line, // Line 0: consumer-owned
    prod:  SPSC_Producer_Line, // Line 1: producer-owned
    items: [N]T,               // Line 2+: payload slots (never shares a line with prod.tail)
}

// Producer thread only: returns false if full.
spsc_push :: proc(r: ^SPSC_Ring($T, $N), item: T) -> bool {
    tail := sync.atomic_load_explicit(&r.prod.tail, .Relaxed)
    if (tail - r.prod.cached_head) >= u32(N) {
        // Refresh shadow from consumer's cache line only when ring appears full.
        r.prod.cached_head = sync.atomic_load_explicit(&r.cons.head, .Acquire)
        if (tail - r.prod.cached_head) >= u32(N) do return false
    }

    r.items[tail & u32(N - 1)] = item
    // Release ensures item bytes are visible before tail advances.
    sync.atomic_store_explicit(&r.prod.tail, tail + 1, .Release)
    return true
}

// Consumer thread only: returns false if empty.
@(require_results)
spsc_pop :: proc(r: ^SPSC_Ring($T, $N)) -> (item: T, ok: bool) {
    head := sync.atomic_load_explicit(&r.cons.head, .Relaxed)
    if head == r.cons.cached_tail {
        // Refresh shadow from producer's cache line only when ring appears empty.
        r.cons.cached_tail = sync.atomic_load_explicit(&r.prod.tail, .Acquire)
        if head == r.cons.cached_tail do return {}, false
    }

    item = r.items[head & u32(N - 1)]
    // Release ensures consumer finished reading slot before producer can reuse it.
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

    // Fill all 4 slots (0 wasted), verify 5th fails, pop & wrap across multiple cycles.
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
