package framework

// =================================================================================================
// Backend-Independent RHI State & Shared Helpers (nbio-style `using impl` for backend resources)
// =================================================================================================

GLYPH_ATLAS_SIZE_PX :: 2048

RHI_State :: struct {
    clear_color:          [4]f32,
    text_gamma:           f32,
    primitives_capacity:  u32,
    frame_draw_count:     u32,
    frame_instance_count: u32,
    gpu_last_ms:          f32,
    using impl:           _RHI_State,
}

rhi_set_clear_color :: proc(rhi: ^RHI_State, rgba: [4]f32) {
    assert(rhi != nil)
    rhi.clear_color = rgba
}

rhi_set_text_gamma :: proc(rhi: ^RHI_State, gamma: f32) {
    assert(rhi != nil)
    rhi.text_gamma = gamma
}

@(require_results)
rhi_frame_stats :: proc(rhi: ^RHI_State) -> (draw_count, instance_count: u32) {
    assert(rhi != nil)
    return rhi.frame_draw_count, rhi.frame_instance_count
}

@(require_results)
rhi_gpu_last_ms :: proc(rhi: ^RHI_State) -> f32 {
    assert(rhi != nil)
    return rhi.gpu_last_ms
}


// Textures

RHI_TEXTURE_CAPACITY :: 256 // Slot 0 reserved as nil sentinel; 1..255 live textures

RHI_Texture_Handle :: distinct u32
RHI_TEXTURE_NIL    :: RHI_Texture_Handle(0)

RHI_Texture_Filter :: enum u8 {
    Linear,
    Nearest,
}

RHI_Texture_Desc :: struct {
    width_px:      u32,
    height_px:     u32,
    filter:        RHI_Texture_Filter, // Default .Linear
    render_target: bool,               // True -> also creates RTV for rhi_submit_to_texture
    initial_rgba8: []u8,               // Optional startup upload (len == width_px * height_px * 4)
}

@(require_results)
rhi_texture_handle_make :: proc(slot, generation: u16) -> RHI_Texture_Handle {
    return RHI_Texture_Handle((u32(generation) << 16) | u32(slot))
}

@(require_results)
rhi_texture_handle_parts :: proc(handle: RHI_Texture_Handle) -> (slot: u16, generation: u16) {
    raw := u32(handle)
    return u16(raw & 0xFFFF), u16(raw >> 16)
}
