package main

import "core:fmt"
import w32 "core:sys/windows"

// =================================================================================================
// Constants & Win32 Platform Implementation Types
// =================================================================================================

WINDOW_CLASS_NAME       :: "EngineeringToolsWindowClass"
DPI_BASE                :: 96.0
WM_EVENTS_PER_FRAME_MAX :: 256
MWMO_INPUTAVAILABLE     :: 0x0004
WHEEL_DELTA_NOTCH       :: 120.0

_OS_Window :: struct {
    hwnd: w32.HWND,
}

_OS_State :: struct {
    prog_instance:   w32.HINSTANCE,
    capture_buttons: Mouse_Button_Set,
    high_surrogate:  u16,
}

// Read-only lookup table mapping Win32 virtual keys (0..255) -> generic Key_Code.
@(rodata)
w32_vk_to_key := [256]Key_Code{
    w32.VK_ESCAPE  = .Escape,
    w32.VK_TAB     = .Tab,
    w32.VK_RETURN  = .Enter,
    w32.VK_SPACE   = .Space,
    w32.VK_BACK    = .Backspace,
    w32.VK_DELETE  = .Delete,
    w32.VK_LEFT    = .Left,
    w32.VK_RIGHT   = .Right,
    w32.VK_UP      = .Up,
    w32.VK_DOWN    = .Down,
    w32.VK_HOME    = .Home,
    w32.VK_END     = .End,
    w32.VK_SHIFT   = .Shift,
    w32.VK_CONTROL = .Ctrl,
    w32.VK_MENU    = .Alt,
    w32.VK_LWIN    = .Super,
    w32.VK_RWIN    = .Super,
    'A' = .A, 'B' = .B, 'C' = .C, 'D' = .D, 'E' = .E, 'F' = .F, 'G' = .G,
    'H' = .H, 'I' = .I, 'J' = .J, 'K' = .K, 'L' = .L, 'M' = .M, 'N' = .N,
    'O' = .O, 'P' = .P, 'Q' = .Q, 'R' = .R, 'S' = .S, 'T' = .T, 'U' = .U,
    'V' = .V, 'W' = .W, 'X' = .X, 'Y' = .Y, 'Z' = .Z,
    '0' = .Digit_0, '1' = .Digit_1, '2' = .Digit_2, '3' = .Digit_3, '4' = .Digit_4,
    '5' = .Digit_5, '6' = .Digit_6, '7' = .Digit_7, '8' = .Digit_8, '9' = .Digit_9,
}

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
// Lifecycle
// =================================================================================================

os_init :: proc() {
    os_state.prog_instance = cast(w32.HINSTANCE)w32.GetModuleHandleW(nil)
}

// =================================================================================================
// Window Management
// =================================================================================================

w32_enable_dpi_awareness :: proc() -> bool {
    ok := w32.SetProcessDpiAwarenessContext(w32.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)
    if !ok {
        ok = w32.SetProcessDpiAwarenessContext(w32.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE)
    }
    return ok == w32.TRUE
}

// Reads synchronous message-queue modifier state at the moment the current Win32 message arrived.
// Covers Alt & Super too (Win32 mouse wparam only has MK_CONTROL and MK_SHIFT).
w32_current_modifiers :: proc() -> Key_Modifier_Set {
    mods: Key_Modifier_Set
    if w32.GetKeyState(w32.VK_SHIFT)   < 0 do mods += { .Shift }
    if w32.GetKeyState(w32.VK_CONTROL) < 0 do mods += { .Ctrl }
    if w32.GetKeyState(w32.VK_MENU)    < 0 do mods += { .Alt }
    if w32.GetKeyState(w32.VK_LWIN) < 0 || w32.GetKeyState(w32.VK_RWIN) < 0 do mods += { .Super }
    return mods
}

w32_window_procedure :: proc "system" (hwnd: w32.HWND, msg: w32.UINT, wparam: w32.WPARAM, lparam: w32.LPARAM) -> w32.LRESULT {
    // Restore the app context so counting_allocation_proc tracks allocations during WM_SIZE too.
    context = app_context

    window_id := Window_Id(w32.GetWindowLongPtrW(hwnd, w32.GWLP_USERDATA))
    win       := &os_state.main_window
    result: w32.LRESULT = 0

    switch msg {
    case w32.WM_CLOSE:
        w32.DestroyWindow(hwnd)
    case w32.WM_DESTROY:
        w32.PostQuitMessage(0)

    case w32.WM_MOUSEMOVE:
        client_x_px := w32.GET_X_LPARAM(lparam)
        client_y_px := w32.GET_Y_LPARAM(lparam)
        screen_pt   := w32.POINT{ x = client_x_px, y = client_y_px }
        w32.ClientToScreen(hwnd, &screen_pt)

        os_event_push(OS_Event{
            kind          = .Mouse_Move,
            window_id     = window_id,
            modifiers     = w32_current_modifiers(),
            pos_px        = { f32(client_x_px), f32(client_y_px) },
            screen_pos_px = { f32(screen_pt.x), f32(screen_pt.y) },
        })
        os_state.needs_redraw = true

    case w32.WM_LBUTTONDOWN,
         w32.WM_LBUTTONUP,
         w32.WM_RBUTTONDOWN,
         w32.WM_RBUTTONUP,
         w32.WM_MBUTTONDOWN,
         w32.WM_MBUTTONUP:
        button: Mouse_Button

        switch msg {
        case w32.WM_LBUTTONDOWN, w32.WM_LBUTTONUP: button = .Left
        case w32.WM_RBUTTONDOWN, w32.WM_RBUTTONUP: button = .Right
        case w32.WM_MBUTTONDOWN, w32.WM_MBUTTONUP: button = .Middle
        }

        is_down := msg == w32.WM_LBUTTONDOWN || msg == w32.WM_RBUTTONDOWN || msg == w32.WM_MBUTTONDOWN
        if is_down {
            if os_state.capture_buttons == {} {
                w32.SetCapture(hwnd)
            }
            os_state.capture_buttons += { button }
        } else {
            os_state.capture_buttons -= { button }
            if os_state.capture_buttons == {} {
                w32.ReleaseCapture()
            }
        }

        client_x_px := w32.GET_X_LPARAM(lparam)
        client_y_px := w32.GET_Y_LPARAM(lparam)
        screen_pt   := w32.POINT{ x = client_x_px, y = client_y_px }
        w32.ClientToScreen(hwnd, &screen_pt)

        os_event_push(OS_Event{
            kind          = .Mouse_Button,
            window_id     = window_id,
            modifiers     = w32_current_modifiers(),
            is_down       = is_down,
            mouse_button  = button,
            pos_px        = { f32(client_x_px), f32(client_y_px) },
            screen_pos_px = { f32(screen_pt.x), f32(screen_pt.y) },
        })
        os_state.needs_redraw = true

    case w32.WM_MOUSEWHEEL:
        // WM_MOUSEWHEEL delivers screen coordinates in lparam (unlike WM_MOUSEMOVE).
        screen_x_px := w32.GET_X_LPARAM(lparam)
        screen_y_px := w32.GET_Y_LPARAM(lparam)
        client_pt   := w32.POINT{ x = screen_x_px, y = screen_y_px }
        w32.ScreenToClient(hwnd, &client_pt)

        wheel_raw := w32.GET_WHEEL_DELTA_WPARAM(wparam)
        os_event_push(OS_Event{
            kind          = .Mouse_Wheel,
            window_id     = window_id,
            modifiers     = w32_current_modifiers(),
            pos_px        = { f32(client_pt.x), f32(client_pt.y) },
            screen_pos_px = { f32(screen_x_px), f32(screen_y_px) },
            wheel_delta   = f32(wheel_raw) / WHEEL_DELTA_NOTCH,
        })
        os_state.needs_redraw = true

    case w32.WM_KEYDOWN, w32.WM_SYSKEYDOWN, w32.WM_KEYUP, w32.WM_SYSKEYUP:
        is_down   := msg == w32.WM_KEYDOWN || msg == w32.WM_SYSKEYDOWN
        is_repeat := is_down && ((lparam & (1 << 30)) != 0)
        key       := w32_vk_to_key[u8(wparam)] if wparam < len(w32_vk_to_key) else .None

        if key != .None {
            os_event_push(OS_Event{
                kind      = .Key,
                window_id = window_id,
                modifiers = w32_current_modifiers(),
                is_down   = is_down,
                is_repeat = is_repeat,
                key       = key,
            })
            os_state.needs_redraw = true
        }
        if msg == w32.WM_SYSKEYDOWN || msg == w32.WM_SYSKEYUP {
            // Preserve system shortcuts like Alt+F4.
            result = w32.DefWindowProcW(hwnd, msg, wparam, lparam)
        }

    case w32.WM_CHAR:
        code_unit := u16(wparam)
        if code_unit >= 0xD800 && code_unit <= 0xDBFF {
            os_state.high_surrogate = code_unit
        } else if code_unit >= 0xDC00 && code_unit <= 0xDFFF {
            if os_state.high_surrogate != 0 {
                high := u32(os_state.high_surrogate - 0xD800)
                low  := u32(code_unit - 0xDC00)
                os_event_push(OS_Event{
                    kind      = .Text_Char,
                    window_id = window_id,
                    modifiers = w32_current_modifiers(),
                    codepoint = rune(0x10000 + (high << 10) + low),
                })
                os_state.high_surrogate = 0
                os_state.needs_redraw   = true
            }
        } else {
            os_state.high_surrogate = 0
            if code_unit >= 0x20 && code_unit != 0x7F {
                os_event_push(OS_Event{
                    kind      = .Text_Char,
                    window_id = window_id,
                    modifiers = w32_current_modifiers(),
                    codepoint = rune(code_unit),
                })
                os_state.needs_redraw = true
            }
        }

    case w32.WM_KILLFOCUS:
        if os_state.capture_buttons != {} {
            os_state.capture_buttons = {}
            w32.ReleaseCapture()
        }
        os_state.high_surrogate = 0
        os_event_push(OS_Event{
            kind      = .Focus_Lost,
            window_id = window_id,
        })
        os_state.needs_redraw = true

    case w32.WM_SIZE:
        width_px  := w32.GET_X_LPARAM(lparam)
        height_px := w32.GET_Y_LPARAM(lparam)

        if wparam != w32.SIZE_MINIMIZED && width_px > 0 && height_px > 0 {
            win.client_width_px  = width_px
            win.client_height_px = height_px
            win.needs_resize     = true
        }

        win.is_minimized = wparam == w32.SIZE_MINIMIZED || width_px == 0 || height_px == 0
        if win.needs_resize && dxgi_swapchain != nil && prim_vertex_shader != nil {
            render_frame(0)
        }

    case w32.WM_DPICHANGED:
        dpi_new       := u32(w32.LOWORD(wparam))
        win.dpi_scale  = f32(dpi_new) / DPI_BASE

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
        os_state.needs_redraw = true

    case w32.WM_ERASEBKGND:
        result = 1

    case:
        result = w32.DefWindowProcW(hwnd, msg, wparam, lparam)
    }

    return result
}

@(require_results)
wm_init :: proc(desc: Window_Desc) -> bool {
    w32_enable_dpi_awareness()

    window_class := w32.WNDCLASSEXW{
        cbSize        = size_of(w32.WNDCLASSEXW),
        lpfnWndProc   = w32_window_procedure,
        hInstance     = os_state.prog_instance,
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

    win := &os_state.main_window
    dpi := w32.GetDpiForSystem()
    win.dpi_scale = f32(dpi) / DPI_BASE

    rect := w32.RECT{
        left   = 0,
        top    = 0,
        right  = i32(desc.width  * win.dpi_scale),
        bottom = i32(desc.height * win.dpi_scale),
    }
    w32.AdjustWindowRectExForDpi(&rect, window_style, w32.FALSE, window_ex_style, dpi)

    win.hwnd = w32.CreateWindowExW(
        window_ex_style,
        WINDOW_CLASS_NAME, "Engineering Tools", window_style,
        10, 10, rect.right - rect.left, rect.bottom - rect.top,
        nil, nil, os_state.prog_instance, nil,
    )
    if win.hwnd == nil {
        fmt.eprintfln("cannot create main window: %v", w32.GetLastError())
        return false
    }

    w32.SetWindowLongPtrW(win.hwnd, w32.GWLP_USERDATA, w32.LONG_PTR(win.id))

    actual_dpi := w32.GetDpiForWindow(win.hwnd)
    if actual_dpi != 0 {
        win.dpi_scale = f32(actual_dpi) / DPI_BASE
    }

    DWMWA_USE_IMMERSIVE_DARK_MODE :: 20
    dark_true := w32.TRUE
    w32.DwmSetWindowAttribute(win.hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark_true, size_of(dark_true))

    return true
}

wm_shutdown :: proc() {
    w32.UnregisterClassW(WINDOW_CLASS_NAME, os_state.prog_instance)
}

wm_window_show :: proc() {
    w32.ShowWindow(os_state.main_window.hwnd, w32.SW_SHOWNORMAL)
    w32.SetForegroundWindow(os_state.main_window.hwnd)
}

wm_window_set_title :: proc(title: string) {
    title_wstr := w32.utf8_to_wstring(title)
    w32.SetWindowTextW(os_state.main_window.hwnd, title_wstr)
}

wm_window_should_close :: proc() -> bool {
    return os_state.should_close
}

wm_wait_events :: proc(timeout_ms: u32 = max(u32)) {
    MsgWaitForMultipleObjectsEx(0, nil, w32.DWORD(timeout_ms), w32.QS_ALLINPUT, MWMO_INPUTAVAILABLE)
}

wm_process_events :: proc() {
    msg: w32.MSG
    for _ in 0 ..< WM_EVENTS_PER_FRAME_MAX {
        if !w32.PeekMessageW(&msg, nil, 0, 0, w32.PM_REMOVE) do break
        if msg.message == w32.WM_QUIT {
            os_state.should_close = true
        } else {
            w32.TranslateMessage(&msg)
            w32.DispatchMessageW(&msg)
        }
    }
}
