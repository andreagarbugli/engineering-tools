package platform

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import w32 "core:sys/windows"
import "../base"

// =================================================================================================
// Win32 State
// =================================================================================================

_Native_Window :: struct {
    hwnd: w32.HWND,
}

@(private = "file")
W32_Touch_Point :: struct {
    pointer_id: u32,
    pos_px:     [2]f32,
    active:     bool,
}

_Window :: struct {
    hwnd:            w32.HWND,
    saved_placement: w32.WINDOWPLACEMENT,
    default_imc:     HIMC, // Taken off the window while no caret is active
    capture_buttons: base.Mouse_Button_Set,
    high_surrogate:  u16,
    ime_caret_x:     i32,
    ime_caret_y:     i32,
    ime_caret_h:     i32,
    ime_caret_valid: bool,
    mouse_tracked:   bool, // WM_MOUSELEAVE is armed; Windows disarms it after each one
    touches:         [2]W32_Touch_Point,
    last_pinch_dist: f32,
}

_State :: struct {
    saved_context:    runtime.Context,
    prog_instance:    w32.HINSTANCE,
    cursors:          [base.Cursor]w32.HCURSOR,
    class_registered: bool,
}

// WndProc has no user_data, so there is one global pointer.
@(private = "file")
w32_active_os: ^State

@(private = "file")
w32_rect4_contains :: proc(rect: [4]i32, x, y: i32) -> bool {
    return rect[2] > rect[0] && rect[3] > rect[1] && x >= rect[0] && x < rect[2] && y >= rect[1] && y < rect[3]
}

// =================================================================================================
// Window Procedure
// =================================================================================================

@(private = "file")
w32_find_window_by_hwnd :: proc(os: ^State, hwnd: w32.HWND) -> (win: ^Window, handle: base.Window_Handle) {
    if os == nil || hwnd == nil do return nil, {}
    for i in 0 ..< WINDOW_CAPACITY {
        slot := &os.windows[i]
        if slot.occupied && slot.hwnd == hwnd {
            return slot, base.Window_Handle{ index = u16(i), gen = slot.gen }
        }
    }
    return nil, {}
}

// As of the current message. wparam would lack Alt and Super.
@(private = "file")
w32_current_modifiers :: proc() -> base.Key_Modifier_Set {
    mods: base.Key_Modifier_Set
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
            slot := cast(^Window)cs.lpCreateParams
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
            if w32.IsZoomed(hwnd) != w32.FALSE {
                dpi       := w32.GetDpiForWindow(hwnd)
                if dpi == 0 do dpi = 96
                pad_frame := w32.GetSystemMetricsForDpi(W32_SM_CXPADDEDBORDER, dpi)
                frame_x   := w32.GetSystemMetricsForDpi(W32_SM_CXFRAME, dpi) + pad_frame
                frame_y   := w32.GetSystemMetricsForDpi(W32_SM_CYFRAME, dpi) + pad_frame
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
            border_x := max(i32(w32.GetSystemMetricsForDpi(W32_SM_CXFRAME, dpi) + w32.GetSystemMetricsForDpi(W32_SM_CXPADDEDBORDER, dpi)), 6)
            border_y := max(i32(w32.GetSystemMetricsForDpi(W32_SM_CYFRAME, dpi) + w32.GetSystemMetricsForDpi(W32_SM_CXPADDEDBORDER, dpi)), 6)
            top_grip := min(border_y, max(i32((5 * dpi + 48) / 96), 5)) // Slim, DPI-scaled so title bar buttons stay easy to click

            maximized := w32.IsZoomed(hwnd) != w32.FALSE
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
            window_toggle_maximize(os, handle)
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
        base.event_push(&os.events, base.Event{ kind = .Mouse_Leave, window = handle })
        os.needs_redraw = true

    case W32_WM_POINTERDOWN, W32_WM_POINTERUPDATE, W32_WM_POINTERUP, W32_WM_POINTERCAPTURECHANGED:
        pointer_id   := u32(wparam & 0xFFFF)
        pointer_type := w32.DWORD(0)
        if !GetPointerType(w32.UINT(pointer_id), &pointer_type) ||
           (pointer_type != W32_PT_TOUCH && pointer_type != W32_PT_PEN) {
            result = w32.DefWindowProcW(hwnd, msg, wparam, lparam)
        } else {
            p_kind    := base.Pointer_Kind.Touch if pointer_type == W32_PT_TOUCH else base.Pointer_Kind.Pen
            screen_pt := w32.POINT{ x = w32.GET_X_LPARAM(lparam), y = w32.GET_Y_LPARAM(lparam) }
            client_pt := screen_pt
            w32.ScreenToClient(hwnd, &client_pt)
            pos_px    := [2]f32{ f32(client_pt.x), f32(client_pt.y) }
            scr_px    := [2]f32{ f32(screen_pt.x), f32(screen_pt.y) }

            switch msg {
            case W32_WM_POINTERDOWN:
                if p_kind == .Touch {
                    for &tp in win.touches {
                        if !tp.active {
                            tp = { pointer_id = pointer_id, pos_px = pos_px, active = true }
                            break
                        }
                    }
                    if win.touches[0].active && win.touches[1].active {
                        diff := win.touches[1].pos_px - win.touches[0].pos_px
                        win.last_pinch_dist = math.sqrt(diff.x * diff.x + diff.y * diff.y)
                    }
                }
                base.event_push(&os.events, base.Event{
                    kind          = .Mouse_Button,
                    window        = handle,
                    pointer_kind  = p_kind,
                    pointer_id    = pointer_id,
                    modifiers     = w32_current_modifiers(),
                    is_down       = true,
                    mouse_button  = .Left,
                    pos_px        = pos_px,
                    screen_pos_px = scr_px,
                })

            case W32_WM_POINTERUPDATE:
                if p_kind == .Touch {
                    for &tp in win.touches {
                        if tp.active && tp.pointer_id == pointer_id {
                            tp.pos_px = pos_px
                            break
                        }
                    }
                    if win.touches[0].active && win.touches[1].active {
                        diff := win.touches[1].pos_px - win.touches[0].pos_px
                        dist := math.sqrt(diff.x * diff.x + diff.y * diff.y)
                        if win.last_pinch_dist > 4.0 && dist > 4.0 {
                            mid := (win.touches[0].pos_px + win.touches[1].pos_px) * 0.5
                            base.event_push(&os.events, base.Event{
                                kind         = .Pinch,
                                window       = handle,
                                pointer_kind = .Touch,
                                pos_px       = mid,
                                pinch_scale  = dist / win.last_pinch_dist,
                            })
                        }
                        win.last_pinch_dist = dist
                    }
                }
                base.event_push(&os.events, base.Event{
                    kind          = .Mouse_Move,
                    window        = handle,
                    pointer_kind  = p_kind,
                    pointer_id    = pointer_id,
                    modifiers     = w32_current_modifiers(),
                    pos_px        = pos_px,
                    screen_pos_px = scr_px,
                })

            case W32_WM_POINTERUP, W32_WM_POINTERCAPTURECHANGED:
                if p_kind == .Touch {
                    for &tp in win.touches {
                        if tp.active && tp.pointer_id == pointer_id do tp.active = false
                    }
                    win.last_pinch_dist = 0
                }
                base.event_push(&os.events, base.Event{
                    kind          = .Mouse_Button,
                    window        = handle,
                    pointer_kind  = p_kind,
                    pointer_id    = pointer_id,
                    modifiers     = w32_current_modifiers(),
                    is_down       = false,
                    mouse_button  = .Left,
                    pos_px        = pos_px,
                    screen_pos_px = scr_px,
                })
            }
            os.needs_redraw = true
        }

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

        base.event_push(&os.events, base.Event{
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
        button: base.Mouse_Button
        switch msg {
        case w32.WM_LBUTTONDOWN, w32.WM_LBUTTONUP: button = .Left
        case w32.WM_RBUTTONDOWN, w32.WM_RBUTTONUP: button = .Right
        case w32.WM_MBUTTONDOWN, w32.WM_MBUTTONUP: button = .Middle
        }
        is_down := msg == w32.WM_LBUTTONDOWN || msg == w32.WM_RBUTTONDOWN || msg == w32.WM_MBUTTONDOWN

        if is_down {
            if win.capture_buttons == {} {
                w32.SetCapture(hwnd)
            }
            win.capture_buttons += { button }
        } else {
            win.capture_buttons -= { button }
            if win.capture_buttons == {} {
                w32.ReleaseCapture()
            }
        }

        client_x_px := w32.GET_X_LPARAM(lparam)
        client_y_px := w32.GET_Y_LPARAM(lparam)
        screen_pt   := w32.POINT{ x = client_x_px, y = client_y_px }
        w32.ClientToScreen(hwnd, &screen_pt)

        base.event_push(&os.events, base.Event{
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
        base.event_push(&os.events, base.Event{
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
            base.event_push(&os.events, base.Event{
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
            win.high_surrogate = code_unit
        } else if code_unit >= 0xDC00 && code_unit <= 0xDFFF {
            if win.high_surrogate != 0 {
                high := u32(win.high_surrogate - 0xD800)
                low  := u32(code_unit - 0xDC00)
                base.event_push(&os.events, base.Event{
                    kind      = .Text_Char,
                    window    = handle,
                    modifiers = w32_current_modifiers(),
                    codepoint = rune(0x10000 + (high << 10) + low),
                })
                win.high_surrogate = 0
                os.needs_redraw    = true
            }
        } else {
            win.high_surrogate = 0
            if code_unit >= 0x20 && code_unit != 0x7F {
                base.event_push(&os.events, base.Event{
                    kind      = .Text_Char,
                    window    = handle,
                    modifiers = w32_current_modifiers(),
                    codepoint = rune(code_unit),
                })
                os.needs_redraw = true
            }
        }

    case w32.WM_CAPTURECHANGED:
        win.capture_buttons = {}
        result = w32.DefWindowProcW(hwnd, msg, wparam, lparam)

    case w32.WM_KILLFOCUS:
        if win.capture_buttons != {} {
            win.capture_buttons = {}
            w32.ReleaseCapture()
        }
        win.high_surrogate  = 0
        win.touches         = {}
        win.last_pinch_dist = 0
        base.event_push(&os.events, base.Event{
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
init :: proc(os: ^State) -> bool {
    assert(os != nil)
    os^ = State{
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

set_cursor :: proc(os: ^State, cursor: base.Cursor) {
    assert(os != nil)
    if os.cursor != cursor {
        os.cursor = cursor
        w32.SetCursor(os.cursors[cursor])
    }
}

shutdown :: proc(os: ^State) {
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
screen_free_size_lp :: proc() -> [2]f32 {
    work: w32.RECT
    if !w32.SystemParametersInfoW(w32.SPI_GETWORKAREA, 0, &work, 0) do return { 1280, 720 }
    dpi_scale := f32(w32.GetDpiForSystem()) / DPI_BASE
    return { f32(work.right - work.left), f32(work.bottom - work.top) } / dpi_scale
}

@(require_results)
window_create :: proc(os: ^State, desc: Window_Desc) -> (handle: base.Window_Handle, ok: bool) {
    assert(os != nil)

    slot_index := -1
    for i in 0 ..< WINDOW_CAPACITY {
        if !os.windows[i].occupied {
            slot_index = i
            break
        }
    }
    if slot_index < 0 {
        fmt.eprintfln("cannot create window: WINDOW_CAPACITY (%d) reached", WINDOW_CAPACITY)
        return {}, false
    }

    slot := &os.windows[slot_index]
    next_gen := slot.gen + 1
    if next_gen == 0 do next_gen = 1

    dpi       := w32.GetDpiForSystem()
    dpi_scale := f32(dpi) / DPI_BASE

    slot^ = Window{
        gen         = next_gen,
        occupied    = true,
        dpi_scale   = dpi_scale,
        flags       = ({ .Custom_Title_Bar } if .Custom_Title_Bar in desc.options else {}) + ({ .Asks_To_Close } if .Asks_To_Close in desc.options else {}),
        min_size_lp = {
            desc.min_width_lp if desc.min_width_lp > 0 else WINDOW_WIDTH_MIN_LP,
            desc.min_height_lp if desc.min_height_lp > 0 else WINDOW_HEIGHT_MIN_LP,
        },
    }

    window_style := w32.WS_OVERLAPPEDWINDOW
    window_ex_style: w32.DWORD = 0

    size_lp := screen_free_size_lp() * WINDOW_DEFAULT_FRACTION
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
        margins := w32.MARGINS{ cyTopHeight = 1 }
        w32.DwmExtendFrameIntoClientArea(hwnd, &margins)
        w32.SetWindowPos(
            hwnd, nil, 0, 0, 0, 0,
            w32.SWP_NOMOVE | w32.SWP_NOSIZE | w32.SWP_NOZORDER | w32.SWP_FRAMECHANGED,
        )
        if w32.GetClientRect(hwnd, &client_rect) {
            slot.client_width_px  = client_rect.right  - client_rect.left
            slot.client_height_px = client_rect.bottom - client_rect.top
        }
    }

    return base.Window_Handle{ index = u16(slot_index), gen = slot.gen }, true
}

window_destroy :: proc(os: ^State, handle: base.Window_Handle) {
    win := window_get(os, handle)
    if win.hwnd != nil {
        w32.DestroyWindow(win.hwnd)
    }
}

window_show :: proc(os: ^State, handle: base.Window_Handle) {
    win := window_get(os, handle)
    w32.ShowWindow(win.hwnd, w32.SW_SHOWNORMAL)
    w32.SetForegroundWindow(win.hwnd)
}

// Colours of the system title bar and window edge.
window_set_dark_frame :: proc(os: ^State, handle: base.Window_Handle, dark: bool) {
    DWMWA_USE_IMMERSIVE_DARK_MODE :: 20
    win   := window_get(os, handle)
    value := w32.TRUE if dark else w32.FALSE
    w32.DwmSetWindowAttribute(win.hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &value, size_of(value))
    if dark do win.flags += { .Dark_Frame }
    else    do win.flags -= { .Dark_Frame }
}

// The input method (IME) opens next to the caret, and is off without one or it swallows shortcuts.
window_set_text_input :: proc(os: ^State, handle: base.Window_Handle, active: bool, caret_px: [2]f32, caret_height_px: f32) {
    win := window_get(os, handle)
    if active != (.Text_Input in win.flags) {
        ImmAssociateContext(win.hwnd, win.default_imc if active else nil)
        if active do win.flags += { .Text_Input }
        else      do win.flags -= { .Text_Input }
        win.ime_caret_valid = false
    }
    if !active do return

    x := i32(caret_px.x)
    y := i32(caret_px.y)
    h := i32(caret_height_px)
    if win.ime_caret_valid && win.ime_caret_x == x && win.ime_caret_y == y && win.ime_caret_h == h {
        return
    }
    win.ime_caret_x     = x
    win.ime_caret_y     = y
    win.ime_caret_h     = h
    win.ime_caret_valid = true

    imc := ImmGetContext(win.hwnd)
    if imc == nil do return
    defer ImmReleaseContext(win.hwnd, imc)

    composition := W32_COMPOSITIONFORM{ dwStyle = W32_CFS_POINT, ptCurrentPos = { x, y } }
    candidate   := W32_CANDIDATEFORM{
        dwStyle      = W32_CFS_EXCLUDE,
        ptCurrentPos = { x, y },
        rcArea       = { x, y, x + 1, y + h },
    }
    ImmSetCompositionWindow(imc, &composition)
    ImmSetCandidateWindow(imc, &candidate)
}

window_set_title :: proc(os: ^State, handle: base.Window_Handle, title: string) {
    win := window_get(os, handle)
    title_wstr := w32.utf8_to_wstring(title)
    w32.SetWindowTextW(win.hwnd, title_wstr)
}

// Blocks until the user has answered, so only between frames. "" = cancelled.
@(require_results)
file_dialog :: proc(os: ^State, handle: base.Window_Handle, kind: File_Dialog, type_name, extension, path: string) -> string {
    path_wstr: [PATH_MAX / 3]u16 // At most 3 bytes each in UTF-8, so the result fits
    _ = w32.utf8_to_utf16(path_wstr[:len(path_wstr) - 1], path)
    for &unit in path_wstr do if unit == '/' do unit = '\\' // The dialog does not open with a `/` in the name
    filter := fmt.tprintf("%s (*.%s)\x00*.%s\x00All files\x00*.*\x00", type_name, extension, extension)
    desc   := w32.OPENFILENAMEW{
        lStructSize = size_of(w32.OPENFILENAMEW),
        hwndOwner   = window_get(os, handle).hwnd,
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

window_minimize :: proc(os: ^State, handle: base.Window_Handle) {
    win := window_get(os, handle)
    w32.ShowWindow(win.hwnd, w32.SW_MINIMIZE)
}

window_toggle_maximize :: proc(os: ^State, handle: base.Window_Handle) {
    win := window_get(os, handle)
    if w32.IsZoomed(win.hwnd) != w32.FALSE {
        w32.ShowWindow(win.hwnd, w32.SW_RESTORE)
    } else {
        w32.ShowWindow(win.hwnd, w32.SW_MAXIMIZE)
    }
}

window_close :: proc(os: ^State, handle: base.Window_Handle) {
    win := window_get(os, handle)
    w32.PostMessageW(win.hwnd, w32.WM_CLOSE, 0, 0)
}

@(require_results)
window_is_maximized :: proc(os: ^State, handle: base.Window_Handle) -> bool {
    win := window_get(os, handle)
    return .Maximized in win.flags
}

@(require_results)
window_native_handle :: proc(os: ^State, handle: base.Window_Handle) -> Native_Window {
    win := window_get(os, handle)
    return Native_Window{ hwnd = win.hwnd }
}

// False = `timeout_ms` passed.
@(require_results)
wait_events :: proc(os: ^State, timeout_ms: u32 = max(u32)) -> (woken: bool) {
    _ = os
    return MsgWaitForMultipleObjectsEx(0, nil, w32.DWORD(timeout_ms), w32.QS_ALLINPUT, MWMO_INPUTAVAILABLE) != w32.WAIT_TIMEOUT
}

@(require_results)
process_info :: proc() -> (info: Process_Info) {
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
release_ram_pages :: proc() {
    _ = w32.SetProcessWorkingSetSizeEx(w32.GetCurrentProcess(), max(w32.SIZE_T), max(w32.SIZE_T), 0)
}

wake :: proc(os: ^State, handle: base.Window_Handle){
    if window_handle_is_valid(os, handle) {
        win := &os.windows[handle.index]
        if win.hwnd != nil {
            w32.PostMessageW(win.hwnd, WM_CUSTOM_APP_WAKE, 0, 0)
        }
    }
}

pump_events :: proc(os: ^State) {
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

window_toggle_fullscreen :: proc(os: ^State, handle: base.Window_Handle) {
    win   := window_get(os, handle)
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
clipboard_get :: proc(
    os:        ^State,
    window:    base.Window_Handle,
    allocator := context.temp_allocator,
) -> (text: string, ok: bool) {
    win := window_get(os, window)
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

clipboard_set :: proc(os: ^State, window: base.Window_Handle, text: string) -> bool {
    win := window_get(os, window)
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
