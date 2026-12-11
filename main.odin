package main

import "base:runtime"
import "core:fmt"
import w32 "core:sys/windows"
import "vendor:directx/dxgi"
import "vendor:directx/d3d11"

// (garbu): Windows Win32 state
WINDOW_CLASS_NAME :: "EngineeringToolsWindowClass"
prog_instance: w32.HINSTANCE

// (garbu): D3D11 state
factory:              ^dxgi.IFactory2
adapter:              ^dxgi.IAdapter
device:               ^d3d11.IDevice
device_immediate_ctx: ^d3d11.IDeviceContext
swapchain:            ^dxgi.ISwapChain1
render_target_view:   ^d3d11.IRenderTargetView

// (garbu): App platform independent state
should_close := false
client_width: i32
client_height: i32
needs_resize := false
is_minimized := false
dpi_scale: f32 = 1.0
needs_redraw := true
DPI_BASE :: 96.0
WINDOW_WIDTH :: 1280
WINDOW_HEIGHT :: 720

clear_color := [4]f32{ 0xe0 / 255.0, 0xe0 / 255.0, 0x10 / 255.0, 1.0 }

w32_qpc_freq: i64

os_init :: proc() {
    prog_instance = cast(w32.HINSTANCE)w32.GetModuleHandleW(nil)

    freq: w32.LARGE_INTEGER
    w32.QueryPerformanceFrequency(&freq)
    w32_qpc_freq = i64(freq)
}

os_time_now_sec :: proc() -> f64 {
    counter: w32.LARGE_INTEGER
    w32.QueryPerformanceCounter(&counter)
    now := f64(counter) / f64(w32_qpc_freq)
    return now
}

MWMO_INPUTAVAILABLE :: 0x0004

foreign import user32 "system:user32.lib"
@(default_calling_convention = "system")
foreign user32 {
    MsgWaitForMultipleObjectsEx :: proc(
        nCount:         w32.DWORD,
        pHandles:       [^]w32.HANDLE,
        dwMilliseconds: w32.DWORD,
        dwWakeMask:     w32.DWORD,
        dwFlags:        w32.DWORD,
    ) -> w32.DWORD ---
}

main :: proc() {
    os_init()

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
    dpi_scale = f32(dpi) / DPI_BASE

    logical_width: i32 = WINDOW_WIDTH
    logical_height: i32 = WINDOW_HEIGHT

    rect := w32.RECT {
        0, 0,
        i32(f32(logical_width) * dpi_scale),
        i32(f32(logical_height) * dpi_scale),
    }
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

    actual_dpi := w32.GetDpiForWindow(window_handle)
    if actual_dpi != 0 do dpi_scale = f32(actual_dpi) / DPI_BASE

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
    if hr < 0 {
        if hr == dxgi.ERROR_SDK_COMPONENT_MISSING {
            device_flags -= { .DEBUG }
            hr = d3d11.CreateDevice(
                nil, .HARDWARE, nil,
                device_flags,
                raw_data(feature_levels[:]), len(feature_levels),
                d3d11.SDK_VERSION,
                &device, nil, &device_immediate_ctx
            )
        }
    }

    if device != nil {
        dxgi_device: ^dxgi.IDevice
        hr := device->QueryInterface(dxgi.IDevice_UUID, cast(^rawptr)&dxgi_device)
        assert(hr >= 0)
        hr = dxgi_device->GetAdapter(&adapter)
        assert(hr >= 0)
        hr = adapter->GetParent(dxgi.IFactory2_UUID, cast(^rawptr)&factory)
        assert(hr >= 0)

        swapchain_desc := dxgi.SWAP_CHAIN_DESC1{
            Format      = .R8G8B8A8_UNORM,
            SampleDesc  = { Count = 1 },
            BufferUsage = { .RENDER_TARGET_OUTPUT },
            BufferCount = 2,
            SwapEffect  = .FLIP_DISCARD,
            Scaling     = .NONE,
        }

        hr = factory->CreateSwapChainForHwnd(device, window_handle, &swapchain_desc, nil, nil, &swapchain)
        assert(hr >= 0)

        factory->MakeWindowAssociation(window_handle, { .NO_ALT_ENTER })

        {
            back_buffer: ^d3d11.ITexture2D
            hr = swapchain->GetBuffer(0, d3d11.ITexture2D_UUID, cast(^rawptr)&back_buffer)
            assert(hr >= 0)
            defer back_buffer->Release()

            hr = device->CreateRenderTargetView(back_buffer, nil, &render_target_view)
            assert(hr >= 0)
        }

        dxgi_device->Release()

        // (garbu): show window
        w32.ShowWindow(window_handle, w32.SW_SHOWNORMAL)
        w32.SetForegroundWindow(window_handle)

        // =============================================================================================
        // Main Loop
        // =============================================================================================
        blink_on := false
        next_blink_time_sec := os_time_now_sec() + 0.5

        for !should_close {
            if !needs_redraw {
                now := os_time_now_sec()
                timeout_ms := w32.INFINITE

                if next_blink_time_sec > 0 {
                    remaining := next_blink_time_sec - now
                    if remaining <= 0 {
                        timeout_ms = 0
                    } else {
                        timeout_ms = w32.DWORD(remaining * 1000.0) + 1
                    }
                }

                MsgWaitForMultipleObjectsEx(0, nil, timeout_ms, w32.QS_ALLINPUT, MWMO_INPUTAVAILABLE)
            }

            free_all(context.temp_allocator)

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

            if should_close do break

            now := os_time_now_sec()
            if next_blink_time_sec > 0 && now >= next_blink_time_sec {
                blink_on = !blink_on
                next_blink_time_sec = now + 0.5
                needs_redraw = true

                if blink_on {
                    clear_color = [4]f32{ 0x19 / 255.0, 0x19 / 255.0, 0x1c / 255.0, 1.0 }
                } else {
                    clear_color = [4]f32{ 0xe0 / 255.0, 0xe0 / 255.0, 0x10 / 255.0, 1.0 }
                }
            }

            if needs_redraw {
                render_frame(window_handle, 1)
                needs_redraw = false
            }
        }
    }

    // =============================================================================================
    // Cleanup
    // =============================================================================================

    if render_target_view != nil do render_target_view->Release()
    if swapchain != nil do swapchain->Release()
    if factory != nil do factory->Release()
    if adapter != nil do adapter->Release()
    if device_immediate_ctx != nil do device_immediate_ctx->Release()
    if device != nil do device->Release()
    w32.UnregisterClassW(WINDOW_CLASS_NAME, prog_instance)
}

render_frame :: proc(hwnd: w32.HWND, sync: u32) {
    if !is_minimized && needs_resize {
        device_immediate_ctx->OMSetRenderTargets(0, nil, nil)
        if render_target_view != nil {
            render_target_view->Release()
            render_target_view = nil
        }

        hr := swapchain->ResizeBuffers(0, u32(client_width), u32(client_height), .UNKNOWN, {})
        assert(hr >= 0)

        back_buffer: ^d3d11.ITexture2D
        hr = swapchain->GetBuffer(0, d3d11.ITexture2D_UUID, cast(^rawptr)&back_buffer)
        assert(hr >= 0)
        defer back_buffer->Release()

        hr = device->CreateRenderTargetView(back_buffer, nil, &render_target_view)
        assert(hr >= 0)

        needs_resize = false
    }

    if !is_minimized {
        device_immediate_ctx->OMSetRenderTargets(1, &render_target_view, nil)
        device_immediate_ctx->ClearRenderTargetView(render_target_view, &clear_color)
        swapchain->Present(sync, {})
    }

    title := fmt.tprintf("%vx%v @ %.0f%%", client_width, client_height, dpi_scale * 100)
    title_wstr := w32.utf8_to_wstring(title)
    w32.SetWindowTextW(hwnd, title_wstr)

}

// =================================================================================================
// Win32 Layer
// =================================================================================================

w32_window_procedure :: proc "system" (hwnd: w32.HWND, msg: w32.UINT, wparam: w32.WPARAM, lparam: w32.LPARAM) -> w32.LRESULT {
    context = runtime.default_context()

    result := 0

    switch (msg) {
        case w32.WM_CLOSE:
            w32.DestroyWindow(hwnd)
        case w32.WM_DESTROY:
            w32.PostQuitMessage(0)

        // key
        case w32.WM_KEYDOWN:
            key_code := u32(wparam)
            if w32.VK_ESCAPE == key_code do should_close = true


        // Sizing
        case w32.WM_SIZE:
            width := w32.GET_X_LPARAM(lparam)
            height := w32.GET_Y_LPARAM(lparam)

            if wparam != w32.SIZE_MINIMIZED && width > 0 && height > 0  {
                client_width = width
                client_height = height
                needs_resize = true
            }

            is_minimized = wparam == w32.SIZE_MINIMIZED || width == 0 || height == 0
            if needs_resize && swapchain != nil do render_frame(hwnd, 0)
        case w32.WM_DPICHANGED:
            dpi_new := u32(w32.LOWORD(wparam))
            dpi_scale = f32(dpi_new) / DPI_BASE

            rect_suggested := cast(^w32.RECT)uintptr(lparam)
            w32.SetWindowPos(
                hwnd, nil,
                rect_suggested.left,
                rect_suggested.top,
                rect_suggested.right - rect_suggested.left,
                rect_suggested.bottom - rect_suggested.top,
                w32.SWP_NOZORDER | w32.SWP_NOACTIVATE
            )

        // paint
        case w32.WM_PAINT:
            w32.ValidateRect(hwnd, nil)
            needs_redraw = true
        case w32.WM_ERASEBKGND:
            result = 1

        // default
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
