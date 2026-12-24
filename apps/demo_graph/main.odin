package main

import "core:math"

import "../../framework/base"
import "../../framework/ui"
import "../../framework/kit"
import "../../framework/app"

GRID_STEP       :: f64(24)
GRID_MAJOR      :: 4
GRID_GAP_MIN_LP :: f64(12)
GRID_LEVEL_MAX  :: 8

GRAPH_CANVAS :: ui.Canvas_Desc {
	zoom_min = 0.1,
	zoom_max = 4,
}

Grid_Draw :: struct {
    view:        ui.Canvas_View,
    line_color:  base.Color,
    major_color: base.Color,
}

graph_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
    canvas_grid := cast(^Grid_Draw)user_data
    canvas_map  := ui.canvas_map(canvas_grid.view, box.rect, ctx.dpi_scale)
    canvas_clip := ui.canvas_clip_px(box)

    grid_step := GRID_STEP
    for _ in 0 ..< GRID_LEVEL_MAX {
        if grid_step * canvas_grid.view.lp_per_unit.x >= GRID_GAP_MIN_LP do break

        grid_step *= GRID_MAJOR
    }

    // Strong lines in the second pass, so no thin one crosses over them.
    for is_major_pass in ([2]bool{false, true}) {
        for axis in 0 ..< 2 { // 0: vertical lines, along x. 1: horizontal ones, along y
            first := math.floor(canvas_map.origin[axis] / grid_step) // A line number, not a position
            count := int(f64(canvas_map.size_px[axis]) / (grid_step * canvas_map.px_per_unit[axis])) + 2

            for line_idx in 0 ..< count {
                line_number := first + f64(line_idx)
                is_major    := math.mod(line_number, GRID_MAJOR) == 0
                if is_major != is_major_pass do continue

                line_offset_px := (line_number * grid_step - canvas_map.origin[axis]) * canvas_map.px_per_unit[axis]
                line_pos_px    := canvas_map.min_px
                line_size_px   := canvas_map.size_px
                line_pos_px[axis]  = math.round(line_pos_px[axis] + f32(line_offset_px)) // On whole pixels it stays sharp
                line_size_px[axis] = 1

                ui.push_primitive(ctx, {
                    pos_px     = line_pos_px,
                    size_px    = line_size_px,
                    clip_px    = canvas_clip,
                    fill_color = canvas_grid.major_color if is_major else canvas_grid.line_color,
                    kind       = .Rect,
                })
            }
        }
    }
}

State :: struct {
	canvas_view: ui.Canvas_View,
}

state: State

main :: proc() {
	host: app.App
	if app.init(
		&host,
		app.Desc {
			width = ui.size_lp(640),
			height = ui.size_lp(480),
			title = "Graph",
			options = {.Quit_On_Escape},
		},
	) {
		defer app.shutdown(&host)

		app.run(&host, &state, {frame = proc(host: ^app.App, state: ^State, k: kit.Kit) {
			ctx := k.ui


			id := ui.id_from_string(ctx, "canvas")
			sig := ui.canvas_input(ctx, id, &state.canvas_view, GRAPH_CANVAS)

			canvas_grid := new(Grid_Draw, context.temp_allocator) // graph_draw runs after this proc has returned
			canvas_grid^ = {
				view        = state.canvas_view,
				line_color  = base.color_mix(k.theme.well, k.theme.ink, 0.06),
				major_color = base.color_mix(k.theme.well, k.theme.ink, 0.15),
			}

			if ui.col(
				ctx,
				{
					id_override = id,
					flags = ui.CANVAS_FLAGS,
					width = ui.size_grow(),
					height = ui.size_grow(),
					pad_lp = {12, 10},
					gap_lp = 4,
					style = {fill_color = k.theme.well},
					custom_draw = graph_draw,
					custom_draw_data = canvas_grid,
				},
			) {
				m := ui.canvas_map(state.canvas_view, sig.prev_rect, ctx.dpi_scale)
				mouse := ui.canvas_to_world(m, ctx.input.mouse_pos_px)
				kit.mono_f(k, "mouse:  (%.1f, %.1f)", mouse.x, mouse.y)
				kit.mono_f(
					k,
					"origin: (%.1f, %.1f)",
					state.canvas_view.origin.x,
					state.canvas_view.origin.y,
				)
				kit.mono_f(k, "zoom:   %.1f %%", state.canvas_view.lp_per_unit.x * 100)
			}
		}})
	}
}
