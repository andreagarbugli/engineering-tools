package framework

import "core:fmt"
import "core:math"
import "core:reflect"
import "core:strings"
import "base"
import "platform"
import "gfx"
import "ui"

// =================================================================================================
// DevTools: docked to the right edge, with the box tree and the selected box or system facts.
// Built at the end of the app's own frame, so it reads the boxes in place. Their rects are last frame's.
// =================================================================================================

DEVTOOLS_WIDTH_DEFAULT_LP :: f32(340.0)
DEVTOOLS_WIDTH_MIN_LP     :: f32(280.0)
DEVTOOLS_APP_MIN_LP       :: f32(360.0) // Less left for the app: the small HUD shows instead
DEVTOOLS_DETAILS_H_LP     :: f32(172.0)
DEVTOOLS_ROW_H_LP         :: f32(20.0)
DEVTOOLS_GRIP_W_LP        :: f32(5.0)
DEVTOOLS_FACT_LABEL_LP    :: f32(58.0)
DEVTOOLS_REVEAL_ROWS      :: 3   // Kept visible around a picked row
DEVTOOLS_OPEN_DEPTH       :: 1
DEVTOOLS_FLIPPED_CAPACITY :: 128 // Rows folded or unfolded by hand

Devtools_State :: struct {
    theme:         UI_Theme,
    floating:      bool,
    picking:       bool, // The next click selects a box
    reveal:        bool, // Scroll to the selected row
    owns_names:    bool, // Names were off before the panel
    width_lp:      f32,  // 0 -> default
    width_px:      f32,  // 0 = not docked
    grip_id:       base.Id,
    grab_px:       f32,
    selected_id:   base.Id,
    hovered_id:    base.Id,
    flipped:       [DEVTOOLS_FLIPPED_CAPACITY]base.Id,
    flipped_count: int,
}

// Fixed colours: the panel stays readable while the app's theme is being edited.
@(private = "file", require_results)
devtools_theme_make :: proc() -> UI_Theme {
    theme := theme_make_dark()
    theme.isle       = base.hex_rgba(0x1b2532)
    theme.menu       = base.hex_rgba(0x1b2532)
    theme.edge       = base.hex_rgba(0x3a5270)
    theme.menu_edge  = base.hex_rgba(0x3a5270)
    theme.edge2      = base.hex_rgba(0x3a5270)
    theme.hair       = base.hex_rgba(0x2b3a4d)
    theme.lit        = base.hex_rgba(0x54749b)
    theme.ink        = base.hex_rgba(0xe6edf5)
    theme.ink2       = base.hex_rgba(0xb9c7d6)
    theme.dim        = base.hex_rgba(0x93a5b8)
    theme.well       = base.hex_rgba(0x131b25)
    theme.sel1       = base.hex_rgba(0x2a4058)
    theme.face2      = base.hex_rgba(0x2a4058)
    theme.hover      = base.hex_rgba(0x233243)
    theme.menu_hover = base.hex_rgba(0x2a3b4f)
    theme.bar        = base.hex_rgba(0x54749b)
    theme.lime       = base.hex_rgba(0x6cb2ff)
    theme.lime_line  = base.hex_rgba(0x6cb2ff)
    theme.ok         = base.hex_rgba(0x5fd0b4)
    theme_derive_controls(&theme)
    return theme
}

// Runs before ui.begin_frame. Returns the width the app does not get.
@(private)
devtools_begin_frame :: proc(app: ^App, client_width_px: i32, scale: f32) -> i32 {
    dt := &app.devtools
    ctx := &app.ui
    client_w_px := f32(client_width_px)
    room_lp     := client_w_px / scale - DEVTOOLS_APP_MIN_LP
    docked      := app.debug_hud.open && !dt.floating && room_lp >= DEVTOOLS_WIDTH_MIN_LP

    if dt.width_lp == 0 {
        dt.width_lp = DEVTOOLS_WIDTH_DEFAULT_LP
        dt.theme    = devtools_theme_make()
    }
    dt.width_px = 0
    if docked {
        // Read here and not when the panel is built, so the edge stays under the mouse.
        if ctx.active_id != base.ID_NIL && ctx.active_id == dt.grip_id {
            width_lp   := (client_w_px - app.input.mouse_pos_px.x + dt.grab_px) / scale
            dt.width_lp = clamp(width_lp, DEVTOOLS_WIDTH_MIN_LP, room_lp)
        }
        dt.width_px = math.round(min(dt.width_lp, room_lp) * scale)
    }

    if !docked || (dt.picking && base.input_consume_key_press(&app.os.events, .Escape)) do dt.picking = false
    ctx.pointer_floor_layer = ui.LAYER_COUNT - 1 if dt.picking else 0
    if docked && ctx.names == nil {
        ui.names_enable(ctx, true)
        dt.owns_names = true
    } else if !docked && dt.owns_names {
        ui.names_enable(ctx, false)
        dt.owns_names = false
    }
    return i32(dt.width_px)
}

@(private = "file")
devtools_is_open :: proc(dt: ^Devtools_State, id: base.Id, depth: int) -> bool {
    open := depth < DEVTOOLS_OPEN_DEPTH
    for flipped_id in dt.flipped[:min(dt.flipped_count, DEVTOOLS_FLIPPED_CAPACITY)] {
        if flipped_id == id do return !open
    }
    return open
}

@(private = "file")
devtools_flip :: proc(dt: ^Devtools_State, id: base.Id) {
    count := min(dt.flipped_count, DEVTOOLS_FLIPPED_CAPACITY)
    for flipped_id, flipped_idx in dt.flipped[:count] {
        if flipped_id != id do continue
        dt.flipped[flipped_idx] = dt.flipped[count - 1]
        dt.flipped_count        = count - 1
        return
    }
    dt.flipped[dt.flipped_count % DEVTOOLS_FLIPPED_CAPACITY] = id // Full: forgets the oldest
    dt.flipped_count += 1
}

// The highest layer, and on it the box drawn last.
@(private = "file")
devtools_box_at :: proc(ctx: ^ui.State, pos_px: [2]f32) -> base.Id {
    found, found_layer := base.ID_NIL, -1
    for box_idx := ctx.box_count - 1; box_idx > int(ui.BOX_ROOT); box_idx -= 1 {
        box := &ctx.boxes[box_idx]
        if int(box.layer) <= found_layer do continue
        if hit_rect, ok := ui.last_hit_rect(ctx, box.id); ok && base.rect_contains(hit_rect, pos_px) {
            found, found_layer = box.id, int(box.layer)
        }
    }
    return found
}

@(private = "file")
devtools_find_box :: proc(ctx: ^ui.State, box_count: int, id: base.Id) -> i32 {
    if id == base.ID_NIL do return ui.BOX_NIL
    for box_idx in int(ui.BOX_ROOT) + 1 ..< box_count {
        if ctx.boxes[box_idx].id == id do return i32(box_idx)
    }
    return ui.BOX_NIL
}

@(private = "file")
devtools_color_name :: proc(theme: ^UI_Theme, color: base.Color) -> string {
    bytes := transmute([4]u8)color
    for field in reflect.struct_fields_zipped(UI_Theme) {
        if field.type.id != base.Color do continue
        token := (cast(^base.Color)(uintptr(theme) + field.offset))^
        if token == color do return fmt.tprintf("%s #%02x%02x%02x", field.name, bytes.r, bytes.g, bytes.b)
    }
    return fmt.tprintf("#%02x%02x%02x %d%%", bytes.r, bytes.g, bytes.b, int(bytes.a) * 100 / 255)
}

@(private = "file")
devtools_color :: proc(kit: UI_Kit, app_theme: ^UI_Theme, label: string, color: base.Color) {
    if base.color_alpha(color) == 0 do return
    small := kit.theme.text_lp[.Caption]
    // The row scopes the ids: the same source line runs once per colour.
    if kit_row(kit, { id = label, gap_lp = 5, cross_align = .Center }) {
        kit_mono(kit, label, .Dim, small)
        _ = ui.push_box(kit.ui, {
            id    = ui.id_from_string(kit.ui, "swatch"),
            flags = { .Draw_Background, .Draw_Border },
            size  = { ui.size_lp(10), ui.size_lp(10) },
            style = { fill_color = color, border_color = kit.theme.lit, borders_px = base.borders_all(1), radii_lp = base.radii_all(2) },
        })
        kit_mono(kit, devtools_color_name(app_theme, color), .Secondary, small)
    }
}

@(private)
devtools_details :: proc(kit: UI_Kit, app_theme: ^UI_Theme, box_idx: i32) {
    ctx, theme := kit.ui, kit.theme
    small      := theme.text_lp[.Caption]
    dt_text    := strings.builder_make(context.temp_allocator)

    assert(box_idx != ui.BOX_NIL)
    box   := &ctx.boxes[box_idx]
    style := &ctx.box_draws[box_idx].style
    ui.write_box_label(ctx, &dt_text, box_idx)
    kit_mono(kit, strings.to_string(dt_text), .Primary, theme.text_lp[.Small])

    if _, _, loc, named := ui.name_of(ctx, box.id); named {
        place := fmt.tprintf("%s:%d", loc.file_path[strings.last_index_any(loc.file_path, "/\\") + 1:], loc.line)
        if kit_row(kit, { id = "dt_loc", width = ui.size_grow(), gap_lp = 6, cross_align = .Center }) {
            kit_mono(kit, place, .Accent, small)
            if kit_icon_button(kit, "dt_copy", .Copy, { variant = .Ghost, size = .Sm, tooltip = "Copy the place in the code" }, 12).clicked {
                _ = ui.clipboard_set(ctx, place)
            }
        }
    }

    size_text :: proc(size: ui.Size) -> string {
        switch size.kind {
        case .Fit:      return "fit"
        case .Fixed_Lp: return fmt.tprintf("%g px", size.value)
        case .Grow:     return "grow" if size.value == 1 else fmt.tprintf("grow %g", size.value)
        case .Percent:  return fmt.tprintf("%g %%", size.value)
        }
        return ""
    }
    // In logical px, as in the code.
    if rect, ok := ui.last_rect(ctx, box.id); ok {
        s := 1.0 / ctx.dpi_scale
        kit_mono_f(kit, "%.4g x %.4g at %.4g, %.4g", rect.width_px * s, rect.height_px * s, rect.x_px * s, rect.y_px * s, tone = .Secondary, size_lp = small)
    }
    kit_mono_f(kit, "w %s, h %s", size_text(box.size.x), size_text(box.size.y), tone = .Secondary, size_lp = small)
    kit_mono_f(kit, "pad %g, %g  gap %g  layer %d  children %d", box.pad_lp.x, box.pad_lp.y, box.gap_lp, box.layer, box.child_count, tone = .Dim, size_lp = small)
    if kit_row(kit, { id = "dt_colors", width = ui.size_grow(), gap_lp = 5, cross_align = .Center, flags = { .Wrap_Children } }) {
        devtools_color(kit, app_theme, "fill", style.fill_color)
        devtools_color(kit, app_theme, "border", style.border_color)
        if .Draw_Text in box.flags do devtools_color(kit, app_theme, "text", style.text_color)
    }
    if .Draw_Text in box.flags {
        kit_mono_f(kit, "%v %g px", style.font_id, style.font_size_lp, tone = .Dim, size_lp = small)
    }
    strings.builder_reset(&dt_text)
    for flag in ui.Box_Flag do if flag in box.flags {
        if strings.builder_len(dt_text) > 0 do strings.write_string(&dt_text, ", ")
        fmt.sbprint(&dt_text, flag)
    }
    flags_kit := kit
    flags_kit.font_size_lp = small
    kit_paragraph(flags_kit, strings.to_string(dt_text), .Dim)
}

@(private = "file")
devtools_fact :: proc(kit: UI_Kit, label, value: string) {
    small := kit.theme.text_lp[.Caption]
    if kit_row(kit, { id = label, width = ui.size_grow(), cross_align = .Center, flags = { .Clip_Children } }) {
        if kit_row(kit, { id = "label", width = ui.size_lp(DEVTOOLS_FACT_LABEL_LP) }) do kit_mono(kit, label, .Dim, small)
        kit_mono(kit, value, .Secondary, small)
    }
}

// As of the last frame drawn: an idle app does not wake up for this.
@(private = "file")
devtools_system :: proc(kit: UI_Kit, app: ^App) {
    MB :: 1.0 / f64(1024 * 1024)
    gpu     := gfx.info(&app.rhi)
    process := platform.process_info()

    devtools_fact(kit, "Graphics", gpu.backend)
    devtools_fact(kit, "GPU",      "none, the CPU draws" if app.rhi.is_software else gpu.adapter)
    devtools_fact(kit, "Driver",   fmt.tprintf("%s%s", gpu.driver, ", no own threads" if app.rhi.no_driver_threads else ""))
    in_ram := fmt.tprintf(", %.0f in RAM", f64(process.private_ram_bytes) * MB) if process.private_ram_bytes > 0 else ""
    devtools_fact(kit, "Memory",   fmt.tprintf("%.0f MB committed%s", f64(process.committed_bytes) * MB, in_ram))
    devtools_fact(kit, "GPU mem",  fmt.tprintf("%.0f MB, window %.0f", f64(gpu.gpu_used_bytes) * MB, f64(gpu.window_bytes) * MB))
    devtools_fact(kit, "Shapes",   fmt.tprintf("%.1f MB, room for %d of %d", f64(gpu.prims_bytes) * MB, gpu.prims_room, len(app.prims.items)))
    devtools_fact(kit, "Textures", fmt.tprintf("text %.0f, glass %.1f, images %.1f MB", f64(gpu.atlas_bytes) * MB, f64(gpu.glass_bytes) * MB, f64(gpu.images_bytes) * MB))
    devtools_fact(kit, "Handles",  fmt.tprintf("%d", process.handle_count))
}

@(private)
kit_devtools :: proc(app: ^App) {
    dt, ctx, theme := &app.devtools, &app.ui, &app.devtools.theme
    kit            := kit_make(ctx, theme)
    scale          := ctx.dpi_scale
    app_size_px    := ctx.viewport_size_px
    top_px         := f32(platform.window_get(&app.os, app.window).title_bar_height_px)
    panel_rect     := base.Rect{ app_size_px.x, top_px, dt.width_px, app_size_px.y - top_px }
    app_box_count  := ctx.box_count
    dt.hovered_id  = base.ID_NIL
    debug_hud_snapshot(app)

    if dt.picking && ctx.input.mouse_window == ctx.window && !base.rect_contains(panel_rect, ctx.input.mouse_pos_px) {
        dt.hovered_id = devtools_box_at(ctx, ctx.input.mouse_pos_px)
        if base.input_consume_press_outside_rect(ctx.events, ctx.window, panel_rect, ui.LAYER_COUNT) {
            dt.selected_id = dt.hovered_id
            dt.picking     = false
            dt.reveal      = true
            ui.request_redraw(ctx)
        }
    }

    selected_box := devtools_find_box(ctx, app_box_count, dt.selected_id)
    if dt.reveal && selected_box != ui.BOX_NIL {
        depth := -1
        for box_idx := ctx.boxes[selected_box].parent; box_idx != ui.BOX_NIL; box_idx = ctx.boxes[box_idx].parent do depth += 1
        for box_idx := ctx.boxes[selected_box].parent; box_idx > ui.BOX_ROOT; box_idx = ctx.boxes[box_idx].parent {
            depth -= 1
            if !devtools_is_open(dt, ctx.boxes[box_idx].id, depth) do devtools_flip(dt, ctx.boxes[box_idx].id)
        }
    }

    // One row per unfolded box. Labels are written later, only for the rows on screen.
    rows      := make([]Kit_Tree_Row, app_box_count, context.temp_allocator)
    row_boxes := make([]i32, app_box_count, context.temp_allocator)
    row_count, selected_row := 0, ui.INDEX_NONE
    box_idx, depth := ui.tree_next(ctx, ui.BOX_ROOT, -1)
    for _ in 0 ..< app_box_count {
        if box_idx == ui.BOX_NIL do break
        box  := &ctx.boxes[box_idx]
        open := box.child_count > 0 && devtools_is_open(dt, box.id, depth)
        row  := Kit_Tree_Row{ id = u64(box.id), depth = u16(depth) }
        if box.child_count > 0 do row.flags += { .HasChildren }
        if open                do row.flags += { .Expanded }
        if box_idx == selected_box do selected_row = row_count
        rows[row_count]      = row
        row_boxes[row_count] = box_idx
        row_count           += 1
        box_idx, depth = ui.tree_next(ctx, box_idx, depth, into_children = open)
    }

    ctx.viewport_size_px.x += dt.width_px
    ctx.overlay_depth       = ui.LAYER_COUNT - 2
    defer ctx.overlay_depth = 0

    if ui.overlay(ctx, panel_rect, {
        id     = "__devtools",
        pad_lp = { 10, 8 },
        gap_lp = 6,
        flags  = { .Clip_Children },
        style  = { fill_color = theme.isle, border_color = theme.edge, borders_px = { 0, 0, 0, 1 } },
    }) {
        dt.grip_id = ui.id_from_string(ctx, "dt_grip")
        grip      := ui.interact(ctx, dt.grip_id, { .Clickable, .Draggable })
        if grip.pressed do dt.grab_px = ctx.active_drag_start_px.x - app_size_px.x
        if grip.hovered || grip.dragging do ctx.desired_cursor = .Resize_EW
        _ = ui.push_box(ctx, {
            id            = dt.grip_id,
            flags         = { .Floating, .Clickable, .Draggable, .Draw_Background },
            floating_rect = { panel_rect.x_px, panel_rect.y_px, DEVTOOLS_GRIP_W_LP * scale, panel_rect.height_px },
            style         = { fill_color = theme.lime_line if grip.dragging else theme.lit if grip.hovered else 0 },
        })

        if kit_row(kit, { id = "dt_head", width = ui.size_grow(), gap_lp = 4, cross_align = .Center }) {
            kit_heading(kit, "DevTools", theme.text_lp[.Control])
            kit_spacer(kit)
            if kit_icon_button(kit, "dt_pick", .Crosshair, { variant = .Ghost, size = .Sm, selected = dt.picking, tooltip = "Pick a box in the window" }).clicked {
                dt.picking = !dt.picking
            }
            if kit_icon_button(kit, "dt_float", .Window, { variant = .Ghost, size = .Sm, tooltip = "Small panel over the app" }).clicked {
                dt.floating = true
            }
            if kit_icon_button(kit, "dt_close", .Close, { variant = .Ghost, size = .Sm }).clicked {
                app.debug_hud.open = false
            }
        }
        debug_hud_body(kit, app)
        kit_divider(kit)

        if kit_col(kit, { id = "dt_tree_area", width = ui.size_grow(), height = ui.size_grow() }) {
            // kit_tree's scroll box, needed before it exists to know which rows show.
            scroll_id := ui.id_from_string(ctx, "dt_tree")
            row_h_px  := DEVTOOLS_ROW_H_LP * scale
            if dt.reveal && selected_row != ui.INDEX_NONE {
                _, content_px, view_px, _ := ui.scroll_info(ctx, scroll_id)
                if view_px.y > 0 {
                    ui.scroll_set_content(ctx, scroll_id, { content_px.x, f32(row_count) * row_h_px })
                    ui.scroll_show_range(ctx, scroll_id,
                        f32(max(selected_row - DEVTOOLS_REVEAL_ROWS, 0)) * row_h_px,
                        f32(min(selected_row + 1 + DEVTOOLS_REVEAL_ROWS, row_count)) * row_h_px)
                    dt.reveal = false
                }
            }
            visible := kit_list_range(ctx, scroll_id, row_count, DEVTOOLS_ROW_H_LP)
            for row_idx in visible.first_row ..< visible.last_row {
                label := strings.builder_make(context.temp_allocator)
                ui.write_box_label(ctx, &label, row_boxes[row_idx])
                rows[row_idx].label = strings.to_string(label)
                if rect, ok := ui.last_rect(ctx, base.Id(rows[row_idx].id)); ok {
                    rows[row_idx].badge = fmt.tprintf("%.0fx%.0f", rect.width_px / scale, rect.height_px / scale)
                }
            }
            tree := kit_tree(kit, "dt_tree", rows[:row_count], u64(dt.selected_id), {
                flags = { .Hide_Guides }, row_height_lp = DEVTOOLS_ROW_H_LP, indent_step_lp = 10,
            })
            if tree.toggled_id != 0 do devtools_flip(dt, base.Id(tree.toggled_id))
            if tree.clicked_id != 0 do dt.selected_id = base.Id(tree.clicked_id)
            if tree.hovered_id != 0 do dt.hovered_id = base.Id(tree.hovered_id)
        }
        kit_divider(kit)
        if kit_row(kit, { id = "dt_details_head", width = ui.size_grow(), height = ui.size_lp(DEVTOOLS_ROW_H_LP), cross_align = .Center }) {
            kit_heading(kit, "System" if selected_box == ui.BOX_NIL else "Selected box", theme.text_lp[.Small])
            kit_spacer(kit)
            if selected_box == ui.BOX_NIL {
                kit_mono(kit, "select a row to see its box", .Dim, theme.text_lp[.Caption])
            } else if kit_icon_button(kit, "dt_deselect", .Close, { variant = .Ghost, size = .Sm }).clicked {
                dt.selected_id = base.ID_NIL
            }
        }
        if kit_col(kit, { id = "dt_details", width = ui.size_grow(), height = ui.size_lp(DEVTOOLS_DETAILS_H_LP), gap_lp = 3, flags = { .Scroll_Y } }) {
            if selected_box == ui.BOX_NIL do devtools_system(kit, app)
            else                          do devtools_details(kit, &app.theme, selected_box)
        }
    }

    // Marks in the app: hovered box filled, selected box outlined.
    marks    := [?]struct{ id: base.Id, fill_alpha: u8, name: string }{
        { dt.selected_id, 0,  "__dt_mark_selected" },
        { dt.hovered_id,  46, "__dt_mark_hovered" },
    }
    for mark in marks {
        rect, ok := ui.last_hit_rect(ctx, mark.id)
        if rect.y_px >= top_px do rect.width_px = min(rect.width_px, app_size_px.x - rect.x_px)
        if !ok || rect.width_px <= 0 || rect.height_px <= 0 do continue
        _ = ui.push_box(ctx, {
            id            = ui.id_from_string(ctx, mark.name),
            flags         = { .Floating, .Draw_Background, .Draw_Border },
            layer         = ui.LAYER_COUNT - 1,
            floating_rect = rect,
            style         = {
                fill_color   = base.color_with_alpha(theme.lime, mark.fill_alpha),
                border_color = theme.lime,
                borders_px   = base.borders_all(max(math.round(1.5 * scale), 1.0)),
            },
        })
    }
}
