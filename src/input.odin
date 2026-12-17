package main

// =================================================================================================
// Platform-Independent Input & OS Event Ring
// =================================================================================================

OS_EVENT_CAPACITY :: 256 // Must be a power of 2 for bitmask ring indexing
#assert((OS_EVENT_CAPACITY & (OS_EVENT_CAPACITY - 1)) == 0)

Mouse_Button :: enum u8 {
    Left,
    Right,
    Middle,
}
Mouse_Button_Set :: bit_set[Mouse_Button; u8]

Key_Modifier :: enum u8 {
    Shift,
    Ctrl,
    Alt,
    Super,
}
Key_Modifier_Set :: bit_set[Key_Modifier; u8]

Key_Code :: enum u8 {
    None,
    Escape,
    Tab,
    Enter,
    Space,
    Backspace,
    Delete,
    Left,
    Right,
    Up,
    Down,
    Home,
    End,
    Shift,
    Ctrl,
    Alt,
    Super,
    A, B, C, D, E, F, G, H, I, J, K, L, M,
    N, O, P, Q, R, S, T, U, V, W, X, Y, Z,
    Digit_0, Digit_1, Digit_2, Digit_3, Digit_4,
    Digit_5, Digit_6, Digit_7, Digit_8, Digit_9,
}
Key_Set :: bit_set[Key_Code; u64]

OS_Event_Kind :: enum u8 {
    None,
    Mouse_Move,
    Mouse_Button,
    Mouse_Wheel,
    Key,
    Text_Char,
    Focus_Lost,
}

OS_Event :: struct {
    kind:          OS_Event_Kind,
    window_id:     Window_Id,        // Ready for multi-OS-window routing (0 = main window)
    modifiers:     Key_Modifier_Set, // Active Ctrl/Shift/Alt/Super at the moment the OS queued this event
    consumed:      bool,
    is_down:       bool,
    is_repeat:     bool,
    mouse_button:  Mouse_Button,
    key:           Key_Code,
    codepoint:     rune,
    pos_px:        [2]f32, // Window client coordinates (physical px)
    screen_pos_px: [2]f32, // Virtual desktop coordinates (for cross-window drag/dock)
    wheel_delta:   f32,    // +1.0 = one notch up, -1.0 = one notch down
}

// Fixed power-of-2 ring buffer (static allocation, ready to swap head/tail to atomics for SPSC).
OS_Event_Queue :: struct {
    items: [OS_EVENT_CAPACITY]OS_Event,
    head:  u32, // Consumer index (app thread)
    tail:  u32, // Producer index (OS message pump)
}

Input_State :: struct {
    mouse_window_id:     Window_Id,
    mouse_pos_px:        [2]f32,
    prev_mouse_pos_px:   [2]f32,
    mouse_screen_pos_px: [2]f32,
    mouse_down:          Mouse_Button_Set,
    key_down:            Key_Set,
    modifiers:           Key_Modifier_Set,
    wheel_delta:         f32,
}

os_events:   OS_Event_Queue
input_state: Input_State

os_event_push :: proc(event: OS_Event) {
    if (os_events.tail - os_events.head) >= OS_EVENT_CAPACITY {
        return // Drop newest on overflow; never panic inside the OS window procedure.
    }
    mask := u32(OS_EVENT_CAPACITY - 1)
    os_events.items[os_events.tail & mask] = event
    os_events.tail += 1
}

// Updates persistent level state from the current frame's queued OS events.
// Keeps WndProc purely a recorder and isolates state updates to the app loop.
input_begin_frame :: proc() {
    input_state.prev_mouse_pos_px = input_state.mouse_pos_px
    input_state.wheel_delta       = 0

    mask := u32(OS_EVENT_CAPACITY - 1)
    for idx := os_events.head; idx != os_events.tail; idx += 1 {
        ev := &os_events.items[idx & mask]
        switch ev.kind {
        case .None:
        case .Mouse_Move:
            input_state.mouse_window_id     = ev.window_id
            input_state.mouse_pos_px        = ev.pos_px
            input_state.mouse_screen_pos_px = ev.screen_pos_px
            input_state.modifiers           = ev.modifiers

        case .Mouse_Button:
            input_state.mouse_window_id     = ev.window_id
            input_state.mouse_pos_px        = ev.pos_px
            input_state.mouse_screen_pos_px = ev.screen_pos_px
            input_state.modifiers           = ev.modifiers
            if ev.is_down {
                input_state.mouse_down += { ev.mouse_button }
            } else {
                input_state.mouse_down -= { ev.mouse_button }
            }

        case .Mouse_Wheel:
            input_state.mouse_window_id     = ev.window_id
            input_state.mouse_pos_px        = ev.pos_px
            input_state.mouse_screen_pos_px = ev.screen_pos_px
            input_state.modifiers           = ev.modifiers
            input_state.wheel_delta        += ev.wheel_delta

        case .Key:
            input_state.modifiers = ev.modifiers
            if ev.key != .None {
                if ev.is_down {
                    input_state.key_down += { ev.key }
                } else {
                    input_state.key_down -= { ev.key }
                }
            }

        case .Text_Char:

        case .Focus_Lost:
            input_state.mouse_down = {}
            input_state.key_down   = {}
            input_state.modifiers  = {}
        }
    }
}

input_end_frame :: proc() {
    os_events.head = os_events.tail
}

@(require_results)
input_mouse_delta_px :: proc() -> [2]f32 {
    return input_state.mouse_pos_px - input_state.prev_mouse_pos_px
}

@(require_results)
input_consume_mouse_button :: proc(
    window_id: Window_Id,
    button:    Mouse_Button,
    is_down:   bool,
) -> (pos_px: [2]f32, modifiers: Key_Modifier_Set, ok: bool) {
    mask := u32(OS_EVENT_CAPACITY - 1)
    for idx := os_events.head; idx != os_events.tail; idx += 1 {
        ev := &os_events.items[idx & mask]
        if ev.consumed do continue
        if ev.kind == .Mouse_Button && ev.window_id == window_id && ev.mouse_button == button && ev.is_down == is_down {
            ev.consumed = true
            return ev.pos_px, ev.modifiers, true
        }
    }
    return {}, {}, false
}

@(require_results)
input_consume_key_press :: proc(
    key:           Key_Code,
    required_mods: Key_Modifier_Set = {},
    allow_repeat   := false,
) -> bool {
    mask := u32(OS_EVENT_CAPACITY - 1)
    for idx := os_events.head; idx != os_events.tail; idx += 1 {
        ev := &os_events.items[idx & mask]
        if ev.consumed do continue
        if ev.kind == .Key && ev.key == key && ev.is_down && ev.modifiers == required_mods && (allow_repeat || !ev.is_repeat) {
            ev.consumed = true
            return true
        }
    }
    return false
}
