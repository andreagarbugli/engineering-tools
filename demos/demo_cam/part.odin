package main

import "core:math"
import "core:math/linalg"

// =================================================================================================
// From numbers to a machined part: Part -> Path -> Stock. Millimetres, z up, the part stands on z = 0.
// Knows neither the UI nor the GPU.
// =================================================================================================

MOVE_COUNT_MAX      :: 32_768
STOCK_NX, STOCK_NY  :: 320, 224 // Cells
STOCK_MARGIN_MM     :: f32(4)   // Around the part
STOCK_TOP_MM        :: f32(1)   // Above it, taken off by facing
SAFE_ABOVE_MM       :: f32(5)
THROUGH_MM          :: f32(0.5) // Below the part, so nothing is left hanging
RAPID_MM_PER_MIN    :: f32(6000)
CORNER_SEGMENTS     :: 8
CIRCLE_SEGMENTS     :: 24
WALL_MIN_MM         :: f32(2)
EDGE_MM             :: f32(0.1)

Part :: struct {
    size_mm:         [3]f32,
    corner_mm:       f32, // Radius
    pocket_mm:       [3]f32, // Length, width, depth
    pocket_round_mm: f32,
    bore_mm:         f32, // Diameter, in the middle, all the way through
    hole_mm:         f32, // Diameter of the four in the corners
    hole_inset_mm:   f32, // From both edges
}

Tool :: struct {
    diameter_mm:   f32,
    step_down_mm:  f32,
    step_over_pct: f32, // Of the diameter
    feed_mm_min:   f32,
    plunge_mm_min: f32,
}

PART_DEFAULT :: Part{
    size_mm = {120, 80, 20}, corner_mm = 12, pocket_mm = {62, 42, 9}, pocket_round_mm = 9,
    bore_mm = 18, hole_mm = 9, hole_inset_mm = 12,
}
TOOL_DEFAULT :: Tool{diameter_mm = 6, step_down_mm = 3, step_over_pct = 45, feed_mm_min = 1200, plunge_mm_min = 400}

// Whatever was dragged or typed, the result is a part that can exist. In order: later sizes give way to earlier ones.
part_fix :: proc(part: ^Part) {
    for axis in 0 ..< 3 do part.size_mm[axis] = clamp(part.size_mm[axis], 30 if axis < 2 else 5, 200 if axis < 2 else 60)
    short := min(part.size_mm.x, part.size_mm.y)
    part.corner_mm     = clamp(part.corner_mm, 0, short * 0.5)
    part.hole_mm       = clamp(part.hole_mm, 0, short * 0.25)
    part.hole_inset_mm = clamp(part.hole_inset_mm, part.hole_mm * 0.5 + WALL_MIN_MM, short * 0.5 - part.hole_mm * 0.5)
    for axis in 0 ..< 2 do part.pocket_mm[axis] = clamp(part.pocket_mm[axis], 0, part.size_mm[axis] - WALL_MIN_MM * 2)
    part.pocket_mm.z     = clamp(part.pocket_mm.z, 0, part.size_mm.z - WALL_MIN_MM)
    part.pocket_round_mm = clamp(part.pocket_round_mm, 0, min(part.pocket_mm.x, part.pocket_mm.y) * 0.5)
    part.bore_mm         = clamp(part.bore_mm, 0, short - WALL_MIN_MM * 2)
}

// Distance to the edge of a rectangle with round corners, negative inside. cam.hlsl has the same.
@(require_results)
round_rect_distance :: proc(p, half: [2]f32, radius: f32) -> f32 {
    q := linalg.abs(p) - half + radius
    return linalg.length(linalg.max(q, 0)) + min(max(q.x, q.y), 0) - radius
}

// How high the finished part should be there, 0 in a hole. Not judged: outside, where the stock is waste, and right on an
// edge, where half of the cell belongs to either side.
@(require_results)
part_height :: proc(part: ^Part, p: [2]f32) -> (height_mm: f32, is_judged: bool) {
    outline := round_rect_distance(p, part.size_mm.xy * 0.5, part.corner_mm)
    pocket  := round_rect_distance(p, part.pocket_mm.xy * 0.5, part.pocket_round_mm)
    bore    := linalg.length(p) - part.bore_mm * 0.5
    hole    := linalg.length(linalg.abs(p) - part.size_mm.xy * 0.5 + part.hole_inset_mm) - part.hole_mm * 0.5
    if outline > -EDGE_MM || min(abs(pocket), abs(bore), abs(hole)) < EDGE_MM do return 0, false
    if bore < 0 || hole < 0                                                   do return 0, true
    return part.size_mm.z - (part.pocket_mm.z if pocket < 0 else 0), true
}

// =================================================================================================
// Toolpath
// =================================================================================================

Move_Kind :: enum u8 { Rapid, Plunge, Cut }
Operation :: enum u8 { Face, Pocket, Bore, Holes, Contour }

Move :: struct {
    to_mm: [3]f32, // The middle of the tool's end
    end_s: f32,
    kind:  Move_Kind,
    op:    Operation,
}

Path :: struct {
    moves:     [MOVE_COUNT_MAX]Move,
    count:     int,
    is_full:   bool, // Too long for the table: the rest is missing
    cut_mm:    f32,
    tool:      Tool,
    safe_mm:   f32,
    revision:  u32,
}

@(private = "file")
path_push :: proc(path: ^Path, kind: Move_Kind, op: Operation, to_mm: [3]f32) {
    if path.count >= MOVE_COUNT_MAX {
        path.is_full = true
        return
    }
    from_mm, start_s := [3]f32{0, 0, path.safe_mm}, f32(0)
    if path.count > 0 do from_mm, start_s = path.moves[path.count - 1].to_mm, path.moves[path.count - 1].end_s
    SPEEDS    := [Move_Kind]f32{.Rapid = RAPID_MM_PER_MIN, .Plunge = path.tool.plunge_mm_min, .Cut = path.tool.feed_mm_min}
    length_mm := linalg.length(to_mm - from_mm)
    if kind == .Cut do path.cut_mm += length_mm
    path.moves[path.count] = {to_mm = to_mm, end_s = start_s + length_mm / SPEEDS[kind] * 60, kind = kind, op = op}
    path.count += 1
}

// Up, across, and down again to a new start.
@(private = "file")
path_go :: proc(path: ^Path, op: Operation, to_mm: [3]f32) {
    if path.count > 0 {
        here := path.moves[path.count - 1].to_mm
        path_push(path, .Rapid, op, {here.x, here.y, path.safe_mm})
    }
    path_push(path, .Rapid, op, {to_mm.x, to_mm.y, path.safe_mm})
    path_push(path, .Plunge, op, to_mm)
}

// Once around, starting in the middle of the right side.
@(private = "file")
path_loop :: proc(path: ^Path, op: Operation, half: [2]f32, radius, z_mm: f32) {
    CENTER_SIGNS := [4][2]f32{{1, 1}, {-1, 1}, {-1, -1}, {1, -1}}
    for sign, corner in CENTER_SIGNS {
        for segment in 0 ..= CORNER_SEGMENTS {
            if radius == 0 && segment > 0 do break
            s, c := math.sincos((f32(corner) + f32(segment) / CORNER_SEGMENTS) * math.PI * 0.5)
            if radius == 0 do s, c = 0, 0
            at := sign * (half - radius) + {c, s} * radius
            path_push(path, .Cut, op, {at.x, at.y, z_mm})
        }
    }
    path_push(path, .Cut, op, {half.x, 0, z_mm})
}

// A round hole: rings from the inside out, each a screw line down with one flat turn at the end.
@(private = "file")
path_hole :: proc(path: ^Path, op: Operation, center: [2]f32, diameter_mm, from_z, to_z: f32) {
    tool  := &path.tool
    outer := (diameter_mm - tool.diameter_mm) * 0.5
    if outer < -0.001 do return // The tool does not fit: better metal left over than a hole too wide
    if outer <= 0.05 { // Only fits straight down, like a drill
        path_go(path, op, {center.x, center.y, from_z + 0.5})
        path_push(path, .Plunge, op, {center.x, center.y, to_z})
        return
    }
    step_over  := tool.diameter_mm * tool.step_over_pct / 100
    ring_count := int(math.ceil(outer / step_over))
    for ring in 1 ..= ring_count {
        radius := outer * f32(ring) / f32(ring_count)
        path_go(path, op, {center.x + radius, center.y, from_z + 0.5})
        turns  := int(math.ceil((from_z + 0.5 - to_z) / (tool.step_down_mm * 0.5)))
        for step in 1 ..= (turns + 1) * CIRCLE_SEGMENTS {
            s, c := math.sincos(f32(step) / CIRCLE_SEGMENTS * math.TAU)
            down := min(f32(step) / f32(turns * CIRCLE_SEGMENTS), 1)
            path_push(path, .Cut, op, {center.x + c * radius, center.y + s * radius, math.lerp(from_z + 0.5, to_z, down)})
        }
    }
}

path_make :: proc(path: ^Path, part: ^Part, tool: Tool) {
    path.count, path.is_full, path.cut_mm = 0, false, 0
    path.revision  += 1
    path.tool       = tool
    path.safe_mm    = part.size_mm.z + STOCK_TOP_MM + SAFE_ABOVE_MM
    radius_mm      := tool.diameter_mm * 0.5
    step_over_mm   := tool.diameter_mm * tool.step_over_pct / 100
    top_mm, half   := part.size_mm.z, part.size_mm.xy * 0.5

    // 1. Face: back and forth over the whole stock
    reach     := half + STOCK_MARGIN_MM
    row_count := int(math.ceil(reach.y * 2 / step_over_mm))
    path_go(path, .Face, {-reach.x - radius_mm - 1, -reach.y, top_mm})
    for row in 0 ..= row_count {
        y    := -reach.y + reach.y * 2 * f32(row) / f32(row_count)
        side := f32(1 if row % 2 == 0 else -1)
        path_push(path, .Cut, .Face, {-side * reach.x, y, top_mm})
        path_push(path, .Cut, .Face, {side * reach.x, y, top_mm})
    }

    // 2. Pocket: level by level, loops from the inside out
    pocket_half := part.pocket_mm.xy * 0.5
    if room := min(pocket_half.x, pocket_half.y) - radius_mm; room > 0 && part.pocket_mm.z > 0 {
        level_count := int(math.ceil(part.pocket_mm.z / tool.step_down_mm))
        loop_count  := int(math.ceil(room / step_over_mm))
        for level in 1 ..= level_count {
            z := top_mm - part.pocket_mm.z * f32(level) / f32(level_count)
            for loop in 0 ..< loop_count {
                inset     := radius_mm + room * f32(loop_count - 1 - loop) / f32(loop_count)
                loop_half := pocket_half - inset
                if loop == 0 do path_go(path, .Pocket, {loop_half.x, 0, z})
                else         do path_push(path, .Cut, .Pocket, {loop_half.x, 0, z})
                path_loop(path, .Pocket, loop_half, max(part.pocket_round_mm - inset, 0), z)
            }
        }
    }

    // 3. Bore and holes
    if part.bore_mm > 0 {
        in_pocket := min(pocket_half.x, pocket_half.y) >= part.bore_mm * 0.5
        path_hole(path, .Bore, {}, part.bore_mm, top_mm - (part.pocket_mm.z if in_pocket else 0), -THROUGH_MM)
    }
    if part.hole_mm > 0 do for sign in ([4][2]f32{{-1, -1}, {1, -1}, {1, 1}, {-1, 1}}) {
        path_hole(path, .Holes, sign * (half - part.hole_inset_mm), part.hole_mm, top_mm, -THROUGH_MM)
    }

    // 4. Contour: around the outside
    loop_half   := half + radius_mm
    level_count := int(math.ceil((top_mm + THROUGH_MM) / tool.step_down_mm))
    path_go(path, .Contour, {loop_half.x, 0, top_mm + 0.5})
    for level in 1 ..= level_count {
        z := top_mm - (top_mm + THROUGH_MM) * f32(level) / f32(level_count)
        path_push(path, .Plunge, .Contour, {loop_half.x, 0, z})
        path_loop(path, .Contour, loop_half, part.corner_mm + radius_mm, z)
    }
    end := path.moves[path.count - 1].to_mm
    path_push(path, .Rapid, .Contour, {end.x, end.y, path.safe_mm})
}

@(require_results)
path_duration_s :: proc(path: ^Path) -> f32 {
    return path.moves[path.count - 1].end_s if path.count > 0 else 0
}

// The move that runs at that time.
@(require_results)
path_find :: proc(path: ^Path, time_s: f32) -> (move_idx: int) {
    low, high := 0, max(path.count - 1, 0)
    for low < high {
        middle := (low + high) / 2
        if path.moves[middle].end_s < time_s do low = middle + 1
        else                                 do high = middle
    }
    return low
}

@(require_results)
path_tool_at :: proc(path: ^Path, move_idx: int, time_s: f32) -> [3]f32 {
    move    := path.moves[move_idx]
    from_mm := path.moves[move_idx - 1].to_mm if move_idx > 0 else [3]f32{0, 0, path.safe_mm}
    start_s := path.moves[move_idx - 1].end_s if move_idx > 0 else 0
    if move.end_s <= start_s do return move.to_mm
    return linalg.lerp(from_mm, move.to_mm, clamp((time_s - start_s) / (move.end_s - start_s), 0, 1))
}

// =================================================================================================
// Stock: one height per cell. Enough for a 3-axis mill, which can only cut from above.
// =================================================================================================

EXCESS_IGNORED_MM :: f32(0.05)

Stock :: struct {
    heights_mm:    [STOCK_NX * STOCK_NY]f32,
    count:         [2]int,
    cell_mm:       f32,
    low_mm:        [2]f32, // Outer corner of cell 0
    top_mm:        f32,
    tool_mm:       [3]f32, // Where the simulation stands
    move_idx:      int,
    time_s:        f32,
    path_revision: u32, // Of the path it follows
}

@(private = "file", require_results)
stock_cell_center :: proc(stock: ^Stock, x, y: int) -> [2]f32 {
    return stock.low_mm + ([2]f32{f32(x), f32(y)} + 0.5) * stock.cell_mm
}

@(private = "file")
stock_reset :: proc(stock: ^Stock, part: ^Part, path: ^Path) {
    if stock.path_revision != path.revision {
        stock.path_revision = path.revision
        size         := part.size_mm.xy + STOCK_MARGIN_MM * 2
        stock.cell_mm = max(size.x / STOCK_NX, size.y / STOCK_NY)
        stock.count   = {min(int(math.ceil(size.x / stock.cell_mm)), STOCK_NX), min(int(math.ceil(size.y / stock.cell_mm)), STOCK_NY)}
        stock.low_mm  = -size * 0.5
        stock.top_mm  = part.size_mm.z + STOCK_TOP_MM
    }
    stock.move_idx = 0
    stock.time_s   = 0
    stock.tool_mm  = {0, 0, path.safe_mm}
    for &height_mm in stock.heights_mm do height_mm = stock.top_mm
}

// All that a flat tool takes away on one straight line. From above that is a slot with round ends, so every row of cells
// has one first and one last cell: find these two instead of testing each cell.
@(private = "file")
stock_cut :: proc(stock: ^Stock, from_mm, to_mm: [3]f32, radius_mm: f32) {
    if min(from_mm.z, to_mm.z) >= stock.top_mm do return
    along  := to_mm.xy - from_mm.xy
    length := linalg.length(along)
    side   := [2]f32{-along.y, along.x} * (radius_mm / length if length > 1e-6 else 0)

    // A screw line has thousands of moves no longer than a cell. Each may be flat: they only sink by hundredths of a mm
    is_flat := from_mm.z == to_mm.z || length < stock.cell_mm * 2
    flat_mm := max(min(from_mm.z, to_mm.z), 0)

    y0     := clamp(int((min(from_mm.y, to_mm.y) - radius_mm - stock.low_mm.y) / stock.cell_mm), 0, stock.count.y)
    y1     := clamp(int((max(from_mm.y, to_mm.y) + radius_mm - stock.low_mm.y) / stock.cell_mm) + 1, 0, stock.count.y)
    #no_bounds_check for y in y0 ..< y1 {
        row_y     := stock.low_mm.y + (f32(y) + 0.5) * stock.cell_mm
        low, high := max(f32), min(f32)
        for end in ([2][3]f32{from_mm, to_mm}) {
            half := radius_mm * radius_mm - (row_y - end.y) * (row_y - end.y)
            if half < 0 do continue
            half      = math.sqrt(half)
            low, high = min(low, end.x - half), max(high, end.x + half)
        }
        if abs(along.y) > 1e-6 do for edge in ([2][2]f32{from_mm.xy + side, from_mm.xy - side}) {
            t := (row_y - edge.y) / along.y
            if t < 0 || t > 1 do continue
            x        := edge.x + along.x * t
            low, high = min(low, x), max(high, x)
        }
        if low > high do continue
        x0  := clamp(int(math.ceil((low - stock.low_mm.x) / stock.cell_mm - 0.5)), 0, stock.count.x)
        x1  := clamp(int(math.floor((high - stock.low_mm.x) / stock.cell_mm - 0.5)) + 1, 0, stock.count.x)
        row := stock.heights_mm[y * STOCK_NX:][:STOCK_NX]
        if is_flat {
            for &height_mm in row[x0:x1] do height_mm = min(height_mm, flat_mm)
            continue
        }
        for x in x0 ..< x1 { // On the way down: as deep as the tool is there
            p := stock_cell_center(stock, x, y) - from_mm.xy
            t := clamp(linalg.dot(p, along) / (length * length), 0, 1) if length > 1e-6 else 1
            row[x] = min(row[x], max(math.lerp(from_mm.z, to_mm.z, t), 0))
        }
    }
}

// Forward only cuts what is new. Backward starts over: material does not come back.
stock_run :: proc(stock: ^Stock, part: ^Part, path: ^Path, time_s: f32) {
    is_new_path := stock.path_revision != path.revision
    if !is_new_path && time_s == stock.time_s do return
    if is_new_path || time_s < stock.time_s do stock_reset(stock, part, path)
    radius_mm := path.tool.diameter_mm * 0.5
    last      := path_find(path, time_s)
    for move_idx in stock.move_idx ..< last {
        to_mm := path.moves[move_idx].to_mm
        stock_cut(stock, stock.tool_mm, to_mm, radius_mm)
        stock.tool_mm = to_mm
    }
    here := path_tool_at(path, last, time_s)
    stock_cut(stock, stock.tool_mm, here, radius_mm)
    stock.tool_mm, stock.move_idx, stock.time_s = here, last, time_s
}

@(require_results)
stock_compare :: proc(stock: ^Stock, part: ^Part) -> (left_mm3, lost_mm3: f32) {
    area_mm2 := stock.cell_mm * stock.cell_mm
    for y in 0 ..< stock.count.y do for x in 0 ..< stock.count.x {
        want_mm, is_judged := part_height(part, stock_cell_center(stock, x, y))
        excess_mm          := stock.heights_mm[y * STOCK_NX + x] - want_mm
        if !is_judged || abs(excess_mm) <= EXCESS_IGNORED_MM do continue
        if excess_mm > 0 do left_mm3 += excess_mm * area_mm2
        else             do lost_mm3 -= excess_mm * area_mm2
    }
    return left_mm3, lost_mm3
}
