package ui

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"
import "../base"
import "../font"

// =================================================================================================
// Box Names & Tree Dump (for tools, off until names_enable)
// =================================================================================================

NAME_CAPACITY      :: 4096 // Power of 2
NAME_TEXT_CAPACITY :: 64 * 1024
#assert((NAME_CAPACITY & (NAME_CAPACITY - 1)) == 0)

Name :: struct {
    id:         base.Id,
    frame:      u32, // Of another frame = empty, so nothing has to be cleared
    text_start: u32,
    text_len:   u32,
    index:      int, // INDEX_NONE, or from id_from_int
    loc:        runtime.Source_Code_Location,
}

Names :: struct {
    frame:         u32,
    count:         int,
    text_count:    int,
    dropped_count: int, // Past the capacity
    entries:       [NAME_CAPACITY]Name,
    text:          [NAME_TEXT_CAPACITY]u8,
}

// Between frames. Allocates the first time.
names_enable :: proc(ctx: ^State, on: bool) {
    assert(ctx != nil && ctx.parent_depth <= 1, "switch names on or off between frames")
    if on && ctx.names == nil {
        ctx.names       = new(Names, ctx.allocator)
        ctx.names.frame = 1 // 0 = never used
    } else if !on && ctx.names != nil {
        free(ctx.names, ctx.allocator)
        ctx.names = nil
    }
}

@(private)
names_begin_frame :: proc(names: ^Names) {
    names.frame        += 1
    names.count         = 0
    names.text_count    = 0
    names.dropped_count = 0
}

// The slot of `id`, or the empty one where it belongs.
@(private = "file")
name_slot :: proc(names: ^Names, id: base.Id) -> ^Name {
    slot := u64(id) & (NAME_CAPACITY - 1)
    for _ in 0 ..< NAME_CAPACITY {
        entry := &names.entries[slot]
        if entry.frame != names.frame || entry.id == id do return entry
        slot = (slot + 1) & (NAME_CAPACITY - 1)
    }
    unreachable() // One slot always stays empty
}

@(private)
name_record :: proc(names: ^Names, id: base.Id, text: string, index: int, loc: runtime.Source_Code_Location) {
    entry := name_slot(names, id)
    if entry.frame == names.frame do return // Made twice (widget and container): the first is the caller's
    if names.count >= NAME_CAPACITY - 1 {
        names.dropped_count += 1
        return
    }
    // Copied: labels often live in a stack buffer.
    text_len := min(len(text), NAME_TEXT_CAPACITY - names.text_count)
    copy(names.text[names.text_count:], text[:text_len])
    entry^ = Name{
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
name_of :: proc(ctx: ^State, id: base.Id) -> (text: string, index: int, loc: runtime.Source_Code_Location, ok: bool) {
    if ctx.names == nil || id == base.ID_NIL do return "", INDEX_NONE, {}, false
    entry := name_slot(ctx.names, id)
    if entry.frame != ctx.names.frame do return "", INDEX_NONE, {}, false
    return string(ctx.names.text[entry.text_start:][:entry.text_len]), entry.index, entry.loc, true
}

// Next in tree order without recursion: down, then across, then up.
@(require_results)
tree_next :: proc(ctx: ^State, box_idx: i32, depth: int, into_children := true) -> (next: i32, next_depth: int) {
    if child := ctx.boxes[box_idx].first_child; into_children && child != BOX_NIL do return child, depth + 1
    next, next_depth = box_idx, depth
    for _ in 0 ..< PARENT_STACK_CAPACITY {
        if next == BOX_ROOT do break
        if sibling := ctx.boxes[next].next_sibling; sibling != BOX_NIL do return sibling, next_depth
        next        = ctx.boxes[next].parent
        next_depth -= 1
    }
    return BOX_NIL, 0
}

// The same words in the dump and in DevTools.
write_box_label :: proc(ctx: ^State, out: ^strings.Builder, box_idx: i32) {
    box  := &ctx.boxes[box_idx]
    draw := &ctx.box_draws[box_idx]

    kind := "row" if box.axis == .Row else "col"
    switch {
    case box_idx == BOX_ROOT:                                 kind = "root"
    case .Scroll_X in box.flags || .Scroll_Y in box.flags:    kind = "scroll"
    case .Clickable in box.flags || .Draggable in box.flags:  kind = "click"
    case .Draw_Text in box.flags:                             kind = "text"
    case draw.custom_draw != nil:                             kind = "custom"
    case box.child_count == 0:                                kind = "box"
    }
    strings.write_string(out, kind)

    name, index, _, _ := name_of(ctx, box.id)
    if len(name) > 0       do fmt.sbprintf(out, " %q", name)
    if index != INDEX_NONE do fmt.sbprintf(out, "[%d]" if abs(i64(index)) < 1 << 31 else "[%#x]", index)
    if draw.style.font_id == font.ICONS && len(draw.text) > 0 {
        glyph, _ := utf8.decode_rune(draw.text)
        fmt.sbprintf(out, " icon=%v", font.Icon(glyph))
    } else if len(draw.text) > 0 && draw.text != name {
        fmt.sbprintf(out, " text=%q", draw.text)
    }
}

// Between end_frame and the next begin_frame.
write_tree :: proc(ctx: ^State, out: ^strings.Builder) {
    assert(ctx.parent_depth <= 1, "the frame has to be finished")
    box_idx, depth := BOX_ROOT, 0
    for _ in 0 ..< len(ctx.boxes) {
        box := &ctx.boxes[box_idx]
        for _ in 0 ..< depth do strings.write_string(out, "  ")
        write_box_label(ctx, out, box_idx)
        fmt.sbprintf(out, " %.0fx%.0f @%.0f,%.0f", box.rect.width_px, box.rect.height_px, box.rect.x_px, box.rect.y_px)
        if box.layer > 0                  do fmt.sbprintf(out, " layer=%d", box.layer)
        if box.id != base.ID_NIL {
            if box.id == ctx.focus_id      do strings.write_string(out, " FOCUS")
            if box.id == ctx.hot_id        do strings.write_string(out, " HOT")
            if box.id == ctx.active_id     do strings.write_string(out, " ACTIVE")
        }
        if _, _, loc, named := name_of(ctx, box.id); named {
            file := loc.file_path[strings.last_index_any(loc.file_path, "/\\") + 1:]
            fmt.sbprintf(out, "  %s:%d", file, loc.line)
        }
        strings.write_byte(out, '\n')

        box_idx, depth = tree_next(ctx, box_idx, depth)
        if box_idx == BOX_NIL do break
    }
    if ctx.names != nil && ctx.names.dropped_count > 0 {
        fmt.sbprintfln(out, "(%d IDs without a name: ui.NAME_CAPACITY reached)", ctx.names.dropped_count)
    }
}
