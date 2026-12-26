package ui

import "base:runtime"
import "core:hash"
import "core:math"
import "core:mem"
import "core:strings"
import "core:time"
import "../base"
import "../font"

// =================================================================================================
// UI Core: box tree, layout, signals
// =================================================================================================

INDEX_NONE                      :: -1
BOX_NIL                         :: i32(0) // boxes[0] is never used
BOX_ROOT                        :: i32(1)

BOX_CAPACITY_DEFAULT          :: 2048
CACHE_CAPACITY_DEFAULT        :: 4096 // Power of 2
SCROLL_CACHE_CAPACITY_DEFAULT :: 128  // Power of 2
ANIM_CACHE_CAPACITY_DEFAULT   :: 256  // Power of 2
WRAPPED_LINES_DEFAULT         :: 2048 // Per frame
TEXT_ARENA_CAPACITY           :: 64 * 1024 // Per frame linear text buffer for box labels
PARENT_STACK_CAPACITY         :: 32
OVERLAY_CAPACITY              :: 16
POINTER_PATH_CAPACITY         :: 8    // The target and its ancestors
LAYER_COUNT                   :: 3    // 0 = normal, 1 = popups and dialogs, 2 = tooltips
WHEEL_SCROLL_STEP_LP          :: f32(36.0)
SCROLL_WHEEL_HALF_LIFE_S      :: f32(0.028) // Smooth wheel easing half-life (snaps within 0.25 px)
SCROLL_KINETIC_DECAY          :: f32(6.5)   // Exponential momentum decay for touch fling (1/s)
SCROLL_KINETIC_STOP_PX_S      :: f32(12.0)  // Stop coasting below this speed so app goes idle
SCROLLBAR_GUTTER_LP           :: f32(10.0)
DRAG_THRESHOLD_LP             :: f32(6.0)
SCROLLBAR_MIN_THUMB_LP        :: f32(20.0)
MENU_DEPTH_MAX                :: 4

Scrollbar_Mode :: enum u8 {
    Overlay_Auto_Hide, // Default: fades when idle
    Overlay,
    Gutter,            // Room of its own, never over the content
}

// 0 -> default.
Metrics :: struct {
    wheel_scroll_step_lp:   f32, // 36 px
    scrollbar_gutter_lp:    f32, // 10 px
    scrollbar_min_thumb_lp: f32, // 20 px
    drag_threshold_lp:      f32, // 6 px
    table_x_scroll_pad_lp:  f32, // 0 -> depends on the scrollbar
}

@(require_results)
metric_wheel_step_lp :: proc(metrics: Metrics) -> f32 {
    return metrics.wheel_scroll_step_lp if metrics.wheel_scroll_step_lp > 0 else WHEEL_SCROLL_STEP_LP
}

@(require_results)
metric_scrollbar_gutter_lp :: proc(metrics: Metrics) -> f32 {
    return metrics.scrollbar_gutter_lp if metrics.scrollbar_gutter_lp > 0 else SCROLLBAR_GUTTER_LP
}

@(require_results)
metric_scrollbar_min_thumb_lp :: proc(metrics: Metrics) -> f32 {
    return metrics.scrollbar_min_thumb_lp if metrics.scrollbar_min_thumb_lp > 0 else SCROLLBAR_MIN_THUMB_LP
}

@(require_results)
metric_drag_threshold_lp :: proc(metrics: Metrics) -> f32 {
    return metrics.drag_threshold_lp if metrics.drag_threshold_lp > 0 else DRAG_THRESHOLD_LP
}

@(require_results)
metric_table_x_scroll_pad_lp :: proc(metrics: Metrics, scrollbar_mode: Scrollbar_Mode) -> f32 {
    if metrics.table_x_scroll_pad_lp > 0 do return metrics.table_x_scroll_pad_lp
    if scrollbar_mode == .Gutter do return 0.0
    return metric_scrollbar_gutter_lp(metrics) + 2.0
}

Debug_Flag :: enum u8 {
    Highlight_Overflow,      // Boxes outside a parent that does not clip
    Highlight_Duplicate_Ids,
}
Debug_Flags :: bit_set[Debug_Flag; u8]

// Keeps State free of platform.State.
Platform_IO :: struct {
    user_data:     rawptr,
    clipboard_get: proc(user_data: rawptr, allocator: mem.Allocator) -> (string, bool),
    clipboard_set: proc(user_data: rawptr, text: string) -> bool,
}

// Runs after layout, in Z-order.
Box_Custom_Draw_Proc :: #type proc(ctx: ^State, box: ^Box, user_data: rawptr)

#assert((CACHE_CAPACITY_DEFAULT & (CACHE_CAPACITY_DEFAULT - 1)) == 0)
#assert((SCROLL_CACHE_CAPACITY_DEFAULT & (SCROLL_CACHE_CAPACITY_DEFAULT - 1)) == 0)

Desc :: struct {
    box_capacity:          int, // 0 -> default, also below
    cache_capacity:        int, // Power of 2
    scroll_capacity:       int, // Power of 2
    wrapped_line_capacity: int,
}

// Units: _lp = logical px, what apps write; _px = real px on the screen. px = lp * dpi_scale
Size_Kind :: enum u8 {
    Fit,
    Fixed_Lp,
    Grow,
    Percent,
}

Size :: struct {
    kind:  Size_Kind,
    value: f32,
}

Axis :: enum u8 {
    Row = 0,
    Col = 1,
}

Align :: enum u8 {
    Start,
    Center,
    End,
}

// NOTE(garbu): begin_frame picks the topmost .Clickable/.Draggable box under the mouse, so a box that
// asks interact() for the pointer needs the same flags, or whatever lies below wins.
Box_Flag :: enum u32 {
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
Box_Flags :: bit_set[Box_Flag; u32]

Signal :: struct {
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

Text_Overflow :: enum u8 {
    Clip,            // Default
    Wrap_Word,
    Wrap_Char,       // Logs, hex
    Ellipsis,
    Ellipsis_Middle, // "PLC_Axis_…_Cyclic"
}

// Logical px, except borders_px.
Box_Style :: struct {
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
    text_overflow:    Text_Overflow,
    text_centered:    bool,
    text_vcentered:   bool, // For inputs
    text_right:       bool, // With text_vcentered
    text_offset_x_lp: f32,  // Horizontal scroll
    text_offset_y_lp: f32,  // e.g. while pressed
}

// Zero = .Fit, .Start. Logical px. What only some containers need, like the axis, is a parameter of theirs.
Box_Desc :: struct {
    id:               string,
    id_override:      base.Id,              // Instead of `id`, already hashed
    width:            Size,
    height:           Size,
    min_size_lp:      [2]f32,
    pad_lp:           [2]f32,               // Horizontal, vertical
    gap_lp:           f32,
    cross_align:      Align,
    flags:            Box_Flags,
    style:            Box_Style,
    custom_draw:      Box_Custom_Draw_Proc, // Above the box's surface, below its children
    custom_draw_data: rawptr,
}

Box_Spec :: struct {
    id:               base.Id,
    flags:            Box_Flags,
    axis:             Axis,
    cross_align:      Align,
    layer:            u8,
    size:             [2]Size,
    min_size_lp:      [2]f32,
    pad_lp:           [2]f32,
    gap_lp:           f32,
    scroll_offset_px: [2]f32,
    floating_rect:    base.Rect,      // Real px, with .Floating
    style:            Box_Style,
    text:             string,
    custom_draw:      Box_Custom_Draw_Proc,
    custom_draw_data: rawptr,
}

// Hot: what layout reads, in 2 cache lines.
Box :: struct {
    id:               base.Id,
    flags:            Box_Flags,
    parent:           i32,
    first_child:      i32,
    last_child:       i32,
    next_sibling:     i32,
    child_count:      u32,

    size:             [2]Size,
    min_size_lp:      [2]f32,
    pad_lp:           [2]f32,           // Horizontal, vertical

    // Physical px, solved by layout_solve (a floating_rect starts in `rect`)
    computed_size_px: [2]f32,
    rect:             base.Rect,
    clip_px:          [4]f32,
    scroll_offset_px: [2]f32,
    text_size_px:     [2]f32,
    gap_lp:           f32,
    axis:             Axis,
    cross_align:      Align,
    layer:            u8,            // See LAYER_COUNT
    text_overflow:    Text_Overflow, // Copied from the style, so layout stays out of box_draws
}
#assert(size_of(Box) == 128)

// Cold: what only text measuring and drawing read.
Box_Draw :: struct {
    style:               Box_Style,
    text:                string,
    custom_draw:         Box_Custom_Draw_Proc,
    custom_draw_data:    rawptr,
    first_line:          i32,
    subtree_end:         i32,    // Exclusive end box index of this container's descendants
    line_height_px:      f32,
    layer_opacity:       f32,    // 0 = normal, < 0 = explicit 0% (culled), (0, 1) = offscreen opacity group
    layer_clip_radii_lp: [4]f32, // Non-zero = offscreen rounded-rect clip group
    line_count:          u16,
    debug_hits:          Debug_Flags, // This frame
}

Rect_Cache_Entry :: struct {
    id:       base.Id,   // 0 = empty slot
    rect:     base.Rect,
    hit_rect: base.Rect, // Clipped by its ancestors
    frame:    u32,       // Matches ctx.rect_cache_frame when live
}
#assert(size_of(Rect_Cache_Entry) == 48)

Scroll_Entry :: struct {
    id:                 base.Id,  // 0 = empty slot
    offset_px:          [2]f32,
    target_offset_px:   [2]f32,   // Wheel scroll target eased smoothly into offset_px
    velocity_px_s:      [2]f32,   // Kinetic inertia after touch drag release
    content_px:         [2]f32,
    view_px:            [2]f32,
    thumb_alpha:        f32,
    touch_start_px:     [2]f32,
    touch_last_px:      [2]f32,
    touch_pointer_id:   u32,
    used_frame:         u32,      // The longest unused one makes room for a new one
    is_touch_dragging:  bool,
    touch_scrolled:     bool,     // True once touch movement exceeds drag slop; cancels child click
}

Anim_Entry :: struct {
    id:         base.Id, // 0 = empty slot
    value:      f32,
    velocity:   f32,
    used_frame: u32,
}
#assert(size_of(Anim_Entry) == 24)

Overlay :: struct {
    rect:  base.Rect,
    layer: u8,
}

TOOLTIP_TEXT_MAX :: 512

Tooltip_State :: struct {
    id:          base.Id,     // Offered in this frame, 0 = none
    anchor:      base.Rect,
    text:        string,
    timed_id:    base.Id,     // The one that waits or shows
    wait_s:      f32,
    wait_start:  time.Tick,
    muted:       bool,        // Pressed: quiet until the mouse is on something else
    shown_at:    time.Tick,

    // Cut-off text under the mouse. Found while drawing, shown by the next frame.
    cut_id:      base.Id,
    cut_rect:    base.Rect,   // From the first letter to the end of the box
    cut_font_id: font.Id,
    cut_font_lp: f32,
    cut_text:    base.Text_Buf(TOOLTIP_TEXT_MAX),
}

// The open menu: only which rows are open. The items come in every frame.
Menu_State :: struct {
    id:          base.Id,             // Of the box that owns it. 0 = closed
    anchor:      base.Rect,
    align:       Align,
    layer:       u8,                  // Of the owner
    level_count: int,                 // 1 + open submenus
    cursor:      [MENU_DEPTH_MAX]int, // Highlighted row of each level, or INDEX_NONE
    by_mouse:    bool,                // The cursor follows the mouse, else the keys
    picks_first: bool,                // Opened by a key: start on the first row
    stepped:     bool,                // Its owner was submitted this frame
    bar_step:    int,                 // Left or Right with nowhere to go: next title of the menu bar
    aim_px:      [2]f32,              // Where the mouse left the row with the open submenu
    wait_s:      f32,
}

State :: struct {
    platform_io:          Platform_IO,
    edit_action_mapper:   Edit_Action_Mapper_Proc, // nil -> default_edit_action_mapper
    edit_action_data:     rawptr,
    prims:                ^base.Prim_Buffer,       // Not owned, like the next one
    text:                 ^font.State,
    metrics:              Metrics,                 // From the theme, each frame
    focus_ring_color:     base.Color,              // From the theme, each frame
    window:               base.Window_Handle,
    input:                ^base.Input_State,
    events:               ^base.Event_Queue,
    viewport_size_px:     [2]f32,
    safe_insets_px:       [4]f32, // Top, right, bottom, left (mobile notches / soft keyboard)
    dpi_scale:            f32,
    dt_s:                 f32,
    animating:            bool,
    needs_redraw:         bool,
    next_wakeup_ms:       u32, // 0 = no timed wakeup; else sleep at most this long when idle
    desired_cursor:       base.Cursor,
    scrollbar_mode:       Scrollbar_Mode,
    max_layer_used:       u8,                      // 0 -> a single pass over the boxes
    has_wrapped_text:     bool,                    // False -> skip Pass 3 completely
    has_layer_groups:     bool,                    // False -> zero-overhead single-pass draw_boxes
    layer_first_box:      [LAYER_COUNT]int,
    layer_last_box:       [LAYER_COUNT]int,

    // Diagnostics, off while debug_flags is empty
    debug_flags:              Debug_Flags,
    debug_overflow_count:     int,
    debug_duplicate_id_count: int,

    names:                    ^Names, // nil = off (names.odin)

    // Past a capacity: skipped and counted
    dropped_box_count:    int,

    // Tab goes to the active multi-line editor instead of moving the focus
    prev_capture_tab:     bool,
    cur_capture_tab:      bool,

    // Decided once per frame, see route_pointer
    pointer_layer_min:    u8,      // Layers below this one ignore the pointer
    pointer_floor_layer:  u8,      // Same, set by a tool
    pointer_target_id:    base.Id,
    pointer_path:         [POINTER_PATH_CAPACITY]base.Id, // Target, then its ancestors
    pointer_path_count:   int,
    wheel_target_id:      base.Id, // Innermost one that can still move

    hot_id:               base.Id,
    frame_start_hot:      base.Id,
    active_id:            base.Id,
    frame_start_active:   base.Id,
    active_button:        base.Mouse_Button, // Holds active_id; .Left when nothing does
    active_drag_start_px: [2]f32,
    drag_start_value:     f64,   // For kit.drag()
    menu:                 Menu_State, // menu.odin
    context_layer_min:    u8,    // Like pointer_layer_min, but an open menu does not count
    tooltip:              Tooltip_State,
    focus_id:             base.Id,
    frame_start_focus:    base.Id,
    text_edit:            Text_Edit_State,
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
    prev_overlays:        [OVERLAY_CAPACITY]Overlay,
    prev_overlay_count:   int,
    cur_overlays:         [OVERLAY_CAPACITY]Overlay,
    cur_overlay_count:    int,
    prev_modal_layer:     u8, // 0 = no modal
    cur_modal_layer:      u8,

    // Allocated once
    allocator:            mem.Allocator,
    boxes:                []Box,
    box_draws:            []Box_Draw,
    box_count:            int,
    parent_stack:         [PARENT_STACK_CAPACITY]i32,
    parent_depth:         int,

    // Last frame's rects by id
    rect_cache:           []Rect_Cache_Entry,
    rect_cache_frame:     u32, // Live generation in rect_cache; avoids mem.zero_slice per frame
    scroll_cache:         []Scroll_Entry,
    scroll_count:         int,
    anim_cache:           []Anim_Entry,
    anim_count:           int,
    frame_index:          u32,

    // What this frame read from the cache, see layout_moved
    used_rects:           []Rect_Cache_Entry,
    used_rect_count:      int,
    used_hash:            u64, // Of all places this frame used
    made_hash:            u64, // Of the same places after its layout
    prev_used_hash:       u64,

    // This frame's wrapped lines & linear text arena
    wrapped_lines:        []font.Line,
    wrapped_line_count:   int,
    text_arena:           []u8,
    text_arena_used:      int,
}

init :: proc(ctx: ^State, desc: Desc = {}, allocator := context.allocator) {
    assert(ctx != nil)
    ctx^ = {}
    ctx.allocator = allocator

    box_cap    := desc.box_capacity          if desc.box_capacity          > 0 else BOX_CAPACITY_DEFAULT
    cache_cap  := desc.cache_capacity        if desc.cache_capacity        > 0 else CACHE_CAPACITY_DEFAULT
    scroll_cap := desc.scroll_capacity       if desc.scroll_capacity       > 0 else SCROLL_CACHE_CAPACITY_DEFAULT
    line_cap   := desc.wrapped_line_capacity if desc.wrapped_line_capacity > 0 else WRAPPED_LINES_DEFAULT

    assert(box_cap > 0)
    assert(line_cap > 0)
    assert(cache_cap > 0 && (cache_cap & (cache_cap - 1)) == 0, "UI cache_capacity must be a power of 2")
    assert(scroll_cap > 0 && (scroll_cap & (scroll_cap - 1)) == 0, "UI scroll_capacity must be a power of 2")
    assert(cache_cap > box_cap, "every box needs a rect cache slot, plus one empty slot to end probing")

    ctx.boxes         = make([]Box, box_cap, allocator)
    ctx.box_draws     = make([]Box_Draw, box_cap, allocator)
    ctx.rect_cache    = make([]Rect_Cache_Entry, cache_cap, allocator)
    ctx.scroll_cache  = make([]Scroll_Entry, scroll_cap, allocator)
    ctx.anim_cache    = make([]Anim_Entry, ANIM_CACHE_CAPACITY_DEFAULT, allocator)
    ctx.used_rects    = make([]Rect_Cache_Entry, box_cap, allocator)
    ctx.wrapped_lines = make([]font.Line, line_cap, allocator)
    ctx.text_arena    = make([]u8, TEXT_ARENA_CAPACITY, allocator)
}

shutdown :: proc(ctx: ^State) {
    assert(ctx != nil)
    delete(ctx.boxes, ctx.allocator)
    delete(ctx.box_draws, ctx.allocator)
    delete(ctx.rect_cache, ctx.allocator)
    delete(ctx.scroll_cache, ctx.allocator)
    delete(ctx.anim_cache, ctx.allocator)
    delete(ctx.used_rects, ctx.allocator)
    delete(ctx.wrapped_lines, ctx.allocator)
    delete(ctx.text_arena, ctx.allocator)
    free(ctx.names, ctx.allocator)
    ctx^ = {}
}

// =================================================================================================
// Text & Primitive Shortcuts
// =================================================================================================

push_primitive :: proc(ctx: ^State, primitive: base.Primitive_Instance) {
    if ctx != nil && ctx.prims != nil {
        base.prim_push(ctx.prims, primitive)
    }
}

@(require_results)
measure_text :: proc(
    ctx:          ^State,
    font_size_px: f32,
    text:         string,
    font_id:      font.Id = font.DEFAULT,
) -> [2]f32 {
    if ctx == nil || ctx.text == nil do return { 0, font_size_px }
    return font.measure(ctx.text, font_size_px, text, font_id)
}

draw_text :: proc(
    ctx:          ^State,
    pos_px:       [2]f32,
    font_size_px: f32,
    color:        base.Color,
    text:         string,
    clip_px:      [4]f32  = {},
    font_id:      font.Id = font.DEFAULT,
) -> (advance_x_px: f32) {
    if ctx == nil || ctx.text == nil || ctx.prims == nil do return 0
    return font.draw(ctx.text, ctx.prims, pos_px, font_size_px, color, text, clip_px, font_id)
}

draw_text_colored :: proc(
    ctx:           ^State,
    pos_px:        [2]f32,
    font_size_px:  f32,
    default_color: base.Color,
    text:          string,
    spans:         []font.Color_Span,
    clip_px:       [4]f32  = {},
    font_id:       font.Id = font.DEFAULT,
) -> (advance_x_px: f32) {
    if ctx == nil || ctx.text == nil || ctx.prims == nil do return 0
    return font.draw_colored(ctx.text, ctx.prims, pos_px, font_size_px, default_color, text, spans, clip_px, font_id)
}

draw_text_ellipsis :: proc(
    ctx:            ^State,
    pos_px:         [2]f32,
    avail_width_px: f32,
    font_size_px:   f32,
    color:          base.Color,
    text:           string,
    clip_px:        [4]f32  = {},
    font_id:        font.Id = font.DEFAULT,
    middle:         bool    = false,
) {
    if ctx == nil || ctx.text == nil || ctx.prims == nil do return
    font.draw_ellipsis(ctx.text, ctx.prims, pos_px, avail_width_px, font_size_px, color, text, clip_px, font_id, middle)
}

// =================================================================================================
// Sizes, Draw Flags & IDs
// =================================================================================================

size_fit     :: proc() -> Size                 { return { .Fit, 0 } }
size_lp      :: proc(value_lp: f32) -> Size    { return { .Fixed_Lp, value_lp } }
size_grow    :: proc(weight: f32 = 1.0) -> Size { return { .Grow, weight } }
size_percent :: proc(fraction: f32) -> Size    { return { .Percent, fraction } }

@(require_results)
draw_flags_from_style :: proc(s: Box_Style, has_text := false) -> Box_Flags {
    flags: Box_Flags
    if s.fill_color != 0 do flags += { .Draw_Background }
    if s.borders_px.x > 0 || s.borders_px.y > 0 || s.borders_px.z > 0 || s.borders_px.w > 0 {
        flags += { .Draw_Border }
    }
    if s.shadow_blur_lp > 0 do flags += { .Draw_Shadow }
    if has_text && s.font_size_lp > 0 do flags += { .Draw_Text }
    return flags
}

HASH_SEED :: u64(0xcbf29ce484222325)

@(private = "file", require_results)
hash_combine :: proc(seed: u64, data: string) -> u64 {
    return hash.fnv64a(transmute([]u8)data, seed)
}

@(require_results)
id_from_string :: proc(ctx: ^State, text: string, loc := #caller_location) -> base.Id {
    parent_seed: u64 = HASH_SEED
    if ctx.parent_depth > 0 {
        parent_id := ctx.boxes[ctx.parent_stack[ctx.parent_depth - 1]].id
        if parent_id != base.ID_NIL {
            parent_seed = u64(parent_id)
        }
    }

    // "Label###id" hashes only "id", so the label can change.
    combined: u64
    if idx := strings.index(text, "###"); idx >= 0 {
        combined = hash_combine(parent_seed, text[idx + 3:])
    } else if len(text) > 0 {
        combined = hash_combine(parent_seed, text)
    } else {
        // loc.file_path is static storage in the binary: mix its pointer + line/column instead of hashing 60+ path bytes.
        loc_key := (u64(uintptr(raw_data(loc.file_path))) * 0x9e3779b97f4a7c15) ~
                   (u64(u32(loc.line)) << 32) ~ u64(u32(loc.column))
        mixed   := (parent_seed ~ loc_key) * 0xbf58476d1ce4e5b9
        combined = mixed ~ (mixed >> 27)
    }
    id := base.Id(combined != 0 ? combined : 1)
    if ctx.names != nil do name_record(ctx.names, id, text, INDEX_NONE, loc)
    return id
}

// Without formatting a string.
@(require_results)
id_from_int :: proc(ctx: ^State, tag: string, index: int, loc := #caller_location) -> base.Id {
    parent_seed: u64 = HASH_SEED
    if ctx.parent_depth > 0 {
        parent_id := ctx.boxes[ctx.parent_stack[ctx.parent_depth - 1]].id
        if parent_id != base.ID_NIL {
            parent_seed = u64(parent_id)
        }
    }
    combined := hash_combine(parent_seed, tag)
    idx_u64  := u64(index)
    combined  = hash.fnv64a(mem.any_to_bytes(idx_u64), combined)
    id := base.Id(combined != 0 ? combined : 1)
    if ctx.names != nil do name_record(ctx.names, id, tag, index, loc)
    return id
}

@(require_results)
display_label :: proc(text: string) -> string {
    if idx := strings.index(text, "##"); idx >= 0 {
        return text[:idx]
    }
    return text
}

// =================================================================================================
// Last-Frame Rect Cache (open addressing)
// =================================================================================================

@(private = "file")
cache_slot_hash :: proc(id: base.Id) -> u64 {
    h := u64(id)
    h  = (h ~ (h >> 30)) * 0xbf58476d1ce4e5b9
    h  = (h ~ (h >> 27)) * 0x94d049bb133111eb
    return h ~ (h >> 31)
}

@(private = "file")
rect_intersect_clip :: proc(r: base.Rect, clip_px: [4]f32) -> base.Rect {
    if clip_px.z <= clip_px.x || clip_px.w <= clip_px.y do return {}

    x0 := max(r.x_px, clip_px.x)
    y0 := max(r.y_px, clip_px.y)
    x1 := min(r.x_px + r.width_px, clip_px.z)
    y1 := min(r.y_px + r.height_px, clip_px.w)

    if x1 <= x0 || y1 <= y0 do return {}

    return base.Rect{ x_px = x0, y_px = y0, width_px = x1 - x0, height_px = y1 - y0 }
}

@(private = "file")
cache_get_entry :: proc(ctx: ^State, id: base.Id) -> (rect: base.Rect, hit_rect: base.Rect, ok: bool) {
    if id == base.ID_NIL || len(ctx.rect_cache) == 0 || ctx.rect_cache_frame == 0 do return {}, {}, false
    cap   := len(ctx.rect_cache)
    mask  := u64(cap - 1)
    slot  := cache_slot_hash(id) & mask
    frame := ctx.rect_cache_frame
    for _ in 0 ..< cap {
        entry := &ctx.rect_cache[slot]
        if entry.frame != frame do return {}, {}, false
        if entry.id == id       do return entry.rect, entry.hit_rect, true
        slot = (slot + 1) & mask
    }
    return {}, {}, false
}

// For building the UI: remembers what it returned.
@(private = "file")
cache_use :: proc(ctx: ^State, id: base.Id) -> (rect: base.Rect, hit_rect: base.Rect, ok: bool) {
    rect, hit_rect, ok = cache_get_entry(ctx, id)
    if id != base.ID_NIL && ctx.used_rect_count < len(ctx.used_rects) {
        ctx.used_rects[ctx.used_rect_count] = { id = id, rect = rect, hit_rect = hit_rect }
        ctx.used_rect_count += 1
    }
    return
}

@(private = "file")
hash_place :: proc(hash: u64, place: base.Rect) -> u64 {
    parts := transmute([2]u64)place
    mixed := (hash ~ parts[0]) * 0x9e3779b97f4a7c15
    mixed  = (mixed ~ (mixed >> 32) ~ parts[1]) * 0xbf58476d1ce4e5b9
    return mixed ~ (mixed >> 29)
}

// Did the layout move something whose old place this frame used? Then what it drew or hit there is wrong, and only
// another frame repairs it.
@(private = "file", require_results)
layout_moved :: proc(ctx: ^State) -> bool {
    for &used in ctx.used_rects[:ctx.used_rect_count] {
        rect, hit_rect, _ := cache_get_entry(ctx, used.id)
        ctx.used_hash = hash_place(hash_place(ctx.used_hash, used.rect), used.hit_rect)
        ctx.made_hash = hash_place(hash_place(ctx.made_hash, rect), hit_rect)
    }
    // Back where the last frame started: a layout that depends on its own result would swing forever.
    is_swinging := ctx.made_hash == ctx.prev_used_hash
    ctx.prev_used_hash = ctx.used_hash
    return ctx.made_hash != ctx.used_hash && !is_swinging
}

@(private = "file")
cache_put :: proc(ctx: ^State, id: base.Id, rect: base.Rect, hit_rect: base.Rect) -> (was_duplicate: bool) {
    if id == base.ID_NIL do return false
    cap   := len(ctx.rect_cache)
    assert(cap > 0, "ui.init must be called before ui.begin_frame")
    mask  := u64(cap - 1)
    slot  := cache_slot_hash(id) & mask
    frame := ctx.rect_cache_frame
    for _ in 0 ..< cap {
        entry := &ctx.rect_cache[slot]
        if entry.frame != frame {
            entry^ = Rect_Cache_Entry{ id = id, rect = rect, hit_rect = hit_rect, frame = frame }
            return false
        }
        if entry.id == id {
            entry^ = Rect_Cache_Entry{ id = id, rect = rect, hit_rect = hit_rect, frame = frame }
            return true
        }
        slot = (slot + 1) & mask
    }
    unreachable() // The cache is larger than box_capacity
}

// Last frame's, as in Signal: what the user saw, so right for input. To draw, use box.rect in a custom_draw.
@(require_results)
prev_rect :: proc(ctx: ^State, id: base.Id) -> (base.Rect, bool) {
    rect, _, ok := cache_use(ctx, id)
    return rect, ok
}

@(require_results)
prev_hit_rect :: proc(ctx: ^State, id: base.Id) -> (base.Rect, bool) {
    _, hit, ok := cache_use(ctx, id)
    return hit, ok
}

// Non-recording lookup for tools (DevTools picker) so they do not flood `used_rects`.
@(require_results)
peek_hit_rect :: proc(ctx: ^State, id: base.Id) -> (base.Rect, bool) {
    _, hit, ok := cache_get_entry(ctx, id)
    return hit, ok
}

@(private = "file")
scroll_get_or_create :: proc(ctx: ^State, id: base.Id) -> ^Scroll_Entry {
    assert(id != base.ID_NIL)
    cap  := len(ctx.scroll_cache)
    assert(cap > 0, "ui.init must be called before ui.begin_frame")
    if entry := scroll_entry_ptr(ctx, id); entry != nil {
        entry.used_frame = ctx.frame_index
        return entry
    }

    // A quarter stays empty, so searches stay short.
    if ctx.scroll_count >= cap - cap / 4 do scroll_drop_oldest(ctx)
    mask := u64(cap - 1)
    slot := cache_slot_hash(id) & mask
    for _ in 0 ..< cap {
        entry := &ctx.scroll_cache[slot]
        if entry.id == base.ID_NIL {
            entry^ = Scroll_Entry{ id = id, used_frame = ctx.frame_index }
            ctx.scroll_count += 1
            return entry
        }
        slot = (slot + 1) & mask
    }
    unreachable() // One was dropped if it was full
}

@(private = "file")
scroll_drop_oldest :: proc(ctx: ^State) {
    mask       := u64(len(ctx.scroll_cache) - 1)
    hole       := u64(0)
    oldest_age := i64(-1)
    for &entry, idx in ctx.scroll_cache {
        age := i64(ctx.frame_index - entry.used_frame) // Still right after frame_index wraps
        if entry.id != base.ID_NIL && age > oldest_age do hole, oldest_age = u64(idx), age
    }
    assert(oldest_age >= 0)

    // An empty slot ends a search: move up what lies behind it, unless that would put it before its own first slot.
    slot := hole
    for _ in 1 ..< len(ctx.scroll_cache) {
        slot   = (slot + 1) & mask
        entry := ctx.scroll_cache[slot]
        if entry.id == base.ID_NIL do break
        if (slot - cache_slot_hash(entry.id)) & mask >= (slot - hole) & mask {
            ctx.scroll_cache[hole] = entry
            hole = slot
        }
    }
    ctx.scroll_cache[hole] = {}
    ctx.scroll_count      -= 1
}

scroll_entry_ptr :: proc(ctx: ^State, id: base.Id) -> ^Scroll_Entry {
    cap := len(ctx.scroll_cache)
    if cap == 0 || id == base.ID_NIL do return nil
    mask := u64(cap - 1)
    slot := cache_slot_hash(id) & mask
    for _ in 0 ..< cap {
        entry := &ctx.scroll_cache[slot]
        if entry.id == base.ID_NIL do return nil
        if entry.id == id        do return entry
        slot = (slot + 1) & mask
    }
    return nil
}

@(require_results)
scroll_info :: proc(ctx: ^State, id: base.Id) -> (offset_px, content_px, view_px: [2]f32, ok: bool) {
    entry := scroll_entry_ptr(ctx, id)
    if entry == nil do return {}, {}, {}, false
    return entry.offset_px, entry.content_px, entry.view_px, true
}

// Same speed at any frame rate. Snaps to `target` within `epsilon`, so the app can go idle.
anim_f32 :: proc(ctx: ^State, current: ^f32, target: f32, speed: f32 = 22.0, epsilon: f32 = 0.5) -> bool {
    diff := target - current^
    if math.abs(diff) <= epsilon {
        current^ = target
        return false
    }
    factor := 1.0 - math.exp(-speed * ctx.dt_s)
    current^ += diff * factor
    ctx.animating = true
    return true
}

anim_rect :: proc(ctx: ^State, current: ^base.Rect, target: base.Rect, speed: f32 = 24.0) -> bool {
    a := anim_f32(ctx, &current.x_px, target.x_px, speed, 0.5)
    b := anim_f32(ctx, &current.y_px, target.y_px, speed, 0.5)
    c := anim_f32(ctx, &current.width_px, target.width_px, speed, 0.5)
    d := anim_f32(ctx, &current.height_px, target.height_px, speed, 0.5)
    return a || b || c || d
}

// =================================================================================================
// Per-ID Animation & Spring Table (fixed-capacity, zero allocations, auto-settles to 0% CPU)
// =================================================================================================

@(private = "file")
anim_entry_ptr :: proc(ctx: ^State, id: base.Id) -> ^Anim_Entry {
    cap := len(ctx.anim_cache)
    if cap == 0 || id == base.ID_NIL do return nil
    mask := u64(cap - 1)
    slot := cache_slot_hash(id) & mask
    for _ in 0 ..< cap {
        entry := &ctx.anim_cache[slot]
        if entry.id == base.ID_NIL do return nil
        if entry.id == id          do return entry
        slot = (slot + 1) & mask
    }
    return nil
}

@(private = "file")
anim_drop_oldest :: proc(ctx: ^State) {
    mask       := u64(len(ctx.anim_cache) - 1)
    hole       := u64(0)
    oldest_age := i64(-1)
    for &entry, idx in ctx.anim_cache {
        age := i64(ctx.frame_index - entry.used_frame)
        if entry.id != base.ID_NIL && age > oldest_age do hole, oldest_age = u64(idx), age
    }
    assert(oldest_age >= 0)

    slot := hole
    for _ in 1 ..< len(ctx.anim_cache) {
        slot   = (slot + 1) & mask
        entry := ctx.anim_cache[slot]
        if entry.id == base.ID_NIL do break
        if (slot - cache_slot_hash(entry.id)) & mask >= (slot - hole) & mask {
            ctx.anim_cache[hole] = entry
            hole = slot
        }
    }
    ctx.anim_cache[hole] = {}
    ctx.anim_count      -= 1
}

@(private = "file")
anim_get_or_create :: proc(ctx: ^State, id: base.Id, initial: f32) -> ^Anim_Entry {
    assert(id != base.ID_NIL)
    cap := len(ctx.anim_cache)
    assert(cap > 0, "ui.init must be called before ui.animate_f32")
    if entry := anim_entry_ptr(ctx, id); entry != nil {
        entry.used_frame = ctx.frame_index
        return entry
    }

    if ctx.anim_count >= cap - cap / 4 do anim_drop_oldest(ctx)
    mask := u64(cap - 1)
    slot := cache_slot_hash(id) & mask
    for _ in 0 ..< cap {
        entry := &ctx.anim_cache[slot]
        if entry.id == base.ID_NIL {
            entry^ = Anim_Entry{ id = id, value = initial, used_frame = ctx.frame_index }
            ctx.anim_count += 1
            return entry
        }
        slot = (slot + 1) & mask
    }
    unreachable()
}

// Resets a per-ID animation slot to `value` (with zero velocity) so freshly opened popups fade cleanly from 0.
animate_reset :: proc(ctx: ^State, id: base.Id, value: f32) {
    if ctx == nil || id == base.ID_NIL || len(ctx.anim_cache) == 0 do return
    entry := anim_get_or_create(ctx, id, value)
    entry.value    = value
    entry.velocity = 0
}

// Frame-rate-independent exponential decay keyed by `id`. Requests redraws only while moving.
@(require_results)
animate_f32 :: proc(
    ctx:         ^State,
    id:          base.Id,
    target:      f32,
    half_life_s: f32        = 0.045,
    initial:     Maybe(f32) = nil,
    epsilon:     f32        = 0.001,
) -> f32 {
    if ctx == nil || id == base.ID_NIL || len(ctx.anim_cache) == 0 do return target
    entry := anim_get_or_create(ctx, id, initial.? or_else target)
    diff  := target - entry.value
    if math.abs(diff) <= epsilon {
        entry.value    = target
        entry.velocity = 0
        return target
    }
    alpha := 1.0 - math.pow(f32(0.5), ctx.dt_s / max(half_life_s, 0.001))
    entry.value += diff * alpha
    if math.abs(target - entry.value) <= epsilon {
        entry.value    = target
        entry.velocity = 0
    } else {
        ctx.animating = true
    }
    return entry.value
}

// Critically-damped (or underdamped) spring keyed by `id`. Snaps cleanly so idle apps sleep at 0% CPU.
@(require_results)
spring_f32 :: proc(
    ctx:       ^State,
    id:        base.Id,
    target:    f32,
    stiffness: f32        = 300.0,
    damping:   f32        = 32.0,
    initial:   Maybe(f32) = nil,
    epsilon:   f32        = 0.001,
) -> f32 {
    if ctx == nil || id == base.ID_NIL || len(ctx.anim_cache) == 0 do return target
    entry := anim_get_or_create(ctx, id, initial.? or_else target)
    if math.abs(target - entry.value) <= epsilon && math.abs(entry.velocity) <= epsilon * 10.0 {
        entry.value    = target
        entry.velocity = 0
        return target
    }

    // Two semi-implicit substeps keep the spring unconditionally stable even at high stiffness.
    sub_dt := min(ctx.dt_s, 1.0 / 30.0) * 0.5
    for _ in 0 ..< 2 {
        accel          := (target - entry.value) * stiffness - entry.velocity * damping
        entry.velocity += accel * sub_dt
        entry.value    += entry.velocity * sub_dt
    }
    if math.abs(target - entry.value) <= epsilon && math.abs(entry.velocity) <= epsilon * 10.0 {
        entry.value    = target
        entry.velocity = 0
    } else {
        ctx.animating = true
    }
    return entry.value
}

// =================================================================================================
// Pointer Routing
// =================================================================================================

// Last frame's boxes. Parents come first, so on one layer the highest index is on top.
@(private = "file")
pick :: proc(ctx: ^State, pos_px: [2]f32, want_scroller: bool = true) -> (target, scroller: i32, layer_min: u8) {
    layer_min = max(ctx.prev_modal_layer, ctx.pointer_floor_layer)
    for overlay in ctx.prev_overlays[:ctx.prev_overlay_count] {
        if overlay.layer > layer_min && base.rect_contains(overlay.rect, pos_px) {
            layer_min = overlay.layer
        }
    }

    top_layer      := int(ctx.max_layer_used)
    target_layer   := -1
    scroller_layer := top_layer if !want_scroller else -1
    for box_idx := ctx.box_count - 1; box_idx > int(BOX_ROOT); box_idx -= 1 {
        box   := &ctx.boxes[box_idx]
        layer := int(box.layer)
        if box.layer < layer_min do continue

        wants_target   := layer > target_layer   && (.Clickable in box.flags || .Draggable in box.flags)
        wants_scroller := layer > scroller_layer && (box.flags & { .Scroll_X, .Scroll_Y, .Takes_Wheel } != {})
        if !wants_target && !wants_scroller do continue
        if !base.rect_contains(rect_intersect_clip(box.rect, box.clip_px), pos_px) do continue

        if wants_target {
            target       = i32(box_idx)
            target_layer = layer
        }
        if wants_scroller {
            scroller       = i32(box_idx)
            scroller_layer = layer
        }
        if target_layer == top_layer && scroller_layer == top_layer do break
    }
    return target, scroller, layer_min
}

@(private = "file")
box_takes_wheel :: proc(ctx: ^State, box: ^Box) -> bool {
    if .Takes_Wheel in box.flags do return true

    entry := scroll_entry_ptr(ctx, box.id)
    if entry == nil do return false

    // At its end, a list lets the wheel through to the page.
    can_move :: proc(entry: ^Scroll_Entry, axis: int, step: f32) -> bool {
        limit_px := entry.content_px[axis] - entry.view_px[axis]
        pos_px   := entry.target_offset_px[axis]
        return pos_px < limit_px - 0.5 if step > 0 else limit_px > 0.5 && pos_px > 0.5
    }
    wheel    := ctx.input.wheel_delta
    scroll_x := .Scroll_X in box.flags
    scroll_y := .Scroll_Y in box.flags
    if wheel.x != 0 && scroll_x && can_move(entry, 0, wheel.x) do return true
    if wheel.y == 0 do return false
    if scroll_x && (!scroll_y || .Shift in ctx.input.modifiers) do return can_move(entry, 0, -wheel.y)
    return scroll_y && can_move(entry, 1, -wheel.y)
}

// Once, before any widget runs: widgets are submitted parents first, so the first to grab would be the wrong one.
@(private = "file")
route_pointer :: proc(ctx: ^State) {
    ctx.pointer_layer_min  = 0
    ctx.pointer_target_id  = base.ID_NIL
    ctx.pointer_path_count = 0
    ctx.wheel_target_id    = base.ID_NIL
    ctx.text_edit_blur     = false

    if ctx.input.mouse_window == ctx.window {
        target, scroller, layer_min := pick(ctx, ctx.input.mouse_pos_px, ctx.input.wheel_delta != {})
        ctx.pointer_layer_min = layer_min
        ctx.pointer_target_id = ctx.boxes[target].id if target != BOX_NIL else base.ID_NIL

        for box_idx := target; box_idx != BOX_NIL && ctx.pointer_path_count < POINTER_PATH_CAPACITY; box_idx = ctx.boxes[box_idx].parent {
            box := &ctx.boxes[box_idx]
            if .Clickable in box.flags || .Draggable in box.flags {
                ctx.pointer_path[ctx.pointer_path_count] = box.id
                ctx.pointer_path_count += 1
            }
        }

        if ctx.input.wheel_delta != {} {
            for box_idx := scroller; box_idx != BOX_NIL; box_idx = ctx.boxes[box_idx].parent {
                if box_takes_wheel(ctx, &ctx.boxes[box_idx]) {
                    ctx.wheel_target_id = ctx.boxes[box_idx].id
                    break
                }
            }
        }
    }

    // What was under the press, not under the mouse now.
    mask := u32(base.EVENT_CAPACITY - 1)
    for event_idx := ctx.events.head; event_idx != ctx.events.tail; event_idx += 1 {
        event := &ctx.events.items[event_idx & mask]
        if event.kind != .Mouse_Button || !event.is_down || event.window != ctx.window do continue
        target, _, layer := pick(ctx, event.pos_px, false)
        // A middle press on a button in a canvas is for the canvas: take the first box that wants it.
        for box_idx := target; box_idx != BOX_NIL; box_idx = ctx.boxes[box_idx].parent {
            if ctx.boxes[box_idx].flags & BUTTON_FLAGS[event.mouse_button] != {} {
                target = box_idx
                break
            }
        }
        event.ui_target = ctx.boxes[target].id if target != BOX_NIL else base.ID_NIL
        event.ui_layer  = layer
        if ctx.text_edit.id != base.ID_NIL && event.ui_target != ctx.text_edit.id && ctx.pointer_floor_layer == 0 && ctx.menu.id != ctx.text_edit.id {
            ctx.text_edit_blur = true
        }
    }
}

// What a box must ask for to get each button.
@(private = "file", rodata)
BUTTON_FLAGS := [base.Mouse_Button]Box_Flags{
    .Left   = { .Clickable, .Draggable },
    .Middle = { .Takes_Middle },
    .Right  = { .Takes_Right },
}

@(private = "file")
consume_press :: proc(ctx: ^State, id: base.Id, flags: Box_Flags, hit_rect: base.Rect) -> (pos_px: [2]f32, button: base.Mouse_Button, ok: bool) {
    mask := u32(base.EVENT_CAPACITY - 1)
    for event_idx := ctx.events.head; event_idx != ctx.events.tail; event_idx += 1 {
        event := &ctx.events.items[event_idx & mask]
        if event.consumed || event.kind != .Mouse_Button || !event.is_down do continue
        if flags & BUTTON_FLAGS[event.mouse_button] == {} || event.window != ctx.window do continue
        if event.ui_target != id && !(event.ui_target == base.ID_NIL && base.rect_contains(hit_rect, event.pos_px)) do continue
        event.consumed = true
        return event.pos_px, event.mouse_button, true
    }
    return {}, .Left, false
}

// =================================================================================================
// Frame
// =================================================================================================

begin_frame :: proc(
    ctx:             ^State,
    window:          base.Window_Handle,
    input:           ^base.Input_State,
    events:          ^base.Event_Queue,
    viewport_width:  i32,
    viewport_height: i32,
    dpi_scale:       f32,
    dt_s:            f32    = 1.0 / 60.0,
    safe_insets_px:  [4]f32 = {},
) {
    assert(ctx != nil)
    assert(len(ctx.boxes) > 0, "ui.init must be called before ui.begin_frame")
    assert(input != nil)
    assert(events != nil)

    ctx.window                   = window
    ctx.input                    = input
    ctx.events                   = events
    ctx.viewport_size_px         = { f32(viewport_width), f32(viewport_height) }
    ctx.safe_insets_px           = safe_insets_px
    ctx.dpi_scale                = dpi_scale
    ctx.dt_s                     = clamp(dt_s, 0.001, 0.05)
    ctx.animating                = false
    ctx.needs_redraw             = false
    ctx.next_wakeup_ms           = 0
    ctx.desired_cursor           = .Arrow
    ctx.debug_overflow_count     = 0
    ctx.debug_duplicate_id_count = 0
    ctx.dropped_box_count        = 0
    ctx.frame_index             += 1
    if ctx.frame_index == 0 {
        mem.zero_slice(ctx.rect_cache)
        ctx.rect_cache_frame = 0
        ctx.frame_index      = 1
    }
    ctx.used_rect_count          = 0
    ctx.text_arena_used          = 0
    ctx.has_wrapped_text         = false
    ctx.has_layer_groups         = false
    for l in 0 ..< LAYER_COUNT {
        ctx.layer_first_box[l] = max(int)
        ctx.layer_last_box[l]  = -1
    }
    if ctx.names != nil do names_begin_frame(ctx.names)
    ctx.cur_capture_tab          = false
    ctx.frame_start_hot          = ctx.hot_id
    ctx.frame_start_active       = ctx.active_id
    ctx.frame_start_focus        = ctx.focus_id
    ctx.hot_id                   = base.ID_NIL

    ctx.focus_step        = 0
    ctx.focus_step_event  = events.tail
    ctx.focus_next_widget = false
    ctx.focus_seen        = false
    ctx.first_focus_id    = base.ID_NIL
    ctx.last_focus_id     = base.ID_NIL
    ctx.prev_focus_id     = base.ID_NIL
    ctx.text_edit.stepped = false
    ctx.text_input_active = false
    ctx.tooltip.id        = base.ID_NIL

    ctx.overlay_depth     = 0
    ctx.cur_overlay_count = 0
    ctx.cur_modal_layer   = 0

    if !ctx.prev_capture_tab {
        mask := u32(base.EVENT_CAPACITY - 1)
        for event_idx := events.head; event_idx != events.tail; event_idx += 1 {
            event := &events.items[event_idx & mask]
            if event.consumed || event.kind != .Key || !event.is_down || event.key != .Tab do continue
            if event.modifiers != {} && event.modifiers != { .Shift } do continue
            event.consumed        = true
            ctx.focus_step        = -1 if .Shift in event.modifiers else +1
            ctx.focus_step_event  = event_idx
            ctx.focus_by_keyboard = true
            if ctx.focus_id == base.ID_NIL do ctx.focus_id = ctx.focus_anchor_id
            break
        }
    }

    route_pointer(ctx) // Last use of the previous frame's boxes
    ctx.context_layer_min = max(ctx.menu.layer, ctx.pointer_floor_layer) if ctx.menu.id != base.ID_NIL else ctx.pointer_layer_min
    ctx.menu.stepped      = false

    // The nil box is magenta, in case it is ever drawn.
    ctx.max_layer_used  = 0
    ctx.box_count       = 2
    ctx.parent_depth    = 1
    ctx.parent_stack[0] = BOX_ROOT
    ctx.boxes[BOX_NIL]     = {}
    ctx.box_draws[BOX_NIL] = Box_Draw{
        style = Box_Style{
            fill_color  = base.rgba8(255, 0, 255, 255),
        },
    }
    ctx.boxes[BOX_ROOT] = Box{
        id               = base.Id(0x524f4f545f554930),
        parent           = BOX_NIL,
        first_child      = BOX_NIL,
        last_child       = BOX_NIL,
        next_sibling     = BOX_NIL,
        axis             = .Col,
        computed_size_px = ctx.viewport_size_px,
        rect             = { 0, 0, ctx.viewport_size_px.x, ctx.viewport_size_px.y },
        clip_px          = { 0, 0, ctx.viewport_size_px.x, ctx.viewport_size_px.y },
    }
    ctx.box_draws[BOX_ROOT] = {}
}

request_redraw :: proc(ctx: ^State) {
    ctx.needs_redraw = true
}

// Schedules a one-shot wakeup after `delay_ms` so timed UI (e.g. tooltip hover) sleeps instead of spinning frames.
request_wakeup_ms :: proc(ctx: ^State, delay_ms: u32) {
    if delay_ms == 0 {
        ctx.needs_redraw = true
        return
    }
    if ctx.next_wakeup_ms == 0 || delay_ms < ctx.next_wakeup_ms {
        ctx.next_wakeup_ms = delay_ms
    }
}

@(require_results)
end_frame :: proc(ctx: ^State) -> (needs_redraw: bool) {
    assert(ctx != nil)
    assert(ctx.parent_depth == 1, "unbalanced UI container push/pop")

    // Tab wraps, and starts over when the focused widget is gone or behind a modal.
    if ctx.first_focus_id != base.ID_NIL {
        if ctx.focus_step == +1 && (ctx.focus_next_widget || !ctx.focus_seen) {
            ctx.focus_id = ctx.first_focus_id
        } else if ctx.focus_step == -1 {
            ctx.focus_id = ctx.last_focus_id
        }
    }

    if ctx.active_button not_in ctx.input.mouse_down {
        ctx.active_id     = base.ID_NIL
        ctx.active_button = .Left
    }

    // The edited field was not submitted: free the buffer.
    if ctx.text_edit.id != base.ID_NIL && !ctx.text_edit.stepped {
        if ctx.focus_id == ctx.text_edit.id do ctx.focus_id = base.ID_NIL
        ctx.text_edit.id = base.ID_NIL
    }
    if !ctx.menu.stepped do ctx.menu.id = base.ID_NIL // Its owner is gone

    layout_solve(ctx)
    if layout_moved(ctx) do ctx.needs_redraw = true

    // A full atlas is wiped in the middle of a draw, and the quads before it show wrong glyphs: emit again.
    first_prim       := ctx.prims.count if ctx.prims != nil else 0
    atlas_generation := ctx.text.atlas_generation if ctx.text != nil else 0
    draw_boxes(ctx)
    if ctx.text != nil && ctx.prims != nil && ctx.text.atlas_generation != atlas_generation {
        ctx.prims.count            = first_prim
        ctx.prims.root_count       = 0
        ctx.prims.layer_pass_count = 0
        draw_boxes(ctx)
        if first_prim > 0 do ctx.needs_redraw = true // Text drawn by the app itself
    }

    modal_changed := ctx.prev_modal_layer != ctx.cur_modal_layer
    ctx.prev_overlay_count = ctx.cur_overlay_count
    ctx.prev_overlays      = ctx.cur_overlays
    ctx.prev_modal_layer   = ctx.cur_modal_layer
    ctx.prev_capture_tab   = ctx.cur_capture_tab

    return ctx.needs_redraw ||
           ctx.animating ||
           modal_changed ||
           (ctx.focus_id  != ctx.frame_start_focus) ||
           (ctx.active_id != ctx.frame_start_active)
}

// =================================================================================================
// Boxes & Interaction
// =================================================================================================

// BOX_NIL when the table is full: the box and all later ones are skipped and counted.
push_box :: proc(ctx: ^State, spec: Box_Spec) -> i32 {
    assert(ctx.parent_depth > 0)
    assert(spec.floating_rect == {} || .Floating in spec.flags, "floating_rect needs .Floating")
    assert(spec.axis == .Row || .Wrap_Children not_in spec.flags, ".Wrap_Children only works in a row")
    if ctx.box_count >= len(ctx.boxes) {
        ctx.dropped_box_count += 1
        return BOX_NIL
    }

    idx        := i32(ctx.box_count)
    parent_idx := ctx.parent_stack[ctx.parent_depth - 1]
    parent     := &ctx.boxes[parent_idx]

    box_text := spec.text
    if len(box_text) > 0 && .Draw_Text in spec.flags {
        // Copied into the per-frame linear arena: the caller's buffer may be gone when it is drawn.
        if ctx.text_arena_used + len(box_text) <= len(ctx.text_arena) {
            dst := ctx.text_arena[ctx.text_arena_used : ctx.text_arena_used + len(box_text)]
            copy(dst, box_text)
            ctx.text_arena_used += len(box_text)
            box_text = string(dst)
        } else {
            box_text = strings.clone(box_text, context.temp_allocator)
        }
        if spec.style.text_overflow == .Wrap_Word || spec.style.text_overflow == .Wrap_Char {
            ctx.has_wrapped_text = true
        }
    }

    box_layer := spec.layer
    if box_layer == 0 && ctx.overlay_depth > 0 {
        box_layer = layer(ctx)
    }
    if box_layer > ctx.max_layer_used {
        ctx.max_layer_used = box_layer
    }
    if int(idx) < ctx.layer_first_box[box_layer] do ctx.layer_first_box[box_layer] = int(idx)
    if int(idx) > ctx.layer_last_box[box_layer]  do ctx.layer_last_box[box_layer]  = int(idx)

    ctx.boxes[idx] = Box{
        id               = spec.id,
        flags            = spec.flags,
        parent           = parent_idx,
        first_child      = BOX_NIL,
        last_child       = BOX_NIL,
        next_sibling     = BOX_NIL,
        size             = spec.size,
        min_size_lp      = spec.min_size_lp,
        pad_lp           = spec.pad_lp,
        rect             = spec.floating_rect if (.Floating in spec.flags) else {},
        scroll_offset_px = spec.scroll_offset_px,
        gap_lp           = spec.gap_lp,
        axis             = spec.axis,
        cross_align      = spec.cross_align,
        layer            = box_layer,
        text_overflow    = spec.style.text_overflow,
    }
    ctx.box_draws[idx] = Box_Draw{
        style            = spec.style,
        text             = box_text,
        custom_draw      = spec.custom_draw,
        custom_draw_data = spec.custom_draw_data,
    }
    ctx.box_count += 1

    if parent.first_child == BOX_NIL {
        parent.first_child = idx
        parent.last_child  = idx
    } else {
        ctx.boxes[parent.last_child].next_sibling = idx
        parent.last_child = idx
    }
    parent.child_count += 1
    return idx
}

// For your own containers: every push needs its pop_parent. box(), row() and col() pop by themselves.
push_parent :: proc(ctx: ^State, box_idx: i32) {
    assert(ctx.parent_depth < PARENT_STACK_CAPACITY, "PARENT_STACK_CAPACITY exceeded")
    ctx.parent_stack[ctx.parent_depth] = box_idx
    ctx.parent_depth += 1
}

pop_parent :: proc(ctx: ^State) {
    assert(ctx.parent_depth > 1, "UI parent stack underflow")
    closed_idx := ctx.parent_stack[ctx.parent_depth - 1]
    ctx.box_draws[closed_idx].subtree_end = i32(ctx.box_count)
    ctx.parent_depth -= 1
}

// What every container below is made of. Later boxes go into it until pop_parent.
// `floating_rect` (real px) takes it out of the flow.
push_container :: proc(
    ctx:           ^State,
    axis:          Axis,
    desc:          Box_Desc         = {},
    loc            := #caller_location,
    floating_rect: Maybe(base.Rect) = nil,
) -> bool {
    assert(.Floating not_in desc.flags, "pass a floating_rect instead of .Floating")
    id    := desc.id_override if desc.id_override != base.ID_NIL else id_from_string(ctx, desc.id, loc)
    flags := desc.flags | draw_flags_from_style(desc.style)
    rect, is_floating := floating_rect.?
    if is_floating do flags += { .Floating }

    has_scroll_x := .Scroll_X in flags
    has_scroll_y := .Scroll_Y in flags

    scroll_offset: [2]f32
    if has_scroll_x || has_scroll_y {
        flags += { .Clip_Children }
        entry  := scroll_get_or_create(ctx, id)
        prev   := entry.offset_px
        max_px := [2]f32{
            max(entry.content_px.x - entry.view_px.x, 0) if has_scroll_x else 0,
            max(entry.content_px.y - entry.view_px.y, 0) if has_scroll_y else 0,
        }

        // 1. Touch drag-to-scroll with slop disambiguation (tap -> child click; drag >= 6 lp -> scroll & cancel child active_id).
        _, hit_rect, has_hit := cache_get_entry(ctx, id)
        if has_hit && hit_rect.width_px > 0 && hit_rect.height_px > 0 && pointer_allowed(ctx) {
            slop_px          := metric_drag_threshold_lp(ctx.metrics) * ctx.dpi_scale
            mask             := u32(base.EVENT_CAPACITY - 1)
            touch_down_ev:   ^base.Event = nil
            for ev_idx := ctx.events.head; ev_idx != ctx.events.tail; ev_idx += 1 {
                ev := &ctx.events.items[ev_idx & mask]
                if ev.window != ctx.window || ev.pointer_kind != .Touch do continue
                if ev.kind == .Mouse_Button && ev.is_down && !ev.consumed && !entry.is_touch_dragging &&
                   ctx.active_id == base.ID_NIL && base.rect_contains(hit_rect, ev.pos_px) {
                    entry.is_touch_dragging = true
                    entry.touch_scrolled    = false
                    entry.touch_pointer_id  = ev.pointer_id
                    entry.touch_start_px    = ev.pos_px
                    entry.touch_last_px     = ev.pos_px
                    entry.velocity_px_s     = {}
                    entry.target_offset_px  = entry.offset_px
                    touch_down_ev           = ev
                } else if entry.is_touch_dragging && ev.pointer_id == entry.touch_pointer_id {
                    if ev.kind == .Mouse_Move {
                        if !entry.touch_scrolled {
                            total      := ev.pos_px - entry.touch_start_px
                            scroll_d   := (math.abs(total.x) if has_scroll_x else 0) + (math.abs(total.y) if has_scroll_y else 0)
                            cross_d    := (math.abs(total.x) if !has_scroll_x else 0) + (math.abs(total.y) if !has_scroll_y else 0)
                            if cross_d >= slop_px && cross_d > scroll_d * 1.2 {
                                // Perpendicular drag (e.g. horizontal slider inside vertical scroll list): yield to child.
                                entry.is_touch_dragging = false
                                continue
                            }
                            if scroll_d < slop_px do continue
                            entry.touch_scrolled = true
                            entry.touch_last_px  = ev.pos_px
                            // Cancel any tentative child click grabbed on touch-down so lifting the finger never clicks a row.
                            if touch_down_ev != nil do touch_down_ev.consumed = true
                            ctx.active_id = base.ID_NIL
                            ctx.hot_id    = base.ID_NIL
                        }
                        delta := ev.pos_px - entry.touch_last_px
                        entry.touch_last_px = ev.pos_px
                        if has_scroll_x do entry.offset_px.x -= delta.x
                        if has_scroll_y do entry.offset_px.y -= delta.y
                        entry.target_offset_px = entry.offset_px
                        inst_vel := -delta / max(ctx.dt_s, 0.004)
                        entry.velocity_px_s = entry.velocity_px_s * 0.55 + inst_vel * 0.45
                        entry.thumb_alpha   = 1.0
                        ev.consumed         = true
                    } else if ev.kind == .Mouse_Button && !ev.is_down {
                        was_scrolled := entry.touch_scrolled
                        entry.is_touch_dragging = false
                        entry.touch_scrolled    = false
                        if was_scrolled {
                            ev.consumed   = true
                            ctx.active_id = base.ID_NIL
                            if !has_scroll_x do entry.velocity_px_s.x = 0
                            if !has_scroll_y do entry.velocity_px_s.y = 0
                        } else {
                            entry.velocity_px_s = {}
                        }
                    }
                }
            }
            if ctx.input.focus_lost {
                entry.is_touch_dragging = false
                entry.touch_scrolled    = false
            }
        }

        // 2. Smooth mouse-wheel scrolling (accumulates into target_offset_px and eases cleanly).
        if id == ctx.wheel_target_id {
            wheel_step_px := metric_wheel_step_lp(ctx.metrics) * ctx.dpi_scale
            step_px       := ctx.input.wheel_delta * wheel_step_px
            if has_scroll_x do entry.target_offset_px.x += step_px.x
            if has_scroll_x && (!has_scroll_y || .Shift in ctx.input.modifiers) {
                entry.target_offset_px.x -= step_px.y
            } else {
                entry.target_offset_px.y -= step_px.y
            }
            entry.velocity_px_s = {}
        }

        entry.target_offset_px.x = clamp(entry.target_offset_px.x, 0, max_px.x) if has_scroll_x else 0
        entry.target_offset_px.y = clamp(entry.target_offset_px.y, 0, max_px.y) if has_scroll_y else 0

        // 3. Kinetic momentum coasting after touch release, OR smooth wheel easing.
        if !entry.is_touch_dragging {
            if entry.velocity_px_s != {} {
                entry.offset_px += entry.velocity_px_s * ctx.dt_s
                decay := math.exp(-SCROLL_KINETIC_DECAY * ctx.dt_s)
                entry.velocity_px_s *= decay
                for axis in 0 ..< 2 {
                    if entry.offset_px[axis] <= 0 || entry.offset_px[axis] >= max_px[axis] {
                        entry.velocity_px_s[axis] = 0
                    }
                    if math.abs(entry.velocity_px_s[axis]) < SCROLL_KINETIC_STOP_PX_S {
                        entry.velocity_px_s[axis] = 0
                    }
                }
                entry.offset_px.x = clamp(entry.offset_px.x, 0, max_px.x) if has_scroll_x else 0
                entry.offset_px.y = clamp(entry.offset_px.y, 0, max_px.y) if has_scroll_y else 0
                entry.target_offset_px = entry.offset_px
                if entry.velocity_px_s != {} {
                    entry.thumb_alpha = 1.0
                    ctx.animating     = true
                }
            } else if entry.offset_px != entry.target_offset_px {
                alpha := 1.0 - math.pow(f32(0.5), ctx.dt_s / SCROLL_WHEEL_HALF_LIFE_S)
                for axis in 0 ..< 2 {
                    diff := entry.target_offset_px[axis] - entry.offset_px[axis]
                    if math.abs(diff) <= 0.25 {
                        entry.offset_px[axis] = entry.target_offset_px[axis]
                    } else {
                        entry.offset_px[axis] += diff * alpha
                        ctx.animating          = true
                    }
                }
            }
        }

        entry.offset_px.x = clamp(entry.offset_px.x, 0, max_px.x) if has_scroll_x else 0
        entry.offset_px.y = clamp(entry.offset_px.y, 0, max_px.y) if has_scroll_y else 0
        if entry.offset_px != prev {
            entry.thumb_alpha = 1.0
            ctx.needs_redraw  = true
        }
        scroll_offset = entry.offset_px
    }

    box_idx := push_box(ctx, Box_Spec{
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
    if box_idx == BOX_NIL do return false
    push_parent(ctx, box_idx)
    return true
}

@(private = "file")
pop_container :: proc(ctx: ^State, _: Box_Desc, _: runtime.Source_Code_Location, entered: bool) {
    if entered do pop_parent(ctx)
}

@(private = "file")
pop_box :: proc(ctx: ^State, _: Axis, _: Box_Desc, _: runtime.Source_Code_Location, entered: bool) {
    if entered do pop_parent(ctx)
}

// For an axis that is data, e.g. a panel that stacks when narrow. Else row() or col().
@(deferred_in_out = pop_box)
box :: proc(ctx: ^State, axis: Axis, desc: Box_Desc = {}, loc := #caller_location) -> bool {
    return push_container(ctx, axis, desc, loc)
}

@(deferred_in_out = pop_container)
row :: proc(ctx: ^State, desc: Box_Desc = {}, loc := #caller_location) -> bool {
    return push_container(ctx, .Row, desc, loc)
}

@(deferred_in_out = pop_container)
col :: proc(ctx: ^State, desc: Box_Desc = {}, loc := #caller_location) -> bool {
    return push_container(ctx, .Col, desc, loc)
}

@(private = "file")
pop_floating :: proc(ctx: ^State, _: base.Rect, _: Box_Desc, _: runtime.Source_Code_Location, entered: bool) {
    if entered do pop_parent(ctx)
}

@(deferred_in_out = pop_floating)
floating_col :: proc(ctx: ^State, rect: base.Rect, desc: Box_Desc = {}, loc := #caller_location) -> bool {
    return push_container(ctx, .Col, desc, loc, rect)
}

@(private = "file")
pop_layer_group :: proc(
    ctx:      ^State,
    _:        f32,
    _:        [4]f32,
    _:        Axis,
    _:        Box_Desc,
    _:        runtime.Source_Code_Location,
    entered:  bool,
) {
    if entered do pop_parent(ctx)
}

// Applies an offscreen opacity/rounded-clip layer pass to `box_idx`. No-op at steady state (opacity >= 0.999 and radii == 0).
set_box_layer_opacity :: proc(ctx: ^State, box_idx: i32, opacity: f32, radii_lp: [4]f32 = {}) {
    if ctx == nil || box_idx <= BOX_ROOT || int(box_idx) >= ctx.box_count do return
    clamped := clamp(opacity, 0.0, 1.0)
    if clamped < 0.999 || radii_lp != {} {
        draw := &ctx.box_draws[box_idx]
        draw.layer_opacity       = -1.0 if clamped <= 0.001 else clamped
        draw.layer_clip_radii_lp = radii_lp
        ctx.has_layer_groups     = true
    }
}

set_current_layer_opacity :: proc(ctx: ^State, opacity: f32, radii_lp: [4]f32 = {}) {
    if ctx == nil || ctx.parent_depth <= 1 do return
    set_box_layer_opacity(ctx, ctx.parent_stack[ctx.parent_depth - 1], opacity, radii_lp)
}

// Renders this container and its entire subtree into a pooled offscreen target, then composites it at `opacity`
// with optional rounded-rect `radii_lp` clipping (no double-blending seams on overlapping children).
@(deferred_in_out = pop_layer_group)
layer_group :: proc(
    ctx:      ^State,
    opacity:  f32      = 1.0,
    radii_lp: [4]f32   = {},
    axis:     Axis     = .Col,
    desc:     Box_Desc = {},
    loc := #caller_location,
) -> bool {
    if !push_container(ctx, axis, desc, loc) do return false
    set_current_layer_opacity(ctx, opacity, radii_lp)
    return true
}

// 0 outside any overlay.
@(require_results)
layer :: proc(ctx: ^State) -> u8 {
    return u8(min(ctx.overlay_depth, LAYER_COUNT - 1))
}

@(require_results)
pointer_allowed :: proc(ctx: ^State) -> bool {
    return layer(ctx) >= ctx.pointer_layer_min
}

// False behind a modal: no keys for what cannot be clicked.
@(require_results)
keyboard_allowed :: proc(ctx: ^State) -> bool {
    return layer(ctx) >= max(ctx.prev_modal_layer, ctx.cur_modal_layer)
}

// Boundary accessors for widget libraries (`kit`): avoids reaching into parent_stack, boxes, box_draws, or overlay internals.

@(require_results)
current_box :: proc(ctx: ^State) -> ^Box {
    assert(ctx != nil && ctx.parent_depth > 0)
    return &ctx.boxes[ctx.parent_stack[ctx.parent_depth - 1]]
}

@(require_results)
current_box_id :: proc(ctx: ^State) -> base.Id {
    return current_box(ctx).id
}

set_current_custom_draw :: proc(ctx: ^State, draw_proc: Box_Custom_Draw_Proc, user_data: rawptr) {
    assert(ctx != nil && ctx.parent_depth > 0)
    draw := &ctx.box_draws[ctx.parent_stack[ctx.parent_depth - 1]]
    draw.custom_draw      = draw_proc
    draw.custom_draw_data = user_data
}

set_focus :: proc(ctx: ^State, id: base.Id) {
    ctx.focus_id = id
}

clear_focus :: proc(ctx: ^State) {
    ctx.focus_id = base.ID_NIL
}

@(require_results)
is_focused :: proc(ctx: ^State, id: base.Id) -> bool {
    return id != base.ID_NIL && ctx.focus_id == id
}

set_text_input :: proc(ctx: ^State, pos_px: [2]f32, height_px: f32) {
    ctx.text_input_active    = true
    ctx.text_input_pos_px    = pos_px
    ctx.text_input_height_px = height_px
}

set_text_input_pos :: proc(ctx: ^State, pos_px: [2]f32) {
    ctx.text_input_pos_px = pos_px
}

@(require_results)
root_bounds_px :: proc(ctx: ^State) -> [2]f32 {
    return { ctx.boxes[BOX_ROOT].clip_px.z, ctx.boxes[BOX_ROOT].clip_px.w }
}

// Top, right, bottom, left safe-area insets in logical px (0 on desktop; notch/home-bar/keyboard on mobile).
@(require_results)
safe_insets_lp :: proc(ctx: ^State) -> [4]f32 {
    scale := max(ctx.dpi_scale, 0.25)
    return ctx.safe_insets_px / scale
}

Overlay_Mark :: struct {
    modal_layer:   u8,
    overlay_count: int,
}

@(require_results)
overlay_mark :: proc(ctx: ^State) -> Overlay_Mark {
    return { modal_layer = ctx.cur_modal_layer, overlay_count = ctx.cur_overlay_count }
}

overlay_restore :: proc(ctx: ^State, mark: Overlay_Mark) {
    ctx.cur_modal_layer   = mark.modal_layer
    ctx.cur_overlay_count = mark.overlay_count
}

@(require_results)
has_modal :: proc(ctx: ^State) -> bool {
    return ctx.prev_modal_layer > 0 || ctx.cur_modal_layer > 0
}

@(private = "file")
pop_overlay :: proc(ctx: ^State, _: base.Rect, _: Box_Desc, _: bool, _: runtime.Source_Code_Location, entered: bool) {
    if entered {
        assert(ctx.overlay_depth > 0, "UI overlay stack underflow")
        ctx.overlay_depth -= 1
        pop_parent(ctx)
        pop_parent(ctx)
    }
}

// On top, never clipped by a scroll box. `modal` blocks everything below.
@(deferred_in_out = pop_overlay)
overlay :: proc(ctx: ^State, rect: base.Rect, desc: Box_Desc = {}, modal := false, loc := #caller_location) -> bool {
    ctx.overlay_depth += 1
    if ctx.cur_overlay_count < OVERLAY_CAPACITY && rect.width_px > 0 && rect.height_px > 0 {
        ctx.cur_overlays[ctx.cur_overlay_count] = Overlay{ rect = rect, layer = layer(ctx) }
        ctx.cur_overlay_count += 1
    }
    if modal do ctx.cur_modal_layer = max(ctx.cur_modal_layer, layer(ctx))
    push_parent(ctx, BOX_ROOT)
    if !push_container(ctx, .Col, desc, loc, rect) {
        pop_parent(ctx)
        ctx.overlay_depth -= 1
        return false
    }
    return true
}

@(deferred_in_out = pop_container)
scroll_col :: proc(ctx: ^State, desc: Box_Desc = {}, loc := #caller_location) -> bool {
    d := desc
    d.flags += { .Scroll_Y }
    return push_container(ctx, .Col, d, loc)
}

@(deferred_in_out = pop_container)
scroll_row :: proc(ctx: ^State, desc: Box_Desc = {}, loc := #caller_location) -> bool {
    d := desc
    d.flags += { .Scroll_X }
    return push_container(ctx, .Row, d, loc)
}

// For a widget that knows its new size before layout does, or scrolling is clamped to last frame's.
scroll_set_content :: proc(ctx: ^State, id: base.Id, content_px: [2]f32) {
    scroll_get_or_create(ctx, id).content_px = content_px
}

scroll_set_x :: proc(ctx: ^State, id: base.Id, offset_x_px: f32) {
    entry := scroll_get_or_create(ctx, id)
    prev  := entry.offset_px.x
    clamped := clamp(offset_x_px, 0, max(entry.content_px.x - entry.view_px.x, 0))
    entry.offset_px.x        = clamped
    entry.target_offset_px.x = clamped
    entry.velocity_px_s.x    = 0
    if entry.offset_px.x != prev {
        ctx.needs_redraw = true
    }
}

scroll_set_y :: proc(ctx: ^State, id: base.Id, offset_y_px: f32) {
    entry := scroll_get_or_create(ctx, id)
    prev  := entry.offset_px.y
    clamped := clamp(offset_y_px, 0, max(entry.content_px.y - entry.view_px.y, 0))
    entry.offset_px.y        = clamped
    entry.target_offset_px.y = clamped
    entry.velocity_px_s.y    = 0
    if entry.offset_px.y != prev {
        ctx.needs_redraw = true
    }
}

// Just enough to show [top_px, bottom_px) of the content.
scroll_show_range :: proc(ctx: ^State, id: base.Id, top_px, bottom_px: f32) {
    offset_px, _, view_px, has_scroll := scroll_info(ctx, id)
    if !has_scroll || view_px.y <= 0 do return
    if top_px < offset_px.y {
        scroll_set_y(ctx, id, top_px)
    } else if bottom_px > offset_px.y + view_px.y {
        scroll_set_y(ctx, id, bottom_px - view_px.y)
    }
}

spacer :: proc(ctx: ^State, weight: f32 = 1.0, loc := #caller_location) {
    _ = push_box(ctx, Box_Spec{
        id   = id_from_string(ctx, "", loc),
        size = { size_grow(weight), size_grow(weight) },
    })
}

// Makes `id` a Tab stop. Tables and trees call it themselves, the rest goes through interact().
@(require_results)
focusable :: proc(ctx: ^State, id: base.Id) -> (focused: bool) {
    if !keyboard_allowed(ctx) do return false

    if ctx.first_focus_id == base.ID_NIL do ctx.first_focus_id = id
    if ctx.focus_id == id              do ctx.focus_seen = true

    if ctx.focus_step == +1 && ctx.focus_next_widget {
        ctx.focus_id          = id
        ctx.focus_seen        = true
        ctx.focus_next_widget = false
        ctx.focus_step        = 0
    } else if ctx.focus_step == +1 && ctx.focus_id == id {
        ctx.focus_next_widget = true
    } else if ctx.focus_step == -1 && ctx.focus_id == id && ctx.prev_focus_id != base.ID_NIL {
        ctx.focus_id   = ctx.prev_focus_id // First widget: end_frame wraps to the last
        ctx.focus_step = 0
    }

    ctx.prev_focus_id = id
    ctx.last_focus_id = id
    return ctx.focus_id == id
}

// Uses last frame's rect.
@(require_results)
interact :: proc(ctx: ^State, id: base.Id, flags: Box_Flags) -> Signal {
    rect, hit_rect, has_rect := cache_use(ctx, id)
    sig := Signal{ prev_rect = rect }

    takes_focus := .Focusable in flags
    if takes_focus do _ = focusable(ctx, id)

    pointer_interactive := .Clickable in flags || .Draggable in flags
    if has_rect && pointer_interactive {
        can_hit := hit_rect.width_px > 0 && hit_rect.height_px > 0 && pointer_allowed(ctx)
        inside  := can_hit && ctx.input.mouse_window == ctx.window && base.rect_contains(hit_rect, ctx.input.mouse_pos_px)
        if inside && (ctx.active_id == base.ID_NIL || ctx.active_id == id) {
            sig.hovered        = ctx.pointer_target_id == id || ctx.pointer_target_id == base.ID_NIL
            sig.hovered_within = sig.hovered
            for path_idx in 0 ..< ctx.pointer_path_count {
                if ctx.pointer_path[path_idx] == id do sig.hovered_within = true
            }
            if sig.hovered do ctx.hot_id = id
        }

        if can_hit && ctx.active_id == base.ID_NIL {
            if down_pos_px, button, ok := consume_press(ctx, id, flags, hit_rect); ok {
                ctx.active_id            = id
                ctx.active_button        = button
                ctx.active_drag_start_px = down_pos_px
                ctx.focus_by_keyboard    = false
                ctx.tooltip.muted        = true
                if takes_focus do ctx.focus_id = id
                sig.pressed = true
            }
        }

        if ctx.active_id == id {
            sig.active = true
            sig.button = ctx.active_button
            up_pos_px, _, went_up := base.input_consume_mouse_button(ctx.events, ctx.window, ctx.active_button, false)
            if .Draggable in flags {
                // From the press to the release, not from last frame's mouse: a fast mouse covers many px in between.
                from_px := ctx.active_drag_start_px if sig.pressed else ctx.input.prev_mouse_pos_px
                to_px   := up_pos_px if went_up else ctx.input.mouse_pos_px
                sig.dragging      = !went_up
                sig.drag_start_px = ctx.active_drag_start_px
                sig.drag_delta_px = to_px - from_px
                sig.drag_total_px = to_px - ctx.active_drag_start_px
            }
            if went_up {
                ctx.active_id     = base.ID_NIL
                ctx.active_button = .Left
                sig.active        = false
                sig.released      = true
                if .Clickable in flags && can_hit && base.rect_contains(hit_rect, up_pos_px) {
                    sig.clicked = true
                }
            }
        }
    }

    if .Takes_Wheel in flags && ctx.wheel_target_id == id {
        sig.wheel        = ctx.input.wheel_delta
        ctx.needs_redraw = true
    }

    owns_menu        := ctx.menu.id == id // Keeps the focus, but the keys go to the menu
    sig.focused       = takes_focus && ctx.focus_id == id && (keyboard_allowed(ctx) || owns_menu)
    sig.focus_visible = sig.focused && ctx.focus_by_keyboard
    if .Editable in flags && (sig.hovered || sig.active) {
        ctx.desired_cursor = .IBeam
    }
    if sig.focused && !owns_menu && .Clickable in flags && .Editable not_in flags {
        if base.input_consume_key_press(ctx.events, .Space) || base.input_consume_key_press(ctx.events, .Enter) {
            sig.clicked = true
        }
    }

    if sig.clicked || sig.pressed || (sig.dragging && (sig.drag_delta_px.x != 0 || sig.drag_delta_px.y != 0)) {
        ctx.needs_redraw = true
    }

    return sig
}

// =================================================================================================
// Clipboard & Editing Keys
// =================================================================================================

@(require_results)
clipboard_get :: proc(ctx: ^State, allocator := context.temp_allocator) -> (text: string, ok: bool) {
    assert(ctx != nil)
    if ctx.platform_io.clipboard_get == nil do return "", false
    return ctx.platform_io.clipboard_get(ctx.platform_io.user_data, allocator)
}

clipboard_set :: proc(ctx: ^State, text: string) -> bool {
    assert(ctx != nil)
    if ctx.platform_io.clipboard_set == nil do return false
    return ctx.platform_io.clipboard_set(ctx.platform_io.user_data, text)
}

capture_tab_next_frame :: proc(ctx: ^State) {
    assert(ctx != nil)
    ctx.cur_capture_tab = true
}

// =================================================================================================
// Layout (5 passes: fit X, grow and shrink X, wrap, fit Y, place)
// =================================================================================================

// Lines go into ctx.wrapped_lines.
@(private = "file")
wrap_box_text :: proc(ctx: ^State, box: ^Box, draw: ^Box_Draw, avail_w_px, font_px: f32) {
    text := draw.text
    if len(text) == 0 do return

    font_id       := draw.style.font_id
    char_only     := box.text_overflow == .Wrap_Char
    draw.first_line = i32(ctx.wrapped_line_count)
    lines_added   := u16(0)
    line_height_px := box.text_size_px.y

    pos := 0
    for pos <= len(text) {
        if ctx.wrapped_line_count >= len(ctx.wrapped_lines) do break

        hard_end := pos
        for hard_end < len(text) && text[hard_end] != '\n' {
            hard_end += 1
        }
        hard_line := text[pos:hard_end]
        out_slice := ctx.wrapped_lines[ctx.wrapped_line_count:]
        added, measured_h := font.wrap_hard_line(
            ctx.text, font_px, hard_line, avail_w_px, font_id, u32(pos), out_slice, char_only,
        )
        if measured_h > 0 do line_height_px = measured_h
        ctx.wrapped_line_count += added
        lines_added           += u16(added)

        if hard_end >= len(text) do break
        pos = hard_end + 1
        if pos == len(text) do break
    }

    draw.line_count = lines_added
    if line_height_px <= 0 {
        line_height_px = measure_text(ctx, font_px, "Ag", font_id).y
    }
    draw.line_height_px = math.ceil(line_height_px * 1.25)
}

@(private = "file")
child_can_shrink :: proc(child: ^Box, axis: int) -> bool {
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
percent_px :: proc(inner_px, gap_px, fraction: f32) -> f32 {
    return max((inner_px + gap_px) * fraction - gap_px, 0)
}

// `axis`: 0 = X, 1 = Y.
@(private = "file")
resolve_main_axis_sizes :: proc(
    ctx:          ^State,
    b:            ^Box,
    axis:         int,
    inner_px:     f32,
    gap_px:       f32,
    allow_shrink: bool,
    scale:        f32,
) {
    used_non_grow_px: f32 = 0
    grow_weight_sum:  f32 = 0
    flow_child_count: i32 = 0

    for child_idx := b.first_child; child_idx != BOX_NIL; child_idx = ctx.boxes[child_idx].next_sibling {
        child := &ctx.boxes[child_idx]
        if .Floating in child.flags do continue
        flow_child_count += 1

        switch child.size[axis].kind {
        case .Percent:
            child.computed_size_px[axis] = max(child.min_size_lp[axis] * scale, percent_px(inner_px, gap_px, child.size[axis].value))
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
    for child_idx := b.first_child; child_idx != BOX_NIL; child_idx = ctx.boxes[child_idx].next_sibling {
        child := &ctx.boxes[child_idx]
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
        for child_idx := b.first_child; child_idx != BOX_NIL; child_idx = ctx.boxes[child_idx].next_sibling {
            child := &ctx.boxes[child_idx]
            if !child_can_shrink(child, axis) do continue
            min_px := child.min_size_lp[axis] * scale
            shrinkable_sum += max(child.computed_size_px[axis] - min_px, 0)
        }
        if shrinkable_sum > 0 {
            ratio := min(excess_px / shrinkable_sum, 1.0)
            for child_idx := b.first_child; child_idx != BOX_NIL; child_idx = ctx.boxes[child_idx].next_sibling {
                child := &ctx.boxes[child_idx]
                if !child_can_shrink(child, axis) do continue
                min_px := child.min_size_lp[axis] * scale
                can_shrink := max(child.computed_size_px[axis] - min_px, 0)
                child.computed_size_px[axis] -= can_shrink * ratio
            }
        }
    }
}

@(private = "file", require_results)
box_gutter_px :: proc(ctx: ^State, box: ^Box, inner_w_px, inner_h_px, scale: f32) -> (gutter_x_px, gutter_y_px: f32) {
    if ctx.scrollbar_mode != .Gutter || .Hide_Scrollbars in box.flags do return 0, 0
    has_scroll_x := .Scroll_X in box.flags
    has_scroll_y := .Scroll_Y in box.flags
    if !has_scroll_x && !has_scroll_y do return 0, 0
    entry := scroll_entry_ptr(ctx, box.id)
    if entry == nil do return 0, 0
    gutter_px := metric_scrollbar_gutter_lp(ctx.metrics) * scale
    if has_scroll_y && entry.content_px.y > entry.view_px.y + 0.5 && inner_w_px > gutter_px * 2 {
        gutter_x_px = gutter_px
    }
    if has_scroll_x && entry.content_px.x > entry.view_px.x + 0.5 && inner_h_px > gutter_px * 2 {
        gutter_y_px = gutter_px
    }
    return gutter_x_px, gutter_y_px
}

@(private = "file")
measure_axis :: proc(ctx: ^State, axis: Axis, scale: f32) {
    axis_idx    := int(axis)
    scroll_flag := Box_Flag.Scroll_X if axis == .Row else .Scroll_Y

    for box_idx := ctx.box_count - 1; box_idx > int(BOX_ROOT); box_idx -= 1 {
        box := &ctx.boxes[box_idx]
        if axis == .Row {
            box.text_size_px = {}
            if .Draw_Text in box.flags {
                draw := &ctx.box_draws[box_idx]
                if len(draw.text) > 0 && draw.style.font_size_lp > 0 {
                    is_wrapped := box.text_overflow == .Wrap_Word || box.text_overflow == .Wrap_Char
                    if is_wrapped && box.size[0].kind != .Fit {
                        // Width does not depend on unwrapped text: avoid shaping the full paragraph before Pass 3 wraps it.
                        box.text_size_px = { 0, font.line_height(ctx.text, draw.style.font_size_lp * scale, draw.style.font_id) }
                    } else {
                        box.text_size_px = measure_text(ctx, draw.style.font_size_lp * scale, draw.text, draw.style.font_id)
                    }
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
            // Pass 4 for .Wrap_Children: the sum of its lines (accounting for .Gutter scrollbar width).
            raw_inner_w    := max(box.computed_size_px.x - box.pad_lp.x * 2 * scale, 0)
            gutter_x_px, _ := box_gutter_px(ctx, box, raw_inner_w, 0, scale)
            inner_width_px := max(raw_inner_w - gutter_x_px, 1.0)
            gap_px         := box.gap_lp * scale
            line_x_px      := f32(0)
            line_h_px      := f32(0)
            line_count     := 0
            for child_idx := box.first_child; child_idx != BOX_NIL; child_idx = ctx.boxes[child_idx].next_sibling {
                child := &ctx.boxes[child_idx]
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
            for child_idx := box.first_child; child_idx != BOX_NIL; child_idx = ctx.boxes[child_idx].next_sibling {
                child := &ctx.boxes[child_idx]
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
            draw := &ctx.box_draws[box_idx]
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
resolve_axis_sizes :: proc(ctx: ^State, box: ^Box, axis: Axis, inner_px, gap_px, scale: f32) {
    axis_idx    := int(axis)
    scroll_flag := Box_Flag.Scroll_X if axis == .Row else .Scroll_Y

    if box.axis == axis {
        if axis == .Row && .Wrap_Children in box.flags {
            for child_idx := box.first_child; child_idx != BOX_NIL; child_idx = ctx.boxes[child_idx].next_sibling {
                child := &ctx.boxes[child_idx]
                if .Floating in child.flags do continue
                child_min_px := child.min_size_lp.x * scale
                switch child.size[0].kind {
                case .Percent:
                    child.computed_size_px.x = max(child_min_px, percent_px(inner_px, gap_px, child.size[0].value))
                case .Grow:
                    // At least their own width, so the others wrap.
                    child.computed_size_px.x = clamp(max(child.computed_size_px.x, child_min_px), child_min_px, max(inner_px, child_min_px))
                case .Fit:
                    if child.computed_size_px.x > inner_px && child_can_shrink(child, 0) {
                        child.computed_size_px.x = max(child_min_px, inner_px)
                    }
                case .Fixed_Lp:
                }
            }
            return
        }
        resolve_main_axis_sizes(ctx, box, axis_idx, inner_px, gap_px, scroll_flag not_in box.flags, scale)
        return
    }

    for child_idx := box.first_child; child_idx != BOX_NIL; child_idx = ctx.boxes[child_idx].next_sibling {
        child := &ctx.boxes[child_idx]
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
snap_rect :: proc(pos_px, size_px: [2]f32) -> base.Rect {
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
scroll_entry_measured :: proc(ctx: ^State, entry: ^Scroll_Entry, content_px, view_px: [2]f32) {
    ctx.used_hash    = hash_place(ctx.used_hash, { entry.content_px.x, entry.content_px.y, entry.view_px.x, entry.view_px.y })
    ctx.made_hash    = hash_place(ctx.made_hash, { content_px.x, content_px.y, view_px.x, view_px.y })
    entry.content_px = content_px
    entry.view_px    = view_px
}

@(private = "file")
layout_solve :: proc(ctx: ^State) {
    scale := ctx.dpi_scale

    // 1. Widths, bottom up
    measure_axis(ctx, .Row, scale)

    // 2. Grow and shrink widths, top down (accounting for .Gutter scrollbar width)
    for box_idx := int(BOX_ROOT); box_idx < ctx.box_count; box_idx += 1 {
        box := &ctx.boxes[box_idx]
        if box.first_child == BOX_NIL do continue
        raw_inner_w    := max(box.computed_size_px.x - box.pad_lp.x * scale * 2, 0)
        gutter_x_px, _ := box_gutter_px(ctx, box, raw_inner_w, 0, scale)
        inner_width_px := max(raw_inner_w - gutter_x_px, 0)
        resolve_axis_sizes(ctx, box, .Row, inner_width_px, box.gap_lp * scale, scale)
    }

    // 3. Wrap text (skipped when no box wraps)
    ctx.wrapped_line_count = 0
    if ctx.has_wrapped_text {
        for box_idx := int(BOX_ROOT) + 1; box_idx < ctx.box_count; box_idx += 1 {
            box     := &ctx.boxes[box_idx]
            is_wrap := box.text_overflow == .Wrap_Word || box.text_overflow == .Wrap_Char
            if is_wrap && .Draw_Text in box.flags {
                draw := &ctx.box_draws[box_idx]
                if len(draw.text) > 0 && draw.style.font_size_lp > 0 {
                    avail_width_px := max(box.computed_size_px.x - box.pad_lp.x * 2 * scale, 1.0)
                    wrap_box_text(ctx, box, draw, avail_width_px, draw.style.font_size_lp * scale)
                }
            }
        }
    }

    // 4. Heights, bottom up
    measure_axis(ctx, .Col, scale)

    // 5. Grow and shrink heights, place, clip and cache, top down
    ctx.rect_cache_frame = ctx.frame_index
    ctx.used_hash, ctx.made_hash = 0, 0
    check_diag := ctx.debug_flags != {}
    for box_idx := int(BOX_ROOT); box_idx < ctx.box_count; box_idx += 1 {
        box      := &ctx.boxes[box_idx]
        hit_rect := rect_intersect_clip(box.rect, box.clip_px)
        was_dup  := cache_put(ctx, box.id, box.rect, hit_rect)
        if was_dup {
            ctx.debug_duplicate_id_count += 1
            if .Highlight_Duplicate_Ids in ctx.debug_flags {
                ctx.box_draws[box_idx].debug_hits += { .Highlight_Duplicate_Ids }
            }
        }

        if check_diag && box_idx > int(BOX_ROOT) && box.parent != BOX_NIL && .Floating not_in box.flags {
            parent_box   := &ctx.boxes[box.parent]
            parent_rect  := parent_box.rect
            parent_clips := .Clip_Children in parent_box.flags
            overflow_x := !parent_clips && .Scroll_X not_in parent_box.flags &&
                (box.rect.x_px < parent_rect.x_px - 1.0 ||
                 box.rect.x_px + box.rect.width_px > parent_rect.x_px + parent_rect.width_px + 1.0)
            overflow_y := !parent_clips && .Scroll_Y not_in parent_box.flags &&
                (box.rect.y_px < parent_rect.y_px - 1.0 ||
                 box.rect.y_px + box.rect.height_px > parent_rect.y_px + parent_rect.height_px + 1.0)
            if overflow_x || overflow_y {
                ctx.debug_overflow_count += 1
                if .Highlight_Overflow in ctx.debug_flags {
                    ctx.box_draws[box_idx].debug_hits += { .Highlight_Overflow }
                }
            }
        }

        if box.first_child == BOX_NIL do continue

        pad_x_px   := box.pad_lp.x * scale
        pad_y_px   := box.pad_lp.y * scale
        gap_px     := box.gap_lp * scale
        inner_pos  := [2]f32{ box.rect.x_px + pad_x_px, box.rect.y_px + pad_y_px }
        inner_size := [2]f32{
            max(box.rect.width_px  - pad_x_px * 2, 0),
            max(box.rect.height_px - pad_y_px * 2, 0),
        }

        child_clip := box_content_clip(ctx, box) if .Clip_Children in box.flags else box.clip_px

        has_scroll_x := .Scroll_X in box.flags
        has_scroll_y := .Scroll_Y in box.flags

        // Room for the .Gutter scrollbar.
        gutter_x_px, gutter_y_px := box_gutter_px(ctx, box, inner_size.x, inner_size.y, scale)
        inner_size.x -= gutter_x_px
        inner_size.y -= gutter_y_px

        if box.axis == .Row && .Wrap_Children in box.flags {
            // Must match the heights of pass 4.
            cur_y_px      := inner_pos.y - box.scroll_offset_px.y
            line_head     := box.first_child
            max_line_w_px := f32(0)
            for line_head != BOX_NIL {
                // Find the end and height of this line.
                line_w_px  := f32(0)
                line_h_px  := f32(0)
                line_items := 0
                scan_idx   := line_head
                for scan_idx != BOX_NIL {
                    child := &ctx.boxes[scan_idx]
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
                for place_idx := line_head; place_idx != scan_idx; place_idx = ctx.boxes[place_idx].next_sibling {
                    child := &ctx.boxes[place_idx]
                    if .Floating in child.flags do continue
                    cross_slack := max(line_h_px - child.computed_size_px.y, 0)
                    cross_off: f32 = 0
                    switch box.cross_align {
                    case .Start:  cross_off = 0
                    case .Center: cross_off = cross_slack * 0.5
                    case .End:    cross_off = cross_slack
                    }
                    child.rect    = snap_rect({ cur_x_px, cur_y_px + cross_off }, child.computed_size_px)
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
                entry   := scroll_get_or_create(ctx, box.id)
                scroll_entry_measured(ctx, entry, { max_line_w_px, total_h }, inner_size)
                entry.offset_px.x = clamp(entry.offset_px.x, 0, max(max_line_w_px - inner_size.x, 0)) if has_scroll_x else 0
                entry.offset_px.y = clamp(entry.offset_px.y, 0, max(total_h - inner_size.y, 0)) if has_scroll_y else 0
            }
            continue
        }

        resolve_axis_sizes(ctx, box, .Col, inner_size.y, gap_px, scale)

        main_axis    := int(box.axis)
        cross_axis   := 1 - main_axis
        scroll_main  := box.scroll_offset_px.x if main_axis == 0 else box.scroll_offset_px.y
        scroll_cross := box.scroll_offset_px.y if main_axis == 0 else box.scroll_offset_px.x

        cursor_main_px   := inner_pos[main_axis] - scroll_main
        start_main_px    := cursor_main_px
        max_cross_px     := f32(0)
        flow_child_count := i32(0)

        for child_idx := box.first_child; child_idx != BOX_NIL; child_idx = ctx.boxes[child_idx].next_sibling {
            child := &ctx.boxes[child_idx]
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

            child.rect    = snap_rect(pos, child.computed_size_px)
            child.clip_px = child_clip
            cursor_main_px += child.computed_size_px[main_axis] + gap_px
        }

        if has_scroll_x || has_scroll_y {
            main_content := max(cursor_main_px - start_main_px - gap_px, 0) if flow_child_count > 0 else 0
            content_2d: [2]f32
            content_2d[main_axis]  = main_content
            content_2d[cross_axis] = max_cross_px

            entry := scroll_get_or_create(ctx, box.id)
            scroll_entry_measured(ctx, entry, content_2d, inner_size)
            entry.offset_px.x = clamp(entry.offset_px.x, 0, max(content_2d.x - inner_size.x, 0)) if has_scroll_x else 0
            entry.offset_px.y = clamp(entry.offset_px.y, 0, max(content_2d.y - inner_size.y, 0)) if has_scroll_y else 0
        }
    }
}

// Inside the border, so content never covers the frame around it.
@(require_results)
box_content_clip :: proc(ctx: ^State, box: ^Box) -> [4]f32 {
    borders_px: [4]f32 // Top, right, bottom, left
    if .Draw_Border in box.flags do borders_px = ctx.box_draws[mem.ptr_sub(box, &ctx.boxes[0])].style.borders_px
    return {
        max(box.clip_px.x, box.rect.x_px + borders_px.w),
        max(box.clip_px.y, box.rect.y_px + borders_px.x),
        min(box.clip_px.z, box.rect.x_px + box.rect.width_px  - borders_px.y),
        min(box.clip_px.w, box.rect.y_px + box.rect.height_px - borders_px.z),
    }
}

// Outside `rect`, so it shows on any fill. Boxes get theirs from the flag .Focus_Ring.
draw_focus_ring :: proc(ctx: ^State, rect: base.Rect, radii_lp, clip_px: [4]f32) {
    scale    := ctx.dpi_scale
    grow_px  := math.round(2.0 * scale)
    radii_px := radii_lp * scale
    push_primitive(ctx, base.Primitive_Instance{
        pos_px       = { rect.x_px - grow_px, rect.y_px - grow_px },
        size_px      = { rect.width_px + grow_px * 2, rect.height_px + grow_px * 2 },
        radii_px     = radii_px + (base.radii_all(grow_px) if radii_px != {} else {}),
        borders_px   = base.borders_all(max(math.round(1.25 * scale), 1.0)),
        clip_px      = clip_px,
        border_color = ctx.focus_ring_color,
        kind         = .Rect,
    })
}

// As one primitive, also for custom draw procs.
draw_surface :: proc(ctx: ^State, rect: base.Rect, clip_px: [4]f32, style: ^Box_Style, parts: Box_Flags) {
    draw_bg     := .Draw_Background in parts
    draw_border := .Draw_Border in parts
    draw_shadow := .Draw_Shadow in parts
    if !draw_bg && !draw_border && !draw_shadow do return
    scale := ctx.dpi_scale
    push_primitive(ctx, base.Primitive_Instance{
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
Deferred_Layer_Job :: struct {
    pass_idx:    i16,
    box_idx:     int,
    subtree_end: int,
    layer:       u8,
}

@(private = "file")
draw_box_range :: proc(
    ctx:          ^State,
    first_box:    int,
    last_box:     int,
    draw_layer:   u8,
    root_box_idx: int, // Box index already owning the current offscreen pass (-1 for root pass)
    cur_pass_idx: i16,
    jobs:         ^[base.LAYER_PASS_MAX]Deferred_Layer_Job,
    job_count:    ^int,
    cut_text:     ^int,
) {
    scale    := ctx.dpi_scale
    ring_box := BOX_NIL

    for box_idx := first_box; box_idx <= last_box; box_idx += 1 {
        box := &ctx.boxes[box_idx]
        if box.layer != draw_layer do continue
        if box.clip_px.z <= box.clip_px.x || box.clip_px.w <= box.clip_px.y do continue

        rect := box.rect
        // Cull non-shadowed boxes before fetching cold Box_Draw cache lines.
        if .Draw_Shadow not_in box.flags {
            if rect.x_px + rect.width_px  < box.clip_px.x ||
               rect.x_px                  > box.clip_px.z ||
               rect.y_px + rect.height_px < box.clip_px.y ||
               rect.y_px                  > box.clip_px.w {
                continue
            }
        }

        draw  := &ctx.box_draws[box_idx]
        style := &draw.style

        if .Draw_Shadow in box.flags {
            shadow_pad_px := (style.shadow_blur_lp * 2.0 + max(abs(style.shadow_offset_lp.x), abs(style.shadow_offset_lp.y))) * scale
            if rect.x_px + rect.width_px + shadow_pad_px < box.clip_px.x ||
               rect.x_px - shadow_pad_px > box.clip_px.z ||
               rect.y_px + rect.height_px + shadow_pad_px < box.clip_px.y ||
               rect.y_px - shadow_pad_px > box.clip_px.w {
                continue
            }
        }

        // Offscreen opacity / rounded-clip layer group: reserve a placeholder quad and defer subtree to its own pass.
        if ctx.has_layer_groups && box_idx != root_box_idx &&
           (draw.layer_opacity != 0 || draw.layer_clip_radii_lp != {}) {
            sub_end := int(draw.subtree_end) if int(draw.subtree_end) > box_idx else box_idx + 1
            if draw.layer_opacity < 0 {
                // Explicit 0% opacity: skip entire subtree cleanly.
                box_idx = sub_end - 1
                continue
            }
            if ctx.prims != nil &&
               ctx.prims.layer_pass_count < base.LAYER_PASS_MAX &&
               job_count^ < base.LAYER_PASS_MAX &&
               int(ctx.prims.count) < len(ctx.prims.items) {
                has_radii := draw.layer_clip_radii_lp != {}
                layer_bounds := rect
                if !has_radii {
                    if .Draw_Shadow in box.flags {
                        spad := (style.shadow_blur_lp * 2.0 + max(abs(style.shadow_offset_lp.x), abs(style.shadow_offset_lp.y))) * scale
                        layer_bounds = { rect.x_px - spad, rect.y_px - spad, rect.width_px + spad * 2.0, rect.height_px + spad * 2.0 }
                    }
                    layer_bounds = rect_intersect_clip(layer_bounds, box.clip_px)
                }
                x0 := math.floor(layer_bounds.x_px)
                y0 := math.floor(layer_bounds.y_px)
                x1 := math.ceil(layer_bounds.x_px + layer_bounds.width_px)
                y1 := math.ceil(layer_bounds.y_px + layer_bounds.height_px)
                if x1 > x0 && y1 > y0 {
                    snapped := base.Rect{ x0, y0, x1 - x0, y1 - y0 }
                    comp_idx := ctx.prims.count
                    push_primitive(ctx, base.Primitive_Instance{
                        pos_px  = { snapped.x_px, snapped.y_px },
                        size_px = { snapped.width_px, snapped.height_px },
                        clip_px = box.clip_px,
                        kind    = .Image,
                    })
                    pass_idx := ctx.prims.layer_pass_count
                    ctx.prims.layer_passes[pass_idx] = base.Layer_Pass{
                        rect_px       = snapped,
                        radii_px      = draw.layer_clip_radii_lp * scale,
                        clip_px       = box.clip_px,
                        opacity       = draw.layer_opacity if draw.layer_opacity > 0 else 1.0,
                        composite_idx = comp_idx,
                        parent_pass   = cur_pass_idx,
                    }
                    ctx.prims.layer_pass_count += 1
                    jobs[job_count^] = Deferred_Layer_Job{
                        pass_idx    = i16(pass_idx),
                        box_idx     = box_idx,
                        subtree_end = min(sub_end, last_box + 1),
                        layer       = draw_layer,
                    }
                    job_count^ += 1
                    box_idx = sub_end - 1
                    continue
                }
            }
        }

        if .Focus_Ring in box.flags do ring_box = i32(box_idx)
        draw_surface(ctx, rect, box.clip_px, style, box.flags)

        if draw.custom_draw != nil {
            draw.custom_draw(ctx, box, draw.custom_draw_data)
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
                if style.text_right do pos.x += max(rect.width_px - box.pad_lp.x * 2 * scale - box.text_size_px.x, 0)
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
                line_h := draw.line_height_px
                for line_idx in 0 ..< int(draw.line_count) {
                    line_y := pos.y + f32(line_idx) * line_h
                    if line_y + line_h < text_clip.y do continue
                    if line_y > text_clip.w do break
                    span := ctx.wrapped_lines[int(draw.first_line) + line_idx]
                    if span.end > span.start {
                        _ = draw_text(ctx, { pos.x, line_y }, font_px, style.text_color, draw.text[span.start:span.end], text_clip, style.font_id)
                    }
                }
            } else if (box.text_overflow == .Ellipsis || box.text_overflow == .Ellipsis_Middle) &&
                      box.text_size_px.x > max(rect.width_px - box.pad_lp.x * 2 * scale, 0) + 0.5 {
                avail_w := max(rect.width_px - box.pad_lp.x * 2 * scale, 0)
                draw_text_ellipsis(
                    ctx, pos, avail_w, font_px, style.text_color, draw.text, text_clip, style.font_id,
                    box.text_overflow == .Ellipsis_Middle,
                )
                is_hovered := ctx.input.mouse_window == ctx.window && box.layer >= ctx.pointer_layer_min
                if is_hovered && base.rect_contains(rect_intersect_clip(rect, text_clip), ctx.input.mouse_pos_px) {
                    cut_text^ = box_idx
                }
            } else {
                _ = draw_text(ctx, pos, font_px, style.text_color, draw.text, text_clip, style.font_id)
            }
        }

        // Magenta = outside its parent, amber = id used twice.
        if draw.debug_hits != {} {
            diag_color := base.rgba8(255, 32, 160, 235) if (.Highlight_Overflow in draw.debug_hits) else base.rgba8(255, 196, 0, 235)
            push_primitive(ctx, base.Primitive_Instance{
                pos_px       = { rect.x_px, rect.y_px },
                size_px      = { max(rect.width_px, 2.0), max(rect.height_px, 2.0) },
                borders_px   = base.borders_all(max(2.0 * scale, 1.0)),
                clip_px      = { 0, 0, ctx.viewport_size_px.x, ctx.viewport_size_px.y },
                border_color = diag_color,
                kind         = .Rect,
            })
        }
    }

    // Drawn last, so it shows next to any neighbour.
    if ring_box != BOX_NIL {
        box := &ctx.boxes[ring_box]
        draw_focus_ring(ctx, box.rect, ctx.box_draws[ring_box].style.radii_lp, box.clip_px)
    }
}

@(private = "file")
draw_boxes :: proc(ctx: ^State) {
    scale    := ctx.dpi_scale
    cut_text := int(BOX_NIL) // Box with cut-off text under the mouse
    jobs: [base.LAYER_PASS_MAX]Deferred_Layer_Job
    job_count := 0

    for draw_layer in u8(0) ..= ctx.max_layer_used {
        first_box := ctx.layer_first_box[draw_layer]
        last_box  := ctx.layer_last_box[draw_layer]
        if last_box < first_box do continue
        draw_box_range(ctx, first_box, last_box, draw_layer, -1, -1, &jobs, &job_count, &cut_text)
    }

    if ctx.prims != nil && job_count > 0 {
        ctx.prims.root_count = ctx.prims.count
        // Drain deferred offscreen passes in BFS order (parents before nested children) so each pass is contiguous.
        for job_idx := 0; job_idx < job_count; job_idx += 1 {
            job  := jobs[job_idx]
            pass := &ctx.prims.layer_passes[job.pass_idx]
            pass.first_prim = ctx.prims.count
            draw_box_range(ctx, job.box_idx, job.subtree_end - 1, job.layer, job.box_idx, job.pass_idx, &jobs, &job_count, &cut_text)
            pass.prim_count = ctx.prims.count - pass.first_prim
        }
    }

    tip    := &ctx.tooltip
    box    := &ctx.boxes[cut_text]
    cut_id := box.id if cut_text != int(BOX_NIL) else base.ID_NIL
    if cut_id != tip.cut_id do ctx.needs_redraw = true
    tip.cut_id = cut_id
    if cut_id != base.ID_NIL {
        draw           := &ctx.box_draws[cut_text]
        pad_x_px       := box.pad_lp.x * scale
        tip.cut_rect    = { box.rect.x_px + pad_x_px, box.rect.y_px, box.rect.width_px - pad_x_px, box.rect.height_px }
        tip.cut_font_id = draw.style.font_id
        tip.cut_font_lp = draw.style.font_size_lp
        tip.cut_text    = base.text_buf_make(TOOLTIP_TEXT_MAX, draw.text)
    }
}
