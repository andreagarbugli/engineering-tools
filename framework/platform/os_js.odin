#+build js
package platform

import "base:runtime"
import "core:math"
import "core:mem"
import "core:strings"
import "core:sys/wasm/js"
import "../base"

// =================================================================================================
// Web (Browser DOM + Pointer/Touch/Keyboard) Platform Backend
// =================================================================================================

JS_CANVAS_ID_DEFAULT :: "canvas"

_Native_Window :: struct {
    canvas_id: string,
}

@(private = "file")
JS_Touch_Point :: struct {
    pointer_id: u32,
    pos_px:     [2]f32,
    active:     bool,
}

_Window :: struct {
    canvas_id:     string,
    touches:       [2]JS_Touch_Point,
    last_pinch_d:  f32,
    listeners_set: bool,
}

_State :: struct {
    saved_context: runtime.Context,
    clipboard_buf: [dynamic]u8,
}

@(private = "file")
js_key_from_code :: proc(code: string) -> base.Key_Code {
    switch code {
    case "Escape":       return .Escape
    case "Tab":          return .Tab
    case "Enter", "NumpadEnter": return .Enter
    case "Space":        return .Space
    case "Backspace":    return .Backspace
    case "Delete":       return .Delete
    case "ArrowLeft":    return .Left
    case "ArrowRight":   return .Right
    case "ArrowUp":      return .Up
    case "ArrowDown":    return .Down
    case "Home":         return .Home
    case "End":          return .End
    case "PageUp":       return .Page_Up
    case "PageDown":     return .Page_Down
    case "ShiftLeft", "ShiftRight":     return .Shift
    case "ControlLeft", "ControlRight": return .Ctrl
    case "AltLeft", "AltRight":         return .Alt
    case "MetaLeft", "MetaRight":       return .Super
    case "ContextMenu":  return .Menu
    case "Equal", "NumpadAdd":          return .Plus
    case "Minus", "NumpadSubtract":     return .Minus
    case "Slash", "NumpadDivide":       return .Slash
    case "F1":  return .F1
    case "F2":  return .F2
    case "F3":  return .F3
    case "F4":  return .F4
    case "F5":  return .F5
    case "F6":  return .F6
    case "F7":  return .F7
    case "F8":  return .F8
    case "F9":  return .F9
    case "F10": return .F10
    case "F11": return .F11
    case "F12": return .F12
    case "KeyA": return .A; case "KeyB": return .B; case "KeyC": return .C; case "KeyD": return .D
    case "KeyE": return .E; case "KeyF": return .F; case "KeyG": return .G; case "KeyH": return .H
    case "KeyI": return .I; case "KeyJ": return .J; case "KeyK": return .K; case "KeyL": return .L
    case "KeyM": return .M; case "KeyN": return .N; case "KeyO": return .O; case "KeyP": return .P
    case "KeyQ": return .Q; case "KeyR": return .R; case "KeyS": return .S; case "KeyT": return .T
    case "KeyU": return .U; case "KeyV": return .V; case "KeyW": return .W; case "KeyX": return .X
    case "KeyY": return .Y; case "KeyZ": return .Z
    case "Digit0", "Numpad0": return .Digit_0
    case "Digit1", "Numpad1": return .Digit_1
    case "Digit2", "Numpad2": return .Digit_2
    case "Digit3", "Numpad3": return .Digit_3
    case "Digit4", "Numpad4": return .Digit_4
    case "Digit5", "Numpad5": return .Digit_5
    case "Digit6", "Numpad6": return .Digit_6
    case "Digit7", "Numpad7": return .Digit_7
    case "Digit8", "Numpad8": return .Digit_8
    case "Digit9", "Numpad9": return .Digit_9
    }
    return .None
}

@(private = "file")
js_pointer_kind :: proc(pt: js.Pointer_Type) -> base.Pointer_Kind {
    switch pt {
    case .Mouse: return .Mouse
    case .Touch: return .Touch
    case .Pen:   return .Pen
    }
    return .Mouse
}

@(private = "file")
js_mouse_button :: proc(btn: i16) -> (base.Mouse_Button, bool) {
    switch btn {
    case 0: return .Left,   true
    case 1: return .Middle, true
    case 2: return .Right,  true
    }
    return .Left, false
}

@(private = "file")
js_sync_canvas_size :: proc(os: ^State, win: ^Window) {
    dpr := f32(js.device_pixel_ratio())
    if !(dpr > 0) do dpr = 1.0
    rect := js.get_bounding_client_rect(win.canvas_id)
    if rect.width <= 0 || rect.height <= 0 {
        rect = js.window_get_rect()
    }
    w_px := max(i32(math.round(f32(rect.width) * dpr)), 1)
    h_px := max(i32(math.round(f32(rect.height) * dpr)), 1)
    if w_px != win.client_width_px || h_px != win.client_height_px || abs(dpr - win.dpi_scale) > 0.001 {
        win.client_width_px  = w_px
        win.client_height_px = h_px
        win.dpi_scale        = dpr
        win.needs_resize     = true
        os.needs_redraw      = true
        js.set_element_key_f64(win.canvas_id, "width", f64(w_px))
        js.set_element_key_f64(win.canvas_id, "height", f64(h_px))
    }
}

@(private = "file")
js_primary_window :: proc(os: ^State) -> (win: ^Window, handle: base.Window_Handle) {
    if os == nil do return nil, {}
    for i in 0 ..< WINDOW_CAPACITY {
        if os.windows[i].occupied {
            return &os.windows[i], base.Window_Handle{ index = u16(i), gen = os.windows[i].gen }
        }
    }
    return nil, {}
}

@(private = "file")
js_on_event :: proc(e: js.Event) {
    os := cast(^State)e.user_data
    if os == nil do return
    context = os.saved_context
    win, handle := js_primary_window(os)
    if win == nil do return

    dpr := win.dpi_scale if win.dpi_scale > 0 else 1.0

    #partial switch e.kind {
    case .Resize:
        js_sync_canvas_size(os, win)

    case .Visibility_Change:
        win.is_minimized = !e.visibility_change.is_visible
        if !win.is_minimized do os.needs_redraw = true

    case .Blur:
        base.event_push(&os.events, { kind = .Focus_Lost, window = handle })
        win.touches = {}
        win.last_pinch_d = 0
        os.needs_redraw = true

    case .Context_Menu:
        js.event_prevent_default()

    case .Pointer_Move:
        pos  := [2]f32{ f32(e.mouse.offset.x) * dpr, f32(e.mouse.offset.y) * dpr }
        kind := js_pointer_kind(e.mouse.pointer.pointer_type)
        pid  := u32(max(e.mouse.pointer.pointer_id, 0))

        // Two-finger touch pinch synthesis.
        if kind == .Touch {
            for &tp in win.touches {
                if tp.active && tp.pointer_id == pid {
                    tp.pos_px = pos
                    break
                }
            }
            if win.touches[0].active && win.touches[1].active {
                diff := win.touches[1].pos_px - win.touches[0].pos_px
                dist := math.sqrt(diff.x * diff.x + diff.y * diff.y)
                if win.last_pinch_d > 4.0 && dist > 4.0 {
                    mid := (win.touches[0].pos_px + win.touches[1].pos_px) * 0.5
                    base.event_push(&os.events, {
                        kind         = .Pinch,
                        window       = handle,
                        pointer_kind = .Touch,
                        pos_px       = mid,
                        pinch_scale  = dist / win.last_pinch_d,
                    })
                }
                win.last_pinch_d = dist
            }
        }

        base.event_push(&os.events, {
            kind         = .Mouse_Move,
            window       = handle,
            pointer_kind = kind,
            pointer_id   = pid,
            pos_px       = pos,
        })
        os.needs_redraw = true

    case .Pointer_Down, .Pointer_Up, .Pointer_Cancel:
        is_down := e.kind == .Pointer_Down
        pos     := [2]f32{ f32(e.mouse.offset.x) * dpr, f32(e.mouse.offset.y) * dpr }
        kind    := js_pointer_kind(e.mouse.pointer.pointer_type)
        pid     := u32(max(e.mouse.pointer.pointer_id, 0))

        if kind == .Touch {
            if is_down {
                for &tp in win.touches {
                    if !tp.active {
                        tp = { pointer_id = pid, pos_px = pos, active = true }
                        break
                    }
                }
                if win.touches[0].active && win.touches[1].active {
                    diff := win.touches[1].pos_px - win.touches[0].pos_px
                    win.last_pinch_d = math.sqrt(diff.x * diff.x + diff.y * diff.y)
                }
            } else {
                for &tp in win.touches {
                    if tp.active && tp.pointer_id == pid do tp.active = false
                }
                win.last_pinch_d = 0
            }
        }

        btn, ok := js_mouse_button(e.mouse.button)
        if !ok && kind == .Touch do btn, ok = .Left, true
        if ok {
            mods: base.Key_Modifier_Set
            if e.mouse.shift do mods += { .Shift }
            if e.mouse.ctrl  do mods += { .Ctrl }
            if e.mouse.alt   do mods += { .Alt }
            if e.mouse.meta  do mods += { .Super }
            base.event_push(&os.events, {
                kind         = .Mouse_Button,
                window       = handle,
                pointer_kind = kind,
                pointer_id   = pid,
                mouse_button = btn,
                is_down      = is_down,
                modifiers    = mods,
                pos_px       = pos,
            })
            os.needs_redraw = true
        }

    case .Pointer_Leave:
        base.event_push(&os.events, { kind = .Mouse_Leave, window = handle })
        os.needs_redraw = true

    case .Wheel:
        js.event_prevent_default()
        // Browser trackpad pinch arrives as ctrlKey + wheel.
        scale := f32(1.0)
        switch e.wheel.delta_mode {
        case .Pixel: scale = 1.0 / 100.0
        case .Line:  scale = 1.0 / 3.0
        case .Page:  scale = 1.0
        }
        dx := -f32(e.wheel.delta.x) * scale
        dy := -f32(e.wheel.delta.y) * scale
        base.event_push(&os.events, {
            kind        = .Mouse_Wheel,
            window      = handle,
            wheel_delta = { dx, dy },
        })
        os.needs_redraw = true

    case .Key_Down, .Key_Up:
        is_down := e.kind == .Key_Down
        key     := js_key_from_code(e.key.code)
        mods: base.Key_Modifier_Set
        if e.key.shift do mods += { .Shift }
        if e.key.ctrl  do mods += { .Ctrl }
        if e.key.alt   do mods += { .Alt }
        if e.key.meta  do mods += { .Super }

        if key == .Tab || key == .Backspace || key == .Space || key == .Up || key == .Down {
            // Prevent browser page navigation/scrolling when interacting with the canvas.
            if key == .Tab do js.event_prevent_default()
        }

        if key != .None {
            base.event_push(&os.events, {
                kind      = .Key,
                window    = handle,
                key       = key,
                modifiers = mods,
                is_down   = is_down,
                is_repeat = e.key.repeat,
            })
        }
        if is_down && !e.key.ctrl && !e.key.alt && !e.key.meta && e.key.char >= 0x20 && e.key.char != 0x7F {
            base.event_push(&os.events, {
                kind      = .Text_Char,
                window    = handle,
                codepoint = e.key.char,
            })
        }
        os.needs_redraw = true
    }
}

@(require_results)
init :: proc(os: ^State) -> bool {
    assert(os != nil)
    os^ = { saved_context = context }
    return true
}

shutdown :: proc(os: ^State) {
    assert(os != nil)
    delete(os.clipboard_buf)
    os^ = {}
}

set_cursor :: proc(os: ^State, cursor: base.Cursor) {
    assert(os != nil)
    if os.cursor == cursor do return
    os.cursor = cursor
    win, _ := js_primary_window(os)
    if win == nil do return
    css := "default"
    switch cursor {
    case .Arrow:     css = "default"
    case .Hand:      css = "pointer"
    case .IBeam:     css = "text"
    case .Resize_EW: css = "ew-resize"
    case .Resize_NS: css = "ns-resize"
    }
    js.set_element_style(win.canvas_id, "cursor", css)
}

@(require_results)
screen_free_size_lp :: proc() -> [2]f32 {
    rect := js.window_get_rect()
    if rect.width > 0 && rect.height > 0 {
        return { f32(rect.width), f32(rect.height) }
    }
    return { 1280, 720 }
}

@(require_results)
window_create :: proc(os: ^State, desc: Window_Desc) -> (handle: base.Window_Handle, ok: bool) {
    assert(os != nil)
    slot_idx := -1
    for i in 0 ..< WINDOW_CAPACITY {
        if !os.windows[i].occupied {
            slot_idx = i
            break
        }
    }
    if slot_idx < 0 do return {}, false

    win := &os.windows[slot_idx]
    next_gen := win.gen + 1
    if next_gen == 0 do next_gen = 1

    win^ = Window{
        gen         = next_gen,
        occupied    = true,
        dpi_scale   = 1.0,
        min_size_lp = {
            desc.min_width_lp if desc.min_width_lp > 0 else WINDOW_WIDTH_MIN_LP,
            desc.min_height_lp if desc.min_height_lp > 0 else WINDOW_HEIGHT_MIN_LP,
        },
        canvas_id   = JS_CANVAS_ID_DEFAULT,
    }

    if len(desc.title) > 0 do js.set_document_title(desc.title)
    js_sync_canvas_size(os, win)

    // Register canvas + window DOM listeners once.
    _ = js.add_event_listener(win.canvas_id, .Pointer_Move,   os, js_on_event)
    _ = js.add_event_listener(win.canvas_id, .Pointer_Down,   os, js_on_event)
    _ = js.add_event_listener(win.canvas_id, .Pointer_Up,     os, js_on_event)
    _ = js.add_event_listener(win.canvas_id, .Pointer_Cancel, os, js_on_event)
    _ = js.add_event_listener(win.canvas_id, .Pointer_Leave,  os, js_on_event)
    _ = js.add_event_listener(win.canvas_id, .Wheel,          os, js_on_event)
    _ = js.add_event_listener(win.canvas_id, .Context_Menu,   os, js_on_event)
    _ = js.add_window_event_listener(.Key_Down,               os, js_on_event)
    _ = js.add_window_event_listener(.Key_Up,                 os, js_on_event)
    _ = js.add_window_event_listener(.Resize,                 os, js_on_event)
    _ = js.add_window_event_listener(.Blur,                   os, js_on_event)
    _ = js.add_document_event_listener(.Visibility_Change,    os, js_on_event)
    win.listeners_set = true

    return base.Window_Handle{ index = u16(slot_idx), gen = win.gen }, true
}

window_destroy :: proc(os: ^State, handle: base.Window_Handle) {
    win := window_get(os, handle)
    win.occupied = false
}

window_show :: proc(os: ^State, handle: base.Window_Handle) {
    _ = os; _ = handle
}

window_set_dark_frame :: proc(os: ^State, handle: base.Window_Handle, dark: bool) {
    win := window_get(os, handle)
    if dark do win.flags += { .Dark_Frame }
    else    do win.flags -= { .Dark_Frame }
}

window_set_text_input :: proc(os: ^State, handle: base.Window_Handle, active: bool, caret_px: [2]f32, caret_height_px: f32) {
    win := window_get(os, handle)
    _ = caret_px; _ = caret_height_px
    if active do win.flags += { .Text_Input }
    else      do win.flags -= { .Text_Input }
}

window_set_title :: proc(os: ^State, handle: base.Window_Handle, title: string) {
    _ = window_get(os, handle)
    js.set_document_title(title)
}

@(require_results)
file_dialog :: proc(os: ^State, handle: base.Window_Handle, kind: File_Dialog, type_name, extension, path: string) -> string {
    _ = os; _ = handle; _ = kind; _ = type_name; _ = extension; _ = path
    return "" // Browser file picker is asynchronous (<input type="file"> / File System Access API)
}

window_minimize         :: proc(os: ^State, handle: base.Window_Handle) { _ = os; _ = handle }
window_toggle_maximize  :: proc(os: ^State, handle: base.Window_Handle) { _ = os; _ = handle }
window_toggle_fullscreen :: proc(os: ^State, handle: base.Window_Handle) { _ = os; _ = handle }
window_close            :: proc(os: ^State, handle: base.Window_Handle) { os.should_quit = true; _ = handle }

@(require_results)
window_is_maximized :: proc(os: ^State, handle: base.Window_Handle) -> bool {
    _ = os; _ = handle
    return false
}

@(require_results)
window_native_handle :: proc(os: ^State, handle: base.Window_Handle) -> Native_Window {
    win := window_get(os, handle)
    return Native_Window{ canvas_id = win.canvas_id }
}

// Browser owns the event loop via requestAnimationFrame; wait/pump never block.
@(require_results)
wait_events :: proc(os: ^State, timeout_ms: u32 = max(u32)) -> bool {
    _ = os; _ = timeout_ms
    return true
}

pump_events :: proc(os: ^State) {
    win, _ := js_primary_window(os)
    if win != nil do js_sync_canvas_size(os, win)
}

wake :: proc(os: ^State, handle: base.Window_Handle) {
    _ = handle
    if os != nil do os.needs_redraw = true
}

@(require_results)
process_info :: proc() -> Process_Info {
    return {}
}

release_ram_pages :: proc() {}

// In-app clipboard fallback on Web (async Navigator.clipboard bridges cleanly via paste events).
@(require_results)
clipboard_get :: proc(os: ^State, window: base.Window_Handle, allocator := context.temp_allocator) -> (string, bool) {
    _ = window
    if os == nil || len(os.clipboard_buf) == 0 do return "", false
    return strings.clone(string(os.clipboard_buf[:]), allocator), true
}

clipboard_set :: proc(os: ^State, window: base.Window_Handle, text: string) -> bool {
    _ = window
    if os == nil do return false
    clear(&os.clipboard_buf)
    append(&os.clipboard_buf, ..transmute([]u8)text)
    return true
}

_ :: mem
