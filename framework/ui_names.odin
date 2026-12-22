package framework

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// =================================================================================================
// Box Names & Tree Dump (for tools: off, and one pointer test per ID, until ui_names_enable)
// =================================================================================================

UI_NAME_CAPACITY      :: 4096 // Power of 2 for bitmask probing
UI_NAME_TEXT_CAPACITY :: 64 * 1024
#assert((UI_NAME_CAPACITY & (UI_NAME_CAPACITY - 1)) == 0)

UI_Name :: struct {
    id:         UI_Id,
    frame:      u32, // Empty slot unless this is the current frame, so nothing has to be cleared
    text_start: u32,
    text_len:   u32,
    index:      int, // INDEX_NONE, or the index given to ui_id_from_int
    loc:        runtime.Source_Code_Location,
}

UI_Names :: struct {
    frame:         u32,
    count:         int,
    text_count:    int,
    dropped_count: int, // IDs past the capacity: they show up without a name
    entries:       [UI_NAME_CAPACITY]UI_Name,
    text:          [UI_NAME_TEXT_CAPACITY]u8,
}

// Call between frames. Allocates once, the first time.
ui_names_enable :: proc(ui: ^UI_State, on: bool) {
    assert(ui != nil && ui.parent_depth <= 1, "switch names on or off between frames")
    if on && ui.names == nil {
        ui.names       = new(UI_Names, ui.allocator)
        ui.names.frame = 1 // 0 marks a slot that was never used
    } else if !on && ui.names != nil {
        free(ui.names, ui.allocator)
        ui.names = nil
    }
}

@(private)
ui_names_begin_frame :: proc(names: ^UI_Names) {
    names.frame        += 1
    names.count         = 0
    names.text_count    = 0
    names.dropped_count = 0
}

// The slot of `id`, or the empty slot where it belongs.
@(private = "file")
ui_name_slot :: proc(names: ^UI_Names, id: UI_Id) -> ^UI_Name {
    slot := u64(id) & (UI_NAME_CAPACITY - 1)
    for _ in 0 ..< UI_NAME_CAPACITY {
        entry := &names.entries[slot]
        if entry.frame != names.frame || entry.id == id do return entry
        slot = (slot + 1) & (UI_NAME_CAPACITY - 1)
    }
    unreachable() // ui_name_record keeps one slot empty
}

@(private)
ui_name_record :: proc(names: ^UI_Names, id: UI_Id, text: string, index: int, loc: runtime.Source_Code_Location) {
    entry := ui_name_slot(names, id)
    if entry.frame == names.frame do return // Made twice (widget and its container): the first one is the caller's
    if names.count >= UI_NAME_CAPACITY - 1 {
        names.dropped_count += 1
        return
    }
    // Copied right away: callers pass labels that live in a stack buffer or the frame arena.
    text_len := min(len(text), UI_NAME_TEXT_CAPACITY - names.text_count)
    copy(names.text[names.text_count:], text[:text_len])
    entry^ = UI_Name{
        id         = id,
        frame      = names.frame,
        text_start = u32(names.text_count),
        text_len   = u32(text_len),
        index      = index,
        loc        = loc,
    }
    names.text_count += text_len
    names.count      += 1
}

@(require_results)
ui_name_of :: proc(ui: ^UI_State, id: UI_Id) -> (text: string, index: int, loc: runtime.Source_Code_Location, ok: bool) {
    if ui.names == nil || id == UI_ID_NIL do return "", INDEX_NONE, {}, false
    entry := ui_name_slot(ui.names, id)
    if entry.frame != ui.names.frame do return "", INDEX_NONE, {}, false
    return string(ui.names.text[entry.text_start:][:entry.text_len]), entry.index, entry.loc, true
}

// Next box in tree order, without recursion: down, then across, then up until there is an across.
@(require_results)
ui_tree_next :: proc(ui: ^UI_State, box_idx: i32, depth: int) -> (next: i32, next_depth: int) {
    if child := ui.boxes[box_idx].first_child; child != UI_BOX_NIL do return child, depth + 1
    next, next_depth = box_idx, depth
    for _ in 0 ..< UI_PARENT_STACK_CAPACITY {
        if next == UI_BOX_ROOT do break
        if sibling := ui.boxes[next].next_sibling; sibling != UI_BOX_NIL do return sibling, next_depth
        next        = ui.boxes[next].parent
        next_depth -= 1
    }
    return UI_BOX_NIL, 0
}

// Valid between ui_end_frame and the next ui_begin_frame: the solved boxes are still in place.
ui_write_tree :: proc(ui: ^UI_State, out: ^strings.Builder) {
    assert(ui.parent_depth <= 1, "the frame has to be finished")
    box_idx, depth := UI_BOX_ROOT, 0
    for _ in 0 ..< len(ui.boxes) {
        box  := &ui.boxes[box_idx]
        draw := &ui.box_draws[box_idx]

        kind := "row" if box.axis == .Row else "col"
        switch {
        case box_idx == UI_BOX_ROOT:                              kind = "root"
        case .Scroll_X in box.flags || .Scroll_Y in box.flags:    kind = "scroll"
        case .Clickable in box.flags || .Draggable in box.flags:  kind = "click"
        case .Draw_Text in box.flags:                             kind = "text"
        case draw.custom_draw != nil:                             kind = "custom"
        case box.child_count == 0:                                kind = "box"
        }
        for _ in 0 ..< depth do strings.write_string(out, "  ")
        strings.write_string(out, kind)

        name, index, loc, named := ui_name_of(ui, box.id)
        if len(name) > 0       do fmt.sbprintf(out, " %q", name)
        if index != INDEX_NONE do fmt.sbprintf(out, "[%d]" if abs(index) < 1 << 31 else "[%#x]", index)
        if draw.style.font_id == .Icons && len(draw.text) > 0 {
            glyph, _ := utf8.decode_rune(draw.text)
            fmt.sbprintf(out, " icon=%v", UI_Icon(glyph))
        } else if len(draw.text) > 0 && draw.text != name {
            fmt.sbprintf(out, " text=%q", draw.text)
        }
        fmt.sbprintf(out, " %.0fx%.0f @%.0f,%.0f", box.rect.width_px, box.rect.height_px, box.rect.x_px, box.rect.y_px)
        if box.layer > 0                  do fmt.sbprintf(out, " layer=%d", box.layer)
        if box.id != UI_ID_NIL {
            if box.id == ui.focus_id      do strings.write_string(out, " FOCUS")
            if box.id == ui.hot_id        do strings.write_string(out, " HOT")
            if box.id == ui.active_id     do strings.write_string(out, " ACTIVE")
        }
        if named {
            file := loc.file_path[strings.last_index_any(loc.file_path, "/\\") + 1:]
            fmt.sbprintf(out, "  %s:%d", file, loc.line)
        }
        strings.write_byte(out, '\n')

        box_idx, depth = ui_tree_next(ui, box_idx, depth)
        if box_idx == UI_BOX_NIL do break
    }
    if ui.names != nil && ui.names.dropped_count > 0 {
        fmt.sbprintfln(out, "(%d IDs without a name: UI_NAME_CAPACITY reached)", ui.names.dropped_count)
    }
}
