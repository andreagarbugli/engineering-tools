package main

import "core:math"

import fw "../../framework"
import "../../framework/base"

GRID_STEP       :: f64(24)
GRID_MAJOR      :: 4
GRID_GAP_MIN_LP :: f64(12)
GRID_LEVEL_MAX  :: 8

GRAPH_CANVAS :: fw.Canvas_Desc {
	zoom_min = 0.1,
	zoom_max = 4,
}

Grid_Draw :: struct {
    view:        fw.Canvas_View,
    line_color:  base.Color,
    major_color: base.Color,
}

graph_draw :: proc(ui: ^fw.UI_State, box: ^fw.UI_Box, user_data: rawptr) {
        
}

State :: struct {
	canvas_view: fw.Canvas_View,
}

state: State

main :: proc() {
	app: fw.App
	if fw.app_init(
		&app,
		fw.App_Desc {
			width = fw.size_lp(640),
			height = fw.size_lp(480),
			title = "Graph",
			options = {.Quit_On_Escape},
		},
	) {
		defer fw.app_shutdown(&app)

		fw.app_run(&app, &state, proc(app: ^fw.App, state: ^State) {
			kit := fw.app_kit(app)
			ui := kit.ui


			id := fw.ui_id_from_string(ui, "canvas")
			sig := fw.canvas_input(ui, id, &state.canvas_view, GRAPH_CANVAS)

			if fw.ui_col(
				ui,
				{
					id_override = id,
					flags = fw.CANVAS_FLAGS,
					width = fw.size_grow(),
					height = fw.size_grow(),
					pad_lp = {12, 10},
					gap_lp = 4,
					style = {fill_color = kit.theme.well},
				},
			) {
				m := fw.canvas_map(state.canvas_view, sig.prev_rect, ui.dpi_scale)
				mouse := fw.canvas_to_world(m, ui.input.mouse_pos_px)
				fw.kit_mono_f(kit, "mouse:  (%.1f, %.1f)", mouse.x, mouse.y)
				fw.kit_mono_f(
					kit,
					"origin: (%.1f, %.1f)",
					state.canvas_view.origin.x,
					state.canvas_view.origin.y,
				)
				fw.kit_mono_f(kit, "zoom:   %.1f %%", state.canvas_view.lp_per_unit.x * 100)
			}
		})
	}
}
