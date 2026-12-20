package main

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

studio_sync_theme :: proc(app: ^App_State) {
    t := fw.theme_make_dark() if app.theme_kind == .Dark else fw.theme_make_light()
    if app.flat_style {
        fw.theme_apply_flat(&t)
    }
    app.host.theme = t
}

studio_apply_commands :: proc(app: ^App_State) {
    if app.cmds.count == 0 do return
    now_ms := model_now_ms(&app.model)
    for i in u32(0) ..< app.cmds.count {
        _ = model_apply_command(&app.model, app.cmds.items[i], now_ms)
    }
    app.cmds.count = 0
    fw.app_request_redraw(&app.host)
}

// Dynamic field rule callback for the Inspector view (hybrid reflection + live constraints).
@(private = "file")
studio_stream_field_rule :: proc(user_data: rawptr, field_name: string) -> fw.Kit_Field_Rule {
    stream := cast(^TSN_Stream)user_data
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

@(private = "file")
studio_draw_dock_view :: proc(user_data: rawptr, k: fw.UI_Kit, view_id: string, group_idx: i32) -> (handled: bool, changed: bool) {
    _ = group_idx
    app := cast(^App_State)user_data

    switch view_id {
    case "props":
        fw.kit_heading(k, "Stream Properties", 13.0)
        if fw.kit_row(k, { id = "props_bar", width = fw.size_grow(), gap_px = 4, cross_align = .Center }) {
            if fw.kit_button(k, "Undo###cmd_undo", { size = .Sm, disabled = !undo_tree_can_undo(&app.model.history) }).clicked {
                cmd_push(&app.cmds, Cmd_Undo{})
            }
            if fw.kit_button(k, "Redo###cmd_redo", { size = .Sm, disabled = !undo_tree_can_redo(&app.model.history) }).clicked {
                cmd_push(&app.cmds, Cmd_Redo{})
            }
            fw.kit_spacer(k)
            if fw.kit_button(k, "+ Add###cmd_add", { size = .Sm }).clicked {
                new_stream := TSN_Stream{
                    name            = fw.text_buf_make(64, "New_Cyclic_Stream"),
                    period_us       = 1000,
                    max_frame_bytes = 256,
                    pcp             = 6,
                    jitter_ms       = 0.025,
                    shaper          = .TAS_802_1Qbv,
                    enabled         = true,
                }
                cmd_push(&app.cmds, Cmd_Add_Stream{ initial = new_stream })
            }
            if fw.kit_button(k, "Del###cmd_del", { variant = .Danger, size = .Sm, disabled = app.model.active_count == 0 }).clicked {
                cmd_push(&app.cmds, Cmd_Delete_Stream{ id = app.model.selected_stream })
            }
        }

        if cur := model_get_stream(&app.model, app.model.selected_stream); cur != nil {
            sub := k
            sub.font         = .Mono_400
            sub.font_size_px = 11.0
            fw.kit_paragraph_f(
                sub,
                "Stream #%d (gen %d)  ·  rev %d  ·  commits %d",
                app.model.selected_stream.index, app.model.selected_stream.gen,
                app.model.revision, app.model.history.count - 1,
                tone = .Dim,
            )

            // Copy to local stack struct -> zero-refactor pure command funnel!
            edited := cur^
            if fw.kit_inspect_struct(k, &edited, "stream", studio_stream_field_rule, &edited) {
                cmd_push(&app.cmds, Cmd_Update_Stream{
                    id     = app.model.selected_stream,
                    before = cur^,
                    after  = edited,
                })
                changed = true
            }
        } else {
            fw.kit_label(k, "No stream selected.", .Dim)
        }
        return true, changed

    case "checks":
        fw.kit_heading(k, "Live TSN Validation", 13.0)
        if !app.worker.has_report {
            fw.kit_mono(k, "Running background checks...", .Dim, 11.5)
            return true, false
        }

        rep := &app.worker.latest_report
        sub := k
        sub.font         = .Mono_400
        sub.font_size_px = 11.0
        fw.kit_paragraph_f(
            sub,
            "1G Util: %.1f%%  ·  Pass %d  ·  Warn %d  ·  Fail %d  ·  %.2fms",
            rep.utilization_pct, rep.pass_count, rep.warn_count, rep.fail_count, rep.compute_ms,
            tone = .Primary if rep.fail_count == 0 else .Accent,
        )

        if rep.diag_count == 0 {
            fw.kit_label(k, "All enabled streams pass timing checks.", .Secondary)
        } else {
            for i in u32(0) ..< rep.diag_count {
                d := &rep.diags[i]
                prefix := "[ERR] " if d.severity == .Error else "[WRN] "
                variant: fw.Kit_Button_Variant = .Danger if d.severity == .Error else .Ghost
                if fw.kit_button_f(
                    k,
                    "%s%s###diag_%d", prefix, fw.text_buf_str(&d.message), i,
                    desc = { variant = variant, size = .Sm, width = fw.size_grow(), align_left = true },
                ).clicked {
                    cmd_push(&app.cmds, Cmd_Select_Stream{ id = d.stream })
                    changed = true
                }
            }
        }
        return true, changed
    }

    return false, false
}

studio_build_scene :: proc(app: ^App_State) {
    studio_sync_theme(app)

    k     := fw.app_kit(&app.host)
    ui    := k.ui
    t     := k.theme
    scale := ui.dpi_scale

    TOPBAR_H_PX    :: f32(36)
    STATUSBAR_H_PX :: f32(24)

    // 1. Title / workspace bar
    if fw.kit_row(k, { id = "topbar", width = fw.size_grow(), height = fw.size_px(TOPBAR_H_PX), pad_px = { 10, 0 }, gap_px = 10, cross_align = .Center }) {
        fw.kit_mono(k, "haze", .Primary, 13.0)

        ws_well_style := fw.style_well(t)
        ws_well_style.radii_px = fw.radii_all(7)
        if fw.kit_row(k, { id = "ws_well", pad_px = { 2, 2 }, gap_px = 2, cross_align = .Center, style = ws_well_style }) {
            for wi in 0 ..< app.dock.template_count {
                ws := &app.dock.templates[wi]
                if fw.kit_workspace_tab(k, ws.name, wi == app.dock.active_workspace).clicked {
                    fw.dock_select_workspace(&app.dock, wi)
                }
            }
        }

        fw.kit_spacer(k)
        if fw.kit_button(k, "Reset###ws_reset").clicked {
            fw.dock_select_workspace(&app.dock, app.dock.active_workspace)
        }
        fw.kit_switch(k, "Flat###flat_sw", &app.flat_style)
        if fw.kit_button(k, "Light###theme" if app.theme_kind == .Dark else "Dark###theme").clicked {
            app.theme_kind = .Light if app.theme_kind == .Dark else .Dark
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
    fw.kit_spacer(k)

    fw.kit_dock_workspace(k, &app.dock, dock_bounds, gap_phys_px, studio_draw_dock_view, app)

    // 3. Bottom status bar
    if fw.kit_row(k, { id = "status", width = fw.size_grow(), height = fw.size_px(STATUSBAR_H_PX), pad_px = { 12, 0 }, gap_px = 16, cross_align = .Center }) {
        ws_name := app.dock.templates[app.dock.active_workspace].name
        fw.kit_label_f(k, "Workspace: %s", ws_name, tone = .Secondary)
        fw.kit_mono_f(k, "Splitters: %d", app.dock.active_tree.splitter_count)
        fw.kit_spacer(k)
        fw.kit_mono_f(k, "Boxes: %d", ui.box_count)
    }

    // 4. Optional floating performance HUD (toggled with F3)
    if app.show_hud {
        draws, instances := fw.rhi_frame_stats(&app.host.rhi)
        gpu_ms           := fw.rhi_gpu_last_ms(&app.host.rhi)
        hud_w := 410.0 * scale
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
        if fw.ui_overlay(ui, { id = "perf_hud", floating_rect = hud_rect, pad_px = { 10, 6 }, style = hud_style }) {
            fw.kit_mono_f(
                k,
                "cpu %.2fms · gpu %.2fms · draws %d · inst %d · zoom %.0f%% · allocs %d",
                time.duration_milliseconds(app.host.cpu_last_duration),
                gpu_ms,
                draws, instances,
                app.host.ui_zoom * 100.0, alloc_counter.alloc_frame_count,
                tone = .Primary,
                size_px = 11.0,
            )
        }
    }
}
