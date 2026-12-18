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
    theme := theme_make_dark() if app.theme_kind == .Dark else theme_make_light()
    if app.flat_style {
        theme_apply_flat(&theme)
    }
    app.ui.theme   = theme
    clear_color    = theme.ground_f32
    rhi_text_gamma = theme.text_gamma
}

build_demo_scene :: proc(app: ^App_State) {
    frame_primitives_count = 0
    app_sync_theme(app)

    ui := &app.ui

    // Top bar (fixed height, full width, spacer pushes controls right)
    {
        ui_row(ui, "topbar", width = ui_grow(), height = ui_px(36), pad = { 10, 0 }, gap = 8, cross_align = .Center)
        ui_label(ui, "haze-studio", font_size_px = 13.0, tone = .Primary, font = .Sans_600)
        ui_label(ui, "pilot-festo-sew  r5", font_size_px = 11.5, tone = .Dim, font = .Mono_400)
        ui_spacer(ui)

        style_label := "Tactile###style" if app.flat_style else "Flat###style"
        if ui_button(ui, style_label).clicked {
            app.flat_style      = !app.flat_style
            app.os.needs_redraw = true
        }
        theme_label := "Light###theme" if app.theme_kind == .Dark else "Dark###theme"
        if ui_button(ui, theme_label).clicked {
            app.theme_kind      = .Light if app.theme_kind == .Dark else .Dark
            app.os.needs_redraw = true
        }
        if ui_button(ui, "Reset###reset_top", style = .Primary).clicked {
            app.click_count     = 0
            app.os.needs_redraw = true
        }
    }

    // Main workspace row: fixed 240 px sidebar island + growing document sheet
    {
        ui_row(ui, "workspace", width = ui_grow(), height = ui_grow(), pad = { ui.theme.gap_px, 0 }, gap = ui.theme.gap_px)

        // Left tool island (stub project & stream list)
        {
            ui_col(ui, "sidebar", width = ui_px(240), height = ui_grow(), pad = { 12, 10 }, gap = 6, surface = .Island, clip = true)
            ui_label(ui, "Project", font_size_px = 12.5, tone = .Primary, font = .Sans_600)
            ui_label(ui, "Devices", font_size_px = 11.5, tone = .Dim, font = .Sans_500)
            ui_label(ui, "  edge-automazione", font_size_px = 12.0, tone = .Secondary)
            ui_label(ui, "  relyTsnBridge", font_size_px = 12.0, tone = .Secondary)
            ui_label(ui, "  festo-cell", font_size_px = 12.0, tone = .Secondary)
            ui_label(ui, "Streams", font_size_px = 11.5, tone = .Dim, font = .Sans_500)
            ui_label(ui, "  s1   100 · 6   2 ms", font_size_px = 11.5, tone = .Accent, font = .Mono_500)
            ui_label(ui, "  s2   300 · 0   -", font_size_px = 11.5, tone = .Secondary, font = .Mono_400)
        }

        // Right main document sheet
        {
            ui_col(ui, "document", width = ui_grow(), height = ui_grow(), pad = { 16, 14 }, gap = 10, surface = .Sheet, clip = true)
            ui_label(ui, "Theme Tokens + IBM Plex Sans & Mono", font_size_px = 15.0, tone = .Primary, font = .Sans_600)
            ui_label(ui, "Try Flat / Tactile and Dark / Light above — driven purely by UI_Theme data.", font_size_px = 12.5, tone = .Secondary)

            // Sunken value well (numbers in IBM Plex Mono)
            {
                ui_row(ui, "status_well", width = ui_grow(), pad = { 10, 6 }, gap = 16, cross_align = .Center, surface = .Well)
                ui_label(ui, fmt.tprintf("Clicks: %d", app.click_count), font_size_px = 12.0, tone = .Accent, font = .Mono_500)
                ui_label(ui, fmt.tprintf("Theme: %s (%s)", app.theme_kind == .Dark ? "Dark" : "Light", app.flat_style ? "Flat" : "Tactile"), font_size_px = 11.5, tone = .Secondary, font = .Mono_400)
                ui_label(ui, fmt.tprintf("Boxes: %d", ui.box_count), font_size_px = 11.5, tone = .Dim, font = .Mono_400)
            }

            // Button bar using ui_spacer to push primary action right
            {
                ui_row(ui, "action_bar", width = ui_grow(), gap = 8, cross_align = .Center)
                if ui_button(ui, "Count +1###count").clicked {
                    app.click_count    += 1
                    app.os.needs_redraw = true
                }
                if ui_button(ui, "Count +10###count10").clicked {
                    app.click_count    += 10
                    app.os.needs_redraw = true
                }
                ui_spacer(ui)
                if ui_button(ui, "Reset###reset_doc", style = .Primary).clicked {
                    app.click_count     = 0
                    app.os.needs_redraw = true
                }
            }
        }
    }

    // Bottom status bar (24 px high)
    {
        ui_row(ui, "statusbar", width = ui_grow(), height = ui_px(24), pad = { 10, 0 }, gap = 16, cross_align = .Center)
        ui_label(ui, "ops-1 watching", font_size_px = 11.5, tone = .Dim)
        ui_label(ui, "Selected: s1 stream", font_size_px = 11.5, tone = .Secondary)
        ui_spacer(ui)
        ui_label(ui, "Sans 400/500/600 + Mono 400/500/600", font_size_px = 11.0, tone = .Dim, font = .Mono_400)
    }
}
