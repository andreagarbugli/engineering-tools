package framework

import "base:runtime"
import "core:hash"
import "core:math"
import "core:mem"
import "core:strings"
import "core:time"
import "base"
import "font"

// =================================================================================================
// UI Core: box tree, layout, signals
// =================================================================================================

INDEX_NONE                       :: -1
UI_BOX_NIL                       :: i32(0) // boxes[0] is never used
UI_BOX_ROOT                      :: i32(1)

UI_BOX_CAPACITY_DEFAULT          :: 2048
UI_CACHE_CAPACITY_DEFAULT        :: 4096 // Power of 2
UI_SCROLL_CACHE_CAPACITY_DEFAULT :: 128  // Power of 2
UI_WRAPPED_LINES_DEFAULT         :: 2048 // Per frame
UI_PARENT_STACK_CAPACITY         :: 32
UI_OVERLAY_CAPACITY              :: 16
UI_POINTER_PATH_CAPACITY         :: 8    // The target and its ancestors
UI_LAYER_COUNT                   :: 3    // 0 = normal, 1 = popups and dialogs, 2 = tooltips
UI_WHEEL_SCROLL_STEP_LP          :: f32(36.0)
UI_SCROLLBAR_GUTTER_LP           :: f32(10.0)
UI_DRAG_THRESHOLD_LP             :: f32(6.0)
UI_SCROLLBAR_MIN_THUMB_LP        :: f32(20.0)
UI_MENU_DEPTH_MAX                :: 4

UI_Scrollbar_Mode :: enum u8 {
    Overlay_Auto_Hide, // Default: fades when idle
    Overlay,
    Gutter,            // Room of its own, never over the content
}

// 0 -> default.
UI_Metrics :: struct {
    wheel_scroll_step_lp:   f32, // 36 px
    scrollbar_gutter_lp:    f32, // 10 px
    scrollbar_min_thumb_lp: f32, // 20 px
    drag_threshold_lp:      f32, // 6 px
    table_x_scroll_pad_lp:  f32, // 0 -> depends on the scrollbar
}

@(require_results)
ui_metric_wheel_step_lp :: proc(metrics: UI_Metrics) -> f32 {
    return metrics.wheel_scroll_step_lp if metrics.wheel_scroll_step_lp > 0 else UI_WHEEL_SCROLL_STEP_LP
}

@(require_results)
ui_metric_scrollbar_gutter_lp :: proc(metrics: UI_Metrics) -> f32 {
    return metrics.scrollbar_gutter_lp if metrics.scrollbar_gutter_lp > 0 else UI_SCROLLBAR_GUTTER_LP
}

@(require_results)
ui_metric_scrollbar_min_thumb_lp :: proc(metrics: UI_Metrics) -> f32 {
    return metrics.scrollbar_min_thumb_lp if metrics.scrollbar_min_thumb_lp > 0 else UI_SCROLLBAR_MIN_THUMB_LP
}

@(require_results)
ui_metric_drag_threshold_lp :: proc(metrics: UI_Metrics) -> f32 {
    return metrics.drag_threshold_lp if metrics.drag_threshold_lp > 0 else UI_DRAG_THRESHOLD_LP
}

@(require_results)
ui_metric_table_x_scroll_pad_lp :: proc(metrics: UI_Metrics, scrollbar_mode: UI_Scrollbar_Mode) -> f32 {
    if metrics.table_x_scroll_pad_lp > 0 do return metrics.table_x_scroll_pad_lp
    if scrollbar_mode == .Gutter do return 0.0
    return ui_metric_scrollbar_gutter_lp(metrics) + 2.0
}

UI_Debug_Flag :: enum u8 {
    Highlight_Overflow,      // Boxes outside a parent that does not clip
    Highlight_Duplicate_Ids,
}
UI_Debug_Flags :: bit_set[UI_Debug_Flag; u8]

// Keeps UI_State free of platform.State.
UI_Platform_IO :: struct {
    user_data:     rawptr,
    clipboard_get: proc(user_data: rawptr, allocator: mem.Allocator) -> (string, bool),
    clipboard_set: proc(user_data: rawptr, text: string) -> bool,
}

// Runs after layout, in Z-order.
UI_Box_Custom_Draw_Proc :: #type proc(ui: ^UI_State, box: ^UI_Box, user_data: rawptr)

#assert((UI_CACHE_CAPACITY_DEFAULT & (UI_CACHE_CAPACITY_DEFAULT - 1)) == 0)
#assert((UI_SCROLL_CACHE_CAPACITY_DEFAULT & (UI_SCROLL_CACHE_CAPACITY_DEFAULT - 1)) == 0)

UI_Desc :: struct {
    box_capacity:          int, // 0 -> default, also below
    cache_capacity:        int, // Power of 2
    scroll_capacity:       int, // Power of 2
    wrapped_line_capacity: int,
}

// Units: _lp = logical px, what apps write; _px = real px on the screen. px = lp * dpi_scale
UI_Size_Kind :: enum u8 {
    Fit,
    Fixed_Lp,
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

// NOTE(garbu): ui_begin_frame picks the topmost .Clickable/.Draggable box under the mouse, so a box that
// asks ui_interact for the pointer needs the same flags, or whatever lies below wins.
UI_Box_Flag :: enum u32 {
    Clickable,
    Focusable,       // Tab stop; Space and Enter click it
    Draggable,       // Fills sig.drag_*
    Editable,        // Space and Enter go to the text
    Draw_Background,
    Draw_Border,
    Draw_Shadow,
    Draw_Text,
    Focus_Ring,
    Clip_Children,
    Scroll_X,
    Scroll_Y,
    Hide_Scrollbars,
    Wrap_Children,   // Like flex-wrap, .Row only
    Floating,        // At floating_rect, outside the flow
    Takes_Middle,    // Middle button too (see sig.button)
    Takes_Right,     // ... and right button
    Takes_Wheel,     // The wheel goes to sig.wheel and scrolls nothing
}
UI_Box_Flags :: bit_set[UI_Box_Flag; u32]

UI_Signal :: struct {
    prev_rect:      base.Rect, // What the user saw: this frame's exists only after layout, see custom_draw
    hovered:        bool,      // Topmost control under the mouse
    hovered_within: bool,      // ... or one of its children is
    active:         bool,
    pressed:        bool,
    released:       bool,      // Inside the box or not
    clicked:        bool,
    dragging:       bool,
    button:         base.Mouse_Button, // Of `pressed`, `dragging` and `released`
    focused:        bool,
    focus_visible:  bool,      // Focused with Tab: draw the ring
    drag_start_px:  [2]f32,    // Physical px
    drag_delta_px:  [2]f32,    // This frame
    drag_total_px:  [2]f32,    // Since the start
    wheel:          [2]f32,    // Notches, with .Takes_Wheel
}

UI_Text_Overflow :: enum u8 {
    Clip,            // Default
    Wrap_Word,
    Wrap_Char,       // Logs, hex
    Ellipsis,
    Ellipsis_Middle, // "PLC_Axis_…_Cyclic"
}

// Logical px, except borders_px.
UI_Box_Style :: struct {
    fill_color:       base.Color,
    fill_color_mid:   base.Color,
    fill_color_end:   base.Color,
    grad_stop:        f32,
    border_color:     base.Color,
    borders_px:       [4]f32, // Physical px: top, right, bottom, left
    radii_lp:         [4]f32, // TL, TR, BR, BL
    shadow_color:     base.Color,
    shadow_offset_lp: [2]f32,
    shadow_blur_lp:   f32,
    inset_color:      base.Color,
    inset_lp:         f32,
    flags:            base.Primitive_Flags, // e.g. { .Hatch }

    text_color:       base.Color,
    font_id:          font.Id,
    font_size_lp:     f32,
    text_overflow:    UI_Text_Overflow,
    text_centered:    bool,
    text_vcentered:   bool, // For inputs
    text_offset_x_lp: f32,  // Horizontal scroll
    text_offset_y_lp: f32,  // e.g. while pressed
}

// Zero = .Fit, .Start. Logical px. What only some containers need, like the axis, is a parameter of theirs.
UI_Box_Desc :: struct {
    id:               string,
    id_override:      base.Id,                 // Instead of `id`, already hashed
    width:            UI_Size,
    height:           UI_Size,
    min_size_lp:      [2]f32,
    pad_lp:           [2]f32,                  // Horizontal, vertical
    gap_lp:           f32,
    cross_align:      UI_Align,
    flags:            UI_Box_Flags,
    style:            UI_Box_Style,
    custom_draw:      UI_Box_Custom_Draw_Proc, // Above the box's surface, below its children
    custom_draw_data: rawptr,
}

UI_Box_Spec :: struct {
    id:               base.Id,
    flags:            UI_Box_Flags,
    axis:             UI_Axis,
    cross_align:      UI_Align,
    layer:            u8,
    size:             [2]UI_Size,
    min_size_lp:      [2]f32,
    pad_lp:           [2]f32,
    gap_lp:           f32,
    scroll_offset_px: [2]f32,
    floating_rect:    base.Rect,      // Real px, with .Floating
    style:            UI_Box_Style,
    text:             string,
    custom_draw:      UI_Box_Custom_Draw_Proc,
    custom_draw_data: rawptr,
}

// Hot: what layout reads, in 2 cache lines.
UI_Box :: struct {
    id:               base.Id,
    flags:            UI_Box_Flags,
    parent:           i32,
    first_child:      i32,
    last_child:       i32,
    next_sibling:     i32,
    child_count:      u32,

    size:             [2]UI_Size,
    min_size_lp:      [2]f32,
    pad_lp:           [2]f32,           // Horizontal, vertical

    // Physical px, solved by ui_layout_solve (a floating_rect starts in `rect`)
    computed_size_px: [2]f32,
    rect:             base.Rect,
    clip_px:          [4]f32,
    scroll_offset_px: [2]f32,
    text_size_px:     [2]f32,
    gap_lp:           f32,
    axis:             UI_Axis,
    cross_align:      UI_Align,
    layer:            u8,               // See UI_LAYER_COUNT
    text_overflow:    UI_Text_Overflow, // Copied from the style, so layout stays out of box_draws
}
#assert(size_of(UI_Box) == 128)

// Cold: what only text measuring and drawing read.
UI_Box_Draw :: struct {
    style:            UI_Box_Style,
    text:             string,
    custom_draw:      UI_Box_Custom_Draw_Proc,
    custom_draw_data: rawptr,
    first_line:       i32,
    line_height_px:   f32,
    line_count:       u16,
    debug_hits:       UI_Debug_Flags, // This frame
}

UI_Rect_Cache_Entry :: struct {
    id:       base.Id,   // 0 = empty slot
    rect:     base.Rect,
    hit_rect: base.Rect, // Clipped by its ancestors
}
#assert(size_of(UI_Rect_Cache_Entry) == 40)

UI_Scroll_Entry :: struct {
    id:          base.Id,  // 0 = empty slot
    offset_px:   [2]f32,
    content_px:  [2]f32,
    view_px:     [2]f32,
    thumb_alpha: f32,
}
#assert(size_of(UI_Scroll_Entry) == 40)

UI_Overlay :: struct {
    rect:  base.Rect,
    layer: u8,
}

UI_TOOLTIP_TEXT_MAX :: 512

UI_Tooltip_State :: struct {
    id:          base.Id,     // Offered in this frame, 0 = none
    anchor:      base.Rect,
    text:        string,
    timed_id:    base.Id,     // The one that waits or shows
    wait_s:      f32,
    muted:       bool,        // Pressed: quiet until the mouse is on something else
    shown_at:    time.Tick,

    // Cut-off text under the mouse. Found while drawing, shown by the next frame.
    cut_id:      base.Id,
    cut_rect:    base.Rect,   // From the first letter to the end of the box
    cut_font_id: font.Id,
    cut_font_lp: f32,
    cut_text:    base.Text_Buf(UI_TOOLTIP_TEXT_MAX),
}

// The open menu: only which rows are open. The items come in every frame.
UI_Menu_State :: struct {
    id:          base.Id,                // Of the box that owns it. 0 = closed
    anchor:      base.Rect,
    align:       UI_Align,
    layer:       u8,                     // Of the owner
    level_count: int,                    // 1 + open submenus
    cursor:      [UI_MENU_DEPTH_MAX]int, // Highlighted row of each level, or INDEX_NONE
    by_mouse:    bool,                   // The cursor follows the mouse, else the keys
    picks_first: bool,                   // Opened by a key: start on the first row
    stepped:     bool,                   // Its owner was submitted this frame
    bar_step:    int,                    // Left or Right with nowhere to go: next title of the menu bar
    aim_px:      [2]f32,                 // Where the mouse left the row with the open submenu
    wait_s:      f32,
}

UI_State :: struct {
    platform_io:          UI_Platform_IO,
    edit_action_mapper:   UI_Edit_Action_Mapper_Proc, // nil -> ui_default_edit_action_mapper
    edit_action_data:     rawptr,
    prims:                ^base.Prim_Buffer,          // Not owned, like the next one
    text:                 ^font.State,
    metrics:              UI_Metrics,                 // From the theme, each frame
    focus_ring_color:     base.Color,                 // From the theme, each frame
    window:               base.Window_Handle,
    input:                ^base.Input_State,
    events:               ^base.Event_Queue,
    viewport_size_px:     [2]f32,
    dpi_scale:            f32,
    dt_s:                 f32,
    animating:            bool,
    needs_redraw:         bool,
    desired_cursor:       base.Cursor,
    scrollbar_mode:       UI_Scrollbar_Mode,
    max_layer_used:       u8,                         // 0 -> a single pass over the boxes

    // Diagnostics, off while debug_flags is empty
    debug_flags:              UI_Debug_Flags,
    debug_overflow_count:     int,
    debug_duplicate_id_count: int,

    names:                    ^UI_Names, // nil = off (ui_names.odin)

    // Past a capacity: skipped and counted
    dropped_box_count:    int,

    // Tab goes to the active multi-line editor instead of moving the focus
    prev_capture_tab:     bool,
    cur_capture_tab:      bool,

    // Decided once per frame, see ui_route_pointer
    pointer_layer_min:    u8,      // Layers below this one ignore the pointer
    pointer_floor_layer:  u8,      // Same, set by a tool
    pointer_target_id:    base.Id,
    pointer_path:         [UI_POINTER_PATH_CAPACITY]base.Id, // Target, then its ancestors
    pointer_path_count:   int,
    wheel_target_id:      base.Id, // Innermost one that can still move

    hot_id:               base.Id,
    frame_start_hot:      base.Id,
    active_id:            base.Id,
    frame_start_active:   base.Id,
    active_button:        base.Mouse_Button, // Holds active_id; .Left when nothing does
    active_drag_start_px: [2]f32,
    drag_start_value:     f64,   // For kit_drag
    menu:                 UI_Menu_State, // menu.odin
    context_layer_min:    u8,    // Like pointer_layer_min, but an open menu does not count
    tooltip:              UI_Tooltip_State,
    focus_id:             base.Id,
    frame_start_focus:    base.Id,
    text_edit:            UI_Text_Edit_State,
    text_input_active:    bool,  // A caret was drawn this frame...
    text_input_pos_px:    [2]f32, // ...here: the input method window opens next to it
    text_input_height_px: f32,
    text_edit_blur:       bool,  // A press outside: commit this frame

    // Tab and Shift+Tab
    focus_step:           i8,   // +1 or -1
    focus_step_event:     u32,  // Queue position of the Tab: typing before it belongs to the old field
    focus_next_widget:    bool,
    focus_seen:           bool, // `focus_id` was submitted this frame
    focus_by_keyboard:    bool,
    focus_anchor_id:      base.Id, // Text field that just finished: Tab goes on from it
    first_focus_id:       base.Id,
    last_focus_id:        base.Id,
    prev_focus_id:        base.Id,

    // What an open popup or dialog blocks
    overlay_depth:        int,
    prev_overlays:        [UI_OVERLAY_CAPACITY]UI_Overlay,
    prev_overlay_count:   int,
    cur_overlays:         [UI_OVERLAY_CAPACITY]UI_Overlay,
    cur_overlay_count:    int,
    prev_modal_layer:     u8, // 0 = no modal
    cur_modal_layer:      u8,

    // Allocated once
    allocator:            mem.Allocator,
    boxes:                []UI_Box,
    box_draws:            []UI_Box_Draw,
    box_count:            int,
    parent_stack:         [UI_PARENT_STACK_CAPACITY]i32,
    parent_depth:         int,

    // Last frame's rects by id
    rect_cache:           []UI_Rect_Cache_Entry,
    scroll_cache:         []UI_Scroll_Entry,

    // This frame's wrapped lines
    wrapped_lines:        []font.Line,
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
    assert(cache_cap > box_cap, "every box needs a rect cache slot, plus one empty slot to end probing")

    ui.boxes         = make([]UI_Box, box_cap, allocator)
    ui.box_draws     = make([]UI_Box_Draw, box_cap, allocator)
    ui.rect_cache    = make([]UI_Rect_Cache_Entry, cache_cap, allocator)
    ui.scroll_cache  = make([]UI_Scroll_Entry, scroll_cap, allocator)
    ui.wrapped_lines = make([]font.Line, line_cap, allocator)
}

ui_shutdown :: proc(ui: ^UI_State) {
    assert(ui != nil)
    delete(ui.boxes, ui.allocator)
    delete(ui.box_draws, ui.allocator)
    delete(ui.rect_cache, ui.allocator)
    delete(ui.scroll_cache, ui.allocator)
    delete(ui.wrapped_lines, ui.allocator)
    free(ui.names, ui.allocator)
    ui^ = {}
}

// =================================================================================================
// Text & Primitive Shortcuts
// =================================================================================================

ui_push_primitive :: proc(ui: ^UI_State, primitive: base.Primitive_Instance) {
    if ui != nil && ui.prims != nil {
        base.prim_push(ui.prims, primitive)
    }
}

@(require_results)
ui_measure_text :: proc(
    ui:           ^UI_State,
    font_size_px: f32,
    text:         string,
    font_id:      font.Id = .Sans_400,
) -> [2]f32 {
    if ui == nil || ui.text == nil do return { 0, font_size_px }
    return font.measure(ui.text, font_size_px, text, font_id)
}

ui_draw_text :: proc(
    ui:           ^UI_State,
    pos_px:       [2]f32,
    font_size_px: f32,
    color:        base.Color,
    text:         string,
    clip_px:      [4]f32  = {},
    font_id:      font.Id = .Sans_400,
) -> (advance_x_px: f32) {
    if ui == nil || ui.text == nil || ui.prims == nil do return 0
    return font.draw(ui.text, ui.prims, pos_px, font_size_px, color, text, clip_px, font_id)
}

ui_draw_text_ellipsis :: proc(
    ui:             ^UI_State,
    pos_px:         [2]f32,
    avail_width_px: f32,
    font_size_px:   f32,
    color:          base.Color,
    text:           string,
    clip_px:        [4]f32  = {},
    font_id:        font.Id = .Sans_400,
    middle:         bool    = false,
) {
    if ui == nil || ui.text == nil || ui.prims == nil do return
    font.draw_ellipsis(ui.text, ui.prims, pos_px, avail_width_px, font_size_px, color, text, clip_px, font_id, middle)
}

// =================================================================================================
// Sizes, Draw Flags & IDs
// =================================================================================================

size_fit     :: proc() -> UI_Size                 { return { .Fit, 0 } }
size_lp      :: proc(value_lp: f32) -> UI_Size    { return { .Fixed_Lp, value_lp } }
size_grow    :: proc(weight: f32 = 1.0) -> UI_Size { return { .Grow, weight } }
size_percent :: proc(fraction: f32) -> UI_Size    { return { .Percent, fraction } }

@(require_results)
ui_draw_flags_from_style :: proc(s: UI_Box_Style, has_text := false) -> UI_Box_Flags {
    flags: UI_Box_Flags
    if s.fill_color != 0 do flags += { .Draw_Background }
    if s.borders_px.x > 0 || s.borders_px.y > 0 || s.borders_px.z > 0 || s.borders_px.w > 0 {
        flags += { .Draw_Border }
    }
    if s.shadow_blur_lp > 0 do flags += { .Draw_Shadow }
    if has_text && s.font_size_lp > 0 do flags += { .Draw_Text }
    return flags
}

UI_HASH_SEED :: u64(0xcbf29ce484222325)

@(require_results)
ui_hash_combine :: proc(seed: u64, data: string) -> u64 {
    return hash.fnv64a(transmute([]u8)data, seed)
}

@(require_results)
ui_id_from_string :: proc(ui: ^UI_State, text: string, loc := #caller_location) -> base.Id {
    parent_seed: u64 = UI_HASH_SEED
    if ui.parent_depth > 0 {
        parent_id := ui.boxes[ui.parent_stack[ui.parent_depth - 1]].id
        if parent_id != base.ID_NIL {
            parent_seed = u64(parent_id)
        }
    }

    // "Label###id" hashes only "id", so the label can change.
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
    id := base.Id(combined != 0 ? combined : 1)
    if ui.names != nil do ui_name_record(ui.names, id, text, INDEX_NONE, loc)
    return id
}

// Without formatting a string.
@(require_results)
ui_id_from_int :: proc(ui: ^UI_State, tag: string, index: int, loc := #caller_location) -> base.Id {
    parent_seed: u64 = UI_HASH_SEED
    if ui.parent_depth > 0 {
        parent_id := ui.boxes[ui.parent_stack[ui.parent_depth - 1]].id
        if parent_id != base.ID_NIL {
            parent_seed = u64(parent_id)
        }
    }
    combined := ui_hash_combine(parent_seed, tag)
    idx_u64  := u64(index)
    combined  = hash.fnv64a(mem.any_to_bytes(idx_u64), combined)
    id := base.Id(combined != 0 ? combined : 1)
    if ui.names != nil do ui_name_record(ui.names, id, tag, index, loc)
    return id
}

@(require_results)
ui_display_label :: proc(text: string) -> string {
    if idx := strings.index(text, "##"); idx >= 0 {
        return text[:idx]
    }
    return text
}

// =================================================================================================
// Last-Frame Rect Cache (open addressing)
// =================================================================================================

@(private = "file")
ui_cache_slot_hash :: proc(id: base.Id) -> u64 {
    h := u64(id)
    h  = (h ~ (h >> 30)) * 0xbf58476d1ce4e5b9
    h  = (h ~ (h >> 27)) * 0x94d049bb133111eb
    return h ~ (h >> 31)
}

@(private = "file")
ui_rect_intersect_clip :: proc(r: base.Rect, clip_px: [4]f32) -> base.Rect {
    if clip_px.z <= clip_px.x || clip_px.w <= clip_px.y do return {}

    x0 := max(r.x_px, clip_px.x)
    y0 := max(r.y_px, clip_px.y)
    x1 := min(r.x_px + r.width_px, clip_px.z)
    y1 := min(r.y_px + r.height_px, clip_px.w)

    if x1 <= x0 || y1 <= y0 do return {}

    return base.Rect{ x_px = x0, y_px = y0, width_px = x1 - x0, height_px = y1 - y0 }
}

@(private = "file")
ui_cache_get_entry :: proc(ui: ^UI_State, id: base.Id) -> (rect: base.Rect, hit_rect: base.Rect, ok: bool) {
    if id == base.ID_NIL || len(ui.rect_cache) == 0 do return {}, {}, false
    cap  := len(ui.rect_cache)
    mask := u64(cap - 1)
    slot := ui_cache_slot_hash(id) & mask
    for _ in 0 ..< cap {
        entry := &ui.rect_cache[slot]
        if entry.id == base.ID_NIL do return {}, {}, false
        if entry.id == id        do return entry.rect, entry.hit_rect, true
        slot = (slot + 1) & mask
    }
    return {}, {}, false
}

@(private = "file")
ui_cache_get :: proc(ui: ^UI_State, id: base.Id) -> (rect: base.Rect, ok: bool) {
    cached_rect, _, found := ui_cache_get_entry(ui, id)
    return cached_rect, found
}

@(private = "file")
ui_cache_put :: proc(ui: ^UI_State, id: base.Id, rect: base.Rect, hit_rect: base.Rect) -> (was_duplicate: bool) {
    if id == base.ID_NIL do return false
    cap  := len(ui.rect_cache)
    assert(cap > 0, "ui_init must be called before ui_begin_frame")
    mask := u64(cap - 1)
    slot := ui_cache_slot_hash(id) & mask
    for _ in 0 ..< cap {
        entry := &ui.rect_cache[slot]
        if entry.id == base.ID_NIL {
            entry^ = UI_Rect_Cache_Entry{ id = id, rect = rect, hit_rect = hit_rect }
            return false
        }
        if entry.id == id {
            entry^ = UI_Rect_Cache_Entry{ id = id, rect = rect, hit_rect = hit_rect }
            return true
        }
        slot = (slot + 1) & mask
    }
    unreachable() // The cache is larger than box_capacity
}

@(require_results)
ui_last_rect :: proc(ui: ^UI_State, id: base.Id) -> (base.Rect, bool) {
    return ui_cache_get(ui, id)
}

@(require_results)
ui_last_hit_rect :: proc(ui: ^UI_State, id: base.Id) -> (base.Rect, bool) {
    _, hit, ok := ui_cache_get_entry(ui, id)
    return hit, ok
}

@(private = "file")
ui_scroll_get_or_create :: proc(ui: ^UI_State, id: base.Id) -> ^UI_Scroll_Entry {
    assert(id != base.ID_NIL)
    cap  := len(ui.scroll_cache)
    assert(cap > 0, "ui_init must be called before ui_begin_frame")
    mask := u64(cap - 1)
    slot := ui_cache_slot_hash(id) & mask
    for _ in 0 ..< cap {
        entry := &ui.scroll_cache[slot]
        if entry.id == base.ID_NIL {
            entry^ = UI_Scroll_Entry{ id = id }
            return entry
        }
        if entry.id == id do return entry
        slot = (slot + 1) & mask
    }
    // Full: start over.
    mem.zero_slice(ui.scroll_cache)
    entry := &ui.scroll_cache[ui_cache_slot_hash(id) & mask]
    entry^ = UI_Scroll_Entry{ id = id }
    return entry
}

@(private)
ui_scroll_entry_ptr :: proc(ui: ^UI_State, id: base.Id) -> ^UI_Scroll_Entry {
    cap := len(ui.scroll_cache)
    if cap == 0 || id == base.ID_NIL do return nil
    mask := u64(cap - 1)
    slot := ui_cache_slot_hash(id) & mask
    for _ in 0 ..< cap {
        entry := &ui.scroll_cache[slot]
        if entry.id == base.ID_NIL do return nil
        if entry.id == id        do return entry
        slot = (slot + 1) & mask
    }
    return nil
}

@(require_results)
ui_scroll_info :: proc(ui: ^UI_State, id: base.Id) -> (offset_px, content_px, view_px: [2]f32, ok: bool) {
    entry := ui_scroll_entry_ptr(ui, id)
    if entry == nil do return {}, {}, {}, false
    return entry.offset_px, entry.content_px, entry.view_px, true
}

// Same speed at any frame rate. Snaps to `target` within `epsilon`, so the app can go idle.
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

ui_anim_rect :: proc(ui: ^UI_State, current: ^base.Rect, target: base.Rect, speed: f32 = 24.0) -> bool {
    a := ui_anim_f32(ui, &current.x_px, target.x_px, speed, 0.5)
    b := ui_anim_f32(ui, &current.y_px, target.y_px, speed, 0.5)
    c := ui_anim_f32(ui, &current.width_px, target.width_px, speed, 0.5)
    d := ui_anim_f32(ui, &current.height_px, target.height_px, speed, 0.5)
    return a || b || c || d
}

// =================================================================================================
// Pointer Routing
// =================================================================================================

// Last frame's boxes. Parents come first, so on one layer the highest index is on top.
@(private = "file")
ui_pick :: proc(ui: ^UI_State, pos_px: [2]f32) -> (target, scroller: i32, layer_min: u8) {
    layer_min = max(ui.prev_modal_layer, ui.pointer_floor_layer)
    for overlay in ui.prev_overlays[:ui.prev_overlay_count] {
        if overlay.layer > layer_min && base.rect_contains(overlay.rect, pos_px) {
            layer_min = overlay.layer
        }
    }

    target_layer   := -1
    scroller_layer := -1
    for box_idx := ui.box_count - 1; box_idx > int(UI_BOX_ROOT); box_idx -= 1 {
        box   := &ui.boxes[box_idx]
        layer := int(box.layer)
        if box.layer < layer_min do continue

        wants_target   := layer > target_layer   && (.Clickable in box.flags || .Draggable in box.flags)
        wants_scroller := layer > scroller_layer && (box.flags & { .Scroll_X, .Scroll_Y, .Takes_Wheel } != {})
        if !wants_target && !wants_scroller do continue
        if !base.rect_contains(ui_rect_intersect_clip(box.rect, box.clip_px), pos_px) do continue

        if wants_target {
            target       = i32(box_idx)
            target_layer = layer
        }
        if wants_scroller {
            scroller       = i32(box_idx)
            scroller_layer = layer
        }
    }
    return target, scroller, layer_min
}

@(private = "file")
ui_box_takes_wheel :: proc(ui: ^UI_State, box: ^UI_Box) -> bool {
    if .Takes_Wheel in box.flags do return true

    entry := ui_scroll_entry_ptr(ui, box.id)
    if entry == nil do return false

    // At its end, a list lets the wheel through to the page.
    can_move :: proc(entry: ^UI_Scroll_Entry, axis: int, step: f32) -> bool {
        limit_px := entry.content_px[axis] - entry.view_px[axis]
        return entry.offset_px[axis] < limit_px - 0.5 if step > 0 else limit_px > 0.5 && entry.offset_px[axis] > 0.5
    }
    wheel    := ui.input.wheel_delta
    scroll_x := .Scroll_X in box.flags
    scroll_y := .Scroll_Y in box.flags
    if wheel.x != 0 && scroll_x && can_move(entry, 0, wheel.x) do return true
    if wheel.y == 0 do return false
    if scroll_x && (!scroll_y || .Shift in ui.input.modifiers) do return can_move(entry, 0, -wheel.y)
    return scroll_y && can_move(entry, 1, -wheel.y)
}

// Once, before any widget runs: widgets are submitted parents first, so the first to grab would be the wrong one.
@(private = "file")
ui_route_pointer :: proc(ui: ^UI_State) {
    ui.pointer_layer_min  = 0
    ui.pointer_target_id  = base.ID_NIL
    ui.pointer_path_count = 0
    ui.wheel_target_id    = base.ID_NIL
    ui.text_edit_blur     = false

    if ui.input.mouse_window == ui.window {
        target, scroller, layer_min := ui_pick(ui, ui.input.mouse_pos_px)
        ui.pointer_layer_min = layer_min
        ui.pointer_target_id = ui.boxes[target].id if target != UI_BOX_NIL else base.ID_NIL

        for box_idx := target; box_idx != UI_BOX_NIL && ui.pointer_path_count < UI_POINTER_PATH_CAPACITY; box_idx = ui.boxes[box_idx].parent {
            box := &ui.boxes[box_idx]
            if .Clickable in box.flags || .Draggable in box.flags {
                ui.pointer_path[ui.pointer_path_count] = box.id
                ui.pointer_path_count += 1
            }
        }

        if ui.input.wheel_delta != {} {
            for box_idx := scroller; box_idx != UI_BOX_NIL; box_idx = ui.boxes[box_idx].parent {
                if ui_box_takes_wheel(ui, &ui.boxes[box_idx]) {
                    ui.wheel_target_id = ui.boxes[box_idx].id
                    break
                }
            }
        }
    }

    // What was under the press, not under the mouse now.
    mask := u32(base.EVENT_CAPACITY - 1)
    for event_idx := ui.events.head; event_idx != ui.events.tail; event_idx += 1 {
        event := &ui.events.items[event_idx & mask]
        if event.kind != .Mouse_Button || !event.is_down || event.window != ui.window do continue
        target, _, layer := ui_pick(ui, event.pos_px)
        // A middle press on a button in a canvas is for the canvas: take the first box that wants it.
        for box_idx := target; box_idx != UI_BOX_NIL; box_idx = ui.boxes[box_idx].parent {
            if ui.boxes[box_idx].flags & UI_BUTTON_FLAGS[event.mouse_button] != {} {
                target = box_idx
                break
            }
        }
        event.ui_target = ui.boxes[target].id if target != UI_BOX_NIL else base.ID_NIL
        event.ui_layer  = layer
        if ui.text_edit.id != base.ID_NIL && event.ui_target != ui.text_edit.id && ui.pointer_floor_layer == 0 && ui.menu.id != ui.text_edit.id {
            ui.text_edit_blur = true
        }
    }
}

// What a box must ask for to get each button.
@(private = "file", rodata)
UI_BUTTON_FLAGS := [base.Mouse_Button]UI_Box_Flags{
    .Left   = { .Clickable, .Draggable },
    .Middle = { .Takes_Middle },
    .Right  = { .Takes_Right },
}

@(private = "file")
ui_consume_press :: proc(ui: ^UI_State, id: base.Id, flags: UI_Box_Flags, hit_rect: base.Rect) -> (pos_px: [2]f32, button: base.Mouse_Button, ok: bool) {
    mask := u32(base.EVENT_CAPACITY - 1)
    for event_idx := ui.events.head; event_idx != ui.events.tail; event_idx += 1 {
        event := &ui.events.items[event_idx & mask]
        if event.consumed || event.kind != .Mouse_Button || !event.is_down do continue
        if flags & UI_BUTTON_FLAGS[event.mouse_button] == {} || event.window != ui.window do continue
        if event.ui_target != id && !(event.ui_target == base.ID_NIL && base.rect_contains(hit_rect, event.pos_px)) do continue
        event.consumed = true
        return event.pos_px, event.mouse_button, true
    }
    return {}, .Left, false
}

// =================================================================================================
// Frame
// =================================================================================================

ui_begin_frame :: proc(
    ui:              ^UI_State,
    window:          base.Window_Handle,
    input:           ^base.Input_State,
    events:          ^base.Event_Queue,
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
    ui.dropped_box_count        = 0
    if ui.names != nil do ui_names_begin_frame(ui.names)
    ui.cur_capture_tab          = false
    ui.frame_start_hot          = ui.hot_id
    ui.frame_start_active       = ui.active_id
    ui.frame_start_focus        = ui.focus_id
    ui.hot_id                   = base.ID_NIL

    ui.focus_step        = 0
    ui.focus_step_event  = events.tail
    ui.focus_next_widget = false
    ui.focus_seen        = false
    ui.first_focus_id    = base.ID_NIL
    ui.last_focus_id     = base.ID_NIL
    ui.prev_focus_id     = base.ID_NIL
    ui.text_edit.stepped = false
    ui.text_input_active = false
    ui.tooltip.id        = base.ID_NIL

    ui.overlay_depth     = 0
    ui.cur_overlay_count = 0
    ui.cur_modal_layer   = 0

    if !ui.prev_capture_tab {
        mask := u32(base.EVENT_CAPACITY - 1)
        for event_idx := events.head; event_idx != events.tail; event_idx += 1 {
            event := &events.items[event_idx & mask]
            if event.consumed || event.kind != .Key || !event.is_down || event.key != .Tab do continue
            if event.modifiers != {} && event.modifiers != { .Shift } do continue
            event.consumed       = true
            ui.focus_step        = -1 if .Shift in event.modifiers else +1
            ui.focus_step_event  = event_idx
            ui.focus_by_keyboard = true
            if ui.focus_id == base.ID_NIL do ui.focus_id = ui.focus_anchor_id
            break
        }
    }

    ui_route_pointer(ui) // Last use of the previous frame's boxes
    ui.context_layer_min = max(ui.menu.layer, ui.pointer_floor_layer) if ui.menu.id != base.ID_NIL else ui.pointer_layer_min
    ui.menu.stepped      = false

    // The nil box is magenta, in case it is ever drawn.
    ui.max_layer_used  = 0
    ui.box_count       = 2
    ui.parent_depth    = 1
    ui.parent_stack[0] = UI_BOX_ROOT
    ui.boxes[UI_BOX_NIL]     = {}
    ui.box_draws[UI_BOX_NIL] = UI_Box_Draw{
        style = UI_Box_Style{
            fill_color = base.rgba8(255, 0, 255, 255),
        },
    }
    ui.boxes[UI_BOX_ROOT] = UI_Box{
        id               = base.Id(0x524f4f545f554930),
        parent           = UI_BOX_NIL,
        first_child      = UI_BOX_NIL,
        last_child       = UI_BOX_NIL,
        next_sibling     = UI_BOX_NIL,
        axis             = .Col,
        computed_size_px = ui.viewport_size_px,
        rect             = { 0, 0, ui.viewport_size_px.x, ui.viewport_size_px.y },
        clip_px          = { 0, 0, ui.viewport_size_px.x, ui.viewport_size_px.y },
    }
    ui.box_draws[UI_BOX_ROOT] = {}
}

ui_request_redraw :: proc(ui: ^UI_State) {
    ui.needs_redraw = true
}

@(require_results)
ui_end_frame :: proc(ui: ^UI_State) -> (needs_redraw: bool) {
    assert(ui != nil)
    assert(ui.parent_depth == 1, "unbalanced UI container push/pop")

    // Tab wraps, and starts over when the focused widget is gone or behind a modal.
    if ui.first_focus_id != base.ID_NIL {
        if ui.focus_step == +1 && (ui.focus_next_widget || !ui.focus_seen) {
            ui.focus_id = ui.first_focus_id
        } else if ui.focus_step == -1 {
            ui.focus_id = ui.last_focus_id
        }
    }

    if ui.active_button not_in ui.input.mouse_down {
        ui.active_id     = base.ID_NIL
        ui.active_button = .Left
    }

    // The edited field was not submitted: free the buffer.
    if ui.text_edit.id != base.ID_NIL && !ui.text_edit.stepped {
        if ui.focus_id == ui.text_edit.id do ui.focus_id = base.ID_NIL
        ui.text_edit.id = base.ID_NIL
    }
    if !ui.menu.stepped do ui.menu.id = base.ID_NIL // Its owner is gone

    ui_layout_solve(ui)

    // A full atlas is wiped in the middle of a draw, and the quads before it show wrong glyphs: emit again.
    first_prim       := ui.prims.count if ui.prims != nil else 0
    atlas_generation := ui.text.atlas_generation if ui.text != nil else 0
    ui_draw_boxes(ui)
    if ui.text != nil && ui.prims != nil && ui.text.atlas_generation != atlas_generation {
        ui.prims.count = first_prim
        ui_draw_boxes(ui)
        if first_prim > 0 do ui.needs_redraw = true // Text drawn by the app itself
    }

    modal_changed := ui.prev_modal_layer != ui.cur_modal_layer
    ui.prev_overlay_count = ui.cur_overlay_count
    ui.prev_overlays      = ui.cur_overlays
    ui.prev_modal_layer   = ui.cur_modal_layer
    ui.prev_capture_tab   = ui.cur_capture_tab

    return ui.needs_redraw ||
           ui.animating ||
           modal_changed ||
           (ui.focus_id  != ui.frame_start_focus) ||
           (ui.active_id != ui.frame_start_active) ||
           (ui.hot_id    != ui.frame_start_hot)
}

// =================================================================================================
// Boxes & Interaction
// =================================================================================================

// UI_BOX_NIL when the table is full: the box and all later ones are skipped and counted.
ui_push_box :: proc(ui: ^UI_State, spec: UI_Box_Spec) -> i32 {
    assert(ui.parent_depth > 0)
    assert(spec.floating_rect == {} || .Floating in spec.flags, "floating_rect needs .Floating")
    assert(spec.axis == .Row || .Wrap_Children not_in spec.flags, ".Wrap_Children only works in a row")
    if ui.box_count >= len(ui.boxes) {
        ui.dropped_box_count += 1
        return UI_BOX_NIL
    }

    idx        := i32(ui.box_count)
    parent_idx := ui.parent_stack[ui.parent_depth - 1]
    parent     := &ui.boxes[parent_idx]

    box_text := spec.text
    if len(box_text) > 0 && .Draw_Text in spec.flags {
        // Copied: the caller's buffer may be gone when it is drawn.
        box_text = strings.clone(box_text, context.temp_allocator)
    }

    layer := spec.layer
    if layer == 0 && ui.overlay_depth > 0 {
        layer = ui_layer(ui)
    }
    if layer > ui.max_layer_used {
        ui.max_layer_used = layer
    }

    ui.boxes[idx] = UI_Box{
        id               = spec.id,
        flags            = spec.flags,
        parent           = parent_idx,
        first_child      = UI_BOX_NIL,
        last_child       = UI_BOX_NIL,
        next_sibling     = UI_BOX_NIL,
        size             = spec.size,
        min_size_lp      = spec.min_size_lp,
        pad_lp           = spec.pad_lp,
        rect             = spec.floating_rect if (.Floating in spec.flags) else {},
        scroll_offset_px = spec.scroll_offset_px,
        gap_lp           = spec.gap_lp,
        axis             = spec.axis,
        cross_align      = spec.cross_align,
        layer            = layer,
        text_overflow    = spec.style.text_overflow,
    }
    ui.box_draws[idx] = UI_Box_Draw{
        style            = spec.style,
        text             = box_text,
        custom_draw      = spec.custom_draw,
        custom_draw_data = spec.custom_draw_data,
    }
    ui.box_count += 1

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

// For your own containers: every push needs its ui_pop_parent. ui_box, ui_row and ui_col pop by themselves.
ui_push_parent :: proc(ui: ^UI_State, box_idx: i32) {
    assert(ui.parent_depth < UI_PARENT_STACK_CAPACITY, "UI_PARENT_STACK_CAPACITY exceeded")
    ui.parent_stack[ui.parent_depth] = box_idx
    ui.parent_depth += 1
}

ui_pop_parent :: proc(ui: ^UI_State) {
    assert(ui.parent_depth > 1, "UI parent stack underflow")
    ui.parent_depth -= 1
}

// What every container below is made of. Later boxes go into it until ui_pop_parent.
// `floating_rect` (real px) takes it out of the flow.
ui_push_container :: proc(
    ui:            ^UI_State,
    axis:          UI_Axis,
    desc:          UI_Box_Desc      = {},
    loc            := #caller_location,
    floating_rect: Maybe(base.Rect) = nil,
) -> bool {
    assert(.Floating not_in desc.flags, "pass a floating_rect instead of .Floating")
    id    := desc.id_override if desc.id_override != base.ID_NIL else ui_id_from_string(ui, desc.id, loc)
    flags := desc.flags | ui_draw_flags_from_style(desc.style)
    rect, is_floating := floating_rect.?
    if is_floating do flags += { .Floating }

    has_scroll_x := .Scroll_X in flags
    has_scroll_y := .Scroll_Y in flags

    scroll_offset: [2]f32
    if has_scroll_x || has_scroll_y {
        flags += { .Clip_Children }
        entry := ui_scroll_get_or_create(ui, id)
        prev  := entry.offset_px

        if id == ui.wheel_target_id {
            wheel_step_px := ui_metric_wheel_step_lp(ui.metrics) * ui.dpi_scale
            step_px       := ui.input.wheel_delta * wheel_step_px
            if has_scroll_x do entry.offset_px.x += step_px.x
            if has_scroll_x && (!has_scroll_y || .Shift in ui.input.modifiers) {
                entry.offset_px.x -= step_px.y
            } else {
                entry.offset_px.y -= step_px.y
            }
        }

        entry.offset_px.x = clamp(entry.offset_px.x, 0, max(entry.content_px.x - entry.view_px.x, 0)) if has_scroll_x else 0
        entry.offset_px.y = clamp(entry.offset_px.y, 0, max(entry.content_px.y - entry.view_px.y, 0)) if has_scroll_y else 0
        if entry.offset_px != prev {
            entry.thumb_alpha = 1.0
            ui.needs_redraw   = true
        }
        scroll_offset = entry.offset_px
    }

    box_idx := ui_push_box(ui, UI_Box_Spec{
        id               = id,
        flags            = flags,
        axis             = axis,
        cross_align      = desc.cross_align,
        size             = { desc.width, desc.height },
        min_size_lp      = desc.min_size_lp,
        pad_lp           = desc.pad_lp,
        gap_lp           = desc.gap_lp,
        scroll_offset_px = scroll_offset,
        floating_rect    = rect,
        style            = desc.style,
        custom_draw      = desc.custom_draw,
        custom_draw_data = desc.custom_draw_data,
    })
    ui_push_parent(ui, box_idx)
    return true
}

@(private = "file")
ui_pop_container :: proc(ui: ^UI_State, _: UI_Box_Desc, _: runtime.Source_Code_Location, entered: bool) {
    if entered do ui_pop_parent(ui)
}

@(private = "file")
ui_pop_box :: proc(ui: ^UI_State, _: UI_Axis, _: UI_Box_Desc, _: runtime.Source_Code_Location, entered: bool) {
    if entered do ui_pop_parent(ui)
}

// For an axis that is data, e.g. a panel that stacks when narrow. Else ui_row or ui_col.
@(deferred_in_out = ui_pop_box)
ui_box :: proc(ui: ^UI_State, axis: UI_Axis, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    return ui_push_container(ui, axis, desc, loc)
}

@(deferred_in_out = ui_pop_container)
ui_row :: proc(ui: ^UI_State, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    return ui_push_container(ui, .Row, desc, loc)
}

@(deferred_in_out = ui_pop_container)
ui_col :: proc(ui: ^UI_State, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    return ui_push_container(ui, .Col, desc, loc)
}

@(private = "file")
ui_pop_floating :: proc(ui: ^UI_State, _: base.Rect, _: UI_Box_Desc, _: runtime.Source_Code_Location, entered: bool) {
    if entered do ui_pop_parent(ui)
}

@(deferred_in_out = ui_pop_floating)
ui_floating_col :: proc(ui: ^UI_State, rect: base.Rect, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    return ui_push_container(ui, .Col, desc, loc, rect)
}

// 0 outside any overlay.
@(require_results)
ui_layer :: proc(ui: ^UI_State) -> u8 {
    return u8(min(ui.overlay_depth, UI_LAYER_COUNT - 1))
}

@(require_results)
ui_pointer_allowed :: proc(ui: ^UI_State) -> bool {
    return ui_layer(ui) >= ui.pointer_layer_min
}

// False behind a modal: no keys for what cannot be clicked.
@(require_results)
ui_keyboard_allowed :: proc(ui: ^UI_State) -> bool {
    return ui_layer(ui) >= max(ui.prev_modal_layer, ui.cur_modal_layer)
}

@(require_results)
ui_has_modal :: proc(ui: ^UI_State) -> bool {
    return ui.prev_modal_layer > 0 || ui.cur_modal_layer > 0
}

@(private = "file")
ui_pop_overlay :: proc(ui: ^UI_State, _: base.Rect, _: UI_Box_Desc, _: bool, _: runtime.Source_Code_Location, entered: bool) {
    if entered {
        assert(ui.overlay_depth > 0, "UI overlay stack underflow")
        ui.overlay_depth -= 1
        ui_pop_parent(ui)
        ui_pop_parent(ui)
    }
}

// On top, never clipped by a scroll box. `modal` blocks everything below.
@(deferred_in_out = ui_pop_overlay)
ui_overlay :: proc(ui: ^UI_State, rect: base.Rect, desc: UI_Box_Desc = {}, modal := false, loc := #caller_location) -> bool {
    ui.overlay_depth += 1
    if ui.cur_overlay_count < UI_OVERLAY_CAPACITY && rect.width_px > 0 && rect.height_px > 0 {
        ui.cur_overlays[ui.cur_overlay_count] = UI_Overlay{ rect = rect, layer = ui_layer(ui) }
        ui.cur_overlay_count += 1
    }
    if modal do ui.cur_modal_layer = max(ui.cur_modal_layer, ui_layer(ui))
    ui_push_parent(ui, UI_BOX_ROOT)
    if !ui_push_container(ui, .Col, desc, loc, rect) {
        ui_pop_parent(ui)
        ui.overlay_depth -= 1
        return false
    }
    return true
}

@(deferred_in_out = ui_pop_container)
ui_scroll_col :: proc(ui: ^UI_State, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    d := desc
    d.flags += { .Scroll_Y }
    return ui_push_container(ui, .Col, d, loc)
}

@(deferred_in_out = ui_pop_container)
ui_scroll_row :: proc(ui: ^UI_State, desc: UI_Box_Desc = {}, loc := #caller_location) -> bool {
    d := desc
    d.flags += { .Scroll_X }
    return ui_push_container(ui, .Row, d, loc)
}

// For a widget that knows its new size before layout does, or scrolling is clamped to last frame's.
ui_scroll_set_content :: proc(ui: ^UI_State, id: base.Id, content_px: [2]f32) {
    ui_scroll_get_or_create(ui, id).content_px = content_px
}

ui_scroll_set_x :: proc(ui: ^UI_State, id: base.Id, offset_x_px: f32) {
    entry := ui_scroll_get_or_create(ui, id)
    prev  := entry.offset_px.x
    entry.offset_px.x = clamp(offset_x_px, 0, max(entry.content_px.x - entry.view_px.x, 0))
    if entry.offset_px.x != prev {
        ui.needs_redraw = true
    }
}

ui_scroll_set_y :: proc(ui: ^UI_State, id: base.Id, offset_y_px: f32) {
    entry := ui_scroll_get_or_create(ui, id)
    prev  := entry.offset_px.y
    entry.offset_px.y = clamp(offset_y_px, 0, max(entry.content_px.y - entry.view_px.y, 0))
    if entry.offset_px.y != prev {
        ui.needs_redraw = true
    }
}

// Just enough to show [top_px, bottom_px) of the content.
ui_scroll_show_range :: proc(ui: ^UI_State, id: base.Id, top_px, bottom_px: f32) {
    offset_px, _, view_px, has_scroll := ui_scroll_info(ui, id)
    if !has_scroll || view_px.y <= 0 do return
    if top_px < offset_px.y {
        ui_scroll_set_y(ui, id, top_px)
    } else if bottom_px > offset_px.y + view_px.y {
        ui_scroll_set_y(ui, id, bottom_px - view_px.y)
    }
}

ui_spacer :: proc(ui: ^UI_State, weight: f32 = 1.0, loc := #caller_location) {
    _ = ui_push_box(ui, UI_Box_Spec{
        id   = ui_id_from_string(ui, "", loc),
        size = { size_grow(weight), size_grow(weight) },
    })
}

// Makes `id` a Tab stop. Tables and trees call it themselves, the rest goes through ui_interact.
@(require_results)
ui_focusable :: proc(ui: ^UI_State, id: base.Id) -> (focused: bool) {
    if !ui_keyboard_allowed(ui) do return false

    if ui.first_focus_id == base.ID_NIL do ui.first_focus_id = id
    if ui.focus_id == id              do ui.focus_seen = true

    if ui.focus_step == +1 && ui.focus_next_widget {
        ui.focus_id          = id
        ui.focus_seen        = true
        ui.focus_next_widget = false
        ui.focus_step        = 0
    } else if ui.focus_step == +1 && ui.focus_id == id {
        ui.focus_next_widget = true
    } else if ui.focus_step == -1 && ui.focus_id == id && ui.prev_focus_id != base.ID_NIL {
        ui.focus_id   = ui.prev_focus_id // First widget: ui_end_frame wraps to the last
        ui.focus_step = 0
    }

    ui.prev_focus_id = id
    ui.last_focus_id = id
    return ui.focus_id == id
}

// Uses last frame's rect.
@(require_results)
ui_interact :: proc(ui: ^UI_State, id: base.Id, flags: UI_Box_Flags) -> UI_Signal {
    rect, hit_rect, has_rect := ui_cache_get_entry(ui, id)
    sig := UI_Signal{ prev_rect = rect }

    focusable := .Focusable in flags
    if focusable do _ = ui_focusable(ui, id)

    pointer_interactive := .Clickable in flags || .Draggable in flags
    if has_rect && pointer_interactive {
        can_hit := hit_rect.width_px > 0 && hit_rect.height_px > 0 && ui_pointer_allowed(ui)
        inside  := can_hit && ui.input.mouse_window == ui.window && base.rect_contains(hit_rect, ui.input.mouse_pos_px)
        if inside && (ui.active_id == base.ID_NIL || ui.active_id == id) {
            sig.hovered        = ui.pointer_target_id == id || ui.pointer_target_id == base.ID_NIL
            sig.hovered_within = sig.hovered
            for path_idx in 0 ..< ui.pointer_path_count {
                if ui.pointer_path[path_idx] == id do sig.hovered_within = true
            }
            if sig.hovered do ui.hot_id = id
        }

        if can_hit && ui.active_id == base.ID_NIL {
            if down_pos_px, button, ok := ui_consume_press(ui, id, flags, hit_rect); ok {
                ui.active_id            = id
                ui.active_button        = button
                ui.active_drag_start_px = down_pos_px
                ui.focus_by_keyboard    = false
                ui.tooltip.muted        = true
                if focusable do ui.focus_id = id
                sig.pressed = true
            }
        }

        if ui.active_id == id {
            sig.active = true
            sig.button = ui.active_button
            up_pos_px, _, went_up := base.input_consume_mouse_button(ui.events, ui.window, ui.active_button, false)
            if .Draggable in flags {
                // From the press to the release, not from last frame's mouse: a fast mouse covers many px in between.
                from_px := ui.active_drag_start_px if sig.pressed else ui.input.prev_mouse_pos_px
                to_px   := up_pos_px if went_up else ui.input.mouse_pos_px
                sig.dragging      = !went_up
                sig.drag_start_px = ui.active_drag_start_px
                sig.drag_delta_px = to_px - from_px
                sig.drag_total_px = to_px - ui.active_drag_start_px
            }
            if went_up {
                ui.active_id     = base.ID_NIL
                ui.active_button = .Left
                sig.active       = false
                sig.released     = true
                if .Clickable in flags && can_hit && base.rect_contains(hit_rect, up_pos_px) {
                    sig.clicked = true
                }
            }
        }
    }

    if .Takes_Wheel in flags && ui.wheel_target_id == id {
        sig.wheel       = ui.input.wheel_delta
        ui.needs_redraw = true
    }

    owns_menu        := ui.menu.id == id // Keeps the focus, but the keys go to the menu
    sig.focused       = focusable && ui.focus_id == id && (ui_keyboard_allowed(ui) || owns_menu)
    sig.focus_visible = sig.focused && ui.focus_by_keyboard
    if .Editable in flags && (sig.hovered || sig.active) {
        ui.desired_cursor = .IBeam
    }
    if sig.focused && !owns_menu && .Clickable in flags && .Editable not_in flags {
        if base.input_consume_key_press(ui.events, .Space) || base.input_consume_key_press(ui.events, .Enter) {
            sig.clicked = true
        }
    }

    if sig.clicked || sig.pressed || (sig.dragging && (sig.drag_delta_px.x != 0 || sig.drag_delta_px.y != 0)) {
        ui.needs_redraw = true
    }

    return sig
}

// =================================================================================================
// Clipboard & Editing Keys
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
// Layout (5 passes: fit X, grow and shrink X, wrap, fit Y, place)
// =================================================================================================

// Lines go into ui.wrapped_lines.
@(private = "file")
ui_wrap_box_text :: proc(ui: ^UI_State, box: ^UI_Box, draw: ^UI_Box_Draw, avail_w_px, font_px: f32) {
    text := draw.text
    if len(text) == 0 do return

    font_id       := draw.style.font_id
    char_only     := box.text_overflow == .Wrap_Char
    draw.first_line = i32(ui.wrapped_line_count)
    lines_added   := u16(0)
    line_height_px := box.text_size_px.y

    pos := 0
    for pos <= len(text) {
        if ui.wrapped_line_count >= len(ui.wrapped_lines) do break

        hard_end := pos
        for hard_end < len(text) && text[hard_end] != '\n' {
            hard_end += 1
        }
        hard_line := text[pos:hard_end]
        out_slice := ui.wrapped_lines[ui.wrapped_line_count:]
        added, measured_h := font.wrap_hard_line(
            ui.text, font_px, hard_line, avail_w_px, font_id, u32(pos), out_slice, char_only,
        )
        if measured_h > 0 do line_height_px = measured_h
        ui.wrapped_line_count += added
        lines_added           += u16(added)

        if hard_end >= len(text) do break
        pos = hard_end + 1
        if pos == len(text) do break
    }

    draw.line_count = lines_added
    if line_height_px <= 0 {
        line_height_px = ui_measure_text(ui, font_px, "Ag", font_id).y
    }
    draw.line_height_px = math.ceil(line_height_px * 1.25)
}

@(private = "file")
ui_child_can_shrink :: proc(child: ^UI_Box, axis: int) -> bool {
    if .Floating in child.flags do return false
    switch child.size[axis].kind {
    case .Grow:
        return true
    case .Fit:
        // .Fit never shrinks in Y, and in X only if it wraps, clips or shortens its text.
        return axis == 0 && (child.text_overflow != .Clip || .Clip_Children in child.flags)
    case .Fixed_Lp, .Percent:
        return false
    }
    return false
}

// A percent child carries its share of the gaps, so 25 + 50 + 25 % fill a row exactly.
@(private = "file", require_results)
ui_percent_px :: proc(inner_px, gap_px, fraction: f32) -> f32 {
    return max((inner_px + gap_px) * fraction - gap_px, 0)
}

// `axis`: 0 = X, 1 = Y.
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
            child.computed_size_px[axis] = max(child.min_size_lp[axis] * scale, ui_percent_px(inner_px, gap_px, child.size[axis].value))
            used_non_grow_px += child.computed_size_px[axis]
        case .Grow:
            grow_weight_sum += max(child.size[axis].value, 0.0001)
        case .Fit, .Fixed_Lp:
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
            child.computed_size_px[axis] = max(child.min_size_lp[axis] * scale, remaining_px * share)
        }
        total_used_px += child.computed_size_px[axis]
    }

    // In proportion, down to min_size_lp.
    if allow_shrink && total_used_px > inner_px && flow_child_count > 0 {
        excess_px := total_used_px - inner_px
        shrinkable_sum: f32 = 0
        for child_idx := b.first_child; child_idx != UI_BOX_NIL; child_idx = ui.boxes[child_idx].next_sibling {
            child := &ui.boxes[child_idx]
            if !ui_child_can_shrink(child, axis) do continue
            min_px := child.min_size_lp[axis] * scale
            shrinkable_sum += max(child.computed_size_px[axis] - min_px, 0)
        }
        if shrinkable_sum > 0 {
            ratio := min(excess_px / shrinkable_sum, 1.0)
            for child_idx := b.first_child; child_idx != UI_BOX_NIL; child_idx = ui.boxes[child_idx].next_sibling {
                child := &ui.boxes[child_idx]
                if !ui_child_can_shrink(child, axis) do continue
                min_px := child.min_size_lp[axis] * scale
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
            box.text_size_px = {}
            if .Draw_Text in box.flags {
                draw := &ui.box_draws[box_idx]
                if len(draw.text) > 0 && draw.style.font_size_lp > 0 {
                    box.text_size_px = ui_measure_text(ui, draw.style.font_size_lp * scale, draw.text, draw.style.font_id)
                }
            }
        }

        if .Floating in box.flags {
            if axis == .Row {
                box.computed_size_px = { box.rect.width_px, box.rect.height_px }
            }
            continue
        }

        children_px: f32 = 0
        flow_child_count: u32 = 0
        is_wrap_row := box.axis == .Row && .Wrap_Children in box.flags
        if is_wrap_row && axis == .Col {
            // Pass 4 for .Wrap_Children: the sum of its lines.
            inner_width_px := max(box.computed_size_px.x - box.pad_lp.x * 2 * scale, 1.0)
            gap_px         := box.gap_lp * scale
            line_x_px      := f32(0)
            line_h_px      := f32(0)
            line_count     := 0
            for child_idx := box.first_child; child_idx != UI_BOX_NIL; child_idx = ui.boxes[child_idx].next_sibling {
                child := &ui.boxes[child_idx]
                if .Floating in child.flags do continue
                child_w := child.computed_size_px.x
                child_h := child.computed_size_px.y
                if line_x_px > 0 && line_x_px + gap_px + child_w > inner_width_px + 0.5 {
                    children_px += line_h_px
                    line_count  += 1
                    line_x_px    = child_w
                    line_h_px    = child_h
                } else {
                    if line_x_px > 0 do line_x_px += gap_px
                    line_x_px += child_w
                    if child_h > line_h_px do line_h_px = child_h
                }
            }
            if line_x_px > 0 || line_h_px > 0 {
                children_px += line_h_px
                line_count  += 1
            }
            if line_count > 1 {
                children_px += gap_px * f32(line_count - 1)
            }
        } else {
            for child_idx := box.first_child; child_idx != UI_BOX_NIL; child_idx = ui.boxes[child_idx].next_sibling {
                child := &ui.boxes[child_idx]
                if .Floating in child.flags do continue
                flow_child_count += 1
                if box.axis == axis && !is_wrap_row {
                    children_px += child.computed_size_px[axis_idx]
                } else if child.computed_size_px[axis_idx] > children_px {
                    children_px = child.computed_size_px[axis_idx]
                }
            }
            if box.axis == axis && !is_wrap_row && flow_child_count > 1 {
                children_px += box.gap_lp * scale * f32(flow_child_count - 1)
            }
        }

        pad_px := box.pad_lp[axis_idx] * scale
        min_px := box.min_size_lp[axis_idx] * scale
        text_dim_px: f32
        if axis == .Row {
            text_dim_px = 0.0 if (box.text_overflow != .Clip && box.size[0].kind == .Grow) else math.ceil(box.text_size_px.x)
        } else if .Draw_Text in box.flags && (box.text_overflow == .Wrap_Word || box.text_overflow == .Wrap_Char) {
            draw := &ui.box_draws[box_idx]
            text_dim_px = f32(draw.line_count) * draw.line_height_px if draw.line_count > 0 else box.text_size_px.y
        } else {
            text_dim_px = box.text_size_px.y
        }
        intrinsic_px := max(text_dim_px, children_px) + pad_px * 2

        switch box.size[axis_idx].kind {
        case .Fixed_Lp:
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
        if axis == .Row && .Wrap_Children in box.flags {
            for child_idx := box.first_child; child_idx != UI_BOX_NIL; child_idx = ui.boxes[child_idx].next_sibling {
                child := &ui.boxes[child_idx]
                if .Floating in child.flags do continue
                child_min_px := child.min_size_lp.x * scale
                switch child.size[0].kind {
                case .Percent:
                    child.computed_size_px.x = max(child_min_px, ui_percent_px(inner_px, gap_px, child.size[0].value))
                case .Grow:
                    // At least their own width, so the others wrap.
                    child.computed_size_px.x = clamp(max(child.computed_size_px.x, child_min_px), child_min_px, max(inner_px, child_min_px))
                case .Fit:
                    if child.computed_size_px.x > inner_px && ui_child_can_shrink(child, 0) {
                        child.computed_size_px.x = max(child_min_px, inner_px)
                    }
                case .Fixed_Lp:
                }
            }
            return
        }
        ui_resolve_main_axis_sizes(ui, box, axis_idx, inner_px, gap_px, scroll_flag not_in box.flags, scale)
        return
    }

    for child_idx := box.first_child; child_idx != UI_BOX_NIL; child_idx = ui.boxes[child_idx].next_sibling {
        child := &ui.boxes[child_idx]
        if .Floating in child.flags do continue
        child_min_px := child.min_size_lp[axis_idx] * scale
        switch child.size[axis_idx].kind {
        case .Percent:
            child.computed_size_px[axis_idx] = max(child_min_px, inner_px * child.size[axis_idx].value)
        case .Grow:
            child.computed_size_px[axis_idx] = max(child_min_px, inner_px)
        case .Fit:
            if axis == .Row && child.text_overflow != .Clip && child.computed_size_px.x > inner_px {
                child.computed_size_px.x = max(child_min_px, inner_px)
            }
        case .Fixed_Lp:
        }
    }
}

// Rounds edges, not sizes: neighbours share an edge, so rows of 27.5 px neither overlap nor leave a gap.
@(private = "file")
ui_snap_rect :: proc(pos_px, size_px: [2]f32) -> base.Rect {
    x0 := math.round(pos_px.x)
    y0 := math.round(pos_px.y)
    return base.Rect{
        x_px      = x0,
        y_px      = y0,
        width_px  = math.round(pos_px.x + size_px.x) - x0,
        height_px = math.round(pos_px.y + size_px.y) - y0,
    }
}

@(private = "file")
ui_layout_solve :: proc(ui: ^UI_State) {
    scale := ui.dpi_scale

    // 1. Widths, bottom up
    ui_measure_axis(ui, .Row, scale)

    // 2. Grow and shrink widths, top down
    for box_idx := int(UI_BOX_ROOT); box_idx < ui.box_count; box_idx += 1 {
        box := &ui.boxes[box_idx]
        if box.first_child == UI_BOX_NIL do continue
        inner_width_px := max(box.computed_size_px.x - box.pad_lp.x * scale * 2, 0)
        ui_resolve_axis_sizes(ui, box, .Row, inner_width_px, box.gap_lp * scale, scale)
    }

    // 3. Wrap text
    ui.wrapped_line_count = 0
    for box_idx := int(UI_BOX_ROOT) + 1; box_idx < ui.box_count; box_idx += 1 {
        box     := &ui.boxes[box_idx]
        is_wrap := box.text_overflow == .Wrap_Word || box.text_overflow == .Wrap_Char
        if is_wrap && .Draw_Text in box.flags {
            draw := &ui.box_draws[box_idx]
            if len(draw.text) > 0 && draw.style.font_size_lp > 0 {
                avail_width_px := max(box.computed_size_px.x - box.pad_lp.x * 2 * scale, 1.0)
                ui_wrap_box_text(ui, box, draw, avail_width_px, draw.style.font_size_lp * scale)
            }
        }
    }

    // 4. Heights, bottom up
    ui_measure_axis(ui, .Col, scale)

    // 5. Grow and shrink heights, place, clip and cache, top down
    mem.zero_slice(ui.rect_cache)
    check_diag := ui.debug_flags != {}
    for box_idx := int(UI_BOX_ROOT); box_idx < ui.box_count; box_idx += 1 {
        box      := &ui.boxes[box_idx]
        hit_rect := ui_rect_intersect_clip(box.rect, box.clip_px)
        was_dup  := ui_cache_put(ui, box.id, box.rect, hit_rect)
        if was_dup {
            ui.debug_duplicate_id_count += 1
            if .Highlight_Duplicate_Ids in ui.debug_flags {
                ui.box_draws[box_idx].debug_hits += { .Highlight_Duplicate_Ids }
            }
        }

        if check_diag && box_idx > int(UI_BOX_ROOT) && box.parent != UI_BOX_NIL && .Floating not_in box.flags {
            parent_box   := &ui.boxes[box.parent]
            parent_rect  := parent_box.rect
            parent_clips := .Clip_Children in parent_box.flags
            overflow_x := !parent_clips && .Scroll_X not_in parent_box.flags &&
                (box.rect.x_px < parent_rect.x_px - 1.0 ||
                 box.rect.x_px + box.rect.width_px > parent_rect.x_px + parent_rect.width_px + 1.0)
            overflow_y := !parent_clips && .Scroll_Y not_in parent_box.flags &&
                (box.rect.y_px < parent_rect.y_px - 1.0 ||
                 box.rect.y_px + box.rect.height_px > parent_rect.y_px + parent_rect.height_px + 1.0)
            if overflow_x || overflow_y {
                ui.debug_overflow_count += 1
                if .Highlight_Overflow in ui.debug_flags {
                    ui.box_draws[box_idx].debug_hits += { .Highlight_Overflow }
                }
            }
        }

        if box.first_child == UI_BOX_NIL do continue

        pad_x_px   := box.pad_lp.x * scale
        pad_y_px   := box.pad_lp.y * scale
        gap_px     := box.gap_lp * scale
        inner_pos  := [2]f32{ box.rect.x_px + pad_x_px, box.rect.y_px + pad_y_px }
        inner_size := [2]f32{
            max(box.rect.width_px  - pad_x_px * 2, 0),
            max(box.rect.height_px - pad_y_px * 2, 0),
        }

        child_clip := ui_box_content_clip(ui, box) if .Clip_Children in box.flags else box.clip_px

        has_scroll_x := .Scroll_X in box.flags
        has_scroll_y := .Scroll_Y in box.flags

        // Room for the .Gutter scrollbar.
        if ui.scrollbar_mode == .Gutter && (has_scroll_x || has_scroll_y) && .Hide_Scrollbars not_in box.flags {
            if entry := ui_scroll_entry_ptr(ui, box.id); entry != nil {
                gutter_px := ui_metric_scrollbar_gutter_lp(ui.metrics) * scale
                if has_scroll_y && entry.content_px.y > entry.view_px.y + 0.5 && inner_size.x > gutter_px * 2 {
                    inner_size.x -= gutter_px
                }
                if has_scroll_x && entry.content_px.x > entry.view_px.x + 0.5 && inner_size.y > gutter_px * 2 {
                    inner_size.y -= gutter_px
                }
            }
        }

        if box.axis == .Row && .Wrap_Children in box.flags {
            // Must match the heights of pass 4.
            cur_y_px      := inner_pos.y - box.scroll_offset_px.y
            line_head     := box.first_child
            max_line_w_px := f32(0)
            for line_head != UI_BOX_NIL {
                // Find the end and height of this line.
                line_w_px  := f32(0)
                line_h_px  := f32(0)
                line_items := 0
                scan_idx   := line_head
                for scan_idx != UI_BOX_NIL {
                    child := &ui.boxes[scan_idx]
                    if .Floating in child.flags {
                        child.clip_px = child_clip
                        scan_idx = child.next_sibling
                        continue
                    }
                    child_w := child.computed_size_px.x
                    if line_items > 0 && line_w_px + gap_px + child_w > inner_size.x + 0.5 {
                        break
                    }
                    if line_items > 0 do line_w_px += gap_px
                    line_w_px += child_w
                    if child.computed_size_px.y > line_h_px do line_h_px = child.computed_size_px.y
                    line_items += 1
                    scan_idx = child.next_sibling
                }
                if line_w_px > max_line_w_px do max_line_w_px = line_w_px

                cur_x_px := inner_pos.x - box.scroll_offset_px.x
                for place_idx := line_head; place_idx != scan_idx; place_idx = ui.boxes[place_idx].next_sibling {
                    child := &ui.boxes[place_idx]
                    if .Floating in child.flags do continue
                    cross_slack := max(line_h_px - child.computed_size_px.y, 0)
                    cross_off: f32 = 0
                    switch box.cross_align {
                    case .Start:  cross_off = 0
                    case .Center: cross_off = cross_slack * 0.5
                    case .End:    cross_off = cross_slack
                    }
                    child.rect    = ui_snap_rect({ cur_x_px, cur_y_px + cross_off }, child.computed_size_px)
                    child.clip_px = child_clip
                    cur_x_px += child.computed_size_px.x + gap_px
                }

                if line_items > 0 {
                    cur_y_px += line_h_px + gap_px
                }
                line_head = scan_idx
            }

            if has_scroll_x || has_scroll_y {
                total_h := max(cur_y_px - (inner_pos.y - box.scroll_offset_px.y) - gap_px, 0)
                entry   := ui_scroll_get_or_create(ui, box.id)
                entry.content_px  = { max_line_w_px, total_h }
                entry.view_px     = inner_size
                entry.offset_px.x = clamp(entry.offset_px.x, 0, max(max_line_w_px - inner_size.x, 0)) if has_scroll_x else 0
                entry.offset_px.y = clamp(entry.offset_px.y, 0, max(total_h - inner_size.y, 0)) if has_scroll_y else 0
            }
            continue
        }

        ui_resolve_axis_sizes(ui, box, .Col, inner_size.y, gap_px, scale)

        main_axis    := int(box.axis)
        cross_axis   := 1 - main_axis
        scroll_main  := box.scroll_offset_px.x if main_axis == 0 else box.scroll_offset_px.y
        scroll_cross := box.scroll_offset_px.y if main_axis == 0 else box.scroll_offset_px.x

        cursor_main_px   := inner_pos[main_axis] - scroll_main
        start_main_px    := cursor_main_px
        max_cross_px     := f32(0)
        flow_child_count := i32(0)

        for child_idx := box.first_child; child_idx != UI_BOX_NIL; child_idx = ui.boxes[child_idx].next_sibling {
            child := &ui.boxes[child_idx]
            if .Floating in child.flags {
                child.clip_px = child_clip
                continue
            }
            flow_child_count += 1
            if child.computed_size_px[cross_axis] > max_cross_px {
                max_cross_px = child.computed_size_px[cross_axis]
            }

            cross_slack_px := max(inner_size[cross_axis] - child.computed_size_px[cross_axis], 0)
            cross_offset_px: f32 = 0
            switch box.cross_align {
            case .Start:  cross_offset_px = 0
            case .Center: cross_offset_px = cross_slack_px * 0.5
            case .End:    cross_offset_px = cross_slack_px
            }

            pos: [2]f32
            pos[main_axis]  = cursor_main_px
            pos[cross_axis] = inner_pos[cross_axis] + cross_offset_px - scroll_cross

            child.rect    = ui_snap_rect(pos, child.computed_size_px)
            child.clip_px = child_clip
            cursor_main_px += child.computed_size_px[main_axis] + gap_px
        }

        if has_scroll_x || has_scroll_y {
            main_content := max(cursor_main_px - start_main_px - gap_px, 0) if flow_child_count > 0 else 0
            content_2d: [2]f32
            content_2d[main_axis]  = main_content
            content_2d[cross_axis] = max_cross_px

            entry := ui_scroll_get_or_create(ui, box.id)
            entry.content_px  = content_2d
            entry.view_px     = inner_size
            entry.offset_px.x = clamp(entry.offset_px.x, 0, max(content_2d.x - inner_size.x, 0)) if has_scroll_x else 0
            entry.offset_px.y = clamp(entry.offset_px.y, 0, max(content_2d.y - inner_size.y, 0)) if has_scroll_y else 0
        }
    }
}

// Inside the border, so content never covers the frame around it.
@(private, require_results)
ui_box_content_clip :: proc(ui: ^UI_State, box: ^UI_Box) -> [4]f32 {
    borders_px: [4]f32 // Top, right, bottom, left
    if .Draw_Border in box.flags do borders_px = ui.box_draws[mem.ptr_sub(box, &ui.boxes[0])].style.borders_px
    return {
        max(box.clip_px.x, box.rect.x_px + borders_px.w),
        max(box.clip_px.y, box.rect.y_px + borders_px.x),
        min(box.clip_px.z, box.rect.x_px + box.rect.width_px  - borders_px.y),
        min(box.clip_px.w, box.rect.y_px + box.rect.height_px - borders_px.z),
    }
}

// As one primitive, also for custom draw procs.
ui_draw_surface :: proc(ui: ^UI_State, rect: base.Rect, clip_px: [4]f32, style: ^UI_Box_Style, parts: UI_Box_Flags) {
    draw_bg     := .Draw_Background in parts
    draw_border := .Draw_Border in parts
    draw_shadow := .Draw_Shadow in parts
    if !draw_bg && !draw_border && !draw_shadow do return
    scale := ui.dpi_scale
    ui_push_primitive(ui, base.Primitive_Instance{
        pos_px           = { rect.x_px, rect.y_px },
        size_px          = { rect.width_px, rect.height_px },
        radii_px         = style.radii_lp * scale,
        borders_px       = style.borders_px if draw_border else {},
        clip_px          = clip_px,
        shadow_offset_px = (style.shadow_offset_lp * scale) if draw_shadow else {},
        shadow_blur_px   = (style.shadow_blur_lp * scale) if draw_shadow else 0,
        grad_stop        = style.grad_stop if draw_bg else 0,
        fill_color       = style.fill_color if draw_bg else 0,
        fill_color_mid   = style.fill_color_mid if draw_bg else 0,
        fill_color_end   = style.fill_color_end if draw_bg else 0,
        border_color     = style.border_color if draw_border else 0,
        shadow_color     = style.shadow_color if draw_shadow else 0,
        inset_color      = style.inset_color if draw_bg else 0,
        inset_px         = (style.inset_lp * scale) if draw_bg else 0,
        kind             = .Rect,
        flags            = style.flags,
    })
}

@(private = "file")
ui_draw_boxes :: proc(ui: ^UI_State) {
    scale    := ui.dpi_scale
    cut_text := int(UI_BOX_NIL) // Box with cut-off text under the mouse

    for draw_layer in u8(0) ..= ui.max_layer_used {
        ring_box := UI_BOX_NIL
        for box_idx := int(UI_BOX_ROOT) + 1; box_idx < ui.box_count; box_idx += 1 {
            box := &ui.boxes[box_idx]
            if box.layer != draw_layer do continue
            if box.clip_px.z <= box.clip_px.x || box.clip_px.w <= box.clip_px.y do continue

            draw  := &ui.box_draws[box_idx]
            rect  := box.rect
            style := draw.style

            shadow_pad_px := (style.shadow_blur_lp * 2.0 + max(abs(style.shadow_offset_lp.x), abs(style.shadow_offset_lp.y))) * scale if (.Draw_Shadow in box.flags) else 0.0
            if rect.x_px + rect.width_px + shadow_pad_px < box.clip_px.x ||
               rect.x_px - shadow_pad_px > box.clip_px.z ||
               rect.y_px + rect.height_px + shadow_pad_px < box.clip_px.y ||
               rect.y_px - shadow_pad_px > box.clip_px.w {
                continue
            }

            if .Focus_Ring in box.flags do ring_box = i32(box_idx)
            ui_draw_surface(ui, rect, box.clip_px, &style, box.flags)

            if draw.custom_draw != nil {
                draw.custom_draw(ui, box, draw.custom_draw_data)
            }

            if .Draw_Text in box.flags && len(draw.text) > 0 && style.font_size_lp > 0 {
                font_px := style.font_size_lp * scale
                pos     := [2]f32{ rect.x_px + box.pad_lp.x * scale, rect.y_px + box.pad_lp.y * scale }
                if style.text_centered {
                    avail_w := max(rect.width_px - box.pad_lp.x * 2 * scale, 0)
                    pos.x = rect.x_px + box.pad_lp.x * scale + max(avail_w - box.text_size_px.x, 0) * 0.5
                    pos.y = rect.y_px + (rect.height_px - box.text_size_px.y) * 0.5
                } else if style.text_vcentered {
                    pos.y = rect.y_px + (rect.height_px - box.text_size_px.y) * 0.5
                }
                pos.x += style.text_offset_x_lp * scale
                pos.y += style.text_offset_y_lp * scale

                text_clip := box.clip_px
                if .Clip_Children in box.flags {
                    pad_x := box.pad_lp.x * scale
                    self_clip := [4]f32{
                        rect.x_px + pad_x,
                        rect.y_px,
                        max(rect.x_px + rect.width_px - pad_x, rect.x_px + pad_x),
                        rect.y_px + rect.height_px,
                    }
                    text_clip = {
                        max(text_clip.x, self_clip.x),
                        max(text_clip.y, self_clip.y),
                        min(text_clip.z, self_clip.z),
                        min(text_clip.w, self_clip.w),
                    }
                }

                if text_clip.z <= text_clip.x || text_clip.w <= text_clip.y do continue

                if draw.line_count > 0 {
                    for line_idx in 0 ..< int(draw.line_count) {
                        span := ui.wrapped_lines[int(draw.first_line) + line_idx]
                        if span.end > span.start {
                            line_pos := [2]f32{ pos.x, pos.y + f32(line_idx) * draw.line_height_px }
                            _ = ui_draw_text(ui, line_pos, font_px, style.text_color, draw.text[span.start:span.end], text_clip, style.font_id)
                        }
                    }
                } else if (box.text_overflow == .Ellipsis || box.text_overflow == .Ellipsis_Middle) &&
                          box.text_size_px.x > max(rect.width_px - box.pad_lp.x * 2 * scale, 0) + 0.5 {
                    avail_w := max(rect.width_px - box.pad_lp.x * 2 * scale, 0)
                    ui_draw_text_ellipsis(
                        ui, pos, avail_w, font_px, style.text_color, draw.text, text_clip, style.font_id,
                        box.text_overflow == .Ellipsis_Middle,
                    )
                    is_hovered := ui.input.mouse_window == ui.window && box.layer >= ui.pointer_layer_min
                    if is_hovered && base.rect_contains(ui_rect_intersect_clip(rect, text_clip), ui.input.mouse_pos_px) {
                        cut_text = box_idx
                    }
                } else {
                    _ = ui_draw_text(ui, pos, font_px, style.text_color, draw.text, text_clip, style.font_id)
                }
            }

            // Magenta = outside its parent, amber = id used twice.
            if draw.debug_hits != {} {
                diag_color := base.rgba8(255, 32, 160, 235) if (.Highlight_Overflow in draw.debug_hits) else base.rgba8(255, 196, 0, 235)
                ui_push_primitive(ui, base.Primitive_Instance{
                    pos_px       = { rect.x_px, rect.y_px },
                    size_px      = { max(rect.width_px, 2.0), max(rect.height_px, 2.0) },
                    borders_px   = base.borders_all(max(2.0 * scale, 1.0)),
                    clip_px      = { 0, 0, ui.viewport_size_px.x, ui.viewport_size_px.y },
                    border_color = diag_color,
                    kind         = .Rect,
                })
            }
        }

        // Outside the control and drawn last, so it shows on any fill and next to any neighbour.
        if ring_box != UI_BOX_NIL {
            box     := &ui.boxes[ring_box]
            grow_px := math.round(2.0 * scale)
            radii   := ui.box_draws[ring_box].style.radii_lp * scale
            ui_push_primitive(ui, base.Primitive_Instance{
                pos_px       = { box.rect.x_px - grow_px, box.rect.y_px - grow_px },
                size_px      = { box.rect.width_px + grow_px * 2, box.rect.height_px + grow_px * 2 },
                radii_px     = radii + ([4]f32{ grow_px, grow_px, grow_px, grow_px } if radii != {} else {}),
                borders_px   = base.borders_all(max(math.round(1.25 * scale), 1.0)),
                clip_px      = box.clip_px,
                border_color = ui.focus_ring_color,
                kind         = .Rect,
            })
        }
    }

    tip    := &ui.tooltip
    box    := &ui.boxes[cut_text]
    cut_id := box.id if cut_text != int(UI_BOX_NIL) else base.ID_NIL
    if cut_id != tip.cut_id do ui.needs_redraw = true
    tip.cut_id = cut_id
    if cut_id != base.ID_NIL {
        draw           := &ui.box_draws[cut_text]
        pad_x_px       := box.pad_lp.x * scale
        tip.cut_rect    = { box.rect.x_px + pad_x_px, box.rect.y_px, box.rect.width_px - pad_x_px, box.rect.height_px }
        tip.cut_font_id = draw.style.font_id
        tip.cut_font_lp = draw.style.font_size_lp
        tip.cut_text    = base.text_buf_make(UI_TOOLTIP_TEXT_MAX, draw.text)
    }
}
