package main

import "core:math"

import fw "../../framework"
import "../../framework/base"
import "../../framework/ui"
import "../../framework/kit"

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
        
}

State :: struct {
	canvas_view: ui.Canvas_View,
}

state: State

main :: proc() {
	app: fw.App
	if fw.app_init(
		&app,
		fw.App_Desc {
			width = ui.size_lp(640),
			height = ui.size_lp(480),
			title = "Graph",
			options = {.Quit_On_Escape},
		},
	) {
		defer fw.app_shutdown(&app)

		fw.app_run(&app, &state, proc(app: ^fw.App, state: ^State) {
			k := fw.app_kit(app)
			ctx := k.ui


			id := ui.id_from_string(ctx, "canvas")
			sig := ui.canvas_input(ctx, id, &state.canvas_view, GRAPH_CANVAS)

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
		})
	}
}
