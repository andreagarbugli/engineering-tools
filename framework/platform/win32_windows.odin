#+private
package platform

import w32 "core:sys/windows"
import "../base"

// What core:sys/windows lacks, and our own numbers. Private, so nothing above this package can name Win32.

WINDOW_CLASS_NAME       :: "FrameworkNativeWindowClass"
DPI_BASE                :: 96.0
WM_EVENTS_PER_FRAME_MAX :: 256
MWMO_INPUTAVAILABLE     :: 0x0004
WHEEL_DELTA_NOTCH       :: 120.0
WM_CUSTOM_APP_WAKE      :: w32.WM_APP + 1
CLIPBOARD_UNITS_MAX     :: 16 * 1024 * 1024
CLIPBOARD_OPEN_TRY_MAX  :: 5

// Virtual key -> base.Key_Code.
@(rodata)
w32_vk_to_key := [256]base.Key_Code{
    w32.VK_ESCAPE    = .Escape,
    w32.VK_TAB       = .Tab,
    w32.VK_RETURN    = .Enter,
    w32.VK_SPACE     = .Space,
    w32.VK_BACK      = .Backspace,
    w32.VK_DELETE    = .Delete,
    w32.VK_LEFT      = .Left,
    w32.VK_RIGHT     = .Right,
    w32.VK_UP        = .Up,
    w32.VK_DOWN      = .Down,
    w32.VK_HOME      = .Home,
    w32.VK_END       = .End,
    w32.VK_PRIOR     = .Page_Up,
    w32.VK_NEXT      = .Page_Down,
    w32.VK_SHIFT     = .Shift,
    w32.VK_CONTROL   = .Ctrl,
    w32.VK_MENU      = .Alt,
    w32.VK_LWIN      = .Super,
    w32.VK_RWIN      = .Super,
    w32.VK_APPS      = .Menu,
    w32.VK_OEM_PLUS  = .Plus,
    w32.VK_ADD       = .Plus,
    w32.VK_OEM_MINUS = .Minus,
    w32.VK_SUBTRACT  = .Minus,
    w32.VK_OEM_2     = .Slash,
    w32.VK_DIVIDE    = .Slash,
    w32.VK_F1 = .F1, w32.VK_F2 = .F2, w32.VK_F3 = .F3, w32.VK_F4  = .F4,  w32.VK_F5  = .F5,  w32.VK_F6 = .F6,
    w32.VK_F7 = .F7, w32.VK_F8 = .F8, w32.VK_F9 = .F9, w32.VK_F10 = .F10, w32.VK_F11 = .F11, w32.VK_F12 = .F12,
    'A' = .A, 'B' = .B, 'C' = .C, 'D' = .D, 'E' = .E, 'F' = .F, 'G' = .G,
    'H' = .H, 'I' = .I, 'J' = .J, 'K' = .K, 'L' = .L, 'M' = .M, 'N' = .N,
    'O' = .O, 'P' = .P, 'Q' = .Q, 'R' = .R, 'S' = .S, 'T' = .T, 'U' = .U,
    'V' = .V, 'W' = .W, 'X' = .X, 'Y' = .Y, 'Z' = .Z,
    '0' = .Digit_0, '1' = .Digit_1, '2' = .Digit_2, '3' = .Digit_3, '4' = .Digit_4,
    '5' = .Digit_5, '6' = .Digit_6, '7' = .Digit_7, '8' = .Digit_8, '9' = .Digit_9,
    w32.VK_NUMPAD0 = .Digit_0, w32.VK_NUMPAD1 = .Digit_1, w32.VK_NUMPAD2 = .Digit_2, w32.VK_NUMPAD3 = .Digit_3,
    w32.VK_NUMPAD4 = .Digit_4, w32.VK_NUMPAD5 = .Digit_5, w32.VK_NUMPAD6 = .Digit_6, w32.VK_NUMPAD7 = .Digit_7,
    w32.VK_NUMPAD8 = .Digit_8, w32.VK_NUMPAD9 = .Digit_9,
}

// =================================================================================================
// Declarations core:sys/windows lacks
// =================================================================================================

foreign import kernel32 "system:kernel32.lib"
foreign import user32 "system:user32.lib"
foreign import imm32 "system:imm32.lib"

HIMC :: distinct rawptr

W32_COMPOSITIONFORM :: struct {
    dwStyle:      w32.DWORD,
    ptCurrentPos: w32.POINT,
    rcArea:       w32.RECT,
}

W32_CANDIDATEFORM :: struct {
    dwIndex:      w32.DWORD,
    dwStyle:      w32.DWORD,
    ptCurrentPos: w32.POINT,
    rcArea:       w32.RECT,
}

W32_CFS_POINT   :: 0x0002
W32_CFS_EXCLUDE :: 0x0080

W32_NCCALCSIZE_PARAMS :: struct {
    rgrc:  [3]w32.RECT,
    lppos: rawptr,
}

@(default_calling_convention = "system")
foreign kernel32 {
    GetProcessHandleCount :: proc(hProcess: w32.HANDLE, pdwHandleCount: ^w32.DWORD) -> w32.BOOL ---
}

@(default_calling_convention = "system")
foreign user32 {
    MsgWaitForMultipleObjectsEx :: proc(
        nCount:         w32.DWORD,
        pHandles:       [^]w32.HANDLE,
        dwMilliseconds: w32.DWORD,
        dwWakeMask:     w32.DWORD,
        dwFlags:        w32.DWORD,
    ) -> w32.DWORD ---
    GetPointerType :: proc(pointerId: w32.UINT, pointerType: ^w32.DWORD) -> w32.BOOL ---
}

@(default_calling_convention = "system")
foreign imm32 {
    ImmAssociateContext     :: proc(hWnd: w32.HWND, hIMC: HIMC) -> HIMC ---
    ImmGetContext           :: proc(hWnd: w32.HWND) -> HIMC ---
    ImmReleaseContext       :: proc(hWnd: w32.HWND, hIMC: HIMC) -> w32.BOOL ---
    ImmSetCompositionWindow :: proc(hIMC: HIMC, lpCompForm: ^W32_COMPOSITIONFORM) -> w32.BOOL ---
    ImmSetCandidateWindow   :: proc(hIMC: HIMC, lpCandidate: ^W32_CANDIDATEFORM) -> w32.BOOL ---
}

W32_SM_CXFRAME       :: 32
W32_SM_CYFRAME       :: 33
W32_SM_CXPADDEDBORDER :: 92
W32_WM_NCMOUSELEAVE          :: 0x02A2
W32_WM_POINTERUPDATE         :: 0x0245
W32_WM_POINTERDOWN           :: 0x0246
W32_WM_POINTERUP             :: 0x0247
W32_WM_POINTERCAPTURECHANGED :: 0x024C
W32_PT_TOUCH                 :: 2
W32_PT_PEN                   :: 3
W32_HTCLIENT         :: 1
W32_HTCAPTION        :: 2
W32_HTMAXBUTTON      :: 9
W32_HTLEFT           :: 10
W32_HTRIGHT          :: 11
W32_HTTOP            :: 12
W32_HTTOPLEFT        :: 13
W32_HTTOPRIGHT       :: 14
W32_HTBOTTOM         :: 15
W32_HTBOTTOMLEFT     :: 16
W32_HTBOTTOMRIGHT    :: 17
