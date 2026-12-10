package main

import "core:fmt"
import w32 "core:sys/windows"
import "vendor:directx/dxgi"
import "vendor:directx/d3d11"

// (garbu): Windows Win32 state
WINDOW_CLASS_NAME :: "EngineeringToolsWindowClass"
prog_instance: w32.HINSTANCE

// (garbu): D3D11 state
factory:              ^dxgi.IFactory2
adapter:              ^dxgi.IAdapter1
device:               ^d3d11.IDevice
device_immediate_ctx: ^d3d11.IDeviceContext
swapchain:            ^dxgi.ISwapChain2

// (garbu): App platform independent state
should_close := false

w32_window_procedure :: proc "system" (hwnd: w32.HWND, msg: w32.UINT, wparam: w32.WPARAM, lparam: w32.LPARAM) -> w32.LRESULT {
    result := 0

    switch (msg) {
        case w32.WM_CLOSE:
            w32.DestroyWindow(hwnd)
        case w32.WM_DESTROY:
            w32.PostQuitMessage(0)
        case:
            result = w32.DefWindowProcW(hwnd, msg, wparam, lparam)
    }

    return result
}

w32_enable_dpi_awareness :: proc() -> bool {
    // (garbu):
    //  TODO - does it make sense to call it directly, or in order to support
    //  old systems, try to load from a Module (user32.dll), with fallback
    //  to old metods, flags?
    ok := w32.SetProcessDpiAwarenessContext(w32.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)
    if !ok {
        ok = w32.SetProcessDpiAwarenessContext(w32.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE)
    }

    return ok == w32.TRUE
}


main :: proc() {
    prog_instance = cast(w32.HINSTANCE)w32.GetModuleHandleW(nil)

    // (garbu): set DPI context
    w32_enable_dpi_awareness()

    // =============================================================================================
    // Win32 Window Setup
    // =============================================================================================
    window_class := w32.WNDCLASSEXW {
        cbSize        = size_of(w32.WNDCLASSEXW),
        lpfnWndProc   = w32_window_procedure,
        hInstance     = prog_instance,
        hCursor       = w32.LoadCursorW(nil, w32.LPCWSTR(w32._IDC_ARROW)),
        hbrBackground = nil,
        lpszClassName = WINDOW_CLASS_NAME,
    }
    register_ok := w32.RegisterClassExW(&window_class)
    if register_ok == 0 {
        error := w32.GetLastError()
        fmt.printfln("cannot register class: %v", error)
        return
    }

    // (garbu): adjust window rect for DPI
    window_style := w32.WS_OVERLAPPEDWINDOW
    window_ex_style : w32.DWORD = 0

    dpi := w32.GetDpiForSystem()

    rect := w32.RECT { 0, 0, 1280, 720 }
    w32.AdjustWindowRectExForDpi(&rect, window_style, w32.FALSE, window_ex_style, dpi)

    // (garbu): Create Window
    window_handle := w32.CreateWindowExW(
        window_ex_style,
        WINDOW_CLASS_NAME, "Engineering Tools", window_style,
        10, 10, rect.right - rect.left, rect.bottom - rect.top,
        nil, nil, prog_instance, nil
    )
    if window_handle == nil {
        error := w32.GetLastError()
        fmt.printfln("cannot create the main window: %v", error)
        return
    }

    DWMWA_USE_IMMERSIVE_DARK_MODE :: 20
    dark_true := w32.TRUE
    w32.DwmSetWindowAttribute(window_handle, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark_true, size_of(dark_true))

    // (garbu): setup D3D11

    // should we get adapters?
    device_flags := d3d11.CREATE_DEVICE_FLAGS{ .BGRA_SUPPORT }
    when ODIN_DEBUG {
        device_flags += { .DEBUG }
    }

    feature_levels := [?]d3d11.FEATURE_LEVEL{ ._11_0 }
    hr := d3d11.CreateDevice(
        nil, .HARDWARE, nil,
        device_flags,
        raw_data(feature_levels[:]), len(feature_levels),
        d3d11.SDK_VERSION,
        &device, nil, &device_immediate_ctx
    )

    // (garbu): show window
    w32.ShowWindow(window_handle, w32.SW_SHOW)

    // =============================================================================================
    // Main Loop
    // =============================================================================================
    for !should_close {

        // (garbu): event processing
        msg: w32.MSG
        for w32.PeekMessageW(&msg, nil, 0, 0, w32.PM_REMOVE) {
            if msg.message == w32.WM_QUIT {
                should_close = true
            } else {
                w32.TranslateMessage(&msg)
                w32.DispatchMessageW(&msg)
            }
        }

        // (garbu): TODO - rendering
    }

    // =============================================================================================
    // Cleanup
    // =============================================================================================

    w32.UnregisterClassW(WINDOW_CLASS_NAME, prog_instance)
}
