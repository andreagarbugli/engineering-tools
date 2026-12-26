package latest

import "core:sync"

// =================================================================================================
// The newest value from one thread to one other, for values too big to copy through a base.SPSC_Ring. Neither side waits:
// three buffers, one being written, one being read, one in between. The writer swaps its own with the one in between when it
// is done, the reader when it wants the next. Values in the middle get lost, that is the point.
// Used by two demos so far; would fit into framework/base beside SPSC_Ring.
// =================================================================================================

@(private)
FRESH :: u32(4) // Beside the index: the reader has not seen it yet

Latest :: struct($T: typeid) {
    buffers: [3]T,
    between: u32, // Atomic: index of the buffer nobody holds, plus FRESH
    writing: u32, // Writer only
    reading: u32, // Reader only
}

init :: proc(l: ^Latest($T)) {
    l.writing, l.between, l.reading = 0, 1, 2
}

// Writer. Holds an old value: write all of it.
@(require_results)
write_begin :: proc(l: ^Latest($T)) -> ^T {
    return &l.buffers[l.writing]
}

// Writer. The value must not be touched after this.
write_end :: proc(l: ^Latest($T)) {
    // Release what was written, acquire the buffer the reader gave back
    l.writing = sync.atomic_exchange_explicit(&l.between, l.writing | FRESH, .Acq_Rel) &~ FRESH
}

// Writer. False = the last one was never looked at, so another one is a waste.
@(require_results)
is_seen :: proc(l: ^Latest($T)) -> bool {
    return sync.atomic_load_explicit(&l.between, .Relaxed) & FRESH == 0
}

// Reader. True = there is a newer one, and `read` now gives it.
@(require_results)
take :: proc(l: ^Latest($T)) -> (is_new: bool) {
    if sync.atomic_load_explicit(&l.between, .Relaxed) & FRESH == 0 do return false
    l.reading = sync.atomic_exchange_explicit(&l.between, l.reading, .Acq_Rel) &~ FRESH
    return true
}

// Reader. Stays as it is until the next `take`.
@(require_results)
read :: proc(l: ^Latest($T)) -> ^T {
    return &l.buffers[l.reading]
}
