package main

import "core:fmt"
import "core:math"
import fw "../../framework"

// =================================================================================================
// Demo: Modern Translucent, Frosted Acrylic & Liquid Glass Effects (PRIM_FLAG_GLASS + Pattern A RTT)
// =================================================================================================

Effects_Demo_State :: struct {
	backdrop_mode:   int, // 0 = Parrots Photo, 1 = Animated Aurora, 2 = Optical Grid
	animate_bg:      bool,
	phase_rad:       f32,

	// Live material knobs
	frost_blur_px:   f32, // Frosted acrylic card blur radius (px)
	liquid_refract:  f32, // Curved rim refraction strength (0..2)
	glass_tint_a:    f32, // Glass wash opacity (0..0.75)
	specular_a:      f32, // Fresnel specular rim intensity (0..1)
	corner_radius:   f32, // Card corner radius (logical px)
	dark_glass:      bool,
	prev_dark_glass: bool,

	// Draggable floating surface positions (physical px)
	pos_initialized: bool,
	ctrl_pos_px:     [2]f32,
	lens_pos_px:     [2]f32,
	pill_pos_px:     [2]f32,

	// Textures: loaded photo + viewport-sized offscreen backdrop RTT
	tex_photo:       fw.RHI_Texture_Handle,
	tex_backdrop:    fw.RHI_Texture_Handle,
	backdrop_w_px:   u32,
	backdrop_h_px:   u32,
}

load_test_asset :: proc(rhi: ^fw.RHI_State, rel_path: string) -> fw.RHI_Texture_Handle {
	if tex, ok := fw.image_load_from_file(rhi, rel_path); ok do return tex
	if tex, ok := fw.image_load_from_file(rhi, fmt.tprintf("../%s", rel_path)); ok do return tex
	return fw.RHI_TEXTURE_NIL
}

ensure_backdrop_rtt :: proc(rhi: ^fw.RHI_State, state: ^Effects_Demo_State, width_px, height_px: u32) {
	if width_px == 0 || height_px == 0 do return
	if state.tex_backdrop != fw.RHI_TEXTURE_NIL && state.backdrop_w_px == width_px && state.backdrop_h_px == height_px {
		return
	}
	if state.tex_backdrop != fw.RHI_TEXTURE_NIL {
		fw.rhi_texture_destroy(rhi, state.tex_backdrop)
		state.tex_backdrop = fw.RHI_TEXTURE_NIL
	}
	state.tex_backdrop, _ = fw.rhi_texture_create(rhi, {
		width_px      = width_px,
		height_px     = height_px,
		filter        = .Linear,
		render_target = true,
	})
	state.backdrop_w_px = width_px
	state.backdrop_h_px = height_px
}

render_backdrop_rtt :: proc(host: ^fw.App, state: ^Effects_Demo_State, width_px, height_px: u32) {
	ensure_backdrop_rtt(&host.rhi, state, width_px, height_px)
	if state.tex_backdrop == fw.RHI_TEXTURE_NIL do return

	if state.animate_bg {
		state.phase_rad += host.ui.dt_s * 1.15
		fw.ui_request_redraw(&host.ui)
	}

	w := f32(width_px)
	h := f32(height_px)
	bg_prims: [128]fw.Primitive_Instance
	count := 0

	switch state.backdrop_mode {
	case 0: // Parrots photo (cover-fit fullscreen) + subtle animated accent ribbons
		if photo_slot, ok := fw.rhi_texture_slot(&host.rhi, state.tex_photo); ok {
			pw, ph, _, _ := fw.rhi_texture_info(&host.rhi, state.tex_photo)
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
			bg_prims[count] = fw.Primitive_Instance{
				pos_px     = { 0, 0 },
				size_px    = { w, h },
				uv_rect    = uv,
				fill_color = fw.rgba8(255, 255, 255, 255),
				kind       = .Image,
				tex_slot   = photo_slot,
			}
			count += 1
		}

	case 1: // Vibrant Animated Aurora Orbs + Glowing Ribbons
		bg_prims[count] = fw.Primitive_Instance{
			pos_px         = { 0, 0 },
			size_px        = { w, h },
			grad_stop      = 0.55,
			fill_color     = fw.hex_rgba(0x0b1024),
			fill_color_mid = fw.hex_rgba(0x161233),
			fill_color_end = fw.hex_rgba(0x091a24),
			kind           = .Rect,
		}
		count += 1

		Orb :: struct { cx, cy, rx, ry, rad: f32, col: fw.Color_Rgba8_Packed, speed: f32 }
		orbs := [?]Orb{
			{ 0.25, 0.35, 0.14, 0.10, 260, fw.rgba8(255, 70, 165, 215),  1.0 },
			{ 0.72, 0.30, 0.12, 0.14, 290, fw.rgba8(48, 210, 255, 205), -0.8 },
			{ 0.52, 0.72, 0.16, 0.08, 280, fw.rgba8(221, 222, 75, 195),  0.7 },
			{ 0.80, 0.74, 0.10, 0.12, 230, fw.rgba8(148, 92, 255, 215), -1.1 },
			{ 0.18, 0.75, 0.10, 0.10, 220, fw.rgba8(56, 224, 175, 200),  0.9 },
		}
		for orb in orbs {
			ox := w * (orb.cx + orb.rx * math.cos(state.phase_rad * orb.speed))
			oy := h * (orb.cy + orb.ry * math.sin(state.phase_rad * orb.speed * 1.3))
			bg_prims[count] = fw.Primitive_Instance{
				pos_px           = { ox - orb.rad * 0.5, oy - orb.rad * 0.5 },
				size_px          = { orb.rad, orb.rad },
				radii_px         = fw.radii_all(orb.rad * 0.5),
				shadow_blur_px   = orb.rad * 0.55,
				shadow_color     = orb.col,
				fill_color       = orb.col,
				kind             = .Rect,
			}
			count += 1
		}

		// Crisp floating geometric rings & diagonal capsules for refraction clarity
		for ring_idx in 0 ..< 14 {
			t  := f32(ring_idx) / 14.0
			y0 := h * (0.12 + 0.76 * t) + math.sin(state.phase_rad + t * 6.0) * 18.0
			bg_prims[count] = fw.Primitive_Instance{
				pos_px     = { 0, y0 },
				size_px    = { w, y0 + math.cos(state.phase_rad * 0.7 + t * 4.0) * 40.0 },
				radii_px   = { 2.0, 0, 0, 0 },
				fill_color = fw.rgba8(255, 255, 255, 42),
				kind       = .Capsule,
			}
			count += 1
		}

	case 2: // High-Contrast Optical Calibration Grid (makes curved liquid refraction unmistakable!)
		bg_prims[count] = fw.Primitive_Instance{
			pos_px         = { 0, 0 },
			size_px        = { w, h },
			grad_stop      = 1.0,
			fill_color     = fw.hex_rgba(0x11131a),
			fill_color_end = fw.hex_rgba(0x1c2030),
			kind           = .Rect,
		}
		count += 1

		step := f32(44.0)
		for gx := f32(0); gx < w && count < len(bg_prims) - 4; gx += step {
			accent := int(gx / step) % 4 == 0
			bg_prims[count] = fw.Primitive_Instance{
				pos_px     = { gx, 0 },
				size_px    = { 2.0 if accent else 1.0, h },
				fill_color = fw.rgba8(221, 222, 75, 160) if accent else fw.rgba8(140, 160, 210, 75),
				kind       = .Rect,
			}
			count += 1
		}
		for gy := f32(0); gy < h && count < len(bg_prims) - 4; gy += step {
			accent := int(gy / step) % 4 == 0
			bg_prims[count] = fw.Primitive_Instance{
				pos_px     = { 0, gy },
				size_px    = { w, 2.0 if accent else 1.0 },
				fill_color = fw.rgba8(71, 197, 205, 160) if accent else fw.rgba8(140, 160, 210, 75),
				kind       = .Rect,
			}
			count += 1
		}
	}

	fw.rhi_submit_to_texture(&host.rhi, state.tex_backdrop, bg_prims[:count], { 0.05, 0.06, 0.09, 1.0 })
}

Glass_Draw_Ctx :: struct {
	tex_slot:     u16,
	vp_size_px:   [2]f32,
	radii_px:     f32,
	blur_px:      f32,
	refract:      f32,
	tint:         fw.Color_Rgba8_Packed,
	specular:     fw.Color_Rgba8_Packed,
	border_color: fw.Color_Rgba8_Packed,
	shadow_color: fw.Color_Rgba8_Packed,
	shadow_blur:  f32,
}

glass_surface_draw :: proc(ui: ^fw.UI_State, box: ^fw.UI_Box, user_data: rawptr) {
	ctx := cast(^Glass_Draw_Ctx)user_data
	if ctx == nil || ctx.tex_slot == 0 do return

	scale := max(ui.dpi_scale, 0.25)
	rect  := box.rect
	inv_w := 1.0 / max(ctx.vp_size_px.x, 1.0)
	inv_h := 1.0 / max(ctx.vp_size_px.y, 1.0)
	uv    := [4]f32{
		rect.x_px * inv_w,
		rect.y_px * inv_h,
		(rect.x_px + rect.width_px) * inv_w,
		(rect.y_px + rect.height_px) * inv_h,
	}

	fw.ui_push_primitive(ui, fw.Primitive_Instance{
		pos_px           = { rect.x_px, rect.y_px },
		size_px          = { rect.width_px, rect.height_px },
		radii_px         = fw.radii_all(ctx.radii_px * scale),
		borders_px       = fw.borders_all(1.0),
		clip_px          = box.clip_px,
		uv_rect          = uv,
		shadow_offset_px = { 0, 10.0 * scale },
		shadow_blur_px   = ctx.shadow_blur * scale,
		grad_stop        = ctx.refract,
		fill_color       = ctx.tint,
		fill_color_mid   = ctx.specular,
		border_color     = ctx.border_color,
		shadow_color     = ctx.shadow_color,
		inset_px         = ctx.blur_px * scale,
		kind             = .Image,
		flags            = { .Glass },
		tex_slot         = ctx.tex_slot,
	})
}

attach_glass_backdrop :: proc(
	ui:           ^fw.UI_State,
	tex_slot:     u16,
	radii_px:     f32,
	blur_px:      f32,
	refract:      f32,
	tint:         fw.Color_Rgba8_Packed,
	specular:     fw.Color_Rgba8_Packed,
	border_color: fw.Color_Rgba8_Packed,
	shadow_blur:  f32 = 24.0,
) {
	box_idx := ui.parent_stack[ui.parent_depth - 1]
	ctx     := new(Glass_Draw_Ctx, context.temp_allocator)
	ctx^ = Glass_Draw_Ctx{
		tex_slot     = tex_slot,
		vp_size_px   = ui.viewport_size_px,
		radii_px     = radii_px,
		blur_px      = blur_px,
		refract      = refract,
		tint         = tint,
		specular     = specular,
		border_color = border_color,
		shadow_color = fw.rgba8(0, 0, 0, 145),
		shadow_blur  = shadow_blur,
	}
	ui.box_draws[box_idx].custom_draw      = glass_surface_draw
	ui.box_draws[box_idx].custom_draw_data = ctx
}

effects_frame :: proc(host: ^fw.App, state: ^Effects_Demo_State) {
	if fw.input_consume_key_press(&host.os.events, .Escape) {
		host.os.should_quit = true
		return
	}

	vp_w := u32(max(host.ui.viewport_size_px.x, 1.0))
	vp_h := u32(max(host.ui.viewport_size_px.y, 1.0))
	render_backdrop_rtt(host, state, vp_w, vp_h)

	if state.dark_glass != state.prev_dark_glass {
		state.prev_dark_glass = state.dark_glass
		host.theme = fw.theme_make_dark() if state.dark_glass else fw.theme_make_light()
	}

	kit   := fw.app_kit(host)
	scale := max(host.ui.dpi_scale, 0.25)
	backdrop_slot, _ := fw.rhi_texture_slot(&host.rhi, state.tex_backdrop)

	// 1. Fullscreen backdrop image
	_ = fw.ui_push_box(&host.ui, {
		id            = fw.ui_id_from_string(&host.ui, "backdrop_full"),
		flags         = { .Floating },
		floating_rect = { 0, 0, host.ui.viewport_size_px.x, host.ui.viewport_size_px.y },
		custom_draw   = proc(ui: ^fw.UI_State, box: ^fw.UI_Box, data: rawptr) {
			slot := u16(uintptr(data))
			fw.ui_push_primitive(ui, fw.Primitive_Instance{
				pos_px     = { box.rect.x_px, box.rect.y_px },
				size_px    = { box.rect.width_px, box.rect.height_px },
				clip_px    = box.clip_px,
				uv_rect    = { 0, 0, 1, 1 },
				fill_color = fw.rgba8(255, 255, 255, 255),
				kind       = .Image,
				tex_slot   = slot,
			})
		},
		custom_draw_data = rawptr(uintptr(backdrop_slot)),
	})

	// Initial floating glass card positions
	ctrl_w := 330.0 * scale
	ctrl_h := 410.0 * scale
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

	glass_tint := fw.rgba8(14, 16, 24, u8(state.glass_tint_a * 255.0)) if state.dark_glass else fw.rgba8(245, 248, 255, u8(state.glass_tint_a * 255.0))
	spec_color := fw.rgba8(255, 255, 255, u8(state.specular_a * 255.0))
	rim_border := fw.rgba8(255, 255, 255, 58)

	// 2. Draggable Frosted Acrylic Controls Card
	ctrl_rect := fw.UI_Rect{ math.round(state.ctrl_pos_px.x), math.round(state.ctrl_pos_px.y), math.round(ctrl_w), math.round(ctrl_h) }
	if fw.ui_floating_col(&host.ui, { id = "acrylic_card", floating_rect = ctrl_rect, pad_px = { 16, 14 }, gap_px = 9, flags = { .Clip_Children } }) {
		attach_glass_backdrop(&host.ui, backdrop_slot, state.corner_radius, state.frost_blur_px, state.liquid_refract * 0.45, glass_tint, spec_color, rim_border)

		hdr_id  := fw.ui_id_from_string(&host.ui, "ctrl_drag")
		hdr_sig := fw.ui_interact(&host.ui, hdr_id, { .Clickable, .Draggable })
		if hdr_sig.dragging {
			state.ctrl_pos_px += hdr_sig.drag_delta_px
			host.ui.desired_cursor = .Hand
		} else if hdr_sig.hovered {
			host.ui.desired_cursor = .Hand
		}
		if fw.ui_row(&host.ui, { id_override = hdr_id, width = fw.size_grow(), gap_px = 6, cross_align = .Center, flags = { .Clickable, .Draggable } }) {
			fw.kit_heading(kit, "Frosted Acrylic & Liquid Glass", 13.5)
			fw.kit_spacer(kit)
			fw.kit_badge(kit, "DRAG", .Accent)
		}

		bg_modes := [?]string{ "Photo", "Aurora", "Grid" }
		_ = fw.kit_segmented(kit, "bg_mode", bg_modes[:], &state.backdrop_mode)

		fw.kit_label(kit, "Frost Blur Radius (px)", .Secondary)
		_ = fw.kit_slider(kit, "s_blur", &state.frost_blur_px, f32(0.0), f32(22.0), "%.1f px")

		fw.kit_label(kit, "Liquid Rim Refraction & Prism", .Secondary)
		_ = fw.kit_slider(kit, "s_refract", &state.liquid_refract, f32(0.0), f32(2.2), "%.2fx")

		fw.kit_label(kit, "Glass Tint Wash Opacity", .Secondary)
		_ = fw.kit_slider(kit, "s_tint", &state.glass_tint_a, f32(0.0), f32(0.75), "%.2f")

		fw.kit_label(kit, "Fresnel Specular Rim", .Secondary)
		_ = fw.kit_slider(kit, "s_spec", &state.specular_a, f32(0.0), f32(1.0), "%.2f")

		fw.kit_label(kit, "Corner Radius", .Secondary)
		_ = fw.kit_slider(kit, "s_rad", &state.corner_radius, f32(4.0), f32(36.0), "%.0f px")

		if fw.kit_row(kit, { id = "toggles", width = fw.size_grow(), gap_px = 10, cross_align = .Center, flags = { .Wrap_Children } }) {
			fw.kit_switch(kit, "Dark Glass", &state.dark_glass)
			fw.kit_switch(kit, "Animate BG", &state.animate_bg)
		}
		if fw.kit_row(kit, { id = "hud_row", width = fw.size_grow(), gap_px = 8, cross_align = .Center }) {
			if fw.kit_button(kit, "Telemetry HUD (F11)", { variant = .Primary if host.debug_hud.open else .Default, size = .Sm }).clicked {
				host.debug_hud.open = !host.debug_hud.open
			}
			fw.kit_spacer(kit)
			fw.kit_mono(kit, "1 GPU pass", .Dim, 10.5)
		}
	}

	// 3. Draggable Clear Liquid Glass Lens (circular/squircle high-refraction droplet!)
	lens_rect := fw.UI_Rect{ math.round(state.lens_pos_px.x), math.round(state.lens_pos_px.y), math.round(lens_w), math.round(lens_h) }
	lens_id   := fw.ui_id_from_string(&host.ui, "liquid_lens")
	lens_sig  := fw.ui_interact(&host.ui, lens_id, { .Clickable, .Draggable })
	if lens_sig.dragging {
		state.lens_pos_px += lens_sig.drag_delta_px
		host.ui.desired_cursor = .Hand
	} else if lens_sig.hovered {
		host.ui.desired_cursor = .Hand
	}
	if fw.ui_floating_col(&host.ui, { id_override = lens_id, floating_rect = lens_rect, pad_px = { 16, 16 }, cross_align = .Center, flags = { .Clickable, .Draggable, .Clip_Children } }) {
		lens_tint := fw.rgba8(255, 255, 255, 18)
		attach_glass_backdrop(&host.ui, backdrop_slot, 120.0, 0.0, max(state.liquid_refract * 1.25, 0.4), lens_tint, spec_color, fw.rgba8(255, 255, 255, 85), 28.0)
		fw.kit_spacer(kit)
		fw.kit_heading(kit, "Liquid Glass Lens", 13.0)
		fw.kit_mono(kit, "Drag over photo / grid", .Primary, 10.5)
		fw.kit_spacer(kit)
	}

	// 4. Draggable Bottom Frosted Glass Pill Dock (macOS / iOS Liquid Control Bar)
	pill_rect := fw.UI_Rect{ math.round(state.pill_pos_px.x), math.round(state.pill_pos_px.y), math.round(pill_w), math.round(pill_h) }
	pill_id   := fw.ui_id_from_string(&host.ui, "liquid_dock")
	pill_sig  := fw.ui_interact(&host.ui, pill_id, { .Clickable, .Draggable })
	if pill_sig.dragging {
		state.pill_pos_px += pill_sig.drag_delta_px
		host.ui.desired_cursor = .Hand
	} else if pill_sig.hovered {
		host.ui.desired_cursor = .Hand
	}
	if fw.ui_floating_col(&host.ui, { id_override = pill_id, floating_rect = pill_rect, pad_px = { 16, 12 }, cross_align = .Center, flags = { .Clickable, .Draggable, .Clip_Children } }) {
		pill_tint := fw.rgba8(18, 22, 32, 85) if state.dark_glass else fw.rgba8(255, 255, 255, 70)
		attach_glass_backdrop(&host.ui, backdrop_slot, 32.0, max(state.frost_blur_px * 0.7, 4.0), state.liquid_refract * 0.9, pill_tint, spec_color, fw.rgba8(255, 255, 255, 80), 22.0)
		if fw.kit_row(kit, { id = "dock_btns", width = fw.size_grow(), height = fw.size_grow(), gap_px = 8, cross_align = .Center }) {
			fw.kit_badge(kit, "LIQUID", .Accent)
			if fw.kit_button(kit, "Photo", { variant = .Primary if state.backdrop_mode == 0 else .Ghost, size = .Sm }).clicked {
				state.backdrop_mode = 0
			}
			if fw.kit_button(kit, "Aurora", { variant = .Primary if state.backdrop_mode == 1 else .Ghost, size = .Sm }).clicked {
				state.backdrop_mode = 1
			}
			if fw.kit_button(kit, "Grid", { variant = .Primary if state.backdrop_mode == 2 else .Ghost, size = .Sm }).clicked {
				state.backdrop_mode = 2
			}
		}
	}
}

main :: proc() {
	host: fw.App
	if !fw.app_init(&host, { width_px = 1200, height_px = 740, title = "Demo — Frosted & Liquid Glass Effects" }) {
		fmt.eprintln("demo_effects: app_init failed")
		return
	}
	defer fw.app_shutdown(&host)

	state := Effects_Demo_State{
		backdrop_mode  = 0,
		animate_bg     = true,
		frost_blur_px  = 11.0,
		liquid_refract = 1.15,
		glass_tint_a   = 0.32,
		specular_a     = 0.72,
		corner_radius   = 18.0,
		dark_glass      = true,
		prev_dark_glass = true,
	}
	state.tex_photo = load_test_asset(&host.rhi, "assets/test/kodim23.png")

	fw.app_run(&host, &state, effects_frame)
}
