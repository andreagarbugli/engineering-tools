// The parts of libghostty-vt 1.1.0 that a terminal needs. Full reference: https://lib.ghostty.org/vt/1.1.0/
package ghostty

import "core:c"

// Linked into the program. Odin's own linker (radlink) and lld can do this, Microsoft's link.exe can not (-linker:msvc).
foreign import lib {
    "ghostty-vt-static.lib",
    "system:ntdll.lib",
}

Terminal     :: distinct rawptr
Render_State :: distinct rawptr
Row_Iterator :: distinct rawptr
Row_Cells    :: distinct rawptr
Key_Encoder  :: distinct rawptr
Key_Event    :: distinct rawptr
Allocator    :: distinct rawptr // nil = the library's own

Result :: enum c.int {
    Success       =  0,
    Out_Of_Memory = -1,
    Invalid_Value = -2,
    Out_Of_Space  = -3,
    No_Value      = -4,
    Unsupported   = -8,
}

String :: struct {
    ptr: [^]u8,
    len: c.size_t,
}

Buffer :: struct {
    ptr: [^]u8,
    cap: c.size_t,
    len: c.size_t,
}

// =================================================================================================
// Terminal
// =================================================================================================

// Callbacks and User_Data are passed as the `value` itself, everything else as a pointer to it.
Terminal_Option :: enum c.int {
    User_Data              = 1,
    Write_Pty              = 2,
    Title_Changed          = 6,
    Color_Foreground       = 12, // ^Color
    Color_Background       = 13, // ^Color
    Color_Cursor           = 14, // ^Color
    Scrollback_Max_Bytes   = 28, // ^size_t
    Resize_Pull_Scrollback = 41, // ^bool
    Render_Hold            = 42,
}

Terminal_Data :: enum c.int {
    Active_Screen = 6,  // ^Screen
    Scrollbar     = 9,  // ^Scrollbar
    Title         = 12, // ^String, valid until the terminal changes
    Mode          = 37, // ^Mode_Config
}

Screen :: enum c.int {
    Primary,
    Alternate,
}

Scrollbar :: struct {
    total:  u64, // In rows
    offset: u64,
    len:    u64,
}

Mode :: enum u16 {
    Bracketed_Paste = 2004,
}

Mode_Config :: struct {
    mode:  Mode,
    value: bool,
}

Scroll_Tag :: enum c.int {
    Top,
    Bottom,
    Delta,
}

Scroll :: struct {
    tag:   Scroll_Tag,
    value: struct #raw_union {
        delta: int,
        _:     [2]u64,
    },
}
#assert(size_of(Scroll) == 24)

Write_Pty_Proc     :: #type proc "c" (terminal: Terminal, user_data: rawptr, data: [^]u8, len: c.size_t)
Title_Changed_Proc :: #type proc "c" (terminal: Terminal, user_data: rawptr)
Render_Hold_Proc   :: #type proc "c" (terminal: Terminal, user_data: rawptr, held: bool)

// =================================================================================================
// Render state: what is on screen, as a copy
// =================================================================================================

Color :: struct {
    r, g, b: u8,
}

Render_Data :: enum c.int {
    Row_Iterator = 4,  // ^Row_Iterator, already created
    Cursor       = 18, // ^Cursor
    Colors       = 19, // ^Colors
}

Row_Data :: enum c.int {
    Cells = 3, // ^Row_Cells, already created
}

Cell_Data :: enum c.int {
    Style         = 2, // ^Style
    Color_Back    = 5, // ^Color, or .No_Value
    Color_Fore    = 6, // ^Color, or .No_Value
    Has_Styling   = 8, // ^bool
    Grapheme_Utf8 = 9, // ^Buffer
}

Cursor_Style :: enum c.int {
    Bar,
    Block,
    Underline,
    Block_Hollow,
}

// Set `size` first: the library uses it to know which version of the struct this is.
Cursor :: struct {
    size:               c.size_t,
    viewport_has_value: bool, // False = scrolled out of view
    viewport_x:         u16,
    viewport_y:         u16,
    wide_tail:          bool,
    visible:            bool,
    blinking:           bool,
    password_input:     bool,
    visual_style:       Cursor_Style,
}
#assert(size_of(Cursor) == 24)

Colors :: struct {
    size:             c.size_t,
    background:       Color,
    foreground:       Color,
    cursor:           Color,
    cursor_has_value: bool,
    palette:          [256]Color,
}
#assert(size_of(Colors) == 792)

Style_Color_Tag :: enum u8 {
    None,
    Palette,
    Rgb,
}

Style_Color :: struct {
    tag:   Style_Color_Tag,
    value: struct #raw_union {
        palette: u8,
        rgb:     Color,
    },
}

Style_Flags :: bit_field u16 {
    bold:          bool | 1,
    italic:        bool | 1,
    faint:         bool | 1,
    blink:         bool | 1,
    inverse:       bool | 1,
    invisible:     bool | 1,
    strikethrough: bool | 1,
    overline:      bool | 1,
    underline:     u8   | 3, // 0 = none, else its kind
    _:             u8   | 5,
}

Style :: struct {
    fg_color:        Style_Color,
    bg_color:        Style_Color,
    underline_color: Style_Color,
    flags:           Style_Flags,
    _:               u16,
}
#assert(size_of(Style) == 16)

// =================================================================================================
// Keys
// =================================================================================================

Key_Action :: enum c.int {
    Release,
    Press,
    Repeat,
}

Key_Modifier :: enum u16 {
    Shift,
    Ctrl,
    Alt,
    Super,
}
Key_Modifier_Set :: bit_set[Key_Modifier; u16]

Key :: enum c.int {
    Unidentified = 0,
    Digit_0      = 6,  // to Digit_9 = 15
    A            = 20, // to Z = 45
    Backspace    = 53,
    Enter        = 58,
    Space        = 63,
    Tab          = 64,
    Delete       = 68,
    End          = 69,
    Home         = 71,
    Page_Down    = 73,
    Page_Up      = 74,
    Down         = 75,
    Left         = 76,
    Right        = 77,
    Up           = 78,
    Escape       = 120,
    F1           = 121, // to F12 = 132
}

@(default_calling_convention = "c", link_prefix = "ghostty_", require_results)
foreign lib {
    terminal_new             :: proc(allocator: Allocator, terminal: ^Terminal, cols, rows: u16) -> Result ---
    terminal_resize          :: proc(terminal: Terminal, cols, rows: u16, cell_width_px, cell_height_px: u32) -> Result ---
    terminal_set             :: proc(terminal: Terminal, option: Terminal_Option, value: rawptr) -> Result ---
    terminal_get             :: proc(terminal: Terminal, data: Terminal_Data, out: rawptr) -> Result ---
    terminal_scroll_viewport :: proc(terminal: Terminal, scroll: Scroll) -> Result ---

    render_state_new              :: proc(allocator: Allocator, state: ^Render_State) -> Result ---
    render_state_update           :: proc(state: Render_State, terminal: Terminal) -> Result ---
    render_state_get              :: proc(state: Render_State, data: Render_Data, out: rawptr) -> Result ---
    render_state_row_iterator_new  :: proc(allocator: Allocator, rows: ^Row_Iterator) -> Result ---
    render_state_row_iterator_next :: proc(rows: Row_Iterator) -> bool ---
    render_state_row_get          :: proc(rows: Row_Iterator, data: Row_Data, out: rawptr) -> Result ---
    render_state_row_cells_new    :: proc(allocator: Allocator, cells: ^Row_Cells) -> Result ---
    render_state_row_cells_next   :: proc(cells: Row_Cells) -> bool ---
    render_state_row_cells_get    :: proc(cells: Row_Cells, data: Cell_Data, out: rawptr) -> Result ---

    key_encoder_new    :: proc(allocator: Allocator, encoder: ^Key_Encoder) -> Result ---
    key_encoder_encode :: proc(encoder: Key_Encoder, event: Key_Event, buf: [^]u8, buf_len: c.size_t, written: ^c.size_t) -> Result ---
    key_event_new      :: proc(allocator: Allocator, event: ^Key_Event) -> Result ---

    // Changes `data` too: control characters become spaces.
    paste_encode :: proc(data: [^]u8, data_len: c.size_t, bracketed: bool, buf: [^]u8, buf_len: c.size_t, written: ^c.size_t) -> Result ---
}

@(default_calling_convention = "c", link_prefix = "ghostty_")
foreign lib {
    terminal_free     :: proc(terminal: Terminal) ---
    terminal_vt_write :: proc(terminal: Terminal, data: [^]u8, len: c.size_t) ---

    render_state_free              :: proc(state: Render_State) ---
    render_state_row_iterator_free :: proc(rows: Row_Iterator) ---
    render_state_row_cells_free    :: proc(cells: Row_Cells) ---

    key_encoder_free              :: proc(encoder: Key_Encoder) ---
    key_encoder_set_from_terminal :: proc(encoder: Key_Encoder, terminal: Terminal) -> Result ---
    key_event_free                :: proc(event: Key_Event) ---
    // These fail only for values outside their enum.
    key_event_set_action              :: proc(event: Key_Event, action: Key_Action) -> Result ---
    key_event_set_key                 :: proc(event: Key_Event, key: Key) -> Result ---
    key_event_set_mods                :: proc(event: Key_Event, mods: Key_Modifier_Set) -> Result ---
    key_event_set_utf8                :: proc(event: Key_Event, utf8: String) -> Result ---
    key_event_set_unshifted_codepoint :: proc(event: Key_Event, codepoint: rune) -> Result ---
}
