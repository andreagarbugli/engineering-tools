package main

import "core:fmt"
import w32 "core:sys/windows"

// =================================================================================================
// Constants & OS / Window State
// =================================================================================================

WINDOW_CLASS_NAME        :: "EngineeringToolsWindowClass"
DPI_BASE                 :: 96.0
WINDOW_WIDTH_DEFAULT_PX  :: 1280
WINDOW_HEIGHT_DEFAULT_PX :: 720
WM_EVENTS_PER_FRAME_MAX  :: 256
MWMO_INPUTAVAILABLE      :: 0x0004

prog_instance:    w32.HINSTANCE
window_handle:    w32.HWND
w32_qpc_freq:     i64

should_close:     bool
client_width_px:  i32
client_height_px: i32
mouse_pos_px:     [2]f32
needs_resize:     bool
is_minimized:     bool
dpi_scale:        f32 = 1.0
needs_redraw:     bool = true

// =================================================================================================
// Foreign Win32 Declarations
// =================================================================================================

foreign import user32 "system:user32.lib"
@(default_calling_convention = "system")
foreign user32 {
    MsgWaitForMultipleObjectsEx :: proc(
        nCount:         w32.DWORD,
        pHandles:       [^]w32.HANDLE,
        dwMilliseconds: w32.DWORD,
        dwWakeMask:     w32.DWORD,
        dwFlags:        w32.DWORD,
    ) -> w32.DWORD ---
}

// =================================================================================================
// Clock & Window Management
// =================================================================================================

os_init :: proc() {
    prog_instance = cast(w32.HINSTANCE)w32.GetModuleHandleW(nil)

    freq: w32.LARGE_INTEGER
    w32.QueryPerformanceFrequency(&freq)
    w32_qpc_freq = i64(freq)
    assert(w32_qpc_freq > 0)
}

os_time_now_sec :: proc() -> f64 {
    counter: w32.LARGE_INTEGER
    w32.QueryPerformanceCounter(&counter)
    return f64(counter) / f64(w32_qpc_freq)
}

w32_enable_dpi_awareness :: proc() -> bool {
    ok := w32.SetProcessDpiAwarenessContext(w32.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)
    if !ok {
        ok = w32.SetProcessDpiAwarenessContext(w32.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE)
    }
    return ok == w32.TRUE
}

w32_window_procedure :: proc "system" (
    hwnd:   w32.HWND,
    msg:    w32.UINT,
    wparam: w32.WPARAM,
    lparam: w32.LPARAM,
) -> w32.LRESULT {
    // Restore the app context so counting_allocation_proc tracks allocations during WM_SIZE too.
    context = app_context

    result: w32.LRESULT = 0
    switch msg {
    case w32.WM_CLOSE:
        w32.DestroyWindow(hwnd)
    case w32.WM_DESTROY:
        w32.PostQuitMessage(0)

    case w32.WM_KEYDOWN:
        if u32(wparam) == w32.VK_ESCAPE {
            should_close = true
        }

    case w32.WM_MOUSEMOVE:
        mouse_pos_px.x = f32(w32.GET_X_LPARAM(lparam))
        mouse_pos_px.y = f32(w32.GET_Y_LPARAM(lparam))
        needs_redraw = true

    case w32.WM_SIZE:
        width_px := w32.GET_X_LPARAM(lparam)
        height_px := w32.GET_Y_LPARAM(lparam)

        if wparam != w32.SIZE_MINIMIZED && width_px > 0 && height_px > 0 {
            client_width_px = width_px
            client_height_px = height_px
            needs_resize = true
        }

        is_minimized = wparam == w32.SIZE_MINIMIZED || width_px == 0 || height_px == 0
        if needs_resize && dxgi_swapchain != nil && prim_vertex_shader != nil {
            render_frame(0)
        }

    case w32.WM_DPICHANGED:
        dpi_new := u32(w32.LOWORD(wparam))
        dpi_scale = f32(dpi_new) / DPI_BASE

        rect_suggested := cast(^w32.RECT)uintptr(lparam)
        w32.SetWindowPos(
            hwnd, nil,
            rect_suggested.left,
            rect_suggested.top,
            rect_suggested.right - rect_suggested.left,
            rect_suggested.bottom - rect_suggested.top,
            w32.SWP_NOZORDER | w32.SWP_NOACTIVATE,
        )

    case w32.WM_PAINT:
        w32.ValidateRect(hwnd, nil)
        needs_redraw = true

    case w32.WM_ERASEBKGND:
        result = 1

    case:
        result = w32.DefWindowProcW(hwnd, msg, wparam, lparam)
    }

    return result
}

@(require_results)
wm_init :: proc() -> bool {
    w32_enable_dpi_awareness()

    window_class := w32.WNDCLASSEXW{
        cbSize        = size_of(w32.WNDCLASSEXW),
        lpfnWndProc   = w32_window_procedure,
        hInstance     = prog_instance,
        hCursor       = w32.LoadCursorW(nil, w32.LPCWSTR(w32._IDC_ARROW)),
        hbrBackground = nil,
        lpszClassName = WINDOW_CLASS_NAME,
    }
    if w32.RegisterClassExW(&window_class) == 0 {
        fmt.eprintfln("cannot register window class: %v", w32.GetLastError())
        return false
    }

    window_style := w32.WS_OVERLAPPEDWINDOW
    window_ex_style: w32.DWORD = 0

    dpi := w32.GetDpiForSystem()
    dpi_scale = f32(dpi) / DPI_BASE

    rect := w32.RECT{
        0, 0,
        i32(f32(WINDOW_WIDTH_DEFAULT_PX) * dpi_scale),
        i32(f32(WINDOW_HEIGHT_DEFAULT_PX) * dpi_scale),
    }
    w32.AdjustWindowRectExForDpi(&rect, window_style, w32.FALSE, window_ex_style, dpi)

    window_handle = w32.CreateWindowExW(
        window_ex_style,
        WINDOW_CLASS_NAME, "Engineering Tools", window_style,
        10, 10, rect.right - rect.left, rect.bottom - rect.top,
        nil, nil, prog_instance, nil,
    )
    if window_handle == nil {
        fmt.eprintfln("cannot create main window: %v", w32.GetLastError())
        return false
    }

    actual_dpi := w32.GetDpiForWindow(window_handle)
    if actual_dpi != 0 {
        dpi_scale = f32(actual_dpi) / DPI_BASE
    }

    DWMWA_USE_IMMERSIVE_DARK_MODE :: 20
    dark_true := w32.TRUE
    w32.DwmSetWindowAttribute(window_handle, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark_true, size_of(dark_true))
    return true
}

wm_shutdown :: proc() {
    w32.UnregisterClassW(WINDOW_CLASS_NAME, prog_instance)
}

wm_window_show :: proc() {
    w32.ShowWindow(window_handle, w32.SW_SHOWNORMAL)
    w32.SetForegroundWindow(window_handle)
}

wm_window_set_title :: proc(title: string) {
    title_wstr := w32.utf8_to_wstring(title)
    w32.SetWindowTextW(window_handle, title_wstr)
}

wm_window_should_close :: proc() -> bool {
    return should_close
}

wm_wait_events :: proc(timeout_ms: u32 = max(u32)) {
    MsgWaitForMultipleObjectsEx(0, nil, w32.DWORD(timeout_ms), w32.QS_ALLINPUT, MWMO_INPUTAVAILABLE)
}

wm_process_events :: proc() {
    msg: w32.MSG
    for _ in 0 ..< WM_EVENTS_PER_FRAME_MAX {
        if !w32.PeekMessageW(&msg, nil, 0, 0, w32.PM_REMOVE) do break
        if msg.message == w32.WM_QUIT {
            should_close = true
        } else {
            w32.TranslateMessage(&msg)
            w32.DispatchMessageW(&msg)
        }
    }
}
