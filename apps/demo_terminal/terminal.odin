package main

import "base:runtime"
import "core:c"
import "core:math"
import "core:sync"
import "core:time"
import "core:unicode/utf8"

import "../../framework/base"
import "../../framework/platform"
import "../../framework/ui"
import "../../framework/kit"
import "../../framework/app"
import vt "ghostty"

// =================================================================================================
// Terminal: libghostty-vt keeps the screen, this file feeds it, draws it and sends it keys
// =================================================================================================

TERMINAL_COLS_MAX             :: 512
TERMINAL_ROWS_MAX             :: 256
TERMINAL_COLS_START           :: 80 // Until the first layout
TERMINAL_ROWS_START           :: 24
TERMINAL_FONT_LP              :: f32(14)
TERMINAL_PAD_LP               :: f32(8)
TERMINAL_SCROLLBAR_LP         :: f32(4)
TERMINAL_SCROLL_ROWS          :: f32(3) // Per wheel notch
TERMINAL_SCROLLBACK_BYTES_MAX :: 16 * 1024 * 1024
TERMINAL_CHUNKS_PER_FRAME_MAX :: 4096
TERMINAL_PARSE_MS_MAX         :: 8.0   // Of one frame: a flood of output must not stop the window
TERMINAL_HOLD_MS_MAX          :: 150.0 // For programs that ask for a hold and never end it
TERMINAL_PASTE_BYTES_MAX      :: 512 * 1024
TERMINAL_CELL_BYTES_MAX       :: 64    // One character with all its accents
TERMINAL_ROW_BYTES_MAX        :: TERMINAL_COLS_MAX * 4

#assert(TERMINAL_PASTE_BYTES_MAX < SHELL_INPUT_PIPE_BYTES)

TERMINAL_FLAGS :: ui.Box_Flags{ .Draggable, .Focusable, .Editable, .Takes_Wheel, .Clip_Children }

// NOTE(garbu): must not move while open: the library and the shell threads keep its address.
Terminal :: struct {
    host:          ^app.App,
    shell:         Shell,
    screen:        vt.Terminal,
    render:        vt.Render_State,
    rows:          vt.Row_Iterator,
    cells:         vt.Row_Cells,
    key_encoder:   vt.Key_Encoder,
    key_event:     vt.Key_Event,
    size:          [2]u16,  // Columns, rows
    cell_px:       [2]f32,
    wheel_rows:    f32,     // Less than a row, from smooth wheels
    title_changed: bool,
    held:          bool,    // The program is in the middle of redrawing its screen
    held_since:    time.Tick,
    message:       string,  // From us to the user, until the next key
}

@(require_results)
terminal_open :: proc(terminal: ^Terminal, host: ^app.App, command: string) -> (ok: bool) {
    terminal.host = host
    terminal.size = { TERMINAL_COLS_START, TERMINAL_ROWS_START }
    defer if !ok do terminal_close(terminal)

    if vt.terminal_new(nil, &terminal.screen, terminal.size.x, terminal.size.y) != .Success do return false
    if vt.render_state_new(nil, &terminal.render)                           != .Success do return false
    if vt.render_state_row_iterator_new(nil, &terminal.rows)                != .Success do return false
    if vt.render_state_row_cells_new(nil, &terminal.cells)                  != .Success do return false
    if vt.key_encoder_new(nil, &terminal.key_encoder)                       != .Success do return false
    if vt.key_event_new(nil, &terminal.key_event)                           != .Success do return false

    theme            := &host.theme
    foreground       := vt_from_color(theme.ink)
    background       := vt_from_color(theme.ground)
    cursor           := vt_from_color(theme.lime)
    scrollback_bytes := c.size_t(TERMINAL_SCROLLBACK_BYTES_MAX)
    pull_scrollback  := false // The pseudo console does not do this on a resize, and both must agree on every row
    options := [?]struct { option: vt.Terminal_Option, value: rawptr }{
        { .User_Data,              terminal },
        { .Write_Pty,              rawptr(terminal_on_reply) },
        { .Title_Changed,          rawptr(terminal_on_title_changed) },
        { .Render_Hold,            rawptr(terminal_on_render_hold) },
        { .Color_Foreground,       &foreground },
        { .Color_Background,       &background },
        { .Color_Cursor,           &cursor },
        { .Scrollback_Max_Bytes,   &scrollback_bytes },
        { .Resize_Pull_Scrollback, &pull_scrollback },
    }
    for option in options {
        if vt.terminal_set(terminal.screen, option.option, option.value) != .Success do return false
    }
    return shell_open(&terminal.shell, host, command, terminal.size.x, terminal.size.y)
}

terminal_close :: proc(terminal: ^Terminal) {
    shell_close(&terminal.shell)
    vt.key_event_free(terminal.key_event)
    vt.key_encoder_free(terminal.key_encoder)
    vt.render_state_row_cells_free(terminal.cells)
    vt.render_state_row_iterator_free(terminal.rows)
    vt.render_state_free(terminal.render)
    vt.terminal_free(terminal.screen)
    terminal^ = {}
}

@(require_results)
terminal_has_exited :: proc(terminal: ^Terminal) -> bool {
    return sync.atomic_load(&terminal.shell.exited)
}

// Once per frame, before drawing.
terminal_read_output :: proc(terminal: ^Terminal) {
    sync.atomic_store(&terminal.shell.wake_pending, false) // Before reading: a chunk after this wakes us again
    start := time.tick_now()
    for _ in 0 ..< TERMINAL_CHUNKS_PER_FRAME_MAX {
        chunk, ok := base.spsc_pop(&terminal.shell.chunks)
        if !ok do break
        vt.terminal_vt_write(terminal.screen, raw_data(&chunk.data), c.size_t(chunk.len))
        if time.duration_milliseconds(time.tick_since(start)) > TERMINAL_PARSE_MS_MAX {
            app.request_redraw(terminal.host)
            break
        }
    }

    if terminal.title_changed {
        terminal.title_changed = false
        title: vt.String
        if vt.terminal_get(terminal.screen, .Title, &title) == .Success {
            platform.window_set_title(&terminal.host.os, terminal.host.window, string(title.ptr[:title.len]))
        }
    }
}

// =================================================================================================
// Callbacks, all from inside terminal_vt_write
// =================================================================================================

// Programs ask the terminal questions, such as where the cursor is.
@(private = "file")
terminal_on_reply :: proc "c" (_: vt.Terminal, user_data: rawptr, data: [^]u8, len: c.size_t) {
    context = runtime.default_context()
    shell_write(&(cast(^Terminal)user_data).shell, data[:len])
}

@(private = "file")
terminal_on_title_changed :: proc "c" (_: vt.Terminal, user_data: rawptr) {
    (cast(^Terminal)user_data).title_changed = true
}

@(private = "file")
terminal_on_render_hold :: proc "c" (_: vt.Terminal, user_data: rawptr, held: bool) {
    terminal := cast(^Terminal)user_data
    terminal.held = held
    if held do terminal.held_since = time.tick_now()
}

// =================================================================================================
// Input
// =================================================================================================

terminal_view :: proc(k: kit.Kit, terminal: ^Terminal, id_text: string) {
    ctx := k.ui
    id  := ui.id_from_string(ctx, id_text)
    sig := ui.interact(ctx, id, TERMINAL_FLAGS)
    if ctx.focus_id == base.ID_NIL do ctx.focus_id = id
    if sig.focused {
        ui.capture_tab_next_frame(ctx)
        terminal_send_keys(ctx, terminal)
    }
    if sig.wheel.y != 0 do terminal_scroll(terminal, sig.wheel.y)

    if ui.col(ctx, {
        id_override      = id,
        flags            = TERMINAL_FLAGS,
        width            = ui.size_grow(),
        height           = ui.size_grow(),
        style            = { fill_color = k.theme.ground },
        custom_draw      = terminal_draw,
        custom_draw_data = terminal,
    }) {}
}

// NOTE(garbu): text comes as Text_Char, which knows the keyboard layout. Only keys that type nothing are encoded.
@(private = "file")
terminal_send_keys :: proc(ctx: ^ui.State, terminal: ^Terminal) {
    mask := u32(base.EVENT_CAPACITY - 1)
    for event_idx := ctx.events.head; event_idx != ctx.events.tail; event_idx += 1 {
        event := &ctx.events.items[event_idx & mask]
        if event.consumed || event.window != ctx.window do continue

        #partial switch event.kind {
        case .Text_Char:
            event.consumed = true
            bytes, byte_count := utf8.encode_rune(event.codepoint)
            if .Alt in event.modifiers && .Ctrl not_in event.modifiers do continue
            terminal_type(terminal, bytes[:byte_count])

        case .Key:
            if !event.is_down do continue
            if event.key == .V && event.modifiers == { .Ctrl, .Shift } {
                event.consumed = true
                terminal_paste(ctx, terminal)
                continue
            }
            key, letter := vt_key(event.key)
            // AltGr is Ctrl + Alt: it types characters such as @ and #.
            is_text := letter != 0 && (event.modifiers & { .Ctrl, .Alt } == {} || event.modifiers >= { .Ctrl, .Alt })
            if key == .Unidentified || is_text do continue
            // Alt+F4 and Alt+Space belong to Windows.
            if .Alt in event.modifiers && (event.key == .F4 || event.key == .Space) do continue
            event.consumed = true
            terminal_send_key(terminal, key, letter, event.modifiers, event.is_repeat)
        }
    }
}

@(private = "file")
terminal_send_key :: proc(terminal: ^Terminal, key: vt.Key, letter: rune, modifiers: base.Key_Modifier_Set, is_repeat := false) {
    mods: vt.Key_Modifier_Set
    if .Shift in modifiers do mods += { .Shift }
    if .Ctrl  in modifiers do mods += { .Ctrl }
    if .Alt   in modifiers do mods += { .Alt }
    if .Super in modifiers do mods += { .Super }

    letter_bytes, letter_len := utf8.encode_rune(letter)
    text := vt.String{ raw_data(&letter_bytes), c.size_t(letter_len) if letter != 0 else 0 }

    event := terminal.key_event
    vt.key_event_set_action(event, .Repeat if is_repeat else .Press)
    vt.key_event_set_key(event, key)
    vt.key_event_set_mods(event, mods)
    vt.key_event_set_utf8(event, text)
    vt.key_event_set_unshifted_codepoint(event, letter)
    vt.key_encoder_set_from_terminal(terminal.key_encoder, terminal.screen) // A program can change what the arrow keys send

    buf:     [128]u8
    written: c.size_t
    if vt.key_encoder_encode(terminal.key_encoder, event, raw_data(&buf), len(buf), &written) == .Success {
        terminal_type(terminal, buf[:written])
    }
}

// What the user sends brings the view back to the last line.
@(private = "file")
terminal_type :: proc(terminal: ^Terminal, data: []u8) {
    if len(data) == 0 do return
    terminal.message = ""
    _ = vt.terminal_scroll_viewport(terminal.screen, { tag = .Bottom })
    shell_write(&terminal.shell, data)
}

@(private = "file")
terminal_paste :: proc(ctx: ^ui.State, terminal: ^Terminal) {
    PASTE_MARKS_BYTES :: 64 // Room for what goes around the text
    text, ok := ui.clipboard_get(ctx)
    if !ok || len(text) == 0 do return
    if len(text) > TERMINAL_PASTE_BYTES_MAX {
        terminal.message = "Not pasted: the text is longer than 512 KB" // Half a paste would be worse
        return
    }
    mode := vt.Mode_Config{ mode = .Bracketed_Paste }
    _ = vt.terminal_get(terminal.screen, .Mode, &mode)
    buf     := make([]u8, len(text) + PASTE_MARKS_BYTES, context.temp_allocator)
    written := c.size_t(0)
    // The clipboard text is a copy of ours, so the library may change it.
    if vt.paste_encode(raw_data(text), c.size_t(len(text)), mode.value, raw_data(buf), c.size_t(len(buf)), &written) == .Success {
        terminal_type(terminal, buf[:written])
    }
}

@(private = "file")
terminal_scroll :: proc(terminal: ^Terminal, notches: f32) {
    terminal.wheel_rows += notches * TERMINAL_SCROLL_ROWS
    rows := int(terminal.wheel_rows) // Up is positive
    terminal.wheel_rows -= f32(rows)
    if rows == 0 do return

    screen: vt.Screen
    _ = vt.terminal_get(terminal.screen, .Active_Screen, &screen)
    if screen == .Primary {
        _ = vt.terminal_scroll_viewport(terminal.screen, { tag = .Delta, value = { delta = -rows } })
        return
    }
    // Full-screen programs (less, vim) have no history here, but they know the arrow keys.
    for _ in 0 ..< min(abs(rows), TERMINAL_ROWS_MAX) {
        terminal_send_key(terminal, .Up if rows > 0 else .Down, 0, {})
    }
}

// `letter` is what the key types without Shift, 0 for keys that type nothing.
@(private = "file")
vt_key :: proc(key: base.Key_Code) -> (result: vt.Key, letter: rune) {
    #partial switch key {
    case .Escape:             return .Escape, 0
    case .Tab:                return .Tab, 0
    case .Enter:              return .Enter, 0
    case .Backspace:          return .Backspace, 0
    case .Delete:             return .Delete, 0
    case .Left:               return .Left, 0
    case .Right:              return .Right, 0
    case .Up:                 return .Up, 0
    case .Down:               return .Down, 0
    case .Home:               return .Home, 0
    case .End:                return .End, 0
    case .Page_Up:            return .Page_Up, 0
    case .Page_Down:          return .Page_Down, 0
    case .Space:              return .Space, ' '
    case .F1 ..= .F12:        return vt.Key(int(vt.Key.F1) + int(key) - int(base.Key_Code.F1)), 0
    case .A ..= .Z:
        nth := int(key) - int(base.Key_Code.A)
        return vt.Key(int(vt.Key.A) + nth), rune('a' + nth)
    case .Digit_0 ..= .Digit_9:
        nth := int(key) - int(base.Key_Code.Digit_0)
        return vt.Key(int(vt.Key.Digit_0) + nth), rune('0' + nth)
    }
    return .Unidentified, 0
}

// =================================================================================================
// Drawing
// =================================================================================================

// Cells next to each other with the same look, drawn as one text.
Terminal_Run :: struct {
    col:            int,
    cell_count:     int,
    text_start:     int,
    text_end:       int, // Without the spaces at the end
    color:          base.Color,
    underlined:     bool,
    struck_through: bool,
    is_ascii:       bool,
}

// From the layout, so this frame's rect: the program learns its new size without a frame of delay.
@(private = "file")
terminal_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
    terminal := cast(^Terminal)user_data
    font_px  := TERMINAL_FONT_LP * ctx.dpi_scale
    pad_px   := math.round(TERMINAL_PAD_LP * ctx.dpi_scale)
    // The width stays a fraction, as in the text itself. Rounded, a long line would drift away from its cells.
    m_px     := ui.measure_text(ctx, font_px, "M", terminal.host.fonts[.Mono])
    cell_px  := [2]f32{ m_px.x, math.ceil(m_px.y) }
    min_px   := [2]f32{ box.rect.x_px + pad_px, box.rect.y_px + pad_px }

    size := [2]u16{
        u16(clamp((box.rect.width_px  - pad_px * 2) / cell_px.x, 2, TERMINAL_COLS_MAX)),
        u16(clamp((box.rect.height_px - pad_px * 2) / cell_px.y, 1, TERMINAL_ROWS_MAX)),
    }
    if size != terminal.size || cell_px != terminal.cell_px {
        if vt.terminal_resize(terminal.screen, size.x, size.y, u32(math.round(cell_px.x)), u32(cell_px.y)) == .Success {
            if size != terminal.size do shell_resize(&terminal.shell, size.x, size.y)
            terminal.size    = size
            terminal.cell_px = cell_px
        }
    }

    hold := terminal.held && time.duration_milliseconds(time.tick_since(terminal.held_since)) < TERMINAL_HOLD_MS_MAX
    if hold do ui.request_redraw(ctx) // Shows the last complete screen until then
    else    do _ = vt.render_state_update(terminal.render, terminal.screen)

    colors := vt.Colors{ size = size_of(vt.Colors) }
    cursor := vt.Cursor{ size = size_of(vt.Cursor) }
    if vt.render_state_get(terminal.render, .Colors, &colors)              != .Success do return
    if vt.render_state_get(terminal.render, .Cursor, &cursor)              != .Success do return
    if vt.render_state_get(terminal.render, .Row_Iterator, &terminal.rows) != .Success do return

    clip_px        := ui.canvas_clip_px(box)
    cursor_visible := cursor.visible && cursor.viewport_has_value
    for row in 0 ..< int(terminal.size.y) {
        if !vt.render_state_row_iterator_next(terminal.rows) do break
        if vt.render_state_row_get(terminal.rows, .Cells, &terminal.cells) != .Success do break
        cursor_col := int(cursor.viewport_x) if cursor_visible && cursor.visual_style == .Block && row == int(cursor.viewport_y) else -1
        terminal_draw_row(ctx, terminal, &colors, { min_px.x, min_px.y + f32(row) * cell_px.y }, font_px, clip_px, cursor_col)
    }

    line_px := max(math.round(ctx.dpi_scale), 1)
    if cursor_visible {
        at_px := min_px + [2]f32{ f32(cursor.viewport_x), f32(cursor.viewport_y) } * cell_px
        color := color_from_vt(colors.cursor if colors.cursor_has_value else colors.foreground)
        #partial switch cursor.visual_style {
        case .Bar:
            terminal_draw_rect(ctx, at_px, { line_px * 2, cell_px.y }, color, clip_px)
        case .Underline:
            terminal_draw_rect(ctx, at_px + { 0, cell_px.y - line_px * 2 }, { cell_px.x, line_px * 2 }, color, clip_px)
        case .Block_Hollow:
            ui.push_primitive(ctx, {
                pos_px = at_px, size_px = cell_px, borders_px = base.borders_all(line_px), border_color = color, clip_px = clip_px, kind = .Rect,
            })
        }
        ctx.text_input_active    = true // Where the input method opens
        ctx.text_input_pos_px    = at_px
        ctx.text_input_height_px = cell_px.y
    }

    bar: vt.Scrollbar
    if vt.terminal_get(terminal.screen, .Scrollbar, &bar) == .Success && bar.offset + bar.len < bar.total {
        // Only while looking at the past
        track_px := box.rect.height_px
        thumb_px := max(track_px * f32(f64(bar.len) / f64(bar.total)), pad_px * 2)
        at       := f32(f64(bar.offset) / f64(bar.total - bar.len))
        width_px := math.round(TERMINAL_SCROLLBAR_LP * ctx.dpi_scale)
        terminal_draw_rect(
            ctx, { box.rect.x_px + box.rect.width_px - width_px, box.rect.y_px + (track_px - thumb_px) * at }, { width_px, thumb_px },
            terminal.host.theme.bar, clip_px,
        )
    }

    if terminal.message != "" {
        at_px := [2]f32{ box.rect.x_px, box.rect.y_px + box.rect.height_px - cell_px.y - pad_px }
        terminal_draw_rect(ctx, at_px, { box.rect.width_px, cell_px.y + pad_px }, terminal.host.theme.over, clip_px)
        _ = ui.draw_text(ctx, at_px + pad_px * 0.5, font_px, terminal.host.theme.ground, terminal.message, clip_px, terminal.host.fonts[.Mono])
    }
}

// Backgrounds go out first, so that no cell cuts off a letter that is wider than its own.
@(private = "file")
terminal_draw_row :: proc(
    ctx:        ^ui.State,
    terminal:   ^Terminal,
    colors:     ^vt.Colors,
    pos_px:     [2]f32,
    font_px:    f32,
    clip_px:    [4]f32,
    cursor_col: int, // Of a block cursor, or -1
) {
    text:       [TERMINAL_ROW_BYTES_MAX]u8 = ---
    runs:       [TERMINAL_COLS_MAX]Terminal_Run = ---
    text_len:   int
    run_count:  int
    background: base.Color // Of the cells from back_col on, 0 = the default
    back_col:   int
    cell_px    := terminal.cell_px
    default_fg := color_from_vt(colors.foreground)
    default_bg := color_from_vt(colors.background)

    cols := int(terminal.size.x)
    col  := 0
    for ; col < cols; col += 1 {
        if !vt.render_state_row_cells_next(terminal.cells) do break

        fg, bg     := default_fg, default_bg
        flags      := vt.Style_Flags{}
        has_styling: bool
        fore, back:  vt.Color
        _ = vt.render_state_row_cells_get(terminal.cells, .Has_Styling, &has_styling)
        if has_styling {
            style: vt.Style
            _ = vt.render_state_row_cells_get(terminal.cells, .Style, &style)
            flags = style.flags
            if flags.bold && style.fg_color.tag == .Palette && style.fg_color.value.palette < 8 {
                fg = color_from_vt(colors.palette[style.fg_color.value.palette + 8]) // Bold is also bright: we have one weight
            } else if vt.render_state_row_cells_get(terminal.cells, .Color_Fore, &fore) == .Success {
                fg = color_from_vt(fore)
            }
        }
        // Not only from the style: a cleared line keeps its color without one.
        if vt.render_state_row_cells_get(terminal.cells, .Color_Back, &back) == .Success do bg = color_from_vt(back)
        if flags.inverse   do fg, bg = bg, fg
        if flags.faint     do fg = base.color_mix(bg, fg, 0.6)
        if flags.invisible do fg = bg
        if col == cursor_col {
            fg = bg
            bg = color_from_vt(colors.cursor) if colors.cursor_has_value else default_fg
        }

        if bg != background {
            terminal_draw_cells_back(ctx, terminal, pos_px, back_col, col, background, default_bg, clip_px)
            background = bg
            back_col   = col
        }

        cell_text := vt.Buffer{ ptr = raw_data(&text)[text_len:], cap = c.size_t(min(len(text) - text_len, TERMINAL_CELL_BYTES_MAX)) }
        if vt.render_state_row_cells_get(terminal.cells, .Grapheme_Utf8, &cell_text) != .Success do cell_text.len = 0
        cell_len   := int(cell_text.len)
        underlined := flags.underline != 0
        is_blank   := cell_len == 0 || (cell_len == 1 && text[text_len] == ' ')
        is_ascii   := is_blank || (cell_len == 1 && text[text_len] < 0x80)

        last     := &runs[max(run_count - 1, 0)]
        can_join := run_count > 0 && last.is_ascii && is_ascii && last.col + last.cell_count == col &&
            last.underlined == underlined && last.struck_through == flags.strikethrough
        if is_blank {
            // A space has no color of its own, but it can have a line under it.
            if text_len == len(text) do break
            if !can_join {
                if !underlined && !flags.strikethrough do continue
                runs[run_count] = { col = col, text_start = text_len, text_end = text_len, color = fg, underlined = underlined, struck_through = flags.strikethrough, is_ascii = true }
                last = &runs[run_count]
                run_count += 1
            }
            text[text_len] = ' '
            text_len        += 1
            last.cell_count += 1
            continue
        }
        // Characters outside ASCII can be wider or narrower than a cell, so each one starts at its own.
        if !can_join || last.color != fg {
            runs[run_count] = { col = col, text_start = text_len, color = fg, underlined = underlined, struck_through = flags.strikethrough, is_ascii = is_ascii }
            last = &runs[run_count]
            run_count += 1
        }
        text_len        += cell_len
        last.text_end    = text_len
        last.cell_count += 1
    }
    terminal_draw_cells_back(ctx, terminal, pos_px, back_col, col, background, default_bg, clip_px)

    line_px := max(math.round(ctx.dpi_scale), 1)
    for run in runs[:run_count] {
        at_px    := [2]f32{ pos_px.x + f32(run.col) * cell_px.x, pos_px.y }
        width_px := f32(run.cell_count) * cell_px.x
        _ = ui.draw_text(ctx, at_px, font_px, run.color, string(text[run.text_start:run.text_end]), clip_px, terminal.host.fonts[.Mono])
        if run.underlined     do terminal_draw_rect(ctx, at_px + { 0, cell_px.y - line_px }, { width_px, line_px }, run.color, clip_px)
        if run.struck_through do terminal_draw_rect(ctx, at_px + { 0, math.round(cell_px.y * 0.5) }, { width_px, line_px }, run.color, clip_px)
    }
}

@(private = "file")
terminal_draw_cells_back :: proc(
    ctx: ^ui.State, terminal: ^Terminal, pos_px: [2]f32, from_col, to_col: int, color, default_bg: base.Color, clip_px: [4]f32,
) {
    if color == 0 || color == default_bg || from_col >= to_col do return
    // Whole pixels, or two neighbors would show a line between them.
    left_px  := math.round(pos_px.x + f32(from_col) * terminal.cell_px.x)
    right_px := math.round(pos_px.x + f32(to_col)   * terminal.cell_px.x)
    terminal_draw_rect(ctx, { left_px, pos_px.y }, { right_px - left_px, terminal.cell_px.y }, color, clip_px)
}

@(private = "file")
terminal_draw_rect :: proc(ctx: ^ui.State, pos_px, size_px: [2]f32, color: base.Color, clip_px: [4]f32) {
    ui.push_primitive(ctx, { pos_px = pos_px, size_px = size_px, fill_color = color, clip_px = clip_px, kind = .Rect })
}

@(private = "file")
color_from_vt :: proc(color: vt.Color) -> base.Color {
    return base.rgba8(color.r, color.g, color.b, 255)
}

@(private = "file")
vt_from_color :: proc(color: base.Color) -> vt.Color {
    bits := u32(color)
    return { u8(bits), u8(bits >> 8), u8(bits >> 16) }
}
