#+build windows
package gfx

import "core:fmt"
import w32 "core:sys/windows"
import gl "vendor:OpenGL"
import "../platform"

// =================================================================================================
// Win32 WGL OpenGL 4.5 Core Context Bootstrap
// =================================================================================================

when GFX_BACKEND == "gl45" {

@(private = "file") WGL_DRAW_TO_WINDOW_ARB :: i32(0x2001)
@(private = "file") WGL_SUPPORT_OPENGL_ARB :: i32(0x2010)
@(private = "file") WGL_DOUBLE_BUFFER_ARB  :: i32(0x2011)
@(private = "file") WGL_PIXEL_TYPE_ARB     :: i32(0x2013)
@(private = "file") WGL_TYPE_RGBA_ARB      :: i32(0x202B)
@(private = "file") WGL_COLOR_BITS_ARB     :: i32(0x2014)
@(private = "file") WGL_ALPHA_BITS_ARB     :: i32(0x201B)
@(private = "file") WGL_CONTEXT_DEBUG_BIT_ARB :: i32(0x0001)

@(private)
GL_Context_Platform :: struct {
    hwnd:            w32.HWND,
    hdc:             w32.HDC,
    hglrc:           w32.HGLRC,
    opengl32_module: w32.HMODULE,
    swap_interval:   w32.SwapIntervalEXTType,
    last_sync:       i32,
}

@(private = "file")
wgl_opengl32_handle: w32.HMODULE

@(private = "file")
wgl_set_proc_address :: proc(p: rawptr, name: cstring) {
    addr := w32.wglGetProcAddress(name)
    val  := uintptr(addr)
    // wglGetProcAddress returns 0, 1, 2, 3, or -1 for OpenGL 1.1 core functions exported by opengl32.dll.
    if val == 0 || val == 1 || val == 2 || val == 3 || val == max(uintptr) {
        if wgl_opengl32_handle != nil {
            addr = w32.GetProcAddress(wgl_opengl32_handle, name)
        } else {
            addr = nil
        }
    }
    (cast(^rawptr)p)^ = addr
}

@(private, require_results)
gl_ctx_init :: proc(ctx: ^GL_Context_Platform, native_window: platform.Native_Window) -> (ok: bool) {
    assert(ctx != nil && native_window.hwnd != nil)
    ctx^ = {
        hwnd      = native_window.hwnd,
        last_sync = -1,
    }
    defer if !ok do gl_ctx_shutdown(ctx)

    ctx.opengl32_module = w32.LoadLibraryW(w32.L("opengl32.dll"))
    if ctx.opengl32_module == nil {
        fmt.eprintln("WGL: failed to load opengl32.dll")
        return false
    }

    // 1. Dummy window + legacy context to query WGL ARB extensions cleanly.
    choose_pf_arb:    w32.ChoosePixelFormatARBType
    create_ctx_arb:   w32.CreateContextAttribsARBType
    swap_interval_ext: w32.SwapIntervalEXTType
    {
        dummy_hwnd := w32.CreateWindowExW(
            0, w32.L("STATIC"), w32.L(""), w32.WS_POPUP,
            0, 0, 1, 1, nil, nil, w32.HINSTANCE(w32.GetModuleHandleW(nil)), nil,
        )
        if dummy_hwnd != nil {
            defer w32.DestroyWindow(dummy_hwnd)
            dummy_dc := w32.GetDC(dummy_hwnd)
            if dummy_dc != nil {
                defer w32.ReleaseDC(dummy_hwnd, dummy_dc)
                pfd := w32.PIXELFORMATDESCRIPTOR{
                    nSize        = size_of(w32.PIXELFORMATDESCRIPTOR),
                    nVersion     = 1,
                    dwFlags      = w32.PFD_DRAW_TO_WINDOW | w32.PFD_SUPPORT_OPENGL | w32.PFD_DOUBLEBUFFER,
                    iPixelType   = w32.PFD_TYPE_RGBA,
                    cColorBits   = 32,
                    cAlphaBits   = 8,
                    iLayerType   = w32.PFD_MAIN_PLANE,
                }
                pf := w32.ChoosePixelFormat(dummy_dc, &pfd)
                if pf != 0 && w32.SetPixelFormat(dummy_dc, pf, &pfd) {
                    dummy_rc := w32.wglCreateContext(dummy_dc)
                    if dummy_rc != nil {
                        defer w32.wglDeleteContext(dummy_rc)
                        if w32.wglMakeCurrent(dummy_dc, dummy_rc) {
                            choose_pf_arb     = auto_cast w32.wglGetProcAddress("wglChoosePixelFormatARB")
                            create_ctx_arb    = auto_cast w32.wglGetProcAddress("wglCreateContextAttribsARB")
                            swap_interval_ext = auto_cast w32.wglGetProcAddress("wglSwapIntervalEXT")
                            w32.wglMakeCurrent(nil, nil)
                        }
                    }
                }
            }
        }
    }

    ctx.hdc = w32.GetDC(native_window.hwnd)
    if ctx.hdc == nil {
        fmt.eprintln("WGL: GetDC failed")
        return false
    }

    // 2. Choose non-sRGB RGBA8 double-buffered pixel format (gamma-space rendering matching D3D11/browser goldens).
    pixel_format := i32(0)
    if choose_pf_arb != nil {
        attribs := [?]w32.c_int{
            WGL_DRAW_TO_WINDOW_ARB, 1,
            WGL_SUPPORT_OPENGL_ARB, 1,
            WGL_DOUBLE_BUFFER_ARB,  1,
            WGL_PIXEL_TYPE_ARB,     WGL_TYPE_RGBA_ARB,
            WGL_COLOR_BITS_ARB,     32,
            WGL_ALPHA_BITS_ARB,     8,
            0,
        }
        num_formats: w32.DWORD
        if !choose_pf_arb(ctx.hdc, &attribs[0], nil, 1, &pixel_format, &num_formats) || num_formats == 0 {
            pixel_format = 0
        }
    }

    pfd := w32.PIXELFORMATDESCRIPTOR{
        nSize        = size_of(w32.PIXELFORMATDESCRIPTOR),
        nVersion     = 1,
        dwFlags      = w32.PFD_DRAW_TO_WINDOW | w32.PFD_SUPPORT_OPENGL | w32.PFD_DOUBLEBUFFER,
        iPixelType   = w32.PFD_TYPE_RGBA,
        cColorBits   = 32,
        cAlphaBits   = 8,
        iLayerType   = w32.PFD_MAIN_PLANE,
    }
    if pixel_format == 0 {
        pixel_format = w32.ChoosePixelFormat(ctx.hdc, &pfd)
    } else {
        w32.DescribePixelFormat(ctx.hdc, pixel_format, size_of(pfd), &pfd)
    }
    if pixel_format == 0 || !w32.SetPixelFormat(ctx.hdc, pixel_format, &pfd) {
        fmt.eprintln("WGL: SetPixelFormat failed")
        return false
    }

    // 3. Create OpenGL 4.5 Core Profile context.
    if create_ctx_arb != nil {
        ctx_flags := i32(w32.CONTEXT_FORWARD_COMPATIBLE_BIT_ARB)
        when ODIN_DEBUG {
            ctx_flags |= WGL_CONTEXT_DEBUG_BIT_ARB
        }
        attribs := [?]w32.c_int{
            w32.CONTEXT_MAJOR_VERSION_ARB, 4,
            w32.CONTEXT_MINOR_VERSION_ARB, 5,
            w32.CONTEXT_PROFILE_MASK_ARB,  w32.CONTEXT_CORE_PROFILE_BIT_ARB,
            w32.CONTEXT_FLAGS_ARB,         ctx_flags,
            0,
        }
        ctx.hglrc = create_ctx_arb(ctx.hdc, nil, &attribs[0])
    }
    if ctx.hglrc == nil {
        fmt.eprintln("WGL: failed to create OpenGL 4.5 Core context")
        return false
    }
    if !w32.wglMakeCurrent(ctx.hdc, ctx.hglrc) {
        fmt.eprintln("WGL: wglMakeCurrent failed")
        return false
    }

    ctx.swap_interval   = swap_interval_ext
    wgl_opengl32_handle = ctx.opengl32_module
    gl.load_up_to(4, 5, wgl_set_proc_address)
    ok = true
    return true
}

@(private)
gl_ctx_shutdown :: proc(ctx: ^GL_Context_Platform) {
    assert(ctx != nil)
    if ctx.hglrc != nil {
        w32.wglMakeCurrent(nil, nil)
        w32.wglDeleteContext(ctx.hglrc)
        ctx.hglrc = nil
    }
    if ctx.hdc != nil && ctx.hwnd != nil {
        w32.ReleaseDC(ctx.hwnd, ctx.hdc)
        ctx.hdc = nil
    }
    if ctx.opengl32_module != nil {
        if wgl_opengl32_handle == ctx.opengl32_module do wgl_opengl32_handle = nil
        w32.FreeLibrary(ctx.opengl32_module)
        ctx.opengl32_module = nil
    }
    ctx^ = {}
}

@(private)
gl_ctx_present :: proc(ctx: ^GL_Context_Platform, sync_interval: u32) -> Present_Result {
    assert(ctx != nil && ctx.hdc != nil)
    want_sync := i32(sync_interval)
    if ctx.swap_interval != nil && ctx.last_sync != want_sync {
        _ = ctx.swap_interval(want_sync)
        ctx.last_sync = want_sync
    }
    _ = w32.SwapBuffers(ctx.hdc)
    return .Ok
}

} else {
    _ :: fmt; _ :: w32; _ :: gl; _ :: platform
}
