package main

import "base:intrinsics"
import "core:math"
import "core:math/linalg"
import "core:simd"

// =================================================================================================
// Wind tunnel: a lattice Boltzmann solver (D2Q9), one thread, no UI and no GPU.
//
// Every cell holds nine numbers: how much gas moves to each neighbour and how much stays. A step is
//   collide   Each cell moves its nine numbers towards the balance for its own density and speed
//   stream    Each number moves on to the neighbour it points at. At the body it comes back: that push is the force
// Everything is in cells and steps. Only ratios count, above all the Reynolds number.
// =================================================================================================

GRID_W, GRID_H   :: 448, 176
CELL_COUNT       :: GRID_W * GRID_H
LANES            :: 8
LINK_COUNT_MAX   :: 8192
WIND             :: f32(0.1)          // Cells per step. Sound does 0.58: stay well below
EDDY             :: f32(18 * math.SQRT_TWO * 0.02) // Smagorinsky: thickens the gas where eddies are smaller than a cell
SPEED_MAX        :: WIND * 4
BODY_MARGIN      :: f32(6)
SIZE_MIN         :: f32(8)
SIZE_MAX         :: f32(56)
REYNOLDS_MIN     :: f32(10)
REYNOLDS_MAX     :: f32(1000)

#assert(GRID_W % LANES == 0)

Lane :: #simd[LANES]f32
Dir  :: 9

@(rodata)
CX := [Dir]f32{0, 1, 0, -1, 0, 1, -1, -1, 1}
@(rodata)
CY := [Dir]f32{0, 0, 1, 0, -1, 1, 1, -1, -1}
@(rodata)
WEIGHTS := [Dir]f32{4.0 / 9, 1.0 / 9, 1.0 / 9, 1.0 / 9, 1.0 / 9, 1.0 / 36, 1.0 / 36, 1.0 / 36, 1.0 / 36}
@(rodata)
OPPOSITE := [Dir]u8{0, 3, 4, 1, 2, 7, 8, 5, 6}

Shape :: enum u8 { Cylinder, Box, Wing }

Body :: struct {
    pos:       [2]f32, // Cells, y up
    size:      f32,    // Diameter, side or chord
    angle_rad: f32,
    shape:     Shape,
}

Link :: struct {
    cell: u32, // Gas next to the body
    dir:  u8,  // Away from it
}

Solver :: struct {
    f:          [2][Dir][CELL_COUNT]f32,
    solid:      [CELL_COUNT]f32, // 1 = inside the body
    links:      [LINK_COUNT_MAX]Link,
    link_count: int,
    front:      int, // Which of f is current
    relax:      f32, // tau, from the Reynolds number
    force:      [2]f32,
    step:       i64,
}

// Below 0 = inside.
@(require_results)
body_distance :: proc(body: Body, at: [2]f32) -> f32 {
    s, c := math.sincos(-body.angle_rad) // Positive = nose up
    d    := at - body.pos
    p    := [2]f32{d.x * c + d.y * s, d.y * c - d.x * s}
    switch body.shape {
    case .Cylinder: return linalg.length(p) - body.size * 0.5
    case .Box:      return max(abs(p.x), abs(p.y)) - body.size * 0.5
    case .Wing: // NACA 0015, the nose into the wind
        x := p.x / body.size + 0.5
        if x < 0 || x > 1 do return linalg.length([2]f32{max(-x, x - 1) * body.size, p.y})
        half := 0.75 * (0.2969 * math.sqrt(x) - 0.1260 * x - 0.3516 * x * x + 0.2843 * x * x * x - 0.1036 * x * x * x * x)
        return abs(p.y) - half * body.size
    }
    return 0
}

body_fix :: proc(body: ^Body) {
    body.size = clamp(body.size, SIZE_MIN, SIZE_MAX)
    room     := body.size * (0.5 if body.shape != .Box else 0.71) + BODY_MARGIN
    body.pos  = linalg.clamp(body.pos, [2]f32{room, room}, [2]f32{GRID_W, GRID_H} - room)
}

@(private = "file", require_results)
balance :: proc(dir: int, rho: f32, u: [2]f32) -> f32 {
    along := CX[dir] * u.x + CY[dir] * u.y
    return WEIGHTS[dir] * rho * (1 + 3 * along + 4.5 * along * along - 1.5 * linalg.dot(u, u))
}

solver_reset :: proc(solver: ^Solver) {
    for dir in 0 ..< Dir do for y in 0 ..< GRID_H do for x in 0 ..< GRID_W {
        // Not quite even, or the wake of a round body would take long to start swinging
        nudge := 0.02 * WIND * math.sin(f32(x) * 0.05) * math.sin(f32(y) * math.PI / GRID_H)
        solver.f[0][dir][y * GRID_W + x] = balance(dir, 1, {WIND, nudge})
    }
    solver.front, solver.step, solver.force = 0, 0, 0
}

// Reynolds = wind * size / viscosity
solver_set_body :: proc(solver: ^Solver, body: Body, reynolds: f32) {
    solver.relax      = 0.5 + 3 * WIND * body.size / reynolds
    solver.link_count = 0
    for y in 0 ..< GRID_H do for x in 0 ..< GRID_W {
        solver.solid[y * GRID_W + x] = 1 if body_distance(body, {f32(x) + 0.5, f32(y) + 0.5}) < 0 else 0
    }
    for y in 1 ..< GRID_H - 1 do for x in 1 ..< GRID_W - 1 {
        cell := y * GRID_W + x
        if solver.solid[cell] != 0 do continue
        for dir in 1 ..< Dir {
            from := cell - int(CY[dir]) * GRID_W - int(CX[dir])
            if solver.solid[from] == 0 do continue
            assert(solver.link_count < LINK_COUNT_MAX)
            solver.links[solver.link_count] = {u32(cell), u8(dir)}
            solver.link_count += 1
        }
    }
}

// Eight cells at once, written out by hand: a loop over the nine directions was ten times slower. The body is masked out,
// not branched around.
@(private = "file")
collide :: proc(solver: ^Solver) {
    f := &solver.f[solver.front]
    #no_bounds_check for start := 0; start < CELL_COUNT; start += LANES {
        n: [Dir]Lane = ---
        n[0] = intrinsics.unaligned_load(cast(^Lane)&f[0][start])
        n[1] = intrinsics.unaligned_load(cast(^Lane)&f[1][start])
        n[2] = intrinsics.unaligned_load(cast(^Lane)&f[2][start])
        n[3] = intrinsics.unaligned_load(cast(^Lane)&f[3][start])
        n[4] = intrinsics.unaligned_load(cast(^Lane)&f[4][start])
        n[5] = intrinsics.unaligned_load(cast(^Lane)&f[5][start])
        n[6] = intrinsics.unaligned_load(cast(^Lane)&f[6][start])
        n[7] = intrinsics.unaligned_load(cast(^Lane)&f[7][start])
        n[8] = intrinsics.unaligned_load(cast(^Lane)&f[8][start])
        rho  := n[0] + n[1] + n[2] + n[3] + n[4] + n[5] + n[6] + n[7] + n[8]
        over := Lane(1) / rho
        x    := Lane(3) * over * (n[1] + n[5] + n[8] - n[3] - n[6] - n[7]) // Three times the speed
        y    := Lane(3) * over * (n[2] + n[5] + n[6] - n[4] - n[7] - n[8])
        // A big body squeezes the wind. Beyond four times its speed this method is wrong anyway, and would explode
        slow := simd.min(Lane(1), Lane(3 * SPEED_MAX) / (simd.sqrt(x * x + y * y) + Lane(1e-6)))
        x, y  = x * slow, y * slow
        half := Lane(0.5)
        calm := Lane(1) - Lane(1.0 / 6) * (x * x + y * y)
        far  := rho * Lane(1.0 / 36) // Diagonal neighbours
        near := rho * Lane(1.0 / 9)
        p, q := x + y, x - y

        // Away from the balance, by direction
        o1 := n[1] - near * (calm + x + half * x * x)
        o3 := n[3] - near * (calm - x + half * x * x)
        o2 := n[2] - near * (calm + y + half * y * y)
        o4 := n[4] - near * (calm - y + half * y * y)
        o5 := n[5] - far  * (calm + p + half * p * p)
        o7 := n[7] - far  * (calm - p + half * p * p)
        o8 := n[8] - far  * (calm + q + half * q * q)
        o6 := n[6] - far  * (calm - q + half * q * q)

        // Of all that is out of balance only the stress is kept, the rest is noise that can grow until the gas explodes
        corners := o5 + o6 + o7 + o8
        xx, yy  := o1 + o3 + corners, o2 + o4 + corners
        xy      := o5 + o7 - o6 - o8
        stress  := simd.sqrt(xx * xx + Lane(2) * xy * xy + yy * yy)
        tau     := half * (Lane(solver.relax) + simd.sqrt(Lane(solver.relax * solver.relax) + Lane(EDDY) * stress * over))
        solid   := intrinsics.unaligned_load(cast(^Lane)&solver.solid[start])
        gas     := Lane(1) - solid
        keep    := gas * (Lane(1) - Lane(1) / tau) * half
        third   := (xx + yy) * Lane(1.0 / 3)
        ax, ay  := keep * (xx - third), keep * (yy - third)
        ap, aq  := keep * half * half * (xx + yy + xy + xy - third), keep * half * half * (xx + yy - xy - xy - third)
        far      = far  * gas
        near     = near * gas
        rest1   := solid * Lane(1.0 / 9) // Inside the body: at rest, whatever flew in
        rest2   := solid * Lane(1.0 / 36)
        intrinsics.unaligned_store(cast(^Lane)&f[0][start], (rho * gas * calm + solid) * Lane(4.0 / 9) - keep * Lane(4) * third)
        intrinsics.unaligned_store(cast(^Lane)&f[1][start], near * (calm + x + half * x * x) + ax + rest1)
        intrinsics.unaligned_store(cast(^Lane)&f[3][start], near * (calm - x + half * x * x) + ax + rest1)
        intrinsics.unaligned_store(cast(^Lane)&f[2][start], near * (calm + y + half * y * y) + ay + rest1)
        intrinsics.unaligned_store(cast(^Lane)&f[4][start], near * (calm - y + half * y * y) + ay + rest1)
        intrinsics.unaligned_store(cast(^Lane)&f[5][start], far  * (calm + p + half * p * p) + ap + rest2)
        intrinsics.unaligned_store(cast(^Lane)&f[7][start], far  * (calm - p + half * p * p) + ap + rest2)
        intrinsics.unaligned_store(cast(^Lane)&f[8][start], far  * (calm + q + half * q * q) + aq + rest2)
        intrinsics.unaligned_store(cast(^Lane)&f[6][start], far  * (calm - q + half * q * q) + aq + rest2)
    }
}

@(private = "file")
stream :: proc(solver: ^Solver) {
    from, to := &solver.f[solver.front], &solver.f[1 - solver.front]
    copy(to[0][:], from[0][:])
    for dir in 1 ..< Dir {
        cx, cy := int(CX[dir]), int(CY[dir])
        for y in max(cy, 0) ..< GRID_H + min(cy, 0) {
            source := from[dir][(y - cy) * GRID_W:][:GRID_W]
            target := to[dir][y * GRID_W:][:GRID_W]
            copy(target[max(cx, 0):], source[max(-cx, 0):GRID_W - max(cx, 0)])
        }
    }

    // What flew into the body comes straight back
    force: [2]f32
    for link in solver.links[:solver.link_count] {
        back                       := OPPOSITE[link.dir]
        hit                        := from[back][link.cell]
        to[link.dir][link.cell]     = hit
        force                      += 2 * hit * [2]f32{CX[back], CY[back]}
    }
    solver.force = force

    // Behind, the gas leaves as fast as it comes, but never flows back in: a big eddy would pull the whole tunnel along
    for y in 0 ..< GRID_H {
        n: [Dir]f32
        for dir in 0 ..< Dir do n[dir] = to[dir][y * GRID_W + GRID_W - 2]
        rho := math.sum(n[:])
        u   := [2]f32{n[1] + n[5] + n[8] - n[3] - n[6] - n[7], n[2] + n[5] + n[6] - n[4] - n[7] - n[8]} / rho
        u.x  = max(u.x, 0)
        for dir in 0 ..< Dir do to[dir][y * GRID_W + GRID_W - 1] = balance(dir, 1, u)
    }
    // Fresh wind in front, above and below
    for dir in 0 ..< Dir {
        wind := balance(dir, 1, {WIND, 0})
        for y in 0 ..< GRID_H do to[dir][y * GRID_W] = wind
        for x in 0 ..< GRID_W {
            to[dir][x]                         = wind
            to[dir][(GRID_H - 1) * GRID_W + x] = wind
        }
    }
    solver.front = 1 - solver.front
}

solver_step :: proc(solver: ^Solver) {
    collide(solver)
    stream(solver)
    solver.step += 1
}

// Force as engineers write it: x = drag, y = lift, independent of size and wind.
@(require_results)
solver_coefficients :: proc(solver: ^Solver, size: f32) -> [2]f32 {
    return solver.force * 2 / (WIND * WIND * size)
}

Field_Cell :: struct {
    u:     [2]f32, // 1 = the wind
    push:  f32,    // Pressure: 1 = what the wind does head-on
    solid: f32,
}
#assert(size_of(Field_Cell) == 16) // StructuredBuffer<float4> in HLSL

solver_field :: proc(solver: ^Solver, field: []Field_Cell) {
    f := &solver.f[solver.front]
    #no_bounds_check for &cell, idx in field[:CELL_COUNT] {
        rho := f[0][idx] + f[1][idx] + f[2][idx] + f[3][idx] + f[4][idx] + f[5][idx] + f[6][idx] + f[7][idx] + f[8][idx]
        ux  := (f[1][idx] + f[5][idx] + f[8][idx] - f[3][idx] - f[6][idx] - f[7][idx]) / rho
        uy  := (f[2][idx] + f[5][idx] + f[6][idx] - f[4][idx] - f[7][idx] - f[8][idx]) / rho
        cell = {u = {ux, uy} / WIND, push = (rho - 1) / 3 / (0.5 * WIND * WIND), solid = solver.solid[idx]}
    }
}
