package gpu

import "core:sync"
import "../../../framework/base"
import "../../../framework/gfx"

// =================================================================================================
// 3D drawing for apps, next to the UI's own renderer in framework/gfx. Apps see only this file: no Direct3D.
// It lives with the demos until its shape has settled; meant to move into framework/gfx.
//
// Backend contract (implemented by gpu_d3d11.odin, a gpu_gl45.odin would give the same):
//   _State, _Pipeline_Slot, _Buffer_Slot, _Target_Slot
//   init / shutdown
//   pipeline_create, buffer_create, buffer_write, buffer_destroy, target_create, target_image
//   pass_begin, pass_end, pass_ms
//   set_pipeline, set_vertex_buffer, set_index_buffer, set_storage, set_constants_raw, draw, draw_indexed
//
// Rules that make it portable:
//   One thread   Every call comes from the thread that called init. OpenGL contexts work like that anyway.
//   Depth        Reversed: 1 = near, 0 = far. Cleared to 0, nearer or equal wins.
//   Clip space   x right, y up, z 0 to 1. Front faces are counter-clockwise.
//   Matrices     Column-major, as Odin has them.
//   Attributes   Named by position: ATTR0, ATTR1, ... in HLSL is `layout(location = n)` elsewhere.
//   GPU reset    All handles die. shutdown, init and create everything again, see App.device_generation.
// =================================================================================================

// Same switch as framework/gfx.
when #config(GFX_BACKEND, "d3d11") != "d3d11" do #panic("examples/shared/gpu: only the d3d11 backend is written so far")

PIPELINE_CAPACITY    :: 32
BUFFER_CAPACITY      :: 64
TARGET_CAPACITY      :: 8
VERTEX_SLOT_COUNT    :: 2
ATTRIBUTE_COUNT_MAX  :: 16
CONSTANT_SLOT_COUNT  :: 2
CONSTANT_BYTES_MAX   :: 1024
STORAGE_SLOT_COUNT   :: 2
TARGET_BUCKET_PX     :: u32(128) // Resizing a pane makes a new target only now and then

Pipeline :: distinct u32 // Generation << 16 | slot. 0 = none
Buffer   :: distinct u32
Target   :: distinct u32

Format :: enum u8 {
    F32,
    F32x2,
    F32x3,
    F32x4,
    U32,
    Unorm8x4, // A base.Color
}

Attribute :: struct {
    format:       Format,
    slot:         u8, // Vertex buffer it comes from
    offset_bytes: u32,
}

Vertex_Slot :: struct {
    stride_bytes: u32,
    per_instance: bool,
}

Topology :: enum u8 { Triangles, Lines }
Cull     :: enum u8 { Back, None }
Depth    :: enum u8 { Test_And_Write, Test, Off }
Blend    :: enum u8 { None, Alpha }

// Everything the GPU needs for one kind of draw, fixed at start: switching is one call, and no state is forgotten.
Pipeline_Desc :: struct {
    name:       string, // For shader errors
    source:     string, // HLSL. Another backend gets its language from the same file, offline
    vs_entry:   cstring,
    ps_entry:   cstring,
    attributes: []Attribute,
    slots:      [VERTEX_SLOT_COUNT]Vertex_Slot,
    topology:   Topology,
    cull:       Cull,
    depth:      Depth,
    blend:      Blend,
}

Buffer_Kind :: enum u8 {
    Vertex,
    Index,   // u32
    Storage, // StructuredBuffer, readable in both shaders
}

Buffer_Desc :: struct {
    kind:         Buffer_Kind,
    size_bytes:   u32,
    stride_bytes: u32,  // .Storage only
    is_dynamic:   bool, // Written again for every picture, from the start. Else rarely, any part of it
    data:         []u8, // Optional
}

@(private)
Pipeline_Slot :: struct {
    generation: u16,
    in_use:     bool,
    slots:      [VERTEX_SLOT_COUNT]Vertex_Slot,
    topology:   Topology,
    using impl: _Pipeline_Slot,
}

@(private)
Buffer_Slot :: struct {
    generation: u16,
    in_use:     bool,
    desc:       Buffer_Desc,
    using impl: _Buffer_Slot,
}

@(private)
Target_Slot :: struct {
    generation:   u16,
    in_use:       bool,
    size_px:      [2]u32, // Of the last picture
    room_px:      [2]u32,
    sample_count: u32,
    resolved:     gfx.Texture_Handle, // What the UI shows
    using impl:   _Target_Slot,
}

Stats :: struct {
    draw_count:     u32,
    triangle_count: u64,
}

State :: struct {
    rhi:       ^gfx.State,
    thread_id: int,

    pipelines: [PIPELINE_CAPACITY]Pipeline_Slot,
    buffers:   [BUFFER_CAPACITY]Buffer_Slot,
    targets:   [TARGET_CAPACITY]Target_Slot,

    // The open pass
    pass_target:   Target,
    pass_pipeline: Pipeline,
    stats:         Stats, // Of the open or the last pass
    last_pass_ms:  f32,

    using impl: _State,
}

// The size is checked at compile time.
set_constants :: proc(state: ^State, slot: u32, value: ^$T) {
    #assert(size_of(T) % 16 == 0)
    #assert(size_of(T) <= CONSTANT_BYTES_MAX)
    set_constants_raw(state, slot, ([^]u8)(value)[:size_of(T)])
}

@(require_results)
bytes_of :: proc(value: ^$T) -> []u8 {
    return ([^]u8)(value)[:size_of(T)]
}

@(require_results)
bytes :: proc(items: []$T) -> []u8 {
    return ([^]u8)(raw_data(items))[:len(items) * size_of(T)]
}

// NOTE(garbu): on in all builds. A GPU call from a worker works by luck on one driver and corrupts memory on the next.
@(private)
check_thread :: #force_inline proc(state: ^State, loc := #caller_location) {
    assert(state.thread_id == sync.current_thread_id(), "gpu calls belong to the thread that called gpu.init", loc)
}

@(private, require_results)
slot_take :: proc(slots: []$T) -> (slot_idx: u32, handle: u32, ok: bool) {
    for &slot, idx in slots {
        if slot.in_use do continue
        generation := max(slot.generation + 1, 1) // Never 0, so handle 0 stays "none"
        slot = {generation = generation, in_use = true}
        return u32(idx), u32(generation) << 16 | u32(idx), true
    }
    return 0, 0, false
}

// Nil for a stale handle.
@(private, require_results)
slot_get :: proc(slots: []$T, handle: u32) -> ^T {
    slot_idx := handle & 0xFFFF
    if handle == 0 || int(slot_idx) >= len(slots) do return nil
    slot := &slots[slot_idx]
    return slot if slot.in_use && u32(slot.generation) == handle >> 16 else nil
}

@(private, require_results)
target_uv_max :: proc(slot: ^Target_Slot) -> [2]f32 {
    return {f32(slot.size_px.x) / f32(slot.room_px.x), f32(slot.size_px.y) / f32(slot.room_px.y)}
}

// The UI's image primitive that shows the last picture of a target. ok = false: there is none.
@(require_results)
target_primitive :: proc(state: ^State, target: Target, rect: base.Rect, clip_px: [4]f32) -> (prim: base.Primitive_Instance, ok: bool) {
    slot := slot_get(state.targets[:], u32(target))
    if slot == nil || slot.size_px.x == 0 do return {}, false
    image := gfx.texture_image(state.rhi, slot.resolved)
    if image.tex_slot == 0 do return {}, false
    uv_max := target_uv_max(slot)
    return {
        pos_px     = {rect.x_px, rect.y_px},
        size_px    = {rect.width_px, rect.height_px},
        clip_px    = clip_px,
        uv_rect    = {0, 0, uv_max.x, uv_max.y},
        fill_color = base.rgba8(255, 255, 255, 255),
        kind       = .Image,
        flags      = image.flags,
        tex_slot   = image.tex_slot,
    }, true
}
