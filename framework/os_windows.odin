package framework

import "base:runtime"
import "core:fmt"
import "core:mem"
import w32 "core:sys/windows"

// =================================================================================================
// Win32 Constants & Types
// =================================================================================================

WINDOW_CLASS_NAME       :: "FrameworkNativeWindowClass"
DPI_BASE                :: 96.0
WM_EVENTS_PER_FRAME_MAX :: 256
MWMO_INPUTAVAILABLE     :: 0x0004
WHEEL_DELTA_NOTCH       :: 120.0
WM_CUSTOM_APP_WAKE      :: w32.WM_APP + 1
CLIPBOARD_UNITS_MAX     :: 16 * 1024 * 1024
CLIPBOARD_OPEN_TRY_MAX  :: 5

_OS_Native_Window :: struct {
    hwnd: w32.HWND,
}

_OS_Window :: struct {
    hwnd:            w32.HWND,
    saved_placement: w32.WINDOWPLACEMENT,
    default_imc:     HIMC, // Taken off the window while no caret is active
    mouse_tracked:   bool, // WM_MOUSELEAVE is armed; Windows disarms it after each one
}

_OS_State :: struct {
    saved_context:    runtime.Context,
    prog_instance:    w32.HINSTANCE,
    cursors:          [OS_Cursor]w32.HCURSOR,
    capture_buttons:  Mouse_Button_Set,
    high_surrogate:   u16,
    class_registered: bool,
}

// WndProc has no user_data, so there is one global pointer.
@(private = "file")
w32_active_os: ^OS_State

// Virtual key -> Key_Code.
@(rodata)
w32_vk_to_key := [256]Key_Code{
    w32.VK_ESCAPE    = .Escape,
    w32.VK_TAB       = .Tab,
    w32.VK_RETURN    = .Enter,
    w32.VK_SPACE     = .Space,
    w32.VK_BACK      = .Backspace,
    w32.VK_DELETE    = .Delete,
    w32.VK_LEFT      = .Left,
    w32.VK_RIGHT     = .Right,
    w32.VK_UP        = .Up,
    w32.VK_DOWN      = .Down,
    w32.VK_HOME      = .Home,
    w32.VK_END       = .End,
    w32.VK_PRIOR     = .Page_Up,
    w32.VK_NEXT      = .Page_Down,
    w32.VK_SHIFT     = .Shift,
    w32.VK_CONTROL   = .Ctrl,
    w32.VK_MENU      = .Alt,
    w32.VK_LWIN      = .Super,
    w32.VK_RWIN      = .Super,
    w32.VK_APPS      = .Menu,
    w32.VK_OEM_PLUS  = .Plus,
    w32.VK_ADD       = .Plus,
    w32.VK_OEM_MINUS = .Minus,
    w32.VK_SUBTRACT  = .Minus,
    w32.VK_OEM_2     = .Slash,
    w32.VK_DIVIDE    = .Slash,
    w32.VK_F1 = .F1, w32.VK_F2 = .F2, w32.VK_F3 = .F3, w32.VK_F4  = .F4,  w32.VK_F5  = .F5,  w32.VK_F6 = .F6,
    w32.VK_F7 = .F7, w32.VK_F8 = .F8, w32.VK_F9 = .F9, w32.VK_F10 = .F10, w32.VK_F11 = .F11, w32.VK_F12 = .F12,
    'A' = .A, 'B' = .B, 'C' = .C, 'D' = .D, 'E' = .E, 'F' = .F, 'G' = .G,
    'H' = .H, 'I' = .I, 'J' = .J, 'K' = .K, 'L' = .L, 'M' = .M, 'N' = .N,
    'O' = .O, 'P' = .P, 'Q' = .Q, 'R' = .R, 'S' = .S, 'T' = .T, 'U' = .U,
    'V' = .V, 'W' = .W, 'X' = .X, 'Y' = .Y, 'Z' = .Z,
    '0' = .Digit_0, '1' = .Digit_1, '2' = .Digit_2, '3' = .Digit_3, '4' = .Digit_4,
    '5' = .Digit_5, '6' = .Digit_6, '7' = .Digit_7, '8' = .Digit_8, '9' = .Digit_9,
    w32.VK_NUMPAD0 = .Digit_0, w32.VK_NUMPAD1 = .Digit_1, w32.VK_NUMPAD2 = .Digit_2, w32.VK_NUMPAD3 = .Digit_3,
    w32.VK_NUMPAD4 = .Digit_4, w32.VK_NUMPAD5 = .Digit_5, w32.VK_NUMPAD6 = .Digit_6, w32.VK_NUMPAD7 = .Digit_7,
    w32.VK_NUMPAD8 = .Digit_8, w32.VK_NUMPAD9 = .Digit_9,
}

// =================================================================================================
// Declarations core:sys/windows lacks
// =================================================================================================

foreign import kernel32 "system:kernel32.lib"
foreign import user32 "system:user32.lib"
foreign import dwmapi "system:dwmapi.lib"
foreign import imm32 "system:imm32.lib"

HIMC :: distinct rawptr

W32_COMPOSITIONFORM :: struct {
    dwStyle:      w32.DWORD,
    ptCurrentPos: w32.POINT,
    rcArea:       w32.RECT,
}

W32_CANDIDATEFORM :: struct {
    dwIndex:      w32.DWORD,
    dwStyle:      w32.DWORD,
    ptCurrentPos: w32.POINT,
    rcArea:       w32.RECT,
}

W32_CFS_POINT   :: 0x0002
W32_CFS_EXCLUDE :: 0x0080

W32_DWM_MARGINS :: struct {
    cxLeftWidth:    w32.c_int,
    cxRightWidth:   w32.c_int,
    cyTopHeight:    w32.c_int,
    cyBottomHeight: w32.c_int,
}

W32_NCCALCSIZE_PARAMS :: struct {
    rgrc:  [3]w32.RECT,
    lppos: rawptr,
}

@(default_calling_convention = "system")
foreign kernel32 {
    GetProcessHandleCount :: proc(hProcess: w32.HANDLE, pdwHandleCount: ^w32.DWORD) -> w32.BOOL ---
}

@(default_calling_convention = "system")
foreign user32 {
    MsgWaitForMultipleObjectsEx :: proc(
        nCount:         w32.DWORD,
        pHandles:       [^]w32.HANDLE,
        dwMilliseconds: w32.DWORD,
        dwWakeMask:     w32.DWORD,
        dwFlags:        w32.DWORD,
    ) -> w32.DWORD ---

    GetSystemMetricsForDpi :: proc(nIndex: w32.c_int, dpi: w32.UINT) -> w32.c_int ---
    IsZoomed               :: proc(hWnd: w32.HWND) -> w32.BOOL ---
}

@(default_calling_convention = "system")
foreign dwmapi {
    DwmExtendFrameIntoClientArea :: proc(hWnd: w32.HWND, pMarInset: ^W32_DWM_MARGINS) -> w32.HRESULT ---
}

@(default_calling_convention = "system")
foreign imm32 {
    ImmAssociateContext     :: proc(hWnd: w32.HWND, hIMC: HIMC) -> HIMC ---
    ImmGetContext           :: proc(hWnd: w32.HWND) -> HIMC ---
    ImmReleaseContext       :: proc(hWnd: w32.HWND, hIMC: HIMC) -> w32.BOOL ---
    ImmSetCompositionWindow :: proc(hIMC: HIMC, lpCompForm: ^W32_COMPOSITIONFORM) -> w32.BOOL ---
    ImmSetCandidateWindow   :: proc(hIMC: HIMC, lpCandidate: ^W32_CANDIDATEFORM) -> w32.BOOL ---
}

W32_SM_CXFRAME       :: 32
W32_SM_CYFRAME       :: 33
W32_SM_CXPADDEDBORDER :: 92
W32_WM_NCMOUSELEAVE  :: 0x02A2
W32_HTCLIENT         :: 1
W32_HTCAPTION        :: 2
W32_HTMAXBUTTON      :: 9
W32_HTLEFT           :: 10
W32_HTRIGHT          :: 11
W32_HTTOP            :: 12
W32_HTTOPLEFT        :: 13
W32_HTTOPRIGHT       :: 14
W32_HTBOTTOM         :: 15
W32_HTBOTTOMLEFT     :: 16
W32_HTBOTTOMRIGHT    :: 17

@(private = "file")
w32_rect4_contains :: proc(rect: [4]i32, x, y: i32) -> bool {
    return rect[2] > rect[0] && rect[3] > rect[1] && x >= rect[0] && x < rect[2] && y >= rect[1] && y < rect[3]
}

// =================================================================================================
// Window Procedure
// =================================================================================================

@(private = "file")
w32_find_window_by_hwnd :: proc(os: ^OS_State, hwnd: w32.HWND) -> (win: ^OS_Window, handle: OS_Window_Handle) {
    if os == nil || hwnd == nil do return nil, {}
    for i in 0 ..< OS_WINDOW_CAPACITY {
        slot := &os.windows[i]
        if slot.occupied && slot.hwnd == hwnd {
            return slot, OS_Window_Handle{ index = u16(i), gen = slot.gen }
        }
    }
    return nil, {}
}

// As of the current message. wparam would lack Alt and Super.
@(private = "file")
w32_current_modifiers :: proc() -> Key_Modifier_Set {
    mods: Key_Modifier_Set
    if w32.GetKeyState(w32.VK_SHIFT)   < 0 do mods += { .Shift }
    if w32.GetKeyState(w32.VK_CONTROL) < 0 do mods += { .Ctrl }
    if w32.GetKeyState(w32.VK_MENU)    < 0 do mods += { .Alt }
    if w32.GetKeyState(w32.VK_LWIN) < 0 || w32.GetKeyState(w32.VK_RWIN) < 0 do mods += { .Super }
    return mods
}

@(private = "file")
w32_window_procedure :: proc "system" (hwnd: w32.HWND, msg: w32.UINT, wparam: w32.WPARAM, lparam: w32.LPARAM) -> w32.LRESULT {
    os := w32_active_os
    if os == nil {
        return w32.DefWindowProcW(hwnd, msg, wparam, lparam)
    }
    // The caller's allocators and logger, also in callbacks.
    context = os.saved_context

    // WM_NCCREATE is first, so every later message finds the window.
    if msg == w32.WM_NCCREATE {
        cs := cast(^w32.CREATESTRUCTW)uintptr(lparam)
        if cs != nil && cs.lpCreateParams != nil {
            slot := cast(^OS_Window)cs.lpCreateParams
            slot.hwnd = hwnd
        }
        return w32.DefWindowProcW(hwnd, msg, wparam, lparam)
    }

    win, handle := w32_find_window_by_hwnd(os, hwnd)
    if win == nil {
        return w32.DefWindowProcW(hwnd, msg, wparam, lparam)
    }

    result: w32.LRESULT = 0
    switch msg {
    case w32.WM_CLOSE:
        if .Asks_To_Close in win.flags {
            win.close_requested = true
            os.needs_redraw     = true
            if win.is_minimized do w32.ShowWindow(hwnd, w32.SW_RESTORE) // Or nobody sees the question
        } else {
            w32.DestroyWindow(hwnd)
        }

    case w32.WM_DESTROY:
        win.occupied = false
        win.hwnd     = nil
        win.gen     += 1
        if win.gen == 0 do win.gen = 1

        open_window_count := 0
        for &slot in os.windows {
            if slot.occupied do open_window_count += 1
        }
        if open_window_count == 0 {
            w32.PostQuitMessage(0)
        }

    case w32.WM_NCCALCSIZE:
        if wparam != 0 && .Custom_Title_Bar in win.flags && .FullScreen not_in win.flags {
            params := cast(^W32_NCCALCSIZE_PARAMS)uintptr(lparam)
            if IsZoomed(hwnd) != w32.FALSE {
                dpi       := w32.GetDpiForWindow(hwnd)
                if dpi == 0 do dpi = 96
                pad_frame := GetSystemMetricsForDpi(W32_SM_CXPADDEDBORDER, dpi)
                frame_x   := GetSystemMetricsForDpi(W32_SM_CXFRAME, dpi) + pad_frame
                frame_y   := GetSystemMetricsForDpi(W32_SM_CYFRAME, dpi) + pad_frame
                params.rgrc[0].left   += frame_x
                params.rgrc[0].right  -= frame_x
                params.rgrc[0].top    += frame_y
                params.rgrc[0].bottom -= frame_y
            }
            result = 0
        } else {
            result = w32.DefWindowProcW(hwnd, msg, wparam, lparam)
        }

    case w32.WM_NCHITTEST:
        if .Custom_Title_Bar in win.flags && .FullScreen not_in win.flags {
            pt := w32.POINT{ x = w32.GET_X_LPARAM(lparam), y = w32.GET_Y_LPARAM(lparam) }
            w32.ScreenToClient(hwnd, &pt)
            crect: w32.RECT
            w32.GetClientRect(hwnd, &crect)

            dpi := w32.GetDpiForWindow(hwnd)
            if dpi == 0 do dpi = 96
            border_x := max(i32(GetSystemMetricsForDpi(W32_SM_CXFRAME, dpi) + GetSystemMetricsForDpi(W32_SM_CXPADDEDBORDER, dpi)), 6)
            border_y := max(i32(GetSystemMetricsForDpi(W32_SM_CYFRAME, dpi) + GetSystemMetricsForDpi(W32_SM_CXPADDEDBORDER, dpi)), 6)
            top_grip := min(border_y, 5) // Slim, so title bar buttons stay easy to click

            maximized := IsZoomed(hwnd) != w32.FALSE
            if !maximized {
                on_left   := pt.x < border_x
                on_right  := pt.x >= crect.right - border_x
                on_top    := pt.y < top_grip
                on_bottom := pt.y >= crect.bottom - border_y

                if on_top && on_left        do return W32_HTTOPLEFT
                if on_top && on_right       do return W32_HTTOPRIGHT
                if on_bottom && on_left     do return W32_HTBOTTOMLEFT
                if on_bottom && on_right    do return W32_HTBOTTOMRIGHT
                if on_left                  do return W32_HTLEFT
                if on_right                 do return W32_HTRIGHT
                if on_top                   do return W32_HTTOP
                if on_bottom                do return W32_HTBOTTOM
            }

            if win.title_bar_height_px > 0 && pt.y >= 0 && pt.y < win.title_bar_height_px {
                if w32_rect4_contains(win.title_bar_max_rect_px, pt.x, pt.y) {
                    return W32_HTMAXBUTTON // Shows the Win11 snap layouts
                }
                for rect_idx in 0 ..< win.title_bar_client_rect_count {
                    if w32_rect4_contains(win.title_bar_client_rects_px[rect_idx], pt.x, pt.y) {
                        return W32_HTCLIENT
                    }
                }
                return W32_HTCAPTION
            }
            return W32_HTCLIENT
        } else {
            result = w32.DefWindowProcW(hwnd, msg, wparam, lparam)
        }

    case w32.WM_NCMOUSEMOVE:
        if .Custom_Title_Bar in win.flags {
            hover_max := wparam == W32_HTMAXBUTTON
            if win.title_bar_max_hovered != hover_max {
                win.title_bar_max_hovered = hover_max
                os.needs_redraw = true
            }
        }
        result = w32.DefWindowProcW(hwnd, msg, wparam, lparam)

    case W32_WM_NCMOUSELEAVE:
        if win.title_bar_max_hovered {
            win.title_bar_max_hovered = false
            os.needs_redraw = true
        }
        result = w32.DefWindowProcW(hwnd, msg, wparam, lparam)

    case w32.WM_NCLBUTTONDOWN:
        if .Custom_Title_Bar in win.flags && wparam == W32_HTMAXBUTTON {
            // Windows would draw its old buttons here; act on release instead.
            result = 0
        } else {
            result = w32.DefWindowProcW(hwnd, msg, wparam, lparam)
        }

    case w32.WM_NCLBUTTONUP:
        if .Custom_Title_Bar in win.flags && wparam == W32_HTMAXBUTTON {
            os_window_toggle_maximize(os, handle)
            result = 0
        } else {
            result = w32.DefWindowProcW(hwnd, msg, wparam, lparam)
        }

    case w32.WM_GETMINMAXINFO:
        info      := cast(^w32.MINMAXINFO)uintptr(lparam)
        client_px := win.min_size_lp * win.dpi_scale
        rect      := w32.RECT{ right = i32(client_px.x), bottom = i32(client_px.y) }
        if .Custom_Title_Bar not_in win.flags {
            w32.AdjustWindowRectExForDpi(&rect, w32.WS_OVERLAPPEDWINDOW, w32.FALSE, 0, u32(win.dpi_scale * DPI_BASE))
        }
        info.ptMinTrackSize = { x = rect.right - rect.left, y = rect.bottom - rect.top }

    case w32.WM_MOUSELEAVE:
        // Without this the last button stays lit after the mouse left the window.
        win.mouse_tracked = false
        os_event_push(&os.events, OS_Event{ kind = .Mouse_Leave, window = handle })
        os.needs_redraw = true

    case w32.WM_MOUSEMOVE:
        if !win.mouse_tracked {
            track := w32.TRACKMOUSEEVENT{ cbSize = size_of(w32.TRACKMOUSEEVENT), dwFlags = w32.TME_LEAVE, hwndTrack = hwnd }
            win.mouse_tracked = bool(w32.TrackMouseEvent(&track))
        }
        if win.title_bar_max_hovered {
            win.title_bar_max_hovered = false
        }
        client_x_px := w32.GET_X_LPARAM(lparam)
        client_y_px := w32.GET_Y_LPARAM(lparam)
        screen_pt   := w32.POINT{ x = client_x_px, y = client_y_px }
        w32.ClientToScreen(hwnd, &screen_pt)

        os_event_push(&os.events, OS_Event{
            kind          = .Mouse_Move,
            window        = handle,
            modifiers     = w32_current_modifiers(),
            pos_px        = { f32(client_x_px), f32(client_y_px) },
            screen_pos_px = { f32(screen_pt.x), f32(screen_pt.y) },
        })
        os.needs_redraw = true

    case w32.WM_LBUTTONDOWN, w32.WM_LBUTTONUP,
         w32.WM_RBUTTONDOWN, w32.WM_RBUTTONUP,
         w32.WM_MBUTTONDOWN, w32.WM_MBUTTONUP:
        button: Mouse_Button
        switch msg {
        case w32.WM_LBUTTONDOWN, w32.WM_LBUTTONUP: button = .Left
        case w32.WM_RBUTTONDOWN, w32.WM_RBUTTONUP: button = .Right
        case w32.WM_MBUTTONDOWN, w32.WM_MBUTTONUP: button = .Middle
        }
        is_down := msg == w32.WM_LBUTTONDOWN || msg == w32.WM_RBUTTONDOWN || msg == w32.WM_MBUTTONDOWN

        if is_down {
            if os.capture_buttons == {} {
                w32.SetCapture(hwnd)
            }
            os.capture_buttons += { button }
        } else {
            os.capture_buttons -= { button }
            if os.capture_buttons == {} {
                w32.ReleaseCapture()
            }
        }

        client_x_px := w32.GET_X_LPARAM(lparam)
        client_y_px := w32.GET_Y_LPARAM(lparam)
        screen_pt   := w32.POINT{ x = client_x_px, y = client_y_px }
        w32.ClientToScreen(hwnd, &screen_pt)

        os_event_push(&os.events, OS_Event{
            kind          = .Mouse_Button,
            window        = handle,
            modifiers     = w32_current_modifiers(),
            is_down       = is_down,
            mouse_button  = button,
            pos_px        = { f32(client_x_px), f32(client_y_px) },
            screen_pos_px = { f32(screen_pt.x), f32(screen_pt.y) },
        })
        os.needs_redraw = true

    case w32.WM_MOUSEWHEEL, w32.WM_MOUSEHWHEEL:
        // Screen coordinates, unlike WM_MOUSEMOVE.
        screen_x_px := w32.GET_X_LPARAM(lparam)
        screen_y_px := w32.GET_Y_LPARAM(lparam)
        client_pt   := w32.POINT{ x = screen_x_px, y = screen_y_px }
        w32.ScreenToClient(hwnd, &client_pt)

        wheel_notches := f32(w32.GET_WHEEL_DELTA_WPARAM(wparam)) / WHEEL_DELTA_NOTCH
        wheel_delta   := [2]f32{ wheel_notches, 0 } if msg == w32.WM_MOUSEHWHEEL else [2]f32{ 0, wheel_notches }
        os_event_push(&os.events, OS_Event{
            kind          = .Mouse_Wheel,
            window        = handle,
            modifiers     = w32_current_modifiers(),
            pos_px        = { f32(client_pt.x), f32(client_pt.y) },
            screen_pos_px = { f32(screen_x_px), f32(screen_y_px) },
            wheel_delta   = wheel_delta,
        })
        os.needs_redraw = true

    case w32.WM_KEYDOWN, w32.WM_SYSKEYDOWN, w32.WM_KEYUP, w32.WM_SYSKEYUP:
        is_down   := msg == w32.WM_KEYDOWN || msg == w32.WM_SYSKEYDOWN
        is_repeat := is_down && ((lparam & (1 << 30)) != 0)
        key       := w32_vk_to_key[u8(wparam)] if wparam < len(w32_vk_to_key) else .None

        // Alt + numpad types a character by code: not a shortcut.
        if is_down && wparam >= w32.VK_NUMPAD0 && wparam <= w32.VK_NUMPAD9 && w32.GetKeyState(w32.VK_MENU) < 0 {
            key = .None
        }

        if key != .None {
            os_event_push(&os.events, OS_Event{
                kind      = .Key,
                window    = handle,
                modifiers = w32_current_modifiers(),
                is_down   = is_down,
                is_repeat = is_repeat,
                key       = key,
            })
            os.needs_redraw = true
        }
        if (msg == w32.WM_SYSKEYDOWN || msg == w32.WM_SYSKEYUP) && (key == .F4 || key == .Space) {
            result = w32.DefWindowProcW(hwnd, msg, wparam, lparam)
        }

    case w32.WM_SYSCHAR:
        // By default Windows beeps on Alt+letter. Alt+Space keeps its menu.
        if wparam == w32.VK_SPACE {
            result = w32.DefWindowProcW(hwnd, msg, wparam, lparam)
        }

    case w32.WM_CHAR:
        code_unit := u16(wparam)
        if code_unit >= 0xD800 && code_unit <= 0xDBFF {
            os.high_surrogate = code_unit
        } else if code_unit >= 0xDC00 && code_unit <= 0xDFFF {
            if os.high_surrogate != 0 {
                high := u32(os.high_surrogate - 0xD800)
                low  := u32(code_unit - 0xDC00)
                os_event_push(&os.events, OS_Event{
                    kind      = .Text_Char,
                    window    = handle,
                    modifiers = w32_current_modifiers(),
                    codepoint = rune(0x10000 + (high << 10) + low),
                })
                os.high_surrogate = 0
                os.needs_redraw   = true
            }
        } else {
            os.high_surrogate = 0
            if code_unit >= 0x20 && code_unit != 0x7F {
                os_event_push(&os.events, OS_Event{
                    kind      = .Text_Char,
                    window    = handle,
                    modifiers = w32_current_modifiers(),
                    codepoint = rune(code_unit),
                })
                os.needs_redraw = true
            }
        }

    case w32.WM_KILLFOCUS:
        if os.capture_buttons != {} {
            os.capture_buttons = {}
            w32.ReleaseCapture()
        }
        os.high_surrogate = 0
        os_event_push(&os.events, OS_Event{
            kind   = .Focus_Lost,
            window = handle,
        })
        os.needs_redraw = true

    case w32.WM_SIZE:
        width_px  := w32.GET_X_LPARAM(lparam)
        height_px := w32.GET_Y_LPARAM(lparam)

        if wparam != w32.SIZE_MINIMIZED && width_px > 0 && height_px > 0 {
            win.client_width_px  = width_px
            win.client_height_px = height_px
            win.needs_resize     = true
            os.needs_redraw      = true
        }

        win.is_minimized = wparam == w32.SIZE_MINIMIZED || width_px == 0 || height_px == 0
        if wparam == w32.SIZE_MAXIMIZED {
            win.flags += { .Maximized }
        } else if wparam == w32.SIZE_RESTORED {
            win.flags -= { .Maximized }
        }
        if win.needs_resize && os.on_live_resize != nil {
            os.on_live_resize(os.on_live_resize_data, handle)
        }

    case w32.WM_DPICHANGED:
        dpi_new      := u32(w32.LOWORD(wparam))
        win.dpi_scale = f32(dpi_new) / DPI_BASE
        os.needs_redraw = true

        rect_suggested := cast(^w32.RECT)uintptr(lparam)
        w32.SetWindowPos(
            hwnd, nil,
            rect_suggested.left,
            rect_suggested.top,
            rect_suggested.right - rect_suggested.left,
            rect_suggested.bottom - rect_suggested.top,
            w32.SWP_NOZORDER | w32.SWP_NOACTIVATE,
        )

    case w32.WM_SETCURSOR:
        if w32.LOWORD(u32(lparam)) == w32.HTCLIENT {
            w32.SetCursor(os.cursors[os.cursor])
            result = 1
        } else {
            result = w32.DefWindowProcW(hwnd, msg, wparam, lparam)
        }

    case w32.WM_PAINT:
        w32.ValidateRect(hwnd, nil)
        os.needs_redraw = true

    case w32.WM_ERASEBKGND:
        result = 1

    case WM_CUSTOM_APP_WAKE:
        os.needs_redraw = true
        result = 0

    case:
        result = w32.DefWindowProcW(hwnd, msg, wparam, lparam)
    }

    return result
}

// =================================================================================================
// Public API
// =================================================================================================

@(require_results)
os_init :: proc(os: ^OS_State) -> bool {
    assert(os != nil)
    os^ = OS_State{
        needs_redraw  = true,
        saved_context = context,
        prog_instance = cast(w32.HINSTANCE)w32.GetModuleHandleW(nil),
    }

    ok := w32.SetProcessDpiAwarenessContext(w32.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)
    if !ok {
        w32.SetProcessDpiAwarenessContext(w32.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE)
    }

    os.cursors = {
        .Arrow     = w32.LoadCursorW(nil, w32.LPCWSTR(w32._IDC_ARROW)),
        .Hand      = w32.LoadCursorW(nil, w32.LPCWSTR(w32._IDC_HAND)),
        .IBeam     = w32.LoadCursorW(nil, w32.LPCWSTR(w32._IDC_IBEAM)),
        .Resize_EW = w32.LoadCursorW(nil, w32.LPCWSTR(w32._IDC_SIZEWE)),
        .Resize_NS = w32.LoadCursorW(nil, w32.LPCWSTR(w32._IDC_SIZENS)),
    }

    window_class := w32.WNDCLASSEXW{
        cbSize        = size_of(w32.WNDCLASSEXW),
        lpfnWndProc   = w32_window_procedure,
        hInstance     = os.prog_instance,
        hCursor       = os.cursors[.Arrow],
        hbrBackground = nil,
        lpszClassName = WINDOW_CLASS_NAME,
    }
    if w32.RegisterClassExW(&window_class) == 0 {
        fmt.eprintfln("cannot register window class: %v", w32.GetLastError())
        return false
    }

    os.class_registered = true
    w32_active_os = os
    return true
}

os_set_cursor :: proc(os: ^OS_State, cursor: OS_Cursor) {
    assert(os != nil)
    if os.cursor != cursor {
        os.cursor = cursor
        w32.SetCursor(os.cursors[cursor])
    }
}

os_shutdown :: proc(os: ^OS_State) {
    assert(os != nil)
    for &slot in os.windows {
        if slot.occupied && slot.hwnd != nil {
            w32.DestroyWindow(slot.hwnd)
        }
    }
    if os.class_registered {
        w32.UnregisterClassW(WINDOW_CLASS_NAME, os.prog_instance)
        os.class_registered = false
    }
    if w32_active_os == os {
        w32_active_os = nil
    }
}

// Logical px of the primary monitor, without the taskbar.
@(require_results)
os_screen_free_size_lp :: proc() -> [2]f32 {
    work: w32.RECT
    if !w32.SystemParametersInfoW(w32.SPI_GETWORKAREA, 0, &work, 0) do return { 1280, 720 }
    dpi_scale := f32(w32.GetDpiForSystem()) / DPI_BASE
    return { f32(work.right - work.left), f32(work.bottom - work.top) } / dpi_scale
}

@(require_results)
os_window_create :: proc(os: ^OS_State, desc: OS_Window_Desc) -> (handle: OS_Window_Handle, ok: bool) {
    assert(os != nil)

    slot_index := -1
    for i in 0 ..< OS_WINDOW_CAPACITY {
        if !os.windows[i].occupied {
            slot_index = i
            break
        }
    }
    if slot_index < 0 {
        fmt.eprintfln("cannot create window: OS_WINDOW_CAPACITY (%d) reached", OS_WINDOW_CAPACITY)
        return {}, false
    }

    slot := &os.windows[slot_index]
    next_gen := slot.gen + 1
    if next_gen == 0 do next_gen = 1

    dpi       := w32.GetDpiForSystem()
    dpi_scale := f32(dpi) / DPI_BASE

    slot^ = OS_Window{
        gen         = next_gen,
        occupied    = true,
        dpi_scale   = dpi_scale,
        flags       = ({ .Custom_Title_Bar } if .Custom_Title_Bar in desc.options else {}) + ({ .Asks_To_Close } if .Asks_To_Close in desc.options else {}),
        min_size_lp = {
            desc.min_width_lp if desc.min_width_lp > 0 else OS_WINDOW_WIDTH_MIN_LP,
            desc.min_height_lp if desc.min_height_lp > 0 else OS_WINDOW_HEIGHT_MIN_LP,
        },
    }

    window_style := w32.WS_OVERLAPPEDWINDOW
    window_ex_style: w32.DWORD = 0

    size_lp := os_screen_free_size_lp() * OS_WINDOW_DEFAULT_FRACTION
    if desc.width_lp  > 0 do size_lp.x = desc.width_lp
    if desc.height_lp > 0 do size_lp.y = desc.height_lp

    rect := w32.RECT{
        left   = 0,
        top    = 0,
        right  = i32(size_lp.x * dpi_scale),
        bottom = i32(size_lp.y * dpi_scale),
    }
    // With a custom title bar the client area is the whole window.
    if .Custom_Title_Bar not_in desc.options {
        w32.AdjustWindowRectExForDpi(&rect, window_style, w32.FALSE, window_ex_style, dpi)
    }

    // Centred on the primary monitor, within its free area.
    window_w := rect.right - rect.left
    window_h := rect.bottom - rect.top
    window_x := i32(10)
    window_y := i32(10)
    work: w32.RECT
    if w32.SystemParametersInfoW(w32.SPI_GETWORKAREA, 0, &work, 0) {
        window_w = min(window_w, work.right - work.left)
        window_h = min(window_h, work.bottom - work.top)
        window_x = work.left + (work.right - work.left - window_w) / 2
        window_y = work.top + (work.bottom - work.top - window_h) / 2
    }

    title_wstr := w32.utf8_to_wstring(desc.title)
    hwnd := w32.CreateWindowExW(
        window_ex_style,
        WINDOW_CLASS_NAME, title_wstr, window_style,
        window_x, window_y, window_w, window_h,
        nil, nil, os.prog_instance, cast(w32.LPVOID)slot,
    )
    if hwnd == nil {
        slot.occupied = false
        fmt.eprintfln("cannot create window: %v", w32.GetLastError())
        return {}, false
    }

    slot.hwnd = hwnd

    client_rect: w32.RECT
    if w32.GetClientRect(hwnd, &client_rect) {
        slot.client_width_px  = client_rect.right  - client_rect.left
        slot.client_height_px = client_rect.bottom - client_rect.top
    }

    actual_dpi := w32.GetDpiForWindow(hwnd)
    if actual_dpi != 0 {
        slot.dpi_scale = f32(actual_dpi) / DPI_BASE
    }

    slot.default_imc = ImmAssociateContext(hwnd, nil)

    if .Custom_Title_Bar in desc.options {
        // 1 px of DWM frame keeps the rounded corners and the shadow.
        margins := W32_DWM_MARGINS{ cyTopHeight = 1 }
        DwmExtendFrameIntoClientArea(hwnd, &margins)
        w32.SetWindowPos(
            hwnd, nil, 0, 0, 0, 0,
            w32.SWP_NOMOVE | w32.SWP_NOSIZE | w32.SWP_NOZORDER | w32.SWP_FRAMECHANGED,
        )
        if w32.GetClientRect(hwnd, &client_rect) {
            slot.client_width_px  = client_rect.right  - client_rect.left
            slot.client_height_px = client_rect.bottom - client_rect.top
        }
    }

    return OS_Window_Handle{ index = u16(slot_index), gen = slot.gen }, true
}

os_window_destroy :: proc(os: ^OS_State, handle: OS_Window_Handle) {
    win := os_window_get(os, handle)
    if win.hwnd != nil {
        w32.DestroyWindow(win.hwnd)
    }
}

os_window_show :: proc(os: ^OS_State, handle: OS_Window_Handle) {
    win := os_window_get(os, handle)
    w32.ShowWindow(win.hwnd, w32.SW_SHOWNORMAL)
    w32.SetForegroundWindow(win.hwnd)
}

// Colours of the system title bar and window edge.
os_window_set_dark_frame :: proc(os: ^OS_State, handle: OS_Window_Handle, dark: bool) {
    DWMWA_USE_IMMERSIVE_DARK_MODE :: 20
    win   := os_window_get(os, handle)
    value := w32.TRUE if dark else w32.FALSE
    w32.DwmSetWindowAttribute(win.hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &value, size_of(value))
    if dark do win.flags += { .Dark_Frame }
    else    do win.flags -= { .Dark_Frame }
}

// The input method (IME) opens next to the caret, and is off without one or it swallows shortcuts.
os_window_set_text_input :: proc(os: ^OS_State, handle: OS_Window_Handle, active: bool, caret_px: [2]f32, caret_height_px: f32) {
    win := os_window_get(os, handle)
    if active != (.Text_Input in win.flags) {
        ImmAssociateContext(win.hwnd, win.default_imc if active else nil)
        if active do win.flags += { .Text_Input }
        else      do win.flags -= { .Text_Input }
    }
    if !active do return

    imc := ImmGetContext(win.hwnd)
    if imc == nil do return
    defer ImmReleaseContext(win.hwnd, imc)

    x := i32(caret_px.x)
    y := i32(caret_px.y)
    composition := W32_COMPOSITIONFORM{ dwStyle = W32_CFS_POINT, ptCurrentPos = { x, y } }
    candidate   := W32_CANDIDATEFORM{
        dwStyle      = W32_CFS_EXCLUDE,
        ptCurrentPos = { x, y },
        rcArea       = { x, y, x + 1, y + i32(caret_height_px) },
    }
    ImmSetCompositionWindow(imc, &composition)
    ImmSetCandidateWindow(imc, &candidate)
}

os_window_set_title :: proc(os: ^OS_State, handle: OS_Window_Handle, title: string) {
    win := os_window_get(os, handle)
    title_wstr := w32.utf8_to_wstring(title)
    w32.SetWindowTextW(win.hwnd, title_wstr)
}

// Blocks until the user has answered, so only between frames. "" = cancelled.
@(require_results)
os_file_dialog :: proc(os: ^OS_State, handle: OS_Window_Handle, kind: OS_File_Dialog, type_name, extension, path: string) -> string {
    path_wstr: [OS_PATH_MAX / 3]u16 // At most 3 bytes each in UTF-8, so the result fits
    _ = w32.utf8_to_utf16(path_wstr[:len(path_wstr) - 1], path)
    for &unit in path_wstr do if unit == '/' do unit = '\\' // The dialog does not open with a `/` in the name
    filter := fmt.tprintf("%s (*.%s)\x00*.%s\x00All files\x00*.*\x00", type_name, extension, extension)
    desc   := w32.OPENFILENAMEW{
        lStructSize = size_of(w32.OPENFILENAMEW),
        hwndOwner   = os_window_get(os, handle).hwnd,
        lpstrFilter = w32.utf8_to_wstring(filter),
        lpstrFile   = raw_data(path_wstr[:]),
        nMaxFile    = len(path_wstr),
        lpstrDefExt = w32.utf8_to_wstring(extension),
        Flags       = w32.OFN_EXPLORER | w32.OFN_NOCHANGEDIR | w32.OFN_HIDEREADONLY,
    }
    picked: w32.BOOL
    switch kind {
    case .Open:
        desc.Flags |= w32.OFN_FILEMUSTEXIST | w32.OFN_PATHMUSTEXIST
        picked      = w32.GetOpenFileNameW(&desc)
    case .Save:
        desc.Flags |= w32.OFN_OVERWRITEPROMPT
        picked      = w32.GetSaveFileNameW(&desc)
    }
    if !picked do return ""
    result, err := w32.utf16_to_utf8(path_wstr[:], context.temp_allocator)
    return result if err == nil else ""
}

os_window_minimize :: proc(os: ^OS_State, handle: OS_Window_Handle) {
    win := os_window_get(os, handle)
    w32.ShowWindow(win.hwnd, w32.SW_MINIMIZE)
}

os_window_toggle_maximize :: proc(os: ^OS_State, handle: OS_Window_Handle) {
    win := os_window_get(os, handle)
    if IsZoomed(win.hwnd) != w32.FALSE {
        w32.ShowWindow(win.hwnd, w32.SW_RESTORE)
    } else {
        w32.ShowWindow(win.hwnd, w32.SW_MAXIMIZE)
    }
}

os_window_close :: proc(os: ^OS_State, handle: OS_Window_Handle) {
    win := os_window_get(os, handle)
    w32.PostMessageW(win.hwnd, w32.WM_CLOSE, 0, 0)
}

@(require_results)
os_window_is_maximized :: proc(os: ^OS_State, handle: OS_Window_Handle) -> bool {
    win := os_window_get(os, handle)
    return .Maximized in win.flags
}

@(require_results)
os_window_native_handle :: proc(os: ^OS_State, handle: OS_Window_Handle) -> OS_Native_Window {
    win := os_window_get(os, handle)
    return OS_Native_Window{ hwnd = win.hwnd }
}

// False = `timeout_ms` passed.
@(require_results)
os_wait_events :: proc(os: ^OS_State, timeout_ms: u32 = max(u32)) -> (woken: bool) {
    _ = os
    return MsgWaitForMultipleObjectsEx(0, nil, w32.DWORD(timeout_ms), w32.QS_ALLINPUT, MWMO_INPUTAVAILABLE) != w32.WAIT_TIMEOUT
}

@(require_results)
os_process_info :: proc() -> (info: OS_Process_Info) {
    process  := w32.GetCurrentProcess()
    counters := w32.PROCESS_MEMORY_COUNTERS_EX2{ cb = size_of(w32.PROCESS_MEMORY_COUNTERS_EX2) }
    if !w32.GetProcessMemoryInfo(process, &counters.counter, counters.cb) {
        // Before Windows 10 22H2: the shorter form, without private RAM.
        counters = { cb = size_of(w32.PROCESS_MEMORY_COUNTERS_EX) }
        _ = w32.GetProcessMemoryInfo(process, &counters.counter, counters.cb)
    }
    info.committed_bytes   = u64(counters.PrivateUsage)
    info.private_ram_bytes = u64(counters.PrivateWorkingSetSize)
    _ = GetProcessHandleCount(process, &info.handle_count)
    return info
}

// Frees RAM for other programs. The memory stays ours: Windows keeps the contents and brings each page back on its
// next use.
os_release_ram_pages :: proc() {
    _ = w32.SetProcessWorkingSetSizeEx(w32.GetCurrentProcess(), max(w32.SIZE_T), max(w32.SIZE_T), 0)
}

os_wake :: proc(os: ^OS_State, handle: OS_Window_Handle){
    if os_window_handle_is_valid(os, handle) {
        win := &os.windows[handle.index]
        if win.hwnd != nil {
            w32.PostMessageW(win.hwnd, WM_CUSTOM_APP_WAKE, 0, 0)
        }
    }
}

os_pump_events :: proc(os: ^OS_State) {
    assert(os != nil)
    msg: w32.MSG
    for _ in 0 ..< WM_EVENTS_PER_FRAME_MAX {
        if !w32.PeekMessageW(&msg, nil, 0, 0, w32.PM_REMOVE) do break
        if msg.message == w32.WM_QUIT {
            os.should_quit = true
        } else {
            w32.TranslateMessage(&msg)
            w32.DispatchMessageW(&msg)
        }
    }
}

os_window_toggle_fullscreen :: proc(os: ^OS_State, handle: OS_Window_Handle) {
    win   := os_window_get(os, handle)
    style := w32.GetWindowLongW(win.hwnd, w32.GWL_STYLE)
    if .FullScreen in win.flags {
        w32.SetWindowLongW(win.hwnd, w32.GWL_STYLE, style | i32(w32.WS_OVERLAPPEDWINDOW))
        w32.SetWindowPlacement(win.hwnd, &win.saved_placement)
        w32.SetWindowPos(
            win.hwnd, nil, 0, 0, 0, 0,
            w32.SWP_NOMOVE | w32.SWP_NOSIZE | w32.SWP_NOZORDER | w32.SWP_NOOWNERZORDER | w32.SWP_FRAMECHANGED,
        )
        win.flags -= { .FullScreen }
    } else {
        win.saved_placement.length = size_of(w32.WINDOWPLACEMENT)
        mi := w32.MONITORINFO{ cbSize = size_of(w32.MONITORINFO) }
        if w32.GetWindowPlacement(win.hwnd, &win.saved_placement) &&
           w32.GetMonitorInfoW(w32.MonitorFromWindow(win.hwnd, .MONITOR_DEFAULTTOPRIMARY), &mi) {
            w32.SetWindowLongW(win.hwnd, w32.GWL_STYLE, style & ~i32(w32.WS_OVERLAPPEDWINDOW))
            w32.SetWindowPos(
                win.hwnd, w32.HWND_TOP,
                mi.rcMonitor.left, mi.rcMonitor.top,
                mi.rcMonitor.right - mi.rcMonitor.left, mi.rcMonitor.bottom - mi.rcMonitor.top,
                w32.SWP_NOOWNERZORDER | w32.SWP_FRAMECHANGED,
            )
            win.flags += { .FullScreen }
        }
    }
}

// Another program can hold the clipboard for a moment.
@(private = "file", require_results)
w32_clipboard_open :: proc(hwnd: w32.HWND) -> bool {
    for _ in 0 ..< CLIPBOARD_OPEN_TRY_MAX {
        if w32.OpenClipboard(hwnd) do return true
        w32.Sleep(2)
    }
    return false
}

@(require_results)
os_clipboard_get :: proc(
    os:        ^OS_State,
    window:    OS_Window_Handle,
    allocator := context.temp_allocator,
) -> (text: string, ok: bool) {
    win := os_window_get(os, window)
    if !w32_clipboard_open(win.hwnd) do return "", false
    defer w32.CloseClipboard()

    handle := w32.GetClipboardData(w32.CF_UNICODETEXT)
    if handle == nil do return "", false

    ptr := cast([^]u16)w32.GlobalLock(w32.HGLOBAL(handle))
    if ptr == nil do return "", false
    defer w32.GlobalUnlock(w32.HGLOBAL(handle))

    // The final zero may be missing: the block size is the real bound.
    unit_cap   := min(int(w32.GlobalSize(w32.LPVOID(handle))) / size_of(u16), CLIPBOARD_UNITS_MAX)
    unit_count := 0
    for unit_count < unit_cap && ptr[unit_count] != 0 {
        unit_count += 1
    }
    if unit_count == 0 do return "", true

    str, err := w32.utf16_to_utf8_alloc(ptr[:unit_count], allocator)
    if err != nil do return "", false
    return str, true
}

os_clipboard_set :: proc(os: ^OS_State, window: OS_Window_Handle, text: string) -> bool {
    win := os_window_get(os, window)
    if !w32_clipboard_open(win.hwnd) do return false
    defer w32.CloseClipboard()

    if !w32.EmptyClipboard() do return false

    wunits := w32.utf8_to_utf16(text, context.temp_allocator)
    byte_count := (len(wunits) + 1) * size_of(u16)
    hmem := w32.GlobalAlloc(w32.GMEM_MOVEABLE, uint(byte_count))
    if hmem == nil do return false

    dst := w32.GlobalLock(w32.HGLOBAL(hmem))
    if dst == nil {
        w32.GlobalFree(hmem)
        return false
    }
    if len(wunits) > 0 {
        mem.copy(dst, raw_data(wunits), len(wunits) * size_of(u16))
    }
    (cast([^]u16)dst)[len(wunits)] = 0
    w32.GlobalUnlock(w32.HGLOBAL(hmem))

    if w32.SetClipboardData(w32.CF_UNICODETEXT, w32.HANDLE(hmem)) == nil {
        w32.GlobalFree(hmem)
        return false
    }
    return true
}
