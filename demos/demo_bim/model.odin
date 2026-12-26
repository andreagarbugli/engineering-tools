package main

import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:sync"
import "core:thread"
import "core:time"
import "../../examples/shared/view3d"
import "../../framework/app"
import "../../framework/base"

// =================================================================================================
// A district of buildings as one flat table, and the thread that fills it.
//
// A row is exactly what the GPU reads, so uploading is a copy. Rows of one storey of one building lie together: a chunk.
// The camera, a click and the totals look at chunks first, and at rows only where they must.
// A real app would read IFC here. The rest would stay: parse on the worker, hand over whole chunks.
// =================================================================================================

ELEMENT_COUNT_MAX :: 1_000_000
BUILDING_MAX      :: 128
STOREY_MAX        :: 16
CHUNK_COUNT_MAX   :: BUILDING_MAX * STOREY_MAX
CHUNK_ELEMENT_MAX :: 1024
READY_COUNT_MAX   :: 4096 // Power of 2
JOB_COUNT_MAX     :: 16
STOREY_HEIGHT_M   :: f32(3.5)
BUILDING_SIZE_M   :: [2]f32{24, 16}
STREET_M          :: f32(12)
WEEK_LAST         :: 90
LOD_STEP_COUNT    :: 9
LOD_STEP_FIRST_M  :: f32(0.05) // Step 0 = everything, step 1 = from this size, each further step twice that

Category :: enum u8 { Slab, Column, Beam, Wall, Window, Door, Duct, Light, Sprinkler, Furniture }

// HLSL takes it apart with shifts, lowest bits first.
Info :: bit_field u32 {
    category:   Category | 4,
    storey:     u8       | 5,
    building:   u8       | 7,
    is_bearing: bool     | 1,
    week:       u8       | 8, // When it is built
}

Element :: struct {
    center_m: [3]f32, // From SITE_ORIGIN_M
    yaw_rad:  f32,
    size_m:   [3]f32,
    info:     Info,
    id:       u32, // Row + 1, so 0 is none
}
#assert(size_of(Element) == 36)

Total :: struct {
    count:     u32,
    volume_m3: f32,
    week:      u8, // The same for all of one category in one chunk
}

CHUNK_SHAPES :: [2]view3d.Shape{.Box, .Cylinder}

Chunk :: struct {
    first:           u32, // Boxes, then cylinders, each from large to small: far away only the first ones are drawn
    count:           [2]u32,
    lod_counts:      [2][LOD_STEP_COUNT]u16, // How many are at least that large. Asking the rows costs a cache miss per question
    low_m, high_m:   [3]f32,
    totals:          [Category]Total,
    building:        u8,
    storey:          u8,
}

Model :: struct {
    elements: [ELEMENT_COUNT_MAX]Element,
    chunks:   [CHUNK_COUNT_MAX]Chunk,
}

Load_Job :: struct {
    load_id:        u32,
    building_count: i32,
}

Ready :: struct {
    load_id:   u32,
    chunk_idx: u32,
    is_last:   bool,
}

// Who may touch the model: the loader every chunk it has not handed over, the UI thread every chunk it got.
Loader :: struct {
    model:         ^Model,
    pending:       [CHUNK_ELEMENT_MAX]Element, // The loader's own
    pending_shape: [CHUNK_ELEMENT_MAX]view3d.Shape,
    pending_count: int,
    thread_handle: ^thread.Thread,
    wake_sema:     sync.Sema,
    stop_flag:     bool, // Atomic
    newest_id:     u32,  // Atomic: load_id of the last job. Work for an older one is given up
    wake_app:      ^app.App,
    jobs:          base.SPSC_Ring(Load_Job, JOB_COUNT_MAX),
    ready:         base.SPSC_Ring(Ready, READY_COUNT_MAX),
}

// How large it looks: the middle side. A long thin pipe is small, a slab is large.
@(require_results)
element_visual_size :: proc(size_m: [3]f32) -> f32 {
    return size_m.x + size_m.y + size_m.z - max(size_m.x, size_m.y, size_m.z) - min(size_m.x, size_m.y, size_m.z)
}

// The step that leaves out nothing of at least this size.
@(require_results)
lod_step :: proc(size_min_m: f32) -> int {
    if size_min_m < LOD_STEP_FIRST_M do return 0
    return min(int(math.log2(size_min_m / LOD_STEP_FIRST_M)) + 1, LOD_STEP_COUNT - 1)
}

@(private = "file")
push :: proc(loader: ^Loader, base_info: Info, category: Category, shape: view3d.Shape, center_m, size_m: [3]f32, yaw_rad: f32 = 0, is_bearing := false) {
    WEEKS := [Category]u8{.Slab = 0, .Column = 0, .Beam = 1, .Wall = 4, .Duct = 5, .Window = 6, .Door = 8, .Light = 9, .Sprinkler = 9, .Furniture = 11}
    assert(loader.pending_count < CHUNK_ELEMENT_MAX)
    info                := base_info
    info.category        = category
    info.is_bearing      = is_bearing
    info.week           += WEEKS[category]
    loader.pending[loader.pending_count]       = {center_m = center_m, yaw_rad = yaw_rad, size_m = size_m, info = info}
    loader.pending_shape[loader.pending_count] = shape
    loader.pending_count += 1
}

// One storey of one building into `pending`.
@(private = "file")
storey_make :: proc(loader: ^Loader, corner_m: [3]f32, building, storey: int) {
    loader.pending_count = 0
    info := Info{building = u8(building), storey = u8(storey), week = u8((building % 12) * 4 + storey * 2)}
    size := BUILDING_SIZE_M
    h    := STOREY_HEIGHT_M
    at   :: proc(corner_m: [3]f32, x, y, z: f32) -> [3]f32 { return corner_m + {x, y, z} }

    push(loader, info, .Slab, .Box, at(corner_m, size.x * 0.5, size.y * 0.5, -0.15), {size.x, size.y, 0.3}, 0, true)
    for x in 0 ..= 6 do for y in 0 ..= 4 {
        push(loader, info, .Column, .Cylinder, at(corner_m, 0.4 + f32(x) * (size.x - 0.8) / 6, 0.4 + f32(y) * (size.y - 0.8) / 4, h * 0.5 - 0.15), {0.4, 0.4, h - 0.3}, 0, true)
    }
    for y in 0 ..= 4 do push(loader, info, .Beam, .Box, at(corner_m, size.x * 0.5, 0.4 + f32(y) * (size.y - 0.8) / 4, h - 0.5), {size.x - 0.8, 0.25, 0.4}, 0, true)
    for x in 0 ..= 6 do push(loader, info, .Beam, .Box, at(corner_m, 0.4 + f32(x) * (size.x - 0.8) / 6, size.y * 0.5, h - 0.5), {0.25, size.y - 0.8, 0.4}, 0, true)

    // Glass all around, a frame between two panes
    for side in 0 ..< 4 {
        length := size.x if side % 2 == 0 else size.y
        count  := int(length / 1.6)
        for idx in 0 ..< count {
            along := (f32(idx) + 0.5) * length / f32(count)
            pos   := [4][2]f32{{along, 0}, {size.x, along}, {along, size.y}, {0, along}}[side]
            flat  := side % 2 == 0
            wide  := length / f32(count) - 0.08
            push(loader, info, .Window, .Box, at(corner_m, pos.x, pos.y, h * 0.5 - 0.15), {wide if flat else 0.04, 0.04 if flat else wide, h - 0.4})
            edge  := pos + ([2]f32{length / f32(count) * 0.5, 0} if flat else [2]f32{0, length / f32(count) * 0.5})
            push(loader, info, .Wall, .Box, at(corner_m, edge.x, edge.y, h * 0.5 - 0.15), {0.08, 0.08, h - 0.4})
            push(loader, info, .Wall, .Box, at(corner_m, pos.x, pos.y, 0.4), {wide if flat else 0.2, 0.2 if flat else wide, 0.05}) // Sill
        }
    }

    // Rooms on both sides of a corridor. The core with the stairs carries load
    for idx in 1 ..< 8 {
        x := f32(idx) * size.x / 8
        if idx == 4 do continue
        push(loader, info, .Wall, .Box, at(corner_m, x, size.y * 0.21, h * 0.5 - 0.35), {0.12, size.y * 0.40, h - 0.7})
        push(loader, info, .Wall, .Box, at(corner_m, x, size.y * 0.79, h * 0.5 - 0.35), {0.12, size.y * 0.40, h - 0.7})
    }
    push(loader, info, .Wall, .Box, at(corner_m, size.x * 0.44, size.y * 0.5, h * 0.5 - 0.15), {0.3, 3, h - 0.3}, 0, true)
    push(loader, info, .Wall, .Box, at(corner_m, size.x * 0.56, size.y * 0.5, h * 0.5 - 0.15), {0.3, 3, h - 0.3}, 0, true)
    for idx in 0 ..< 8 do for side in 0 ..< 2 {
        x, y := (f32(idx) + 0.5) * size.x / 8, size.y * (0.42 if side == 0 else 0.58)
        push(loader, info, .Door, .Box, at(corner_m, x - 0.6, y, 1.0), {0.9, 0.06, 2.0})
        push(loader, info, .Wall, .Box, at(corner_m, x + 0.8, y, h * 0.5 - 0.35), {1.6, 0.12, h - 0.7})
        push(loader, info, .Duct, .Box, at(corner_m, x, size.y * (0.02 if side == 0 else 0.98), 0.3), {1.2, 0.1, 0.5}) // Radiator
        for shelf in 0 ..< 3 do push(loader, info, .Furniture, .Box, at(corner_m, x + 1.2, size.y * (0.2 if side == 0 else 0.8), 0.5 + f32(shelf) * 0.6), {0.3, 1.6, 0.04})
        // Three desks per room, each with a chair
        for desk in 0 ..< 3 {
            dy  := size.y * (0.10 if side == 0 else 0.68) + f32(desk) * 1.7
            yaw := f32((idx * 7 + desk * 3 + storey) % 5 - 2) * 0.12
            push(loader, info, .Furniture, .Box, at(corner_m, x - 0.4, dy, 0.72), {1.5, 0.75, 0.05}, yaw)
            push(loader, info, .Furniture, .Box, at(corner_m, x + 0.7, dy, 0.45), {0.45, 0.45, 0.9}, yaw * 3)
        }
    }
    for idx in 0 ..< 4 do push(loader, info, .Duct, .Box, at(corner_m, size.x * 0.5, size.y * (0.2 + 0.2 * f32(idx)), h - 0.85), {size.x - 2, 0.5, 0.25})
    for idx in 0 ..< 6 do push(loader, info, .Duct, .Cylinder, at(corner_m, size.x * 0.46 + f32(idx) * 0.35, size.y * 0.45, h * 0.5 - 0.15), {0.15, 0.15, h - 0.3})
    for x in 0 ..< 12 do for y in 0 ..< 8 {
        px, py := (f32(x) + 0.5) * size.x / 12, (f32(y) + 0.5) * size.y / 8
        push(loader, info, .Light, .Box, at(corner_m, px, py, h - 0.38), {0.6, 0.6, 0.04})
        push(loader, info, .Sprinkler, .Cylinder, at(corner_m, px + 0.6, py, h - 0.45), {0.06, 0.06, 0.12})
    }
}

// `pending` sorted into its final place, with its bounds and totals.
@(private = "file")
chunk_store :: proc(loader: ^Loader, chunk: ^Chunk, first: u32, building, storey: int) {
    Row :: struct { size: f32, idx: i32, is_cylinder: bool }
    rows: [CHUNK_ELEMENT_MAX]Row
    for idx in 0 ..< loader.pending_count {
        rows[idx] = {element_visual_size(loader.pending[idx].size_m), i32(idx), loader.pending_shape[idx] == .Cylinder}
    }
    slice.sort_by(rows[:loader.pending_count], proc(a, b: Row) -> bool {
        if a.is_cylinder != b.is_cylinder do return b.is_cylinder
        return a.size > b.size if a.size != b.size else a.idx < b.idx
    })

    chunk^ = {first = first, low_m = max(f32), high_m = min(f32), building = u8(building), storey = u8(storey)}
    for row, idx in rows[:loader.pending_count] {
        element   := loader.pending[row.idx]
        element.id = first + u32(idx) + 1
        loader.model.elements[first + u32(idx)] = element
        shape_idx := 1 if row.is_cylinder else 0
        chunk.count[shape_idx] += 1
        for step in 0 ..= lod_step(row.size) do chunk.lod_counts[shape_idx][step] += 1

        reach        := element.size_m * 0.5
        if element.yaw_rad != 0 do reach.xy = linalg.length(reach.xy)
        chunk.low_m   = linalg.min(chunk.low_m, element.center_m - reach)
        chunk.high_m  = linalg.max(chunk.high_m, element.center_m + reach)
        total        := &chunk.totals[element.info.category]
        total.count  += 1
        total.week    = element.info.week
        total.volume_m3 += element.size_m.x * element.size_m.y * element.size_m.z * (math.PI / 4 if row.is_cylinder else 1)
    }
}

loader_init :: proc(loader: ^Loader, model: ^Model, wake_app: ^app.App) {
    loader.model, loader.wake_app = model, wake_app
    loader.thread_handle = thread.create_and_start_with_poly_data(loader, loader_main, name = "bim-loader")
}

// Before app.shutdown: a late wake would go to a window that is gone.
loader_shutdown :: proc(loader: ^Loader) {
    if loader.thread_handle == nil do return
    sync.atomic_store_explicit(&loader.stop_flag, true, .Release)
    sync.sema_post(&loader.wake_sema)
    thread.join(loader.thread_handle)
    thread.destroy(loader.thread_handle)
    loader.thread_handle = nil
}

// UI thread. False = the ring is full, try again next frame.
@(require_results)
loader_send :: proc(loader: ^Loader, job: Load_Job) -> (ok: bool) {
    sync.atomic_store_explicit(&loader.newest_id, job.load_id, .Relaxed) // Before the job: the loader drops a job that is not the newest
    if !base.spsc_push(&loader.jobs, job) do return false
    sync.sema_post(&loader.wake_sema)
    return true
}

@(private = "file")
loader_main :: proc(loader: ^Loader) {
    job: Load_Job
    for !sync.atomic_load_explicit(&loader.stop_flag, .Acquire) {
        has_job := false
        for newer in base.spsc_pop(&loader.jobs) do job, has_job = newer, true
        if !has_job {
            sync.sema_wait(&loader.wake_sema)
            continue
        }

        // Nearly a square of buildings, their storeys differ
        columns   := int(math.ceil(math.sqrt(f32(job.building_count))))
        first     := u32(0)
        chunk_idx := u32(0)
        for building in 0 ..< int(job.building_count) {
            // The user has asked for another model, or left
            if sync.atomic_load_explicit(&loader.newest_id, .Relaxed) != job.load_id || sync.atomic_load_explicit(&loader.stop_flag, .Acquire) do break
            column, row  := building % columns, building / columns
            step         := BUILDING_SIZE_M + STREET_M
            corner       := [2]f32{f32(column) - f32(columns) * 0.5, f32(row) - f32(columns) * 0.5} * step
            storey_count := 10 + (building * 5) % (STOREY_MAX - 9)
            for storey in 0 ..< storey_count {
                storey_make(loader, {corner.x, corner.y, 0.3 + f32(storey) * STOREY_HEIGHT_M}, building, storey)
                assert(first + u32(loader.pending_count) <= ELEMENT_COUNT_MAX)
                chunk_store(loader, &loader.model.chunks[chunk_idx], first, building, storey)
                is_last := building == int(job.building_count) - 1 && storey == storey_count - 1
                for !base.spsc_push(&loader.ready, Ready{job.load_id, chunk_idx, is_last}) {
                    if sync.atomic_load_explicit(&loader.stop_flag, .Acquire) do return
                    time.sleep(time.Millisecond) // The UI is behind
                }
                first     += u32(loader.pending_count)
                chunk_idx += 1
            }
            app.wake(loader.wake_app)
        }
    }
}
