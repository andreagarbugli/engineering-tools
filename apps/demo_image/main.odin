package main

import "core:fmt"
import "core:math"
import fw "../../framework"

// =================================================================================================
// Demo: GPU Image Viewer (Cursor-Anchored Zoom, Drag-Pan, Pixel Grid, Alpha Checkerboard, F11 HUD)
// =================================================================================================

Image_Viewer_State :: struct {
	textures:         [3]fw.RHI_Texture_Handle,
	names:            [3]string,
	active_idx:       int,
	prev_idx:         int,
	zoom:             f32,
	pan_px:           [2]f32,
	auto_nearest:     bool,
	show_checker:     bool,
	tex_checker:      fw.RHI_Texture_Handle,
	device_generation: u32,
}

load_test_asset :: proc(rhi: ^fw.RHI_State, rel_path: string) -> fw.RHI_Texture_Handle {
	if tex, ok := fw.image_load_from_file(rhi, rel_path); ok do return tex
	if tex, ok := fw.image_load_from_file(rhi, fmt.tprintf("../%s", rel_path)); ok do return tex
	return fw.RHI_TEXTURE_NIL
}

CHECKER_TILE_PX :: 128

make_checker_texture :: proc(rhi: ^fw.RHI_State) -> fw.RHI_Texture_Handle {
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
	tex, _ := fw.rhi_texture_create(rhi, {
		width_px      = CHECKER_TILE_PX,
		height_px     = CHECKER_TILE_PX,
		filter        = .Nearest,
		initial_rgba8 = pixels,
	})
	return tex
}

Viewport_Draw_Ctx :: struct {
	img_rect:      fw.UI_Rect,
	tex_slot:      u16,
	checker_slot:  u16,
	use_nearest:   bool,
	show_checker:  bool,
	border_color:  fw.Color_Rgba8_Packed,
}

viewport_draw_callback :: proc(ui: ^fw.UI_State, box: ^fw.UI_Box, user_data: rawptr) {
	ctx := cast(^Viewport_Draw_Ctx)user_data
	if ctx == nil do return

	clip := [4]f32{
		max(box.clip_px.x, box.rect.x_px),
		max(box.clip_px.y, box.rect.y_px),
		min(box.clip_px.z, box.rect.x_px + box.rect.width_px),
		min(box.clip_px.w, box.rect.y_px + box.rect.height_px),
	}
	if clip.z <= clip.x || clip.w <= clip.y do return

	// Optional screen-space alpha checkerboard tiled only over the visible image bounds
	if ctx.show_checker && ctx.checker_slot != 0 {
		img_clip := [4]f32{
			max(clip.x, ctx.img_rect.x_px),
			max(clip.y, ctx.img_rect.y_px),
			min(clip.z, ctx.img_rect.x_px + ctx.img_rect.width_px),
			min(clip.w, ctx.img_rect.y_px + ctx.img_rect.height_px),
		}
		if img_clip.z > img_clip.x && img_clip.w > img_clip.y {
			tile := f32(CHECKER_TILE_PX)
			x_start := math.floor(img_clip.x / tile) * tile
			y_start := math.floor(img_clip.y / tile) * tile
			tile_budget := 0
			for ty := y_start; ty < img_clip.w && tile_budget < 256; ty += tile {
				for tx := x_start; tx < img_clip.z && tile_budget < 256; tx += tile {
					fw.ui_push_primitive(ui, fw.Primitive_Instance{
						pos_px     = { tx, ty },
						size_px    = { tile, tile },
						clip_px    = img_clip,
						uv_rect    = { 0, 0, 1, 1 },
						fill_color = fw.rgba8(255, 255, 255, 255),
						kind       = .Image,
						flags      = { .Nearest },
						tex_slot   = ctx.checker_slot,
					})
					tile_budget += 1
				}
			}
		}
	}

	fw.ui_push_primitive(ui, fw.Primitive_Instance{
		pos_px       = { ctx.img_rect.x_px, ctx.img_rect.y_px },
		size_px      = { ctx.img_rect.width_px, ctx.img_rect.height_px },
		borders_px   = fw.borders_all(1.0),
		clip_px      = clip,
		uv_rect      = { 0, 0, 1, 1 },
		fill_color   = fw.rgba8(255, 255, 255, 255),
		border_color = ctx.border_color,
		kind         = .Image,
		flags        = { .Nearest } if ctx.use_nearest else {},
		tex_slot     = ctx.tex_slot,
	})
}

viewer_load_textures :: proc(rhi: ^fw.RHI_State, state: ^Image_Viewer_State) {
	state.textures[0] = load_test_asset(rhi, "assets/test/kodim23.png")
	state.textures[1] = load_test_asset(rhi, "assets/test/dice.qoi")
	state.textures[2] = load_test_asset(rhi, "assets/test/dice.png")
	state.tex_checker = make_checker_texture(rhi)
}

viewer_frame :: proc(host: ^fw.App, state: ^Image_Viewer_State) {
	if state.device_generation != host.device_generation {
		state.device_generation = host.device_generation
		viewer_load_textures(&host.rhi, state) // The GPU was reset: every texture went with it
	}

	kit := fw.app_kit(host)
	if state.active_idx != state.prev_idx {
		state.prev_idx = state.active_idx
		state.zoom     = 0 // Auto-fit when switching images
		state.pan_px   = {}
	}

	tex := state.textures[state.active_idx]
	tex_w, tex_h, _, has_tex := fw.rhi_texture_info(&host.rhi, tex)
	cursor_texel := [2]i32{ -1, -1 }

	if fw.kit_col(kit, { id = "root", width = fw.size_grow(), height = fw.size_grow(), pad_px = { 12, 10 }, gap_px = 8 }) {
		// Top toolbar
		if fw.kit_row(kit, { id = "bar", width = fw.size_grow(), gap_px = 8, cross_align = .Center, flags = { .Wrap_Children } }) {
			fw.kit_heading(kit, "Image Viewer", 14.0)
			_ = fw.kit_segmented(kit, "img_pick", state.names[:], &state.active_idx)
			if fw.kit_button(kit, "Fit", { size = .Sm }).clicked {
				state.zoom   = 0
				state.pan_px = {}
			}
			if fw.kit_button(kit, "1:1", { size = .Sm }).clicked {
				state.zoom   = 1.0
				state.pan_px = {}
			}
			if fw.kit_button(kit, "4x", { size = .Sm }).clicked {
				state.zoom = 4.0
			}
			if fw.kit_button(kit, "16x", { size = .Sm }).clicked {
				state.zoom = 16.0
			}
			fw.kit_switch(kit, "Pixel Grid >=4x", &state.auto_nearest)
			fw.kit_switch(kit, "Alpha Grid", &state.show_checker)
			fw.kit_spacer(kit)
			if fw.kit_button(kit, "HUD (F11)", { variant = .Ghost, size = .Sm, selected = host.debug_hud.open }).clicked {
				host.debug_hud.open = !host.debug_hud.open
			}
		}

		// Interactive clipped viewport (drag-to-pan + cursor-anchored wheel zoom)
		view_id  := fw.ui_id_from_string(&host.ui, "viewport")
		view_sig := fw.ui_interact(&host.ui, view_id, { .Clickable, .Draggable })

		img_rect: fw.UI_Rect
		if view_sig.rect.width_px <= 0 {
			// First frame before viewport rect is cached: trigger one immediate layout-settled redraw.
			fw.ui_request_redraw(&host.ui)
		} else if has_tex {
			view_center := [2]f32{
				view_sig.rect.x_px + view_sig.rect.width_px  * 0.5,
				view_sig.rect.y_px + view_sig.rect.height_px * 0.5,
			}
			if state.zoom <= 0 {
				fit_x := (view_sig.rect.width_px  - 32.0) / max(f32(tex_w), 1.0)
				fit_y := (view_sig.rect.height_px - 32.0) / max(f32(tex_h), 1.0)
				state.zoom = clamp(min(fit_x, fit_y), 0.1, 2.0)
			}
			if view_sig.dragging {
				state.pan_px += view_sig.drag_delta_px
				host.ui.desired_cursor = .Hand
			}
			if view_sig.hovered && host.input.wheel_delta.y != 0 {
				mouse_rel    := (host.input.mouse_pos_px - view_center - state.pan_px) / state.zoom
				state.zoom    = clamp(state.zoom * math.pow(1.18, host.input.wheel_delta.y), 0.1, 32.0)
				state.pan_px  = (host.input.mouse_pos_px - view_center) - mouse_rel * state.zoom
				fw.ui_request_redraw(&host.ui)
			}

			img_w := f32(tex_w) * state.zoom
			img_h := f32(tex_h) * state.zoom
			// Some of the image always stays in view, or a long drag loses it for good.
			keep_px  := 48.0 * max(host.ui.dpi_scale, 0.25)
			limit_px := [2]f32{
				max((img_w + view_sig.rect.width_px) * 0.5 - keep_px, 0),
				max((img_h + view_sig.rect.height_px) * 0.5 - keep_px, 0),
			}
			state.pan_px = { clamp(state.pan_px.x, -limit_px.x, limit_px.x), clamp(state.pan_px.y, -limit_px.y, limit_px.y) }
			img_rect = fw.UI_Rect{
				x_px      = math.round(view_center.x - img_w * 0.5 + state.pan_px.x),
				y_px      = math.round(view_center.y - img_h * 0.5 + state.pan_px.y),
				width_px  = math.round(img_w),
				height_px = math.round(img_h),
			}

			if view_sig.hovered && fw.ui_rect_contains(img_rect, host.input.mouse_pos_px) {
				tx := i32((host.input.mouse_pos_px.x - img_rect.x_px) / state.zoom)
				ty := i32((host.input.mouse_pos_px.y - img_rect.y_px) / state.zoom)
				cursor_texel = { clamp(tx, 0, i32(tex_w) - 1), clamp(ty, 0, i32(tex_h) - 1) }
			}
		}

		// Sunken clipped canvas box with custom_draw
		tex_slot, _     := fw.rhi_texture_slot(&host.rhi, tex)
		checker_slot, _ := fw.rhi_texture_slot(&host.rhi, state.tex_checker)
		draw_ctx        := new(Viewport_Draw_Ctx, context.temp_allocator)
		draw_ctx^ = Viewport_Draw_Ctx{
			img_rect     = img_rect,
			tex_slot     = tex_slot,
			checker_slot = checker_slot,
			use_nearest  = state.auto_nearest && state.zoom >= 4.0,
			show_checker = state.show_checker,
			border_color = kit.theme.edge2,
		}

		_ = fw.ui_push_box(&host.ui, {
			id               = view_id,
			flags            = { .Clickable, .Draggable, .Draw_Background, .Draw_Border, .Clip_Children },
			size             = { fw.size_grow(), fw.size_grow() },
			style            = fw.style_well(kit.theme),
			custom_draw      = viewport_draw_callback,
			custom_draw_data = draw_ctx,
		})

		// Bottom status bar
		if fw.kit_row(kit, { id = "status", width = fw.size_grow(), gap_px = 12, cross_align = .Center }) {
			filter_str := "Nearest (Pixel Grid)" if (state.auto_nearest && state.zoom >= 4.0) else "Bilinear"
			fw.kit_mono_f(kit, "%s  |  %dx%d  |  Zoom %.0f%%  |  %s", state.names[state.active_idx], tex_w, tex_h, state.zoom * 100.0, filter_str, tone = .Secondary, size_px = 11.0)
			fw.kit_spacer(kit)
			if cursor_texel.x >= 0 {
				fw.kit_mono_f(kit, "Texel (%d, %d)", cursor_texel.x, cursor_texel.y, tone = .Accent, size_px = 11.0)
			} else {
				fw.kit_mono(kit, "Wheel = zoom to cursor  |  Drag = pan  |  F11 = Telemetry HUD", .Dim, 11.0)
			}
		}
	}
}

main :: proc() {
	host: fw.App
	if !fw.app_init(&host, { width_px = 1120, height_px = 720, title = "Demo — GPU Image Viewer", quit_on_escape = true }) {
		fmt.eprintln("demo_image: app_init failed")
		return
	}
	defer fw.app_shutdown(&host)

	state := Image_Viewer_State{
		names        = { "kodim23.png", "dice.qoi", "dice.png" },
		active_idx   = 0,
		prev_idx     = 0,
		zoom         = 0,
		auto_nearest = true,
		show_checker = true,
	}
	viewer_load_textures(&host.rhi, &state)

	fw.app_run(&host, &state, viewer_frame)
}
