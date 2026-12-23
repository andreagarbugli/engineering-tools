package framework

// =================================================================================================
// Base: small types that several layers share. Uses nothing else of the framework.
// =================================================================================================

UI_Id :: distinct u64
UI_ID_NIL :: UI_Id(0)

UI_Rect :: struct {
    x_px:      f32,
    y_px:      f32,
    width_px:  f32,
    height_px: f32,
}

@(require_results)
ui_rect_contains :: proc(rect: UI_Rect, pos_px: [2]f32) -> bool {
    return pos_px.x >= rect.x_px && pos_px.x < rect.x_px + rect.width_px &&
           pos_px.y >= rect.y_px && pos_px.y < rect.y_px + rect.height_px
}

// UTF-8 text in a fixed buffer, for kit_text_field and kit_inspect_struct.
Text_Buf :: struct($N: int) {
    data: [N]u8,
    len:  int,
}

@(require_results)
text_buf_make :: proc($N: int, initial: string = "") -> (b: Text_Buf(N)) {
    n := min(len(initial), N)
    if n > 0 do copy(b.data[:], initial[:n])
    b.len = n
    return b
}

@(require_results)
text_buf_str :: proc(b: ^Text_Buf($N)) -> string {
    assert(b != nil)
    return string(b.data[:clamp(b.len, 0, N)])
}
