package main

import "core:fmt"
import "core:math"
import "core:slice"
import "core:time"

import "../../framework/base"
import "../../framework/gfx"
import "../../framework/font"
import "../../framework/ui"
import "../../framework/kit"
import "../../framework/app"

// =================================================================================================
// Canvas Benchmark (`--bench canvas`): made-up data with the load of the heavy views.
// Whole frames: scripted wheel and drag, layout, custom_draw, upload, GPU time.
// When a view is written, its own scene should replace the one here.
// =================================================================================================

BENCH_CANVAS_W         :: i32(2560)
BENCH_CANVAS_H         :: i32(1440)
BENCH_CANVAS_WARMUP    :: 20
BENCH_CANVAS_FRAMES    :: 300
BENCH_CANVAS_BUDGET_MS :: 8.0     // p99, CPU and GPU each
BENCH_CANVAS_PRIMS_MAX :: 262_144 // Above the studio's limit, so the worst case is not dropped

BENCH_LANE_COUNT   :: 64
BENCH_LANE_H_LP    :: f64(22)
BENCH_NODE_COUNT   :: 500
BENCH_NODE_COLUMNS :: 25
BENCH_NODE_SIZE    :: [2]f64{190, 110}
BENCH_NODE_STEP    :: [2]f64{240, 160}
BENCH_WIRE_COUNT   :: 1500
BENCH_WIRE_PIECES  :: 16

Bench_Scene :: enum {
	Timeline_Merged,  // Equal neighbours as one bar, 8 px on average
	Timeline_Columns, // Worst case: a bar for every pixel column
	Node_Graph,
}

Bench_Canvas :: struct {
	scene: Bench_Scene,
	view:  ui.Canvas_View,
	theme: kit.Theme,
}

@(rodata)
BENCH_CANVAS_DESCS := [Bench_Scene]ui.Canvas_Desc {
	.Timeline_Merged  = {zoom_axes = {.Row}, lp_per_unit_min = 1e-9, lp_per_unit_max = 1, wheel_pans = true},
	.Timeline_Columns = {zoom_axes = {.Row}, lp_per_unit_min = 1e-9, lp_per_unit_max = 1, wheel_pans = true},
	.Node_Graph       = {lp_per_unit_min = 0.1, lp_per_unit_max = 4},
}

@(require_results)
bench_percentile :: proc(sorted: []f64, p: f64) -> f64 {
	if len(sorted) == 0 do return 0
	return sorted[clamp(int(f64(len(sorted) - 1) * p), 0, len(sorted) - 1)]
}

@(private = "file")
bench_draw_timeline :: proc(ctx: ^ui.State, box: ^ui.Box, bench: ^Bench_Canvas) {
	transform := ui.canvas_transform_make(bench.view, box.rect, ctx.dpi_scale)
	clip_px   := ui.canvas_clip_px(box)
	bar_w_px  := f32(1) if bench.scene == .Timeline_Columns else 8
	colors    := [4]base.Color{bench.theme.lime, bench.theme.face2, bench.theme.amber, bench.theme.lit}
	for lane in 0 ..< BENCH_LANE_COUNT {
		top_px, bottom_px, in_view := ui.canvas_clamped_span_px_from_world(transform, .Col, f64(lane) * BENCH_LANE_H_LP + 2, f64(lane + 1) * BENCH_LANE_H_LP - 2)
		if !in_view do continue
		for x_px := box.rect.x_px; x_px < box.rect.x_px + box.rect.width_px; x_px += bar_w_px {
			from := ui.canvas_world_from_px(transform, {x_px, top_px}).x // Stands in for a lookup by time
			ui.push_primitive(ctx, {
				pos_px     = {x_px, top_px},
				size_px    = {bar_w_px, bottom_px - top_px},
				clip_px    = clip_px,
				fill_color = colors[(i64(from) + i64(lane)) & 3],
				kind       = .Rect,
			})
		}
	}
}

@(private = "file")
bench_node_pos :: proc(node_idx: int) -> [2]f64 {
	return {f64(node_idx % BENCH_NODE_COLUMNS), f64(node_idx / BENCH_NODE_COLUMNS)} * BENCH_NODE_STEP
}

@(private = "file")
bench_draw_nodes :: proc(ctx: ^ui.State, box: ^ui.Box, bench: ^Bench_Canvas) {
	transform := ui.canvas_transform_make(bench.view, box.rect, ctx.dpi_scale)
	clip_px   := ui.canvas_clip_px(box)
	theme     := &bench.theme
	zoom      := f32(transform.px_per_unit.x)

	for wire_idx in 0 ..< BENCH_WIRE_COUNT {
		from_node := (wire_idx * 37) % BENCH_NODE_COUNT
		to_node   := (from_node + 1 + (wire_idx % 3) * BENCH_NODE_COLUMNS + wire_idx % 7) % BENCH_NODE_COUNT
		a := ui.canvas_px_from_world(transform, bench_node_pos(from_node) + {BENCH_NODE_SIZE.x, 40})
		d := ui.canvas_px_from_world(transform, bench_node_pos(to_node) + {0, 60})
		reach_px := max(abs(d.x - a.x) * 0.5, 40 * zoom)
		if max(a.x, d.x) + reach_px < clip_px.x || min(a.x, d.x) - reach_px > clip_px.z do continue
		if max(a.y, d.y) < clip_px.y || min(a.y, d.y) > clip_px.w do continue
		b, c := a + {reach_px, 0}, d - {reach_px, 0}
		prev := a
		for piece in 1 ..= BENCH_WIRE_PIECES {
			t := f32(piece) / BENCH_WIRE_PIECES
			u := 1 - t
			next := a * (u * u * u) + b * (3 * u * u * t) + c * (3 * u * t * t) + d * (t * t * t)
			// pos_px and size_px are the ends, radii_px.x half the width
			ui.push_primitive(ctx, {pos_px = prev, size_px = next, radii_px = {max(zoom, 0.6), 0, 0, 0}, clip_px = clip_px, fill_color = theme.lime_line, kind = .Capsule})
			prev = next
		}
	}

	// In steps: a new size every frame would fill the glyph atlas.
	font_px := 12 * math.pow(f32(2), math.round(math.log2(zoom) * 4) / 4)
	for node_idx in 0 ..< BENCH_NODE_COUNT {
		pos_px  := ui.canvas_px_from_world(transform, bench_node_pos(node_idx))
		size_px := [2]f32{f32(BENCH_NODE_SIZE.x), f32(BENCH_NODE_SIZE.y)} * zoom
		if pos_px.x + size_px.x < clip_px.x || pos_px.x > clip_px.z || pos_px.y + size_px.y < clip_px.y || pos_px.y > clip_px.w do continue
		ui.push_primitive(ctx, {
			pos_px = pos_px, size_px = size_px, radii_px = base.radii_all(6 * zoom), borders_px = base.borders_all(1), clip_px = clip_px,
			fill_color = theme.isle, border_color = theme.edge, shadow_color = theme.pop_shadow, shadow_blur_px = 10 * zoom, kind = .Rect,
		})
		ui.push_primitive(ctx, {pos_px = pos_px, size_px = {size_px.x, 24 * zoom}, radii_px = {6 * zoom, 6 * zoom, 0, 0}, clip_px = clip_px, fill_color = theme.face2, kind = .Rect})
		for pin_idx in 0 ..< 6 {
			pin_px := pos_px + {-4 * zoom if pin_idx < 3 else size_px.x - 4 * zoom, (36 + f32(pin_idx % 3) * 22) * zoom}
			ui.push_primitive(ctx, {pos_px = pin_px, size_px = 8 * zoom, radii_px = base.radii_all(4 * zoom), clip_px = clip_px, fill_color = theme.lime, kind = .Rect})
		}
		if font_px >= 5 {
			_ = ui.draw_text(ctx, pos_px + {8, 5} * zoom, font_px, theme.ink, fmt.tprintf("Gate control %d", node_idx), clip_px)
			for pin_idx in 0 ..< 3 do _ = ui.draw_text(ctx, pos_px + {12, 32 + f32(pin_idx) * 22} * zoom, font_px, theme.dim, "queue mask", clip_px)
		}
	}
}

// 12 notches in, 12 out, while the middle button drags in a circle.
@(private = "file")
bench_push_input :: proc(host: ^app.App, frame: int) {
	angle  := f32(frame) * 0.05
	pos_px := [2]f32{f32(BENCH_CANVAS_W), f32(BENCH_CANVAS_H)} * 0.5 + [2]f32{math.cos(angle), math.sin(angle)} * 200
	events := &host.os.events
	base.event_push(events, {kind = .Mouse_Move, window = host.window, pos_px = pos_px})
	if frame == 0 || frame == 2 { // Frame 0 ends the drag of the scene before
		base.event_push(events, {kind = .Mouse_Button, window = host.window, mouse_button = .Middle, is_down = frame == 2, pos_px = pos_px})
	}
	notches := f32(1) if (frame / 12) % 2 == 0 else -1
	base.event_push(events, {kind = .Mouse_Wheel, window = host.window, pos_px = pos_px, wheel_delta = {0, notches}, modifiers = {.Ctrl}})
}

studio_run_bench_canvas :: proc() {
	host := new(app.App)
	defer free(host)
	if !app.init(host, {width = ui.size_lp(640), height = ui.size_lp(360), title = "Bench", prim_capacity = BENCH_CANVAS_PRIMS_MAX}) {
		fmt.eprintln("bench: app.init failed")
		return
	}
	defer app.shutdown(host)

	bench := new(Bench_Canvas)
	defer free(bench)
	bench.theme = kit.theme_make_dark()
	gfx.set_clear_color(&host.rhi, base.color_to_f32(bench.theme.ground))
	gfx.set_text_gamma(&host.rhi, bench.theme.text_gamma)
	when ODIN_DEBUG do fmt.println("bench: debug build, so there is no verdict. Use build.bat release studio.")

	cpu_ms, gpu_ms: [BENCH_CANVAS_FRAMES]f64
	defer {alloc_counter.in_frame = false}
	for scene in Bench_Scene {
		bench.scene = scene
		bench.view  = {origin_world = {0, 0}, lp_per_unit = {1e-4, 1}} if scene != .Node_Graph else {lp_per_unit = 0.4}
		canvas_desc := BENCH_CANVAS_DESCS[scene]
		gpu_count, prims_max, dropped, frame_allocs := 0, 0, 0, 0
		zoom_lo, zoom_hi := max(f64), f64(0)

		for frame in 0 ..< BENCH_CANVAS_WARMUP + BENCH_CANVAS_FRAMES {
			free_all(context.temp_allocator)
			bench_push_input(host, frame)
			alloc_counter.alloc_frame_count = 0
			alloc_counter.in_frame          = frame >= BENCH_CANVAS_WARMUP // The first frames fill the caches

			start := time.tick_now()
			ctx   := &host.ui
			base.input_begin_frame(&host.input, &host.os.events)
			font.begin_frame(&host.text)
			base.prim_reset(&host.prims)
			ui.begin_frame(ctx, host.window, &host.input, &host.os.events, BENCH_CANVAS_W, BENCH_CANVAS_H, 1.0, 1.0 / 60.0)
			_ = ui.canvas_input(ctx, ui.id_from_string(ctx, "canvas"), &bench.view, canvas_desc)
			if ui.box(ctx, .Row, {
				id               = "canvas",
				flags            = ui.CANVAS_FLAGS,
				width            = ui.size_grow(),
				height           = ui.size_grow(),
				custom_draw_data = bench,
				custom_draw      = proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
					bench := cast(^Bench_Canvas)user_data
					if bench.scene == .Node_Graph do bench_draw_nodes(ctx, box, bench)
					else                          do bench_draw_timeline(ctx, box, bench)
				},
			}) {}
			_ = ui.end_frame(ctx)
			font.flush_atlas(&host.text)
			gfx.submit_offscreen(&host.rhi, base.prim_slice(&host.prims), BENCH_CANVAS_W, BENCH_CANVAS_H)
			elapsed := time.tick_since(start)
			base.input_end_frame(&host.os.events)

			gpu_frame_ms, has_gpu := gfx.gpu_wait_last_ms(&host.rhi)
			if frame < BENCH_CANVAS_WARMUP do continue
			cpu_ms[frame - BENCH_CANVAS_WARMUP] = time.duration_milliseconds(elapsed)
			if has_gpu {
				gpu_ms[gpu_count] = f64(gpu_frame_ms)
				gpu_count        += 1
			}
			prims_max     = max(prims_max, int(host.prims.count))
			dropped       = max(dropped, int(host.prims.dropped_count))
			frame_allocs += alloc_counter.alloc_frame_count
			zoom_lo       = min(zoom_lo, bench.view.lp_per_unit.x)
			zoom_hi       = max(zoom_hi, bench.view.lp_per_unit.x)
		}
		alloc_counter.in_frame = false
		assert(zoom_hi > zoom_lo && bench.view.is_panning, "the scripted input did not reach the canvas")

		slice.sort(cpu_ms[:])
		slice.sort(gpu_ms[:gpu_count])
		cpu_p99, gpu_p99 := bench_percentile(cpu_ms[:], 0.99), bench_percentile(gpu_ms[:gpu_count], 0.99)
		verdict := "ok"
		if cpu_p99 > BENCH_CANVAS_BUDGET_MS || gpu_p99 > BENCH_CANVAS_BUDGET_MS do verdict = "OVER BUDGET"
		if gpu_count == 0 || ODIN_DEBUG                                         do verdict = "SKIP"
		fmt.printfln(
			"bench %-16v prims=%6d (studio limit %d, dropped %d) | cpu p50=%5.2fms p99=%5.2fms | gpu p50=%5.2fms p99=%5.2fms (%d samples) | frame_allocs=%d | budget %.0fms: %s",
			scene, prims_max, STUDIO_PRIM_COUNT_MAX, dropped,
			bench_percentile(cpu_ms[:], 0.50), cpu_p99, bench_percentile(gpu_ms[:gpu_count], 0.50), gpu_p99, gpu_count,
			frame_allocs, BENCH_CANVAS_BUDGET_MS, verdict,
		)
	}
}
