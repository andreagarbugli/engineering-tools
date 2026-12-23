package main

import "core:fmt"
import "core:math"
import fw "../../framework"
import "../../framework/base"
import "../../framework/gfx"
import "../../framework/ui"

// =================================================================================================
// Demo: frosted and liquid glass
// =================================================================================================

Effects_Demo_State :: struct {
	backdrop_mode:   int, // 0 = photo, 1 = aurora, 2 = grid
	animate_bg:      bool,
	phase_rad:       f32,

	frost_blur_lp:   f32,
	liquid_refract:  f32, // 0..2
	glass_tint_a:    f32, // 0..0.75
	specular_a:      f32, // 0..1
	corner_radius:   f32, // Logical px
	dark_glass:      bool,
	prev_dark_glass: bool,

	// Physical px
	pos_initialized: bool,
	ctrl_pos_px:     [2]f32,
	lens_pos_px:     [2]f32,
	pill_pos_px:     [2]f32,

	tex_photo:       gfx.Texture_Handle,

	device_generation: u32,
}

PHOTO_PNG :: #load("../../assets/test/kodim23.png") // In the exe, so it starts from any folder

// Glass reads what is on screen, so the backdrop needs no texture.
draw_backdrop :: proc(host: ^fw.App, state: ^Effects_Demo_State) {
	w := host.ui.viewport_size_px.x
	h := host.ui.viewport_size_px.y
	bg_prims: [128]base.Primitive_Instance
	count := 0

	switch state.backdrop_mode {
	case 0: // Photo
		if photo_slot, ok := gfx.texture_slot(&host.rhi, state.tex_photo); ok {
			pw, ph, _, _ := gfx.texture_info(&host.rhi, state.tex_photo)
			img_aspect  := f32(pw) / max(f32(ph), 1.0)
			view_aspect := w / max(h, 1.0)
			uv := [4]f32{ 0, 0, 1, 1 }
			if view_aspect > img_aspect {
				keep := img_aspect / view_aspect
				pad  := (1.0 - keep) * 0.5
				uv    = { 0, pad, 1, 1 - pad }
			} else {
				keep := view_aspect / img_aspect
				pad  := (1.0 - keep) * 0.5
				uv    = { pad, 0, 1 - pad, 1 }
			}
			bg_prims[count] = base.Primitive_Instance{
				pos_px     = { 0, 0 },
				size_px    = { w, h },
				uv_rect    = uv,
				fill_color = base.rgba8(255, 255, 255, 255),
				kind       = .Image,
				tex_slot   = photo_slot,
			}
			count += 1
		}

	case 1: // Aurora
		bg_prims[count] = base.Primitive_Instance{
			pos_px         = { 0, 0 },
			size_px        = { w, h },
			grad_stop      = 0.55,
			fill_color     = base.hex_rgba(0x0b1024),
			fill_color_mid = base.hex_rgba(0x161233),
			fill_color_end = base.hex_rgba(0x091a24),
			kind           = .Rect,
		}
		count += 1

		Orb :: struct { cx, cy, rx, ry, rad: f32, col: base.Color, speed: f32 }
		orbs := [?]Orb{
			{ 0.25, 0.35, 0.14, 0.10, 260, base.rgba8(255, 70, 165, 215),  1.0 },
			{ 0.72, 0.30, 0.12, 0.14, 290, base.rgba8(48, 210, 255, 205), -0.8 },
			{ 0.52, 0.72, 0.16, 0.08, 280, base.rgba8(221, 222, 75, 195),  0.7 },
			{ 0.80, 0.74, 0.10, 0.12, 230, base.rgba8(148, 92, 255, 215), -1.1 },
			{ 0.18, 0.75, 0.10, 0.10, 220, base.rgba8(56, 224, 175, 200),  0.9 },
		}
		for orb in orbs {
			ox := w * (orb.cx + orb.rx * math.cos(state.phase_rad * orb.speed))
			oy := h * (orb.cy + orb.ry * math.sin(state.phase_rad * orb.speed * 1.3))
			bg_prims[count] = base.Primitive_Instance{
				pos_px           = { ox - orb.rad * 0.5, oy - orb.rad * 0.5 },
				size_px          = { orb.rad, orb.rad },
				radii_px         = base.radii_all(orb.rad * 0.5),
				shadow_blur_px   = orb.rad * 0.55,
				shadow_color     = orb.col,
				fill_color       = orb.col,
				kind             = .Rect,
			}
			count += 1
		}

		// Rings and lines, to see the refraction
		for ring_idx in 0 ..< 14 {
			t  := f32(ring_idx) / 14.0
			y0 := h * (0.12 + 0.76 * t) + math.sin(state.phase_rad + t * 6.0) * 18.0
			bg_prims[count] = base.Primitive_Instance{
				pos_px     = { 0, y0 },
				size_px    = { w, y0 + math.cos(state.phase_rad * 0.7 + t * 4.0) * 40.0 },
				radii_px   = { 2.0, 0, 0, 0 },
				fill_color = base.rgba8(255, 255, 255, 42),
				kind       = .Capsule,
			}
			count += 1
		}

	case 2: // Grid
		bg_prims[count] = base.Primitive_Instance{
			pos_px         = { 0, 0 },
			size_px        = { w, h },
			grad_stop      = 1.0,
			fill_color     = base.hex_rgba(0x11131a),
			fill_color_end = base.hex_rgba(0x1c2030),
			kind           = .Rect,
		}
		count += 1

		step := f32(44.0)
		for gx := f32(0); gx < w && count < len(bg_prims) - 4; gx += step {
			accent := int(gx / step) % 4 == 0
			bg_prims[count] = base.Primitive_Instance{
				pos_px     = { gx, 0 },
				size_px    = { 2.0 if accent else 1.0, h },
				fill_color = base.rgba8(221, 222, 75, 160) if accent else base.rgba8(140, 160, 210, 75),
				kind       = .Rect,
			}
			count += 1
		}
		for gy := f32(0); gy < h && count < len(bg_prims) - 4; gy += step {
			accent := int(gy / step) % 4 == 0
			bg_prims[count] = base.Primitive_Instance{
				pos_px     = { 0, gy },
				size_px    = { w, 2.0 if accent else 1.0 },
				fill_color = base.rgba8(71, 197, 205, 160) if accent else base.rgba8(140, 160, 210, 75),
				kind       = .Rect,
			}
			count += 1
		}
	}

	for prim in bg_prims[:count] do ui.push_primitive(&host.ui, prim)
}

Glass_Draw_Ctx :: struct {
	radii_lp:     f32,
	blur_lp:      f32,
	refract:      f32,
	tint:         base.Color,
	specular:     base.Color,
	border_color: base.Color,
	shadow_color: base.Color,
	shadow_blur:  f32,
}

glass_surface_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
	draw_ctx := cast(^Glass_Draw_Ctx)user_data
	if draw_ctx == nil do return

	scale := max(ctx.dpi_scale, 0.25)
	rect  := box.rect

	ui.push_primitive(ctx, base.Primitive_Instance{
		pos_px           = { rect.x_px, rect.y_px },
		size_px          = { rect.width_px, rect.height_px },
		radii_px         = base.radii_all(draw_ctx.radii_lp * scale),
		borders_px       = base.borders_all(1.0),
		clip_px          = box.clip_px,
		shadow_offset_px = { 0, 10.0 * scale },
		shadow_blur_px   = draw_ctx.shadow_blur * scale,
		grad_stop        = draw_ctx.refract,
		fill_color       = draw_ctx.tint,
		fill_color_mid   = draw_ctx.specular,
		border_color     = draw_ctx.border_color,
		shadow_color     = draw_ctx.shadow_color,
		inset_px         = draw_ctx.blur_lp * scale,
		kind             = .Image,
		flags            = { .Glass },
		tex_slot         = gfx.TEXTURE_SLOT_SCENE,
	})
}

attach_glass_backdrop :: proc(
	ctx:          ^ui.State,
	radii_lp:     f32,
	blur_lp:      f32,
	refract:      f32,
	tint:         base.Color,
	specular:     base.Color,
	border_color: base.Color,
	shadow_blur:  f32 = 24.0,
) {
	box_idx  := ctx.parent_stack[ctx.parent_depth - 1]
	draw_ctx := new(Glass_Draw_Ctx, context.temp_allocator)
	draw_ctx^ = Glass_Draw_Ctx{
		radii_lp     = radii_lp,
		blur_lp      = blur_lp,
		refract      = refract,
		tint         = tint,
		specular     = specular,
		border_color = border_color,
		shadow_color = base.rgba8(0, 0, 0, 145),
		shadow_blur  = shadow_blur,
	}
	ctx.box_draws[box_idx].custom_draw      = glass_surface_draw
	ctx.box_draws[box_idx].custom_draw_data = draw_ctx
}

effects_frame :: proc(host: ^fw.App, state: ^Effects_Demo_State) {
	if state.device_generation != host.device_generation {
		state.device_generation = host.device_generation
		state.tex_photo, _      = gfx.image_load_from_bytes(&host.rhi, PHOTO_PNG)
	}

	if state.animate_bg {
		state.phase_rad += host.ui.dt_s * 1.15
		ui.request_redraw(&host.ui)
	}

	if state.dark_glass != state.prev_dark_glass {
		state.prev_dark_glass = state.dark_glass
		host.theme = fw.theme_make_dark() if state.dark_glass else fw.theme_make_light()
	}

	kit   := fw.app_kit(host)
	scale := max(host.ui.dpi_scale, 0.25)

	Backdrop_Ctx :: struct { host: ^fw.App, state: ^Effects_Demo_State }
	backdrop_ctx := new(Backdrop_Ctx, context.temp_allocator)
	backdrop_ctx^ = { host, state }
	_ = ui.push_box(&host.ui, {
		id            = ui.id_from_string(&host.ui, "backdrop_full"),
		flags         = { .Floating },
		floating_rect = { 0, 0, host.ui.viewport_size_px.x, host.ui.viewport_size_px.y },
		custom_draw   = proc(ctx: ^ui.State, box: ^ui.Box, data: rawptr) {
			ctx := cast(^Backdrop_Ctx)data
			draw_backdrop(ctx.host, ctx.state)
		},
		custom_draw_data = backdrop_ctx,
	})

	ctrl_w := 330.0 * scale
	ctrl_h := 426.0 * scale
	lens_w := 240.0 * scale
	lens_h := 240.0 * scale
	pill_w := 340.0 * scale
	pill_h := 64.0  * scale
	if !state.pos_initialized {
		state.ctrl_pos_px     = { 28.0 * scale, 28.0 * scale }
		state.lens_pos_px     = { max(host.ui.viewport_size_px.x * 0.56, 390.0 * scale), 90.0 * scale }
		state.pill_pos_px     = { max((host.ui.viewport_size_px.x - pill_w) * 0.5, 24.0 * scale), max(host.ui.viewport_size_px.y - pill_h - 32.0 * scale, 40.0 * scale) }
		state.pos_initialized = true
	}

	clamp_pos :: proc(pos: ^[2]f32, w, h: f32, vp: [2]f32) {
		pos.x = clamp(pos.x, 8.0, max(vp.x - w - 8.0, 8.0))
		pos.y = clamp(pos.y, 8.0, max(vp.y - h - 8.0, 8.0))
	}
	clamp_pos(&state.ctrl_pos_px, ctrl_w, ctrl_h, host.ui.viewport_size_px)
	clamp_pos(&state.lens_pos_px, lens_w, lens_h, host.ui.viewport_size_px)
	clamp_pos(&state.pill_pos_px, pill_w, pill_h, host.ui.viewport_size_px)

	glass_tint := base.rgba8(14, 16, 24, u8(state.glass_tint_a * 255.0)) if state.dark_glass else base.rgba8(245, 248, 255, u8(state.glass_tint_a * 255.0))
	spec_color := base.rgba8(255, 255, 255, u8(state.specular_a * 255.0))
	rim_border := base.rgba8(255, 255, 255, 58)

	// 1. Controls
	ctrl_rect := base.Rect{ math.round(state.ctrl_pos_px.x), math.round(state.ctrl_pos_px.y), math.round(ctrl_w), math.round(ctrl_h) }
	if ui.floating_col(&host.ui, ctrl_rect, { id = "acrylic_card", pad_lp = { 16, 14 }, gap_lp = 9, flags = { .Clip_Children } }) {
		attach_glass_backdrop(&host.ui, state.corner_radius, state.frost_blur_lp, state.liquid_refract * 0.45, glass_tint, spec_color, rim_border)

		hdr_id  := ui.id_from_string(&host.ui, "ctrl_drag")
		hdr_sig := ui.interact(&host.ui, hdr_id, { .Clickable, .Draggable })
		if hdr_sig.dragging {
			state.ctrl_pos_px += hdr_sig.drag_delta_px
			host.ui.desired_cursor = .Hand
		} else if hdr_sig.hovered {
			host.ui.desired_cursor = .Hand
		}
		if ui.row(&host.ui, { id_override = hdr_id, width = ui.size_grow(), gap_lp = 6, cross_align = .Center, flags = { .Clickable, .Draggable } }) {
			fw.kit_heading(kit, "Frosted Acrylic & Liquid Glass", 13.5)
			fw.kit_spacer(kit)
			fw.kit_badge(kit, "DRAG", .Accent)
		}

		bg_modes := [?]string{ "Photo", "Aurora", "Grid" }
		_ = fw.kit_segmented(kit, "bg_mode", bg_modes[:], &state.backdrop_mode)

		fw.kit_label(kit, "Frost Blur Radius (px)", .Secondary)
		_ = fw.kit_slider(kit, "s_blur", &state.frost_blur_lp, f32(0.0), f32(22.0), "%.1f px")

		fw.kit_label(kit, "Liquid Rim Refraction & Prism", .Secondary)
		_ = fw.kit_slider(kit, "s_refract", &state.liquid_refract, f32(0.0), f32(2.2), "%.2fx")

		fw.kit_label(kit, "Glass Tint Wash Opacity", .Secondary)
		_ = fw.kit_slider(kit, "s_tint", &state.glass_tint_a, f32(0.0), f32(0.75), "%.2f")

		fw.kit_label(kit, "Fresnel Specular Rim", .Secondary)
		_ = fw.kit_slider(kit, "s_spec", &state.specular_a, f32(0.0), f32(1.0), "%.2f")

		fw.kit_label(kit, "Corner Radius", .Secondary)
		_ = fw.kit_slider(kit, "s_rad", &state.corner_radius, f32(4.0), f32(36.0), "%.0f px")

		if fw.kit_row(kit, { id = "toggles", width = ui.size_grow(), gap_lp = 10, cross_align = .Center, flags = { .Wrap_Children } }) {
			fw.kit_switch(kit, "Dark Glass", &state.dark_glass)
			fw.kit_switch(kit, "Animate BG", &state.animate_bg)
		}
		if fw.kit_row(kit, { id = "hud_row", width = ui.size_grow(), gap_lp = 8, cross_align = .Center }) {
			if fw.kit_button(kit, "DevTools (F11)", { size = .Sm, selected = host.debug_hud.open }).clicked {
				host.debug_hud.open = !host.debug_hud.open
			}
			fw.kit_spacer(kit)
			fw.kit_mono(kit, fmt.tprintf("%d scene copies", host.rhi.frame_scene_copies), .Dim, 10.5)
		}
	}

	// 2. Lens
	lens_rect := base.Rect{ math.round(state.lens_pos_px.x), math.round(state.lens_pos_px.y), math.round(lens_w), math.round(lens_h) }
	lens_id   := ui.id_from_string(&host.ui, "liquid_lens")
	lens_sig  := ui.interact(&host.ui, lens_id, { .Clickable, .Draggable })
	if lens_sig.dragging {
		state.lens_pos_px += lens_sig.drag_delta_px
		host.ui.desired_cursor = .Hand
	} else if lens_sig.hovered {
		host.ui.desired_cursor = .Hand
	}
	if ui.floating_col(&host.ui, lens_rect, { id_override = lens_id, pad_lp = { 16, 16 }, cross_align = .Center, flags = { .Clickable, .Draggable, .Clip_Children } }) {
		lens_tint := base.rgba8(255, 255, 255, 18)
		attach_glass_backdrop(&host.ui, 120.0, 0.0, max(state.liquid_refract * 1.25, 0.4), lens_tint, spec_color, base.rgba8(255, 255, 255, 85), 28.0)
		fw.kit_spacer(kit)
		fw.kit_heading(kit, "Liquid Glass Lens", 13.0)
		fw.kit_mono(kit, "Drag over photo / grid", .Primary, 10.5)
		fw.kit_spacer(kit)
	}

	// 3. Bottom bar
	pill_rect := base.Rect{ math.round(state.pill_pos_px.x), math.round(state.pill_pos_px.y), math.round(pill_w), math.round(pill_h) }
	pill_id   := ui.id_from_string(&host.ui, "liquid_dock")
	pill_sig  := ui.interact(&host.ui, pill_id, { .Clickable, .Draggable })
	if pill_sig.dragging {
		state.pill_pos_px += pill_sig.drag_delta_px
		host.ui.desired_cursor = .Hand
	} else if pill_sig.hovered {
		host.ui.desired_cursor = .Hand
	}
	if ui.floating_col(&host.ui, pill_rect, { id_override = pill_id, pad_lp = { 16, 12 }, cross_align = .Center, flags = { .Clickable, .Draggable, .Clip_Children } }) {
		pill_tint := base.rgba8(18, 22, 32, 85) if state.dark_glass else base.rgba8(255, 255, 255, 70)
		attach_glass_backdrop(&host.ui, 32.0, max(state.frost_blur_lp * 0.7, 4.0), state.liquid_refract * 0.9, pill_tint, spec_color, base.rgba8(255, 255, 255, 80), 22.0)
		if fw.kit_row(kit, { id = "dock_btns", width = ui.size_grow(), height = ui.size_grow(), gap_lp = 8, cross_align = .Center }) {
			fw.kit_badge(kit, "LIQUID", .Accent)
			if fw.kit_button(kit, "Photo", { variant = .Ghost, size = .Sm, selected = state.backdrop_mode == 0 }).clicked {
				state.backdrop_mode = 0
			}
			if fw.kit_button(kit, "Aurora", { variant = .Ghost, size = .Sm, selected = state.backdrop_mode == 1 }).clicked {
				state.backdrop_mode = 1
			}
			if fw.kit_button(kit, "Grid", { variant = .Ghost, size = .Sm, selected = state.backdrop_mode == 2 }).clicked {
				state.backdrop_mode = 2
			}
		}
	}
}

main :: proc() {
	host: fw.App
	if !fw.app_init(&host, { width = ui.size_lp(1200), height = ui.size_lp(740), title = "Demo — Frosted & Liquid Glass Effects", options = { .Quit_On_Escape }, devtools = .Always }) {
		fmt.eprintln("demo_effects: app_init failed")
		return
	}
	defer fw.app_shutdown(&host)

	state := Effects_Demo_State{
		backdrop_mode  = 0,
		animate_bg     = true,
		frost_blur_lp  = 11.0,
		liquid_refract = 1.15,
		glass_tint_a   = 0.32,
		specular_a     = 0.72,
		corner_radius   = 18.0,
		dark_glass      = true,
		prev_dark_glass = true,
	}
	state.tex_photo, _ = gfx.image_load_from_bytes(&host.rhi, PHOTO_PNG)

	fw.app_run(&host, &state, effects_frame)
}
