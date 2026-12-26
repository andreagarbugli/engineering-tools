#+build windows
package gpu

import "core:fmt"
import "core:mem"
import "core:sync"
import "vendor:directx/d3d11"
import "vendor:directx/d3d_compiler"
import "vendor:directx/dxgi"
import "../../../framework/gfx"

// =================================================================================================
// Direct3D 11. Draws on the device of framework/gfx, between two of its frames.
// =================================================================================================

@(private = "file")
TIMER_COUNT :: 4 // Pictures the GPU can be behind

@(private)
_Pipeline_Slot :: struct {
    vertex_shader: ^d3d11.IVertexShader,
    pixel_shader:  ^d3d11.IPixelShader,
    input_layout:  ^d3d11.IInputLayout,
    rasterizer:    ^d3d11.IRasterizerState,
    depth_state:   ^d3d11.IDepthStencilState,
    blend_state:   ^d3d11.IBlendState,
}

@(private)
_Buffer_Slot :: struct {
    buffer: ^d3d11.IBuffer,
    view:   ^d3d11.IShaderResourceView, // .Storage only
}

@(private)
_Target_Slot :: struct {
    color:      ^d3d11.ITexture2D,
    color_view: ^d3d11.IRenderTargetView,
    depth:      ^d3d11.ITexture2D,
    depth_view: ^d3d11.IDepthStencilView,
}

@(private = "file")
Timer :: struct {
    disjoint, start, end: ^d3d11.IQuery,
    in_flight:            bool,
}

@(private)
_State :: struct {
    constants:   [CONSTANT_SLOT_COUNT]^d3d11.IBuffer,
    timers:      [TIMER_COUNT]Timer,
    timer_next:  u32,
    pass_timer:  ^Timer, // Nil: all are still in flight, this pass is not measured
}

@(private = "file")
release :: proc(object: ^^$T) {
    if object^ != nil do object^->Release()
    object^ = nil
}

@(private = "file")
context_of :: #force_inline proc(state: ^State) -> ^d3d11.IDeviceContext {
    return state.rhi.device_context
}

@(require_results)
init :: proc(state: ^State, rhi: ^gfx.State) -> (ok: bool) {
    assert(rhi != nil && rhi.device != nil)
    state^ = {rhi = rhi, thread_id = sync.current_thread_id()}
    defer if !ok do shutdown(state)

    desc := d3d11.BUFFER_DESC{ByteWidth = CONSTANT_BYTES_MAX, Usage = .DYNAMIC, BindFlags = {.CONSTANT_BUFFER}, CPUAccessFlags = {.WRITE}}
    for &buffer in state.constants do if rhi.device->CreateBuffer(&desc, nil, &buffer) < 0 do return false

    disjoint, timestamp := d3d11.QUERY_DESC{Query = .TIMESTAMP_DISJOINT}, d3d11.QUERY_DESC{Query = .TIMESTAMP}
    for &timer in state.timers {
        if rhi.device->CreateQuery(&disjoint, &timer.disjoint) < 0 do return false
        if rhi.device->CreateQuery(&timestamp, &timer.start) < 0   do return false
        if rhi.device->CreateQuery(&timestamp, &timer.end) < 0     do return false
    }
    return true
}

// Releases all that was created with this state, so apps have nothing to clean up one by one.
shutdown :: proc(state: ^State) {
    if state.rhi == nil do return
    check_thread(state)
    for &slot in state.pipelines {
        release(&slot.vertex_shader)
        release(&slot.pixel_shader)
        release(&slot.input_layout)
        release(&slot.rasterizer)
        release(&slot.depth_state)
        release(&slot.blend_state)
    }
    for &slot in state.buffers {
        release(&slot.view)
        release(&slot.buffer)
    }
    for &slot in state.targets do target_release(state, &slot)
    for &buffer in state.constants do release(&buffer)
    for &timer in state.timers {
        release(&timer.disjoint)
        release(&timer.start)
        release(&timer.end)
    }
    state^ = {}
}

// =================================================================================================
// Pipelines
// =================================================================================================

@(private = "file", require_results)
shader_compile :: proc(desc: ^Pipeline_Desc, entry, target: cstring) -> ^d3d_compiler.ID3DBlob {
    code, errors: ^d3d_compiler.ID3DBlob
    hr := d3d_compiler.Compile(raw_data(desc.source), len(desc.source), nil, nil, nil, entry, target, 0, 0, &code, &errors)
    if errors != nil {
        fmt.eprintfln("%s, %s: %s", desc.name, entry, cstring(errors->GetBufferPointer()))
        errors->Release()
    }
    return code if hr >= 0 else nil
}

@(require_results)
pipeline_create :: proc(state: ^State, desc: Pipeline_Desc) -> (pipeline: Pipeline, ok: bool) {
    check_thread(state)
    assert(len(desc.attributes) <= ATTRIBUTE_COUNT_MAX)
    slot_idx, handle := slot_take(state.pipelines[:]) or_return
    slot := &state.pipelines[slot_idx]
    slot.slots, slot.topology = desc.slots, desc.topology
    defer if !ok {
        release(&slot.vertex_shader)
        release(&slot.pixel_shader)
        release(&slot.input_layout)
        release(&slot.rasterizer)
        release(&slot.depth_state)
        release(&slot.blend_state)
        slot.in_use = false
    }
    device := state.rhi.device
    desc   := desc

    vs_code := shader_compile(&desc, desc.vs_entry, "vs_5_0")
    if vs_code == nil do return 0, false
    defer vs_code->Release()
    if device->CreateVertexShader(vs_code->GetBufferPointer(), vs_code->GetBufferSize(), nil, &slot.vertex_shader) < 0 do return 0, false
    ps_code := shader_compile(&desc, desc.ps_entry, "ps_5_0")
    if ps_code == nil do return 0, false
    defer ps_code->Release()
    if device->CreatePixelShader(ps_code->GetBufferPointer(), ps_code->GetBufferSize(), nil, &slot.pixel_shader) < 0 do return 0, false

    if len(desc.attributes) > 0 {
        FORMATS := [Format]dxgi.FORMAT{
            .F32 = .R32_FLOAT, .F32x2 = .R32G32_FLOAT, .F32x3 = .R32G32B32_FLOAT, .F32x4 = .R32G32B32A32_FLOAT,
            .U32 = .R32_UINT, .Unorm8x4 = .R8G8B8A8_UNORM,
        }
        elements: [ATTRIBUTE_COUNT_MAX]d3d11.INPUT_ELEMENT_DESC
        for attribute, idx in desc.attributes {
            per_instance := desc.slots[attribute.slot].per_instance
            elements[idx] = {
                SemanticName         = "ATTR",
                SemanticIndex        = u32(idx),
                Format               = FORMATS[attribute.format],
                InputSlot            = u32(attribute.slot),
                AlignedByteOffset    = attribute.offset_bytes,
                InputSlotClass       = .INSTANCE_DATA if per_instance else .VERTEX_DATA,
                InstanceDataStepRate = 1 if per_instance else 0,
            }
        }
        if device->CreateInputLayout(&elements[0], u32(len(desc.attributes)), vs_code->GetBufferPointer(), vs_code->GetBufferSize(), &slot.input_layout) < 0 do return 0, false
    }

    rasterizer := d3d11.RASTERIZER_DESC{
        FillMode = .SOLID, CullMode = .BACK if desc.cull == .Back else .NONE,
        FrontCounterClockwise = true, DepthClipEnable = true, MultisampleEnable = true,
    }
    if device->CreateRasterizerState(&rasterizer, &slot.rasterizer) < 0 do return 0, false

    depth := d3d11.DEPTH_STENCIL_DESC{
        DepthEnable    = d3d11.BOOL(desc.depth != .Off),
        DepthWriteMask = .ALL if desc.depth == .Test_And_Write else .ZERO,
        DepthFunc      = .GREATER_EQUAL,
    }
    if device->CreateDepthStencilState(&depth, &slot.depth_state) < 0 do return 0, false

    blend: d3d11.BLEND_DESC
    blend.RenderTarget[0] = {
        BlendEnable   = d3d11.BOOL(desc.blend == .Alpha),
        SrcBlend      = .SRC_ALPHA, DestBlend      = .INV_SRC_ALPHA, BlendOp      = .ADD,
        SrcBlendAlpha = .ONE,       DestBlendAlpha = .INV_SRC_ALPHA, BlendOpAlpha = .ADD,
        RenderTargetWriteMask = u8(transmute(u32)d3d11.COLOR_WRITE_ENABLE_ALL),
    }
    if device->CreateBlendState(&blend, &slot.blend_state) < 0 do return 0, false
    return Pipeline(handle), true
}

// =================================================================================================
// Buffers
// =================================================================================================

@(require_results)
buffer_create :: proc(state: ^State, desc: Buffer_Desc) -> (buffer: Buffer, ok: bool) {
    check_thread(state)
    assert(desc.size_bytes > 0 && len(desc.data) <= int(desc.size_bytes))
    assert(desc.kind != .Storage || desc.stride_bytes > 0)
    slot_idx, handle := slot_take(state.buffers[:]) or_return
    slot := &state.buffers[slot_idx]
    slot.desc      = desc
    slot.desc.data = nil
    defer if !ok {
        release(&slot.view)
        release(&slot.buffer)
        slot.in_use = false
    }

    BIND := [Buffer_Kind]d3d11.BIND_FLAGS{.Vertex = {.VERTEX_BUFFER}, .Index = {.INDEX_BUFFER}, .Storage = {.SHADER_RESOURCE}}
    buffer_desc := d3d11.BUFFER_DESC{ByteWidth = desc.size_bytes, Usage = .DYNAMIC if desc.is_dynamic else .DEFAULT, BindFlags = BIND[desc.kind]}
    if desc.is_dynamic do buffer_desc.CPUAccessFlags = {.WRITE}
    if desc.kind == .Storage {
        buffer_desc.MiscFlags           = {.BUFFER_STRUCTURED}
        buffer_desc.StructureByteStride = desc.stride_bytes
    }
    if state.rhi.device->CreateBuffer(&buffer_desc, nil, &slot.buffer) < 0 do return 0, false
    if desc.kind == .Storage && state.rhi.device->CreateShaderResourceView(slot.buffer, nil, &slot.view) < 0 do return 0, false
    if len(desc.data) > 0 do buffer_write(state, Buffer(handle), desc.data)
    return Buffer(handle), true
}

// A dynamic buffer starts over: the GPU may still read the old picture, so the driver hands out fresh memory.
buffer_write :: proc(state: ^State, buffer: Buffer, data: []u8, offset_bytes: u32 = 0) {
    check_thread(state)
    slot := slot_get(state.buffers[:], u32(buffer))
    if slot == nil || len(data) == 0 || state.rhi.device_lost do return
    assert(u64(offset_bytes) + u64(len(data)) <= u64(slot.desc.size_bytes))
    if slot.desc.is_dynamic {
        assert(offset_bytes == 0)
        mapped: d3d11.MAPPED_SUBRESOURCE
        if context_of(state)->Map(slot.buffer, 0, .WRITE_DISCARD, {}, &mapped) < 0 do return
        defer context_of(state)->Unmap(slot.buffer, 0)
        mem.copy_non_overlapping(mapped.pData, raw_data(data), len(data))
        return
    }
    box := d3d11.BOX{left = offset_bytes, right = offset_bytes + u32(len(data)), bottom = 1, back = 1}
    context_of(state)->UpdateSubresource(slot.buffer, 0, &box, raw_data(data), 0, 0)
}

buffer_destroy :: proc(state: ^State, buffer: Buffer) {
    check_thread(state)
    slot := slot_get(state.buffers[:], u32(buffer))
    if slot == nil do return
    release(&slot.view)
    release(&slot.buffer)
    slot.in_use = false
}

// =================================================================================================
// Targets and passes
// =================================================================================================

// Gets its memory with the first pass, when the size is known. sample_count 4 works on every GPU of this level.
@(require_results)
target_create :: proc(state: ^State, sample_count: u32 = 4) -> (target: Target, ok: bool) {
    check_thread(state)
    slot_idx, handle := slot_take(state.targets[:]) or_return
    state.targets[slot_idx].sample_count = sample_count
    return Target(handle), true
}

@(private = "file")
target_release :: proc(state: ^State, slot: ^Target_Slot) {
    release(&slot.depth_view)
    release(&slot.depth)
    release(&slot.color_view)
    release(&slot.color)
    gfx.texture_destroy(state.rhi, slot.resolved)
    slot.resolved = gfx.TEXTURE_NIL
    slot.room_px, slot.size_px = {}, {}
}

@(private = "file", require_results)
target_reserve :: proc(state: ^State, slot: ^Target_Slot, size_px: [2]u32) -> (ok: bool) {
    want_px := (size_px + TARGET_BUCKET_PX - 1) / TARGET_BUCKET_PX * TARGET_BUCKET_PX
    if want_px == slot.room_px do return true
    target_release(state, slot)
    defer if !ok do target_release(state, slot)

    device := state.rhi.device
    desc   := d3d11.TEXTURE2D_DESC{
        Width = want_px.x, Height = want_px.y, MipLevels = 1, ArraySize = 1,
        Format = .R8G8B8A8_UNORM, SampleDesc = {Count = slot.sample_count}, Usage = .DEFAULT, BindFlags = {.RENDER_TARGET},
    }
    if device->CreateTexture2D(&desc, nil, &slot.color) < 0                    do return false
    if device->CreateRenderTargetView(slot.color, nil, &slot.color_view) < 0   do return false
    desc.Format, desc.BindFlags = .D32_FLOAT, {.DEPTH_STENCIL}
    if device->CreateTexture2D(&desc, nil, &slot.depth) < 0                    do return false
    if device->CreateDepthStencilView(slot.depth, nil, &slot.depth_view) < 0   do return false
    slot.resolved = gfx.texture_create(state.rhi, {width_px = want_px.x, height_px = want_px.y, filter = .Nearest}) or_return
    slot.room_px  = want_px
    return true
}

// ok = false: no memory or no device. Then the last picture stays.
@(require_results)
pass_begin :: proc(state: ^State, target: Target, size_px: [2]u32, clear_color: [4]f32) -> (ok: bool) {
    check_thread(state)
    assert(state.pass_target == 0, "the last pass was not ended")
    slot := slot_get(state.targets[:], u32(target))
    if slot == nil || size_px.x == 0 || size_px.y == 0 || state.rhi.device_lost do return false
    target_reserve(state, slot, size_px) or_return

    state.pass_target, state.pass_pipeline, state.stats = target, 0, {}
    slot.size_px = size_px

    gpu := context_of(state)
    _    = pass_ms(state)
    state.pass_timer = nil
    if timer := &state.timers[state.timer_next % TIMER_COUNT]; !timer.in_flight {
        state.pass_timer = timer
        gpu->Begin(timer.disjoint)
        gpu->End(timer.start)
    }
    clear_color := clear_color
    gpu->OMSetRenderTargets(1, &slot.color_view, slot.depth_view)
    gpu->ClearRenderTargetView(slot.color_view, &clear_color)
    gpu->ClearDepthStencilView(slot.depth_view, {.DEPTH}, 0, 0)
    viewport := d3d11.VIEWPORT{Width = f32(size_px.x), Height = f32(size_px.y), MaxDepth = 1}
    gpu->RSSetViewports(1, &viewport)
    gpu->VSSetConstantBuffers(0, CONSTANT_SLOT_COUNT, &state.constants[0])
    gpu->PSSetConstantBuffers(0, CONSTANT_SLOT_COUNT, &state.constants[0])
    return true
}

pass_end :: proc(state: ^State) {
    check_thread(state)
    slot := slot_get(state.targets[:], u32(state.pass_target))
    assert(slot != nil, "no pass is open")
    state.pass_target = 0

    // The UI pass sets all it uses, but no depth state, and it must not find our buffers in its shader slots.
    gpu   := context_of(state)
    nones := [STORAGE_SLOT_COUNT]^d3d11.IShaderResourceView{}
    gpu->OMSetRenderTargets(0, nil, nil)
    gpu->OMSetDepthStencilState(nil, 0)
    gpu->VSSetShaderResources(0, STORAGE_SLOT_COUNT, &nones[0])
    gpu->PSSetShaderResources(0, STORAGE_SLOT_COUNT, &nones[0])

    if image := gfx.texture_image(state.rhi, slot.resolved); image.tex_slot != 0 {
        resolved := state.rhi.textures[image.tex_slot].texture
        if slot.sample_count > 1 do gpu->ResolveSubresource(resolved, 0, slot.color, 0, .R8G8B8A8_UNORM)
        else                     do gpu->CopyResource(resolved, slot.color)
    }
    if timer := state.pass_timer; timer != nil {
        gpu->End(timer.end)
        gpu->End(timer.disjoint)
        timer.in_flight   = true
        state.timer_next += 1
    }
}

// GPU time of the newest pass that is done, clear and resolve included. Never waits.
pass_ms :: proc(state: ^State) -> f32 {
    check_thread(state)
    gpu := context_of(state)
    no_flush := transmute(u32)d3d11.ASYNC_GETDATA_FLAGS{.DONOTFLUSH}
    for age in 0 ..< u32(TIMER_COUNT) { // Oldest first
        timer := &state.timers[(state.timer_next + age) % TIMER_COUNT]
        if !timer.in_flight do continue
        disjoint: d3d11.QUERY_DATA_TIMESTAMP_DISJOINT
        start, end: u64
        if gpu->GetData(timer.disjoint, &disjoint, size_of(disjoint), no_flush) != 0 do break
        if gpu->GetData(timer.start, &start, size_of(start), no_flush) != 0         do break
        if gpu->GetData(timer.end, &end, size_of(end), no_flush) != 0                do break
        timer.in_flight = false
        if !disjoint.Disjoint && disjoint.Frequency > 0 && end > start {
            state.last_pass_ms = f32(f64(end - start) * 1000 / f64(disjoint.Frequency))
        }
    }
    return state.last_pass_ms
}

// =================================================================================================
// Drawing, between pass_begin and pass_end
// =================================================================================================

set_pipeline :: proc(state: ^State, pipeline: Pipeline) {
    assert(state.pass_target != 0, "no pass is open")
    slot := slot_get(state.pipelines[:], u32(pipeline))
    assert(slot != nil, "stale pipeline")
    state.pass_pipeline = pipeline
    gpu := context_of(state)
    gpu->IASetPrimitiveTopology(.TRIANGLELIST if slot.topology == .Triangles else .LINELIST)
    gpu->IASetInputLayout(slot.input_layout)
    gpu->VSSetShader(slot.vertex_shader, nil, 0)
    gpu->PSSetShader(slot.pixel_shader, nil, 0)
    gpu->RSSetState(slot.rasterizer)
    gpu->OMSetDepthStencilState(slot.depth_state, 0)
    gpu->OMSetBlendState(slot.blend_state, nil, 0xFFFF_FFFF)
}

// After set_pipeline, which knows the stride.
set_vertex_buffer :: proc(state: ^State, vertex_slot: u32, buffer: Buffer) {
    pipeline := slot_get(state.pipelines[:], u32(state.pass_pipeline))
    slot     := slot_get(state.buffers[:], u32(buffer))
    assert(pipeline != nil && slot != nil && slot.desc.kind == .Vertex)
    stride, offset := pipeline.slots[vertex_slot].stride_bytes, u32(0)
    context_of(state)->IASetVertexBuffers(vertex_slot, 1, &slot.buffer, &stride, &offset)
}

set_index_buffer :: proc(state: ^State, buffer: Buffer) {
    slot := slot_get(state.buffers[:], u32(buffer))
    assert(slot != nil && slot.desc.kind == .Index)
    context_of(state)->IASetIndexBuffer(slot.buffer, .R32_UINT, 0)
}

// register(t<slot>) in both shaders
set_storage :: proc(state: ^State, storage_slot: u32, buffer: Buffer) {
    slot := slot_get(state.buffers[:], u32(buffer))
    assert(slot != nil && slot.desc.kind == .Storage && storage_slot < STORAGE_SLOT_COUNT)
    context_of(state)->VSSetShaderResources(storage_slot, 1, &slot.view)
    context_of(state)->PSSetShaderResources(storage_slot, 1, &slot.view)
}

// register(b<slot>) in both shaders. Can change between draws.
set_constants_raw :: proc(state: ^State, constant_slot: u32, data: []u8) {
    check_thread(state)
    assert(constant_slot < CONSTANT_SLOT_COUNT && len(data) <= CONSTANT_BYTES_MAX)
    mapped: d3d11.MAPPED_SUBRESOURCE
    if context_of(state)->Map(state.constants[constant_slot], 0, .WRITE_DISCARD, {}, &mapped) < 0 do return
    defer context_of(state)->Unmap(state.constants[constant_slot], 0)
    mem.copy_non_overlapping(mapped.pData, raw_data(data), len(data))
}

@(private = "file")
stats_count :: proc(state: ^State, count, instance_count: u32) {
    pipeline := slot_get(state.pipelines[:], u32(state.pass_pipeline))
    assert(pipeline != nil, "no pipeline is set")
    state.stats.draw_count += 1
    if pipeline.topology == .Triangles do state.stats.triangle_count += u64(count / 3) * u64(instance_count)
}

draw :: proc(state: ^State, vertex_count: u32, instance_count: u32 = 1, first_vertex: u32 = 0, first_instance: u32 = 0) {
    if vertex_count == 0 || instance_count == 0 do return
    stats_count(state, vertex_count, instance_count)
    context_of(state)->DrawInstanced(vertex_count, instance_count, first_vertex, first_instance)
}

draw_indexed :: proc(state: ^State, index_count: u32, instance_count: u32 = 1, first_index: u32 = 0, base_vertex: i32 = 0, first_instance: u32 = 0) {
    if index_count == 0 || instance_count == 0 do return
    stats_count(state, index_count, instance_count)
    context_of(state)->DrawIndexedInstanced(index_count, instance_count, first_index, base_vertex, first_instance)
}
