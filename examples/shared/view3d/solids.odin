package view3d

import "core:hash/xxhash"
import "core:math"
import "../../../framework/base"
import "../gpu"

// =================================================================================================
// Draws up to INSTANCE_COUNT_MAX shapes with their edges, and a ground grid, inside an open gpu pass.
// =================================================================================================

INSTANCE_COUNT_MAX    :: 1024
GRID_MAJOR_M          :: f64(10)
CUT_OFF_REL_M         :: f32(1e9)
EDGE_BIAS_PERSPECTIVE :: [2]f32{1.002, 0}
EDGE_BIAS_ORTHO       :: [2]f32{1, 1e-5}

// Apps put their own shaders behind this one and reuse its structs and light.
SOLIDS_HLSL :: #load("solids.hlsl", string)

Instance_Flag :: enum u32 { // Bit n is FLAG_* in HLSL
    Selected,
    App, // Free for the shader of an app
}
Instance_Flags :: bit_set[Instance_Flag; u32]

Instance :: struct {
    center_rel_m: [3]f32, // From the eye
    yaw_rad:      f32,
    size_m:       [3]f32,
    color:        base.Color,
    flags:        Instance_Flags,
}
#assert(size_of(Instance) == 36)

@(rodata)
INSTANCE_ATTRIBUTES := [?]gpu.Attribute{
    {.F32x3,    0, u32(offset_of(Vertex, pos))},
    {.F32x3,    0, u32(offset_of(Vertex, normal))},
    {.F32x3,    0, u32(offset_of(Vertex, normal_b))},
    {.F32x3,    1, u32(offset_of(Instance, center_rel_m))},
    {.F32,      1, u32(offset_of(Instance, yaw_rad))},
    {.F32x3,    1, u32(offset_of(Instance, size_m))},
    {.Unorm8x4, 1, u32(offset_of(Instance, color))},
    {.U32,      1, u32(offset_of(Instance, flags))},
}
INSTANCE_SLOTS :: [gpu.VERTEX_SLOT_COUNT]gpu.Vertex_Slot{{size_of(Vertex), false}, {size_of(Instance), true}}

View_Constants :: struct #align (16) {
    clip_from_rel: matrix[4, 4]f32, // Column-major in Odin and in HLSL
    edge_color:    [4]f32,
    accent_color:  [4]f32,
    cap_color:     [4]f32,
    grid_color:    [4]f32,
    eye_in_cell_m: [2]f32,
    ground_rel_m:  f32,
    cut_rel_m:     f32,
    edge_bias:     [2]f32,
    grid_reach_m:  f32,
    _pad0:         f32,
    forward:       [3]f32,
    is_ortho:      f32,
}
#assert(size_of(View_Constants) == 176)

@(require_results)
view_constants :: proc(view: View, grid_reach_m: f64) -> View_Constants {
    return {
        clip_from_rel = view_clip_from_rel(view),
        edge_color    = {0.08, 0.08, 0.10, 1},
        eye_in_cell_m = {f32(math.mod(view.eye_m.x, GRID_MAJOR_M)), f32(math.mod(view.eye_m.y, GRID_MAJOR_M))},
        ground_rel_m  = f32(-view.eye_m.z),
        cut_rel_m     = CUT_OFF_REL_M,
        edge_bias     = EDGE_BIAS_ORTHO if view.is_ortho else EDGE_BIAS_PERSPECTIVE,
        grid_reach_m  = f32(grid_reach_m),
        forward       = {f32(view.forward.x), f32(view.forward.y), f32(view.forward.z)},
        is_ortho      = 1 if view.is_ortho else 0,
    }
}

// The shapes of one picture, pushed in any order.
Batch :: struct {
    count:     [Shape]u32,
    first:     [Shape]u32, // Set by batch_upload
    total:     u32,
    shapes:    [INSTANCE_COUNT_MAX]Shape,
    instances: [INSTANCE_COUNT_MAX]Instance,
}

batch_reset :: proc(batch: ^Batch) {
    batch.count = {}
    batch.total = 0
}

batch_push :: proc(batch: ^Batch, view: View, shape: Shape, center_m: [3]f64, size_m: [3]f32, color: base.Color, yaw_rad: f32 = 0, flags: Instance_Flags = {}) {
    assert(batch.total < INSTANCE_COUNT_MAX)
    batch.shapes[batch.total]    = shape
    batch.instances[batch.total] = {center_rel_m = view_rel(view, center_m), yaw_rad = yaw_rad, size_m = size_m, color = color, flags = flags}
    batch.count[shape] += 1
    batch.total        += 1
}

// Same number, same picture: see view3d_ui.pane_needs_picture.
@(require_results)
picture_hash :: proc(constants: []u8, batch: ^Batch, seed: u64 = 0) -> (hash: u64) {
    hash = u64(xxhash.XXH3_64_with_seed(constants, seed))
    if batch == nil do return hash
    hash = u64(xxhash.XXH3_64_with_seed(gpu.bytes(batch.shapes[:batch.total]), hash))
    return u64(xxhash.XXH3_64_with_seed(gpu.bytes(batch.instances[:batch.total]), hash))
}

Solids :: struct {
    solid, solid_cut, edge, grid: gpu.Pipeline,
    vertices, instances:          gpu.Buffer,
    solid_meshes:                 [Shape]Mesh,
    edge_meshes:                  [Shape]Mesh, // Empty for spheres
}

@(require_results)
solids_init :: proc(solids: ^Solids, g: ^gpu.State) -> (ok: bool) {
    solids^ = {}
    desc := gpu.Pipeline_Desc{
        name = "solids.hlsl", source = SOLIDS_HLSL, vs_entry = "vs_solid", ps_entry = "ps_solid",
        attributes = INSTANCE_ATTRIBUTES[:], slots = INSTANCE_SLOTS,
    }
    solids.solid     = gpu.pipeline_create(g, desc) or_return
    desc.cull        = .None // A cut opens the solids, and their back faces close it again
    solids.solid_cut = gpu.pipeline_create(g, desc) or_return
    desc.topology, desc.vs_entry, desc.ps_entry = .Lines, "vs_edge", "ps_edge"
    solids.edge      = gpu.pipeline_create(g, desc) or_return
    solids.grid      = gpu.pipeline_create(g, {
        name = "solids.hlsl", source = SOLIDS_HLSL, vs_entry = "vs_grid", ps_entry = "ps_grid",
        cull = .None, depth = .Test, blend = .Alpha,
    }) or_return

    builder := new(Mesh_Builder, context.temp_allocator)
    for shape in Shape {
        solids.solid_meshes[shape] = mesh_build(builder, shape, mesh_solid)
        solids.edge_meshes[shape]  = mesh_build(builder, shape, mesh_edges)
    }
    solids.vertices  = gpu.buffer_create(g, {size_bytes = builder.count * size_of(Vertex), data = gpu.bytes(builder.vertices[:builder.count])}) or_return
    solids.instances = gpu.buffer_create(g, {size_bytes = INSTANCE_COUNT_MAX * size_of(Instance), is_dynamic = true}) or_return
    return true
}

// One draw per shape, so instances of one shape have to lie together on the GPU.
batch_upload :: proc(solids: ^Solids, g: ^gpu.State, batch: ^Batch) {
    if batch.total == 0 do return
    sorted := make([]Instance, batch.total, context.temp_allocator)
    next: [Shape]u32
    start := u32(0)
    for shape in Shape {
        batch.first[shape], next[shape] = start, start
        start += batch.count[shape]
    }
    for shape, idx in batch.shapes[:batch.total] {
        sorted[next[shape]] = batch.instances[idx]
        next[shape] += 1
    }
    gpu.buffer_write(g, solids.instances, gpu.bytes(sorted))
}

// With any pipeline made from INSTANCE_ATTRIBUTES: the game draws the same shapes in its own look.
batch_draw :: proc(solids: ^Solids, g: ^gpu.State, batch: ^Batch, pipeline: gpu.Pipeline, meshes: ^[Shape]Mesh) {
    gpu.set_pipeline(g, pipeline)
    gpu.set_vertex_buffer(g, 0, solids.vertices)
    gpu.set_vertex_buffer(g, 1, solids.instances)
    for mesh, shape in meshes do gpu.draw(g, mesh.vertex_count, batch.count[shape], mesh.first_vertex, batch.first[shape])
}

// See-through, so after everything solid.
grid_draw :: proc(solids: ^Solids, g: ^gpu.State) {
    gpu.set_pipeline(g, solids.grid)
    gpu.draw(g, 6)
}
