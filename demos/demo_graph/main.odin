package main

import "core:math"
import "core:math/linalg"

import "../../framework/base"
import "../../framework/ui"
import "../../framework/kit"
import "../../framework/app"

GRID_MINOR_STEP_WORLD :: f64(24)
GRID_MAJOR_STRIDE     :: 4
GRID_GAP_MIN_LP       :: f64(12)
GRID_LEVEL_MAX        :: 8

COMPONENT_COUNT_MAX                :: 16
NODE_COUNT_MAX                     :: 64
NODE_SIZE_WORLD                    :: [2]f64{144, 72} // Whole grid steps
NODE_TITLE_FONT_SIZE_LP            :: f32(13)
COMPONENT_FRAME_PADDING_WORLD      :: f64(24) // Between the nodes and the frame of their component
COMPONENT_FRAME_TITLE_HEIGHT_WORLD :: f64(24) // More room at the top, for the name

GRAPH_CANVAS :: ui.Canvas_Desc {
	lp_per_unit_min = 0.1,
	lp_per_unit_max = 4,
}

Grid_Draw_Data :: struct {
    view:             ui.Canvas_View,
    minor_line_color: base.Color,
    major_line_color: base.Color,
}

// Both corners on whole pixels: borders stay sharp and lie on the grid lines.
graph_rect_px_from_world :: proc(
    canvas_transform: ui.Canvas_Transform,
    min_world, max_world: [2]f64,
) -> (rect_px: base.Rect, is_visible: bool) {
    _, _, is_visible_x := ui.canvas_clamped_span_px_from_world(canvas_transform, .Row, min_world.x, max_world.x)
    _, _, is_visible_y := ui.canvas_clamped_span_px_from_world(canvas_transform, .Col, min_world.y, max_world.y)

    min_px  := linalg.round(ui.canvas_px_from_world(canvas_transform, min_world))
    max_px  := linalg.round(ui.canvas_px_from_world(canvas_transform, max_world))
    rect_px  = {min_px.x, min_px.y, max_px.x - min_px.x, max_px.y - min_px.y}
    return rect_px, is_visible_x && is_visible_y
}

graph_draw_grid :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
    grid_data        := cast(^Grid_Draw_Data)user_data
    canvas_transform := ui.canvas_transform_make(grid_data.view, box.rect, ctx.dpi_scale)
    canvas_clip_px   := ui.canvas_clip_px(box)

    grid_step_world := GRID_MINOR_STEP_WORLD
    for _ in 0 ..< GRID_LEVEL_MAX {
        if grid_step_world * grid_data.view.lp_per_unit.x >= GRID_GAP_MIN_LP do break

        grid_step_world *= GRID_MAJOR_STRIDE
    }

    // Strong lines in the second pass, so no thin one crosses over them.
    for is_major_pass in ([2]bool{false, true}) {
        for axis in 0 ..< 2 { // 0: vertical lines, along x. 1: horizontal ones, along y
            first_line_index := math.floor(canvas_transform.origin_world[axis] / grid_step_world)
            line_count       := int(f64(canvas_transform.size_px[axis]) / (grid_step_world * canvas_transform.px_per_unit[axis])) + 2

            for offset_index in 0 ..< line_count {
                line_index := first_line_index + f64(offset_index)
                is_major   := math.mod(line_index, GRID_MAJOR_STRIDE) == 0
                if is_major != is_major_pass do continue

                line_offset_px := (line_index * grid_step_world - canvas_transform.origin_world[axis]) * canvas_transform.px_per_unit[axis]
                line_pos_px    := canvas_transform.origin_px
                line_size_px   := canvas_transform.size_px
                line_pos_px[axis]  = math.round(line_pos_px[axis] + f32(line_offset_px)) // On whole pixels it stays sharp
                line_size_px[axis] = 1

                ui.push_primitive(ctx, {
                    pos_px     = line_pos_px,
                    size_px    = line_size_px,
                    clip_px    = canvas_clip_px,
                    fill_color = grid_data.major_line_color if is_major else grid_data.minor_line_color,
                    kind       = .Rect,
                })
            }
        }
    }
}

Component :: struct { // A controller or device, drawn as a frame around its nodes
    name: string,
}

Node :: struct { // One function of a component
    component_index: int,    // Index in Graph.components
    min_world:       [2]f64, // Top left corner, in world units
    title:           string,
}

Graph :: struct { // What is saved
    components:      [COMPONENT_COUNT_MAX]Component,
    component_count: int,
    nodes:           [NODE_COUNT_MAX]Node,
    node_count:      int,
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

			grid_data := new(Grid_Draw_Data, context.temp_allocator) // graph_draw_grid runs after this proc has returned
			grid_data^ = {
				view             = state.canvas_view,
				minor_line_color = base.color_mix(k.theme.well, k.theme.ink, 0.06),
				major_line_color = base.color_mix(k.theme.well, k.theme.ink, 0.15),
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
					custom_draw = graph_draw_grid,
					custom_draw_data = grid_data,
				},
			) {
				canvas_transform := ui.canvas_transform_make(state.canvas_view, sig.prev_rect, ctx.dpi_scale)
				mouse_world      := ui.canvas_world_from_px(canvas_transform, ctx.input.mouse_pos_px)
				kit.mono_f(k, "mouse:  (%.1f, %.1f)", mouse_world.x, mouse_world.y)
				kit.mono_f(
					k,
					"origin: (%.1f, %.1f)",
					state.canvas_view.origin_world.x,
					state.canvas_view.origin_world.y,
				)
				kit.mono_f(k, "zoom:   %.1f %%", state.canvas_view.lp_per_unit.x * 100)
			}
		}})
	}
}
