package main

import "core:fmt"
import "core:math"
import fw "../../framework"
import "../../framework/base"
import "../../framework/gfx"
import "../../framework/ui"

// =================================================================================================
// Demo: image viewer
// =================================================================================================

Image_Viewer_State :: struct {
	textures:         [3]gfx.Texture_Handle,
	names:            [3]string,
	active_idx:       int,
	prev_idx:         int,
	view:             ui.Canvas_View, // 1 world unit = 1 texel
	auto_nearest:     bool,
	show_checker:     bool,
	tex_checker:      gfx.Texture_Handle,
	device_generation: u32,
}

VIEWER_CANVAS       :: ui.Canvas_Desc{ zoom_min = 0.1, zoom_max = 32, left_pans = true }
VIEWER_FIT_ZOOM_MAX :: f64(2)  // A tiny image does not fill the window
VIEWER_KEEP_LP      :: f64(48) // Always in view, or a long drag loses the image

CHECKER_TILE_PX :: 128

make_checker_texture :: proc(rhi: ^gfx.State) -> gfx.Texture_Handle {
	pixels := make([]u8, CHECKER_TILE_PX * CHECKER_TILE_PX * 4, context.temp_allocator)
	for py in 0 ..< CHECKER_TILE_PX {
		for px in 0 ..< CHECKER_TILE_PX {
			odd := (((px / 8) ~ (py / 8)) & 1) == 1
			val := u8(58) if odd else u8(36)
			off := (py * CHECKER_TILE_PX + px) * 4
			pixels[off + 0] = val
			pixels[off + 1] = val
			pixels[off + 2] = val + 5
			pixels[off + 3] = 255
		}
	}
	tex, _ := gfx.texture_create(rhi, {
		width_px      = CHECKER_TILE_PX,
		height_px     = CHECKER_TILE_PX,
		filter        = .Nearest,
		initial_rgba8 = pixels,
	})
	return tex
}

Viewport_Draw_Ctx :: struct {
	view:          ui.Canvas_View,
	size_texels:   [2]f64,
	tex_slot:      u16,
	checker_slot:  u16,
	use_nearest:   bool,
	show_checker:  bool,
	border_color:  base.Color,
}

viewport_draw_callback :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
	draw_ctx := cast(^Viewport_Draw_Ctx)user_data
	if draw_ctx == nil do return

	clip := ui.canvas_clip_px(box)
	if clip.z <= clip.x || clip.w <= clip.y do return

	m      := ui.canvas_map(draw_ctx.view, box.rect, ctx.dpi_scale)
	min_px := ui.canvas_to_px(m, {})
	max_px := ui.canvas_to_px(m, draw_ctx.size_texels)
	img_rect := base.Rect{ // Whole pixels, so 1:1 is exact
		x_px      = math.round(min_px.x),
		y_px      = math.round(min_px.y),
		width_px  = math.round(max_px.x - min_px.x),
		height_px = math.round(max_px.y - min_px.y),
	}

	// Checkerboard behind transparent images
	if draw_ctx.show_checker && draw_ctx.checker_slot != 0 {
		img_clip := [4]f32{
			max(clip.x, img_rect.x_px),
			max(clip.y, img_rect.y_px),
			min(clip.z, img_rect.x_px + img_rect.width_px),
			min(clip.w, img_rect.y_px + img_rect.height_px),
		}
		if img_clip.z > img_clip.x && img_clip.w > img_clip.y {
			tile := f32(CHECKER_TILE_PX)
			x_start := math.floor(img_clip.x / tile) * tile
			y_start := math.floor(img_clip.y / tile) * tile
			tile_budget := 0
			for ty := y_start; ty < img_clip.w && tile_budget < 256; ty += tile {
				for tx := x_start; tx < img_clip.z && tile_budget < 256; tx += tile {
					ui.push_primitive(ctx, base.Primitive_Instance{
						pos_px     = { tx, ty },
						size_px    = { tile, tile },
						clip_px    = img_clip,
						uv_rect    = { 0, 0, 1, 1 },
						fill_color = base.rgba8(255, 255, 255, 255),
						kind       = .Image,
						flags      = { .Nearest },
						tex_slot   = draw_ctx.checker_slot,
					})
					tile_budget += 1
				}
			}
		}
	}

	ui.push_primitive(ctx, base.Primitive_Instance{
		pos_px       = { img_rect.x_px, img_rect.y_px },
		size_px      = { img_rect.width_px, img_rect.height_px },
		borders_px   = base.borders_all(1.0),
		clip_px      = clip,
		uv_rect      = { 0, 0, 1, 1 },
		fill_color   = base.rgba8(255, 255, 255, 255),
		border_color = draw_ctx.border_color,
		kind         = .Image,
		flags        = { .Nearest } if draw_ctx.use_nearest else {},
		tex_slot     = draw_ctx.tex_slot,
	})
}

viewer_load_textures :: proc(rhi: ^gfx.State, state: ^Image_Viewer_State) {
	// In the exe, so it starts from any folder
	state.textures[0], _ = gfx.image_load_from_bytes(rhi, #load("../../assets/test/kodim23.png"))
	state.textures[1], _ = gfx.image_load_from_bytes(rhi, #load("../../assets/test/dice.qoi"))
	state.textures[2], _ = gfx.image_load_from_bytes(rhi, #load("../../assets/test/dice.png"))
	state.tex_checker = make_checker_texture(rhi)
}

// `px_per_texel` counts screen pixels. The middle of the view stays in place.
viewer_zoom_to :: proc(view: ^ui.Canvas_View, rect: base.Rect, dpi_scale: f32, px_per_texel: f64) {
	if rect.width_px <= 0 || rect.height_px <= 0 do return
	middle_px := [2]f32{ rect.x_px + rect.width_px * 0.5, rect.y_px + rect.height_px * 0.5 }
	middle    := ui.canvas_to_world(ui.canvas_map(view^, rect, dpi_scale), middle_px)
	view.lp_per_unit = px_per_texel / f64(dpi_scale)
	view.moved       = true
	ui.canvas_hold(view, rect, dpi_scale, middle, middle_px)
}

viewer_frame :: proc(host: ^fw.App, state: ^Image_Viewer_State) {
	if state.device_generation != host.device_generation {
		state.device_generation = host.device_generation
		viewer_load_textures(&host.rhi, state) // The GPU was reset
	}

	kit := fw.app_kit(host)
	ctx := kit.ui
	if state.active_idx != state.prev_idx {
		state.prev_idx   = state.active_idx
		state.view.moved = false // Fit the new image
	}

	tex := state.textures[state.active_idx]
	tex_w, tex_h, _, has_tex := gfx.texture_info(&host.rhi, tex)
	size_texels  := [2]f64{ f64(tex_w), f64(tex_h) }
	cursor_texel := [2]i32{ -1, -1 }

	if fw.kit_col(kit, { id = "root", width = ui.size_grow(), height = ui.size_grow(), pad_lp = { 12, 10 }, gap_lp = 8 }) {
		view_id      := ui.id_from_string(ctx, "viewport")
		view_rect, _ := ui.last_rect(ctx, view_id)

		if fw.kit_row(kit, { id = "bar", width = ui.size_grow(), gap_lp = 8, cross_align = .Center, flags = { .Wrap_Children } }) {
			fw.kit_heading(kit, "Image Viewer", 14.0)
			_ = fw.kit_segmented(kit, "img_pick", state.names[:], &state.active_idx)
			if fw.kit_button(kit, "Fit", { size = .Sm }).clicked {
				state.view.moved = false
			}
			if fw.kit_button(kit, "1:1", { size = .Sm }).clicked do viewer_zoom_to(&state.view, view_rect, ctx.dpi_scale, 1)
			if fw.kit_button(kit, "4x",  { size = .Sm }).clicked do viewer_zoom_to(&state.view, view_rect, ctx.dpi_scale, 4)
			if fw.kit_button(kit, "16x", { size = .Sm }).clicked do viewer_zoom_to(&state.view, view_rect, ctx.dpi_scale, 16)
			fw.kit_switch(kit, "Pixel Grid >=4x", &state.auto_nearest)
			fw.kit_switch(kit, "Alpha Grid", &state.show_checker)
			fw.kit_spacer(kit)
			if fw.kit_button(kit, "DevTools (F11)", { variant = .Ghost, size = .Sm, selected = host.debug_hud.open }).clicked {
				host.debug_hud.open = !host.debug_hud.open
			}
		}

		view_sig := ui.canvas_input(ctx, view_id, &state.view, VIEWER_CANVAS)
		is_ready := has_tex && view_sig.prev_rect.width_px > 0 && view_sig.prev_rect.height_px > 0
		if is_ready {
			if !state.view.moved {
				fit_desc         := VIEWER_CANVAS
				fit_desc.zoom_max = VIEWER_FIT_ZOOM_MAX
				ui.canvas_fit(&state.view, view_sig.prev_rect, ctx.dpi_scale, fit_desc, {}, size_texels)
			}
			m := ui.canvas_map(state.view, view_sig.prev_rect, ctx.dpi_scale)
			for axis in 0 ..< 2 {
				keep := VIEWER_KEEP_LP / state.view.lp_per_unit[axis]
				state.view.origin[axis] = clamp(state.view.origin[axis], keep - f64(m.size_px[axis]) / m.px_per_unit[axis], size_texels[axis] - keep)
			}
			m.origin = state.view.origin

			at := ui.canvas_to_world(m, host.input.mouse_pos_px)
			if view_sig.hovered && at.x >= 0 && at.y >= 0 && at.x < size_texels.x && at.y < size_texels.y {
				cursor_texel = { i32(at.x), i32(at.y) }
			}
		}
		px_per_texel := state.view.lp_per_unit.x * f64(ctx.dpi_scale)
		use_nearest  := state.auto_nearest && px_per_texel >= 4

		tex_slot, _     := gfx.texture_slot(&host.rhi, tex)
		checker_slot, _ := gfx.texture_slot(&host.rhi, state.tex_checker)
		draw_ctx        := new(Viewport_Draw_Ctx, context.temp_allocator)
		draw_ctx^ = Viewport_Draw_Ctx{
			view         = state.view,
			size_texels  = size_texels,
			tex_slot     = tex_slot,
			checker_slot = checker_slot,
			use_nearest  = use_nearest,
			show_checker = state.show_checker,
			border_color = kit.theme.edge2,
		}

		if ui.box(ctx, .Row, {
			id_override      = view_id,
			flags            = ui.CANVAS_FLAGS,
			width            = ui.size_grow(),
			height           = ui.size_grow(),
			style            = fw.style_well(kit.theme),
			custom_draw      = viewport_draw_callback if is_ready else nil,
			custom_draw_data = draw_ctx,
		}) {}

		if fw.kit_row(kit, { id = "status", width = ui.size_grow(), gap_lp = 12, cross_align = .Center }) {
			filter_str := "Nearest (Pixel Grid)" if use_nearest else "Bilinear"
			fw.kit_mono_f(kit, "%s  |  %dx%d  |  Zoom %.0f%%  |  %s", state.names[state.active_idx], tex_w, tex_h, px_per_texel * 100.0, filter_str, tone = .Secondary, size_lp = 11.0)
			fw.kit_spacer(kit)
			if cursor_texel.x >= 0 {
				fw.kit_mono_f(kit, "Texel (%d, %d)", cursor_texel.x, cursor_texel.y, tone = .Accent, size_lp = 11.0)
			} else {
				fw.kit_mono(kit, "Wheel = zoom to cursor  |  Drag = pan  |  F11 = DevTools", .Dim, 11.0)
			}
		}
	}
}

main :: proc() {
	host: fw.App
	if !fw.app_init(&host, { width = ui.size_lp(1120), height = ui.size_lp(720), title = "Demo — GPU Image Viewer", options = { .Quit_On_Escape }, devtools = .Always }) {
		fmt.eprintln("demo_image: app_init failed")
		return
	}
	defer fw.app_shutdown(&host)

	state := Image_Viewer_State{
		names        = { "kodim23.png", "dice.qoi", "dice.png" },
		active_idx   = 0,
		prev_idx     = 0,
		auto_nearest = true,
		show_checker = true,
	}
	viewer_load_textures(&host.rhi, &state)

	fw.app_run(&host, &state, viewer_frame)
}
