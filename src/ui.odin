package main

import "core:strings"

// =================================================================================================
// Immediate-Mode UI Core: IDs, Hot / Active / Focus Signals, and First Interactive Widgets
// =================================================================================================

UI_Id :: distinct u64
UI_ID_NONE :: UI_Id(0)

UI_Rect :: struct {
    x_px:      f32,
    y_px:      f32,
    width_px:  f32,
    height_px: f32,
}

UI_Signal :: struct {
    hovered: bool,
    active:  bool,
    pressed: bool,
    clicked: bool,
    focused: bool,
}

UI_Button_Style :: enum u8 {
    Default,
    Primary,
}

UI_State :: struct {
    window:            OS_Window_Handle,
    input:             ^Input_State,
    events:            ^OS_Event_Queue,
    dpi_scale:         f32,
    is_dark_theme:     bool,

    hot_id:            UI_Id,
    active_id:         UI_Id,
    focus_id:          UI_Id,
    frame_start_focus: UI_Id,

    // Single-pass Tab / Shift+Tab focus traversal (zero retained widget array)
    focus_step:        i8, // +1 = Tab, -1 = Shift+Tab
    focus_next_widget: bool,
    first_focus_id:    UI_Id,
    last_focus_id:     UI_Id,
    prev_focus_id:     UI_Id,
}

@(require_results)
ui_id_from_string :: proc(text: string) -> UI_Id {
    // "Label###stable_id" hashes only "stable_id" so focus/active survive label text changes.
    hash_str := text
    if idx := strings.index(text, "###"); idx >= 0 {
        hash_str = text[idx + 3:]
    }
    // FNV-1a 64-bit
    hash: u64 = 0xcbf29ce484222325
    for i in 0 ..< len(hash_str) {
        hash ~= u64(hash_str[i])
        hash *= 0x100000001b3
    }
    return UI_Id(hash != 0 ? hash : 1)
}

@(require_results)
ui_display_label :: proc(text: string) -> string {
    if idx := strings.index(text, "##"); idx >= 0 {
        return text[:idx]
    }
    return text
}

@(require_results)
ui_rect_contains :: proc(rect: UI_Rect, pos_px: [2]f32) -> bool {
    return pos_px.x >= rect.x_px && pos_px.x < rect.x_px + rect.width_px &&
           pos_px.y >= rect.y_px && pos_px.y < rect.y_px + rect.height_px
}

ui_begin_frame :: proc(
    ui:        ^UI_State,
    window:    OS_Window_Handle,
    input:     ^Input_State,
    events:    ^OS_Event_Queue,
    dpi_scale: f32,
) {
    assert(ui != nil)
    assert(input != nil)
    assert(events != nil)

    ui.window    = window
    ui.input     = input
    ui.events    = events
    ui.dpi_scale = dpi_scale
    ui.hot_id            = UI_ID_NONE
    ui.frame_start_focus = ui.focus_id

    ui.focus_step        = 0
    ui.focus_next_widget = false
    ui.first_focus_id    = UI_ID_NONE
    ui.last_focus_id     = UI_ID_NONE
    ui.prev_focus_id     = UI_ID_NONE

    if input_consume_key_press(events, .Tab, { .Shift }) {
        ui.focus_step = -1
    } else if input_consume_key_press(events, .Tab) {
        ui.focus_step = +1
    }
}

@(require_results)
ui_end_frame :: proc(ui: ^UI_State) -> (needs_redraw: bool) {
    assert(ui != nil)

    // Wrap Tab / Shift+Tab around the first and last focusable widgets of the frame.
    if ui.focus_step == +1 {
        if ui.focus_next_widget || ui.focus_id == UI_ID_NONE {
            ui.focus_id = ui.first_focus_id
        }
    } else if ui.focus_step == -1 && ui.focus_id == UI_ID_NONE {
        ui.focus_id = ui.last_focus_id
    }

    // Release active widget if the button is no longer down (e.g. Focus_Lost or missed release).
    if .Left not_in ui.input.mouse_down {
        ui.active_id = UI_ID_NONE
    }

    return ui.focus_id != ui.frame_start_focus
}

@(require_results)
ui_interact :: proc(ui: ^UI_State, id: UI_Id, rect: UI_Rect, focusable := true) -> UI_Signal {
    sig: UI_Signal

    if focusable {
        if ui.first_focus_id == UI_ID_NONE {
            ui.first_focus_id = id
        }

        if ui.focus_step == +1 && ui.focus_next_widget {
            ui.focus_id          = id
            ui.focus_next_widget = false
            ui.focus_step        = 0
        } else if ui.focus_step == +1 && ui.focus_id == id {
            ui.focus_next_widget = true
        } else if ui.focus_step == -1 && ui.focus_id == id {
            ui.focus_id   = ui.prev_focus_id // Wraps to last_focus_id in ui_end_frame if UI_ID_NONE.
            ui.focus_step = 0
        }

        ui.prev_focus_id = id
        ui.last_focus_id = id
    }

    pointer_inside := ui.input.mouse_window == ui.window && ui_rect_contains(rect, ui.input.mouse_pos_px)
    if pointer_inside && (ui.active_id == UI_ID_NONE || ui.active_id == id) {
        ui.hot_id   = id
        sig.hovered = true
    }

    if ui.active_id == UI_ID_NONE {
        min_px := [2]f32{ rect.x_px, rect.y_px }
        max_px := [2]f32{ rect.x_px + rect.width_px, rect.y_px + rect.height_px }
        if _, _, ok := input_consume_mouse_button_in_rect(ui.events, ui.window, .Left, true, min_px, max_px); ok {
            ui.active_id = id
            if focusable do ui.focus_id = id
            sig.pressed  = true
        }
    }

    if ui.active_id == id {
        sig.active = true
        if up_pos_px, _, ok := input_consume_mouse_button(ui.events, ui.window, .Left, false); ok {
            ui.active_id = UI_ID_NONE
            sig.active   = false
            if ui_rect_contains(rect, up_pos_px) {
                sig.clicked = true
            }
        }
    }

    sig.focused = focusable && ui.focus_id == id
    if sig.focused {
        if input_consume_key_press(ui.events, .Space) || input_consume_key_press(ui.events, .Enter) {
            sig.clicked = true
        }
    }

    return sig
}

ui_button :: proc(
    ui:           ^UI_State,
    label:        string,
    pos_px:       [2]f32,
    style:        UI_Button_Style = .Default,
    min_width_px: f32 = 0,
) -> (sig: UI_Signal, rect: UI_Rect) {
    scale        := ui.dpi_scale
    id           := ui_id_from_string(label)
    display_text := ui_display_label(label)

    font_size_px := 12.0 * scale
    text_size_px := text_measure(font_size_px, display_text)
    pad_x_px     := 10.0 * scale
    height_px    := max(24.0 * scale, text_size_px.y + 8.0 * scale)
    width_px     := max(min_width_px, text_size_px.x + pad_x_px * 2)

    rect = UI_Rect{
        x_px      = pos_px.x,
        y_px      = pos_px.y,
        width_px  = width_px,
        height_px = height_px,
    }
    sig = ui_interact(ui, id, rect, focusable = true)

    // Tokens from odin-app-kit/spec/theme.json (.key and .key.go)
    fill_top, fill_mid, fill_bot, border_col, shadow_col, inset_col, text_col: Color_Rgba8_Packed
    switch style {
    case .Default:
        if ui.is_dark_theme {
            fill_top   = hex_rgba(0x36363b) // --key1
            fill_mid   = hex_rgba(0x27272b) // --key2
            fill_bot   = hex_rgba(0x212125) // --key3
            border_col = hex_rgba(0x111114) // --key-edge
            shadow_col = hex_rgba(0x000000, 220)
            inset_col  = rgba8(255, 255, 255, 18) // --hi
            text_col   = hex_rgba(0xe8e8ea) // --ink
            if sig.hovered {
                fill_top   = hex_rgba(0x414148)
                fill_mid   = hex_rgba(0x2f2f35)
                fill_bot   = hex_rgba(0x27272c)
                border_col = hex_rgba(0x4a4a52) // --lit
            }
            if sig.active {
                fill_top   = hex_rgba(0x1e1e22)
                fill_mid   = hex_rgba(0x242428)
                fill_bot   = hex_rgba(0x2a2a30)
                inset_col  = hex_rgba(0x000000, 140)
            }
        } else {
            fill_top   = hex_rgba(0xffffff) // --key1
            fill_mid   = hex_rgba(0xf7f7f5) // --key2
            fill_bot   = hex_rgba(0xefefec) // --key3
            border_col = hex_rgba(0xc4c4bf) // --key-edge
            shadow_col = hex_rgba(0x000000, 32)
            inset_col  = rgba8(255, 255, 255, 230) // --hi
            text_col   = hex_rgba(0x1b1b1e) // --ink
            if sig.hovered {
                fill_top   = hex_rgba(0xffffff)
                fill_mid   = hex_rgba(0xf0f0ec)
                fill_bot   = hex_rgba(0xe6e6e2)
                border_col = hex_rgba(0x8e8e96) // --lit
            }
            if sig.active {
                fill_top   = hex_rgba(0xe2e2de)
                fill_mid   = hex_rgba(0xe9e9e5)
                fill_bot   = hex_rgba(0xf1f1ef)
                inset_col  = hex_rgba(0x000000, 36)
            }
        }

    case .Primary:
        fill_top   = hex_rgba(0xe7e85c)
        fill_mid   = hex_rgba(0xd6d743)
        fill_bot   = hex_rgba(0xc9ca36)
        border_col = hex_rgba(0x7f8014)
        shadow_col = hex_rgba(0x000000, ui.is_dark_theme ? 220 : 40)
        inset_col  = rgba8(255, 255, 255, 45)
        text_col   = hex_rgba(0x1a1a06) // --on-lime
        if sig.hovered {
            fill_top = hex_rgba(0xefef6f)
            fill_mid = hex_rgba(0xe0e14f)
            fill_bot = hex_rgba(0xd2d340)
        }
        if sig.active {
            fill_top  = hex_rgba(0xc2c330)
            fill_mid  = hex_rgba(0xcccd39)
            fill_bot  = hex_rgba(0xd6d743)
            inset_col = hex_rgba(0x000000, 60)
        }
    }

    if sig.focused {
        border_col = hex_rgba(ui.is_dark_theme ? 0xddde4b : 0x76770a) // --lime-line
    }

    shadow_blur_px := f32(0) if sig.active else 2.0 * scale
    shadow_off_y   := f32(0) if sig.active else 1.0 * scale

    push_primitive(Primitive_Instance{
        pos_px           = { rect.x_px, rect.y_px },
        size_px          = { rect.width_px, rect.height_px },
        radii_px         = radii_all(5 * scale),
        borders_px       = borders_all(1),
        shadow_offset_px = { 0, shadow_off_y },
        shadow_blur_px   = shadow_blur_px,
        grad_stop        = 0.55,
        fill_color       = fill_top,
        fill_color_mid   = fill_mid,
        fill_color_end   = fill_bot,
        border_color     = border_col,
        shadow_color     = shadow_col,
        inset_color      = inset_col,
        inset_px         = 1.0,
    })

    text_x_px := rect.x_px + (rect.width_px - text_size_px.x) * 0.5
    text_y_px := rect.y_px + (rect.height_px - text_size_px.y) * 0.5 + (1.0 * scale if sig.active else 0)
    draw_text({ text_x_px, text_y_px }, font_size_px, text_col, display_text)

    return sig, rect
}
