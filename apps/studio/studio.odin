package main

import "core:fmt"
import "core:time"

import fw "../../framework"

// =================================================================================================
// Engineering Studio Scene (Workspace Assets, Domain Demo Structs, View Dispatch, & Perf HUD)
// =================================================================================================

STUDIO_VIEWS_JSON      :: #load("assets/views.json")
STUDIO_WORKSPACES_JSON :: #load("assets/workspaces.json")

@(rodata)
STUDIO_WORKSPACE_ORDER := [?]string{
    "Design",
    "Network",
    "Timing",
    "Node",
    "Commission",
    "Deploy",
    "Script",
    "Automation",
    "Runs",
}

TSN_Shaper_Kind :: enum u8 {
    Strict_Priority,
    TAS_802_1Qbv,
    CBS_802_1Qav,
    ATS_802_1Qcr,
}

TSN_Stream_Name_Buf :: struct {
    data: [64]u8,
    len:  int,
}

TSN_Stream_Demo :: struct {
    name:            TSN_Stream_Name_Buf `ui:"Stream Name"`,
    period_us:       u32                 `ui:"Cycle Period,us,min=10,max=1000000"`,
    max_frame_bytes: u32                 `ui:"Max Frame,B,min=64,max=1522"`,
    pcp:             u32                 `ui:"Priority (PCP),min=0,max=7"`,
    jitter_ms:       f32                 `ui:"Max Jitter,ms,min=0.001,max=10.0"`,
    shaper:          TSN_Shaper_Kind     `ui:"Traffic Shaper"`,
    enabled:         bool                `ui:"Schedule Enabled"`,
}

studio_init_sample_stream :: proc(stream: ^TSN_Stream_Demo) {
    default_name := "PLC_Axis_01_Cyclic"
    copy(stream.name.data[:], default_name)
    stream.name.len        = len(default_name)
    stream.period_us       = 1000
    stream.max_frame_bytes = 256
    stream.pcp             = 6
    stream.jitter_ms       = 0.025
    stream.shaper          = .TAS_802_1Qbv
    stream.enabled         = true
}

studio_sync_theme :: proc(app: ^App_State) {
    t := fw.theme_make_dark() if app.theme_kind == .Dark else fw.theme_make_light()
    if app.flat_style {
        fw.theme_apply_flat(&t)
    }
    app.theme = t
    fw.rhi_set_clear_color(t.ground_f32)
    fw.rhi_set_text_gamma(t.text_gamma)
}

// Dynamic field rule callback for the Inspector view (hybrid reflection + live constraints).
@(private = "file")
studio_stream_field_rule :: proc(user_data: rawptr, field_name: string) -> fw.Kit_Field_Rule {
    stream := cast(^TSN_Stream_Demo)user_data
    rule: fw.Kit_Field_Rule

    // Live dynamic constraint: max jitter cannot exceed half the current cycle period.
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

// App-level view dispatcher passed to the 100% generic `fw.kit_dock_workspace`.
@(private = "file")
studio_draw_dock_view :: proc(user_data: rawptr, k: fw.UI_Kit, view_id: string, group_idx: i32) -> (handled: bool, changed: bool) {
    _ = group_idx
    app := cast(^App_State)user_data
    if view_id == "props" {
        fw.kit_heading(k, "Stream Properties", 13.0)
        fw.kit_mono(k, "Hybrid Reflection + Dynamic Rules  ·  Scrollable", .Dim, 11.0)
        if fw.kit_inspect_struct(k, &app.sample_stream, "stream", studio_stream_field_rule, &app.sample_stream) {
            changed = true
        }
        return true, changed
    }
    return false, false
}

studio_build_scene :: proc(app: ^App_State) {
    fw.prim_reset()
    studio_sync_theme(app)

    k     := fw.kit_make(&app.ui, &app.theme)
    ui    := k.ui
    t     := k.theme
    scale := ui.dpi_scale

    TOPBAR_H_PX    :: f32(36)
    STATUSBAR_H_PX :: f32(24)

    // 1. Title / workspace bar
    if fw.ui_row(ui, { id = "topbar", width = fw.ui_grow(), height = fw.ui_px(TOPBAR_H_PX), pad_px = { 10, 0 }, gap_px = 10, cross_align = .Center }) {
        fw.kit_mono(k, "haze", .Primary, 13.0)

        ws_well_style := fw.style_well(t)
        ws_well_style.radii_px = fw.radii_all(7)
        if fw.ui_row(ui, { id = "ws_well", pad_px = { 2, 2 }, gap_px = 2, cross_align = .Center, style = ws_well_style }) {
            for wi in 0 ..< app.dock.template_count {
                ws := &app.dock.templates[wi]
                if fw.kit_workspace_tab(k, ws.name, wi == app.dock.active_workspace).clicked {
                    fw.dock_select_workspace(&app.dock, wi)
                    app.os.needs_redraw = true
                }
            }
        }

        fw.ui_spacer(ui)
        if fw.kit_button(k, "Reset###ws_reset").clicked {
            fw.dock_select_workspace(&app.dock, app.dock.active_workspace)
            app.os.needs_redraw = true
        }
        if fw.kit_switch(k, "Flat###flat_sw", &app.flat_style).clicked {
            app.os.needs_redraw = true
        }
        if fw.kit_button(k, "Light###theme" if app.theme_kind == .Dark else "Dark###theme").clicked {
            app.theme_kind      = .Light if app.theme_kind == .Dark else .Dark
            app.os.needs_redraw = true
        }
    }

    // 2. Solve headless Dock_Tree into exact viewport bounds and render every docked group
    gap_phys_px := t.gap_px * scale
    dock_top_px := TOPBAR_H_PX * scale
    dock_bot_px := STATUSBAR_H_PX * scale
    dock_bounds := fw.UI_Rect{
        x_px      = gap_phys_px,
        y_px      = dock_top_px,
        width_px  = max(ui.viewport_size_px.x - gap_phys_px * 2, 0),
        height_px = max(ui.viewport_size_px.y - dock_top_px - dock_bot_px - gap_phys_px, 0),
    }
    fw.ui_spacer(ui)

    if fw.kit_dock_workspace(k, &app.dock, dock_bounds, gap_phys_px, studio_draw_dock_view, app) {
        app.os.needs_redraw = true
    }

    // 3. Bottom status bar
    if fw.ui_row(ui, { id = "status", width = fw.ui_grow(), height = fw.ui_px(STATUSBAR_H_PX), pad_px = { 12, 0 }, gap_px = 16, cross_align = .Center }) {
        ws_name := app.dock.templates[app.dock.active_workspace].name
        fw.kit_label(k, fmt.tprintf("Workspace: %s", ws_name), .Secondary)
        fw.kit_mono(k, fmt.tprintf("Splitters: %d", app.dock.active_tree.splitter_count))
        fw.ui_spacer(ui)
        fw.kit_mono(k, fmt.tprintf("Boxes: %d", ui.box_count))
    }

    // 4. Optional floating performance HUD (toggled with F3)
    if app.show_hud {
        draws, instances := fw.rhi_frame_stats()
        hud_w := 340.0 * scale
        hud_h := 28.0 * scale
        hud_rect := fw.UI_Rect{
            x_px      = ui.viewport_size_px.x - hud_w - 12.0 * scale,
            y_px      = ui.viewport_size_px.y - STATUSBAR_H_PX * scale - hud_h - 8.0 * scale,
            width_px  = hud_w,
            height_px = hud_h,
        }
        hud_style := fw.UI_Box_Style{
            fill_color       = t.menu,
            border_color     = t.menu_edge,
            borders_px       = fw.borders_all(1),
            radii_px         = fw.radii_all(6),
            shadow_color     = t.pop_shadow,
            shadow_offset_px = { 0, 6 },
            shadow_blur_px   = 16,
        }
        if fw.ui_floating_col(ui, { id = "perf_hud", floating_rect = hud_rect, pad_px = { 10, 6 }, style = hud_style }) {
            hud_text := fmt.tprintf(
                "cpu %.2fms · draws %d · inst %d · zoom %.0f%% · allocs %d",
                time.duration_milliseconds(app.cpu_last_duration),
                draws, instances,
                app.ui_zoom * 100.0, alloc_counter.alloc_frame_count,
            )
            fw.kit_mono(k, hud_text, .Primary, 11.0)
        }
    }
}
