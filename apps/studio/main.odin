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
    framework/                   Reusable packages. Each one imports only packages above it in this list.
      base/                      Package `base`: what the other parts share. Imports none of them.
        base.odin                Ids, rects and fixed text buffers.
        input.odin               Event queue (fixed, power of 2), keys, buttons, Input_State.
        primitives.odin          128-byte Primitive_Instance, draw buffer, colors.
        packer.odin              Shelf packer for the glyph atlas.
        text_buffer.odin         Gap buffer with a line index, for the code editor.
        undo.odin                Undo tree: old branches are kept.
        sync.odin                Lock-free queue between two threads.
      platform/                  Package `platform`: windows, events, clipboard, files. Uses only `base`.
        os.odin                  Same on every system: window handles (generational), state.
        os_windows.odin          Win32: DPI v2, ~0% idle wait, live resize, clipboard, F11.
      gfx/                       Package `gfx`: draws primitives. Uses only `base` and `platform`.
        rhi.odin                 Same on every GPU API: state, texture handles, when glass copies.
        rhi_d3d11.odin           D3D11 flip-model gamma-space backend, StructuredBuffer, R8 atlas.
        image.odin               PNG and QOI files to textures.
        prim.hlsl                Offline-compiled (fxc.exe in build.bat) uber-primitive SDF shader.
      font/                      Package `font`: shapes, measures and draws text. Uses only `base`.
        text.odin                Fonts of the app or the built-in one, font-unit run cache,
                                 1/4-px subpixel glyph cache, auto atlas reset.
        text_kb_stb.odin         The only file that calls kb_text_shape and stb_truetype.
        icons.odin               Names for the glyphs of the icon font.
        fonts/                   Built in, both public domain: APL386 (text), System UIcons.
      ui/                        Package `ui`: boxes, layout and input, no looks. Uses `base` and `font`.
        ui.odin                  Immediate-mode core: flat box tree, RAD flags, 2-pass non-recursive
                                 Flexbox, scroll/rect caches, anims.
        text_edit.odin           Editing keys and single-line text editing.
        canvas.odin              Pan and zoom over a world of any size (f64), for every canvas view.
        names.odin               Opt-in label + source line per box, tree walk, and text dump (tools).
      kit/                       Package `kit`: controls and their looks. Uses `base`, `font` and `ui`.
        widgets.odin             Kit and the core controls: buttons, switches, inputs, tooltips,
                                 draggable scrollbar overlay.
        theme.odin               Dark / Light token palette + flat/tactile surface knobs.
        menu.odin                Popup placement, context menus, submenus, menu bar.
        table.odin               Lists and tables that only build the rows on screen.
        tree.odin                Tree rows with guides, badges and keyboard.
        search.odin              Search field above a list, and the marks on what it found.
        code_editor.odin         Code editor: any tokenizer, undo, find.
        inspector.odin           Hybrid reflection + dynamic-rule property inspector & enum picker.
        dock.odin                Headless fixed-table split tree (<=64 nodes, <=32 tabs, depth <=8),
                                 JSON loader, rect solver, resize/close/place, non-recursive tidy.
        dock_ui.odin             Dock chrome: tab groups, 0-lag splitters, animated drop preview,
                                 and '+' Add-View popover.
      app/                       Package `app`: window, GPU and UI tied together. Uses all the others.
        app.odin                 App, start and stop, one frame, live resize, and `run`: the usual loop.
        title_bar.odin           Title bar drawn by the app, with its window buttons.
        debug_hud.odin           Small floating panel: frame times and counts.
        devtools.odin            Panel docked at the right edge: timing, box tree, picker, box details.

    apps/studio/                 Engineering studio stress-test app (`package main`)
      main.odin                  Bootstrap, Alloc_Counter (0/frame), event loop.
      actions.odin               Table of actions: menu bar, keys and the list of shortcuts come from it.
      bench.odin                 `--bench canvas`: whole frames with the load of a timeline and a node graph.
      studio.odin                Domain demo structs, theme sync, view dispatch, perf HUD.
      address_space.odin         OPC UA nodes as a tree with values. Made-up data.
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
      * GPU memory grows with what is drawn, and `gfx.release_unused_memory()` gives it back after
        30 s without a frame or when minimized.
  - Design System Rules:
      * Docking is the base; workspaces are layout templates over it, not separate modes.
      * One workspace selection marked in lime (never a stripe); red-orange + hatch = past limit;
        amber = look; moonstone/lilac = agent; 4 colorblind-safe pool hues (blue/teal/plum/violet).
      * Charts stay flat: limit is the only reference line, verdict in words, fixed hover readout.
  - Target Release Budgets:
      * Cold first frame: < 200 ms          * 100k primitives: < 2.0 ms GPU
      * 20k glyphs:       < 1.0 ms CPU      * Heavy views (M4): < 8.0 ms p99

  SHORTCUTS: the table in actions.odin, or F1 in the studio. Widgets have their own:
  ---------------------------------------------------------------------------------
    Ctrl + F         Find in the text editor; Ctrl + G / Shift: next / previous match
    Ctrl + /         Comment or uncomment lines in the text editor
    Tab / Shift+Tab  Next / previous control; arrows change a slider, list or table selection
    Esc              Cancel drag / popup / text edit (never quits)

====================================================================================================
  KANBAN / PRIORITIZED ROADMAP
====================================================================================================

  [DONE]
  - [x] M0: Win32 multi-window OS layer, DPI v2, wait-idle loop, live resize, cursors, clipboard, F11.
  - [x] M1: D3D11 gamma-space pipeline, offline fxc shaders, 128 B uber-primitive + [branch] hints.
  - [x] M2: Lazy built-in TTFs, font-unit kb_text_shape cache, stb_truetype 1/4-px subpixel
            rasterization, shelf packer, direct per-glyph GPU upload, auto atlas reset.
  - [x] UI Core: Flat box tree, POD ui.Box_Desc (`if ui.row(ctx, {...})`), RAD ui.Box_Flags,
                 non-recursive 2-pass Flexbox, scrollable containers + draggable scrollbar thumb,
                 idle-safe exponential animations, single-line UTF-8 text/numeric fields,
                 hybrid reflection + dynamic-rule Property Inspector.
  - [x] M3: Headless kit.Dock_Tree (JSON templates, 0-lag splitters, close tab + non-recursive
            prune/tidy, maximize, tab reorder, animated drop preview, '+' Add-View popover,
            200-random-moves `@(test)` invariant fuzzer).
  - [x] Clean separation: `framework/` reusable package + `apps/studio/` + `apps/minimal/`.

  [P0 — TOP-DOWN STUDY & STRUCTURAL TIGHTENING (COMPLETE!)]
  - [x] Layer 1 (App & Kit Ergonomics): `app.App` pull+run host, startup-sized `ui.State` (~13 KB App),
        automatic UI redraw tracking, `ID_NIL`, `Text_Buf($N)`, combinatory `kit.Button_Desc`,
        `kit.*_f` formatting helpers (with explicit allocator), `kit.row/col/card/well`, `size_*`.
  - [x] Layer 2 (Docking & Overlays): Axis-agnostic 2D `.Scroll_X`/`.Scroll_Y`, `WM_MOUSEHWHEEL`
        touchpad scroll, automatic draggable 2D scrollbars, pinned tab-strip actions, edge overflow
        ticks, `▾` overflow popover, `<`/`>` buttons, auto-reveal, `kit.Dock_UI_Desc` & 4 splitter styles.
  - [x] Layer 3 (UI Core & Text): 1-frame `ui.overlay()` modal/overlay hit occlusion, clipped `hit_rect`,
        click-anywhere pane focus, Clay-style 5-pass split X/Y layout + shrink, zero-alloc
        `ui.Text_Overflow` (Clip/Wrap_Word/Wrap_Char/Ellipsis/Ellipsis_Middle), word nav/select/delete
        + multi-click selection, `text.odin` cache-load & mid-frame reset hardening.
  - [x] Layer 4 (RHI, Shaders & Bench): `gfx.State` (`rhi.odin` + `using impl: gfx._State` in
        `rhi_d3d11.odin`, zero RHI globals), explicit `prims: []Primitive_Instance` submission,
        3-slot D3D11 GPU timestamp ring (live `gpu ms` in HUD/title), offscreen RGBA8 PNG capture
        (`--shot <out.png> [dark|light]`), and `--bench [count | canvas]` GPU/CPU percentile harness.

  [DEFERRED / ON-DEMAND PLATFORM & LAYOUT POLISH]
  - [x] Decoupled `ui.Platform_IO` (zero `^platform.State` in `ui.State`), chronological FIFO
        `ui.Edit_Action` keymap seam (macOS `Cmd` + custom mapper hook), Tier-2 `ui.Box.custom_draw`
        (0-frame resize lag, exact Z-order), `ui.Debug_Flags` (overflow magenta + dup-ID amber),
        headless UI tests, pure-Odin `core:image/png` + `core:unicode` + `core:hash`, RAD `build.bat`.
  - [x] Scrollbar presentation modes (`ui.Scrollbar_Mode`: `Overlay_Auto_Hide` smooth fade, `Overlay`,
        `Gutter` reserved 10 px track) + bottom scroll pad in `kit.table()`.
  - [x] Flex Wrap (`ui.Box_Flag.Wrap_Children`) for responsive button/chip/knob strips + split-column
        clipping & label-wrapping polish across `demo_widgets` & `demo_themes`.
  - [x] `0`-sentinel nil-slot migration for `ui.Box` (`ui.BOX_NIL = 0` magenta sentinel, root at
        `ui.BOX_ROOT = 1`) and `kit.Dock_Node` (`kit.DOCK_NODE_NIL = 0`, zero-init = valid nil).
  - [x] Multi-viewport headless scene invariant tests (`480x320`, `1280x720`, `2560x1440` asserting
        `debug_overflow_count == 0` and `debug_duplicate_id_count == 0`).
  - [ ] Widen `Key_Set` beyond `u128` (`[Key_Code]bool` or `[4]u64`) when `Key_Code` > 128 keys.
  - [ ] Optional Win32 fiber message pump (`CreateFiber`/`SwitchToFiber`) for callback-free live resize.
  - [ ] Eskil Steenberg (Betray/Seduce) unified multi-pointer input (`Pointer_Id` table unifying
        mouse + multi-touch + pen pressure/tilt via `WM_POINTER*`, paired with P2 canvas gestures).
  - [ ] Evaluate `UI_Signal_Flags` (`bit_set`) when widget signals grow beyond ~15 states.

  [P1 — CORE GENERIC WIDGETS & DOCUMENT ARCHITECTURE]
  - [x] Pure-data Project Document (`model`) + POD `App_Command` union + VCS-style flat-pool Commit
        DAG (`Undo_Tree` with branching, coalescing, deterministic before/after POD deltas, `Ctrl+Z/Y`)
        + `SPSC_Ring` + background worker with `app.wake()` (`PostMessageW`) for heavy compute & I/O.
  - [x] Virtualized Table (`kit.table()`, 10k+ rows in O(visible), sticky headers, resize/sort, keyboard
        nav + auto-scroll, POD `kit.Table_Desc`) + non-recursive Flat Tree View (`kit.tree()`, guides,
        keyboard nav, POD `kit.Tree_Desc`), stressed in `streams` & `project` + 4 standalone demos.
  - [x] Tier-1 Atomic Widgets Pack: `kit.checkbox()` (indeterminate), `kit.segmented()`, `kit.dropdown()`
        (also powering `kit.inspect_struct` enums, Z-layered above all normal boxes), generic numeric
        `kit.slider($T)` & `kit.drag($T)`, `kit.section()`, `kit.divider()`, `kit.badge()`,
        `kit.progress_bar`, `kit.tooltip()` (topmost layer).
  - [x] P1.3 Multi-line Text Area & Code Editor: generic `Undo_Tree($T)`, decoupled Gap `Text_Buffer`
        6-op seam, virtualized O(visible) `kit.code_editor` (via Tier-2 `ui.Box.custom_draw`, gutter,
        selection, Ctrl+Wheel zoom, Tab indent/unindent, pluggable per-line syntax spans, plain
        text-area mode), wired into `studio` (`script` + `log`) & `demo_data`.
        (Future: Piece Table / `fredbuf` Piece Tree / Rope backends + `core:simd` newline scan +
        `core:diff` schedule/config diff view + Find/Replace via `core:text/match`.)
  - [x] P1.4 Images, Icons & Embedded Render-to-Texture Viewports: `gfx.Texture_Handle` + RGBA8 SRV +
        `Primitive_Kind.Image` using pure-Odin `core:image/png` & `core:image/qoi` (zero C/STB image dep;
        unlocks Pattern A offscreen viewports + frosted/liquid glass effects) + embedded public-domain
        System UIcons TTF (`font.ICONS`, `kit.icon()`, `kit.icon_button`, The Unlicense).
  - [ ] Deferred Widget & Data-View Depth (on demand as P2/P3 views require them):
        * Table/Tree: multi-selection (`core:container/bit_array`), column
          show/hide & drag-reorder, inline cell edit & TSV copy, frozen columns, Tree drag-reparent.
        * Controls: breadcrumbs, toast notifications, standalone 2-pane splitter & tabs,
          range slider, color picker (HSV), native Win32 file picker (`IFileOpenDialog`).
        * Mid-UI Custom GPU Pass (`gfx.Pipeline` batch-flush callback for direct swapchain shaders).

  [P2 — HEAVY CANVAS VIEWS (M4)]
  - [x] Shared base: middle/right buttons and wheel per box, `canvas.odin` (cursor-anchored zoom, pan, fit
        in f64), first used by `demo_image`; 131k primitives for the studio; `--bench canvas` scenes.
  - [ ] Timeline View: 1M spans across 64 lanes, built-once min/max per-column pyramid,
        cursor-anchored zoom, pan, ruler ticks, overview strip (< 8 ms p99, 0 frame allocs).
  - [ ] Node Editor: 500 nodes, 1,500 typed capsule wires (hue + shape, hollow = unconnected),
        category headers, view culling, adaptive tessellation, dot grid, minimap.

  [P3 — STUDIO SHELL, COMMANDS & PACKS (M5)]
  - [ ] Shared workspace selection + Back/Forward navigation + Find + `Ctrl+K` Command Palette.
  - [x] Custom Win32 title bar (`WM_NCCALCSIZE` / `WM_NCHITTEST` preserving Win11 `HTMAXBUTTON`
        Snap Layouts, DWM shadow/rounded corners, and automatic interactive control hit-testing).
  - [ ] Sub-package split & compile-time vertical `packs/` (`automation`, `telco` stub).
  - [x] Workspace persistence: every layout is written at exit and restored at start.
  - [ ] Save a layout under a new name ("Mine N").

  [P4 — SECOND GPU BACKEND & PORTABILITY (M6)]
  - [ ] OpenGL 4.5 / WGL backend behind the same `gfx.State` interface on the same Win32 window.
  - [ ] Verify `--shot` parity and `--bench` numbers across D3D11 and OpenGL.

  [POST-MVP / STUDY & EXPLORATIONS]
  - [ ] Composable CPU/GPU Heavy-Work Tiers (all plugging into UI via `SPSC_Ring` + `app.wake()`):
        * Multi-core `framework/jobs.odin` (fixed-pool work-stealing `Job_Pool` + `parallel_for` with
          atomic counters, saturating cores for solvers & 1M-span pyramids without fiber complexity)
        * Explicit state-machine Async I/O reactor (`IOCP` / `io_uring` / `nbio` on 1 I/O thread for
          hundreds of concurrent NETCONF/OPC-UA/telemetry connections)
        * GPU Compute (`Dispatch` / async compute) once `gfx.State` splits into `rhi` + `ui_renderer`.
  - [ ] Multiplayer & Deterministic / Isochronous Companion Packages (built on top of pure `model`
        + `App_Command` + `app.step()` seam, never baked into core `framework/`):
        * Collaborative editing: command replication (authoritative server or CRDT), presence overlays,
          and widening entity IDs to `{ client_id, seq }`
        * Isochronous / rollback simulation: fixed-step deterministic tick loop + `memcpy` POD state
          snapshots + input-log replay.
  - [ ] Autonomic / API-driven & Intelligent UI (OpenAI Intelligent UI pattern):
        * Local test/agent control seam (`query_state`, `dispatch_command`, `inspect_ui_tree`, `--shot`)
        * Constrained declarative UI DSL streamed by AI -> compiled to native `framework/` widgets with
          local 60+ fps interactivity and live bindings to `model`.
  - [ ] Rive-inspired motion & GPU vector UI:
        * Data-driven animation state machines + springs/easing curves (`Idle/Hover/Press/Active`)
        * ViewModel data binding + resolution-independent GPU vector icons/gauges/schematics.
  - [ ] Plugins, Extensions & Cross-Language Bindings:
        * Eskil Steenberg (Imagine/Betray) C-ABI DLL + versioned `Host_API` function-pointer table
          (hot-reloadable native views, hardware/fieldbus drivers, C/C++/Rust/Zig/Odin extensions)
        * Flat `framework.h` C ABI wrapper (`c_api.odin`) for Python/C#/Rust/C consumers
        * Embedded scripting (Lua/Wren), WASM sandboxed 3rd-party plugins, and out-of-process IPC/RPC.
  - [ ] Custom low-noise tree/config format (Metadesk/KDL-like: comments, unquoted identifiers,
        `*` delta/override patches against defaults) for human-edited themes/workspaces/keymaps.
  - [ ] Alternative GPU text/UI experiments: Slug-like GPU Bezier text, tiled/binned 1-triangle
        UIPainter backend behind the same primitive interface.
  - [ ] Domain vertical: TSN schedule synthesis, discrete-event simulation, YANG/NETCONF deploy,
        PCAP dissector, real-time plots/OPC UA telemetry.
  - [ ] Auto-Updates & Private Distribution (background worker + `app.wake()`, zero startup block):
        * Signed static manifest (Ed25519 + SHA-256 via `core:crypto`), versioned per-user install
          (`%LOCALAPPDATA%` + atomic `current` flip + automatic crash rollback + `--restore-session`)
        * Private releases via Cloudflare R2 / Backblaze B2 (zero egress) + tiny Worker pre-signed
          URLs, plus `--no-update` & on-prem mirror URL for air-gapped industrial/OT networks.
  - [ ] Parallel C implementation of the OS layer and scheduler/simulator (hash-verified vs Odin).
  - [ ] Cross-platform & extras: Linux (X11/Wayland) + Vulkan + macOS Metal, Lua scripting,
        glTF 3D plant twin (`cgltf`), and screen-reader accessibility (AccessKit / UI Automation).
====================================================================================================
*/

package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

import "../../framework/base"
import "../../framework/platform"
import "../../framework/gfx"
import "../../framework/font"
import "../../framework/ui"
import "../../framework/kit"
import "../../framework/app"

// =================================================================================================
// App State
// =================================================================================================

Alloc_Counter :: struct {
	backing:           mem.Allocator,
	alloc_frame_count: int,
	alloc_total_count: int,
	in_frame:          bool,
}

// Can be changed in the View menu.
STUDIO_DOCK_DESC :: kit.Dock_UI_Desc {
	tab_style      = .Underline,
	tab_close_mode = .Active_Or_Hover,
}

// More than twice the peak in `--bench canvas` (48k in the node graph). One bar per column in 64 lanes (164k)
// misses the 8 ms budget anyway.
STUDIO_PRIM_COUNT_MAX :: u32(131_072)

App_State :: struct {
	host:           app.App,
	dock:           kit.Dock_State,
	model:          Project_Model,
	cmds:           Command_Queue,
	worker:         Analysis_Worker,
	streams_table:  kit.Table_State,
	script_editor:  kit.Code_Editor_State,
	notes_editor:   kit.Code_Editor_State,
	ua:             Ua_View,
	sorted_ids:     []Stream_Id, // Those that the search leaves
	sorted_count:   int,
	streams_search: kit.Search,
	sorted_rev:     u64,
	tree_expanded:      [5]bool, // Project root and one per TSN_Shaper_Kind
	tree_rows:          []kit.Tree_Row,
	tree_shown:         []kit.Tree_Row, // Part of tree_rows
	tree_search:        kit.Search,
	tree_match_count:   int,
	tree_rev:           u64,
	tree_dirty:         bool,
	tree_scrolls_to:    bool, // The selected stream
	tree_root_badge:    base.Text_Buf(16),
	tree_shaper_badges: [TSN_Shaper_Kind]base.Text_Buf(16),
	theme_kind:     kit.Theme_Kind,
	flat_style:     bool,
	dock_desc:      kit.Dock_UI_Desc,
	title_workspace: int, // -1 = not set yet
	picked_action:   Studio_Action, // By a button or menu, runs before the next frame
	keys_open:       bool,
	project:         Project_State,
	leaving:         Studio_Leave,  // Waits for the answer about unsaved changes
	answer:          Studio_Answer,
	problem_title:   base.Text_Buf(128),
	problem:         base.Text_Buf(256), // "" = none
}

alloc_counter: Alloc_Counter

// =================================================================================================
// Allocation Counter (0 per frame once warmed up)
// =================================================================================================

counting_allocation_proc :: proc(
	allocator_data: rawptr,
	mode: mem.Allocator_Mode,
	size_bytes: int,
	alignment: int,
	old_memory: rawptr,
	old_size_bytes: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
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
		counter.backing.data,
		mode,
		size_bytes,
		alignment,
		old_memory,
		old_size_bytes,
		loc,
	)
}

// =================================================================================================
// Command Line & Entry Point
// =================================================================================================

studio_run_shot :: proc(out_path: string, theme_kind: kit.Theme_Kind) {
	SHOT_W :: i32(1280)
	SHOT_H :: i32(720)

	state := new(App_State)
	defer free(state)
	state.theme_kind = theme_kind
	state.dock_desc  = STUDIO_DOCK_DESC

	model_init(&state.model)
	defer model_shutdown(&state.model)

	studio_views_init(state)
	defer studio_views_shutdown(state)

	if !app.init(
		&state.host,
		{
			width         = ui.size_lp(f32(SHOT_W)),
			height        = ui.size_lp(f32(SHOT_H)),
			title         = "Shot",
			theme_kind    = theme_kind,
			prim_capacity = STUDIO_PRIM_COUNT_MAX,
		},
	) {
		fmt.eprintln("shot: app.init failed")
		return
	}
	defer app.shutdown(&state.host)
	studio_fonts_load(&state.host)

	studio_dock_init(&state.dock)
	defer kit.dock_shutdown(&state.dock)

	ui.names_enable(&state.host.ui, true)

	// 2 frames: rects and layout settle.
	for _ in 0 ..< 2 {
		free_all(context.temp_allocator)
		font.begin_frame(&state.host.text)
		base.prim_reset(&state.host.prims)
		ui.begin_frame(
			&state.host.ui,
			state.host.window,
			&state.host.input,
			&state.host.os.events,
			SHOT_W,
			SHOT_H,
			1.0,
			1.0 / 60.0,
		)
		studio_build_scene(state)
		_ = ui.end_frame(&state.host.ui)
	}

	font.flush_atlas(&state.host.text)
	gfx.set_clear_color(&state.host.rhi, base.color_to_f32(state.host.theme.ground))
	gfx.set_text_gamma(&state.host.rhi, state.host.theme.text_gamma)
	ok := gfx.capture_png(&state.host.rhi, base.prim_slice(&state.host.prims), SHOT_W, SHOT_H, out_path)

	tree := strings.builder_make(context.temp_allocator)
	ui.write_tree(&state.host.ui, &tree)
	tree_path := fmt.tprintf("%s.txt", out_path)
	if err := os.write_entire_file(tree_path, tree.buf[:]); err != nil {
		fmt.eprintfln("shot: cannot write %s: %v", tree_path, err)
	}
	if ok {
		fmt.printfln(
			"shot_ok path=%s size=%dx%d inst=%d",
			out_path,
			SHOT_W,
			SHOT_H,
			len(base.prim_slice(&state.host.prims)),
		)
	} else {
		fmt.eprintfln("shot_failed path=%s", out_path)
	}
}

studio_run_bench :: proc(instance_count: int) {
	BENCH_W :: i32(2560)
	BENCH_H :: i32(1440)
	WARMUP_FRAMES :: 20
	TIMED_FRAMES :: 60

	count := clamp(instance_count, 1, 262_144)
	cap_u32 := max(u32(count), 131_072)

	host := new(app.App)
	defer free(host)
	if !app.init(
		host,
		{width = ui.size_lp(640), height = ui.size_lp(360), title = "Bench", prim_capacity = cap_u32},
	) {
		fmt.eprintln("bench: app.init failed")
		return
	}
	defer app.shutdown(host)

	prims := make([]base.Primitive_Instance, count)
	defer delete(prims)

	cols := max(int(BENCH_W) / 24, 1)
	theme := kit.theme_make_dark()
	gfx.set_clear_color(&host.rhi, base.color_to_f32(theme.ground))
	gfx.set_text_gamma(&host.rhi, theme.text_gamma)

	for i in 0 ..< count {
		gx := f32((i % cols) * 24)
		gy := f32(((i / cols) * 14) % int(BENCH_H - 16))
		if i % 10 == 0 {
			prims[i] = base.Primitive_Instance {
				pos_px     = {gx, gy + 6},
				size_px    = {gx + 20, gy + 6},
				radii_px   = {2.0, 0, 0, 0},
				fill_color = theme.lime_line,
				kind       = .Capsule,
			}
		} else {
			prims[i] = base.Primitive_Instance {
				pos_px       = {gx, gy},
				size_px      = {20, 10},
				radii_px     = base.radii_all(3.0),
				borders_px   = base.borders_all(1.0) if (i % 4 == 0) else {},
				fill_color   = theme.isle if (i % 2 == 0) else theme.face1,
				border_color = theme.edge,
				kind         = .Rect,
			}
		}
	}

	cpu_samples: [TIMED_FRAMES]f64
	gpu_samples: [TIMED_FRAMES]f64
	gpu_count := 0

	alloc_counter.in_frame = true
	defer {alloc_counter.in_frame = false}

	total_allocs := 0
	for frame in 0 ..< (WARMUP_FRAMES + TIMED_FRAMES) {
		alloc_counter.alloc_frame_count = 0
		t0 := time.tick_now()
		gfx.submit_offscreen(&host.rhi, prims, BENCH_W, BENCH_H)
		t1 := time.tick_now()
		gpu_ms, gpu_ok := gfx.gpu_wait_last_ms(&host.rhi)

		if frame >= WARMUP_FRAMES {
			idx := frame - WARMUP_FRAMES
			cpu_samples[idx] = time.duration_milliseconds(time.tick_diff(t0, t1))
			if gpu_ok {
				gpu_samples[gpu_count] = f64(gpu_ms)
				gpu_count += 1
			}
			total_allocs += alloc_counter.alloc_frame_count
		}
	}

	slice.sort(cpu_samples[:])
	slice.sort(gpu_samples[:gpu_count])

	fmt.printfln(
		"bench inst=%d res=%dx%d frames=%d | cpu p50=%.3fms p95=%.3fms p99=%.3fms | gpu p50=%.3fms p95=%.3fms p99=%.3fms (%d samples) | frame_allocs=%d",
		count,
		BENCH_W,
		BENCH_H,
		TIMED_FRAMES,
		bench_percentile(cpu_samples[:], 0.50),
		bench_percentile(cpu_samples[:], 0.95),
		bench_percentile(cpu_samples[:], 0.99),
		bench_percentile(gpu_samples[:gpu_count], 0.50),
		bench_percentile(gpu_samples[:gpu_count], 0.95),
		bench_percentile(gpu_samples[:gpu_count], 0.99),
		gpu_count,
		total_allocs,
	)
}

main :: proc() {
	alloc_counter.backing = context.allocator
	context.allocator = mem.Allocator {
		procedure = counting_allocation_proc,
		data      = &alloc_counter,
	}

	// `--shot <out.png> [dark|light]` (also writes the box tree to <out.png>.txt), `--bench [count | canvas]`
	if len(os.args) >= 2 {
		if os.args[1] == "--shot" {
			out_path := os.args[2] if len(os.args) >= 3 else "build/shot.png"
			theme_kind := kit.Theme_Kind.Dark
			if len(os.args) >= 4 && os.args[3] == "light" {
				theme_kind = .Light
			}
			studio_run_shot(out_path, theme_kind)
			return
		} else if os.args[1] == "--bench" {
			if len(os.args) >= 3 && os.args[2] == "canvas" {
				studio_run_bench_canvas()
				return
			}
			count := 100_000
			if len(os.args) >= 3 {
				if parsed, ok := strconv.parse_int(os.args[2]); ok && parsed > 0 {
					count = parsed
				}
			}
			studio_run_bench(count)
			return
		}
	}

	startup_start_tick := time.tick_now()

	state := new(App_State)
	state.theme_kind = .Light
	state.flat_style = true
	state.dock_desc  = STUDIO_DOCK_DESC
	defer free(state)

	model_init(&state.model)
	defer model_shutdown(&state.model)

	studio_views_init(state)
	defer studio_views_shutdown(state)

	if app.init(
		&state.host,
		{
			title            = "Engineering Tools",
			theme_kind       = state.theme_kind,
			devtools         = .Always,
			debug_hud_key    = STUDIO_ACTIONS[.Devtools].keys[0].key,
			options          = {.Custom_Title_Bar, .Asks_To_Close},
			prim_capacity    = STUDIO_PRIM_COUNT_MAX,
		},
	) {
		defer app.shutdown(&state.host)
		studio_fonts_load(&state.host)

		worker_init(&state.worker, &state.host)
		defer worker_shutdown(&state.worker)

		studio_dock_init(&state.dock)
		defer kit.dock_shutdown(&state.dock)

		studio_layout_load(&state.dock)
		defer studio_layout_save(&state.dock)
		state.title_workspace = -1
		state.project.saved_revisions = project_revisions(state) // The sample data is no loss
		if len(os.args) >= 2 do studio_open(state, os.args[1]) // A double click on a project

		app.set_live_resize(&state.host, proc(host: ^app.App, user_data: rawptr) {
				state := cast(^App_State)user_data
				_    = worker_pump(&state.worker, &state.model)
				host.frame_alloc_count = alloc_counter.alloc_frame_count
				studio_build_scene(state)
			}, state)
		defer app.set_live_resize(&state.host, nil, nil)

		first_frame_done := false
		defer {alloc_counter.in_frame = false}

		for app.step(&state.host) {
			alloc_counter.alloc_frame_count = 0
			if worker_pump(&state.worker, &state.model) {
				app.request_redraw(&state.host)
			}
			if app.take_close_request(&state.host) do state.picked_action = .Exit
			picked := state.picked_action
			state.picked_action = .None
			studio_run_action(state, picked)
			studio_take_answer(state)
			studio_handle_keys(state)
			if platform.should_quit(&state.host.os) do break

			state.host.frame_alloc_count = alloc_counter.alloc_frame_count
			if app.begin_frame(&state.host) {
				studio_build_scene(state)
				app.end_frame(&state.host)
				studio_apply_commands(state)
				if state.picked_action != .None do app.request_redraw(&state.host)
				studio_update_title(state)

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

// For the taskbar and Alt+Tab.
studio_update_title :: proc(state: ^App_State) {
	if state.title_workspace == state.dock.active_workspace do return
	state.title_workspace = state.dock.active_workspace
	name := state.dock.templates[state.dock.active_workspace].name
	platform.window_set_title(&state.host.os, state.host.window, fmt.tprintf("%s — Engineering Tools", name))
}

// =================================================================================================
// Saved Layout (%LOCALAPPDATA%\haze-studio\layout.json)
// =================================================================================================

STUDIO_LAYOUT_DIR  :: "haze-studio"
STUDIO_LAYOUT_FILE :: "layout.json"

@(private = "file", require_results)
studio_layout_path :: proc() -> (dir, path: string, ok: bool) {
	base, err := os.user_data_dir(context.temp_allocator)
	if err != nil do return "", "", false
	dir  = fmt.tprintf("%s/%s", base, STUDIO_LAYOUT_DIR)
	path = fmt.tprintf("%s/%s", dir, STUDIO_LAYOUT_FILE)
	return dir, path, true
}

studio_layout_load :: proc(dock: ^kit.Dock_State) {
	_, path, has_path := studio_layout_path()
	if !has_path || !os.exists(path) do return
	raw_json, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || !kit.dock_layout_from_json(dock, raw_json) {
		fmt.eprintfln("layout: cannot use %s, starting with the built-in layouts", path)
	}
}

studio_layout_save :: proc(dock: ^kit.Dock_State) {
	dir, path, has_path := studio_layout_path()
	if !has_path do return
	_ = os.make_directory_all(dir) // A real problem shows in the write

	// Written beside the old file, then moved over it: a crash cannot leave half a layout.
	temp_path := fmt.tprintf("%s.new", path)
	if err := os.write_entire_file(temp_path, kit.dock_layout_to_json(dock)); err != nil {
		fmt.eprintfln("layout: cannot write %s: %v", temp_path, err)
		return
	}
	if err := os.rename(temp_path, path); err != nil {
		fmt.eprintfln("layout: cannot replace %s: %v", path, err)
	}
}
