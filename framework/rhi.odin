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
