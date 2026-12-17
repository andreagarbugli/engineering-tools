package main

import "core:math"
import "core:strings"

// =================================================================================================
// Immediate-Mode UI Core: Box Tree, Non-Recursive Flexbox-Lite Layout, and Interaction Signals
// =================================================================================================

UI_BOX_CAPACITY          :: 2048
UI_CACHE_CAPACITY        :: 4096 // Power of 2 for bitmask probing
UI_PARENT_STACK_CAPACITY :: 32

#assert((UI_CACHE_CAPACITY & (UI_CACHE_CAPACITY - 1)) == 0)

UI_Id :: distinct u64
UI_ID_NONE :: UI_Id(0)

UI_Rect :: struct {
    x_px:      f32,
    y_px:      f32,
    width_px:  f32,
    height_px: f32,
}

UI_Size_Kind :: enum u8 {
    Fit,
    Fixed_Px,
    Grow,
    Percent,
}

UI_Size :: struct {
    kind:  UI_Size_Kind,
    value: f32,
}

UI_Axis :: enum u8 {
    Row = 0,
    Col = 1,
}

UI_Align :: enum u8 {
    Start,
    Center,
    End,
}

UI_Surface_Kind :: enum u8 {
    None,
    Island,
    Sheet,
    Well,
    Button_Default,
    Button_Primary,
}

UI_Text_Tone :: enum u8 {
    Primary,
    Secondary,
    Dim,
    Accent,
    On_Lime,
}

UI_Button_Style :: enum u8 {
    Default,
    Primary,
}

UI_Signal :: struct {
    rect:    UI_Rect, // Last-frame solved rect (ready to anchor tooltips / popovers)
    hovered: bool,
    active:  bool,
    pressed: bool,
    clicked: bool,
    focused: bool,
}

UI_Scope :: struct {
    ui: ^UI_State,
}

UI_Box :: struct {
    id:               UI_Id,
    parent:           i32,
    first_child:      i32,
    last_child:       i32,
    next_sibling:     i32,
    child_count:      u32,

    axis:             UI_Axis,
    cross_align:      UI_Align,
    size:             [2]UI_Size,
    min_size_px:      [2]f32, // Logical px
    pad_px:           [2]f32, // Logical { horiz, vert }
    gap_px:           f32,    // Logical gap between children
    clip_children:    bool,

    surface:          UI_Surface_Kind,
    text:             string,
    font_size_px:     f32, // Logical px
    text_tone:        UI_Text_Tone,
    text_centered:    bool,
    sig:              UI_Signal,

    // Solved physical-pixel geometry (filled by ui_layout_solve)
    computed_size_px: [2]f32,
    rect:             UI_Rect,
    clip_px:          [4]f32,
}

UI_Rect_Cache_Entry :: struct {
    id:       UI_Id,
    rect:     UI_Rect,
    occupied: bool,
}

UI_State :: struct {
    window:            OS_Window_Handle,
    input:             ^Input_State,
    events:            ^OS_Event_Queue,
    viewport_size_px:  [2]f32,
    dpi_scale:         f32,
    is_dark_theme:     bool,

    hot_id:            UI_Id,
    active_id:         UI_Id,
    focus_id:          UI_Id,
    frame_start_focus: UI_Id,

    // Single-pass Tab / Shift+Tab focus traversal
    focus_step:        i8, // +1 = Tab, -1 = Shift+Tab
    focus_next_widget: bool,
    first_focus_id:    UI_Id,
    last_focus_id:     UI_Id,
    prev_focus_id:     UI_Id,

    // Flat pre-order per-frame box tree (zero heap allocs, zero recursion)
    boxes:             [UI_BOX_CAPACITY]UI_Box,
    box_count:         int,
    parent_stack:      [UI_PARENT_STACK_CAPACITY]i32,
    parent_depth:      int,

    // Last-frame solved rects keyed by UI_Id for inline immediate-mode hit testing
    rect_cache:        [UI_CACHE_CAPACITY]UI_Rect_Cache_Entry,
    rect_cache_dirty:  bool,
}

// =================================================================================================
// Sizing Helpers & ID Hashing
// =================================================================================================

ui_fit  :: proc() -> UI_Size                 { return { .Fit, 0 } }
ui_px   :: proc(value_px: f32) -> UI_Size    { return { .Fixed_Px, value_px } }
ui_grow :: proc(weight: f32 = 1.0) -> UI_Size { return { .Grow, weight } }
ui_pct  :: proc(fraction: f32) -> UI_Size    { return { .Percent, fraction } }

@(require_results)
ui_hash_combine :: proc(seed: u64, data: string) -> u64 {
    hash := seed
    for i in 0 ..< len(data) {
        hash ~= u64(data[i])
        hash *= 0x100000001b3
    }
    return hash
}

@(require_results)
ui_id_from_string :: proc(ui: ^UI_State, text: string, loc := #caller_location) -> UI_Id {
    parent_seed: u64 = 0xcbf29ce484222325
    if ui.parent_depth > 0 {
        parent_id := ui.boxes[ui.parent_stack[ui.parent_depth - 1]].id
        if parent_id != UI_ID_NONE {
            parent_seed = u64(parent_id)
        }
    }

    // "Label###stable_id" hashes only "stable_id" so focus/active survive label text changes.
    hash: u64
    if idx := strings.index(text, "###"); idx >= 0 {
        hash = ui_hash_combine(parent_seed, text[idx + 3:])
    } else if len(text) > 0 {
        hash = ui_hash_combine(parent_seed, text)
    } else {
        // Anonymous layout box -> deterministic compile-time ID from source location.
        hash = ui_hash_combine(parent_seed, loc.file_path)
        hash = (hash ~ u64(loc.line))   * 0x100000001b3
        hash = (hash ~ u64(loc.column)) * 0x100000001b3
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

// =================================================================================================
// Last-Frame Rect Cache (Fixed Open-Addressed Hash Table)
// =================================================================================================

@(private = "file")
ui_cache_slot_hash :: proc(id: UI_Id) -> u64 {
    h := u64(id)
    h  = (h ~ (h >> 30)) * 0xbf58476d1ce4e5b9
    h  = (h ~ (h >> 27)) * 0x94d049bb133111eb
    return h ~ (h >> 31)
}

@(private = "file")
ui_cache_get :: proc(ui: ^UI_State, id: UI_Id) -> (rect: UI_Rect, ok: bool) {
    if id == UI_ID_NONE do return {}, false
    mask := u64(UI_CACHE_CAPACITY - 1)
    slot := ui_cache_slot_hash(id) & mask
    for _ in 0 ..< UI_CACHE_CAPACITY {
        entry := &ui.rect_cache[slot]
        if !entry.occupied do return {}, false
        if entry.id == id  do return entry.rect, true
        slot = (slot + 1) & mask
    }
    return {}, false
}

@(private = "file")
ui_cache_put :: proc(ui: ^UI_State, id: UI_Id, rect: UI_Rect) {
    if id == UI_ID_NONE do return
    mask := u64(UI_CACHE_CAPACITY - 1)
    slot := ui_cache_slot_hash(id) & mask
    for _ in 0 ..< UI_CACHE_CAPACITY {
        entry := &ui.rect_cache[slot]
        if !entry.occupied || entry.id == id {
            if !entry.occupied || entry.rect != rect {
                ui.rect_cache_dirty = true
            }
            entry^ = UI_Rect_Cache_Entry{ id = id, rect = rect, occupied = true }
            return
        }
        slot = (slot + 1) & mask
    }
    panic("UI rect cache full")
}

// =================================================================================================
// Frame Lifecycle
// =================================================================================================

ui_begin_frame :: proc(
    ui:               ^UI_State,
    window:           OS_Window_Handle,
    input:            ^Input_State,
    events:           ^OS_Event_Queue,
    viewport_width:   i32,
    viewport_height:  i32,
    dpi_scale:        f32,
) {
    assert(ui != nil)
    assert(input != nil)
    assert(events != nil)

    ui.window            = window
    ui.input             = input
    ui.events            = events
    ui.viewport_size_px  = { f32(viewport_width), f32(viewport_height) }
    ui.dpi_scale         = dpi_scale
    ui.hot_id            = UI_ID_NONE
    ui.frame_start_focus = ui.focus_id
    ui.rect_cache_dirty  = false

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

    // Reset per-frame box tree and seed root box (index 0) covering the full viewport.
    ui.box_count    = 1
    ui.parent_depth = 1
    ui.parent_stack[0] = 0
    ui.boxes[0] = UI_Box{
        id               = ui_hash_root_id(),
        parent           = -1,
        first_child      = -1,
        last_child       = -1,
        next_sibling     = -1,
        axis             = .Col,
        computed_size_px = ui.viewport_size_px,
        rect             = { 0, 0, ui.viewport_size_px.x, ui.viewport_size_px.y },
    }
}

@(private = "file")
ui_hash_root_id :: proc() -> UI_Id {
    return UI_Id(0x524f4f545f554930) // "ROOT_UI0"
}

@(require_results)
ui_end_frame :: proc(ui: ^UI_State) -> (needs_redraw: bool) {
    assert(ui != nil)
    assert(ui.parent_depth == 1, "unbalanced UI container push/pop")

    // Wrap Tab / Shift+Tab around the first and last focusable widgets of the frame.
    if ui.focus_step == +1 {
        if ui.focus_next_widget || ui.focus_id == UI_ID_NONE {
            ui.focus_id = ui.first_focus_id
        }
    } else if ui.focus_step == -1 && ui.focus_id == UI_ID_NONE {
        ui.focus_id = ui.last_focus_id
    }

    if .Left not_in ui.input.mouse_down {
        ui.active_id = UI_ID_NONE
    }

    ui_layout_solve(ui)
    ui_draw_boxes(ui)

    return ui.focus_id != ui.frame_start_focus
}

// =================================================================================================
// Box Tree Construction & Scoped Containers (@(deferred_out))
// =================================================================================================

@(private = "file")
ui_push_box :: proc(ui: ^UI_State, box: UI_Box) -> i32 {
    assert(ui.box_count < UI_BOX_CAPACITY, "UI_BOX_CAPACITY exceeded")
    assert(ui.parent_depth > 0)

    idx        := i32(ui.box_count)
    parent_idx := ui.parent_stack[ui.parent_depth - 1]
    parent     := &ui.boxes[parent_idx]

    b := box
    b.parent       = parent_idx
    b.first_child  = -1
    b.last_child   = -1
    b.next_sibling = -1
    ui.boxes[idx]  = b
    ui.box_count  += 1

    if parent.first_child < 0 {
        parent.first_child = idx
        parent.last_child  = idx
    } else {
        ui.boxes[parent.last_child].next_sibling = idx
        parent.last_child = idx
    }
    parent.child_count += 1
    return idx
}

@(private = "file")
ui_push_parent :: proc(ui: ^UI_State, box_idx: i32) {
    assert(ui.parent_depth < UI_PARENT_STACK_CAPACITY, "UI_PARENT_STACK_CAPACITY exceeded")
    ui.parent_stack[ui.parent_depth] = box_idx
    ui.parent_depth += 1
}

@(private = "file")
ui_pop_parent :: proc(scope: UI_Scope) {
    assert(scope.ui.parent_depth > 1, "UI parent stack underflow")
    scope.ui.parent_depth -= 1
}

@(deferred_out = ui_pop_parent)
ui_row :: proc(
    ui:          ^UI_State,
    id:          string          = "",
    width:       UI_Size         = { .Fit, 0 },
    height:      UI_Size         = { .Fit, 0 },
    pad:         [2]f32          = {},
    gap:         f32             = 0,
    cross_align: UI_Align        = .Start,
    surface:     UI_Surface_Kind = .None,
    clip:        bool            = false,
    loc          := #caller_location,
) -> UI_Scope {
    box_idx := ui_push_box(ui, UI_Box{
        id            = ui_id_from_string(ui, id, loc),
        axis          = .Row,
        cross_align   = cross_align,
        size          = { width, height },
        pad_px        = pad,
        gap_px        = gap,
        surface       = surface,
        clip_children = clip,
    })
    ui_push_parent(ui, box_idx)
    return UI_Scope{ ui = ui }
}

@(deferred_out = ui_pop_parent)
ui_col :: proc(
    ui:          ^UI_State,
    id:          string          = "",
    width:       UI_Size         = { .Fit, 0 },
    height:      UI_Size         = { .Fit, 0 },
    pad:         [2]f32          = {},
    gap:         f32             = 0,
    cross_align: UI_Align        = .Start,
    surface:     UI_Surface_Kind = .None,
    clip:        bool            = false,
    loc          := #caller_location,
) -> UI_Scope {
    box_idx := ui_push_box(ui, UI_Box{
        id            = ui_id_from_string(ui, id, loc),
        axis          = .Col,
        cross_align   = cross_align,
        size          = { width, height },
        pad_px        = pad,
        gap_px        = gap,
        surface       = surface,
        clip_children = clip,
    })
    ui_push_parent(ui, box_idx)
    return UI_Scope{ ui = ui }
}

ui_spacer :: proc(ui: ^UI_State, weight: f32 = 1.0, loc := #caller_location) {
    _ = ui_push_box(ui, UI_Box{
        id   = ui_id_from_string(ui, "", loc),
        size = { ui_grow(weight), ui_grow(weight) },
    })
}

ui_label :: proc(
    ui:           ^UI_State,
    text:         string,
    font_size_px: f32          = 12.5,
    tone:         UI_Text_Tone = .Primary,
    loc           := #caller_location,
) {
    _ = ui_push_box(ui, UI_Box{
        id           = ui_id_from_string(ui, "", loc),
        size         = { ui_fit(), ui_fit() },
        text         = text,
        font_size_px = font_size_px,
        text_tone    = tone,
    })
}

// =================================================================================================
// Interaction & Widgets
// =================================================================================================

@(require_results)
ui_interact :: proc(ui: ^UI_State, id: UI_Id, rect: UI_Rect, has_rect: bool, focusable := true) -> UI_Signal {
    sig := UI_Signal{ rect = rect }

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

    if has_rect {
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
    style:        UI_Button_Style = .Default,
    width:        UI_Size         = { .Fit, 0 },
    min_width_px: f32             = 0,
    loc           := #caller_location,
) -> UI_Signal {
    id              := ui_id_from_string(ui, label, loc)
    display_text    := ui_display_label(label)
    last_rect, ok   := ui_cache_get(ui, id)
    sig             := ui_interact(ui, id, last_rect, ok, focusable = true)

    _ = ui_push_box(ui, UI_Box{
        id            = id,
        size          = { width, ui_px(24) },
        min_size_px   = { min_width_px, 24 },
        pad_px        = { 10, 4 },
        surface       = .Button_Primary if style == .Primary else .Button_Default,
        text          = display_text,
        font_size_px  = 12.0,
        text_tone     = .On_Lime if style == .Primary else .Primary,
        text_centered = true,
        sig           = sig,
    })

    return sig
}

// =================================================================================================
// Non-Recursive 2-Pass Layout Solver + Draw Pass
// =================================================================================================

@(private = "file")
ui_layout_solve :: proc(ui: ^UI_State) {
    scale := ui.dpi_scale

    // Pass 1 (Bottom-Up): Pre-order array walked backwards visits every child before its parent.
    for i := ui.box_count - 1; i >= 1; i -= 1 {
        b := &ui.boxes[i]

        text_size_px: [2]f32
        if len(b.text) > 0 && b.font_size_px > 0 {
            text_size_px = text_measure(b.font_size_px * scale, b.text)
        }

        main_axis  := int(b.axis)
        cross_axis := 1 - main_axis

        children_size_px: [2]f32
        for c := b.first_child; c >= 0; c = ui.boxes[c].next_sibling {
            child := &ui.boxes[c]
            children_size_px[main_axis] += child.computed_size_px[main_axis]
            if child.computed_size_px[cross_axis] > children_size_px[cross_axis] {
                children_size_px[cross_axis] = child.computed_size_px[cross_axis]
            }
        }
        if b.child_count > 1 {
            children_size_px[main_axis] += b.gap_px * scale * f32(b.child_count - 1)
        }

        pad_x_px := b.pad_px.x * scale
        pad_y_px := b.pad_px.y * scale
        intrinsic_px := [2]f32{
            max(text_size_px.x, children_size_px.x) + pad_x_px * 2,
            max(text_size_px.y, children_size_px.y) + pad_y_px * 2,
        }

        for axis in 0 ..< 2 {
            min_px := b.min_size_px[axis] * scale
            switch b.size[axis].kind {
            case .Fixed_Px:
                b.computed_size_px[axis] = b.size[axis].value * scale
            case .Fit, .Grow:
                b.computed_size_px[axis] = max(intrinsic_px[axis], min_px)
            case .Percent:
                b.computed_size_px[axis] = min_px
            }
        }
    }

    // Pass 2 (Top-Down): Resolve Percent & Grow, place children, propagate clip_px, cache rects.
    for i := 0; i < ui.box_count; i += 1 {
        b := &ui.boxes[i]
        ui_cache_put(ui, b.id, b.rect)

        if b.first_child < 0 do continue

        pad_x_px   := b.pad_px.x * scale
        pad_y_px   := b.pad_px.y * scale
        gap_px     := b.gap_px * scale
        inner_pos  := [2]f32{ b.rect.x_px + pad_x_px, b.rect.y_px + pad_y_px }
        inner_size := [2]f32{
            max(b.rect.width_px  - pad_x_px * 2, 0),
            max(b.rect.height_px - pad_y_px * 2, 0),
        }

        child_clip := b.clip_px
        if b.clip_children {
            box_clip := [4]f32{ b.rect.x_px, b.rect.y_px, b.rect.x_px + b.rect.width_px, b.rect.y_px + b.rect.height_px }
            if child_clip.z > child_clip.x && child_clip.w > child_clip.y {
                child_clip = {
                    max(child_clip.x, box_clip.x),
                    max(child_clip.y, box_clip.y),
                    min(child_clip.z, box_clip.z),
                    min(child_clip.w, box_clip.w),
                }
            } else {
                child_clip = box_clip
            }
        }

        main_axis  := int(b.axis)
        cross_axis := 1 - main_axis

        used_non_grow_px: f32 = 0
        grow_weight_sum:  f32 = 0
        for c := b.first_child; c >= 0; c = ui.boxes[c].next_sibling {
            child := &ui.boxes[c]

            // Resolve cross-axis Percent and Grow immediately.
            switch child.size[cross_axis].kind {
            case .Percent:
                child.computed_size_px[cross_axis] = inner_size[cross_axis] * child.size[cross_axis].value
            case .Grow:
                child.computed_size_px[cross_axis] = inner_size[cross_axis]
            case .Fit, .Fixed_Px:
            }

            // Resolve main-axis Percent; accumulate fixed/fit vs grow weights.
            switch child.size[main_axis].kind {
            case .Percent:
                child.computed_size_px[main_axis] = inner_size[main_axis] * child.size[main_axis].value
                used_non_grow_px += child.computed_size_px[main_axis]
            case .Grow:
                grow_weight_sum += max(child.size[main_axis].value, 0.0001)
            case .Fit, .Fixed_Px:
                used_non_grow_px += child.computed_size_px[main_axis]
            }
        }

        total_gaps_px := gap_px * f32(max(i32(b.child_count) - 1, 0))
        remaining_px  := max(inner_size[main_axis] - used_non_grow_px - total_gaps_px, 0)

        cursor_main_px := inner_pos[main_axis]
        for c := b.first_child; c >= 0; c = ui.boxes[c].next_sibling {
            child := &ui.boxes[c]
            if child.size[main_axis].kind == .Grow && grow_weight_sum > 0 {
                share := max(child.size[main_axis].value, 0.0001) / grow_weight_sum
                child.computed_size_px[main_axis] = max(child.min_size_px[main_axis] * scale, remaining_px * share)
            }

            cross_offset_px: f32 = 0
            switch b.cross_align {
            case .Start:  cross_offset_px = 0
            case .Center: cross_offset_px = (inner_size[cross_axis] - child.computed_size_px[cross_axis]) * 0.5
            case .End:    cross_offset_px = inner_size[cross_axis] - child.computed_size_px[cross_axis]
            }

            pos: [2]f32
            pos[main_axis]  = math.round(cursor_main_px)
            pos[cross_axis] = math.round(inner_pos[cross_axis] + cross_offset_px)

            child.rect = UI_Rect{
                x_px      = pos.x,
                y_px      = pos.y,
                width_px  = math.round(child.computed_size_px.x),
                height_px = math.round(child.computed_size_px.y),
            }
            child.clip_px = child_clip
            cursor_main_px += child.computed_size_px[main_axis] + gap_px
        }
    }
}

@(private = "file")
ui_tone_color :: proc(dark: bool, tone: UI_Text_Tone) -> Color_Rgba8_Packed {
    switch tone {
    case .Primary:   return hex_rgba(dark ? 0xe8e8ea : 0x1b1b1e) // --ink
    case .Secondary: return hex_rgba(dark ? 0xb4b4b9 : 0x3f3f45) // --ink2
    case .Dim:       return hex_rgba(dark ? 0x9d9da3 : 0x5d5d64) // --dim
    case .Accent:    return hex_rgba(dark ? 0xddde4b : 0x76770a) // --lime-line
    case .On_Lime:   return hex_rgba(0x1a1a06)                   // --on-lime
    }
    return hex_rgba(0xe8e8ea)
}

@(private = "file")
ui_draw_boxes :: proc(ui: ^UI_State) {
    scale := ui.dpi_scale
    dark  := ui.is_dark_theme

    for i := 1; i < ui.box_count; i += 1 {
        b := &ui.boxes[i]
        r := b.rect

        switch b.surface {
        case .None:
        case .Island:
            push_primitive(Primitive_Instance{
                pos_px       = { r.x_px, r.y_px },
                size_px      = { r.width_px, r.height_px },
                radii_px     = radii_all(8 * scale),
                borders_px   = borders_all(1),
                clip_px      = b.clip_px,
                fill_color   = hex_rgba(dark ? 0x141416 : 0xf1f1ef), // --isle
                border_color = hex_rgba(dark ? 0x222226 : 0xd6d6d2), // --edge
            })

        case .Sheet:
            push_primitive(Primitive_Instance{
                pos_px       = { r.x_px, r.y_px },
                size_px      = { r.width_px, r.height_px },
                radii_px     = radii_all(8 * scale),
                borders_px   = borders_all(1),
                clip_px      = b.clip_px,
                fill_color   = hex_rgba(dark ? 0x19191c : 0xfbfbfa), // --sheet
                border_color = hex_rgba(dark ? 0x2a2a2f : 0xcdcdc8), // --edge2
            })

        case .Well:
            push_primitive(Primitive_Instance{
                pos_px         = { r.x_px, r.y_px },
                size_px        = { r.width_px, r.height_px },
                radii_px       = radii_all(5 * scale),
                borders_px     = borders_all(1),
                clip_px        = b.clip_px,
                grad_stop      = 1.0,
                fill_color     = hex_rgba(dark ? 0x0c0c0e : 0xe6e6e2), // --well
                fill_color_end = hex_rgba(dark ? 0x121215 : 0xececea), // --well2
                border_color   = hex_rgba(dark ? 0x1d1d21 : 0xcfcfca), // --well-edge
                inset_color    = hex_rgba(0x000000, dark ? 180 : 32),  // --well-sh
                inset_px       = 2.0 * scale,
            })

        case .Button_Default, .Button_Primary:
            sig := b.sig
            fill_top, fill_mid, fill_bot, border_col, shadow_col, inset_col: Color_Rgba8_Packed
            if b.surface == .Button_Primary {
                fill_top   = hex_rgba(0xe7e85c)
                fill_mid   = hex_rgba(0xd6d743)
                fill_bot   = hex_rgba(0xc9ca36)
                border_col = hex_rgba(0x7f8014)
                shadow_col = hex_rgba(0x000000, dark ? 220 : 40)
                inset_col  = rgba8(255, 255, 255, 45)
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
            } else if dark {
                fill_top   = hex_rgba(0x36363b)
                fill_mid   = hex_rgba(0x27272b)
                fill_bot   = hex_rgba(0x212125)
                border_col = hex_rgba(0x111114)
                shadow_col = hex_rgba(0x000000, 220)
                inset_col  = rgba8(255, 255, 255, 18)
                if sig.hovered {
                    fill_top   = hex_rgba(0x414148)
                    fill_mid   = hex_rgba(0x2f2f35)
                    fill_bot   = hex_rgba(0x27272c)
                    border_col = hex_rgba(0x4a4a52)
                }
                if sig.active {
                    fill_top  = hex_rgba(0x1e1e22)
                    fill_mid  = hex_rgba(0x242428)
                    fill_bot  = hex_rgba(0x2a2a30)
                    inset_col = hex_rgba(0x000000, 140)
                }
            } else {
                fill_top   = hex_rgba(0xffffff)
                fill_mid   = hex_rgba(0xf7f7f5)
                fill_bot   = hex_rgba(0xefefec)
                border_col = hex_rgba(0xc4c4bf)
                shadow_col = hex_rgba(0x000000, 32)
                inset_col  = rgba8(255, 255, 255, 230)
                if sig.hovered {
                    fill_top   = hex_rgba(0xffffff)
                    fill_mid   = hex_rgba(0xf0f0ec)
                    fill_bot   = hex_rgba(0xe6e6e2)
                    border_col = hex_rgba(0x8e8e96)
                }
                if sig.active {
                    fill_top  = hex_rgba(0xe2e2de)
                    fill_mid  = hex_rgba(0xe9e9e5)
                    fill_bot  = hex_rgba(0xf1f1ef)
                    inset_col = hex_rgba(0x000000, 36)
                }
            }

            if sig.focused {
                border_col = hex_rgba(dark ? 0xddde4b : 0x76770a) // --lime-line
            }

            push_primitive(Primitive_Instance{
                pos_px           = { r.x_px, r.y_px },
                size_px          = { r.width_px, r.height_px },
                radii_px         = radii_all(5 * scale),
                borders_px       = borders_all(1),
                clip_px          = b.clip_px,
                shadow_offset_px = { 0, 0 if sig.active else 1.0 * scale },
                shadow_blur_px   = 0 if sig.active else 2.0 * scale,
                grad_stop        = 0.55,
                fill_color       = fill_top,
                fill_color_mid   = fill_mid,
                fill_color_end   = fill_bot,
                border_color     = border_col,
                shadow_color     = shadow_col,
                inset_color      = inset_col,
                inset_px         = 1.0,
            })
        }

        if len(b.text) > 0 && b.font_size_px > 0 {
            font_px := b.font_size_px * scale
            color   := ui_tone_color(dark, b.text_tone)
            pos     := [2]f32{ r.x_px + b.pad_px.x * scale, r.y_px + b.pad_px.y * scale }
            if b.text_centered {
                text_sz := text_measure(font_px, b.text)
                pos.x = r.x_px + (r.width_px  - text_sz.x) * 0.5
                pos.y = r.y_px + (r.height_px - text_sz.y) * 0.5 + (1.0 * scale if b.sig.active else 0)
            }
            draw_text(pos, font_px, color, b.text, b.clip_px)
        }
    }
}
