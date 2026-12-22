package framework

// =================================================================================================
// Platform-Independent OS & Window State (nbio-style `using impl` for platform fields)
// =================================================================================================

OS_WINDOW_CAPACITY    :: 16
OS_TITLE_BAR_RECT_CAP :: 64

OS_WINDOW_WIDTH_MIN_PX  :: f32(320)
OS_WINDOW_HEIGHT_MIN_PX :: f32(200)

OS_Cursor :: enum u8 {
    Arrow,
    Hand,
    IBeam,
    Resize_EW,
    Resize_NS,
}

OS_Window_Handle :: struct {
    index: u16,
    gen:   u16, // 0 = invalid handle; bumped on every create/destroy to catch stale tickets
}

OS_Native_Window :: struct {
    using impl: _OS_Native_Window,
}

OS_Window_Desc :: struct {
    width_px:         f32,
    height_px:        f32,
    title:            string,
    min_width_px:     f32,  // 0 -> OS_WINDOW_WIDTH_MIN_PX
    min_height_px:    f32,  // 0 -> OS_WINDOW_HEIGHT_MIN_PX
    custom_title_bar: bool, // Opt-in frameless chrome (WM_NCCALCSIZE + WM_NCHITTEST + Win11 snap layouts)
}

OS_Window_Flag :: enum u32 {
    FullScreen,
    Custom_Title_Bar,
    Maximized,
    Dark_Frame,
    Text_Input, // A text caret is active: the input method (IME) may open
}
OS_Window_Flags :: bit_set[OS_Window_Flag]

OS_Window :: struct {
    gen:                         u16,
    occupied:                    bool,
    client_width_px:             i32,
    client_height_px:            i32,
    dpi_scale:                   f32,
    min_size_px:                 [2]f32, // Logical px
    is_minimized:                bool,
    needs_resize:                bool,
    flags:                       OS_Window_Flags,

    // Custom title bar hit-test metadata (updated automatically each frame by kit_title_bar & app_end_frame)
    title_bar_height_px:         i32,
    title_bar_max_rect_px:       [4]i32, // { left, top, right, bottom } client px -> HTMAXBUTTON (Win11 Snap!)
    title_bar_max_hovered:       bool,
    title_bar_client_rects_px:   [OS_TITLE_BAR_RECT_CAP][4]i32,
    title_bar_client_rect_count: int,

    using impl:                  _OS_Window,
}

OS_Live_Resize_Proc :: #type proc(user_data: rawptr, window: OS_Window_Handle)

OS_State :: struct {
    should_quit:         bool,
    needs_redraw:        bool,
    cursor:              OS_Cursor,
    windows:             [OS_WINDOW_CAPACITY]OS_Window,
    events:              OS_Event_Queue,
    on_live_resize:      OS_Live_Resize_Proc,
    on_live_resize_data: rawptr,
    using impl:          _OS_State,
}

@(require_results)
os_window_handle_is_valid :: proc(os: ^OS_State, handle: OS_Window_Handle) -> bool {
    if os == nil || handle.gen == 0 || int(handle.index) >= OS_WINDOW_CAPACITY {
        return false
    }
    win := &os.windows[handle.index]
    return win.occupied && win.gen == handle.gen
}

@(require_results)
os_window_get :: proc(os: ^OS_State, handle: OS_Window_Handle) -> ^OS_Window {
    assert(os_window_handle_is_valid(os, handle), "invalid or stale OS_Window_Handle")
    return &os.windows[handle.index]
}

@(require_results)
os_should_quit :: proc(os: ^OS_State) -> bool {
    return os.should_quit
}
