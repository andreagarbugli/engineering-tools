package main

import "core:fmt"
import "core:time"

// =================================================================================================
// Primitive Types & Frame Buffer
// =================================================================================================

PRIM_COUNT_INTERACTIVE_MAX :: 16_384
PRIM_COUNT_BENCH_MAX       :: 131_072

PRIM_KIND_RECT    :: 0
PRIM_KIND_CAPSULE :: 1
PRIM_KIND_GLYPH   :: 2

PRIM_FLAG_HATCH :: 1 << 8

Color_Rgba8_Packed :: distinct u32

Primitive_Instance :: struct {
    pos_px:           [2]f32,
    size_px:          [2]f32,
    radii_px:         [4]f32,             // (TL, TR, BR, BL) 16-byte aligned
    borders_px:       [4]f32,             // (Top, Right, Bottom, Left) 16-byte aligned
    clip_px:          [4]f32,             // (min_x, min_y, max_x, max_y; 0 = unclipped)
    uv_rect:          [4]f32,
    shadow_offset_px: [2]f32,             // 8-byte aligned
    shadow_blur_px:   f32,
    grad_stop:        f32,                // (0 = solid, >= 1 -> 2-stop, 0<t<1 -> 3-stop)
    fill_color:       Color_Rgba8_Packed,
    fill_color_mid:   Color_Rgba8_Packed,
    fill_color_end:   Color_Rgba8_Packed,
    border_color:     Color_Rgba8_Packed,
    shadow_color:     Color_Rgba8_Packed,
    inset_color:      Color_Rgba8_Packed,
    inset_px:         f32,
    kind_flags:       u32,
}
#assert(size_of(Primitive_Instance) == 128)
#assert(size_of(Primitive_Instance) % 16 == 0)

frame_primitives:       []Primitive_Instance
frame_primitives_count: u32

// =================================================================================================
// Color & Geometry Helpers
// =================================================================================================

rgba8 :: proc(r, g, b, a: u8) -> Color_Rgba8_Packed {
    color_packed := cast(Color_Rgba8_Packed)(u32(r) | (u32(g) << 8) | (u32(b) << 16) | (u32(a) << 24))
    return color_packed
}

hex_rgba :: proc(rgb: u32, a: u8 = 255) -> Color_Rgba8_Packed {
    r := cast(u8)((rgb >> 16) & 0xFF)
    g := cast(u8)((rgb >> 8) & 0xFF)
    b := cast(u8)(rgb & 0xFF)
    color := rgba8(r, g, b, a)
    return color
}

color_with_alpha :: proc(c: Color_Rgba8_Packed, a: u8) -> Color_Rgba8_Packed {
    return Color_Rgba8_Packed((u32(c) & 0x00FF_FFFF) | (u32(a) << 24))
}

radii_all   :: proc(r: f32) -> [4]f32 { return { r, r, r, r } }
borders_all :: proc(b: f32) -> [4]f32 { return { b, b, b, b } }

push_primitive :: proc(p: Primitive_Instance) {
    assert(int(frame_primitives_count) < len(frame_primitives))
    frame_primitives[frame_primitives_count] = p
    frame_primitives_count += 1
}

// =================================================================================================
// Test & Bench Scenes
// =================================================================================================

app_sync_theme :: proc(app: ^App_State) {
    t := theme_make_dark() if app.theme_kind == .Dark else theme_make_light()
    if app.flat_style {
        theme_apply_flat(&t)
    }
    app.theme      = t
    clear_color    = t.ground_f32
    rhi_text_gamma = t.text_gamma
}

// Dynamic field rule callback for the sample Inspector view (proves hybrid reflection + live rules).
@(private = "file")
demo_stream_field_rule :: proc(user_data: rawptr, field_name: string) -> Kit_Field_Rule {
    stream := cast(^TSN_Stream_Demo)user_data
    rule: Kit_Field_Rule

    // Live dynamic constraint: max jitter cannot exceed half the current cycle period!
    if field_name == "jitter_ms" {
        rule.min_f64   = 0.001
        rule.max_f64   = max(f64(stream.period_us) * 0.0005, 0.001)
        rule.has_range = true
    }

    // Dynamic read-only state: disabling schedule locks all timing parameters except name & enabled.
    if !stream.enabled && field_name != "name" && field_name != "enabled" {
        rule.read_only = true
    }

    return rule
}

// App-level view dispatcher passed to the 100% generic `kit_dock_workspace`.
@(private = "file")
demo_draw_dock_view :: proc(user_data: rawptr, k: UI_Kit, view_id: string, group_idx: i32) -> (handled: bool, changed: bool) {
    _ = group_idx
    app := cast(^App_State)user_data
    if view_id == "props" {
        kit_heading(k, "Stream Properties", 13.0)
        kit_mono(k, "Hybrid Reflection + Dynamic Rules  ·  Scrollable", .Dim, 11.0)
        if kit_inspect_struct(k, &app.sample_stream, "stream", demo_stream_field_rule, &app.sample_stream) {
            changed = true
        }
        return true, changed
    }
    return false, false
}

build_demo_scene :: proc(app: ^App_State) {
    frame_primitives_count = 0
    app_sync_theme(app)

    k     := kit_make(&app.ui, &app.theme)
    ui    := k.ui
    t     := k.theme
    scale := ui.dpi_scale

    TOPBAR_H_PX    :: f32(36)
    STATUSBAR_H_PX :: f32(24)

    // 1. Title / workspace bar (matches spec/sketch/index.html .title + .ws)
    if ui_row(ui, { id = "topbar", width = ui_grow(), height = ui_px(TOPBAR_H_PX), pad_px = { 10, 0 }, gap_px = 10, cross_align = .Center }) {
        kit_mono(k, "haze", .Primary, 13.0)

        // Sunken workspace switcher well with all 9 templates from assets/workspaces.json
        ws_well_style := style_well(t)
        ws_well_style.radii_px = radii_all(7)
        if ui_row(ui, { id = "ws_well", pad_px = { 2, 2 }, gap_px = 2, cross_align = .Center, style = ws_well_style }) {
            for wi in 0 ..< app.dock.template_count {
                ws := &app.dock.templates[wi]
                if kit_workspace_tab(k, ws.name, wi == app.dock.active_workspace).clicked {
                    dock_select_workspace(&app.dock, wi)
                    app.os.needs_redraw = true
                }
            }
        }

        ui_spacer(ui)
        if kit_button(k, "Reset###ws_reset").clicked {
            dock_select_workspace(&app.dock, app.dock.active_workspace)
            app.os.needs_redraw = true
        }
        if kit_switch(k, "Compass###drop_mode", &app.compass_drop).clicked {
            app.os.needs_redraw = true
        }
        if kit_switch(k, "Flat###flat_sw", &app.flat_style).clicked {
            app.os.needs_redraw = true
        }
        if kit_button(k, "Light###theme" if app.theme_kind == .Dark else "Dark###theme").clicked {
            app.theme_kind      = .Light if app.theme_kind == .Dark else .Dark
            app.os.needs_redraw = true
        }
    }

    // 2. Solve headless Dock_Tree into exact viewport bounds and render every docked group
    gap_phys_px := t.gap_px * scale
    dock_top_px := TOPBAR_H_PX * scale
    dock_bot_px := STATUSBAR_H_PX * scale
    dock_bounds := UI_Rect{
        x_px      = gap_phys_px,
        y_px      = dock_top_px,
        width_px  = max(ui.viewport_size_px.x - gap_phys_px * 2, 0),
        height_px = max(ui.viewport_size_px.y - dock_top_px - dock_bot_px - gap_phys_px, 0),
    }
    // Reserve flow space for the dock area so the bottom status bar sits at the bottom edge.
    ui_spacer(ui)

    drop_mode := Dock_Drop_Mode.Compass if app.compass_drop else Dock_Drop_Mode.Hybrid
    if kit_dock_workspace(k, &app.dock, dock_bounds, gap_phys_px, drop_mode, demo_draw_dock_view, app) {
        app.os.needs_redraw = true
    }

    // 3. Bottom status bar
    if ui_row(ui, { id = "status", width = ui_grow(), height = ui_px(STATUSBAR_H_PX), pad_px = { 12, 0 }, gap_px = 16, cross_align = .Center }) {
        ws_name := app.dock.templates[app.dock.active_workspace].name
        kit_label(k, fmt.tprintf("Workspace: %s", ws_name), .Secondary)
        kit_mono(k, fmt.tprintf("Splitters: %d", app.dock.active_tree.splitter_count))
        ui_spacer(ui)
        kit_mono(k, fmt.tprintf("Boxes: %d", ui.box_count))
    }

    if app.show_hud {
        hud_w := 340.0 * scale
        hud_h := 28.0 * scale
        hud_rect := UI_Rect{
            x_px      = ui.viewport_size_px.x - hud_w - 12.0 * scale,
            y_px      = ui.viewport_size_px.y - STATUSBAR_H_PX * scale - hud_h - 8.0 * scale,
            width_px  = hud_w,
            height_px = hud_h,
        }
        hud_style := UI_Box_Style{
            fill_color       = t.menu,
            border_color     = t.menu_edge,
            borders_px       = borders_all(1),
            radii_px         = radii_all(6),
            shadow_color     = t.pop_shadow,
            shadow_offset_px = { 0, 6 },
            shadow_blur_px   = 16,
        }
        if ui_floating_col(ui, { id = "perf_hud", floating_rect = hud_rect, pad_px = { 10, 6 }, style = hud_style }) {
            hud_text := fmt.tprintf(
                "cpu %.2fms · draws %d · inst %d · zoom %.0f%% · allocs %d",
                time.duration_milliseconds(app.cpu_last_duration),
                frame_draw_count, frame_instance_count,
                app.ui_zoom * 100.0, alloc_counter.alloc_frame_count,
            )
            kit_mono(k, hud_text, .Primary, 11.0)
        }
    }
}
