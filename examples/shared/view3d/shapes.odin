package view3d

import "core:math"
import "core:math/linalg"

// =================================================================================================
// Unit shapes, -0.5 to 0.5: placed by a center, a size and a turn about z. Rays, contacts and meshes of them.
// =================================================================================================

ROUND_SEGMENT_COUNT   :: 32
SPHERE_SEGMENT_COUNT  :: 20
SPHERE_RING_COUNT     :: 10
MESH_VERTEX_COUNT_MAX :: 4096

Shape :: enum u8 {
    Box,
    Cylinder, // Upright
    Pipe,     // Along its own x
    Sphere,
}

// Straight in these axes, round in the others. Picking and contacts need no more than that.
@(rodata)
FLAT_AXES := [Shape]bit_set[0 ..< 3; u8]{
    .Box      = {0, 1, 2},
    .Cylinder = {2},
    .Pipe     = {0},
    .Sphere   = {},
}

@(require_results)
turn_z :: proc(v: [3]$T, angle_rad: T) -> [3]T {
    s, c := math.sincos(angle_rad)
    return {c * v.x - s * v.y, s * v.x + c * v.y, v.z}
}

// Where a ray is inside a shape: `from` to `to`, in lengths of `dir`.
@(require_results)
shape_ray_range :: proc(shape: Shape, center_m, size_m: [3]f64, yaw_rad: f64, origin_m, dir: [3]f64) -> (from, to: f64, ok: bool) {
    // In the unit shape, -1 to 1
    half := size_m * 0.5
    p    := turn_z(origin_m - center_m, -yaw_rad) / half
    d    := turn_z(dir, -yaw_rad) / half

    from, to = -math.F64_MAX, math.F64_MAX
    a, b, c := 0.0, 0.0, -1.0 // The round axes together: a t^2 + 2 b t + c <= 0
    for axis in 0 ..< 3 {
        if axis in FLAT_AXES[shape] {
            if abs(d[axis]) < 1e-12 {
                if abs(p[axis]) > 1 do return 0, 0, false
                continue
            }
            t0, t1 := (-1 - p[axis]) / d[axis], (1 - p[axis]) / d[axis]
            from, to = max(from, min(t0, t1)), min(to, max(t0, t1))
        } else {
            a += d[axis] * d[axis]
            b += d[axis] * p[axis]
            c += p[axis] * p[axis]
        }
    }
    if a > 1e-12 {
        disc := b * b - a * c
        if disc < 0 do return 0, 0, false
        root := math.sqrt(disc)
        from, to = max(from, (-b - root) / a), min(to, (-b + root) / a)
    } else if c > 0 {
        return 0, 0, false
    }
    return from, to, from <= to
}

// A shape as a ball sees it: the turn worked out once for all steps.
Collider :: struct {
    center_m: [3]f32,
    half_m:   [3]f32,
    sin, cos: f32,
    flat:     bit_set[0 ..< 3; u8],
}

@(require_results)
collider_make :: proc(shape: Shape, center_m, size_m: [3]f32, yaw_rad: f32) -> (collider: Collider) {
    collider = {center_m = center_m, half_m = size_m * 0.5, flat = FLAT_AXES[shape]}
    collider.sin, collider.cos = math.sincos(yaw_rad)
    return collider
}

// How far and which way a ball has to move to be out of the shape again.
@(require_results)
collider_push_out :: proc(collider: ^Collider, pos_m: [3]f32, radius_m: f32) -> (normal: [3]f32, depth_m: f32, hit: bool) {
    half  := collider.half_m
    rel   := pos_m - collider.center_m
    local := [3]f32{collider.cos * rel.x + collider.sin * rel.y, collider.cos * rel.y - collider.sin * rel.x, rel.z}

    // The nearest point of the shape: clamp the flat axes, pull in the round ones together.
    nearest  := local
    round_sq := f32(0)
    round_m  := f32(0)
    for axis in 0 ..< 3 {
        if axis in collider.flat {
            nearest[axis] = clamp(local[axis], -half[axis], half[axis])
        } else {
            round_sq += local[axis] * local[axis]
            round_m   = half[axis]
        }
    }
    if round_sq > round_m * round_m {
        pull := round_m / math.sqrt(round_sq)
        for axis in 0 ..< 3 do if axis not_in collider.flat do nearest[axis] *= pull
    }

    away    := local - nearest
    dist_sq := linalg.dot(away, away)
    if dist_sq >= radius_m * radius_m do return {}, 0, false
    // Center inside, e.g. a shape was moved over the ball: out at the top.
    if dist_sq < 1e-10 do return {0, 0, 1}, half.z - local.z + radius_m, true
    dist_m := math.sqrt(dist_sq)
    n      := away / dist_m
    return {collider.cos * n.x - collider.sin * n.y, collider.sin * n.x + collider.cos * n.y, n.z}, radius_m - dist_m, true
}

// =================================================================================================
// Meshes: counter-clockwise seen from outside
// =================================================================================================

Vertex :: struct {
    pos:      [3]f32,
    normal:   [3]f32,
    normal_b: [3]f32, // Of an edge: its second face
}
#assert(size_of(Vertex) == 36)

Mesh :: struct {
    first_vertex: u32,
    vertex_count: u32,
}

@(private)
Mesh_Builder :: struct {
    vertices: [MESH_VERTEX_COUNT_MAX]Vertex,
    count:    u32,
}

@(private = "file")
mesh_push :: proc(builder: ^Mesh_Builder, pos, normal: [3]f32, normal_b: [3]f32 = {}) {
    assert(builder.count < MESH_VERTEX_COUNT_MAX)
    builder.vertices[builder.count] = {pos, normal, normal_b}
    builder.count += 1
}

@(private = "file")
mesh_push_quad :: proc(builder: ^Mesh_Builder, corners, normals: [4][3]f32) {
    for corner in ([6]int{0, 1, 2, 0, 2, 3}) do mesh_push(builder, corners[corner], normals[corner])
}

@(private = "file")
ring_point :: proc(segment: int, segment_count := ROUND_SEGMENT_COUNT) -> [2]f32 {
    angle := f32(segment) / f32(segment_count) * math.TAU
    return {math.cos(angle), math.sin(angle)}
}

@(private)
mesh_solid :: proc(builder: ^Mesh_Builder, shape: Shape) {
    switch shape {
    case .Box:
        for axis in 0 ..< 3 {
            for side in ([2]f32{-1, 1}) {
                normal, u, v: [3]f32
                normal[axis]     = side
                u[(axis + 1) % 3] = 0.5 * side // Mirrored with the side: stays counter-clockwise
                v[(axis + 2) % 3] = 0.5
                mid := normal * 0.5
                mesh_push_quad(builder, {mid - u - v, mid + u - v, mid + u + v, mid - u + v}, {normal, normal, normal, normal})
            }
        }
    case .Cylinder, .Pipe:
        for segment in 0 ..< ROUND_SEGMENT_COUNT {
            a, b   := ring_point(segment), ring_point(segment + 1)
            na, nb := [3]f32{a.x, a.y, 0}, [3]f32{b.x, b.y, 0}
            low, high := [3]f32{0, 0, -0.5}, [3]f32{0, 0, 0.5}
            mesh_push_quad(builder, {na * 0.5 + low, nb * 0.5 + low, nb * 0.5 + high, na * 0.5 + high}, {na, nb, nb, na})
            for pos in ([3][3]f32{high, na * 0.5 + high, nb * 0.5 + high}) do mesh_push(builder, pos, {0, 0, 1})
            for pos in ([3][3]f32{low, nb * 0.5 + low, na * 0.5 + low})    do mesh_push(builder, pos, {0, 0, -1})
        }
    case .Sphere:
        sphere_point :: proc(segment, ring: int) -> [3]f32 {
            around := ring_point(segment, SPHERE_SEGMENT_COUNT)
            tilt   := (f32(ring) / SPHERE_RING_COUNT - 0.5) * math.PI
            return {around.x * math.cos(tilt), around.y * math.cos(tilt), math.sin(tilt)}
        }
        for ring in 0 ..< SPHERE_RING_COUNT {
            for segment in 0 ..< SPHERE_SEGMENT_COUNT {
                normals := [4][3]f32{sphere_point(segment, ring), sphere_point(segment + 1, ring), sphere_point(segment + 1, ring + 1), sphere_point(segment, ring + 1)}
                corners := normals
                for &corner in corners do corner *= 0.5
                mesh_push_quad(builder, corners, normals)
            }
        }
    }
}

@(private)
mesh_edges :: proc(builder: ^Mesh_Builder, shape: Shape) {
    switch shape {
    case .Box:
        for axis in 0 ..< 3 {
            for corner in ([4][2]f32{{-0.5, -0.5}, {0.5, -0.5}, {0.5, 0.5}, {-0.5, 0.5}}) {
                for end in ([2]f32{-0.5, 0.5}) {
                    pos, normal, normal_b: [3]f32
                    pos[axis], pos[(axis + 1) % 3], pos[(axis + 2) % 3] = end, corner.x, corner.y
                    normal[(axis + 1) % 3], normal_b[(axis + 2) % 3]    = corner.x * 2, corner.y * 2
                    mesh_push(builder, pos, normal, normal_b)
                }
            }
        }
    case .Cylinder, .Pipe:
        for z in ([2]f32{-0.5, 0.5}) {
            for segment in 0 ..< ROUND_SEGMENT_COUNT {
                for point in ([2][2]f32{ring_point(segment), ring_point(segment + 1)}) {
                    mesh_push(builder, {point.x * 0.5, point.y * 0.5, z}, {0, 0, z * 2}, {point.x, point.y, 0})
                }
            }
        }
    case .Sphere:
    }
}

@(private, require_results)
mesh_build :: proc(builder: ^Mesh_Builder, shape: Shape, push: proc(builder: ^Mesh_Builder, shape: Shape)) -> Mesh {
    first := builder.count
    push(builder, shape)
    // A pipe is a cylinder along x. Moving all three axes on by one keeps the winding.
    if shape == .Pipe do for &vertex in builder.vertices[first:builder.count] {
        vertex.pos      = vertex.pos.zxy
        vertex.normal   = vertex.normal.zxy
        vertex.normal_b = vertex.normal_b.zxy
    }
    return {first, builder.count - first}
}
