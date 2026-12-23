package framework

import "core:fmt"
import core_os "core:os"

// =================================================================================================
// OS & Window State
// =================================================================================================

OS_WINDOW_CAPACITY    :: 16
OS_TITLE_BAR_RECT_CAP :: 64
OS_PATH_MAX           :: 1024 // In bytes of UTF-8

OS_WINDOW_WIDTH_MIN_LP  :: f32(320)
OS_WINDOW_HEIGHT_MIN_LP :: f32(200)

OS_WINDOW_DEFAULT_FRACTION :: f32(0.8) // Of the free screen area

OS_Cursor :: enum u8 {
    Arrow,
    Hand,
    IBeam,
    Resize_EW,
    Resize_NS,
}

OS_Window_Handle :: struct {
    index: u16,
    gen:   u16, // Bumped on create and destroy; 0 = invalid
}

OS_File_Dialog :: enum u8 {
    Open,
    Save,
}

OS_Native_Window :: struct {
    using impl: _OS_Native_Window,
}

OS_Window_Option :: enum u8 {
    Custom_Title_Bar, // Frameless, with Win11 snap layouts
    Asks_To_Close,    // Closing only sets `close_requested`
}
OS_Window_Options :: bit_set[OS_Window_Option; u8]

// Logical px
OS_Window_Desc :: struct {
    width_lp:      f32, // 0 -> the platform decides
    height_lp:     f32,
    title:         string,
    min_width_lp:  f32, // 0 -> default
    min_height_lp: f32, // 0 -> default
    options:       OS_Window_Options,
}

OS_Window_Flag :: enum u32 {
    FullScreen,
    Custom_Title_Bar,
    Maximized,
    Dark_Frame,
    Text_Input, // The input method (IME) may open
    Asks_To_Close,
}
OS_Window_Flags :: bit_set[OS_Window_Flag]

OS_Window :: struct {
    gen:                         u16,
    occupied:                    bool,
    client_width_px:             i32,
    client_height_px:            i32,
    dpi_scale:                   f32,
    min_size_lp:                 [2]f32,
    is_minimized:                bool,
    close_requested:             bool,
    needs_resize:                bool,
    flags:                       OS_Window_Flags,

    // Filled each frame by kit_title_bar and app_end_frame.
    title_bar_height_px:         i32,
    title_bar_max_rect_px:       [4]i32, // left, top, right, bottom
    title_bar_max_hovered:       bool,
    title_bar_client_rects_px:   [OS_TITLE_BAR_RECT_CAP][4]i32,
    title_bar_client_rect_count: int,

    using impl:                  _OS_Window,
}

OS_Process_Info :: struct {
    committed_bytes:   u64,
    private_ram_bytes: u64, // 0 = not known
    handle_count:      u32,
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

// The old file stays until the new one is complete and on the disk, also in a crash or a power cut.
@(require_results)
os_replace_file :: proc(path: string, data: []u8) -> core_os.Error {
    temp_path := fmt.tprintf("%s.new", path)
    file, open_err := core_os.create(temp_path)
    if open_err != nil do return open_err

    _, err := core_os.write(file, data)
    if err == nil do err = core_os.sync(file)
    if close_err := core_os.close(file); err == nil do err = close_err
    if err == nil do err = core_os.rename(temp_path, path)
    if err != nil do _ = core_os.remove(temp_path)
    return err
}
