#+build js
package gfx

import "core:fmt"
import "core:math"
import gl "vendor:wasm/WebGL"
import "../base"
import "../platform"

// =================================================================================================
// WebGL 2.0 (GLSL ES 3.00) Backend
// =================================================================================================

when GFX_BACKEND == "webgl2" {

@(private = "file")
WEBGL2_SHADER_SOURCE :: #load("prim_webgl2.glsl", string)

@(private = "file") WEBGL2_PRIMS_PER_ROW     :: u32(512) // 512 * 8 texels = 4096 texels wide (guaranteed by WebGL2)
@(private = "file") WEBGL2_PRIM_TEX_W        :: i32(WEBGL2_PRIMS_PER_ROW * 8)
@(private = "file") WEBGL2_SCENE_TEX_BUCKET  :: i32(256)
@(private = "file") WEBGL2_LAYER_POOL_CAP    :: 8
@(private = "file") WEBGL2_LAYER_TEX_BUCKET  :: i32(256)
@(private = "file") WEBGL2_LAYER_SLOT_BASE   :: u16(TEXTURE_CAPACITY)
#assert(int(WEBGL2_LAYER_SLOT_BASE) + WEBGL2_LAYER_POOL_CAP < int(TEXTURE_SLOT_SCENE))

@(private = "file")
WebGL2_Program :: struct {
    handle:             gl.Program,
    u_viewport_size_px: i32,
    u_text_gamma:       i32,
    u_instance_offset:  i32,
    u_scene_size_px:    i32,
    u_viewport_origin:  i32,
    u_y_flip:           i32,
}

@(private = "file")
WebGL2_Layer_Target :: struct {
    texture:   gl.Texture,
    fbo:       gl.Framebuffer,
    width_px:  i32,
    height_px: i32,
    in_use:    bool,
}

@(private = "file")
WebGL2_Texture_Slot :: struct {
    texture:       gl.Texture,
    fbo:           gl.Framebuffer,
    width_px:      u32,
    height_px:     u32,
    generation:    u16,
    filter:        Texture_Filter,
    render_target: bool,
    in_use:        bool,
}

@(private)
_State :: struct {
    native_window:       platform.Native_Window,
    empty_vao:           gl.VertexArrayObject,
    prog_main:           WebGL2_Program,
    prog_glass:          WebGL2_Program,
    prog_kawase_down:    WebGL2_Program,
    prog_kawase_up:      WebGL2_Program,

    prim_tex:            gl.Texture,
    prim_tex_rows:       i32,
    primitives_room:     u32,

    nearest_sampler:     gl.Sampler,
    linear_sampler:      gl.Sampler,

    glyph_atlas_tex:     gl.Texture,
    glyph_atlas_size_px: u16,

    viewport_w_px:       i32,
    viewport_h_px:       i32,

    offscreen_tex:       gl.Texture,
    offscreen_fbo:       gl.Framebuffer,
    offscreen_w_px:      i32,
    offscreen_h_px:      i32,

    scene_tex:           gl.Texture,
    scene_fbo:           gl.Framebuffer,
    scene_w_px:          i32,
    scene_h_px:          i32,
    blur_tex:            [2]gl.Texture,
    blur_fbo:            [2]gl.Framebuffer,
    blur_w_px:           i32,
    blur_h_px:           i32,

    textures:            [TEXTURE_CAPACITY]WebGL2_Texture_Slot,
    layer_pool:          [WEBGL2_LAYER_POOL_CAP]WebGL2_Layer_Target,
}

// =================================================================================================
// Shader & Target Helpers
// =================================================================================================

@(private = "file", require_results)
webgl2_make_program :: proc(vs_define, fs_define: string) -> (out: WebGL2_Program, ok: bool) {
    vs_hdr := fmt.tprintf("#version 300 es\n#define %s 1\n", vs_define)
    fs_hdr := fmt.tprintf("#version 300 es\n#define %s 1\n", fs_define)
    vs_src := [2]string{ vs_hdr, WEBGL2_SHADER_SOURCE }
    fs_src := [2]string{ fs_hdr, WEBGL2_SHADER_SOURCE }
    prog, prog_ok := gl.CreateProgramFromStrings(vs_src[:], fs_src[:])
    if !prog_ok do return {}, false

    gl.UseProgram(prog)
    if loc := gl.GetUniformLocation(prog, "u_prim_tex");          loc >= 0 do gl.Uniform1i(loc, 0)
    if loc := gl.GetUniformLocation(prog, "u_glyph_atlas");       loc >= 0 do gl.Uniform1i(loc, 1)
    if loc := gl.GetUniformLocation(prog, "u_image_tex");         loc >= 0 do gl.Uniform1i(loc, 2)
    if loc := gl.GetUniformLocation(prog, "u_blur_tex");          loc >= 0 do gl.Uniform1i(loc, 3)
    if loc := gl.GetUniformLocation(prog, "u_image_tex_nearest"); loc >= 0 do gl.Uniform1i(loc, 4)

    out = WebGL2_Program{
        handle             = prog,
        u_viewport_size_px = gl.GetUniformLocation(prog, "u_viewport_size_px"),
        u_text_gamma       = gl.GetUniformLocation(prog, "u_text_gamma"),
        u_instance_offset  = gl.GetUniformLocation(prog, "u_instance_offset"),
        u_scene_size_px    = gl.GetUniformLocation(prog, "u_scene_size_px"),
        u_viewport_origin  = gl.GetUniformLocation(prog, "u_viewport_origin_px"),
        u_y_flip           = gl.GetUniformLocation(prog, "u_y_flip"),
    }
    return out, true
}

@(private = "file")
webgl2_set_uniforms :: proc(
    prog:               WebGL2_Program,
    viewport_size_px:   [2]f32,
    text_gamma:         f32,
    instance_offset:    u32,
    scene_size_px:      [2]f32,
    viewport_origin_px: [2]f32,
    y_flip:             f32,
) {
    if prog.u_viewport_size_px >= 0 do gl.Uniform2f(prog.u_viewport_size_px, viewport_size_px.x, viewport_size_px.y)
    if prog.u_text_gamma       >= 0 do gl.Uniform1f(prog.u_text_gamma, text_gamma)
    if prog.u_instance_offset  >= 0 do gl.Uniform1ui(prog.u_instance_offset, instance_offset)
    if prog.u_scene_size_px    >= 0 do gl.Uniform2f(prog.u_scene_size_px, scene_size_px.x, scene_size_px.y)
    if prog.u_viewport_origin  >= 0 do gl.Uniform2f(prog.u_viewport_origin, viewport_origin_px.x, viewport_origin_px.y)
    if prog.u_y_flip           >= 0 do gl.Uniform1f(prog.u_y_flip, y_flip)
}

@(private = "file")
webgl2_make_rgba8_target :: proc(width_px, height_px: i32) -> (tex: gl.Texture, fbo: gl.Framebuffer) {
    tex = gl.CreateTexture()
    gl.BindTexture(gl.TEXTURE_2D, tex)
    gl.TexStorage2D(gl.TEXTURE_2D, 1, gl.RGBA8, width_px, height_px)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, i32(gl.LINEAR))
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, i32(gl.LINEAR))
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, i32(gl.CLAMP_TO_EDGE))
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, i32(gl.CLAMP_TO_EDGE))

    fbo = gl.CreateFramebuffer()
    gl.BindFramebuffer(gl.FRAMEBUFFER, fbo)
    gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, tex, 0)
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
    return tex, fbo
}

@(private = "file")
webgl2_release_scene_copy :: proc(rhi: ^State) {
    for i in 0 ..< 2 {
        if rhi.blur_fbo[i] != 0 do gl.DeleteFramebuffer(rhi.blur_fbo[i])
        if rhi.blur_tex[i] != 0 do gl.DeleteTexture(rhi.blur_tex[i])
        rhi.blur_fbo[i], rhi.blur_tex[i] = 0, 0
    }
    rhi.blur_w_px, rhi.blur_h_px = 0, 0
    if rhi.scene_fbo != 0 do gl.DeleteFramebuffer(rhi.scene_fbo)
    if rhi.scene_tex != 0 do gl.DeleteTexture(rhi.scene_tex)
    rhi.scene_fbo, rhi.scene_tex = 0, 0
    rhi.scene_w_px, rhi.scene_h_px = 0, 0
}

@(private = "file")
webgl2_release_layer_pool :: proc(rhi: ^State) {
    for &slot in rhi.layer_pool {
        if slot.fbo != 0     do gl.DeleteFramebuffer(slot.fbo)
        if slot.texture != 0 do gl.DeleteTexture(slot.texture)
        slot = {}
    }
}

@(private = "file", require_results)
webgl2_acquire_layer_target :: proc(rhi: ^State, min_w_px, min_h_px: i32) -> (pool_idx: int, ok: bool) {
    want_w := max(((min_w_px + WEBGL2_LAYER_TEX_BUCKET - 1) / WEBGL2_LAYER_TEX_BUCKET) * WEBGL2_LAYER_TEX_BUCKET, WEBGL2_LAYER_TEX_BUCKET)
    want_h := max(((min_h_px + WEBGL2_LAYER_TEX_BUCKET - 1) / WEBGL2_LAYER_TEX_BUCKET) * WEBGL2_LAYER_TEX_BUCKET, WEBGL2_LAYER_TEX_BUCKET)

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
    if slot.fbo != 0     do gl.DeleteFramebuffer(slot.fbo)
    if slot.texture != 0 do gl.DeleteTexture(slot.texture)
    slot^ = {}

    slot.texture, slot.fbo = webgl2_make_rgba8_target(want_w, want_h)
    slot.width_px  = want_w
    slot.height_px = want_h
    slot.in_use    = true
    return best_idx, true
}

@(private = "file")
webgl2_ensure_offscreen :: proc(rhi: ^State, width_px, height_px: i32) {
    assert(width_px > 0 && height_px > 0)
    if rhi.offscreen_tex != 0 && rhi.offscreen_w_px == width_px && rhi.offscreen_h_px == height_px do return
    if rhi.offscreen_fbo != 0 do gl.DeleteFramebuffer(rhi.offscreen_fbo)
    if rhi.offscreen_tex != 0 do gl.DeleteTexture(rhi.offscreen_tex)
    rhi.offscreen_tex, rhi.offscreen_fbo = webgl2_make_rgba8_target(width_px, height_px)
    rhi.offscreen_w_px = width_px
    rhi.offscreen_h_px = height_px
}

@(private = "file")
webgl2_prims_set_room :: proc(rhi: ^State, room: u32) -> bool {
    assert(room > 0 && room <= rhi.primitives_capacity)
    rows := i32((room + WEBGL2_PRIMS_PER_ROW - 1) / WEBGL2_PRIMS_PER_ROW)
    if rhi.prim_tex != 0 do gl.DeleteTexture(rhi.prim_tex)
    rhi.prim_tex = gl.CreateTexture()
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, rhi.prim_tex)
    gl.TexStorage2D(gl.TEXTURE_2D, 1, gl.RGBA32F, WEBGL2_PRIM_TEX_W, rows)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, i32(gl.NEAREST))
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, i32(gl.NEAREST))
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, i32(gl.CLAMP_TO_EDGE))
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, i32(gl.CLAMP_TO_EDGE))
    rhi.prim_tex_rows   = rows
    rhi.primitives_room = u32(rows) * WEBGL2_PRIMS_PER_ROW
    return true
}

@(private = "file")
webgl2_upload_prims :: proc(rhi: ^State, prims: []base.Primitive_Instance) {
    if len(prims) == 0 do return
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, rhi.prim_tex)
    gl.PixelStorei(gl.UNPACK_ALIGNMENT, 4)
    gl.PixelStorei(gl.UNPACK_ROW_LENGTH, 0)

    count     := u32(len(prims))
    full_rows := count / WEBGL2_PRIMS_PER_ROW
    rem_prims := count % WEBGL2_PRIMS_PER_ROW

    if full_rows > 0 {
        full_bytes := int(full_rows * WEBGL2_PRIMS_PER_ROW) * size_of(base.Primitive_Instance)
        gl.TexSubImage2D(gl.TEXTURE_2D, 0, 0, 0, WEBGL2_PRIM_TEX_W, i32(full_rows), gl.RGBA, gl.FLOAT, full_bytes, raw_data(prims))
    }
    if rem_prims > 0 {
        offset_idx := int(full_rows * WEBGL2_PRIMS_PER_ROW)
        rem_bytes  := int(rem_prims) * size_of(base.Primitive_Instance)
        gl.TexSubImage2D(gl.TEXTURE_2D, 0, 0, i32(full_rows), i32(rem_prims * 8), 1, gl.RGBA, gl.FLOAT, rem_bytes, &prims[offset_idx])
    }
}

@(private = "file")
webgl2_kawase_blur_scene :: proc(
    rhi:            ^State,
    caller_fbo:     gl.Framebuffer,
    x0, y0, x1, y1: i32,
    width_px:       i32,
    height_px:      i32,
    blur_radius_px: f32,
) {
    want_w := max(rhi.scene_w_px / 2, 1)
    want_h := max(rhi.scene_h_px / 2, 1)
    if rhi.blur_tex[0] == 0 || rhi.blur_w_px != want_w || rhi.blur_h_px != want_h {
        for i in 0 ..< 2 {
            if rhi.blur_fbo[i] != 0 do gl.DeleteFramebuffer(rhi.blur_fbo[i])
            if rhi.blur_tex[i] != 0 do gl.DeleteTexture(rhi.blur_tex[i])
            rhi.blur_tex[i], rhi.blur_fbo[i] = webgl2_make_rgba8_target(want_w, want_h)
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

    // Pass 1: scene_tex -> blur_fbo[0]
    gl.Scissor(sx0_d, sy0_d, max(sx1_d - sx0_d, 0), max(sy1_d - sy0_d, 0))
    gl.BindFramebuffer(gl.FRAMEBUFFER, rhi.blur_fbo[0])
    gl.UseProgram(rhi.prog_kawase_down.handle)
    webgl2_set_uniforms(rhi.prog_kawase_down, { f32(rhi.scene_w_px), f32(rhi.scene_h_px) }, kawase_offset, 0, uv_max_scene, {}, 1.0)
    gl.ActiveTexture(gl.TEXTURE2)
    gl.BindTexture(gl.TEXTURE_2D, rhi.scene_tex)
    gl.DrawArrays(gl.TRIANGLES, 0, 3)

    // Pass 2: blur_tex[0] -> blur_fbo[1]
    gl.Scissor(sx0_u, sy0_u, max(sx1_u - sx0_u, 0), max(sy1_u - sy0_u, 0))
    gl.BindFramebuffer(gl.FRAMEBUFFER, rhi.blur_fbo[1])
    gl.UseProgram(rhi.prog_kawase_up.handle)
    webgl2_set_uniforms(rhi.prog_kawase_up, { f32(want_w), f32(want_h) }, kawase_offset, 0, uv_max_scene, {}, 1.0)
    gl.ActiveTexture(gl.TEXTURE2)
    gl.BindTexture(gl.TEXTURE_2D, rhi.blur_tex[0])
    gl.DrawArrays(gl.TRIANGLES, 0, 3)

    // Restore caller FBO & bind blur_tex[1] to unit 3.
    gl.BindFramebuffer(gl.FRAMEBUFFER, caller_fbo)
    gl.Viewport(0, 0, width_px, height_px)
    gl.Scissor(0, 0, width_px, height_px)
    gl.Enable(gl.BLEND)
    gl.ActiveTexture(gl.TEXTURE3)
    gl.BindTexture(gl.TEXTURE_2D, rhi.blur_tex[1])
}

@(private = "file")
webgl2_copy_scene :: proc(
    rhi:            ^State,
    caller_fbo:     gl.Framebuffer,
    region_px:      [4]f32,
    width_px:       i32,
    height_px:      i32,
    blur_radius_px: f32,
) {
    want_w_px := ((width_px  + WEBGL2_SCENE_TEX_BUCKET - 1) / WEBGL2_SCENE_TEX_BUCKET) * WEBGL2_SCENE_TEX_BUCKET
    want_h_px := ((height_px + WEBGL2_SCENE_TEX_BUCKET - 1) / WEBGL2_SCENE_TEX_BUCKET) * WEBGL2_SCENE_TEX_BUCKET
    if rhi.scene_tex == 0 || rhi.scene_w_px < width_px || rhi.scene_h_px < height_px {
        webgl2_release_scene_copy(rhi)
        rhi.scene_tex, rhi.scene_fbo = webgl2_make_rgba8_target(want_w_px, want_h_px)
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
        gl.BlitFramebuffer(x0, height_px - y1, x1, height_px - y0, x0, y1, x1, y0, u32(gl.COLOR_BUFFER_BIT), gl.NEAREST)
    } else {
        gl.BlitFramebuffer(x0, y0, x1, y1, x0, y0, x1, y1, u32(gl.COLOR_BUFFER_BIT), gl.NEAREST)
    }
    gl.BindFramebuffer(gl.FRAMEBUFFER, caller_fbo)
    gl.Enable(gl.SCISSOR_TEST)

    if blur_radius_px > 0.25 {
        webgl2_kawase_blur_scene(rhi, caller_fbo, x0, y0, x1, y1, width_px, height_px, blur_radius_px)
    }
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

    canvas_id := native_window.canvas_id if len(native_window.canvas_id) > 0 else platform.JS_CANVAS_ID_DEFAULT
    attrs := gl.ContextAttributes{ .disableDepth, .disableAntialias }
    if !gl.CreateCurrentContextById(canvas_id, attrs) {
        if !gl.SetCurrentContextById(canvas_id) {
            fmt.eprintfln("WebGL2: failed to acquire context for #%s", canvas_id)
            return false
        }
    }
    if !gl.IsWebGL2Supported() {
        fmt.eprintln("WebGL2: browser context is not WebGL 2.0")
        return false
    }

    rhi.prog_main,        ok = webgl2_make_program("PASS_VS", "PASS_FS_MAIN");              if !ok do return false
    rhi.prog_glass,       ok = webgl2_make_program("PASS_VS", "PASS_FS_GLASS");             if !ok do return false
    rhi.prog_kawase_down, ok = webgl2_make_program("PASS_VS_FULLSCREEN", "PASS_FS_KAWASE_DOWN"); if !ok do return false
    rhi.prog_kawase_up,   ok = webgl2_make_program("PASS_VS_FULLSCREEN", "PASS_FS_KAWASE_UP");   if !ok do return false

    rhi.empty_vao = gl.CreateVertexArray()
    gl.BindVertexArray(rhi.empty_vao)

    if !webgl2_prims_set_room(rhi, prims_room(0, primitives_capacity)) do return false

    rhi.nearest_sampler = gl.CreateSampler()
    gl.SamplerParameteri(rhi.nearest_sampler, gl.TEXTURE_MIN_FILTER, i32(gl.NEAREST))
    gl.SamplerParameteri(rhi.nearest_sampler, gl.TEXTURE_MAG_FILTER, i32(gl.NEAREST))
    gl.SamplerParameteri(rhi.nearest_sampler, gl.TEXTURE_WRAP_S, i32(gl.CLAMP_TO_EDGE))
    gl.SamplerParameteri(rhi.nearest_sampler, gl.TEXTURE_WRAP_T, i32(gl.CLAMP_TO_EDGE))

    rhi.linear_sampler = gl.CreateSampler()
    gl.SamplerParameteri(rhi.linear_sampler, gl.TEXTURE_MIN_FILTER, i32(gl.LINEAR))
    gl.SamplerParameteri(rhi.linear_sampler, gl.TEXTURE_MAG_FILTER, i32(gl.LINEAR))
    gl.SamplerParameteri(rhi.linear_sampler, gl.TEXTURE_WRAP_S, i32(gl.CLAMP_TO_EDGE))
    gl.SamplerParameteri(rhi.linear_sampler, gl.TEXTURE_WRAP_T, i32(gl.CLAMP_TO_EDGE))

    gl.BindSampler(gl.Enum(0), rhi.nearest_sampler)
    gl.BindSampler(gl.Enum(1), rhi.nearest_sampler)
    gl.BindSampler(gl.Enum(2), rhi.linear_sampler)
    gl.BindSampler(gl.Enum(3), rhi.linear_sampler)
    gl.BindSampler(gl.Enum(4), rhi.nearest_sampler)

    if glyph_atlas_reserve(rhi, base.GLYPH_ATLAS_SIZE_START_PX) == 0 do return false

    gl.Disable(gl.DEPTH_TEST)
    gl.Disable(gl.CULL_FACE)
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
    for &slot in rhi.textures {
        if slot.fbo != 0     do gl.DeleteFramebuffer(slot.fbo)
        if slot.texture != 0 do gl.DeleteTexture(slot.texture)
    }
    webgl2_release_layer_pool(rhi)
    webgl2_release_scene_copy(rhi)
    if rhi.offscreen_fbo != 0           do gl.DeleteFramebuffer(rhi.offscreen_fbo)
    if rhi.offscreen_tex != 0           do gl.DeleteTexture(rhi.offscreen_tex)
    if rhi.glyph_atlas_tex != 0         do gl.DeleteTexture(rhi.glyph_atlas_tex)
    if rhi.prim_tex != 0                do gl.DeleteTexture(rhi.prim_tex)
    if rhi.nearest_sampler != 0         do gl.DeleteSampler(rhi.nearest_sampler)
    if rhi.linear_sampler != 0          do gl.DeleteSampler(rhi.linear_sampler)
    if rhi.empty_vao != 0               do gl.DeleteVertexArray(rhi.empty_vao)
    if rhi.prog_kawase_up.handle != 0   do gl.DeleteProgram(rhi.prog_kawase_up.handle)
    if rhi.prog_kawase_down.handle != 0 do gl.DeleteProgram(rhi.prog_kawase_down.handle)
    if rhi.prog_glass.handle != 0       do gl.DeleteProgram(rhi.prog_glass.handle)
    if rhi.prog_main.handle != 0        do gl.DeleteProgram(rhi.prog_main.handle)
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
    if rhi.device_lost do return
    webgl2_release_layer_pool(rhi)
    webgl2_release_scene_copy(rhi)
}

@(require_results)
info :: proc(rhi: ^State) -> (info: Info) {
    assert(rhi != nil)
    info.backend     = "WebGL 2.0"
    info.adapter     = "Browser GPU"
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
    return info
}

@(require_results)
gpu_wait_last_ms :: proc(rhi: ^State) -> (ms: f32, ok: bool) {
    return rhi.gpu_last_ms, false
}

@(require_results)
glyph_atlas_reserve :: proc(rhi: ^State, size_px: u16) -> (actual_px: u16) {
    assert(rhi != nil && size_px > 0 && size_px <= base.GLYPH_ATLAS_SIZE_MAX_PX)
    if size_px <= rhi.glyph_atlas_size_px do return rhi.glyph_atlas_size_px

    new_tex := gl.CreateTexture()
    gl.ActiveTexture(gl.TEXTURE1)
    gl.BindTexture(gl.TEXTURE_2D, new_tex)
    gl.TexStorage2D(gl.TEXTURE_2D, 1, gl.R8, i32(size_px), i32(size_px))
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, i32(gl.NEAREST))
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, i32(gl.NEAREST))
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, i32(gl.CLAMP_TO_EDGE))
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, i32(gl.CLAMP_TO_EDGE))

    if rhi.glyph_atlas_tex != 0 {
        old_sz := i32(rhi.glyph_atlas_size_px)
        tmp_fbo := gl.CreateFramebuffer()
        gl.BindFramebuffer(gl.FRAMEBUFFER, tmp_fbo)
        gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, rhi.glyph_atlas_tex, 0)
        gl.CopyTexSubImage2D(gl.TEXTURE_2D, 0, 0, 0, 0, 0, old_sz, old_sz)
        gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
        gl.DeleteFramebuffer(tmp_fbo)
        gl.DeleteTexture(rhi.glyph_atlas_tex)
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
    gl.ActiveTexture(gl.TEXTURE1)
    gl.BindTexture(gl.TEXTURE_2D, rhi.glyph_atlas_tex)
    gl.PixelStorei(gl.UNPACK_ALIGNMENT, 1)
    gl.PixelStorei(gl.UNPACK_ROW_LENGTH, i32(row_pitch_bytes))
    byte_size := int(row_pitch_bytes) * int(height_px)
    gl.TexSubImage2D(gl.TEXTURE_2D, 0, i32(x_px), i32(y_px), i32(width_px), i32(height_px), gl.RED, gl.UNSIGNED_BYTE, byte_size, pixels)
    gl.PixelStorei(gl.UNPACK_ROW_LENGTH, 0)
    rhi.content_revision += 1
}

@(private = "file")
webgl2_render_to_fbo :: proc(
    rhi:                ^State,
    fbo:                gl.Framebuffer,
    prims_wanted:       []base.Primitive_Instance,
    width_px:           i32,
    height_px:          i32,
    record_stats:       bool         = true,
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
    gl.Clear(u32(gl.COLOR_BUFFER_BIT))

    if record_stats {
        rhi.frame_draw_count     = 0
        rhi.frame_instance_count = 0
        rhi.frame_scene_copies   = 0
    }

    prims := prims_wanted
    if u32(len(prims)) > rhi.primitives_room {
        if !webgl2_prims_set_room(rhi, prims_room(u32(len(prims)), rhi.primitives_capacity)) do prims = prims[:rhi.primitives_room]
    }

    if len(prims) > 0 {
        y_flip := f32(1.0) if fbo == 0 else f32(-1.0)
        webgl2_upload_prims(rhi, prims)

        gl.BindVertexArray(rhi.empty_vao)
        gl.Enable(gl.BLEND)
        gl.BlendFuncSeparate(gl.ONE, gl.ONE_MINUS_SRC_ALPHA, gl.ONE, gl.ONE_MINUS_SRC_ALPHA)

        gl.ActiveTexture(gl.TEXTURE0)
        gl.BindTexture(gl.TEXTURE_2D, rhi.prim_tex)
        gl.ActiveTexture(gl.TEXTURE1)
        gl.BindTexture(gl.TEXTURE_2D, rhi.glyph_atlas_tex)
        gl.BindSampler(gl.Enum(0), rhi.nearest_sampler)
        gl.BindSampler(gl.Enum(1), rhi.nearest_sampler)
        gl.BindSampler(gl.Enum(2), rhi.linear_sampler)
        gl.BindSampler(gl.Enum(3), rhi.linear_sampler)
        gl.BindSampler(gl.Enum(4), rhi.nearest_sampler)

        active_prog := rhi.prog_main
        gl.UseProgram(active_prog.handle)

        flush_batch :: proc(
            rhi:                ^State,
            prog:               WebGL2_Program,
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
            webgl2_set_uniforms(
                prog,
                { f32(width_px), f32(height_px) },
                rhi.text_gamma,
                batch_start,
                { scene_w, scene_h },
                viewport_origin_px,
                y_flip,
            )
            gl.DrawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, int(batch_count))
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
                        flush_batch(rhi, active_prog, width_px, height_px, viewport_origin_px, y_flip, batch_start, prim_idx - batch_start)
                        draw_calls += 1
                        batch_start = prim_idx
                    }
                    active_prog = rhi.prog_main
                    gl.UseProgram(active_prog.handle)
                    bound_glass = false
                }
                continue
            }

            want_slot  := prim.tex_slot
            want_glass := (.Glass in prim.flags) && want_slot != 0

            copy_px:     [4]f32
            copy_needed: bool
            if want_slot == TEXTURE_SLOT_SCENE {
                assert(record_stats, "glass over the scene works in the window pass, not in submit_to_texture")
                copy_px, copy_needed = scene_copy_before_glass(&scene_plan, prims, prim_idx, { f32(width_px), f32(height_px) })
            }

            slot_changed  := want_slot != 0 && want_slot != bound_slot
            glass_changed := want_glass != bound_glass
            if !slot_changed && !glass_changed && !copy_needed do continue

            if (bound_slot != 0 || bound_glass || copy_needed || glass_changed) && prim_idx > batch_start {
                flush_batch(rhi, active_prog, width_px, height_px, viewport_origin_px, y_flip, batch_start, prim_idx - batch_start)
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
                webgl2_copy_scene(rhi, fbo, copy_px, width_px, height_px, blur_px)
                active_prog = rhi.prog_glass if want_glass else rhi.prog_main
                gl.UseProgram(active_prog.handle)
                bound_glass = want_glass
            } else if glass_changed {
                active_prog = rhi.prog_glass if want_glass else rhi.prog_main
                gl.UseProgram(active_prog.handle)
                bound_glass = want_glass
            }

            if slot_changed || copy_needed {
                bound_slot = want_slot
                tex_id := gl.Texture(0)
                if want_slot == TEXTURE_SLOT_SCENE {
                    tex_id = rhi.scene_tex
                } else if want_slot >= WEBGL2_LAYER_SLOT_BASE && int(want_slot - WEBGL2_LAYER_SLOT_BASE) < WEBGL2_LAYER_POOL_CAP {
                    tex_id = rhi.layer_pool[want_slot - WEBGL2_LAYER_SLOT_BASE].texture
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
            flush_batch(rhi, active_prog, width_px, height_px, viewport_origin_px, y_flip, batch_start, prim_count - batch_start)
            draw_calls += 1
        }
        if record_stats {
            rhi.frame_draw_count     = draw_calls
            rhi.frame_instance_count = prim_count
            rhi.frame_scene_copies   = scene_plan.copy_count
        }
    }
}

submit_frame :: proc(rhi: ^State, prims: []base.Primitive_Instance, width_px, height_px: i32) {
    if rhi.device_lost do return
    webgl2_render_to_fbo(rhi, 0, prims, width_px, height_px)
}

submit_buffer :: proc(rhi: ^State, buffer: ^base.Prim_Buffer, width_px, height_px: i32) {
    assert(rhi != nil && buffer != nil)
    if rhi.device_lost do return
    if buffer.layer_pass_count == 0 {
        webgl2_render_to_fbo(rhi, 0, base.prim_slice(buffer), width_px, height_px)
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
        pool_idx, pool_ok := webgl2_acquire_layer_target(rhi, pw, ph)
        if !pool_ok {
            buffer.items[pass.composite_idx] = {}
            continue
        }
        pass_pool[pass_idx] = pool_idx
        target := &rhi.layer_pool[pool_idx]

        pass_prims := buffer.items[pass.first_prim : pass.first_prim + pass.prim_count]
        webgl2_render_to_fbo(
            rhi, target.fbo, pass_prims, pw, ph,
            record_stats       = false,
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
        comp.tex_slot   = WEBGL2_LAYER_SLOT_BASE + u16(pool_idx)
    }

    webgl2_render_to_fbo(rhi, 0, base.prim_root_slice(buffer), width_px, height_px)
}

submit_offscreen :: proc(rhi: ^State, prims: []base.Primitive_Instance, width_px, height_px: i32) {
    if rhi.device_lost do return
    webgl2_ensure_offscreen(rhi, width_px, height_px)
    if rhi.offscreen_fbo == 0 do return
    webgl2_render_to_fbo(rhi, rhi.offscreen_fbo, prims, width_px, height_px)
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
    webgl2_render_to_fbo(rhi, entry.fbo, prims, i32(entry.width_px), i32(entry.height_px), record_stats = false, clear_override = clear_rgba)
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
    gl.ReadnPixels(0, 0, width_px, height_px, gl.RGBA, gl.UNSIGNED_BYTE, total_bytes, raw_data(out_rgba8))
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
    return true
}

wait_for_frame :: proc(rhi: ^State) {
    _ = rhi
}

@(require_results)
present :: proc(rhi: ^State, sync_interval: u32) -> Present_Result {
    _ = sync_interval
    if rhi.device_lost do return .Device_Lost
    // Browser compositor presents automatically after requestAnimationFrame returns.
    return .Ok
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

    tex: gl.Texture
    fbo: gl.Framebuffer
    if desc.render_target {
        tex, fbo = webgl2_make_rgba8_target(i32(desc.width_px), i32(desc.height_px))
    } else {
        tex = gl.CreateTexture()
        gl.BindTexture(gl.TEXTURE_2D, tex)
        gl.TexStorage2D(gl.TEXTURE_2D, 1, gl.RGBA8, i32(desc.width_px), i32(desc.height_px))
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, i32(gl.CLAMP_TO_EDGE))
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, i32(gl.CLAMP_TO_EDGE))
    }

    if len(desc.initial_rgba8) > 0 {
        expected_bytes := int(desc.width_px) * int(desc.height_px) * 4
        assert(len(desc.initial_rgba8) >= expected_bytes)
        gl.BindTexture(gl.TEXTURE_2D, tex)
        gl.PixelStorei(gl.UNPACK_ALIGNMENT, 1)
        gl.TexSubImage2D(gl.TEXTURE_2D, 0, 0, 0, i32(desc.width_px), i32(desc.height_px), gl.RGBA, gl.UNSIGNED_BYTE, expected_bytes, raw_data(desc.initial_rgba8))
    }

    entry := &rhi.textures[free_slot]
    next_gen := entry.generation + 1
    if next_gen == 0 do next_gen = 1
    entry^ = WebGL2_Texture_Slot{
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
    expected_bytes := int(entry.width_px) * int(entry.height_px) * 4
    assert(len(rgba8_pixels) >= expected_bytes)
    gl.BindTexture(gl.TEXTURE_2D, entry.texture)
    gl.PixelStorei(gl.UNPACK_ALIGNMENT, 1)
    gl.TexSubImage2D(gl.TEXTURE_2D, 0, 0, 0, i32(entry.width_px), i32(entry.height_px), gl.RGBA, gl.UNSIGNED_BYTE, expected_bytes, raw_data(rgba8_pixels))
    rhi.content_revision += 1
}

texture_destroy :: proc(rhi: ^State, handle: Texture_Handle) {
    slot_idx, valid := texture_slot(rhi, handle)
    if !valid do return
    entry := &rhi.textures[slot_idx]
    if entry.fbo != 0     do gl.DeleteFramebuffer(entry.fbo)
    if entry.texture != 0 do gl.DeleteTexture(entry.texture)
    saved_gen := entry.generation
    entry^ = WebGL2_Texture_Slot{ generation = saved_gen }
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
    _ :: fmt; _ :: math; _ :: gl; _ :: base; _ :: platform
}
