package main

import "core:fmt"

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

build_demo_scene :: proc(app: ^App_State) {
    frame_primitives_count = 0
    app_sync_theme(app)

    ui := &app.ui
    t  := &app.theme

    // Top bar
    {
        ui_row(ui, "topbar", width = ui_grow(), height = ui_px(36), pad = { 10, 0 }, gap = 8, cross_align = .Center)
        widget_label(ui, t, "haze-studio", font_size_px = 13.0, font = .Sans_600)
        ui_spacer(ui)
        if widget_button(ui, t, "Tactile###style" if app.flat_style else "Flat###style").clicked {
            app.flat_style      = !app.flat_style
            app.os.needs_redraw = true
        }
        if widget_button(ui, t, "Light###theme" if app.theme_kind == .Dark else "Dark###theme").clicked {
            app.theme_kind      = .Light if app.theme_kind == .Dark else .Dark
            app.os.needs_redraw = true
        }
    }

    // Workspace: sidebar island + main sheet
    {
        ui_row(ui, "workspace", width = ui_grow(), height = ui_grow(), pad = { t.gap_px, 0 }, gap = t.gap_px)

        {
            ui_col(ui, "sidebar", width = ui_px(220), height = ui_grow(), pad = { 12, 10 }, gap = 6, style = style_island(t), clip = true)
            widget_label(ui, t, "Streams", font_size_px = 12.5, font = .Sans_600)
            widget_label(ui, t, "s1  100 · 6  2 ms", font_size_px = 11.5, tone = .Accent, font = .Mono_500)
            widget_label(ui, t, "s2  300 · 0  -", font_size_px = 11.5, tone = .Secondary, font = .Mono_400)
        }

        {
            ui_col(ui, "document", width = ui_grow(), height = ui_grow(), pad = { 16, 14 }, gap = 10, style = style_sheet(t), clip = true)
            widget_label(ui, t, "Generic UI_Box_Style + Widget Kit", font_size_px = 14.0, font = .Sans_600)

            {
                ui_row(ui, "well", width = ui_grow(), pad = { 10, 6 }, gap = 14, cross_align = .Center, style = style_well(t))
                widget_label(ui, t, fmt.tprintf("Clicks: %d", app.click_count), font_size_px = 12.0, tone = .Accent, font = .Mono_500)
                widget_label(ui, t, fmt.tprintf("Boxes: %d", ui.box_count), font_size_px = 11.5, tone = .Dim, font = .Mono_400)
            }

            {
                ui_row(ui, "actions", width = ui_grow(), gap = 8, cross_align = .Center)
                if widget_button(ui, t, "Count +1###count").clicked {
                    app.click_count    += 1
                    app.os.needs_redraw = true
                }
                ui_spacer(ui)
                if widget_button(ui, t, "Reset###reset", primary = true).clicked {
                    app.click_count     = 0
                    app.os.needs_redraw = true
                }
            }
        }
    }

    // Bottom status bar
    {
        ui_row(ui, "status", width = ui_grow(), height = ui_px(24), pad = { 10, 0 }, cross_align = .Center)
        widget_label(ui, t, "Ready", font_size_px = 11.5, tone = .Dim)
    }
}
