package framework

import "base:runtime"
import "core:math"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

// =================================================================================================
// Generic Immediate-Mode UI Core: Box Tree, UI_Box_Flags Combinators, Flexbox-Lite Layout, Signals
// (Zero theme/design-system coupling — widgets & themes compose on top via UI_Box_Style.)
// =================================================================================================

UI_BOX_CAPACITY_DEFAULT          :: 2048
UI_CACHE_CAPACITY_DEFAULT        :: 4096 // Power of 2 for bitmask probing
UI_SCROLL_CACHE_CAPACITY_DEFAULT :: 128  // Power of 2 for persistent per-container scroll offsets
UI_PARENT_STACK_CAPACITY         :: 32
UI_OVERLAY_CAPACITY              :: 16
UI_TEXT_EDIT_CAPACITY            :: 256  // Single active text-field scratch buffer (0 heap allocs)

#assert((UI_CACHE_CAPACITY_DEFAULT & (UI_CACHE_CAPACITY_DEFAULT - 1)) == 0)
#assert((UI_SCROLL_CACHE_CAPACITY_DEFAULT & (UI_SCROLL_CACHE_CAPACITY_DEFAULT - 1)) == 0)

UI_Desc :: struct {
    box_capacity:    int, // 0 -> UI_BOX_CAPACITY_DEFAULT
    cache_capacity:  int, // 0 -> UI_CACHE_CAPACITY_DEFAULT (must be power of 2)
    scroll_capacity: int, // 0 -> UI_SCROLL_CACHE_CAPACITY_DEFAULT (must be power of 2)
}

UI_Id :: distinct u64
UI_ID_NIL :: UI_Id(0)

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

// RAD-style composable behavior & render flags for any UI_Box.
UI_Box_Flag :: enum u32 {
    Clickable,       // Left press/release -> hovered, pressed, active, clicked
    Focusable,       // Tab / Shift+Tab focus ring + Space / Enter activation
    Draggable,       // While active, fills sig.dragging, drag_start_px, drag_delta_px, drag_total_px
    Editable,        // Single-line text input: IBeam cursor, preserves Space/Enter for text editing
    Draw_Background, // Emits fill / vertical gradient / top inset
    Draw_Border,     // Emits borders_px
    Draw_Shadow,     // Emits soft drop shadow
    Draw_Text,       // Measures and draws box.text
    Clip_Children,   // Clips descendants (and own text) to this box's solved rect
    Scroll_X,        // Offsets horizontal children by scroll_offset_px and tracks content width
    Scroll_Y,        // Offsets vertical children by scroll_offset_px and tracks content height
    Floating,        // Positioned directly at floating_rect (skips parent flow)
}
UI_Box_Flags :: bit_set[UI_Box_Flag; u32]

UI_Signal :: struct {
    rect:          UI_Rect, // Last-frame solved rect (ready to anchor tooltips / popovers)
    hovered:       bool,
    active:        bool,
    pressed:       bool,
    clicked:       bool,
    dragging:      bool,
    focused:       bool,
    drag_start_px: [2]f32, // Physical px where drag started
    drag_delta_px: [2]f32, // Physical px delta this frame
    drag_total_px: [2]f32, // Physical px offset since drag start
}

// Generic visual properties for any UI_Box (logical px where noted; scaled by dpi_scale on draw).
UI_Box_Style :: struct {
    fill_color:       Color_Rgba8_Packed,
    fill_color_mid:   Color_Rgba8_Packed,
    fill_color_end:   Color_Rgba8_Packed,
    grad_stop:        f32,
    border_color:     Color_Rgba8_Packed,
    borders_px:       [4]f32, // Physical px (Top, Right, Bottom, Left)
    radii_px:         [4]f32, // Logical px (TL, TR, BR, BL)
    shadow_color:     Color_Rgba8_Packed,
    shadow_offset_px: [2]f32, // Logical px
    shadow_blur_px:   f32,    // Logical px
    inset_color:      Color_Rgba8_Packed,
    inset_px:         f32,    // Logical px
    kind_flags:       u32,    // Extra primitive flags (e.g. PRIM_FLAG_HATCH)

    text_color:       Color_Rgba8_Packed,
    font_id:          Font_Id,
    font_size_px:     f32,  // Logical px
    text_centered:    bool,
    text_vcentered:   bool, // Vertically centered, horizontally left-aligned (inputs)
    text_offset_x_px: f32,  // Logical px (e.g. horizontal scroll offset)
    text_offset_y_px: f32,  // Logical px (e.g. +1 px while pressed)
}

// POD descriptor for scoped UI containers (zero-value = valid defaults: .Row, .Fit, .Start).
UI_Box_Desc :: struct {
    id:            string,
    axis:          UI_Axis,      // Default .Row (overridden by ui_row / ui_col / ui_floating_col)
    width:         UI_Size,      // Default { .Fit, 0 }
    height:        UI_Size,      // Default { .Fit, 0 }
    min_size_px:   [2]f32,       // Logical px
    pad_px:        [2]f32,       // Logical { horiz, vert }
    gap_px:        f32,          // Logical gap between children
    cross_align:   UI_Align,     // Default .Start
    floating_rect: UI_Rect,      // Physical px (used when .Floating in flags)
    flags:         UI_Box_Flags,
    style:         UI_Box_Style,
}

UI_Box :: struct {
    id:               UI_Id,
    flags:            UI_Box_Flags,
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
    gap_px:           f32,     // Logical gap between children
    scroll_offset_px: f32,     // Physical main-axis scroll offset (.Scroll_X on Row, .Scroll_Y on Col)
    floating_rect:    UI_Rect, // Physical px (used when .Floating in flags)

    style:            UI_Box_Style,
    text:             string,

    // Solved physical-pixel geometry (filled by ui_layout_solve)
    computed_size_px: [2]f32,
    rect:             UI_Rect,
    clip_px:          [4]f32,
}

UI_Rect_Cache_Entry :: struct {
    id:       UI_Id,
    rect:     UI_Rect, // Full solved layout rect (for anchoring & auto-scroll)
    hit_rect: UI_Rect, // Clipped to ancestor clip_px (for pointer hit testing)
    occupied: bool,
}

UI_Scroll_Entry :: struct {
    id:         UI_Id,
    offset_px:  f32,
    content_px: f32,
    view_px:    f32,
    occupied:   bool,
}

UI_Text_Edit_State :: struct {
    id:          UI_Id, // UI_ID_NIL when no text field is actively being edited
    buf:         [UI_TEXT_EDIT_CAPACITY]u8,
    len:         int,
    cursor:      int,   // Byte offset into buf[0..<len]
    mark:        int,   // Selection anchor byte offset (equal to cursor when no selection)
    scroll_x_px: f32,   // Physical px horizontal scroll inside the input box
    invalid:     bool,  // Optional validation highlight (e.g. out-of-range / non-numeric)
}

UI_Text_Edit_Result :: struct {
    editing:   bool,
    changed:   bool,
    committed: bool,
    cancelled: bool,
}

UI_State :: struct {
    os:                   ^OS_State,
    window:               OS_Window_Handle,
    input:                ^Input_State,
    events:               ^OS_Event_Queue,
    viewport_size_px:     [2]f32,
    dpi_scale:            f32,
    dt_s:                 f32,
    animating:            bool,
    needs_redraw:         bool,
    desired_cursor:       OS_Cursor,

    hot_id:               UI_Id,
    frame_start_hot:      UI_Id,
    active_id:            UI_Id,
    frame_start_active:   UI_Id,
    active_drag_start_px: [2]f32,
    focus_id:             UI_Id,
    frame_start_focus:    UI_Id,
    text_edit:            UI_Text_Edit_State,

    // Single-pass Tab / Shift+Tab focus traversal
    focus_step:           i8, // +1 = Tab, -1 = Shift+Tab
    focus_next_widget:    bool,
    first_focus_id:       UI_Id,
    last_focus_id:        UI_Id,
    prev_focus_id:        UI_Id,

    // Generic 1-frame overlay & modal hit-occlusion layers (blocks background pointer & wheel hits)
    overlay_depth:        int,
    prev_overlays:        [UI_OVERLAY_CAPACITY]UI_Rect,
    prev_overlay_count:   int,
    cur_overlays:         [UI_OVERLAY_CAPACITY]UI_Rect,
    cur_overlay_count:    int,
    prev_modal_active:    bool,
    cur_modal_active:     bool,

    // Startup-allocated fixed buffers (0 steady-state heap allocs, keeps UI_State small & stack-safe)
    allocator:            mem.Allocator,
    boxes:                []UI_Box,
    box_count:            int,
    parent_stack:         [UI_PARENT_STACK_CAPACITY]i32,
    parent_depth:         int,

    // Last-frame solved rects keyed by UI_Id for inline immediate-mode hit testing
    rect_cache:           []UI_Rect_Cache_Entry,
    scroll_cache:         []UI_Scroll_Entry,
}

ui_init :: proc(ui: ^UI_State, desc: UI_Desc = {}, allocator := context.allocator) {
    assert(ui != nil)
    ui^ = {}
    ui.allocator = allocator

    box_cap    := desc.box_capacity    if desc.box_capacity    > 0 else UI_BOX_CAPACITY_DEFAULT
    cache_cap  := desc.cache_capacity  if desc.cache_capacity  > 0 else UI_CACHE_CAPACITY_DEFAULT
    scroll_cap := desc.scroll_capacity if desc.scroll_capacity > 0 else UI_SCROLL_CACHE_CAPACITY_DEFAULT

    assert(box_cap > 0)
    assert(cache_cap > 0 && (cache_cap & (cache_cap - 1)) == 0, "UI cache_capacity must be a power of 2")
    assert(scroll_cap > 0 && (scroll_cap & (scroll_cap - 1)) == 0, "UI scroll_capacity must be a power of 2")

    ui.boxes        = make([]UI_Box, box_cap, allocator)
    ui.rect_cache   = make([]UI_Rect_Cache_Entry, cache_cap, allocator)
    ui.scroll_cache = make([]UI_Scroll_Entry, scroll_cap, allocator)
}

ui_shutdown :: proc(ui: ^UI_State) {
    assert(ui != nil)
    delete(ui.boxes, ui.allocator)
    delete(ui.rect_cache, ui.allocator)
    delete(ui.scroll_cache, ui.allocator)
    ui^ = {}
}

// =================================================================================================
// Sizing Helpers, Draw Flag Inference, & ID Hashing
// =================================================================================================

size_fit     :: proc() -> UI_Size                 { return { .Fit, 0 } }
size_px      :: proc(value_px: f32) -> UI_Size    { return { .Fixed_Px, value_px } }
size_grow    :: proc(weight: f32 = 1.0) -> UI_Size { return { .Grow, weight } }
size_percent :: proc(fraction: f32) -> UI_Size    { return { .Percent, fraction } }

@(require_results)
ui_draw_flags_from_style :: proc(s: UI_Box_Style, has_text := false) -> UI_Box_Flags {
    flags: UI_Box_Flags
    if s.fill_color != 0 do flags += { .Draw_Background }
    if s.borders_px.x > 0 || s.borders_px.y > 0 || s.borders_px.z > 0 || s.borders_px.w > 0 {
        flags += { .Draw_Border }
    }
    if s.shadow_blur_px > 0 do flags += { .Draw_Shadow }
    if has_text && s.font_size_px > 0 do flags += { .Draw_Text }
    return flags
}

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
        if parent_id != UI_ID_NIL {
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
ui_rect_intersect_clip :: proc(r: UI_Rect, clip_px: [4]f32) -> UI_Rect {
    if clip_px.z <= clip_px.x || clip_px.w <= clip_px.y do return r
    x0 := max(r.x_px, clip_px.x)
    y0 := max(r.y_px, clip_px.y)
    x1 := min(r.x_px + r.width_px, clip_px.z)
    y1 := min(r.y_px + r.height_px, clip_px.w)
    if x1 <= x0 || y1 <= y0 do return {}
    return UI_Rect{ x_px = x0, y_px = y0, width_px = x1 - x0, height_px = y1 - y0 }
}

@(private = "file")
ui_cache_get_entry :: proc(ui: ^UI_State, id: UI_Id) -> (rect: UI_Rect, hit_rect: UI_Rect, ok: bool) {
    if id == UI_ID_NIL || len(ui.rect_cache) == 0 do return {}, {}, false
    cap  := len(ui.rect_cache)
    mask := u64(cap - 1)
    slot := ui_cache_slot_hash(id) & mask
    for _ in 0 ..< cap {
        entry := &ui.rect_cache[slot]
        if !entry.occupied do return {}, {}, false
        if entry.id == id  do return entry.rect, entry.hit_rect, true
        slot = (slot + 1) & mask
    }
    return {}, {}, false
}

@(private = "file")
ui_cache_get :: proc(ui: ^UI_State, id: UI_Id) -> (rect: UI_Rect, ok: bool) {
    r, _, found := ui_cache_get_entry(ui, id)
    return r, found
}

@(private = "file")
ui_cache_put :: proc(ui: ^UI_State, id: UI_Id, rect: UI_Rect, hit_rect: UI_Rect) {
    if id == UI_ID_NIL do return
    cap  := len(ui.rect_cache)
    assert(cap > 0, "ui_init must be called before ui_begin_frame")
    mask := u64(cap - 1)
    slot := ui_cache_slot_hash(id) & mask
    for _ in 0 ..< cap {
        entry := &ui.rect_cache[slot]
        if !entry.occupied || entry.id == id {
            entry^ = UI_Rect_Cache_Entry{ id = id, rect = rect, hit_rect = hit_rect, occupied = true }
            return
        }
        slot = (slot + 1) & mask
    }
    panic("UI rect cache full")
}

@(require_results)
ui_last_rect :: proc(ui: ^UI_State, id: UI_Id) -> (UI_Rect, bool) {
    return ui_cache_get(ui, id)
}

@(require_results)
ui_last_hit_rect :: proc(ui: ^UI_State, id: UI_Id) -> (UI_Rect, bool) {
    _, hit, ok := ui_cache_get_entry(ui, id)
    return hit, ok
}

@(private = "file")
ui_scroll_get_or_create :: proc(ui: ^UI_State, id: UI_Id) -> ^UI_Scroll_Entry {
    cap  := len(ui.scroll_cache)
    assert(cap > 0, "ui_init must be called before ui_begin_frame")
    mask := u64(cap - 1)
    slot := ui_cache_slot_hash(id) & mask
    for _ in 0 ..< cap {
        e := &ui.scroll_cache[slot]
        if !e.occupied {
            e^ = UI_Scroll_Entry{ id = id, occupied = true }
            return e
        }
        if e.id == id do return e
        slot = (slot + 1) & mask
    }
    // Reset on overflow (never panics on long-running sessions with dynamic scroll IDs).
    mem.zero_slice(ui.scroll_cache)
    e := &ui.scroll_cache[ui_cache_slot_hash(id) & mask]
    e^ = UI_Scroll_Entry{ id = id, occupied = true }
    return e
}

@(require_results)
ui_scroll_info :: proc(ui: ^UI_State, id: UI_Id) -> (offset_px, content_px, view_px: f32, ok: bool) {
    cap := len(ui.scroll_cache)
    if cap == 0 do return 0, 0, 0, false
    mask := u64(cap - 1)
    slot := ui_cache_slot_hash(id) & mask
    for _ in 0 ..< cap {
        e := &ui.scroll_cache[slot]
        if !e.occupied do return 0, 0, 0, false
        if e.id == id  do return e.offset_px, e.content_px, e.view_px, true
        slot = (slot + 1) & mask
    }
    return 0, 0, 0, false
}

// Frame-rate-independent exponential ease (`1 - exp(-speed * dt_s)`).
// Marks `ui.animating = true` while moving; snaps to `target` within `epsilon` so idle CPU returns to ~0%.
ui_anim_f32 :: proc(ui: ^UI_State, current: ^f32, target: f32, speed: f32 = 22.0, epsilon: f32 = 0.5) -> bool {
    diff := target - current^
    if math.abs(diff) <= epsilon {
        current^ = target
        return false
    }
    factor := 1.0 - math.exp(-speed * ui.dt_s)
    current^ += diff * factor
    ui.animating = true
    return true
}

ui_anim_rect :: proc(ui: ^UI_State, current: ^UI_Rect, target: UI_Rect, speed: f32 = 24.0) -> bool {
    a := ui_anim_f32(ui, &current.x_px, target.x_px, speed, 0.5)
    b := ui_anim_f32(ui, &current.y_px, target.y_px, speed, 0.5)
    c := ui_anim_f32(ui, &current.width_px, target.width_px, speed, 0.5)
    d := ui_anim_f32(ui, &current.height_px, target.height_px, speed, 0.5)
    return a || b || c || d
}

// =================================================================================================
// Frame Lifecycle
// =================================================================================================

ui_begin_frame :: proc(
    ui:              ^UI_State,
    os:              ^OS_State,
    window:          OS_Window_Handle,
    input:           ^Input_State,
    events:          ^OS_Event_Queue,
    viewport_width:  i32,
    viewport_height: i32,
    dpi_scale:       f32,
    dt_s:            f32 = 1.0 / 60.0,
) {
    assert(ui != nil)
    assert(len(ui.boxes) > 0, "ui_init must be called before ui_begin_frame")
    assert(os != nil)
    assert(input != nil)
    assert(events != nil)

    ui.os                = os
    ui.window            = window
    ui.input             = input
    ui.events            = events
    ui.viewport_size_px  = { f32(viewport_width), f32(viewport_height) }
    ui.dpi_scale         = dpi_scale
    ui.dt_s              = clamp(dt_s, 0.001, 0.05)
    ui.animating          = false
    ui.needs_redraw       = false
    ui.desired_cursor     = .Arrow
    ui.frame_start_hot    = ui.hot_id
    ui.frame_start_active = ui.active_id
    ui.frame_start_focus  = ui.focus_id
    ui.hot_id             = UI_ID_NIL

    ui.focus_step        = 0
    ui.focus_next_widget = false
    ui.first_focus_id    = UI_ID_NIL
    ui.last_focus_id     = UI_ID_NIL
    ui.prev_focus_id     = UI_ID_NIL

    ui.overlay_depth     = 0
    ui.cur_overlay_count = 0
    ui.cur_modal_active  = false

    if input_consume_key_press(events, .Tab, { .Shift }) {
        ui.focus_step = -1
    } else if input_consume_key_press(events, .Tab) {
        ui.focus_step = +1
    }

    // Seed root box (index 0) covering the full viewport.
    ui.box_count       = 1
    ui.parent_depth    = 1
    ui.parent_stack[0] = 0
    ui.boxes[0] = UI_Box{
        id               = UI_Id(0x524f4f545f554930), // "ROOT_UI0"
        parent           = -1,
        first_child      = -1,
        last_child       = -1,
        next_sibling     = -1,
        axis             = .Col,
        computed_size_px = ui.viewport_size_px,
        rect             = { 0, 0, ui.viewport_size_px.x, ui.viewport_size_px.y },
    }
}

ui_request_redraw :: proc(ui: ^UI_State) {
    ui.needs_redraw = true
}

@(require_results)
ui_end_frame :: proc(ui: ^UI_State) -> (needs_redraw: bool) {
    assert(ui != nil)
    assert(ui.parent_depth == 1, "unbalanced UI container push/pop")

    if ui.focus_step == +1 {
        if ui.focus_next_widget || ui.focus_id == UI_ID_NIL {
            ui.focus_id = ui.first_focus_id
        }
    } else if ui.focus_step == -1 && ui.focus_id == UI_ID_NIL {
        ui.focus_id = ui.last_focus_id
    }

    if .Left not_in ui.input.mouse_down {
        ui.active_id = UI_ID_NIL
    }

    // Clicking empty non-focusable space unfocuses an active text field cleanly.
    if ui.text_edit.id != UI_ID_NIL && ui.focus_id == ui.text_edit.id {
        if _, _, ok := input_consume_mouse_button(ui.events, ui.window, .Left, true); ok {
            ui.focus_id = UI_ID_NIL
        }
    }

    ui_layout_solve(ui)
    ui_draw_boxes(ui)

    modal_changed := ui.prev_modal_active != ui.cur_modal_active
    ui.prev_overlay_count = ui.cur_overlay_count
    for i in 0 ..< ui.cur_overlay_count {
        ui.prev_overlays[i] = ui.cur_overlays[i]
    }
    ui.prev_modal_active = ui.cur_modal_active

    return ui.needs_redraw ||
           ui.animating ||
           modal_changed ||
           (ui.focus_id  != ui.frame_start_focus) ||
           (ui.active_id != ui.frame_start_active) ||
           (ui.hot_id    != ui.frame_start_hot)
}

// =================================================================================================
// Generic Box Builders, Scoped Containers (`if ui_row(ui, { ... }) { ... }`), & Interaction
// =================================================================================================

ui_push_box :: proc(ui: ^UI_State, box: UI_Box) -> i32 {
    assert(ui.box_count < len(ui.boxes), "UI box capacity exceeded")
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

@(private)
ui_pop_parent :: proc(ui: ^UI_State) {
    assert(ui.parent_depth > 1, "UI parent stack underflow")
    ui.parent_depth -= 1
}

@(private)
ui_push_container :: proc(ui: ^UI_State, axis: UI_Axis, desc: UI_Box_Desc, loc: runtime.Source_Code_Location) -> bool {
    box_idx := ui_push_box(ui, UI_Box{
        id            = ui_id_from_string(ui, desc.id, loc),
        flags         = desc.flags | ui_draw_flags_from_style(desc.style),
        axis          = axis,
        cross_align   = desc.cross_align,
        size          = { desc.width, desc.height },
        min_size_px   = desc.min_size_px,
        pad_px        = desc.pad_px,
        gap_px        = desc.gap_px,
        floating_rect = desc.floating_rect,
        style         = desc.style,
    })
    ui_push_parent(ui, box_idx)
    return true
}

@(private = "file")
ui_pop_container :: proc(ui: ^UI_State, _: UI_Box_Desc, _: runtime.Source_Code_Location, entered: bool) {
    if entered do ui_pop_parent(ui)
}

@(deferred_in_out = ui_pop_container)
ui_box :: proc(ui: ^UI_State, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    return ui_push_container(ui, desc.axis, desc, loc)
}

@(deferred_in_out = ui_pop_container)
ui_row :: proc(ui: ^UI_State, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    return ui_push_container(ui, .Row, desc, loc)
}

@(deferred_in_out = ui_pop_container)
ui_col :: proc(ui: ^UI_State, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    return ui_push_container(ui, .Col, desc, loc)
}

@(deferred_in_out = ui_pop_container)
ui_floating_col :: proc(ui: ^UI_State, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    d := desc
    d.flags += { .Floating }
    return ui_push_container(ui, .Col, d, loc)
}

@(require_results)
ui_pointer_allowed :: proc(ui: ^UI_State) -> bool {
    if ui.overlay_depth > 0 do return true
    if ui.prev_modal_active do return false
    for i in 0 ..< ui.prev_overlay_count {
        if ui_rect_contains(ui.prev_overlays[i], ui.input.mouse_pos_px) {
            return false
        }
    }
    return true
}

@(require_results)
ui_has_modal :: proc(ui: ^UI_State) -> bool {
    return ui.prev_modal_active || ui.cur_modal_active
}

@(private = "file")
ui_pop_overlay :: proc(ui: ^UI_State, _: UI_Box_Desc, _: bool, _: runtime.Source_Code_Location, entered: bool) {
    if entered {
        assert(ui.overlay_depth > 0, "UI overlay stack underflow")
        ui.overlay_depth -= 1
        ui_pop_parent(ui)
    }
}

// Floating overlay container that automatically occludes background pointer & wheel hits.
// Set `modal = true` for popovers/menus/dialogs that block all background interaction while open.
@(deferred_in_out = ui_pop_overlay)
ui_overlay :: proc(ui: ^UI_State, desc: UI_Box_Desc = {}, modal := false, loc := #caller_location) -> bool {
    d := desc
    d.flags += { .Floating }
    if ui.cur_overlay_count < UI_OVERLAY_CAPACITY && d.floating_rect.width_px > 0 && d.floating_rect.height_px > 0 {
        ui.cur_overlays[ui.cur_overlay_count] = d.floating_rect
        ui.cur_overlay_count += 1
    }
    if modal do ui.cur_modal_active = true
    ui.overlay_depth += 1
    return ui_push_container(ui, .Col, d, loc)
}

@(private)
ui_push_scroll :: proc(ui: ^UI_State, axis: UI_Axis, desc: UI_Box_Desc, loc: runtime.Source_Code_Location) -> bool {
    id    := ui_id_from_string(ui, desc.id, loc)
    entry := ui_scroll_get_or_create(ui, id)

    prev_scroll := entry.offset_px
    if _, hit_rect, ok := ui_cache_get_entry(ui, id); ok && ui_pointer_allowed(ui) {
        if ui.input.mouse_window == ui.window && ui_rect_contains(hit_rect, ui.input.mouse_pos_px) && ui.input.wheel_delta != 0 {
            entry.offset_px -= ui.input.wheel_delta * 36.0 * ui.dpi_scale
        }
    }
    max_scroll := max(entry.content_px - entry.view_px, 0)
    entry.offset_px = clamp(entry.offset_px, 0, max_scroll)
    if entry.offset_px != prev_scroll {
        ui.needs_redraw = true
    }

    scroll_flag := UI_Box_Flags{ .Scroll_Y } if axis == .Col else UI_Box_Flags{ .Scroll_X }
    box_idx := ui_push_box(ui, UI_Box{
        id               = id,
        flags            = desc.flags | { .Clip_Children } | scroll_flag | ui_draw_flags_from_style(desc.style),
        axis             = axis,
        cross_align      = desc.cross_align,
        size             = { desc.width, desc.height },
        min_size_px      = desc.min_size_px,
        pad_px           = desc.pad_px,
        gap_px           = desc.gap_px,
        scroll_offset_px = entry.offset_px,
        floating_rect    = desc.floating_rect,
        style            = desc.style,
    })
    ui_push_parent(ui, box_idx)
    return true
}

// Vertically scrollable column container (mouse wheel + clamped offset + Clip_Children).
@(deferred_in_out = ui_pop_container)
ui_scroll_col :: proc(ui: ^UI_State, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    return ui_push_scroll(ui, .Col, desc, loc)
}

// Horizontally scrollable row container (mouse wheel + clamped offset + Clip_Children).
@(deferred_in_out = ui_pop_container)
ui_scroll_row :: proc(ui: ^UI_State, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    return ui_push_scroll(ui, .Row, desc, loc)
}

ui_scroll_set :: proc(ui: ^UI_State, id: UI_Id, offset_px: f32) {
    entry := ui_scroll_get_or_create(ui, id)
    prev_scroll := entry.offset_px
    entry.offset_px = clamp(offset_px, 0, max(entry.content_px - entry.view_px, 0))
    if entry.offset_px != prev_scroll {
        ui.needs_redraw = true
    }
}


ui_spacer :: proc(ui: ^UI_State, weight: f32 = 1.0, loc := #caller_location) {
    _ = ui_push_box(ui, UI_Box{
        id   = ui_id_from_string(ui, "", loc),
        size = { size_grow(weight), size_grow(weight) },
    })
}

// Flag-driven interaction against last frame's cached rect for `id`.
@(require_results)
ui_interact :: proc(ui: ^UI_State, id: UI_Id, flags: UI_Box_Flags) -> UI_Signal {
    rect, hit_rect, has_rect := ui_cache_get_entry(ui, id)
    sig := UI_Signal{ rect = rect }

    focusable := .Focusable in flags
    if focusable {
        if ui.first_focus_id == UI_ID_NIL {
            ui.first_focus_id = id
        }

        if ui.focus_step == +1 && ui.focus_next_widget {
            ui.focus_id          = id
            ui.focus_next_widget = false
            ui.focus_step        = 0
        } else if ui.focus_step == +1 && ui.focus_id == id {
            ui.focus_next_widget = true
        } else if ui.focus_step == -1 && ui.focus_id == id {
            ui.focus_id   = ui.prev_focus_id
            ui.focus_step = 0
        }

        ui.prev_focus_id = id
        ui.last_focus_id = id
    }

    pointer_interactive := .Clickable in flags || .Draggable in flags
    if has_rect && pointer_interactive {
        can_hit        := hit_rect.width_px > 0 && hit_rect.height_px > 0 && ui_pointer_allowed(ui)
        pointer_inside := can_hit && ui.input.mouse_window == ui.window && ui_rect_contains(hit_rect, ui.input.mouse_pos_px)
        if pointer_inside && (ui.active_id == UI_ID_NIL || ui.active_id == id) {
            ui.hot_id   = id
            sig.hovered = true
        }

        if can_hit && ui.active_id == UI_ID_NIL {
            min_px := [2]f32{ hit_rect.x_px, hit_rect.y_px }
            max_px := [2]f32{ hit_rect.x_px + hit_rect.width_px, hit_rect.y_px + hit_rect.height_px }
            if down_pos_px, _, ok := input_consume_mouse_button_in_rect(ui.events, ui.window, .Left, true, min_px, max_px); ok {
                ui.active_id            = id
                ui.active_drag_start_px = down_pos_px
                if focusable do ui.focus_id = id
                sig.pressed = true
            }
        }

        if ui.active_id == id {
            sig.active = true
            if .Draggable in flags {
                sig.dragging      = true
                sig.drag_start_px = ui.active_drag_start_px
                sig.drag_delta_px = input_mouse_delta_px(ui.input)
                sig.drag_total_px = ui.input.mouse_pos_px - ui.active_drag_start_px
            }
            if up_pos_px, _, ok := input_consume_mouse_button(ui.events, ui.window, .Left, false); ok {
                ui.active_id = UI_ID_NIL
                sig.active   = false
                sig.dragging = false
                if .Clickable in flags && can_hit && ui_rect_contains(hit_rect, up_pos_px) {
                    sig.clicked = true
                }
            }
        }
    }

    sig.focused = focusable && ui.focus_id == id
    if .Editable in flags && (sig.hovered || sig.active) {
        ui.desired_cursor = .IBeam
    }
    if sig.focused && .Clickable in flags && .Editable not_in flags {
        if input_consume_key_press(ui.events, .Space) || input_consume_key_press(ui.events, .Enter) {
            sig.clicked = true
        }
    }

    if sig.clicked || sig.pressed || (sig.dragging && (sig.drag_delta_px.x != 0 || sig.drag_delta_px.y != 0)) {
        ui.needs_redraw = true
    }

    return sig
}

// =================================================================================================
// Single-Line UTF-8 Text Editing Engine (Zero Heap Allocs, Clipboard, Mouse Select, Scroll)
// =================================================================================================

@(private = "file")
ui_utf8_prev_boundary :: proc(s: string, pos: int) -> int {
    i := clamp(pos, 0, len(s))
    if i == 0 do return 0
    i -= 1
    for i > 0 && (s[i] & 0xC0) == 0x80 {
        i -= 1
    }
    return i
}

@(private = "file")
ui_utf8_next_boundary :: proc(s: string, pos: int) -> int {
    i := clamp(pos, 0, len(s))
    if i >= len(s) do return len(s)
    i += 1
    for i < len(s) && (s[i] & 0xC0) == 0x80 {
        i += 1
    }
    return i
}

@(private = "file")
ui_text_edit_delete_selection :: proc(ed: ^UI_Text_Edit_State) -> bool {
    if ed.cursor == ed.mark do return false
    a := min(ed.cursor, ed.mark)
    b := max(ed.cursor, ed.mark)
    tail := ed.len - b
    if tail > 0 {
        mem.copy(&ed.buf[a], &ed.buf[b], tail)
    }
    ed.len    = a + tail
    ed.cursor = a
    ed.mark   = a
    return true
}

@(private = "file")
ui_text_edit_insert_bytes :: proc(ed: ^UI_Text_Edit_State, bytes: []u8) -> bool {
    if len(bytes) == 0 do return false
    _ = ui_text_edit_delete_selection(ed)
    if ed.len + len(bytes) > UI_TEXT_EDIT_CAPACITY do return false

    tail := ed.len - ed.cursor
    if tail > 0 {
        mem.copy(&ed.buf[ed.cursor + len(bytes)], &ed.buf[ed.cursor], tail)
    }
    mem.copy(&ed.buf[ed.cursor], raw_data(bytes), len(bytes))
    ed.len    += len(bytes)
    ed.cursor += len(bytes)
    ed.mark    = ed.cursor
    return true
}

@(private = "file")
ui_text_byte_for_x :: proc(font_px: f32, text: string, target_x_px: f32, font_id: Font_Id) -> int {
    if len(text) == 0 || target_x_px <= 0 do return 0
    prev_x: f32 = 0
    pos := 0
    for pos < len(text) {
        next_pos := ui_utf8_next_boundary(text, pos)
        next_x   := text_measure(font_px, text[:next_pos], font_id).x
        mid_x    := (prev_x + next_x) * 0.5
        if target_x_px < mid_x do return pos
        prev_x = next_x
        pos    = next_pos
    }
    return len(text)
}

ui_text_edit_string :: proc(ed: ^UI_Text_Edit_State) -> string {
    return string(ed.buf[:ed.len])
}

// Drives single-line editing for widget `id` using `UI_State.text_edit` while focused.
// Caller supplies `initial_text` (loaded when focus enters) and handles `committed` / `changed`.
ui_text_edit_step :: proc(
    ui:           ^UI_State,
    id:           UI_Id,
    sig:          UI_Signal,
    initial_text: string,
    pad_x_px:     f32,
    font_size_px: f32,
    font_id:      Font_Id,
) -> (res: UI_Text_Edit_Result) {
    defer if res.changed || res.committed || res.cancelled {
        ui.needs_redraw = true
    }
    ed      := &ui.text_edit
    scale   := ui.dpi_scale
    font_px := font_size_px * scale

    // Lost focus while this widget owned `text_edit` -> commit & release.
    if ed.id == id && !sig.focused {
        res.committed = true
        ed.id         = UI_ID_NIL
        ed.invalid    = false
        return res
    }

    if !sig.focused do return res

    // Newly focused -> load initial text into active scratch buffer.
    if ed.id != id {
        n := min(len(initial_text), UI_TEXT_EDIT_CAPACITY)
        ed^ = UI_Text_Edit_State{
            id     = id,
            len    = n,
            cursor = n,
            mark   = 0 if !sig.pressed else n, // Tab-focus selects all; click places caret below
        }
        if n > 0 do mem.copy(&ed.buf[0], raw_data(initial_text), n)
    }

    res.editing = true
    text_x0_px := sig.rect.x_px + pad_x_px * scale

    // Mouse press / drag selection
    if sig.pressed && sig.rect.width_px > 0 {
        rel_x := ui.input.mouse_pos_px.x - text_x0_px + ed.scroll_x_px
        pos   := ui_text_byte_for_x(font_px, ui_text_edit_string(ed), rel_x, font_id)
        ed.cursor = pos
        if .Shift not_in ui.input.modifiers {
            ed.mark = pos
        }
    } else if sig.dragging && sig.rect.width_px > 0 {
        rel_x := ui.input.mouse_pos_px.x - text_x0_px + ed.scroll_x_px
        ed.cursor = ui_text_byte_for_x(font_px, ui_text_edit_string(ed), rel_x, font_id)
    }

    // Navigation & selection keys
    shift := Key_Modifier_Set{ .Shift }
    ctrl  := Key_Modifier_Set{ .Ctrl }

    if input_consume_key_press(ui.events, .Left, {}, true) {
        if ed.cursor != ed.mark {
            ed.cursor = min(ed.cursor, ed.mark)
        } else {
            ed.cursor = ui_utf8_prev_boundary(ui_text_edit_string(ed), ed.cursor)
        }
        ed.mark = ed.cursor
    } else if input_consume_key_press(ui.events, .Left, shift, true) {
        ed.cursor = ui_utf8_prev_boundary(ui_text_edit_string(ed), ed.cursor)
    }

    if input_consume_key_press(ui.events, .Right, {}, true) {
        if ed.cursor != ed.mark {
            ed.cursor = max(ed.cursor, ed.mark)
        } else {
            ed.cursor = ui_utf8_next_boundary(ui_text_edit_string(ed), ed.cursor)
        }
        ed.mark = ed.cursor
    } else if input_consume_key_press(ui.events, .Right, shift, true) {
        ed.cursor = ui_utf8_next_boundary(ui_text_edit_string(ed), ed.cursor)
    }

    if input_consume_key_press(ui.events, .Home) {
        ed.cursor = 0
        ed.mark   = 0
    } else if input_consume_key_press(ui.events, .Home, shift) {
        ed.cursor = 0
    }

    if input_consume_key_press(ui.events, .End) {
        ed.cursor = ed.len
        ed.mark   = ed.len
    } else if input_consume_key_press(ui.events, .End, shift) {
        ed.cursor = ed.len
    }

    // Select All / Copy / Cut / Paste
    if input_consume_key_press(ui.events, .A, ctrl) {
        ed.mark   = 0
        ed.cursor = ed.len
    }
    if input_consume_key_press(ui.events, .C, ctrl) {
        if ed.cursor != ed.mark {
            a := min(ed.cursor, ed.mark)
            b := max(ed.cursor, ed.mark)
            _ = os_clipboard_set(ui.os, ui.window, string(ed.buf[a:b]))
        }
    }
    if input_consume_key_press(ui.events, .X, ctrl) {
        if ed.cursor != ed.mark {
            a := min(ed.cursor, ed.mark)
            b := max(ed.cursor, ed.mark)
            _ = os_clipboard_set(ui.os, ui.window, string(ed.buf[a:b]))
            if ui_text_edit_delete_selection(ed) do res.changed = true
        }
    }
    if input_consume_key_press(ui.events, .V, ctrl) {
        if clip, ok := os_clipboard_get(ui.os, ui.window, context.temp_allocator); ok && len(clip) > 0 {
            // Strip CR/LF so single-line inputs stay single-line.
            for r in clip {
                if r == '\r' || r == '\n' do continue
                enc_buf, enc_len := utf8.encode_rune(r)
                if ui_text_edit_insert_bytes(ed, enc_buf[:enc_len]) {
                    res.changed = true
                }
            }
        }
    }

    // Deletion keys
    if input_consume_key_press(ui.events, .Backspace, {}, true) ||
       input_consume_key_press(ui.events, .Backspace, shift, true) {
        if ui_text_edit_delete_selection(ed) {
            res.changed = true
        } else if ed.cursor > 0 {
            prev := ui_utf8_prev_boundary(ui_text_edit_string(ed), ed.cursor)
            ed.mark = prev
            if ui_text_edit_delete_selection(ed) do res.changed = true
        }
    }
    if input_consume_key_press(ui.events, .Delete, {}, true) {
        if ui_text_edit_delete_selection(ed) {
            res.changed = true
        } else if ed.cursor < ed.len {
            next := ui_utf8_next_boundary(ui_text_edit_string(ed), ed.cursor)
            ed.mark = next
            if ui_text_edit_delete_selection(ed) do res.changed = true
        }
    }

    // Typed characters (`WM_CHAR`)
    for _ in 0 ..< OS_EVENT_CAPACITY {
        r, ok := input_consume_text_char(ui.events, ui.window)
        if !ok do break
        enc_buf, enc_len := utf8.encode_rune(r)
        if ui_text_edit_insert_bytes(ed, enc_buf[:enc_len]) {
            res.changed = true
        }
    }

    // Commit (`Enter`) or Cancel (`Escape`)
    if input_consume_key_press(ui.events, .Enter) {
        res.committed = true
        res.editing   = false
        ui.focus_id   = UI_ID_NIL
        ed.id         = UI_ID_NIL
        ed.invalid    = false
        return res
    }
    if input_consume_key_press(ui.events, .Escape) {
        res.cancelled = true
        res.editing   = false
        ui.focus_id   = UI_ID_NIL
        ed.id         = UI_ID_NIL
        ed.invalid    = false
        return res
    }

    // Keep caret scrolled inside the visible padded box width
    inner_w_px := max(sig.rect.width_px - pad_x_px * 2 * scale, 1.0)
    caret_x_px := text_measure(font_px, string(ed.buf[:ed.cursor]), font_id).x
    if caret_x_px - ed.scroll_x_px > inner_w_px - 2 * scale {
        ed.scroll_x_px = caret_x_px - (inner_w_px - 2 * scale)
    } else if caret_x_px - ed.scroll_x_px < 0 {
        ed.scroll_x_px = caret_x_px
    }
    ed.scroll_x_px = max(ed.scroll_x_px, 0)

    return res
}

// =================================================================================================
// Non-Recursive 2-Pass Layout Solver + Generic Draw Pass
// =================================================================================================

@(private = "file")
ui_layout_solve :: proc(ui: ^UI_State) {
    scale := ui.dpi_scale

    // Pass 1 (Bottom-Up): Pre-order array walked backwards visits every child before its parent.
    for i := ui.box_count - 1; i >= 1; i -= 1 {
        b := &ui.boxes[i]
        if .Floating in b.flags {
            b.computed_size_px = { b.floating_rect.width_px, b.floating_rect.height_px }
            continue
        }

        text_size_px: [2]f32
        if .Draw_Text in b.flags && len(b.text) > 0 && b.style.font_size_px > 0 {
            text_size_px = text_measure(b.style.font_size_px * scale, b.text, b.style.font_id)
        }

        main_axis  := int(b.axis)
        cross_axis := 1 - main_axis

        children_size_px: [2]f32
        flow_child_count: u32 = 0
        for c := b.first_child; c >= 0; c = ui.boxes[c].next_sibling {
            child := &ui.boxes[c]
            if .Floating in child.flags do continue
            flow_child_count += 1
            children_size_px[main_axis] += child.computed_size_px[main_axis]
            if child.computed_size_px[cross_axis] > children_size_px[cross_axis] {
                children_size_px[cross_axis] = child.computed_size_px[cross_axis]
            }
        }
        if flow_child_count > 1 {
            children_size_px[main_axis] += b.gap_px * scale * f32(flow_child_count - 1)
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
    mem.zero_slice(ui.rect_cache)
    for i := 0; i < ui.box_count; i += 1 {
        b        := &ui.boxes[i]
        hit_rect := ui_rect_intersect_clip(b.rect, b.clip_px)
        ui_cache_put(ui, b.id, b.rect, hit_rect)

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
        if .Clip_Children in b.flags {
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
        flow_child_count: i32 = 0
        for c := b.first_child; c >= 0; c = ui.boxes[c].next_sibling {
            child := &ui.boxes[c]
            if .Floating in child.flags {
                child.rect    = child.floating_rect
                child.clip_px = child_clip
                continue
            }
            flow_child_count += 1

            switch child.size[cross_axis].kind {
            case .Percent:
                child.computed_size_px[cross_axis] = inner_size[cross_axis] * child.size[cross_axis].value
            case .Grow:
                child.computed_size_px[cross_axis] = inner_size[cross_axis]
            case .Fit, .Fixed_Px:
            }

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

        total_gaps_px := gap_px * f32(max(flow_child_count - 1, 0))
        remaining_px  := max(inner_size[main_axis] - used_non_grow_px - total_gaps_px, 0)

        is_scroll := (.Scroll_Y in b.flags && b.axis == .Col) || (.Scroll_X in b.flags && b.axis == .Row)
        cursor_main_px := inner_pos[main_axis]
        if is_scroll {
            cursor_main_px -= b.scroll_offset_px
        }
        start_main_px := cursor_main_px
        for c := b.first_child; c >= 0; c = ui.boxes[c].next_sibling {
            child := &ui.boxes[c]
            if .Floating in child.flags do continue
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

        if is_scroll {
            content_px := max(cursor_main_px - start_main_px - gap_px, 0) if flow_child_count > 0 else 0
            view_px    := inner_size[main_axis]
            entry      := ui_scroll_get_or_create(ui, b.id)
            entry.content_px = content_px
            entry.view_px    = view_px
            entry.offset_px  = clamp(entry.offset_px, 0, max(content_px - view_px, 0))
        }
    }
}

@(private = "file")
ui_draw_boxes :: proc(ui: ^UI_State) {
    scale := ui.dpi_scale

    for i := 1; i < ui.box_count; i += 1 {
        b := &ui.boxes[i]
        r := b.rect
        s := b.style

        draw_bg     := .Draw_Background in b.flags
        draw_border := .Draw_Border in b.flags
        draw_shadow := .Draw_Shadow in b.flags
        if draw_bg || draw_border || draw_shadow {
            push_primitive(Primitive_Instance{
                pos_px           = { r.x_px, r.y_px },
                size_px          = { r.width_px, r.height_px },
                radii_px         = s.radii_px * scale,
                borders_px       = s.borders_px if draw_border else {},
                clip_px          = b.clip_px,
                shadow_offset_px = (s.shadow_offset_px * scale) if draw_shadow else {},
                shadow_blur_px   = (s.shadow_blur_px * scale) if draw_shadow else 0,
                grad_stop        = s.grad_stop if draw_bg else 0,
                fill_color       = s.fill_color if draw_bg else 0,
                fill_color_mid   = s.fill_color_mid if draw_bg else 0,
                fill_color_end   = s.fill_color_end if draw_bg else 0,
                border_color     = s.border_color if draw_border else 0,
                shadow_color     = s.shadow_color if draw_shadow else 0,
                inset_color      = s.inset_color if draw_bg else 0,
                inset_px         = (s.inset_px * scale) if draw_bg else 0,
                kind_flags       = PRIM_KIND_RECT | s.kind_flags,
            })
        }

        if .Draw_Text in b.flags && len(b.text) > 0 && s.font_size_px > 0 {
            font_px := s.font_size_px * scale
            pos     := [2]f32{ r.x_px + b.pad_px.x * scale, r.y_px + b.pad_px.y * scale }
            if s.text_centered {
                text_sz := text_measure(font_px, b.text, s.font_id)
                pos.x = r.x_px + (r.width_px  - text_sz.x) * 0.5
                pos.y = r.y_px + (r.height_px - text_sz.y) * 0.5
            } else if s.text_vcentered {
                text_sz := text_measure(font_px, b.text, s.font_id)
                pos.y = r.y_px + (r.height_px - text_sz.y) * 0.5
            }
            pos.x += s.text_offset_x_px * scale
            pos.y += s.text_offset_y_px * scale

            text_clip := b.clip_px
            if .Clip_Children in b.flags {
                pad_x := b.pad_px.x * scale
                self_clip := [4]f32{
                    r.x_px + pad_x,
                    r.y_px,
                    max(r.x_px + r.width_px - pad_x, r.x_px + pad_x),
                    r.y_px + r.height_px,
                }
                if text_clip.z > text_clip.x && text_clip.w > text_clip.y {
                    text_clip = {
                        max(text_clip.x, self_clip.x),
                        max(text_clip.y, self_clip.y),
                        min(text_clip.z, self_clip.z),
                        min(text_clip.w, self_clip.w),
                    }
                } else {
                    text_clip = self_clip
                }
            }

            draw_text(pos, font_px, s.text_color, b.text, text_clip, s.font_id)
        }
    }
}
