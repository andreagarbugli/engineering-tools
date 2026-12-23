package framework

import "core:time"

// =================================================================================================
// Input State & OS Event Ring
// =================================================================================================

OS_EVENT_CAPACITY :: 256 // Power of 2
#assert((OS_EVENT_CAPACITY & (OS_EVENT_CAPACITY - 1)) == 0)

OS_Window_Handle :: struct {
    index: u16,
    gen:   u16, // Bumped on create and destroy; 0 = invalid
}

OS_Cursor :: enum u8 {
    Arrow,
    Hand,
    IBeam,
    Resize_EW,
    Resize_NS,
}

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
    Page_Up,
    Page_Down,
    Shift,
    Ctrl,
    Alt,
    Super,
    Plus,
    Minus,
    Slash,
    Menu, // Next to the right Ctrl: opens the context menu
    F1, F2, F3, F4, F5, F6, F7, F8,F9, F10, F11, F12,
    A, B, C, D, E, F, G, H, I, J, K, L, M,
    N, O, P, Q, R, S, T, U, V, W, X, Y, Z,
    Digit_0, Digit_1, Digit_2, Digit_3, Digit_4,
    Digit_5, Digit_6, Digit_7, Digit_8, Digit_9,
}
Key_Set :: bit_set[Key_Code; u128]

OS_Event_Kind :: enum u8 {
    None,
    Mouse_Move,
    Mouse_Button,
    Mouse_Wheel,
    Key,
    Text_Char,
    Mouse_Leave,
    Focus_Lost,
}

OS_Event :: struct {
    kind:          OS_Event_Kind,
    window:        OS_Window_Handle,
    modifiers:     Key_Modifier_Set, // When the OS queued this event
    consumed:      bool,
    is_down:       bool,
    is_repeat:     bool,
    mouse_button:  Mouse_Button,
    key:           Key_Code,
    codepoint:     rune,
    pos_px:        [2]f32, // Client area
    screen_pos_px: [2]f32, // Virtual desktop
    wheel_delta:   [2]f32, // Notches: + right, + up
    ui_target:     UI_Id,  // Box under a press, filled by ui_begin_frame
    ui_layer:      u8,     // ... and its layer
}

OS_Event_Queue :: struct {
    items: [OS_EVENT_CAPACITY]OS_Event,
    head:  u32,
    tail:  u32,
}

INPUT_DOUBLE_CLICK_MS    :: 450.0
INPUT_DOUBLE_CLICK_PX    :: 6.0

Input_State :: struct {
    mouse_window:        OS_Window_Handle,
    mouse_pos_px:        [2]f32,
    prev_mouse_pos_px:   [2]f32,
    mouse_screen_pos_px: [2]f32,
    mouse_down:          Mouse_Button_Set,
    key_down:            Key_Set,
    modifiers:           Key_Modifier_Set,
    wheel_delta:         [2]f32,
    focus_lost:          bool, // A drag in progress is cancelled

    // Multi-click: 1 = single, 2 = double, 3 = triple
    click_count:         u8,
    last_click_tick:     time.Tick,
    last_click_pos_px:   [2]f32,
    last_click_window:   OS_Window_Handle,
    has_last_click:      bool,
}

os_event_push :: proc(queue: ^OS_Event_Queue, event: OS_Event) {
    // Only the last of a run of moves matters. Merging keeps room for the button-up after a slow frame.
    if event.kind == .Mouse_Move && queue.tail != queue.head {
        last := &queue.items[(queue.tail - 1) & u32(OS_EVENT_CAPACITY - 1)]
        if last.kind == .Mouse_Move && last.window == event.window {
            last^ = event
            return
        }
    }
    if (queue.tail - queue.head) >= OS_EVENT_CAPACITY {
        return
    }
    mask := u32(OS_EVENT_CAPACITY - 1)
    queue.items[queue.tail & mask] = event
    queue.tail += 1
}

// WndProc only records; the state changes here.
input_begin_frame :: proc(input: ^Input_State, queue: ^OS_Event_Queue) {
    input.prev_mouse_pos_px = input.mouse_pos_px
    input.wheel_delta       = {}
    input.focus_lost        = false

    mask := u32(OS_EVENT_CAPACITY - 1)
    for idx := queue.head; idx != queue.tail; idx += 1 {
        ev := &queue.items[idx & mask]
        switch ev.kind {
        case .None:
        case .Mouse_Move:
            input.mouse_window        = ev.window
            input.mouse_pos_px        = ev.pos_px
            input.mouse_screen_pos_px = ev.screen_pos_px
            input.modifiers           = ev.modifiers

        case .Mouse_Button:
            input.mouse_window        = ev.window
            input.mouse_pos_px        = ev.pos_px
            input.mouse_screen_pos_px = ev.screen_pos_px
            input.modifiers           = ev.modifiers
            if ev.is_down {
                input.mouse_down += { ev.mouse_button }
                if ev.mouse_button == .Left {
                    now := time.tick_now()
                    dx  := ev.pos_px.x - input.last_click_pos_px.x
                    dy  := ev.pos_px.y - input.last_click_pos_px.y
                    within_dist := (dx * dx + dy * dy) <= (INPUT_DOUBLE_CLICK_PX * INPUT_DOUBLE_CLICK_PX)
                    within_time := input.has_last_click &&
                        time.duration_milliseconds(time.tick_diff(input.last_click_tick, now)) <= INPUT_DOUBLE_CLICK_MS
                    if within_time && within_dist && input.last_click_window == ev.window {
                        input.click_count = min(input.click_count + 1, 3)
                    } else {
                        input.click_count = 1
                    }
                    input.last_click_tick   = now
                    input.last_click_pos_px = ev.pos_px
                    input.last_click_window = ev.window
                    input.has_last_click    = true
                }
            } else {
                input.mouse_down -= { ev.mouse_button }
            }

        case .Mouse_Wheel:
            input.mouse_window        = ev.window
            input.mouse_pos_px        = ev.pos_px
            input.mouse_screen_pos_px = ev.screen_pos_px
            input.modifiers           = ev.modifiers
            input.wheel_delta        += ev.wheel_delta

        case .Key:
            input.modifiers = ev.modifiers
            if ev.key != .None {
                if ev.is_down {
                    input.key_down += { ev.key }
                } else {
                    input.key_down -= { ev.key }
                }
            }

        case .Text_Char:

        case .Mouse_Leave:
            if input.mouse_window == ev.window do input.mouse_window = {}

        case .Focus_Lost:
            input.focus_lost = true
            input.mouse_down = {}
            input.key_down   = {}
            input.modifiers  = {}
        }
    }
}

input_end_frame :: proc(queue: ^OS_Event_Queue) {
    queue.head = queue.tail
}

@(require_results)
input_mouse_delta_px :: proc(input: ^Input_State) -> [2]f32 {
    return input.mouse_pos_px - input.prev_mouse_pos_px
}

@(require_results)
input_consume_mouse_button :: proc(
    queue:   ^OS_Event_Queue,
    window:  OS_Window_Handle,
    button:  Mouse_Button,
    is_down: bool,
) -> (pos_px: [2]f32, modifiers: Key_Modifier_Set, ok: bool) {
    mask := u32(OS_EVENT_CAPACITY - 1)
    for idx := queue.head; idx != queue.tail; idx += 1 {
        ev := &queue.items[idx & mask]
        if ev.consumed do continue
        if ev.kind == .Mouse_Button && ev.window == window && ev.mouse_button == button && ev.is_down == is_down {
            ev.consumed = true
            return ev.pos_px, ev.modifiers, true
        }
    }
    return {}, {}, false
}

@(require_results)
input_consume_mouse_button_in_rect :: proc(
    queue:     ^OS_Event_Queue,
    window:    OS_Window_Handle,
    button:    Mouse_Button,
    is_down:   bool,
    min_px:    [2]f32,
    max_px:    [2]f32,
) -> (pos_px: [2]f32, modifiers: Key_Modifier_Set, ok: bool) {
    mask := u32(OS_EVENT_CAPACITY - 1)
    for idx := queue.head; idx != queue.tail; idx += 1 {
        ev := &queue.items[idx & mask]
        if ev.consumed do continue
        if ev.kind == .Mouse_Button && ev.window == window && ev.mouse_button == button && ev.is_down == is_down {
            if ev.pos_px.x >= min_px.x && ev.pos_px.x < max_px.x &&
               ev.pos_px.y >= min_px.y && ev.pos_px.y < max_px.y {
                ev.consumed = true
                return ev.pos_px, ev.modifiers, true
            }
        }
    }
    return {}, {}, false
}

// Does not consume the press (e.g. to focus a pane without taking its click).
@(require_results)
input_peek_mouse_press_in_rect :: proc(
    queue:  ^OS_Event_Queue,
    window: OS_Window_Handle,
    min_px: [2]f32,
    max_px: [2]f32,
) -> bool {
    mask := u32(OS_EVENT_CAPACITY - 1)
    for idx := queue.head; idx != queue.tail; idx += 1 {
        ev := &queue.items[idx & mask]
        if ev.consumed do continue
        if ev.kind == .Mouse_Button && ev.window == window && ev.is_down {
            if ev.pos_px.x >= min_px.x && ev.pos_px.x < max_px.x &&
               ev.pos_px.y >= min_px.y && ev.pos_px.y < max_px.y {
                return true
            }
        }
    }
    return false
}

// A popup closes on this press. One on a layer above (DevTools) is not its business.
@(require_results)
input_consume_press_outside_rect :: proc(
    queue:  ^OS_Event_Queue,
    window: OS_Window_Handle,
    rect:   UI_Rect,
    layer:  u8,
) -> bool {
    mask := u32(OS_EVENT_CAPACITY - 1)
    for idx := queue.head; idx != queue.tail; idx += 1 {
        ev := &queue.items[idx & mask]
        if ev.consumed || ev.kind != .Mouse_Button || !ev.is_down do continue
        if ev.mouse_button != .Left || ev.window != window || ev.ui_layer > layer || ui_rect_contains(rect, ev.pos_px) do continue
        ev.consumed = true
        return true
    }
    return false
}

@(require_results)
input_consume_key_press :: proc(
    queue:         ^OS_Event_Queue,
    key:           Key_Code,
    required_mods: Key_Modifier_Set = {},
    allow_repeat   := false,
) -> bool {
    mask := u32(OS_EVENT_CAPACITY - 1)
    for idx := queue.head; idx != queue.tail; idx += 1 {
        ev := &queue.items[idx & mask]
        if ev.consumed do continue
        if ev.kind == .Key && ev.key == key && ev.is_down && ev.modifiers == required_mods && (allow_repeat || !ev.is_repeat) {
            ev.consumed = true
            return true
        }
    }
    return false
}

@(require_results)
input_consume_text_char :: proc(
    queue:  ^OS_Event_Queue,
    window: OS_Window_Handle,
) -> (codepoint: rune, ok: bool) {
    mask := u32(OS_EVENT_CAPACITY - 1)
    for idx := queue.head; idx != queue.tail; idx += 1 {
        ev := &queue.items[idx & mask]
        if ev.consumed do continue
        if ev.kind == .Text_Char && ev.window == window {
            ev.consumed = true
            return ev.codepoint, true
        }
    }
    return 0, false
}
