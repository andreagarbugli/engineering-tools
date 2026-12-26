#+build windows, linux
package gfx

import "core:fmt"
import "core:math"
import "core:strings"
import gl "vendor:OpenGL"
import "../base"
import "../platform"

// =================================================================================================
// OpenGL 4.5 Core Profile Backend
// =================================================================================================

when GFX_BACKEND == "gl45" {

@(private = "file")
GL45_SHADER_SOURCE :: #load("prim_gl45.glsl", string)

@(private = "file") GL45_GPU_TIMER_SLOTS     :: 3
@(private = "file") GL45_SCENE_TEX_BUCKET_PX :: i32(256)
@(private = "file") GL45_LAYER_POOL_CAPACITY :: 8
@(private = "file") GL45_LAYER_TEX_BUCKET_PX :: i32(256)
@(private = "file") GL45_LAYER_SLOT_BASE     :: u16(TEXTURE_CAPACITY)
#assert(int(GL45_LAYER_SLOT_BASE) + GL45_LAYER_POOL_CAPACITY < int(TEXTURE_SLOT_SCENE))

@(private = "file")
GL45_Frame_Constants :: struct {
    viewport_size_px:   [2]f32,
    text_gamma:         f32,
    instance_offset:    u32,
    scene_size_px:      [2]f32,
    viewport_origin_px: [2]f32,
    y_flip:             f32,
    _pad0:              f32,
    _pad1:              f32,
    _pad2:              f32,
}
#assert(size_of(GL45_Frame_Constants) == 48)

@(private = "file")
GL45_Timer_Slot :: struct {
    start_query: u32,
    end_query:   u32,
    in_flight:   bool,
}

@(private = "file")
GL45_Layer_Target :: struct {
    texture:   u32,
    fbo:       u32,
    width_px:  i32,
    height_px: i32,
    in_use:    bool,
}

@(private = "file")
GL45_Texture_Slot :: struct {
    texture:       u32,
    fbo:           u32, // Non-zero only when desc.render_target = true
    width_px:      u32,
    height_px:     u32,
    generation:    u16,
    filter:        Texture_Filter,
    render_target: bool,
    in_use:        bool,
}

@(private)
_State :: struct {
    native_window:      platform.Native_Window,
    ctx:                GL_Context_Platform,

    empty_vao:          u32,
    prog_main:          u32,
    prog_glass:         u32,
    prog_kawase_down:   u32,
    prog_kawase_up:     u32,
    frame_ubo:          u32,
    prims_ssbo:         u32,
    primitives_room:    u32,

    nearest_sampler:    u32,
    linear_sampler:     u32,

    glyph_atlas_tex:    u32,
    glyph_atlas_size_px: u16,

    viewport_w_px:      i32,
    viewport_h_px:      i32,

    timer_slots:        [GL45_GPU_TIMER_SLOTS]GL45_Timer_Slot,
    timer_write_idx:    u32,
    timer_last_submitted: u32,

    offscreen_tex:      u32,
    offscreen_fbo:      u32,
    offscreen_w_px:     i32,
    offscreen_h_px:     i32,

    scene_tex:          u32,
    scene_fbo:          u32,
    scene_w_px:         i32,
    scene_h_px:         i32,
    blur_tex:           [2]u32,
    blur_fbo:           [2]u32,
    blur_w_px:          i32,
    blur_h_px:          i32,

    textures:           [TEXTURE_CAPACITY]GL45_Texture_Slot,
    layer_pool:         [GL45_LAYER_POOL_CAPACITY]GL45_Layer_Target,
}

// =================================================================================================
// Shader & Resource Helpers
// =================================================================================================

@(private = "file", require_results)
gl45_compile_shader :: proc(shader_type: u32, define_line: string) -> (shader: u32, ok: bool) {
    shader = gl.CreateShader(shader_type)
    if shader == 0 do return 0, false

    header := fmt.tprintf("#version 450 core\n#define %s 1\n", define_line)
    ptrs   := [2]cstring{ strings.clone_to_cstring(header, context.temp_allocator), strings.clone_to_cstring(GL45_SHADER_SOURCE, context.temp_allocator) }
    lens   := [2]i32{ i32(len(header)), i32(len(GL45_SHADER_SOURCE)) }
    gl.ShaderSource(shader, 2, &ptrs[0], &lens[0])
    gl.CompileShader(shader)

    status: i32
    gl.GetShaderiv(shader, gl.COMPILE_STATUS, &status)
    if status == 0 {
        log_buf: [1024]u8
        log_len: i32
        gl.GetShaderInfoLog(shader, len(log_buf), &log_len, &log_buf[0])
        fmt.eprintfln("GL45 shader compile failed (%s): %s", define_line, string(log_buf[:max(log_len, 0)]))
        gl.DeleteShader(shader)
        return 0, false
    }
    return shader, true
}

@(private = "file", require_results)
gl45_link_program :: proc(vs_define, fs_define: string) -> (program: u32, ok: bool) {
    vs, vs_ok := gl45_compile_shader(gl.VERTEX_SHADER, vs_define)
    if !vs_ok do return 0, false
    defer gl.DeleteShader(vs)

    fs, fs_ok := gl45_compile_shader(gl.FRAGMENT_SHADER, fs_define)
    if !fs_ok do return 0, false
    defer gl.DeleteShader(fs)

    program = gl.CreateProgram()
    gl.AttachShader(program, vs)
    gl.AttachShader(program, fs)
    gl.LinkProgram(program)

    status: i32
    gl.GetProgramiv(program, gl.LINK_STATUS, &status)
    if status == 0 {
        log_buf: [1024]u8
        log_len: i32
        gl.GetProgramInfoLog(program, len(log_buf), &log_len, &log_buf[0])
        fmt.eprintfln("GL45 program link failed (%s + %s): %s", vs_define, fs_define, string(log_buf[:max(log_len, 0)]))
        gl.DeleteProgram(program)
        return 0, false
    }
    return program, true
}

@(private = "file")
gl45_make_rgba8_target :: proc(width_px, height_px: i32) -> (tex: u32, fbo: u32) {
    gl.GenTextures(1, &tex)
    gl.BindTexture(gl.TEXTURE_2D, tex)
    gl.TexStorage2D(gl.TEXTURE_2D, 1, gl.RGBA8, width_px, height_px)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)

    gl.GenFramebuffers(1, &fbo)
    gl.BindFramebuffer(gl.FRAMEBUFFER, fbo)
    gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, tex, 0)
    assert(gl.CheckFramebufferStatus(gl.FRAMEBUFFER) == gl.FRAMEBUFFER_COMPLETE, "GL45 FBO incomplete")
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
    return tex, fbo
}

@(private = "file")
gl45_release_scene_copy :: proc(rhi: ^State) {
    for i in 0 ..< 2 {
        if rhi.blur_fbo[i] != 0 do gl.DeleteFramebuffers(1, &rhi.blur_fbo[i])
        if rhi.blur_tex[i] != 0 do gl.DeleteTextures(1, &rhi.blur_tex[i])
        rhi.blur_fbo[i], rhi.blur_tex[i] = 0, 0
    }
    rhi.blur_w_px, rhi.blur_h_px = 0, 0
    if rhi.scene_fbo != 0 do gl.DeleteFramebuffers(1, &rhi.scene_fbo)
    if rhi.scene_tex != 0 do gl.DeleteTextures(1, &rhi.scene_tex)
    rhi.scene_fbo, rhi.scene_tex = 0, 0
    rhi.scene_w_px, rhi.scene_h_px = 0, 0
}

@(private = "file")
gl45_release_layer_pool :: proc(rhi: ^State) {
    for &slot in rhi.layer_pool {
        if slot.fbo != 0     do gl.DeleteFramebuffers(1, &slot.fbo)
        if slot.texture != 0 do gl.DeleteTextures(1, &slot.texture)
        slot = {}
    }
}

@(private = "file", require_results)
gl45_acquire_layer_target :: proc(rhi: ^State, min_w_px, min_h_px: i32) -> (pool_idx: int, ok: bool) {
    want_w := max(((min_w_px + GL45_LAYER_TEX_BUCKET_PX - 1) / GL45_LAYER_TEX_BUCKET_PX) * GL45_LAYER_TEX_BUCKET_PX, GL45_LAYER_TEX_BUCKET_PX)
    want_h := max(((min_h_px + GL45_LAYER_TEX_BUCKET_PX - 1) / GL45_LAYER_TEX_BUCKET_PX) * GL45_LAYER_TEX_BUCKET_PX, GL45_LAYER_TEX_BUCKET_PX)

    best_idx := -1
    for &slot, idx in rhi.layer_pool {
        if slot.in_use do continue
        if slot.texture != 0 && slot.width_px >= min_w_px && slot.height_px >= min_h_px {
            slot.in_use = true
            return idx, true
        }
        if best_idx < 0 do best_idx = idx
    }
    if best_idx < 0 do return -1, false

    slot := &rhi.layer_pool[best_idx]
    if slot.fbo != 0     do gl.DeleteFramebuffers(1, &slot.fbo)
    if slot.texture != 0 do gl.DeleteTextures(1, &slot.texture)
    slot^ = {}

    slot.texture, slot.fbo = gl45_make_rgba8_target(want_w, want_h)
    slot.width_px  = want_w
    slot.height_px = want_h
    slot.in_use    = true
    return best_idx, true
}

@(private = "file")
gl45_ensure_offscreen :: proc(rhi: ^State, width_px, height_px: i32) {
    assert(width_px > 0 && height_px > 0)
    if rhi.offscreen_tex != 0 && rhi.offscreen_w_px == width_px && rhi.offscreen_h_px == height_px do return
    if rhi.offscreen_fbo != 0 do gl.DeleteFramebuffers(1, &rhi.offscreen_fbo)
    if rhi.offscreen_tex != 0 do gl.DeleteTextures(1, &rhi.offscreen_tex)
    rhi.offscreen_tex, rhi.offscreen_fbo = gl45_make_rgba8_target(width_px, height_px)
    rhi.offscreen_w_px = width_px
    rhi.offscreen_h_px = height_px
}

@(private = "file")
gl45_prims_set_room :: proc(rhi: ^State, room: u32) -> bool {
    assert(room > 0 && room <= rhi.primitives_capacity)
    if rhi.prims_ssbo == 0 do gl.GenBuffers(1, &rhi.prims_ssbo)
    gl.BindBuffer(gl.SHADER_STORAGE_BUFFER, rhi.prims_ssbo)
    gl.BufferData(gl.SHADER_STORAGE_BUFFER, int(room) * size_of(base.Primitive_Instance), nil, gl.STREAM_DRAW)
    rhi.primitives_room = room
    return true
}

@(private = "file")
gl45_upload_ubo :: proc(rhi: ^State, fc: GL45_Frame_Constants) {
    local := fc
    gl.BindBuffer(gl.UNIFORM_BUFFER, rhi.frame_ubo)
    gl.BufferSubData(gl.UNIFORM_BUFFER, 0, size_of(local), &local)
}

@(private = "file")
gl45_kawase_blur_scene :: proc(
    rhi:            ^State,
    caller_fbo:     u32,
    x0, y0, x1, y1: i32,
    width_px:       i32,
    height_px:      i32,
    blur_radius_px: f32,
) {
    want_w := max(rhi.scene_w_px / 2, 1)
    want_h := max(rhi.scene_h_px / 2, 1)
    if rhi.blur_tex[0] == 0 || rhi.blur_w_px != want_w || rhi.blur_h_px != want_h {
        for i in 0 ..< 2 {
            if rhi.blur_fbo[i] != 0 do gl.DeleteFramebuffers(1, &rhi.blur_fbo[i])
            if rhi.blur_tex[i] != 0 do gl.DeleteTextures(1, &rhi.blur_tex[i])
            rhi.blur_tex[i], rhi.blur_fbo[i] = gl45_make_rgba8_target(want_w, want_h)
        }
        rhi.blur_w_px = want_w
        rhi.blur_h_px = want_h
    }

    kawase_offset := max(blur_radius_px * 0.25, 1.0)
    uv_max_scene  := [2]f32{ (f32(width_px) - 0.5) / f32(rhi.scene_w_px), (f32(height_px) - 0.5) / f32(rhi.scene_h_px) }

    pad_half_up   := i32(math.ceil(blur_radius_px * 0.5)) + 4
    pad_half_down := pad_half_up + i32(math.ceil(kawase_offset)) + 2

    sx0_d := clamp(x0 / 2 - pad_half_down, 0, want_w)
    sy0_d := clamp(y0 / 2 - pad_half_down, 0, want_h)
    sx1_d := clamp((x1 + 1) / 2 + pad_half_down, 0, want_w)
    sy1_d := clamp((y1 + 1) / 2 + pad_half_down, 0, want_h)

    sx0_u := clamp(x0 / 2 - pad_half_up, 0, want_w)
    sy0_u := clamp(y0 / 2 - pad_half_up, 0, want_h)
    sx1_u := clamp((x1 + 1) / 2 + pad_half_up, 0, want_w)
    sy1_u := clamp((y1 + 1) / 2 + pad_half_up, 0, want_h)

    gl.Disable(gl.BLEND)
    gl.Viewport(0, 0, want_w, want_h)

    // Pass 1: scene_tex -> blur_fbo[0] (top-down row 0 = v 0).
    gl.Scissor(sx0_d, sy0_d, max(sx1_d - sx0_d, 0), max(sy1_d - sy0_d, 0))
    gl.BindFramebuffer(gl.FRAMEBUFFER, rhi.blur_fbo[0])
    gl.UseProgram(rhi.prog_kawase_down)
    gl45_upload_ubo(rhi, GL45_Frame_Constants{
        viewport_size_px = { f32(rhi.scene_w_px), f32(rhi.scene_h_px) },
        text_gamma       = kawase_offset,
        scene_size_px    = uv_max_scene,
    })
    gl.ActiveTexture(gl.TEXTURE2)
    gl.BindTexture(gl.TEXTURE_2D, rhi.scene_tex)
    gl.DrawArrays(gl.TRIANGLES, 0, 3)

    // Pass 2: blur_tex[0] -> blur_fbo[1].
    gl.Scissor(sx0_u, sy0_u, max(sx1_u - sx0_u, 0), max(sy1_u - sy0_u, 0))
    gl.BindFramebuffer(gl.FRAMEBUFFER, rhi.blur_fbo[1])
    gl.UseProgram(rhi.prog_kawase_up)
    gl45_upload_ubo(rhi, GL45_Frame_Constants{
        viewport_size_px = { f32(want_w), f32(want_h) },
        text_gamma       = kawase_offset,
        scene_size_px    = uv_max_scene,
    })
    gl.ActiveTexture(gl.TEXTURE2)
    gl.BindTexture(gl.TEXTURE_2D, rhi.blur_tex[0])
    gl.DrawArrays(gl.TRIANGLES, 0, 3)

    // Restore caller FBO & primitive state, bind blur_tex[1] to unit 3.
    gl.BindFramebuffer(gl.FRAMEBUFFER, caller_fbo)
    gl.Viewport(0, 0, width_px, height_px)
    gl.Scissor(0, 0, width_px, height_px)
    gl.Enable(gl.BLEND)
    gl.ActiveTexture(gl.TEXTURE3)
    gl.BindTexture(gl.TEXTURE_2D, rhi.blur_tex[1])
}

@(private = "file")
gl45_copy_scene :: proc(
    rhi:            ^State,
    caller_fbo:     u32,
    region_px:      [4]f32,
    width_px:       i32,
    height_px:      i32,
    blur_radius_px: f32,
) {
    want_w_px := ((width_px  + GL45_SCENE_TEX_BUCKET_PX - 1) / GL45_SCENE_TEX_BUCKET_PX) * GL45_SCENE_TEX_BUCKET_PX
    want_h_px := ((height_px + GL45_SCENE_TEX_BUCKET_PX - 1) / GL45_SCENE_TEX_BUCKET_PX) * GL45_SCENE_TEX_BUCKET_PX
    if rhi.scene_tex == 0 || rhi.scene_w_px < width_px || rhi.scene_h_px < height_px {
        gl45_release_scene_copy(rhi)
        rhi.scene_tex, rhi.scene_fbo = gl45_make_rgba8_target(want_w_px, want_h_px)
        rhi.scene_w_px = want_w_px
        rhi.scene_h_px = want_h_px
    }

    x0 := clamp(i32(math.floor(region_px.x)), 0, width_px)
    y0 := clamp(i32(math.floor(region_px.y)), 0, height_px)
    x1 := clamp(i32(math.ceil(region_px.z)),  0, width_px)
    y1 := clamp(i32(math.ceil(region_px.w)),  0, height_px)
    if x1 <= x0 || y1 <= y0 do return

    gl.Disable(gl.SCISSOR_TEST)
    gl.BindFramebuffer(gl.READ_FRAMEBUFFER, caller_fbo)
    gl.BindFramebuffer(gl.DRAW_FRAMEBUFFER, rhi.scene_fbo)
    if caller_fbo == 0 {
        // Default FBO is bottom-up; flip vertically into top-down scene_tex (v=0 at top).
        gl.BlitFramebuffer(x0, height_px - y1, x1, height_px - y0, x0, y1, x1, y0, gl.COLOR_BUFFER_BIT, gl.NEAREST)
    } else {
        // Offscreen FBOs are already top-down (y_flip = -1).
        gl.BlitFramebuffer(x0, y0, x1, y1, x0, y0, x1, y1, gl.COLOR_BUFFER_BIT, gl.NEAREST)
    }
    gl.BindFramebuffer(gl.FRAMEBUFFER, caller_fbo)
    gl.Enable(gl.SCISSOR_TEST)

    if blur_radius_px > 0.25 {
        gl45_kawase_blur_scene(rhi, caller_fbo, x0, y0, x1, y1, width_px, height_px, blur_radius_px)
    }
}

// =================================================================================================
// GPU Timers
// =================================================================================================

@(private = "file")
gl45_poll_timers :: proc(rhi: ^State) {
    for &slot in rhi.timer_slots {
        if !slot.in_flight || slot.end_query == 0 do continue
        avail: u32
        gl.GetQueryObjectuiv(slot.end_query, gl.QUERY_RESULT_AVAILABLE, &avail)
        if avail == 0 do continue
        t0, t1: u64
        gl.GetQueryObjectui64v(slot.start_query, gl.QUERY_RESULT, &t0)
        gl.GetQueryObjectui64v(slot.end_query, gl.QUERY_RESULT, &t1)
        slot.in_flight = false
        if t1 >= t0 {
            rhi.gpu_last_ms = f32(f64(t1 - t0) / 1_000_000.0)
        }
    }
}

@(require_results)
gpu_wait_last_ms :: proc(rhi: ^State) -> (ms: f32, ok: bool) {
    assert(rhi != nil)
    slot := &rhi.timer_slots[rhi.timer_last_submitted]
    if !slot.in_flight || slot.end_query == 0 do return rhi.gpu_last_ms, false
    gl.Flush()
    t0, t1: u64
    gl.GetQueryObjectui64v(slot.start_query, gl.QUERY_RESULT, &t0)
    gl.GetQueryObjectui64v(slot.end_query, gl.QUERY_RESULT, &t1)
    slot.in_flight = false
    if t1 < t0 do return 0, false
    rhi.gpu_last_ms = f32(f64(t1 - t0) / 1_000_000.0)
    return rhi.gpu_last_ms, true
}

// =================================================================================================
// Lifecycle & Submission
// =================================================================================================

@(require_results)
init :: proc(
    rhi:                 ^State,
    native_window:       platform.Native_Window,
    primitives_capacity: u32,
    no_driver_threads:   bool = false,
) -> (ok: bool) {
    assert(rhi != nil && primitives_capacity > 0)
    rhi^ = State{
        native_window       = native_window,
        clear_color         = { 0x0e / 255.0, 0x0e / 255.0, 0x10 / 255.0, 1.0 },
        text_gamma          = 0.78,
        primitives_capacity = primitives_capacity,
        no_driver_threads   = no_driver_threads,
    }
    defer if !ok do shutdown(rhi)

    if !gl_ctx_init(&rhi.ctx, native_window) do return false

    // Compile all 4 shader programs from embedded GLSL 450 source.
    rhi.prog_main,        ok = gl45_link_program("PASS_VS", "PASS_FS_MAIN");              if !ok do return false
    rhi.prog_glass,       ok = gl45_link_program("PASS_VS", "PASS_FS_GLASS");             if !ok do return false
    rhi.prog_kawase_down, ok = gl45_link_program("PASS_VS_FULLSCREEN", "PASS_FS_KAWASE_DOWN"); if !ok do return false
    rhi.prog_kawase_up,   ok = gl45_link_program("PASS_VS_FULLSCREEN", "PASS_FS_KAWASE_UP");   if !ok do return false

    gl.GenVertexArrays(1, &rhi.empty_vao)
    gl.BindVertexArray(rhi.empty_vao)

    gl.GenBuffers(1, &rhi.frame_ubo)
    gl.BindBuffer(gl.UNIFORM_BUFFER, rhi.frame_ubo)
    gl.BufferData(gl.UNIFORM_BUFFER, size_of(GL45_Frame_Constants), nil, gl.STREAM_DRAW)
    gl.BindBufferBase(gl.UNIFORM_BUFFER, 0, rhi.frame_ubo)

    if !gl45_prims_set_room(rhi, prims_room(0, primitives_capacity)) do return false

    gl.GenSamplers(1, &rhi.nearest_sampler)
    gl.SamplerParameteri(rhi.nearest_sampler, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
    gl.SamplerParameteri(rhi.nearest_sampler, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
    gl.SamplerParameteri(rhi.nearest_sampler, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
    gl.SamplerParameteri(rhi.nearest_sampler, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)

    gl.GenSamplers(1, &rhi.linear_sampler)
    gl.SamplerParameteri(rhi.linear_sampler, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
    gl.SamplerParameteri(rhi.linear_sampler, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
    gl.SamplerParameteri(rhi.linear_sampler, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
    gl.SamplerParameteri(rhi.linear_sampler, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)

    gl.BindSampler(1, rhi.nearest_sampler)
    gl.BindSampler(2, rhi.linear_sampler)
    gl.BindSampler(3, rhi.linear_sampler)
    gl.BindSampler(4, rhi.nearest_sampler)

    if glyph_atlas_reserve(rhi, base.GLYPH_ATLAS_SIZE_START_PX) == 0 do return false

    for &slot in rhi.timer_slots {
        gl.GenQueries(1, &slot.start_query)
        gl.GenQueries(1, &slot.end_query)
    }

    gl.Disable(gl.DEPTH_TEST)
    gl.Disable(gl.CULL_FACE)
    gl.Disable(gl.FRAMEBUFFER_SRGB) // Render in gamma space to match browser goldens
    gl.Enable(gl.BLEND)
    gl.BlendFuncSeparate(gl.ONE, gl.ONE_MINUS_SRC_ALPHA, gl.ONE, gl.ONE_MINUS_SRC_ALPHA)
    gl.Enable(gl.SCISSOR_TEST)

    ok = true
    return true
}

@(require_results)
recreate :: proc(rhi: ^State) -> bool {
    assert(rhi != nil)
    window            := rhi.native_window
    capacity          := rhi.primitives_capacity
    no_driver_threads := rhi.no_driver_threads
    generations: [TEXTURE_CAPACITY]u16
    for &slot, idx in rhi.textures do generations[idx] = slot.generation

    shutdown(rhi)
    ok := init(rhi, window, capacity, no_driver_threads)
    rhi.device_lost = !ok
    for &slot, idx in rhi.textures do slot.generation = generations[idx]
    return ok
}

shutdown :: proc(rhi: ^State) {
    assert(rhi != nil)
    if rhi.ctx.hglrc != nil {
        for &slot in rhi.timer_slots {
            if slot.start_query != 0 do gl.DeleteQueries(1, &slot.start_query)
            if slot.end_query != 0   do gl.DeleteQueries(1, &slot.end_query)
        }
        for &slot in rhi.textures {
            if slot.fbo != 0     do gl.DeleteFramebuffers(1, &slot.fbo)
            if slot.texture != 0 do gl.DeleteTextures(1, &slot.texture)
        }
        gl45_release_layer_pool(rhi)
        gl45_release_scene_copy(rhi)
        if rhi.offscreen_fbo != 0    do gl.DeleteFramebuffers(1, &rhi.offscreen_fbo)
        if rhi.offscreen_tex != 0    do gl.DeleteTextures(1, &rhi.offscreen_tex)
        if rhi.glyph_atlas_tex != 0  do gl.DeleteTextures(1, &rhi.glyph_atlas_tex)
        if rhi.nearest_sampler != 0  do gl.DeleteSamplers(1, &rhi.nearest_sampler)
        if rhi.linear_sampler != 0   do gl.DeleteSamplers(1, &rhi.linear_sampler)
        if rhi.prims_ssbo != 0       do gl.DeleteBuffers(1, &rhi.prims_ssbo)
        if rhi.frame_ubo != 0        do gl.DeleteBuffers(1, &rhi.frame_ubo)
        if rhi.empty_vao != 0        do gl.DeleteVertexArrays(1, &rhi.empty_vao)
        if rhi.prog_kawase_up != 0   do gl.DeleteProgram(rhi.prog_kawase_up)
        if rhi.prog_kawase_down != 0 do gl.DeleteProgram(rhi.prog_kawase_down)
        if rhi.prog_glass != 0       do gl.DeleteProgram(rhi.prog_glass)
        if rhi.prog_main != 0        do gl.DeleteProgram(rhi.prog_main)
        gl_ctx_shutdown(&rhi.ctx)
    }
    rhi^ = {}
}

@(private)
backend_resize :: proc(rhi: ^State, width_px, height_px: i32) {
    assert(rhi != nil && width_px > 0 && height_px > 0)
    rhi.viewport_w_px = width_px
    rhi.viewport_h_px = height_px
}

release_unused_memory :: proc(rhi: ^State) {
    assert(rhi != nil)
    if rhi.ctx.hglrc == nil || rhi.device_lost do return
    gl45_release_layer_pool(rhi)
    gl45_release_scene_copy(rhi)
    room := prims_room(rhi.frame_instance_count, rhi.primitives_capacity)
    if room < rhi.primitives_room do _ = gl45_prims_set_room(rhi, room)
}

@(require_results)
info :: proc(rhi: ^State) -> (info: Info) {
    assert(rhi != nil)
    if rhi.ctx.hglrc == nil do return {}
    info.backend     = "OpenGL 4.5 Core"
    if renderer := gl.GetString(gl.RENDERER); renderer != nil do info.adapter = string(renderer)
    if version  := gl.GetString(gl.VERSION);  version  != nil do info.driver  = string(version)
    info.prims_room  = rhi.primitives_room
    info.prims_bytes = u64(rhi.primitives_room) * size_of(base.Primitive_Instance)
    info.atlas_bytes = u64(rhi.glyph_atlas_size_px) * u64(rhi.glyph_atlas_size_px)
    info.glass_bytes = u64(rhi.scene_w_px) * u64(rhi.scene_h_px) * 4 + u64(rhi.blur_w_px) * u64(rhi.blur_h_px) * 8
    for &slot in rhi.textures {
        if slot.in_use do info.images_bytes += u64(slot.width_px) * u64(slot.height_px) * 4
    }
    for &slot in rhi.layer_pool {
        if slot.texture != 0 do info.glass_bytes += u64(slot.width_px) * u64(slot.height_px) * 4
    }
    if rhi.viewport_w_px > 0 && rhi.viewport_h_px > 0 {
        info.window_bytes = u64(rhi.viewport_w_px) * u64(rhi.viewport_h_px) * 2 * 4
    }
    return info
}

@(require_results)
glyph_atlas_reserve :: proc(rhi: ^State, size_px: u16) -> (actual_px: u16) {
    assert(rhi != nil && size_px > 0 && size_px <= base.GLYPH_ATLAS_SIZE_MAX_PX)
    if size_px <= rhi.glyph_atlas_size_px do return rhi.glyph_atlas_size_px

    new_tex: u32
    gl.GenTextures(1, &new_tex)
    gl.BindTexture(gl.TEXTURE_2D, new_tex)
    gl.TexStorage2D(gl.TEXTURE_2D, 1, gl.R8, i32(size_px), i32(size_px))
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)

    if rhi.glyph_atlas_tex != 0 {
        old_sz := i32(rhi.glyph_atlas_size_px)
        gl.CopyImageSubData(
            rhi.glyph_atlas_tex, gl.TEXTURE_2D, 0, 0, 0, 0,
            new_tex,             gl.TEXTURE_2D, 0, 0, 0, 0,
            old_sz, old_sz, 1,
        )
        gl.DeleteTextures(1, &rhi.glyph_atlas_tex)
    }
    rhi.glyph_atlas_tex     = new_tex
    rhi.glyph_atlas_size_px = size_px
    return size_px
}

glyph_atlas_upload_rect :: proc(
    rhi:             ^State,
    x_px:            u16,
    y_px:            u16,
    width_px:        u16,
    height_px:       u16,
    pixels:          [^]u8,
    row_pitch_bytes: u32,
) {
    assert(rhi != nil && rhi.glyph_atlas_tex != 0 && width_px > 0 && height_px > 0)
    gl.BindTexture(gl.TEXTURE_2D, rhi.glyph_atlas_tex)
    gl.PixelStorei(gl.UNPACK_ALIGNMENT, 1)
    gl.PixelStorei(gl.UNPACK_ROW_LENGTH, i32(row_pitch_bytes))
    gl.TexSubImage2D(gl.TEXTURE_2D, 0, i32(x_px), i32(y_px), i32(width_px), i32(height_px), gl.RED, gl.UNSIGNED_BYTE, pixels)
    gl.PixelStorei(gl.UNPACK_ROW_LENGTH, 0)
    rhi.content_revision += 1
}

@(private = "file")
gl45_render_to_fbo :: proc(
    rhi:                ^State,
    fbo:                u32,
    prims_wanted:       []base.Primitive_Instance,
    width_px:           i32,
    height_px:          i32,
    record_timer:       bool         = true,
    viewport_origin_px: [2]f32       = {},
    clear_override:     Maybe([4]f32) = nil,
) {
    assert(rhi != nil && width_px > 0 && height_px > 0)
    if fbo == 0 {
        rhi.viewport_w_px = width_px
        rhi.viewport_h_px = height_px
    }

    gl.BindFramebuffer(gl.FRAMEBUFFER, fbo)
    gl.Viewport(0, 0, width_px, height_px)
    gl.Enable(gl.SCISSOR_TEST)
    gl.Scissor(0, 0, width_px, height_px)
    clear_rgba := clear_override.? or_else rhi.clear_color
    gl.ClearColor(clear_rgba.r, clear_rgba.g, clear_rgba.b, clear_rgba.a)
    gl.Clear(gl.COLOR_BUFFER_BIT)

    slot_idx: u32
    slot:     ^GL45_Timer_Slot
    use_timer := false
    if record_timer {
        gl45_poll_timers(rhi)
        slot_idx  = rhi.timer_write_idx
        slot      = &rhi.timer_slots[slot_idx]
        use_timer = !slot.in_flight && slot.start_query != 0
        if use_timer do gl.QueryCounter(slot.start_query, gl.TIMESTAMP)
    }

    if record_timer {
        rhi.frame_draw_count     = 0
        rhi.frame_instance_count = 0
        rhi.frame_scene_copies   = 0
    }

    prims := prims_wanted
    if u32(len(prims)) > rhi.primitives_room {
        if !gl45_prims_set_room(rhi, prims_room(u32(len(prims)), rhi.primitives_capacity)) do prims = prims[:rhi.primitives_room]
    }

    if len(prims) > 0 {
        y_flip := f32(1.0) if fbo == 0 else f32(-1.0)
        gl.BindBuffer(gl.SHADER_STORAGE_BUFFER, rhi.prims_ssbo)
        gl.BufferData(gl.SHADER_STORAGE_BUFFER, int(rhi.primitives_room) * size_of(base.Primitive_Instance), nil, gl.STREAM_DRAW)
        gl.BufferSubData(gl.SHADER_STORAGE_BUFFER, 0, len(prims) * size_of(base.Primitive_Instance), raw_data(prims))
        gl.BindBufferBase(gl.SHADER_STORAGE_BUFFER, 0, rhi.prims_ssbo)

        gl.BindVertexArray(rhi.empty_vao)
        gl.Enable(gl.BLEND)
        gl.BlendFuncSeparate(gl.ONE, gl.ONE_MINUS_SRC_ALPHA, gl.ONE, gl.ONE_MINUS_SRC_ALPHA)
        gl.UseProgram(rhi.prog_main)

        gl.ActiveTexture(gl.TEXTURE1)
        gl.BindTexture(gl.TEXTURE_2D, rhi.glyph_atlas_tex)
        gl.BindSampler(1, rhi.nearest_sampler)
        gl.BindSampler(2, rhi.linear_sampler)
        gl.BindSampler(3, rhi.linear_sampler)
        gl.BindSampler(4, rhi.nearest_sampler)

        flush_batch :: proc(
            rhi:                ^State,
            width_px:           i32,
            height_px:          i32,
            viewport_origin_px: [2]f32,
            y_flip:             f32,
            batch_start:        u32,
            batch_count:        u32,
        ) {
            if batch_count == 0 do return
            scene_w := f32(rhi.scene_w_px) if rhi.scene_w_px > 0 else f32(width_px)
            scene_h := f32(rhi.scene_h_px) if rhi.scene_h_px > 0 else f32(height_px)
            gl45_upload_ubo(rhi, GL45_Frame_Constants{
                viewport_size_px   = { f32(width_px), f32(height_px) },
                text_gamma         = rhi.text_gamma,
                instance_offset    = batch_start,
                scene_size_px      = { scene_w, scene_h },
                viewport_origin_px = viewport_origin_px,
                y_flip             = y_flip,
            })
            gl.DrawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, i32(batch_count))
        }

        batch_start := u32(0)
        bound_slot  := u16(0)
        bound_glass := false
        prim_count  := u32(len(prims))
        draw_calls  := u32(0)
        scene_plan: Scene_Copy_Plan

        for prim_idx in u32(0) ..< prim_count {
            prim := &prims[prim_idx]
            if prim.kind != .Image {
                if bound_glass {
                    if prim_idx > batch_start {
                        flush_batch(rhi, width_px, height_px, viewport_origin_px, y_flip, batch_start, prim_idx - batch_start)
                        draw_calls += 1
                        batch_start = prim_idx
                    }
                    gl.UseProgram(rhi.prog_main)
                    bound_glass = false
                }
                continue
            }

            want_slot  := prim.tex_slot
            want_glass := (.Glass in prim.flags) && want_slot != 0

            copy_px:     [4]f32
            copy_needed: bool
            if want_slot == TEXTURE_SLOT_SCENE {
                assert(record_timer, "glass over the scene works in the window pass, not in submit_to_texture")
                copy_px, copy_needed = scene_copy_before_glass(&scene_plan, prims, prim_idx, { f32(width_px), f32(height_px) })
            }

            slot_changed  := want_slot != 0 && want_slot != bound_slot
            glass_changed := want_glass != bound_glass
            if !slot_changed && !glass_changed && !copy_needed do continue

            if (bound_slot != 0 || bound_glass || copy_needed || glass_changed) && prim_idx > batch_start {
                flush_batch(rhi, width_px, height_px, viewport_origin_px, y_flip, batch_start, prim_idx - batch_start)
                draw_calls += 1
                batch_start = prim_idx
            }

            if copy_needed {
                blur_px := prim.inset_px
                for &later in prims[prim_idx:] {
                    if later.kind == .Image && (.Glass in later.flags) && later.tex_slot == TEXTURE_SLOT_SCENE {
                        blur_px = max(blur_px, later.inset_px)
                    }
                }
                gl45_copy_scene(rhi, fbo, copy_px, width_px, height_px, blur_px)
                gl.UseProgram(rhi.prog_glass if want_glass else rhi.prog_main)
                bound_glass = want_glass
            } else if glass_changed {
                gl.UseProgram(rhi.prog_glass if want_glass else rhi.prog_main)
                bound_glass = want_glass
            }

            if slot_changed || copy_needed {
                bound_slot = want_slot
                tex_id := u32(0)
                if want_slot == TEXTURE_SLOT_SCENE {
                    tex_id = rhi.scene_tex
                } else if want_slot >= GL45_LAYER_SLOT_BASE && int(want_slot - GL45_LAYER_SLOT_BASE) < GL45_LAYER_POOL_CAPACITY {
                    tex_id = rhi.layer_pool[want_slot - GL45_LAYER_SLOT_BASE].texture
                } else if int(want_slot) > 0 && int(want_slot) < TEXTURE_CAPACITY && rhi.textures[want_slot].in_use {
                    tex_id = rhi.textures[want_slot].texture
                }
                gl.ActiveTexture(gl.TEXTURE2)
                gl.BindTexture(gl.TEXTURE_2D, tex_id)
                gl.ActiveTexture(gl.TEXTURE4)
                gl.BindTexture(gl.TEXTURE_2D, tex_id)
            }
        }

        if prim_count > batch_start {
            flush_batch(rhi, width_px, height_px, viewport_origin_px, y_flip, batch_start, prim_count - batch_start)
            draw_calls += 1
        }
        if record_timer {
            rhi.frame_draw_count     = draw_calls
            rhi.frame_instance_count = prim_count
            rhi.frame_scene_copies   = scene_plan.copy_count
        }
    }

    if use_timer {
        gl.QueryCounter(slot.end_query, gl.TIMESTAMP)
        slot.in_flight           = true
        rhi.timer_last_submitted = slot_idx
        rhi.timer_write_idx      = (slot_idx + 1) % GL45_GPU_TIMER_SLOTS
    }
}

submit_frame :: proc(rhi: ^State, prims: []base.Primitive_Instance, width_px, height_px: i32) {
    if rhi.device_lost do return
    gl45_render_to_fbo(rhi, 0, prims, width_px, height_px)
}

submit_buffer :: proc(rhi: ^State, buffer: ^base.Prim_Buffer, width_px, height_px: i32) {
    assert(rhi != nil && buffer != nil)
    if rhi.device_lost do return
    if buffer.layer_pass_count == 0 {
        gl45_render_to_fbo(rhi, 0, base.prim_slice(buffer), width_px, height_px)
        return
    }

    pass_pool: [base.LAYER_PASS_MAX]int
    for &p in pass_pool do p = -1
    defer for &slot in rhi.layer_pool do slot.in_use = false

    passes := base.prim_layer_passes(buffer)
    for pass_idx := len(passes) - 1; pass_idx >= 0; pass_idx -= 1 {
        pass := &passes[pass_idx]
        pw   := max(i32(math.ceil(pass.rect_px.width_px)), 1)
        ph   := max(i32(math.ceil(pass.rect_px.height_px)), 1)
        pool_idx, pool_ok := gl45_acquire_layer_target(rhi, pw, ph)
        if !pool_ok {
            buffer.items[pass.composite_idx] = {}
            continue
        }
        pass_pool[pass_idx] = pool_idx
        target := &rhi.layer_pool[pool_idx]

        pass_prims := buffer.items[pass.first_prim : pass.first_prim + pass.prim_count]
        gl45_render_to_fbo(
            rhi, target.fbo, pass_prims, pw, ph,
            record_timer       = false,
            viewport_origin_px = { pass.rect_px.x_px, pass.rect_px.y_px },
            clear_override     = [4]f32{ 0, 0, 0, 0 },
        )

        for child_idx in pass_idx + 1 ..< len(passes) {
            if passes[child_idx].parent_pass == i16(pass_idx) && pass_pool[child_idx] >= 0 {
                rhi.layer_pool[pass_pool[child_idx]].in_use = false
                pass_pool[child_idx] = -1
            }
        }

        comp := &buffer.items[pass.composite_idx]
        comp.pos_px     = { pass.rect_px.x_px, pass.rect_px.y_px }
        comp.size_px    = { f32(pw), f32(ph) }
        comp.radii_px   = pass.radii_px
        comp.clip_px    = pass.clip_px
        comp.uv_rect    = { 0, 0, f32(pw) / f32(target.width_px), f32(ph) / f32(target.height_px) }
        comp.fill_color = base.rgba8(255, 255, 255, u8(clamp(math.round(pass.opacity * 255.0), 0.0, 255.0)))
        comp.kind       = .Image
        comp.flags      = { .Premultiplied }
        comp.tex_slot   = GL45_LAYER_SLOT_BASE + u16(pool_idx)
    }

    gl45_render_to_fbo(rhi, 0, base.prim_root_slice(buffer), width_px, height_px)
}

submit_offscreen :: proc(rhi: ^State, prims: []base.Primitive_Instance, width_px, height_px: i32) {
    if rhi.device_lost do return
    gl45_ensure_offscreen(rhi, width_px, height_px)
    if rhi.offscreen_fbo == 0 do return
    gl45_render_to_fbo(rhi, rhi.offscreen_fbo, prims, width_px, height_px)
}

submit_to_texture :: proc(
    rhi:        ^State,
    handle:     Texture_Handle,
    prims:      []base.Primitive_Instance,
    clear_rgba: [4]f32,
) {
    if rhi.device_lost do return
    slot_idx, valid := texture_slot(rhi, handle)
    if !valid do return
    entry := &rhi.textures[slot_idx]
    assert(entry.fbo != 0, "submit_to_texture requires Texture_Desc.render_target = true")
    gl45_render_to_fbo(rhi, entry.fbo, prims, i32(entry.width_px), i32(entry.height_px), record_timer = false, clear_override = clear_rgba)
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
    rhi.content_revision += 1
}

@(private, require_results)
readback_offscreen_rgba8 :: proc(
    rhi:       ^State,
    prims:     []base.Primitive_Instance,
    width_px:  i32,
    height_px: i32,
    out_rgba8: []u8,
) -> bool {
    total_bytes := int(width_px) * int(height_px) * 4
    assert(len(out_rgba8) >= total_bytes)
    submit_offscreen(rhi, prims, width_px, height_px)
    if rhi.offscreen_fbo == 0 do return false
    gl.BindFramebuffer(gl.FRAMEBUFFER, rhi.offscreen_fbo)
    gl.PixelStorei(gl.PACK_ALIGNMENT, 1)
    // Offscreen FBO renders with y_flip = -1, so row 0 is already the top row of the PNG.
    gl.ReadPixels(0, 0, width_px, height_px, gl.RGBA, gl.UNSIGNED_BYTE, raw_data(out_rgba8))
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
    return true
}

wait_for_frame :: proc(rhi: ^State) {
    _ = rhi
}

@(require_results)
present :: proc(rhi: ^State, sync_interval: u32) -> Present_Result {
    assert(rhi != nil)
    if rhi.device_lost do return .Device_Lost
    return gl_ctx_present(&rhi.ctx, sync_interval)
}

// =================================================================================================
// Textures
// =================================================================================================

@(require_results)
texture_create :: proc(rhi: ^State, desc: Texture_Desc) -> (handle: Texture_Handle, ok: bool) {
    assert(rhi != nil)
    if desc.width_px == 0 || desc.height_px == 0 do return TEXTURE_NIL, false

    free_slot := u16(0)
    for slot_idx in 1 ..< TEXTURE_CAPACITY {
        if !rhi.textures[slot_idx].in_use {
            free_slot = u16(slot_idx)
            break
        }
    }
    if free_slot == 0 do return TEXTURE_NIL, false

    tex: u32
    fbo: u32
    if desc.render_target {
        tex, fbo = gl45_make_rgba8_target(i32(desc.width_px), i32(desc.height_px))
    } else {
        gl.GenTextures(1, &tex)
        gl.BindTexture(gl.TEXTURE_2D, tex)
        gl.TexStorage2D(gl.TEXTURE_2D, 1, gl.RGBA8, i32(desc.width_px), i32(desc.height_px))
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
    }

    if len(desc.initial_rgba8) > 0 {
        expected_bytes := int(desc.width_px) * int(desc.height_px) * 4
        assert(len(desc.initial_rgba8) >= expected_bytes)
        gl.BindTexture(gl.TEXTURE_2D, tex)
        gl.PixelStorei(gl.UNPACK_ALIGNMENT, 1)
        gl.TexSubImage2D(gl.TEXTURE_2D, 0, 0, 0, i32(desc.width_px), i32(desc.height_px), gl.RGBA, gl.UNSIGNED_BYTE, raw_data(desc.initial_rgba8))
    }

    entry := &rhi.textures[free_slot]
    next_gen := entry.generation + 1
    if next_gen == 0 do next_gen = 1
    entry^ = GL45_Texture_Slot{
        texture       = tex,
        fbo           = fbo,
        width_px      = desc.width_px,
        height_px     = desc.height_px,
        generation    = next_gen,
        filter        = desc.filter,
        render_target = desc.render_target,
        in_use        = true,
    }
    rhi.content_revision += 1
    return texture_handle_make(free_slot, next_gen), true
}

texture_update :: proc(rhi: ^State, handle: Texture_Handle, rgba8_pixels: []u8) {
    slot_idx, valid := texture_slot(rhi, handle)
    if !valid do return
    entry := &rhi.textures[slot_idx]
    assert(len(rgba8_pixels) >= int(entry.width_px) * int(entry.height_px) * 4)
    gl.BindTexture(gl.TEXTURE_2D, entry.texture)
    gl.PixelStorei(gl.UNPACK_ALIGNMENT, 1)
    gl.TexSubImage2D(gl.TEXTURE_2D, 0, 0, 0, i32(entry.width_px), i32(entry.height_px), gl.RGBA, gl.UNSIGNED_BYTE, raw_data(rgba8_pixels))
    rhi.content_revision += 1
}

texture_destroy :: proc(rhi: ^State, handle: Texture_Handle) {
    slot_idx, valid := texture_slot(rhi, handle)
    if !valid do return
    entry := &rhi.textures[slot_idx]
    if entry.fbo != 0     do gl.DeleteFramebuffers(1, &entry.fbo)
    if entry.texture != 0 do gl.DeleteTextures(1, &entry.texture)
    saved_gen := entry.generation
    entry^ = GL45_Texture_Slot{ generation = saved_gen }
    rhi.content_revision += 1
}

@(require_results)
texture_slot :: proc(rhi: ^State, handle: Texture_Handle) -> (slot: u16, valid: bool) {
    if rhi == nil || handle == TEXTURE_NIL do return 0, false
    slot_idx, gen := texture_handle_parts(handle)
    if int(slot_idx) <= 0 || int(slot_idx) >= TEXTURE_CAPACITY do return 0, false
    entry := &rhi.textures[slot_idx]
    if !entry.in_use || entry.generation != gen do return 0, false
    return slot_idx, true
}

@(require_results)
texture_info :: proc(rhi: ^State, handle: Texture_Handle) -> (width_px, height_px: u32, filter: Texture_Filter, valid: bool) {
    slot_idx, ok := texture_slot(rhi, handle)
    if !ok do return 0, 0, .Linear, false
    entry := &rhi.textures[slot_idx]
    return entry.width_px, entry.height_px, entry.filter, true
}

@(require_results)
texture_prim_flags :: proc(rhi: ^State, handle: Texture_Handle) -> (flags: base.Primitive_Flags) {
    slot_idx, ok := texture_slot(rhi, handle)
    if !ok do return {}
    if rhi.textures[slot_idx].filter == .Nearest do flags += { .Nearest }
    if rhi.textures[slot_idx].render_target      do flags += { .Premultiplied }
    return flags
}

@(require_results)
texture_live_count :: proc(rhi: ^State) -> u32 {
    if rhi == nil do return 0
    count := u32(0)
    for slot_idx in 1 ..< TEXTURE_CAPACITY {
        if rhi.textures[slot_idx].in_use do count += 1
    }
    return count
}

} else {
    _ :: fmt; _ :: math; _ :: strings; _ :: gl; _ :: base; _ :: platform
}
