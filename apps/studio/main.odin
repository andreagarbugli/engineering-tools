/*
====================================================================================================
  NATIVE UI FRAMEWORK & ENGINEERING STUDIO (Odin)
====================================================================================================

  GOAL
  ----
  Generic, cross-platform native GPU UI framework written from scratch in Odin (core + vendor only,
  no SDL/ImGui/Qt/Electron). The engineering studio (`apps/studio`) serves as the real-world stress
  test driving hard requirements (docking, 10k-row tables, 1M-span timelines, 500-node graphs, rich
  text editing, dark/light/flat theming), while `apps/minimal` proves `framework/` works standalone.

  CODEBASE MAP (Compiler-Enforced Separation: `framework/` never imports `apps/`)
  -------------------------------------------------------------------------------
    framework/                   Reusable `package framework` (imported as `fw`)
      os.odin                    Platform-agnostic window handles (generational), cursors, OS state.
      os_windows.odin            Win32 backend: DPI v2, ~0% idle wait, live resize, clipboard, F11.
      input.odin                 Fixed power-of-2 OS_Event_Queue (SPSC-ready) + Input_State.
      rhi_d3d11.odin             D3D11 flip-model gamma-space backend, StructuredBuffer, R8 atlas.
      prim.hlsl                  Offline-compiled (fxc.exe in build.bat) uber-primitive SDF shader.
      primitives.odin            128-byte Primitive_Instance draw buffer & color/geometry helpers.
      packer.odin                Pure-Odin bucketed shelf packer for online glyph atlas packing.
      text.odin                  Lazy built-in IBM Plex TTFs (overridable), font-unit kb_text_shape
                                 run cache, stb_truetype 1/4-px subpixel raster, auto atlas reset.
      theme.odin                 Dark / Light token palette + flat/tactile surface knobs.
      ui.odin                    Theme-agnostic immediate-mode core: flat box tree, RAD flags,
                                 2-pass non-recursive Flexbox, scroll/rect caches, anims, text edit.
      widgets.odin               Swappable 1-arg UI_Kit core controls: buttons, switches, inputs,
                                 draggable scrollbar overlay.
      inspector.odin             Hybrid reflection + dynamic-rule property inspector & enum picker.
      dock.odin                  Headless fixed-table split tree (<=64 nodes, <=32 tabs, depth <=8),
                                 JSON loader, rect solver, resize/close/place, non-recursive tidy.
      dock_ui.odin               Dock chrome: tab groups, 0-lag splitters, animated drop preview,
                                 and '+' Add-View popover.
      fonts/                     Built-in default IBM Plex Sans & Mono TTFs.

    apps/studio/                 Engineering studio stress-test app (`package main`)
      main.odin                  Bootstrap, Alloc_Counter (0/frame), shortcuts, event loop.
      studio.odin                Domain demo structs, theme sync, view dispatch, perf HUD.
      dock_test.odin             On-demand `@(test)` 200-random-moves fuzzer (`odin test apps/studio`).
      assets/                    Studio-specific `views.json` and `workspaces.json`.

    apps/minimal/                Minimal standalone desktop app (`package main`)
      main.odin                  Proves `framework/` works with zero docking and zero JSON.

  ENGINEERING RULES & PERFORMANCE BUDGETS (measured in Release at 2560x1440 on iGPU)
  ----------------------------------------------------------------------------------
  - Tiger Style & Memory by Lifetime:
      * Static startup allocations + per-frame `context.temp_allocator` (reset every frame).
      * Zero steady-state heap allocations per frame (enforced by `Alloc_Counter`).
      * Fixed tables with named capacity bounds and generational handles; no recursion; fail fast.
  - Constrained Primitives (GPU portability across D3D11 / OpenGL / Vulkan / Metal):
      * Every surface is a rounded rect (fill, per-edge border, radii, <=3-stop gradient, inset,
        soft shadow), hairline, oriented capsule, hatch fill, glyph quad, or clip rect.
  - Rendering & Idle:
      * Render in gamma space to a non-sRGB R8G8B8A8_UNORM target (matches browser blends/text).
      * Redraw only on input, active animation (`ui_anim_*`), or new data (~0% idle CPU).
      * Call `rhi_trim()` (`IDXGIDevice3::Trim`) when minimized.
  - Design System Rules:
      * Docking is the base; workspaces are layout templates over it, not separate modes.
      * One workspace selection marked in lime (never a stripe); red-orange + hatch = past limit;
        amber = look; moonstone/lilac = agent; 4 colorblind-safe pool hues (blue/teal/plum/violet).
      * Charts stay flat: limit is the only reference line, verdict in words, fixed hover readout.
  - Target Release Budgets:
      * Cold first frame: < 200 ms          * 100k primitives: < 2.0 ms GPU
      * 20k glyphs:       < 1.0 ms CPU      * Heavy views (M4): < 8.0 ms p99

  ACTIVE SHORTCUTS (apps/studio)
  ------------------------------
    Ctrl + +/- / 0   Global UI zoom (75%..400% in 12.5% steps; 0 resets to 100%)
    Alt  + 1..9      Switch workspace template
    F3               Toggle floating performance HUD
    F11              Toggle borderless fullscreen
    Esc              Cancel drag / popup / text edit (or quit when no modal is active)

====================================================================================================
  KANBAN / PRIORITIZED ROADMAP
====================================================================================================

  [DONE]
  - [x] M0: Win32 multi-window OS layer, DPI v2, wait-idle loop, live resize, cursors, clipboard, F11.
  - [x] M1: D3D11 gamma-space pipeline, offline fxc shaders, 128 B uber-primitive + [branch] hints.
  - [x] M2: Lazy built-in IBM Plex TTFs, font-unit kb_text_shape cache, stb_truetype 1/4-px subpixel
            rasterization, shelf packer, direct per-glyph GPU upload, auto atlas reset.
  - [x] UI Core: Flat box tree, POD UI_Box_Desc (`if ui_row(ui, {...})`), RAD UI_Box_Flags,
                 non-recursive 2-pass Flexbox, scrollable containers + draggable scrollbar thumb,
                 idle-safe exponential animations, single-line UTF-8 text/numeric fields,
                 hybrid reflection + dynamic-rule Property Inspector.
  - [x] M3: Headless Dock_Tree (JSON templates, 0-lag splitters, close tab + non-recursive
            prune/tidy, maximize, tab reorder, animated drop preview, '+' Add-View popover,
            200-random-moves `@(test)` invariant fuzzer).
  - [x] Clean separation: `framework/` reusable package + `apps/studio/` + `apps/minimal/`.

  [P0 — STUDY DEEP-DIVES & STRUCTURAL TIGHTENING (current pause)]
  - [ ] Track 1 (GPU & RHI): Study `prim.hlsl` + D3D11 pipeline -> refactor `rhi_d3d11.odin`
        globals into `RHI_State` (`using impl: _RHI_D3D11_State`).
  - [ ] Track 2 (UI Core): Study 2-pass flexbox + 1-frame rect-cache signals -> generic modal /
        overlay hit occlusion in `framework/ui.odin` (replace ad-hoc `allow_bg` checks).
  - [ ] Track 3 (Text, Dock & Bench): Study `text.odin` + `dock.odin` -> tab strip overflow +
        restore `--bench`, `--shot`, and GPU timestamps to verify release budgets & goldens.
  - [ ] Widen `Key_Set` beyond `u128` (`[Key_Code]bool` or `[4]u64`) when `Key_Code` > 128 keys.

  [P1 — CORE GENERIC WIDGETS & DOCUMENT ARCHITECTURE]
  - [ ] Virtualized Table (10k+ rows in O(visible rows), sticky headers, column resize/sort,
        row selection) + non-recursive flat Tree View (stressed in `streams` & `project` panes).
  - [ ] Pure-data Project Document (`model`) + POD `App_Command` union + Undo/Redo (`Ctrl+Z/Y`)
        + worker-thread snapshot/result queue with `PostMessage` wakeup for heavy compute & I/O.
  - [ ] Multi-line Text Area / Code Editor (line index, selection, scroll, syntax highlight spans).

  [P2 — HEAVY CANVAS VIEWS (M4)]
  - [ ] Timeline View: 1M spans across 64 lanes, built-once min/max per-column pyramid,
        cursor-anchored zoom, pan, ruler ticks, overview strip (< 8 ms p99, 0 frame allocs).
  - [ ] Node Editor: 500 nodes, 1,500 typed capsule wires (hue + shape, hollow = unconnected),
        category headers, view culling, adaptive tessellation, dot grid, minimap.

  [P3 — STUDIO SHELL, COMMANDS & PACKS (M5)]
  - [ ] Shared workspace selection + Back/Forward navigation + Find + `Ctrl+K` Command Palette.
  - [ ] Custom Win32 title bar (`WM_NCCALCSIZE` / `WM_NCHITTEST` preserving Win11 `HTMAXBUTTON`).
  - [ ] Sub-package split & compile-time vertical `packs/` (`automation`, `telco` stub).
  - [ ] Workspace persistence: Save custom layouts ("Mine N") + round-trip reload.

  [P4 — SECOND GPU BACKEND & PORTABILITY (M6)]
  - [ ] OpenGL 4.5 / WGL backend behind the same `RHI_State` interface on the same Win32 window.
  - [ ] Verify `--shot` parity and `--bench` numbers across D3D11 and OpenGL.

  [POST-MVP / EXPLORATIONS]
  - [ ] Custom low-noise tree/config format (Metadesk/KDL-like: comments, unquoted identifiers,
        `*` delta/override patches against defaults) for human-edited themes/workspaces/keymaps.
  - [ ] Alternative GPU text/UI experiments: Slug-like GPU Bezier text, tiled/binned 1-triangle
        UIPainter backend behind the same primitive interface.
  - [ ] Domain vertical: TSN schedule synthesis, discrete-event simulation, YANG/NETCONF deploy,
        PCAP dissector, real-time plots/OPC UA telemetry.
  - [ ] Parallel C implementation of the OS layer and scheduler/simulator (hash-verified vs Odin).
  - [ ] Cross-platform & extras: Linux (X11/Wayland) + Vulkan + macOS Metal, Lua scripting,
        glTF 3D plant twin (`cgltf`), and screen-reader accessibility (AccessKit / UI Automation).
====================================================================================================
*/

package main

import "core:fmt"
import "core:mem"
import "core:time"

import fw "../../framework"

// =================================================================================================
// Types & App State
// =================================================================================================

Alloc_Counter :: struct {
    backing:           mem.Allocator,
    alloc_frame_count: int,
    alloc_total_count: int,
    in_frame:          bool,
}

App_State :: struct {
    host:          fw.App,
    dock:          fw.Dock_State,
    sample_stream: TSN_Stream_Demo,
    theme_kind:    fw.Theme_Kind,
    flat_style:    bool,
    show_hud:      bool,
}

alloc_counter: Alloc_Counter

// =================================================================================================
// Allocation Counter (Verifies 0 Steady-State Heap Allocations Per Frame)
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
// Entry Point, Unified Shortcuts, & Frame Loop
// =================================================================================================

studio_on_live_resize :: proc(host: ^fw.App, user_data: rawptr) {
    _ = host
    studio_build_scene(cast(^App_State)user_data)
}

studio_update_title :: proc(app: ^App_State) {
    win := fw.os_window_get(&app.host.os, app.host.window)
    draws, instances := fw.rhi_frame_stats()
    title := fmt.tprintf(
        "%dx%d @ %.0f%% | cpu %v | draws %v inst %v allocs %v",
        win.client_width_px, win.client_height_px, win.dpi_scale * 100,
        app.host.cpu_last_duration,
        draws, instances, alloc_counter.alloc_frame_count,
    )
    fw.os_window_set_title(&app.host.os, app.host.window, title)
}

app_handle_shortcuts :: proc(app: ^App_State) {
    host := &app.host
    has_modal := app.dock.drag.active || app.dock.add_popup_group >= 0 || host.ui.text_edit.id != fw.UI_ID_NONE
    if !has_modal && fw.input_consume_key_press(&host.os.events, .Escape) {
        host.os.should_quit = true
        return
    }

    if fw.input_consume_key_press(&host.os.events, .F11) {
        fw.os_window_toggle_fullscreen(&host.os, host.window)
        fw.app_request_redraw(host)
    }
    if fw.input_consume_key_press(&host.os.events, .F3) {
        app.show_hud = !app.show_hud
        fw.app_request_redraw(host)
    }

    ctrl := fw.Key_Modifier_Set{ .Ctrl }
    new_zoom := host.ui_zoom
    if fw.input_consume_key_press(&host.os.events, .Plus, ctrl, true) ||
       fw.input_consume_key_press(&host.os.events, .Plus, { .Ctrl, .Shift }, true) {
        new_zoom = min(host.ui_zoom + 0.125, 4.0)
    } else if fw.input_consume_key_press(&host.os.events, .Minus, ctrl, true) {
        new_zoom = max(host.ui_zoom - 0.125, 0.75)
    } else if fw.input_consume_key_press(&host.os.events, .Digit_0, ctrl) {
        new_zoom = 1.0
    }
    if new_zoom != host.ui_zoom {
        host.ui_zoom = new_zoom
        fw.app_request_redraw(host)
    }

    for i in 0 ..< min(app.dock.template_count, 9) {
        digit_key := fw.Key_Code(int(fw.Key_Code.Digit_1) + i)
        if fw.input_consume_key_press(&host.os.events, digit_key, { .Alt }) {
            fw.dock_select_workspace(&app.dock, i)
            fw.app_request_redraw(host)
            break
        }
    }
}

main :: proc() {
    alloc_counter.backing = context.allocator
    context.allocator = mem.Allocator{
        procedure = counting_allocation_proc,
        data      = &alloc_counter,
    }

    startup_start_tick := time.tick_now()

    app := new(App_State)
    defer free(app)
    app.theme_kind = .Dark
    studio_init_sample_stream(&app.sample_stream)

    if fw.app_init(&app.host, {
        width_px   = 1280,
        height_px  = 720,
        title      = "Engineering Tools",
        theme_kind = app.theme_kind,
    }) {
        defer fw.app_shutdown(&app.host)

        fw.dock_init(&app.dock, STUDIO_VIEWS_JSON, STUDIO_WORKSPACES_JSON, STUDIO_WORKSPACE_ORDER[:])
        defer fw.dock_shutdown(&app.dock)

        fw.app_set_live_resize(&app.host, studio_on_live_resize, app)
        defer fw.app_set_live_resize(&app.host, nil, nil)

        first_frame_done := false
        defer { alloc_counter.in_frame = false }

        for fw.app_step(&app.host) {
            alloc_counter.alloc_frame_count = 0
            app_handle_shortcuts(app)
            if fw.os_should_quit(&app.host.os) do break

            if fw.app_begin_frame(&app.host) {
                studio_build_scene(app)
                fw.app_end_frame(&app.host)
                studio_update_title(app)

                if !first_frame_done {
                    first_frame_done = true
                    first_frame_ms := time.tick_diff(startup_start_tick, time.tick_now())
                    fmt.printfln("first_frame=%0.2fms", time.duration_milliseconds(first_frame_ms))
                    alloc_counter.in_frame = true
                }
            }
        }
    }
}
