package main

// =================================================================================================
// Platform-Independent OS & Window State (nbio-style `using impl` for platform fields)
// =================================================================================================

Window_Id :: distinct u32

WINDOW_ID_MAIN :: Window_Id(0)

Window_Desc :: struct {
    width:  f32,
    height: f32,
}

OS_Window :: struct {
    id:               Window_Id,
    client_width_px:  i32,
    client_height_px: i32,
    dpi_scale:        f32,
    is_minimized:     bool,
    needs_resize:     bool,
    using impl:       _OS_Window,
}

OS_State :: struct {
    should_close: bool,
    needs_redraw: bool,
    main_window:  OS_Window,
    using impl:   _OS_State,
}

os_state := OS_State{
    needs_redraw = true,
    main_window  = {
        id        = WINDOW_ID_MAIN,
        dpi_scale = 1.0,
    },
}
