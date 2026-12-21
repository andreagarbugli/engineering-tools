package framework

import "base:runtime"
import "core:hash"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"

// =================================================================================================
// Generic Immediate-Mode UI Core: Box Tree, UI_Box_Flags Combinators, Flexbox-Lite Layout, Signals
// (Zero OS/theme coupling — platform clipboard & keymaps plug in via UI_Platform_IO / action hooks.)
// =================================================================================================

INDEX_NONE                       :: -1
UI_BOX_NIL                       :: i32(0) // Reserved nil sentinel at boxes[0] (zero-init = valid nil)
UI_BOX_ROOT                      :: i32(1) // Viewport root container at boxes[1]

UI_BOX_CAPACITY_DEFAULT          :: 2048
UI_CACHE_CAPACITY_DEFAULT        :: 4096 // Power of 2 for bitmask probing
UI_SCROLL_CACHE_CAPACITY_DEFAULT :: 128  // Power of 2 for persistent per-container scroll offsets
UI_WRAPPED_LINES_DEFAULT         :: 2048 // Per-frame wrapped text line spans (0 heap allocs)
UI_PARENT_STACK_CAPACITY         :: 32
UI_OVERLAY_CAPACITY              :: 16
UI_LAYER_COUNT                   :: 3    // 0 = normal UI, 1 = overlays/popups/modals, 2 = tooltips
UI_WHEEL_SCROLL_STEP_PX          :: f32(36.0)

// Opt-in runtime layout/ID diagnostic flags (zero cost when empty; headless-testable counters).
UI_Debug_Flag :: enum u8 {
    Highlight_Overflow,      // Outline non-floating boxes spilling outside unclipped non-scroll parents
    Highlight_Duplicate_Ids, // Outline boxes sharing a UI_Id within the same frame
}
UI_Debug_Flags :: bit_set[UI_Debug_Flag; u8]

// Dear-ImGui-style platform IO seam so UI_State has zero direct dependency on OS_State.
UI_Platform_IO :: struct {
    user_data:     rawptr,
    clipboard_get: proc(user_data: rawptr, allocator: mem.Allocator) -> (string, bool),
    clipboard_set: proc(user_data: rawptr, text: string) -> bool,
}

// Tier-2 RAD-style custom draw hook invoked in exact Z-order after layout solve (0-frame lag).
UI_Box_Custom_Draw_Proc :: #type proc(ui: ^UI_State, box: ^UI_Box, user_data: rawptr)

#assert((UI_CACHE_CAPACITY_DEFAULT & (UI_CACHE_CAPACITY_DEFAULT - 1)) == 0)
#assert((UI_SCROLL_CACHE_CAPACITY_DEFAULT & (UI_SCROLL_CACHE_CAPACITY_DEFAULT - 1)) == 0)

UI_Desc :: struct {
    box_capacity:          int, // 0 -> UI_BOX_CAPACITY_DEFAULT
    cache_capacity:        int, // 0 -> UI_CACHE_CAPACITY_DEFAULT (must be power of 2)
    scroll_capacity:       int, // 0 -> UI_SCROLL_CACHE_CAPACITY_DEFAULT (must be power of 2)
    wrapped_line_capacity: int, // 0 -> UI_WRAPPED_LINES_DEFAULT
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
    Scroll_X,        // Offsets horizontal children by scroll_offset_px.x and tracks content width
    Scroll_Y,        // Offsets vertical children by scroll_offset_px.y and tracks content height
    Hide_Scrollbars, // Suppresses automatic scrollbar thumbs on scrollable kit containers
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

UI_Text_Overflow :: enum u8 {
    Clip,            // Default: single line clipped cleanly at bounds
    Wrap_Word,       // Multi-line word wrap with UTF-8 rune fallback
    Wrap_Char,       // Multi-line break at any character (logs / hex / narrow mono)
    Ellipsis,        // Single line truncated with "…" at the right edge
    Ellipsis_Middle, // Single line truncated in the middle: "PLC_Axis_…_Cyclic"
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
    font_size_px:     f32, // Logical px
    text_overflow:    UI_Text_Overflow,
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
    layer:            u8,             // Z-order draw layer (0 = normal, 1 = overlay/modal, 2 = tooltip)
    debug_hits:       UI_Debug_Flags, // Diagnostic flags tripped this frame (fits in struct padding)
    size:             [2]UI_Size,
    min_size_px:      [2]f32, // Logical px
    pad_px:           [2]f32, // Logical { horiz, vert }
    gap_px:           f32,     // Logical gap between children
    scroll_offset_px: [2]f32,  // Physical { x, y } scroll offset (.Scroll_X / .Scroll_Y)
    floating_rect:    UI_Rect, // Physical px (used when .Floating in flags)

    style:            UI_Box_Style,
    text:             string,
    custom_draw:      UI_Box_Custom_Draw_Proc,
    custom_draw_data: rawptr,

    // Solved physical-pixel geometry (filled by 5-pass ui_layout_solve)
    text_size_px:     [2]f32,
    first_line:       i32,
    line_count:       u16,
    line_height_px:   f32,
    computed_size_px: [2]f32,
    rect:             UI_Rect,
    clip_px:          [4]f32,
}

// Byte slice [start:end] into a UI_Box's `text` string (zero-alloc wrapped line span).
UI_Text_Line :: struct {
    start: u32,
    end:   u32,
}

UI_Rect_Cache_Entry :: struct {
    id:       UI_Id,
    rect:     UI_Rect, // Full solved layout rect (for anchoring & auto-scroll)
    hit_rect: UI_Rect, // Clipped to ancestor clip_px (for pointer hit testing)
    occupied: bool,
}

UI_Scroll_Entry :: struct {
    id:         UI_Id,
    offset_px:  [2]f32,
    content_px: [2]f32,
    view_px:    [2]f32,
    occupied:   bool,
}

UI_State :: struct {
    platform_io:          UI_Platform_IO,
    edit_action_mapper:   UI_Edit_Action_Mapper_Proc, // nil -> ui_default_edit_action_mapper
    edit_action_data:     rawptr,
    window:               OS_Window_Handle,
    input:                ^Input_State,
    events:               ^OS_Event_Queue,
    viewport_size_px:     [2]f32,
    dpi_scale:            f32,
    dt_s:                 f32,
    animating:            bool,
    needs_redraw:         bool,
    desired_cursor:       OS_Cursor,

    // Opt-in visual + headless diagnostic state (zero overhead when debug_flags == {})
    debug_flags:              UI_Debug_Flags,
    debug_overflow_count:     int,
    debug_duplicate_id_count: int,

    // 1-frame Tab capture latch (lets active multi-line editors receive Tab instead of focus-stepping)
    prev_capture_tab:     bool,
    cur_capture_tab:      bool,

    hot_id:               UI_Id,
    frame_start_hot:      UI_Id,
    active_id:            UI_Id,
    frame_start_active:   UI_Id,
    active_drag_start_px: [2]f32,
    drag_start_value:     f64,   // Scrubber start value for generic kit_drag (0 caller state)
    open_popup_id:        UI_Id, // Active dropdown/popover ID (0 caller state)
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

    // Per-frame wrapped text line spans (populated in Pass 3, drawn in ui_draw_boxes)
    wrapped_lines:        []UI_Text_Line,
    wrapped_line_count:   int,
}

ui_init :: proc(ui: ^UI_State, desc: UI_Desc = {}, allocator := context.allocator) {
    assert(ui != nil)
    ui^ = {}
    ui.allocator = allocator

    box_cap    := desc.box_capacity          if desc.box_capacity          > 0 else UI_BOX_CAPACITY_DEFAULT
    cache_cap  := desc.cache_capacity        if desc.cache_capacity        > 0 else UI_CACHE_CAPACITY_DEFAULT
    scroll_cap := desc.scroll_capacity       if desc.scroll_capacity       > 0 else UI_SCROLL_CACHE_CAPACITY_DEFAULT
    line_cap   := desc.wrapped_line_capacity if desc.wrapped_line_capacity > 0 else UI_WRAPPED_LINES_DEFAULT

    assert(box_cap > 0)
    assert(line_cap > 0)
    assert(cache_cap > 0 && (cache_cap & (cache_cap - 1)) == 0, "UI cache_capacity must be a power of 2")
    assert(scroll_cap > 0 && (scroll_cap & (scroll_cap - 1)) == 0, "UI scroll_capacity must be a power of 2")

    ui.boxes         = make([]UI_Box, box_cap, allocator)
    ui.rect_cache    = make([]UI_Rect_Cache_Entry, cache_cap, allocator)
    ui.scroll_cache  = make([]UI_Scroll_Entry, scroll_cap, allocator)
    ui.wrapped_lines = make([]UI_Text_Line, line_cap, allocator)
}

ui_shutdown :: proc(ui: ^UI_State) {
    assert(ui != nil)
    delete(ui.boxes, ui.allocator)
    delete(ui.rect_cache, ui.allocator)
    delete(ui.scroll_cache, ui.allocator)
    delete(ui.wrapped_lines, ui.allocator)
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

UI_HASH_SEED :: u64(0xcbf29ce484222325)

@(require_results)
ui_hash_combine :: proc(seed: u64, data: string) -> u64 {
    return hash.fnv64a(transmute([]u8)data, seed)
}

@(require_results)
ui_id_from_string :: proc(ui: ^UI_State, text: string, loc := #caller_location) -> UI_Id {
    parent_seed: u64 = UI_HASH_SEED
    if ui.parent_depth > 0 {
        parent_id := ui.boxes[ui.parent_stack[ui.parent_depth - 1]].id
        if parent_id != UI_ID_NIL {
            parent_seed = u64(parent_id)
        }
    }

    // "Label###stable_id" hashes only "stable_id" so focus/active survive label text changes.
    combined: u64
    if idx := strings.index(text, "###"); idx >= 0 {
        combined = ui_hash_combine(parent_seed, text[idx + 3:])
    } else if len(text) > 0 {
        combined = ui_hash_combine(parent_seed, text)
    } else {
        combined = ui_hash_combine(parent_seed, loc.file_path)
        loc_pair := [2]i32{ loc.line, loc.column }
        combined = hash.fnv64a(mem.any_to_bytes(loc_pair), combined)
    }
    return UI_Id(combined != 0 ? combined : 1)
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
    if clip_px.z <= clip_px.x || clip_px.w <= clip_px.y do return {}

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
ui_cache_put :: proc(ui: ^UI_State, id: UI_Id, rect: UI_Rect, hit_rect: UI_Rect) -> (was_duplicate: bool) {
    if id == UI_ID_NIL do return false
    cap  := len(ui.rect_cache)
    assert(cap > 0, "ui_init must be called before ui_begin_frame")
    mask := u64(cap - 1)
    slot := ui_cache_slot_hash(id) & mask
    for _ in 0 ..< cap {
        entry := &ui.rect_cache[slot]
        if !entry.occupied {
            entry^ = UI_Rect_Cache_Entry{ id = id, rect = rect, hit_rect = hit_rect, occupied = true }
            return false
        }
        if entry.id == id {
            entry^ = UI_Rect_Cache_Entry{ id = id, rect = rect, hit_rect = hit_rect, occupied = true }
            return true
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
ui_scroll_info :: proc(ui: ^UI_State, id: UI_Id) -> (offset_px, content_px, view_px: [2]f32, ok: bool) {
    cap := len(ui.scroll_cache)
    if cap == 0 do return {}, {}, {}, false
    mask := u64(cap - 1)
    slot := ui_cache_slot_hash(id) & mask
    for _ in 0 ..< cap {
        e := &ui.scroll_cache[slot]
        if !e.occupied do return {}, {}, {}, false
        if e.id == id  do return e.offset_px, e.content_px, e.view_px, true
        slot = (slot + 1) & mask
    }
    return {}, {}, {}, false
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
    assert(input != nil)
    assert(events != nil)

    ui.window                   = window
    ui.input                    = input
    ui.events                   = events
    ui.viewport_size_px         = { f32(viewport_width), f32(viewport_height) }
    ui.dpi_scale                = dpi_scale
    ui.dt_s                     = clamp(dt_s, 0.001, 0.05)
    ui.animating                = false
    ui.needs_redraw             = false
    ui.desired_cursor           = .Arrow
    ui.debug_overflow_count     = 0
    ui.debug_duplicate_id_count = 0
    ui.cur_capture_tab          = false
    ui.frame_start_hot          = ui.hot_id
    ui.frame_start_active       = ui.active_id
    ui.frame_start_focus        = ui.focus_id
    ui.hot_id                   = UI_ID_NIL

    ui.focus_step        = 0
    ui.focus_next_widget = false
    ui.first_focus_id    = UI_ID_NIL
    ui.last_focus_id     = UI_ID_NIL
    ui.prev_focus_id     = UI_ID_NIL

    ui.overlay_depth     = 0
    ui.cur_overlay_count = 0
    ui.cur_modal_active  = false

    if !ui.prev_capture_tab {
        if input_consume_key_press(events, .Tab, { .Shift }) {
            ui.focus_step = -1
        } else if input_consume_key_press(events, .Tab) {
            ui.focus_step = +1
        }
    }

    // Seed reserved nil sentinel at index 0 (diagnostic magenta if ever drawn accidentally)
    // and viewport root container at index 1 (`UI_BOX_ROOT`).
    ui.box_count       = 2
    ui.parent_depth    = 1
    ui.parent_stack[0] = UI_BOX_ROOT
    ui.boxes[UI_BOX_NIL] = UI_Box{
        style = UI_Box_Style{
            fill_color = rgba8(255, 0, 255, 255),
        },
    }
    ui.boxes[UI_BOX_ROOT] = UI_Box{
        id               = UI_Id(0x524f4f545f554930), // "ROOT_UI0"
        parent           = UI_BOX_NIL,
        first_child      = UI_BOX_NIL,
        last_child       = UI_BOX_NIL,
        next_sibling     = UI_BOX_NIL,
        axis             = .Col,
        computed_size_px = ui.viewport_size_px,
        rect             = { 0, 0, ui.viewport_size_px.x, ui.viewport_size_px.y },
        clip_px          = { 0, 0, ui.viewport_size_px.x, ui.viewport_size_px.y },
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
    ui.prev_capture_tab  = ui.cur_capture_tab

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
    if len(b.text) > 0 && .Draw_Text in b.flags {
        // Snapshot text into per-frame temp arena so stack-local caller buffers never dangle.
        b.text = strings.clone(b.text, context.temp_allocator)
    }
    b.parent       = parent_idx
    if b.layer == 0 && ui.overlay_depth > 0 {
        b.layer = u8(min(ui.overlay_depth, UI_LAYER_COUNT - 1))
    }
    b.first_child  = UI_BOX_NIL
    b.last_child   = UI_BOX_NIL
    b.next_sibling = UI_BOX_NIL
    ui.boxes[idx]  = b
    ui.box_count  += 1

    if parent.first_child == UI_BOX_NIL {
        parent.first_child = idx
        parent.last_child  = idx
    } else {
        ui.boxes[parent.last_child].next_sibling = idx
        parent.last_child = idx
    }
    parent.child_count += 1
    return idx
}

@(private)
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
ui_push_container :: proc(ui: ^UI_State, axis: UI_Axis, desc: UI_Box_Desc, loc := #caller_location) -> bool {
    id           := ui_id_from_string(ui, desc.id, loc)
    flags        := desc.flags | ui_draw_flags_from_style(desc.style)
    has_scroll_x := .Scroll_X in flags
    has_scroll_y := .Scroll_Y in flags

    scroll_offset: [2]f32
    if has_scroll_x || has_scroll_y {
        flags += { .Clip_Children }
        entry := ui_scroll_get_or_create(ui, id)
        prev  := entry.offset_px

        if _, hit_rect, ok := ui_cache_get_entry(ui, id); ok && ui_pointer_allowed(ui) {
            if ui.input.mouse_window == ui.window && ui_rect_contains(hit_rect, ui.input.mouse_pos_px) {
                if ui.input.wheel_delta.x != 0 && has_scroll_x {
                    entry.offset_px.x += ui.input.wheel_delta.x * UI_WHEEL_SCROLL_STEP_PX * ui.dpi_scale
                }
                if ui.input.wheel_delta.y != 0 {
                    step_y := ui.input.wheel_delta.y * UI_WHEEL_SCROLL_STEP_PX * ui.dpi_scale
                    if has_scroll_x && has_scroll_y {
                        if .Shift in ui.input.modifiers {
                            entry.offset_px.x -= step_y
                        } else {
                            entry.offset_px.y -= step_y
                        }
                    } else if has_scroll_y {
                        entry.offset_px.y -= step_y
                    } else {
                        entry.offset_px.x -= step_y
                    }
                }
            }
        }

        entry.offset_px.x = clamp(entry.offset_px.x, 0, max(entry.content_px.x - entry.view_px.x, 0)) if has_scroll_x else 0
        entry.offset_px.y = clamp(entry.offset_px.y, 0, max(entry.content_px.y - entry.view_px.y, 0)) if has_scroll_y else 0
        if entry.offset_px != prev {
            ui.needs_redraw = true
        }
        scroll_offset = entry.offset_px
    }

    box_idx := ui_push_box(ui, UI_Box{
        id               = id,
        flags            = flags,
        axis             = axis,
        cross_align      = desc.cross_align,
        size             = { desc.width, desc.height },
        min_size_px      = desc.min_size_px,
        pad_px           = desc.pad_px,
        gap_px           = desc.gap_px,
        scroll_offset_px = scroll_offset,
        floating_rect    = desc.floating_rect,
        style            = desc.style,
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
        ui_pop_parent(ui) // Pop overlay box
        ui_pop_parent(ui) // Pop temporary root anchor (restores caller's parent stack)
    }
}

// Floating overlay container parented to root (never clipped by scroll ancestors, always draws on top).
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
    ui_push_parent(ui, UI_BOX_ROOT) // Anchor overlay directly to root so ancestor scroll clips never cut it off
    if !ui_push_container(ui, .Col, d, loc) {
        ui_pop_parent(ui)
        ui.overlay_depth -= 1
        return false
    }
    return true
}

// Vertically scrollable column container (mouse wheel + clamped offset + Clip_Children).
@(deferred_in_out = ui_pop_container)
ui_scroll_col :: proc(ui: ^UI_State, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    d := desc
    d.flags += { .Scroll_Y }
    return ui_push_container(ui, .Col, d, loc)
}

// Horizontally scrollable row container (mouse wheel + clamped offset + Clip_Children).
@(deferred_in_out = ui_pop_container)
ui_scroll_row :: proc(ui: ^UI_State, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    d := desc
    d.flags += { .Scroll_X }
    return ui_push_container(ui, .Row, d, loc)
}

ui_scroll_set_x :: proc(ui: ^UI_State, id: UI_Id, offset_x_px: f32) {
    entry := ui_scroll_get_or_create(ui, id)
    prev  := entry.offset_px.x
    entry.offset_px.x = clamp(offset_x_px, 0, max(entry.content_px.x - entry.view_px.x, 0))
    if entry.offset_px.x != prev {
        ui.needs_redraw = true
    }
}

ui_scroll_set_y :: proc(ui: ^UI_State, id: UI_Id, offset_y_px: f32) {
    entry := ui_scroll_get_or_create(ui, id)
    prev  := entry.offset_px.y
    entry.offset_px.y = clamp(offset_y_px, 0, max(entry.content_px.y - entry.view_px.y, 0))
    if entry.offset_px.y != prev {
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
// Platform IO Helpers & Semantic Editing Keymap (Decoupled from Win32 / OS_State)
// =================================================================================================

@(require_results)
ui_clipboard_get :: proc(ui: ^UI_State, allocator := context.temp_allocator) -> (text: string, ok: bool) {
    assert(ui != nil)
    if ui.platform_io.clipboard_get == nil do return "", false
    return ui.platform_io.clipboard_get(ui.platform_io.user_data, allocator)
}

ui_clipboard_set :: proc(ui: ^UI_State, text: string) -> bool {
    assert(ui != nil)
    if ui.platform_io.clipboard_set == nil do return false
    return ui.platform_io.clipboard_set(ui.platform_io.user_data, text)
}

ui_capture_tab_next_frame :: proc(ui: ^UI_State) {
    assert(ui != nil)
    ui.cur_capture_tab = true
}

// =================================================================================================
// Non-Recursive 5-Pass Split X/Y Layout Solver (Clay-Style: Fit X -> Grow/Shrink X -> Wrap -> Y)
// =================================================================================================

@(private = "file")
ui_push_wrapped_line :: proc(ui: ^UI_State, start, end: int) -> bool {
    if ui.wrapped_line_count >= len(ui.wrapped_lines) do return false
    ui.wrapped_lines[ui.wrapped_line_count] = UI_Text_Line{ start = u32(start), end = u32(end) }
    ui.wrapped_line_count += 1
    return true
}

// Greedy word-wrap (.Wrap_Word) or character-wrap (.Wrap_Char) into ui.wrapped_lines (0 heap allocs).
@(private = "file")
ui_wrap_box_text :: proc(ui: ^UI_State, b: ^UI_Box, avail_w_px, font_px: f32) {
    text := b.text
    if len(text) == 0 do return

    font_id   := b.style.font_id
    char_only := b.style.text_overflow == .Wrap_Char
    b.first_line = i32(ui.wrapped_line_count)
    lines_added: u16 = 0

    pos := 0
    for pos < len(text) {
        if text[pos] == '\n' {
            if !ui_push_wrapped_line(ui, pos, pos) do break
            lines_added += 1
            pos += 1
            continue
        }

        line_start := pos
        line_end   := pos
        cursor     := pos

        if char_only {
            for cursor < len(text) && text[cursor] != '\n' {
                next_r := ui_utf8_next_boundary(text, cursor)
                if cursor > line_start && text_measure(font_px, text[line_start:next_r], font_id).x > avail_w_px {
                    break
                }
                cursor = next_r
            }
            if cursor == line_start && cursor < len(text) && text[cursor] != '\n' {
                cursor = ui_utf8_next_boundary(text, cursor)
            }
            line_end = cursor
            if cursor < len(text) && text[cursor] == '\n' do cursor += 1
        } else {
            for cursor < len(text) {
                if text[cursor] == '\n' {
                    line_end = cursor
                    cursor  += 1
                    break
                }

                word_start := cursor
                for word_start < len(text) && text[word_start] == ' ' {
                    word_start += 1
                }
                word_end := word_start
                for word_end < len(text) && text[word_end] != ' ' && text[word_end] != '\n' {
                    word_end += 1
                }

                if word_end == cursor {
                    cursor = word_start
                    continue
                }

                cand_w := text_measure(font_px, text[line_start:word_end], font_id).x
                if cand_w <= avail_w_px {
                    line_end = word_end
                    cursor   = word_end
                } else if line_end > line_start {
                    cursor = word_start
                    break
                } else {
                    rune_end := word_start
                    for rune_end < word_end {
                        next_r := ui_utf8_next_boundary(text, rune_end)
                        if next_r > word_end do next_r = word_end
                        if rune_end > line_start && text_measure(font_px, text[line_start:next_r], font_id).x > avail_w_px {
                            break
                        }
                        rune_end = next_r
                    }
                    if rune_end == line_start {
                        rune_end = ui_utf8_next_boundary(text, line_start)
                    }
                    line_end = rune_end
                    cursor   = rune_end
                    break
                }
            }
        }

        if !ui_push_wrapped_line(ui, line_start, line_end) do break
        lines_added += 1
        pos = cursor
    }

    b.line_count = lines_added
    base_h := b.text_size_px.y
    if base_h <= 0 {
        base_h = text_measure(font_px, "Ag", font_id).y
    }
    b.line_height_px = math.ceil(base_h * 1.25)
}

// Draws single-line text with O(glyphs) .Ellipsis or .Ellipsis_Middle truncation (0 prefix re-shaping).
@(private = "file")
ui_draw_text_ellipsis :: proc(
    pos:        [2]f32,
    avail_w_px: f32,
    font_px:    f32,
    color:      Color_Rgba8_Packed,
    text:       string,
    clip_px:    [4]f32,
    font_id:    Font_Id,
    middle:     bool,
) {
    draw_text_ellipsis(pos, avail_w_px, font_px, color, text, clip_px, font_id, middle)
}

@(private = "file")
ui_child_can_shrink :: proc(child: ^UI_Box, axis: int) -> bool {
    if .Floating in child.flags do return false
    switch child.size[axis].kind {
    case .Grow:
        return true
    case .Fit:
        // Fit boxes never crush content vertically; on X they only shrink when wrapping/ellipsizing/clipping.
        return axis == 0 && (child.style.text_overflow != .Clip || .Clip_Children in child.flags)
    case .Fixed_Px, .Percent:
        return false
    }
    return false
}

// Distributes Grow space or shrinks overflowing flexible children along `axis` (0 = X, 1 = Y).
@(private = "file")
ui_resolve_main_axis_sizes :: proc(
    ui:           ^UI_State,
    b:            ^UI_Box,
    axis:         int,
    inner_px:     f32,
    gap_px:       f32,
    allow_shrink: bool,
    scale:        f32,
) {
    used_non_grow_px: f32 = 0
    grow_weight_sum:  f32 = 0
    flow_child_count: i32 = 0

    for child_idx := b.first_child; child_idx != UI_BOX_NIL; child_idx = ui.boxes[child_idx].next_sibling {
        child := &ui.boxes[child_idx]
        if .Floating in child.flags do continue
        flow_child_count += 1

        switch child.size[axis].kind {
        case .Percent:
            child.computed_size_px[axis] = max(child.min_size_px[axis] * scale, inner_px * child.size[axis].value)
            used_non_grow_px += child.computed_size_px[axis]
        case .Grow:
            grow_weight_sum += max(child.size[axis].value, 0.0001)
        case .Fit, .Fixed_Px:
            used_non_grow_px += child.computed_size_px[axis]
        }
    }

    total_gaps_px := gap_px * f32(max(flow_child_count - 1, 0))
    remaining_px  := max(inner_px - used_non_grow_px - total_gaps_px, 0)

    total_used_px := total_gaps_px
    for child_idx := b.first_child; child_idx != UI_BOX_NIL; child_idx = ui.boxes[child_idx].next_sibling {
        child := &ui.boxes[child_idx]
        if .Floating in child.flags do continue
        if child.size[axis].kind == .Grow && grow_weight_sum > 0 {
            share := max(child.size[axis].value, 0.0001) / grow_weight_sum
            child.computed_size_px[axis] = max(child.min_size_px[axis] * scale, remaining_px * share)
        }
        total_used_px += child.computed_size_px[axis]
    }

    // Proportional shrink (clamped to min_size_px; never crushes plain .Fit or .Fixed_Px children).
    if allow_shrink && total_used_px > inner_px && flow_child_count > 0 {
        excess_px := total_used_px - inner_px
        shrinkable_sum: f32 = 0
        for child_idx := b.first_child; child_idx != UI_BOX_NIL; child_idx = ui.boxes[child_idx].next_sibling {
            child := &ui.boxes[child_idx]
            if !ui_child_can_shrink(child, axis) do continue
            min_px := child.min_size_px[axis] * scale
            shrinkable_sum += max(child.computed_size_px[axis] - min_px, 0)
        }
        if shrinkable_sum > 0 {
            ratio := min(excess_px / shrinkable_sum, 1.0)
            for child_idx := b.first_child; child_idx != UI_BOX_NIL; child_idx = ui.boxes[child_idx].next_sibling {
                child := &ui.boxes[child_idx]
                if !ui_child_can_shrink(child, axis) do continue
                min_px := child.min_size_px[axis] * scale
                can_shrink := max(child.computed_size_px[axis] - min_px, 0)
                child.computed_size_px[axis] -= can_shrink * ratio
            }
        }
    }
}

@(private = "file")
ui_measure_axis :: proc(ui: ^UI_State, axis: UI_Axis, scale: f32) {
    axis_idx    := int(axis)
    scroll_flag := UI_Box_Flag.Scroll_X if axis == .Row else .Scroll_Y

    for box_idx := ui.box_count - 1; box_idx > int(UI_BOX_ROOT); box_idx -= 1 {
        box := &ui.boxes[box_idx]
        if axis == .Row {
            box.text_size_px   = {}
            box.first_line     = 0
            box.line_count     = 0
            box.line_height_px = 0
        }

        if .Floating in box.flags {
            if axis == .Row {
                box.computed_size_px = { box.floating_rect.width_px, box.floating_rect.height_px }
            }
            continue
        }

        if axis == .Row && .Draw_Text in box.flags && len(box.text) > 0 && box.style.font_size_px > 0 {
            box.text_size_px = text_measure(box.style.font_size_px * scale, box.text, box.style.font_id)
        }

        children_px: f32 = 0
        flow_child_count: u32 = 0
        for child_idx := box.first_child; child_idx != UI_BOX_NIL; child_idx = ui.boxes[child_idx].next_sibling {
            child := &ui.boxes[child_idx]
            if .Floating in child.flags do continue
            flow_child_count += 1
            if box.axis == axis {
                children_px += child.computed_size_px[axis_idx]
            } else if child.computed_size_px[axis_idx] > children_px {
                children_px = child.computed_size_px[axis_idx]
            }
        }
        if box.axis == axis && flow_child_count > 1 {
            children_px += box.gap_px * scale * f32(flow_child_count - 1)
        }

        pad_px := box.pad_px[axis_idx] * scale
        min_px := box.min_size_px[axis_idx] * scale
        text_dim_px: f32
        if axis == .Row {
            text_dim_px = 0.0 if (box.style.text_overflow != .Clip && box.size[0].kind == .Grow) else math.ceil(box.text_size_px.x)
        } else {
            text_dim_px = f32(box.line_count) * box.line_height_px if box.line_count > 0 else box.text_size_px.y
        }
        intrinsic_px := max(text_dim_px, children_px) + pad_px * 2

        switch box.size[axis_idx].kind {
        case .Fixed_Px:
            box.computed_size_px[axis_idx] = box.size[axis_idx].value * scale
        case .Fit:
            box.computed_size_px[axis_idx] = max(intrinsic_px, min_px)
        case .Grow:
            box.computed_size_px[axis_idx] = min_px if (scroll_flag in box.flags) else max(intrinsic_px, min_px)
        case .Percent:
            box.computed_size_px[axis_idx] = min_px
        }
    }
}

@(private = "file")
ui_resolve_axis_sizes :: proc(ui: ^UI_State, box: ^UI_Box, axis: UI_Axis, inner_px, gap_px, scale: f32) {
    axis_idx    := int(axis)
    scroll_flag := UI_Box_Flag.Scroll_X if axis == .Row else .Scroll_Y

    if box.axis == axis {
        ui_resolve_main_axis_sizes(ui, box, axis_idx, inner_px, gap_px, scroll_flag not_in box.flags, scale)
        return
    }

    for child_idx := box.first_child; child_idx != UI_BOX_NIL; child_idx = ui.boxes[child_idx].next_sibling {
        child := &ui.boxes[child_idx]
        if .Floating in child.flags do continue
        child_min_px := child.min_size_px[axis_idx] * scale
        switch child.size[axis_idx].kind {
        case .Percent:
            child.computed_size_px[axis_idx] = max(child_min_px, inner_px * child.size[axis_idx].value)
        case .Grow:
            child.computed_size_px[axis_idx] = max(child_min_px, inner_px)
        case .Fit:
            if axis == .Row && child.style.text_overflow != .Clip && child.computed_size_px.x > inner_px {
                child.computed_size_px.x = max(child_min_px, inner_px)
            }
        case .Fixed_Px:
        }
    }
}

@(private = "file")
ui_layout_solve :: proc(ui: ^UI_State) {
    scale := ui.dpi_scale

    // Pass 1 (Bottom-Up X): Measure single-line text + intrinsic widths.
    ui_measure_axis(ui, .Row, scale)

    // Pass 2 (Top-Down X): Resolve Percent, Grow, & Shrink widths before text wrapping.
    for box_idx := int(UI_BOX_ROOT); box_idx < ui.box_count; box_idx += 1 {
        box := &ui.boxes[box_idx]
        if box.first_child == UI_BOX_NIL do continue
        inner_width_px := max(box.computed_size_px.x - box.pad_px.x * scale * 2, 0)
        ui_resolve_axis_sizes(ui, box, .Row, inner_width_px, box.gap_px * scale, scale)
    }

    // Pass 3 (Linear): Word/char wrap any box with .Wrap_Word or .Wrap_Char using its solved X width.
    ui.wrapped_line_count = 0
    for box_idx := int(UI_BOX_ROOT) + 1; box_idx < ui.box_count; box_idx += 1 {
        box     := &ui.boxes[box_idx]
        is_wrap := box.style.text_overflow == .Wrap_Word || box.style.text_overflow == .Wrap_Char
        if is_wrap && .Draw_Text in box.flags && len(box.text) > 0 && box.style.font_size_px > 0 {
            avail_width_px := max(box.computed_size_px.x - box.pad_px.x * 2 * scale, 1.0)
            ui_wrap_box_text(ui, box, avail_width_px, box.style.font_size_px * scale)
        }
    }

    // Pass 4 (Bottom-Up Y): Measure intrinsic heights using wrapped line counts.
    ui_measure_axis(ui, .Col, scale)

    // Pass 5 (Top-Down Y + Final Placement): Resolve Y Percent/Grow/Shrink, place rects, clip, & cache.
    mem.zero_slice(ui.rect_cache)
    check_diag := ui.debug_flags != {}
    for box_idx := int(UI_BOX_ROOT); box_idx < ui.box_count; box_idx += 1 {
        b        := &ui.boxes[box_idx]
        hit_rect := ui_rect_intersect_clip(b.rect, b.clip_px)
        was_dup  := ui_cache_put(ui, b.id, b.rect, hit_rect)
        if was_dup {
            ui.debug_duplicate_id_count += 1
            if .Highlight_Duplicate_Ids in ui.debug_flags {
                b.debug_hits += { .Highlight_Duplicate_Ids }
            }
        }

        // Detect unclipped visual spill past a non-scrollable parent container (only when enabled).
        if check_diag && box_idx > int(UI_BOX_ROOT) && b.parent != UI_BOX_NIL && .Floating not_in b.flags {
            parent_box := &ui.boxes[b.parent]
            parent_rect := parent_box.rect
            parent_clips := .Clip_Children in parent_box.flags
            overflow_x := !parent_clips && .Scroll_X not_in parent_box.flags &&
                (b.rect.x_px < parent_rect.x_px - 1.0 ||
                 b.rect.x_px + b.rect.width_px > parent_rect.x_px + parent_rect.width_px + 1.0)
            overflow_y := !parent_clips && .Scroll_Y not_in parent_box.flags &&
                (b.rect.y_px < parent_rect.y_px - 1.0 ||
                 b.rect.y_px + b.rect.height_px > parent_rect.y_px + parent_rect.height_px + 1.0)
            if overflow_x || overflow_y {
                ui.debug_overflow_count += 1
                if .Highlight_Overflow in ui.debug_flags {
                    b.debug_hits += { .Highlight_Overflow }
                }
            }
        }

        if b.first_child == UI_BOX_NIL do continue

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
            child_clip = {
                max(child_clip.x, box_clip.x),
                max(child_clip.y, box_clip.y),
                min(child_clip.z, box_clip.z),
                min(child_clip.w, box_clip.w),
            }
        }

        ui_resolve_axis_sizes(ui, b, .Col, inner_size.y, gap_px, scale)

        main_axis    := int(b.axis)
        cross_axis   := 1 - main_axis
        has_scroll_x := .Scroll_X in b.flags
        has_scroll_y := .Scroll_Y in b.flags
        scroll_main  := b.scroll_offset_px.x if main_axis == 0 else b.scroll_offset_px.y
        scroll_cross := b.scroll_offset_px.y if main_axis == 0 else b.scroll_offset_px.x

        cursor_main_px   := inner_pos[main_axis] - scroll_main
        start_main_px    := cursor_main_px
        max_cross_px     := f32(0)
        flow_child_count := i32(0)

        for child_idx := b.first_child; child_idx != UI_BOX_NIL; child_idx = ui.boxes[child_idx].next_sibling {
            child := &ui.boxes[child_idx]
            if .Floating in child.flags {
                child.rect    = child.floating_rect
                child.clip_px = child_clip
                continue
            }
            flow_child_count += 1
            if child.computed_size_px[cross_axis] > max_cross_px {
                max_cross_px = child.computed_size_px[cross_axis]
            }

            cross_slack_px := max(inner_size[cross_axis] - child.computed_size_px[cross_axis], 0)
            cross_offset_px: f32 = 0
            switch b.cross_align {
            case .Start:  cross_offset_px = 0
            case .Center: cross_offset_px = cross_slack_px * 0.5
            case .End:    cross_offset_px = cross_slack_px
            }

            pos: [2]f32
            pos[main_axis]  = math.round(cursor_main_px)
            pos[cross_axis] = math.round(inner_pos[cross_axis] + cross_offset_px - scroll_cross)

            child.rect = UI_Rect{
                x_px      = pos.x,
                y_px      = pos.y,
                width_px  = math.round(child.computed_size_px.x),
                height_px = math.round(child.computed_size_px.y),
            }
            child.clip_px = child_clip
            cursor_main_px += child.computed_size_px[main_axis] + gap_px
        }

        if has_scroll_x || has_scroll_y {
            main_content := max(cursor_main_px - start_main_px - gap_px, 0) if flow_child_count > 0 else 0
            content_2d: [2]f32
            content_2d[main_axis]  = main_content
            content_2d[cross_axis] = max_cross_px

            entry := ui_scroll_get_or_create(ui, b.id)
            entry.content_px  = content_2d
            entry.view_px     = inner_size
            entry.offset_px.x = clamp(entry.offset_px.x, 0, max(content_2d.x - inner_size.x, 0)) if has_scroll_x else 0
            entry.offset_px.y = clamp(entry.offset_px.y, 0, max(content_2d.y - inner_size.y, 0)) if has_scroll_y else 0
        }
    }
}

@(private = "file")
ui_draw_boxes :: proc(ui: ^UI_State) {
    scale := ui.dpi_scale

    for draw_layer in u8(0) ..< UI_LAYER_COUNT {
        for box_idx := int(UI_BOX_ROOT) + 1; box_idx < ui.box_count; box_idx += 1 {
            b := &ui.boxes[box_idx]
            if b.layer != draw_layer do continue
            if b.clip_px.z <= b.clip_px.x || b.clip_px.w <= b.clip_px.y do continue

        r := b.rect
        s := b.style

        // CPU AABB cull: skip completely off-screen scrolled/clipped boxes before touching GPU or text shaping.
        shadow_pad_px := (s.shadow_blur_px * 2.0 + max(abs(s.shadow_offset_px.x), abs(s.shadow_offset_px.y))) * scale if (.Draw_Shadow in b.flags) else 0.0
        if r.x_px + r.width_px + shadow_pad_px < b.clip_px.x ||
           r.x_px - shadow_pad_px > b.clip_px.z ||
           r.y_px + r.height_px + shadow_pad_px < b.clip_px.y ||
           r.y_px - shadow_pad_px > b.clip_px.w {
            continue
        }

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

        if b.custom_draw != nil {
            b.custom_draw(ui, b, b.custom_draw_data)
        }

        if .Draw_Text in b.flags && len(b.text) > 0 && s.font_size_px > 0 {
            font_px := s.font_size_px * scale
            pos     := [2]f32{ r.x_px + b.pad_px.x * scale, r.y_px + b.pad_px.y * scale }
            if s.text_centered {
                text_sz := text_measure(font_px, b.text, s.font_id)
                avail_w := max(r.width_px - b.pad_px.x * 2 * scale, 0)
                pos.x = r.x_px + b.pad_px.x * scale + max(avail_w - text_sz.x, 0) * 0.5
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
                text_clip = {
                    max(text_clip.x, self_clip.x),
                    max(text_clip.y, self_clip.y),
                    min(text_clip.z, self_clip.z),
                    min(text_clip.w, self_clip.w),
                }
            }

            if text_clip.z <= text_clip.x || text_clip.w <= text_clip.y do continue

            if b.line_count > 0 {
                for li in 0 ..< int(b.line_count) {
                    span := ui.wrapped_lines[int(b.first_line) + li]
                    if span.end > span.start {
                        line_pos := [2]f32{ pos.x, pos.y + f32(li) * b.line_height_px }
                        draw_text(line_pos, font_px, s.text_color, b.text[span.start:span.end], text_clip, s.font_id)
                    }
                }
            } else if (s.text_overflow == .Ellipsis || s.text_overflow == .Ellipsis_Middle) &&
                      b.text_size_px.x > max(r.width_px - b.pad_px.x * 2 * scale, 0) + 0.5 {
                avail_w := max(r.width_px - b.pad_px.x * 2 * scale, 0)
                ui_draw_text_ellipsis(
                    pos, avail_w, font_px, s.text_color, b.text, text_clip, s.font_id,
                    s.text_overflow == .Ellipsis_Middle,
                )
            } else {
                draw_text(pos, font_px, s.text_color, b.text, text_clip, s.font_id)
            }
        }

        // Opt-in diagnostic outline overlay (magenta = container spill, amber = duplicate UI_Id).
        if b.debug_hits != {} {
            diag_color := rgba8(255, 32, 160, 235) if (.Highlight_Overflow in b.debug_hits) else rgba8(255, 196, 0, 235)
            push_primitive(Primitive_Instance{
                pos_px       = { r.x_px, r.y_px },
                size_px      = { max(r.width_px, 2.0), max(r.height_px, 2.0) },
                borders_px   = borders_all(max(2.0 * scale, 1.0)),
                clip_px      = { 0, 0, ui.viewport_size_px.x, ui.viewport_size_px.y },
                border_color = diag_color,
                kind_flags   = PRIM_KIND_RECT,
            })
        }
        }
    }
}

// =================================================================================================
// Headless Automated UI Tests (Zero OS Window, Zero GPU — Verifies Layout, Diagnostics, & Input IO)
// =================================================================================================

@(test)
test_ui_layout_overflow_and_duplicate_id_detection :: proc(testing_ctx: ^testing.T) {
    prim_init(128)
    defer prim_shutdown()

    ui_state: UI_State
    ui_init(&ui_state)
    defer ui_shutdown(&ui_state)
    ui_state.debug_flags = { .Highlight_Overflow, .Highlight_Duplicate_Ids }

    input_state: Input_State
    event_queue: OS_Event_Queue

    // Frame 1: Clean layout -> 0 overflows, 0 duplicate IDs
    prim_reset()
    ui_begin_frame(&ui_state, {}, &input_state, &event_queue, 400, 300, 1.0)
    if ui_row(&ui_state, { id = "card_clean", width = size_px(200), height = size_px(40) }) {
        _ = ui_push_box(&ui_state, UI_Box{ id = ui_id_from_string(&ui_state, "item_a"), size = { size_px(80), size_px(20) } })
        _ = ui_push_box(&ui_state, UI_Box{ id = ui_id_from_string(&ui_state, "item_b"), size = { size_px(80), size_px(20) } })
    }
    _ = ui_end_frame(&ui_state)
    testing.expect_value(testing_ctx, ui_state.debug_overflow_count, 0)
    testing.expect_value(testing_ctx, ui_state.debug_duplicate_id_count, 0)

    // Frame 2: Intentional fixed-width child spilling past non-scroll parent + duplicate ID
    prim_reset()
    ui_begin_frame(&ui_state, {}, &input_state, &event_queue, 400, 300, 1.0)
    if ui_row(&ui_state, { id = "card_spill", width = size_px(100), height = size_px(40) }) {
        _ = ui_push_box(&ui_state, UI_Box{ id = ui_id_from_string(&ui_state, "dup_item"), size = { size_px(160), size_px(20) } })
        _ = ui_push_box(&ui_state, UI_Box{ id = ui_id_from_string(&ui_state, "dup_item"), size = { size_px(20), size_px(20) } })
    }
    _ = ui_end_frame(&ui_state)
    testing.expect(testing_ctx, ui_state.debug_overflow_count >= 1, "expected unclipped spill to be detected")
    testing.expect_value(testing_ctx, ui_state.debug_duplicate_id_count, 1)
}
