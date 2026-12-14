package main

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import w32 "core:sys/windows"
import "vendor:directx/d3d11"
import "vendor:directx/d3d_compiler"
import "vendor:directx/dxgi"
import stbi "vendor:stb/image"

// =================================================================================================
// Constants & Limits
// =================================================================================================

WINDOW_CLASS_NAME        :: "EngineeringToolsWindowClass"
DPI_BASE                 :: 96.0
WINDOW_WIDTH_DEFAULT_PX  :: 1280
WINDOW_HEIGHT_DEFAULT_PX :: 720
SHOT_WIDTH_PX            :: 1440
SHOT_HEIGHT_PX           :: 900
BENCH_WIDTH_PX           :: 2560
BENCH_HEIGHT_PX          :: 1440
BENCH_FRAMES_DEFAULT     :: 2000
BENCH_WARMUP_FRAMES      :: 10
WM_EVENTS_PER_FRAME_MAX  :: 256
GPU_TIMER_RING_COUNT     :: 4
GPU_TIMER_POLL_MAX       :: 1_000_000
MWMO_INPUTAVAILABLE        :: 0x0004
PRIM_COUNT_INTERACTIVE_MAX :: 16_384
PRIM_COUNT_BENCH_MAX       :: 131_072

#assert(GPU_TIMER_RING_COUNT >= 3)

// =================================================================================================
// Types
// =================================================================================================

Color_Rgba8_Packed :: distinct u32

Run_Mode :: enum {
    Interactive,
    Shot,
    Bench,
}

Alloc_Counter :: struct {
    backing:           mem.Allocator,
    alloc_frame_count: int,
    alloc_total_count: int,
    in_frame:          bool,
}

Frame_Constants :: struct {
    viewport_size_px: [2]f32,
    _pad:             [2]f32,
}
#assert(size_of(Frame_Constants) % 16 == 0)

Prim_Instance :: struct {
    pos_px:           [2]f32,
    size_px:          [2]f32,
    radii_px:         [4]f32,             // (TL, TR, BR, BL) 16-byte aligned
    borders_px:       [4]f32,             // (Top, Right, Bottom, Left) 16-byte aligned
    shadow_offset_px: [2]f32,             // 8-byte aligned
    shadow_blur_px:   f32,
    fill_color:       Color_Rgba8_Packed,
    border_color:     Color_Rgba8_Packed,
    shadow_color:     Color_Rgba8_Packed,
    _pad:             [2]u32,
}
#assert(size_of(Prim_Instance) == 80)
#assert(size_of(Prim_Instance) % 16 == 0)

radii_all   :: proc(r: f32) -> [4]f32 { return { r, r, r, r } }
borders_all :: proc(b: f32) -> [4]f32 { return { b, b, b, b } }

GPU_Timer_Slot :: struct {
    disjoint: ^d3d11.IQuery,
    ts_start: ^d3d11.IQuery,
    ts_end:   ^d3d11.IQuery,
    written:  bool,
}

Offscreen_Target :: struct {
    texture:   ^d3d11.ITexture2D,
    rtv:       ^d3d11.IRenderTargetView,
    width_px:  u32,
    height_px: u32,
}

// =================================================================================================
// Global State (single-file M0; splits cleanly into core/os + core/rhi once stable)
// =================================================================================================

app_context:   runtime.Context
alloc_counter: Alloc_Counter

// OS / Win32 state
prog_instance: w32.HINSTANCE
window_handle: w32.HWND
w32_qpc_freq:  i64

// D3D11 state
dxgi_factory:         ^dxgi.IFactory2
dxgi_adapter:         ^dxgi.IAdapter
d3d_device:           ^d3d11.IDevice
d3d_device_context:   ^d3d11.IDeviceContext
dxgi_swapchain:       ^dxgi.ISwapChain1
swapchain_rtv:        ^d3d11.IRenderTargetView

prim_vertex_shader:     ^d3d11.IVertexShader
prim_pixel_shader:      ^d3d11.IPixelShader
primitives_buffer:      ^d3d11.IBuffer
primitives_shader_view: ^d3d11.IShaderResourceView
frame_cbuffer:        ^d3d11.IBuffer
rasterizer_state:     ^d3d11.IRasterizerState
blend_state:          ^d3d11.IBlendState

gpu_timers:            [GPU_TIMER_RING_COUNT]GPU_Timer_Slot
gpu_timer_frame_count: u64
gpu_last_time_ms:      f64
cpu_last_time_ms:      f64
frame_draw_count:      u32
frame_instance_count:  u32

// App state
should_close:     bool
client_width_px:  i32
client_height_px: i32
mouse_pos_px:     [2]f32
needs_resize:     bool
is_minimized:     bool
dpi_scale:        f32 = 1.0
needs_redraw:     bool = true

clear_color := [4]f32{ 0x0e / 255.0, 0x0e / 255.0, 0x10 / 255.0, 1.0 }

frame_primitives:       []Prim_Instance
frame_primitives_count: u32

// =================================================================================================
// Foreign Win32 Declarations
// =================================================================================================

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

// =================================================================================================
// Allocation Counter
// =================================================================================================

counting_allocation_proc :: proc(
    allocator_data: rawptr,
    mode:           mem.Allocator_Mode,
    size_bytes:     int,
    alignment:      int,
    old_memory:     rawptr,
    old_size_bytes: int,
    loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
    counter := cast(^Alloc_Counter)allocator_data
    #partial switch mode {
    case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
        counter.alloc_frame_count += 1
        counter.alloc_total_count += 1
        if counter.in_frame {
            fmt.eprintfln("HEAP ALLOC IN FRAME: %v (%d bytes)", loc, size_bytes)
        }
    }
    return counter.backing.procedure(
        counter.backing.data, mode, size_bytes, alignment, old_memory, old_size_bytes, loc,
    )
}

// =================================================================================================
// Entry Point
// =================================================================================================

main :: proc() {
    alloc_counter.backing = context.allocator
    context.allocator = mem.Allocator{
        procedure = counting_allocation_proc,
        data      = &alloc_counter,
    }
    app_context = context

    os_init()
    startup_start_sec := os_time_now_sec()

    // Parse CLI flags:
    //   --shot <workspace> <dark|light> <out.png>
    //   --bench <scene> [--frames N]
    run_mode := Run_Mode.Interactive
    shot_path := ""
    bench_scene := ""
    bench_frame_count := BENCH_FRAMES_DEFAULT

    args := os.args
    for i := 1; i < len(args); i += 1 {
        if args[i] == "--shot" && i + 3 < len(args) {
            run_mode = .Shot
            shot_path = args[i + 3]
            i += 3
        } else if args[i] == "--bench" && i + 1 < len(args) {
            run_mode = .Bench
            bench_scene = args[i + 1]
            i += 1
        } else if args[i] == "--frames" && i + 1 < len(args) {
            parsed_count, ok := strconv.parse_int(args[i + 1])
            if ok && parsed_count > 0 {
                bench_frame_count = parsed_count
            }
            i += 1
        }
    }

    prim_capacity := u32(PRIM_COUNT_BENCH_MAX) if run_mode == .Bench else u32(PRIM_COUNT_INTERACTIVE_MAX)
    frame_primitives = make([]Prim_Instance, prim_capacity)
    defer delete(frame_primitives)

    assert(wm_init())
    assert(rhi_init(prim_capacity))
    defer {
        rhi_shutdown()
        wm_shutdown()
    }

    switch run_mode {
    case .Shot:
        run_shot_mode(shot_path)
    case .Bench:
        run_bench_mode(bench_scene, bench_frame_count, startup_start_sec)
    case .Interactive:
        run_interactive_mode(startup_start_sec)
    }
}

run_shot_mode :: proc(out_path: string) {
    assert(len(out_path) > 0)

    target := rhi_offscreen_target_create(SHOT_WIDTH_PX, SHOT_HEIGHT_PX)
    defer rhi_offscreen_target_destroy(&target)

    staging_desc := d3d11.TEXTURE2D_DESC{
        Width          = SHOT_WIDTH_PX,
        Height         = SHOT_HEIGHT_PX,
        MipLevels      = 1,
        ArraySize      = 1,
        Format         = .R8G8B8A8_UNORM,
        SampleDesc     = { Count = 1 },
        Usage          = .STAGING,
        BindFlags      = {},
        CPUAccessFlags = { .READ },
    }
    staging_tex: ^d3d11.ITexture2D
    hr := d3d_device->CreateTexture2D(&staging_desc, nil, &staging_tex)
    assert(hr >= 0)
    defer staging_tex->Release()

    build_demo_scene(1.0)
    draw_scene(target.rtv, SHOT_WIDTH_PX, SHOT_HEIGHT_PX)
    d3d_device_context->CopyResource(staging_tex, target.texture)

    mapped: d3d11.MAPPED_SUBRESOURCE
    hr = d3d_device_context->Map(staging_tex, 0, .READ, {}, &mapped)
    assert(hr >= 0)
    defer d3d_device_context->Unmap(staging_tex, 0)

    out_cstr := strings.clone_to_cstring(out_path, context.temp_allocator)
    ok := stbi.write_png(out_cstr, SHOT_WIDTH_PX, SHOT_HEIGHT_PX, 4, mapped.pData, c.ptrdiff_t(mapped.RowPitch))
    assert(ok != 0)

    fmt.printfln("wrote %s (%dx%d)", out_path, SHOT_WIDTH_PX, SHOT_HEIGHT_PX)
}

run_bench_mode :: proc(scene_name: string, frame_count: int, startup_start_sec: f64) {
    assert(frame_count > 0)

    target := rhi_offscreen_target_create(BENCH_WIDTH_PX, BENCH_HEIGHT_PX)
    defer rhi_offscreen_target_destroy(&target)

    // Pre-allocate sample buffers before the measured loop so steady state stays at 0 heap allocs.
    cpu_samples_ms := make([]f64, frame_count)
    defer delete(cpu_samples_ms)
    gpu_samples_ms := make([dynamic]f64, 0, frame_count)
    defer delete(gpu_samples_ms)

    startup_alloc_count := alloc_counter.alloc_total_count

    for _ in 0 ..< BENCH_WARMUP_FRAMES {
        if scene_name == "100k" {
            build_bench_100k_scene(BENCH_WIDTH_PX, BENCH_HEIGHT_PX)
        } else {
            build_demo_scene(1.0)
        }
        gpu_timer_begin()
        draw_scene(target.rtv, BENCH_WIDTH_PX, BENCH_HEIGHT_PX)
        _, _ = gpu_timer_end(wait_for_oldest = true)
    }
    first_frame_ms := (os_time_now_sec() - startup_start_sec) * 1000.0

    alloc_frame_max := 0
    alloc_counter.in_frame = true
    for frame_index in 0 ..< frame_count {
        free_all(context.temp_allocator)
        alloc_counter.alloc_frame_count = 0

        frame_start_sec := os_time_now_sec()
        if scene_name == "100k" {
            build_bench_100k_scene(BENCH_WIDTH_PX, BENCH_HEIGHT_PX)
        } else {
            build_demo_scene(1.0)
        }
        gpu_timer_begin()
        draw_scene(target.rtv, BENCH_WIDTH_PX, BENCH_HEIGHT_PX)
        cpu_samples_ms[frame_index] = (os_time_now_sec() - frame_start_sec) * 1000.0

        // Read back the oldest in-flight slot outside the CPU timer so CPU measures submission only.
        if gpu_ms, ok := gpu_timer_end(wait_for_oldest = true); ok {
            append(&gpu_samples_ms, gpu_ms)
        }

        if alloc_counter.alloc_frame_count > alloc_frame_max {
            alloc_frame_max = alloc_counter.alloc_frame_count
        }
    }
    alloc_counter.in_frame = false

    slice.sort(cpu_samples_ms)
    slice.sort(gpu_samples_ms[:])

    cpu_p50_ms := cpu_samples_ms[len(cpu_samples_ms) * 50 / 100]
    cpu_p99_ms := cpu_samples_ms[len(cpu_samples_ms) * 99 / 100]
    cpu_max_ms := cpu_samples_ms[len(cpu_samples_ms) - 1]

    gpu_p50_ms, gpu_p99_ms, gpu_max_ms: f64
    if len(gpu_samples_ms) > 0 {
        gpu_p50_ms = gpu_samples_ms[len(gpu_samples_ms) * 50 / 100]
        gpu_p99_ms = gpu_samples_ms[len(gpu_samples_ms) * 99 / 100]
        gpu_max_ms = gpu_samples_ms[len(gpu_samples_ms) - 1]
    }

    fmt.printfln(
        "bench %s (%d frames @ %dx%d) | first_frame=%.2fms | startup_allocs=%d frame_allocs_max=%d",
        scene_name, frame_count, BENCH_WIDTH_PX, BENCH_HEIGHT_PX,
        first_frame_ms, startup_alloc_count, alloc_frame_max,
    )
    fmt.printfln(
        "  CPU: p50=%.3fms p99=%.3fms max=%.3fms | GPU (%d samples): p50=%.3fms p99=%.3fms max=%.3fms",
        cpu_p50_ms, cpu_p99_ms, cpu_max_ms,
        len(gpu_samples_ms), gpu_p50_ms, gpu_p99_ms, gpu_max_ms,
    )
}

run_interactive_mode :: proc(startup_start_sec: f64) {
    wm_window_show(window_handle)

    // Render frame 0 immediately to measure startup-to-first-frame latency.
    render_frame(window_handle, 1)
    needs_redraw = false
    first_frame_ms := (os_time_now_sec() - startup_start_sec) * 1000.0
    fmt.printfln(
        "first_frame=%.2fms | startup_allocs=%d",
        first_frame_ms, alloc_counter.alloc_total_count,
    )

    alloc_counter.in_frame = true
    defer { alloc_counter.in_frame = false }

    for !wm_window_should_close() {
        if !needs_redraw {
            wm_wait_events(u32(w32.INFINITE))
        }

        free_all(context.temp_allocator)
        alloc_counter.alloc_frame_count = 0

        wm_process_events()
        if wm_window_should_close() do break

        if needs_redraw {
            render_frame(window_handle, 1)
            needs_redraw = false
        }
    }
}

// =================================================================================================
// Color
// =================================================================================================

rgba8 :: proc(r, g, b, a: u8) -> Color_Rgba8_Packed {
    color_packed := cast(Color_Rgba8_Packed)(u32(r) | (u32(g) << 8) | (u32(b) << 16) | (u32(a) << 24))
    return color_packed
}

hex_rgba :: proc(rgb: u32, a: u8 = 255) -> Color_Rgba8_Packed {
    r := cast(u8)((rgb >>  16) & 0xFF)
    g := cast(u8)((rgb >>  8) & 0xFF)
    b := cast(u8)(rgb & 0xFF)
    color := rgba8(r, g, b, a)
    return color
}

// =================================================================================================
// Scene & Frame Rendering
// =================================================================================================

push_primitive :: proc(p: Prim_Instance) {
    assert(int(frame_primitives_count) < len(frame_primitives))
    frame_primitives[frame_primitives_count] = p
    frame_primitives_count += 1
}

build_demo_scene :: proc(scale: f32) {
    frame_primitives_count = 0

    // 1. Rounded island card with 1 px border and soft drop shadow
    push_primitive(Prim_Instance{
        pos_px           = { 40 * scale, 40 * scale },
        size_px          = { 260 * scale, 150 * scale },
        radii_px         = radii_all(8 * scale),
        borders_px       = borders_all(1),
        shadow_offset_px = { 0, 12 * scale },
        shadow_blur_px   = 24 * scale,
        fill_color       = hex_rgba(0x1f1f23),      // --menu
        border_color     = hex_rgba(0x34343a),      // --menu-edge
        shadow_color     = hex_rgba(0x000000, 140), // --pop-sh
    })

    // 2. Keycap with asymmetric border (1 px sides/top, 2 px bottom)
    push_primitive(Prim_Instance{
        pos_px       = { 60 * scale, 64 * scale },
        size_px      = { 54 * scale, 26 * scale },
        radii_px     = radii_all(4 * scale),
        borders_px   = { 1, 1, 2, 1 },
        fill_color   = hex_rgba(0x27272b), // --key2
        border_color = hex_rgba(0x303036), // --raised-edge
    })

    // 3. Bottom-border-only tab header strip (tests zero-width sides don't bleed border color)
    push_primitive(Prim_Instance{
        pos_px       = { 340 * scale, 40 * scale },
        size_px      = { 220 * scale, 32 * scale },
        radii_px     = { 8 * scale, 8 * scale, 0, 0 }, // rounded top, flat bottom
        borders_px   = { 0, 0, 1, 0 },                 // bottom hairline only
        fill_color   = hex_rgba(0x141416),             // --isle
        border_color = hex_rgba(0x26262a),             // --hair
    })

    // 4. Rounded lime cursor follower
    cursor_size_px := 48.0 * scale
    push_primitive(Prim_Instance{
        pos_px       = mouse_pos_px - { cursor_size_px * 0.5, cursor_size_px * 0.5 },
        size_px      = { cursor_size_px, cursor_size_px },
        radii_px     = radii_all(10 * scale),
        borders_px   = borders_all(1),
        fill_color   = hex_rgba(0xddde4b, 217), // --lime @ 85%
        border_color = hex_rgba(0x1a1a06, 255),
    })
}

build_bench_100k_scene :: proc(width_px, height_px: i32) {
    frame_primitives_count = 0

    COLS :: 400
    ROWS :: 250
    cell_w := f32(width_px) / f32(COLS)
    cell_h := f32(height_px) / f32(ROWS)

    for row in 0 ..< ROWS {
        for col in 0 ..< COLS {
            push_primitive(Prim_Instance{
                pos_px       = { f32(col) * cell_w + 1, f32(row) * cell_h + 1 },
                size_px      = { cell_w - 2, cell_h - 2 },
                radii_px     = radii_all(2),
                borders_px   = borders_all(1),
                fill_color   = hex_rgba(0x1e1e22),
                border_color = hex_rgba(0x303036),
            })
        }
    }
}

draw_scene :: proc(rtv: ^d3d11.IRenderTargetView, width_px, height_px: i32) {
    assert(rtv != nil)
    assert(width_px > 0)
    assert(height_px > 0)

    rtv_target := rtv
    d3d_device_context->OMSetRenderTargets(1, &rtv_target, nil)
    d3d_device_context->ClearRenderTargetView(rtv, &clear_color)

    // Update per-frame constant buffer
    mapped: d3d11.MAPPED_SUBRESOURCE
    {
        hr := d3d_device_context->Map(frame_cbuffer, 0, .WRITE_DISCARD, {}, &mapped)
        assert(hr >= 0)
        defer d3d_device_context->Unmap(frame_cbuffer, 0)

        frame_constants := Frame_Constants{
            viewport_size_px = { f32(width_px), f32(height_px) },
        }
        mem.copy(mapped.pData, &frame_constants, size_of(frame_constants))
    }

    // Bind pipeline state, viewport, scissor, and draw
    viewport := d3d11.VIEWPORT{
        TopLeftX = 0,
        TopLeftY = 0,
        Width    = f32(width_px),
        Height   = f32(height_px),
        MinDepth = 0,
        MaxDepth = 1,
    }
    scissor := d3d11.RECT{ 0, 0, width_px, height_px }

    frame_draw_count = 0
    frame_instance_count = 0
    if frame_primitives_count > 0 {
        assert(int(frame_primitives_count) <= len(frame_primitives))
        {
            hr := d3d_device_context->Map(primitives_buffer, 0, .WRITE_DISCARD, {}, &mapped)
            assert(hr >= 0)
            defer d3d_device_context->Unmap(primitives_buffer, 0)

            mem.copy(mapped.pData, &frame_primitives[0], int(frame_primitives_count) * size_of(Prim_Instance))
        }

        d3d_device_context->IASetInputLayout(nil)
        d3d_device_context->IASetPrimitiveTopology(.TRIANGLESTRIP)
        d3d_device_context->VSSetShader(prim_vertex_shader, nil, 0)
        d3d_device_context->VSSetConstantBuffers(0, 1, &frame_cbuffer)
        d3d_device_context->VSSetShaderResources(0, 1, &primitives_shader_view)
        d3d_device_context->PSSetShader(prim_pixel_shader, nil, 0)
        d3d_device_context->PSSetShaderResources(0, 1, &primitives_shader_view)
        d3d_device_context->RSSetState(rasterizer_state)
        d3d_device_context->RSSetViewports(1, &viewport)
        d3d_device_context->RSSetScissorRects(1, &scissor)
        d3d_device_context->OMSetBlendState(blend_state, nil, 0xFFFFFFFF)

        d3d_device_context->DrawInstanced(4, frame_primitives_count, 0, 0)
        frame_draw_count = 1
        frame_instance_count = frame_primitives_count
    }
}

render_frame :: proc(window: w32.HWND, sync_interval: u32) {
    if !is_minimized && needs_resize {
        d3d_device_context->OMSetRenderTargets(0, nil, nil)
        if swapchain_rtv != nil {
            swapchain_rtv->Release()
            swapchain_rtv = nil
        }

        hr := dxgi_swapchain->ResizeBuffers(0, u32(client_width_px), u32(client_height_px), .UNKNOWN, {})
        assert(hr >= 0)

        rhi_swapchain_create_rtv()
        needs_resize = false
    }

    if !is_minimized {
        frame_start_sec := os_time_now_sec()
        build_demo_scene(dpi_scale)
        gpu_timer_begin()
        draw_scene(swapchain_rtv, client_width_px, client_height_px)
        if gpu_ms, ok := gpu_timer_end(wait_for_oldest = false); ok {
            gpu_last_time_ms = gpu_ms
        }
        cpu_last_time_ms = (os_time_now_sec() - frame_start_sec) * 1000.0

        dxgi_swapchain->Present(sync_interval, {})
    }

    title := fmt.tprintf(
        "%dx%d @ %.0f%% | cpu %.2fms gpu %.2fms | draws %d inst %d allocs %d",
        client_width_px, client_height_px, dpi_scale * 100,
        cpu_last_time_ms, gpu_last_time_ms,
        frame_draw_count, frame_instance_count, alloc_counter.alloc_frame_count,
    )
    title_wstr := w32.utf8_to_wstring(title)
    w32.SetWindowTextW(window, title_wstr)
}

// =================================================================================================
// OS / Win32 Layer
// =================================================================================================

os_init :: proc() {
    prog_instance = cast(w32.HINSTANCE)w32.GetModuleHandleW(nil)

    freq: w32.LARGE_INTEGER
    w32.QueryPerformanceFrequency(&freq)
    w32_qpc_freq = i64(freq)
    assert(w32_qpc_freq > 0)
}

os_time_now_sec :: proc() -> f64 {
    counter: w32.LARGE_INTEGER
    w32.QueryPerformanceCounter(&counter)
    return f64(counter) / f64(w32_qpc_freq)
}

w32_enable_dpi_awareness :: proc() -> bool {
    ok := w32.SetProcessDpiAwarenessContext(w32.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)
    if !ok {
        ok = w32.SetProcessDpiAwarenessContext(w32.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE)
    }
    return ok == w32.TRUE
}

w32_window_procedure :: proc "system" (
    hwnd:   w32.HWND,
    msg:    w32.UINT,
    wparam: w32.WPARAM,
    lparam: w32.LPARAM,
) -> w32.LRESULT {
    // Restore the app context so counting_allocation_proc tracks allocations during WM_SIZE too.
    context = app_context

    result: w32.LRESULT = 0
    switch msg {
    case w32.WM_CLOSE:
        w32.DestroyWindow(hwnd)
    case w32.WM_DESTROY:
        w32.PostQuitMessage(0)

    case w32.WM_KEYDOWN:
        if u32(wparam) == w32.VK_ESCAPE {
            should_close = true
        }

    case w32.WM_MOUSEMOVE:
        mouse_pos_px.x = f32(w32.GET_X_LPARAM(lparam))
        mouse_pos_px.y = f32(w32.GET_Y_LPARAM(lparam))
        needs_redraw = true

    case w32.WM_SIZE:
        width_px := w32.GET_X_LPARAM(lparam)
        height_px := w32.GET_Y_LPARAM(lparam)

        if wparam != w32.SIZE_MINIMIZED && width_px > 0 && height_px > 0 {
            client_width_px = width_px
            client_height_px = height_px
            needs_resize = true
        }

        is_minimized = wparam == w32.SIZE_MINIMIZED || width_px == 0 || height_px == 0
        if needs_resize && dxgi_swapchain != nil && prim_vertex_shader != nil {
            render_frame(hwnd, 0)
        }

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
            w32.SWP_NOZORDER | w32.SWP_NOACTIVATE,
        )

    case w32.WM_PAINT:
        w32.ValidateRect(hwnd, nil)
        needs_redraw = true

    case w32.WM_ERASEBKGND:
        result = 1

    case:
        result = w32.DefWindowProcW(hwnd, msg, wparam, lparam)
    }

    return result
}

@(require_results)
wm_init :: proc() -> bool {
    w32_enable_dpi_awareness()

    window_class := w32.WNDCLASSEXW{
        cbSize        = size_of(w32.WNDCLASSEXW),
        lpfnWndProc   = w32_window_procedure,
        hInstance     = prog_instance,
        hCursor       = w32.LoadCursorW(nil, w32.LPCWSTR(w32._IDC_ARROW)),
        hbrBackground = nil,
        lpszClassName = WINDOW_CLASS_NAME,
    }
    if w32.RegisterClassExW(&window_class) == 0 {
        fmt.eprintfln("cannot register window class: %v", w32.GetLastError())
        return false
    }

    window_style := w32.WS_OVERLAPPEDWINDOW
    window_ex_style: w32.DWORD = 0

    dpi := w32.GetDpiForSystem()
    dpi_scale = f32(dpi) / DPI_BASE

    rect := w32.RECT{
        0, 0,
        i32(f32(WINDOW_WIDTH_DEFAULT_PX) * dpi_scale),
        i32(f32(WINDOW_HEIGHT_DEFAULT_PX) * dpi_scale),
    }
    w32.AdjustWindowRectExForDpi(&rect, window_style, w32.FALSE, window_ex_style, dpi)

    window_handle = w32.CreateWindowExW(
        window_ex_style,
        WINDOW_CLASS_NAME, "Engineering Tools", window_style,
        10, 10, rect.right - rect.left, rect.bottom - rect.top,
        nil, nil, prog_instance, nil,
    )
    if window_handle == nil {
        fmt.eprintfln("cannot create main window: %v", w32.GetLastError())
        return false
    }

    actual_dpi := w32.GetDpiForWindow(window_handle)
    if actual_dpi != 0 {
        dpi_scale = f32(actual_dpi) / DPI_BASE
    }

    DWMWA_USE_IMMERSIVE_DARK_MODE :: 20
    dark_true := w32.TRUE
    w32.DwmSetWindowAttribute(window_handle, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark_true, size_of(dark_true))
    return true
}

wm_shutdown :: proc() {
    w32.UnregisterClassW(WINDOW_CLASS_NAME, prog_instance)
}

wm_window_show :: proc(window: w32.HWND) {
    w32.ShowWindow(window, w32.SW_SHOWNORMAL)
    w32.SetForegroundWindow(window)
}

wm_window_should_close :: proc() -> bool {
    return should_close
}

wm_wait_events :: proc(timeout_ms: u32) {
    MsgWaitForMultipleObjectsEx(0, nil, w32.DWORD(timeout_ms), w32.QS_ALLINPUT, MWMO_INPUTAVAILABLE)
}

wm_process_events :: proc() {
    msg: w32.MSG
    for _ in 0 ..< WM_EVENTS_PER_FRAME_MAX {
        if !w32.PeekMessageW(&msg, nil, 0, 0, w32.PM_REMOVE) do break
        if msg.message == w32.WM_QUIT {
            should_close = true
        } else {
            w32.TranslateMessage(&msg)
            w32.DispatchMessageW(&msg)
        }
    }
}

// =================================================================================================
// D3D11 RHI Layer
// =================================================================================================

rhi_swapchain_create_rtv :: proc() {
    back_buffer: ^d3d11.ITexture2D
    hr := dxgi_swapchain->GetBuffer(0, d3d11.ITexture2D_UUID, cast(^rawptr)&back_buffer)
    assert(hr >= 0)
    defer back_buffer->Release()

    hr = d3d_device->CreateRenderTargetView(back_buffer, nil, &swapchain_rtv)
    assert(hr >= 0)
}

rhi_offscreen_target_create :: proc(width_px, height_px: u32) -> Offscreen_Target {
    assert(width_px > 0)
    assert(height_px > 0)

    desc := d3d11.TEXTURE2D_DESC{
        Width      = width_px,
        Height     = height_px,
        MipLevels  = 1,
        ArraySize  = 1,
        Format     = .R8G8B8A8_UNORM,
        SampleDesc = { Count = 1 },
        Usage      = .DEFAULT,
        BindFlags  = { .RENDER_TARGET },
    }

    target := Offscreen_Target{
        width_px  = width_px,
        height_px = height_px,
    }
    hr := d3d_device->CreateTexture2D(&desc, nil, &target.texture)
    assert(hr >= 0)
    hr = d3d_device->CreateRenderTargetView(target.texture, nil, &target.rtv)
    assert(hr >= 0)
    return target
}

rhi_offscreen_target_destroy :: proc(target: ^Offscreen_Target) {
    if target.rtv != nil {
        target.rtv->Release()
        target.rtv = nil
    }
    if target.texture != nil {
        target.texture->Release()
        target.texture = nil
    }
}

gpu_query_get_data :: proc(query: ^d3d11.IQuery, out_ptr: rawptr, size_bytes: u32, wait: bool) -> bool {
    if !wait {
        no_flush := transmute(u32)d3d11.ASYNC_GETDATA_FLAGS{ .DONOTFLUSH }
        return d3d_device_context->GetData(query, out_ptr, size_bytes, no_flush) == 0
    }
    for _ in 0 ..< GPU_TIMER_POLL_MAX {
        if d3d_device_context->GetData(query, out_ptr, size_bytes, 0) == 0 {
            return true
        }
    }
    return false
}

gpu_timer_begin :: proc() {
    slot := &gpu_timers[gpu_timer_frame_count % GPU_TIMER_RING_COUNT]
    d3d_device_context->Begin(slot.disjoint)
    d3d_device_context->End(slot.ts_start) // TIMESTAMP queries use End only, never Begin.
}

gpu_timer_end :: proc(wait_for_oldest: bool) -> (gpu_ms: f64, ok: bool) {
    current := &gpu_timers[gpu_timer_frame_count % GPU_TIMER_RING_COUNT]
    d3d_device_context->End(current.ts_end)
    d3d_device_context->End(current.disjoint)
    current.written = true
    gpu_timer_frame_count += 1

    oldest := &gpu_timers[gpu_timer_frame_count % GPU_TIMER_RING_COUNT]
    if !oldest.written do return 0, false

    disjoint_data: d3d11.QUERY_DATA_TIMESTAMP_DISJOINT
    if !gpu_query_get_data(oldest.disjoint, &disjoint_data, size_of(disjoint_data), wait_for_oldest) {
        return 0, false
    }
    if disjoint_data.Disjoint != false || disjoint_data.Frequency == 0 {
        return 0, false
    }

    ts_start_ticks, ts_end_ticks: u64
    if !gpu_query_get_data(oldest.ts_start, &ts_start_ticks, size_of(ts_start_ticks), wait_for_oldest) {
        return 0, false
    }
    if !gpu_query_get_data(oldest.ts_end, &ts_end_ticks, size_of(ts_end_ticks), wait_for_oldest) {
        return 0, false
    }

    return f64(ts_end_ticks - ts_start_ticks) / f64(disjoint_data.Frequency) * 1000.0, true
}

@(require_results)
rhi_init :: proc(prim_capacity: u32) -> bool {
    assert(prim_capacity > 0)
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
        &d3d_device, nil, &d3d_device_context,
    )
    if hr == dxgi.ERROR_SDK_COMPONENT_MISSING {
        device_flags -= { .DEBUG }
        hr = d3d11.CreateDevice(
            nil, .HARDWARE, nil,
            device_flags,
            raw_data(feature_levels[:]), len(feature_levels),
            d3d11.SDK_VERSION,
            &d3d_device, nil, &d3d_device_context,
        )
    }
    if hr < 0 || d3d_device == nil {
        fmt.eprintfln("D3D11 CreateDevice failed: 0x%08x", u32(hr))
        return false
    }

    dxgi_device: ^dxgi.IDevice
    hr = d3d_device->QueryInterface(dxgi.IDevice_UUID, cast(^rawptr)&dxgi_device)
    assert(hr >= 0)
    defer dxgi_device->Release()

    hr = dxgi_device->GetAdapter(&dxgi_adapter)
    assert(hr >= 0)
    hr = dxgi_adapter->GetParent(dxgi.IFactory2_UUID, cast(^rawptr)&dxgi_factory)
    assert(hr >= 0)

    swapchain_desc := dxgi.SWAP_CHAIN_DESC1{
        Format      = .R8G8B8A8_UNORM, // Non-sRGB gamma space so blends match browser goldens.
        SampleDesc  = { Count = 1 },
        BufferUsage = { .RENDER_TARGET_OUTPUT },
        BufferCount = 2,
        SwapEffect  = .FLIP_DISCARD,
        Scaling     = .NONE,
    }
    hr = dxgi_factory->CreateSwapChainForHwnd(d3d_device, window_handle, &swapchain_desc, nil, nil, &dxgi_swapchain)
    assert(hr >= 0)

    dxgi_factory->MakeWindowAssociation(window_handle, { .NO_ALT_ENTER })
    rhi_swapchain_create_rtv()
    needs_resize = false

    // Compile primitive shaders
    vertex_shader_blob := compile_shader(PRIM_HLSL, "vs_main", "vs_5_0")
    defer vertex_shader_blob->Release()
    pixel_shader_blob := compile_shader(PRIM_HLSL, "ps_main", "ps_5_0")
    defer pixel_shader_blob->Release()

    hr = d3d_device->CreateVertexShader(
        vertex_shader_blob->GetBufferPointer(), vertex_shader_blob->GetBufferSize(),
        nil, &prim_vertex_shader,
    )
    assert(hr >= 0)

    hr = d3d_device->CreatePixelShader(
        pixel_shader_blob->GetBufferPointer(), pixel_shader_blob->GetBufferSize(),
        nil, &prim_pixel_shader,
    )
    assert(hr >= 0)

    primitives_buffer_desc := d3d11.BUFFER_DESC{
        ByteWidth           = prim_capacity * size_of(Prim_Instance),
        Usage               = .DYNAMIC,
        BindFlags           = { .SHADER_RESOURCE },
        CPUAccessFlags      = { .WRITE },
        MiscFlags           = { .BUFFER_STRUCTURED },
        StructureByteStride = size_of(Prim_Instance),
    }
    hr = d3d_device->CreateBuffer(&primitives_buffer_desc, nil, &primitives_buffer)
    assert(hr >= 0)

    primitives_shader_view_desc := d3d11.SHADER_RESOURCE_VIEW_DESC{
        Format        = .UNKNOWN, // Required by D3D11 for structured buffers
        ViewDimension = .BUFFER,
        Buffer = {
            FirstElement = 0,
            NumElements  = prim_capacity,
        },
    }
    hr = d3d_device->CreateShaderResourceView(primitives_buffer, &primitives_shader_view_desc, &primitives_shader_view)
    assert(hr >= 0)

    // Buffers
    cbuffer_desc := d3d11.BUFFER_DESC{
        ByteWidth      = size_of(Frame_Constants),
        Usage          = .DYNAMIC,
        BindFlags      = { .CONSTANT_BUFFER },
        CPUAccessFlags = { .WRITE },
    }
    hr = d3d_device->CreateBuffer(&cbuffer_desc, nil, &frame_cbuffer)
    assert(hr >= 0)

    // Fixed-function states
    rasterizer_desc := d3d11.RASTERIZER_DESC{
        FillMode      = .SOLID,
        CullMode      = .NONE,
        ScissorEnable = true,
    }
    hr = d3d_device->CreateRasterizerState(&rasterizer_desc, &rasterizer_state)
    assert(hr >= 0)

    blend_desc := d3d11.BLEND_DESC{}
    blend_desc.RenderTarget[0] = d3d11.RENDER_TARGET_BLEND_DESC{
        BlendEnable           = true,
        SrcBlend              = .ONE,
        DestBlend             = .INV_SRC_ALPHA,
        BlendOp               = .ADD,
        SrcBlendAlpha         = .ONE,
        DestBlendAlpha        = .INV_SRC_ALPHA,
        BlendOpAlpha          = .ADD,
        RenderTargetWriteMask = u8(transmute(u32)d3d11.COLOR_WRITE_ENABLE_ALL),
    }
    hr = d3d_device->CreateBlendState(&blend_desc, &blend_state)
    assert(hr >= 0)

    // GPU timestamp query ring
    disjoint_desc := d3d11.QUERY_DESC{ Query = .TIMESTAMP_DISJOINT }
    timestamp_desc := d3d11.QUERY_DESC{ Query = .TIMESTAMP }
    for &slot in gpu_timers {
        assert(d3d_device->CreateQuery(&disjoint_desc, &slot.disjoint) >= 0)
        assert(d3d_device->CreateQuery(&timestamp_desc, &slot.ts_start) >= 0)
        assert(d3d_device->CreateQuery(&timestamp_desc, &slot.ts_end) >= 0)
    }

    return true
}

rhi_shutdown :: proc() {
    for &slot in gpu_timers {
        if slot.ts_end != nil do slot.ts_end->Release()
        if slot.ts_start != nil do slot.ts_start->Release()
        if slot.disjoint != nil do slot.disjoint->Release()
    }
    if primitives_shader_view != nil do primitives_shader_view->Release()
    if primitives_buffer != nil do primitives_buffer->Release()
    if blend_state != nil do blend_state->Release()
    if rasterizer_state != nil do rasterizer_state->Release()
    if frame_cbuffer != nil do frame_cbuffer->Release()
    if prim_pixel_shader != nil do prim_pixel_shader->Release()
    if prim_vertex_shader != nil do prim_vertex_shader->Release()
    if swapchain_rtv != nil do swapchain_rtv->Release()
    if dxgi_swapchain != nil do dxgi_swapchain->Release()
    if dxgi_factory != nil do dxgi_factory->Release()
    if dxgi_adapter != nil do dxgi_adapter->Release()
    if d3d_device_context != nil do d3d_device_context->Release()
    if d3d_device != nil do d3d_device->Release()
}

compile_shader :: proc(src, entry, target: string) -> ^d3d11.IBlob {
    flags: u32 = 0
    when ODIN_DEBUG {
        flags = transmute(u32)d3d_compiler.D3DCOMPILE{ .DEBUG, .SKIP_OPTIMIZATION }
    }

    blob, err_blob: ^d3d11.IBlob
    entry_cstr := strings.clone_to_cstring(entry, context.temp_allocator)
    target_cstr := strings.clone_to_cstring(target, context.temp_allocator)

    hr := d3d_compiler.Compile(
        raw_data(src), len(src), "prim.hlsl",
        nil, nil, entry_cstr, target_cstr,
        flags, 0, &blob, &err_blob,
    )
    if err_blob != nil {
        err_buf := cast([^]u8)err_blob->GetBufferPointer()
        err_size := err_blob->GetBufferSize()
        fmt.eprintfln("HLSL compiler: %s", string(err_buf[:err_size]))
        err_blob->Release()
    }
    assert(hr >= 0)
    return blob
}

PRIM_HLSL :: `
cbuffer FrameConstants : register(b0) {
    float2 viewport_size_px;
    float2 _pad;
};

struct Prim_Instance {
    float2 pos_px;
    float2 size_px;
    float4 radii_px;         // TL, TR, BR, BL
    float4 borders_px;       // Top, Right, Bottom, Left
    float2 shadow_offset_px;
    float  shadow_blur_px;
    uint   fill_color;
    uint   border_color;
    uint   shadow_color;
    uint2  _pad;
};

StructuredBuffer<Prim_Instance> prims : register(t0);

struct PS_Input {
    float4               sv_pos  : SV_Position;
    float2               px_pos  : TEXCOORD0;
    nointerpolation uint prim_id : TEXCOORD1;
};

float4 unpack_rgba8(uint c) {
    return float4(c & 0xFF, (c >> 8) & 0xFF, (c >> 16) & 0xFF, (c >> 24) & 0xFF) / 255.0;
}

// Signed distance to a rounded box centered at 0, with per-corner radii (TL, TR, BR, BL).
float sd_rounded_box_4(float2 p, float2 half_size, float4 radii) {
    float2 side = (p.x > 0.0) ? radii.yz : radii.xw;
    float  r    = (p.y > 0.0) ? side.y   : side.x;
    r = min(r, min(half_size.x, half_size.y));

    float2 q = abs(p) - half_size + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

PS_Input vs_main(uint vid : SV_VertexID, uint iid : SV_InstanceID) {
    Prim_Instance p = prims[iid];

    float2 box_min = p.pos_px;
    float2 box_max = p.pos_px + p.size_px;

    // 1 px AA margin so rounded edges never clip against the quad boundary.
    float2 quad_min = box_min - 1.0;
    float2 quad_max = box_max + 1.0;

    // Expand quad only when this primitive casts a drop shadow.
    if (p.shadow_blur_px > 0.0) {
        float pad = p.shadow_blur_px + 1.0;
        quad_min = min(quad_min, box_min + p.shadow_offset_px - pad);
        quad_max = max(quad_max, box_max + p.shadow_offset_px + pad);
    }

    // TRIANGLESTRIP corners: 0=(0,0), 1=(1,0), 2=(0,1), 3=(1,1)
    float2 corner = float2(vid & 1, (vid >> 1) & 1);
    float2 px = lerp(quad_min, quad_max, corner);

    float2 ndc;
    ndc.x = (px.x / viewport_size_px.x) * 2.0 - 1.0;
    ndc.y = 1.0 - (px.y / viewport_size_px.y) * 2.0;

    PS_Input o;
    o.sv_pos  = float4(ndc, 0.0, 1.0);
    o.px_pos  = px;
    o.prim_id = iid;
    return o;
}

float4 ps_main(PS_Input input) : SV_Target {
    Prim_Instance p = prims[input.prim_id];

    float2 box_min   = p.pos_px;
    float2 box_max   = p.pos_px + p.size_px;
    float2 half_size = p.size_px * 0.5;
    float2 center    = box_min + half_size;

    float d_outer   = sd_rounded_box_4(input.px_pos - center, half_size, p.radii_px);
    float outer_cov = smoothstep(0.5, -0.5, d_outer);

    float4 fill_col = unpack_rgba8(p.fill_color);
    float4 fill_pm  = float4(fill_col.rgb * fill_col.a, fill_col.a);
    float4 surf_pm  = fill_pm;

    if (any(p.borders_px > 0.0)) {
        // Push zero-width sides outward by 2 px so border color never bleeds into borderless AA edges.
        float4 inset = float4(
            p.borders_px.x > 0.0 ? p.borders_px.x : -2.0, // top
            p.borders_px.y > 0.0 ? p.borders_px.y : -2.0, // right
            p.borders_px.z > 0.0 ? p.borders_px.z : -2.0, // bottom
            p.borders_px.w > 0.0 ? p.borders_px.w : -2.0  // left
        );

        float2 inner_min  = box_min + float2(inset.w, inset.x);
        float2 inner_max  = box_max - float2(inset.y, inset.z);
        float2 inner_half = max((inner_max - inner_min) * 0.5, 0.0);
        float2 inner_ctr  = (inner_min + inner_max) * 0.5;

        float4 inner_radii = max(p.radii_px - float4(
            max(p.borders_px.w, p.borders_px.x), // TL: left, top
            max(p.borders_px.y, p.borders_px.x), // TR: right, top
            max(p.borders_px.y, p.borders_px.z), // BR: right, bottom
            max(p.borders_px.w, p.borders_px.z)  // BL: left, bottom
        ), 0.0);

        float d_inner   = sd_rounded_box_4(input.px_pos - inner_ctr, inner_half, inner_radii);
        float inner_cov = smoothstep(0.5, -0.5, d_inner);

        float4 border_col = unpack_rgba8(p.border_color);
        float4 border_pm  = float4(border_col.rgb * border_col.a, border_col.a);
        surf_pm = lerp(border_pm, fill_pm, inner_cov);
    }
    surf_pm *= outer_cov;

    if (p.shadow_blur_px > 0.0) {
        float  d_sh       = sd_rounded_box_4(input.px_pos - (center + p.shadow_offset_px), half_size, p.radii_px);
        float  shadow_cov = smoothstep(p.shadow_blur_px, -p.shadow_blur_px, d_sh);
        float4 sh_col     = unpack_rgba8(p.shadow_color);
        float  sh_a       = sh_col.a * shadow_cov;
        float4 shadow_pm  = float4(sh_col.rgb * sh_a, sh_a);
        return surf_pm + shadow_pm * (1.0 - surf_pm.a);
    }

    return surf_pm;
}
`
