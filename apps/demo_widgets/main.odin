package main

import "core:fmt"
import "core:math"
import "core:slice"
import fw "../../framework"
import "../../framework/base"
import "../../framework/gfx"
import "../../framework/font"
import "../../framework/ui"
import "../../framework/kit"

// =================================================================================================
// Demo: every widget
// =================================================================================================

Sample_Mode :: enum u8 {
	Manual,
	Automatic,
	Diagnostic,
}

Sample_Device_Config :: struct {
	label:       base.Text_Buf(48) `ui:"Device Label"`,
	sample_hz:   u32             `ui:"Sample Rate,Hz,min=1,max=100000"`,
	gain:        f32             `ui:"Input Gain,x,min=0.1,max=20.0"`,
	mode:        Sample_Mode     `ui:"Operating Mode"`,
	calibration: bool            `ui:"Auto Calibrate"`,
}

Demo_Command :: enum u32 {
	None, // A menu returns 0 for "nothing picked"
	Open_Dialog,
	Dark_Theme,
	Flat_Style,
	Bars_Auto_Hide, // In the order of ui.Scrollbar_Mode
	Bars_Overlay,
	Bars_Gutter,
	Add_Clicks,
	Reset_Clicks,
}

Widgets_Demo_State :: struct {
	last_command:     Demo_Command,
	dark_theme:       bool,
	flat_style:       bool,
	scrollbar_idx:    int,
	click_count:      int,
	overflow_mode:    ui.Text_Overflow,
	show_modal:       bool,
	switch_a:         bool,
	switch_b:         bool,
	check_alpha:      bool,
	check_beta:       bool,
	segment_idx:      int,
	dropdown_idx:     int,
	slider_val:       f32,
	slider_u32:       u32,
	drag_val:         f32,
	section_inputs:   bool,
	section_advanced: bool,
	text_value:       base.Text_Buf(64),
	int_value:        u32,
	float_value:      f32,
	device:           Sample_Device_Config,

	// Images, Icons & Render-to-Texture
	tex_gradient:     gfx.Texture_Handle,
	tex_pixel_art:    gfx.Texture_Handle,
	tex_icon_gear:    gfx.Texture_Handle,
	tex_rtt_scope:    gfx.Texture_Handle,
	tex_kodak_png:    gfx.Texture_Handle,
	tex_dice_qoi:     gfx.Texture_Handle,
	device_generation: u32,
	animate_rtt:      bool,
	rtt_phase_rad:    f32,
}

RTT_SCOPE_W_PX :: u32(256)
RTT_SCOPE_H_PX :: u32(96)

demo_create_textures :: proc(rhi: ^gfx.State, state: ^Widgets_Demo_State) {
	// 1. Gradient, bilinear
	GRAD_SIZE :: 64
	grad_pixels: [GRAD_SIZE * GRAD_SIZE * 4]u8
	for y in 0 ..< GRAD_SIZE {
		for x in 0 ..< GRAD_SIZE {
			u := f32(x) / f32(GRAD_SIZE - 1)
			v := f32(y) / f32(GRAD_SIZE - 1)
			off := (y * GRAD_SIZE + x) * 4
			grad_pixels[off + 0] = u8(40.0 + u * 190.0)
			grad_pixels[off + 1] = u8(180.0 - v * 90.0 + u * 40.0)
			grad_pixels[off + 2] = u8(90.0 + v * 150.0)
			grad_pixels[off + 3] = 255
		}
	}
	state.tex_gradient, _ = gfx.texture_create(rhi, {
		width_px      = GRAD_SIZE,
		height_px     = GRAD_SIZE,
		filter        = .Linear,
		initial_rgba8 = grad_pixels[:],
	})

	// 2. Pixel art, nearest
	PIX_SIZE :: 8
	pix_pixels: [PIX_SIZE * PIX_SIZE * 4]u8
	for y in 0 ..< PIX_SIZE {
		for x in 0 ..< PIX_SIZE {
			odd := ((x ~ y) & 1) == 1
			off := (y * PIX_SIZE + x) * 4
			pix_pixels[off + 0] = 221 if odd else 46
			pix_pixels[off + 1] = 222 if odd else 117
			pix_pixels[off + 2] = 75  if odd else 186
			pix_pixels[off + 3] = 255
		}
	}
	state.tex_pixel_art, _ = gfx.texture_create(rhi, {
		width_px      = PIX_SIZE,
		height_px     = PIX_SIZE,
		filter        = .Nearest,
		initial_rgba8 = pix_pixels[:],
	})

	// 3. White icon, tinted when drawn
	ICON_SIZE :: 32
	icon_pixels: [ICON_SIZE * ICON_SIZE * 4]u8
	for y in 0 ..< ICON_SIZE {
		for x in 0 ..< ICON_SIZE {
			dx := (f32(x) + 0.5) - f32(ICON_SIZE) * 0.5
			dy := (f32(y) + 0.5) - f32(ICON_SIZE) * 0.5
			dist := math.sqrt(dx * dx + dy * dy)
			ring := (dist >= 6.5 && dist <= 11.5) || (dist <= 3.0)
			spoke := dist >= 10.5 && dist <= 14.2 && (abs(dx) < 2.2 || abs(dy) < 2.2)
			alpha := u8(255) if (ring || spoke) else u8(0)
			off := (y * ICON_SIZE + x) * 4
			icon_pixels[off + 0] = 255
			icon_pixels[off + 1] = 255
			icon_pixels[off + 2] = 255
			icon_pixels[off + 3] = alpha
		}
	}
	state.tex_icon_gear, _ = gfx.texture_create(rhi, {
		width_px      = ICON_SIZE,
		height_px     = ICON_SIZE,
		filter        = .Linear,
		initial_rgba8 = icon_pixels[:],
	})

	// 4. Render target
	state.tex_rtt_scope, _ = gfx.texture_create(rhi, {
		width_px      = RTT_SCOPE_W_PX,
		height_px     = RTT_SCOPE_H_PX,
		filter        = .Linear,
		render_target = true,
	})

	// 5. PNG and QOI, in the exe, so it starts from any folder
	state.tex_kodak_png, _ = gfx.image_load_from_bytes(rhi, #load("../../assets/test/kodim23.png"))
	state.tex_dice_qoi, _  = gfx.image_load_from_bytes(rhi, #load("../../assets/test/dice.qoi"))
}

demo_render_rtt_scope :: proc(host: ^fw.App, state: ^Widgets_Demo_State) {
	if state.tex_rtt_scope == gfx.TEXTURE_NIL do return
	if state.animate_rtt {
		state.rtt_phase_rad += host.ui.dt_s * 3.0
		ui.request_redraw(&host.ui)
	}

	SEGMENTS :: 48
	scope_prims: [SEGMENTS + 4]base.Primitive_Instance
	count := 0

	scope_prims[count] = base.Primitive_Instance{
		pos_px     = {0, f32(RTT_SCOPE_H_PX) * 0.5},
		size_px    = {f32(RTT_SCOPE_W_PX), 1},
		fill_color = host.theme.hair,
		kind       = .Rect,
	}
	count += 1
	scope_prims[count] = base.Primitive_Instance{
		pos_px     = {f32(RTT_SCOPE_W_PX) * 0.5, 0},
		size_px    = {1, f32(RTT_SCOPE_H_PX)},
		fill_color = host.theme.hair,
		kind       = .Rect,
	}
	count += 1

	step_x := f32(RTT_SCOPE_W_PX - 16) / f32(SEGMENTS)
	mid_y  := f32(RTT_SCOPE_H_PX) * 0.5
	amp_y  := f32(RTT_SCOPE_H_PX) * 0.34
	for seg_idx in 0 ..< SEGMENTS {
		x0 := 8.0 + f32(seg_idx) * step_x
		x1 := 8.0 + f32(seg_idx + 1) * step_x
		t0 := f32(seg_idx) / f32(SEGMENTS) * math.TAU * 2.0 + state.rtt_phase_rad
		t1 := f32(seg_idx + 1) / f32(SEGMENTS) * math.TAU * 2.0 + state.rtt_phase_rad
		y0 := mid_y + math.sin(t0) * amp_y * (0.65 + 0.35 * math.cos(t0 * 0.5))
		y1 := mid_y + math.sin(t1) * amp_y * (0.65 + 0.35 * math.cos(t1 * 0.5))
		scope_prims[count] = base.Primitive_Instance{
			pos_px     = {x0, y0},
			size_px    = {x1, y1},
			radii_px   = {1.75, 0, 0, 0},
			fill_color = host.theme.lime_line,
			kind       = .Capsule,
		}
		count += 1
	}

	clear_rgba := base.color_to_f32(host.theme.ground)
	gfx.submit_to_texture(&host.rhi, state.tex_rtt_scope, scope_prims[:count], clear_rgba)
}

// Menus, icon buttons and keys all end here, so they cannot do different things.
demo_run :: proc(host: ^fw.App, state: ^Widgets_Demo_State, command: Demo_Command) {
	switch command {
	case .None:         return
	case .Open_Dialog:  state.show_modal = true
	case .Dark_Theme:   state.dark_theme = !state.dark_theme
	case .Flat_Style:   state.flat_style = !state.flat_style
	case .Add_Clicks:   state.click_count += 10
	case .Reset_Clicks: state.click_count = 0
	case .Bars_Auto_Hide, .Bars_Overlay, .Bars_Gutter:
		state.scrollbar_idx = int(command) - int(Demo_Command.Bars_Auto_Hide)
	}
	state.last_command = command
	fw.app_request_redraw(host)
}

demo_menus_card :: proc(k: kit.Kit, state: ^Widgets_Demo_State) -> (command: Demo_Command) {
	item :: proc(command: Demo_Command, label: string, shortcut := "", icon: font.Icon = nil, checked := false, disabled := false) -> kit.Menu_Item {
		flags: kit.Menu_Item_Flags
		if checked  do flags += {.Checked}
		if disabled do flags += {.Disabled}
		return {id = u32(command), label = label, shortcut = shortcut, icon = icon, flags = flags}
	}
	line :: kit.Menu_Item{}

	// As long as the frame, like the boxes made from them
	bars := slice.clone([]kit.Menu_Item{
		item(.Bars_Auto_Hide, "Auto-hide", checked = state.scrollbar_idx == 0),
		item(.Bars_Overlay, "Overlay", checked = state.scrollbar_idx == 1),
		item(.Bars_Gutter, "Gutter", checked = state.scrollbar_idx == 2),
	}, context.temp_allocator)
	demo := slice.clone([]kit.Menu_Item{
		item(.Open_Dialog, "Open dialog...", "Ctrl+D", .Window),
		line,
		item(.Add_Clicks, "Add 10 clicks", icon = .Plus),
		item(.Reset_Clicks, "Reset clicks", icon = .Reset, disabled = state.click_count == 0),
	}, context.temp_allocator)
	view := slice.clone([]kit.Menu_Item{
		item(.Dark_Theme, "Dark theme", "Ctrl+T", checked = state.dark_theme),
		item(.Flat_Style, "Flat style", checked = state.flat_style),
		line,
		{label = "Scrollbars", children = bars},
	}, context.temp_allocator)
	menus := [?]kit.Menu{{"Demo", demo}, {"View", view}}

	if kit.card(k, {id = "menus_card", width = ui.size_grow(), pad_lp = {14, 12}, gap_lp = 10}) {
		kit.heading(k, "Menus, Right Click & Icon Buttons", 13.0)
		if kit.row(k, {id = "menus_row", width = ui.size_grow(), gap_lp = 4, cross_align = .Center}) {
			if picked := kit.menu_bar(k, "demo_menus", menus[:]); picked != 0 do command = Demo_Command(picked)
			kit.spacer(k)
			kit.mono_f(k, "Last: %v", state.last_command, tone = .Accent)
			if kit.icon_button(k, "ib_dialog", .Window, {variant = .Ghost, size = .Sm, tooltip = "Open dialog (Ctrl+D)"}).clicked do command = .Open_Dialog
			if kit.icon_button(k, "ib_theme", .Sun if state.dark_theme else .Moon, {variant = .Ghost, size = .Sm, tooltip = "Dark theme (Ctrl+T)"}).clicked do command = .Dark_Theme
			if kit.icon_button(k, "ib_reset", .Reset, {variant = .Ghost, size = .Sm, disabled = state.click_count == 0, tooltip = "Reset clicks"}).clicked do command = .Reset_Clicks
		}
		target_id := ui.id_from_string(k.ui, "right_click")
		if kit.well(k, {id_override = target_id, width = ui.size_grow(), pad_lp = {12, 14}, cross_align = .Center}) {
			kit.label(k, "Right click here: the same items as in the Demo menu", .Secondary)
		}
		if picked := kit.context_menu(k, target_id, demo); picked != 0 do command = Demo_Command(picked)
	}
	return command
}

demo_widgets_frame :: proc(host: ^fw.App, state: ^Widgets_Demo_State) {
	if state.device_generation != host.device_generation {
		state.device_generation = host.device_generation
		demo_create_textures(&host.rhi, state) // The GPU was reset
	}

	theme := kit.theme_make_dark() if state.dark_theme else kit.theme_make_light()
	if state.flat_style {
		kit.theme_apply_flat(&theme)
	}
	host.theme = theme
	host.ui.scrollbar_mode = ui.Scrollbar_Mode(state.scrollbar_idx)

	k := fw.app_kit(host)
	demo_render_rtt_scope(host, state)

	command: Demo_Command
	if base.input_consume_key_press(&host.os.events, .D, {.Ctrl}) do command = .Open_Dialog
	if base.input_consume_key_press(&host.os.events, .T, {.Ctrl}) do command = .Dark_Theme

	if kit.scroll_col(k, {id = "gallery", width = ui.size_grow(), height = ui.size_grow(), pad_lp = {20, 16}, gap_lp = 14}) {
		if kit.row(k, {id = "hdr", width = ui.size_grow(), gap_lp = 10, cross_align = .Center, flags = {.Wrap_Children}}) {
			kit.heading(k, "Core Widgets Gallery", 18.0)
			kit.spacer(k)
			sb_modes := [?]string{"Auto-Hide", "Overlay", "Gutter"}
			_ = kit.segmented(k, "sb_mode_seg", sb_modes[:], &state.scrollbar_idx)
			kit.toggle(k, "Dark", &state.dark_theme)
			kit.toggle(k, "Flat", &state.flat_style)
			if kit.button(k, "Open Modal", {variant = .Primary, size = .Sm}).clicked {
				state.show_modal = true
			}
		}

		if kit.row(k, {id = "row_top", width = ui.size_grow(), gap_lp = 14}) {
			if kit.card(k, {id = "buttons_card", width = ui.size_grow(), pad_lp = {14, 12}, gap_lp = 10}) {
				kit.heading(k, "Buttons (4 Variants x 3 Sizes)", 13.0)
				sizes := [?]kit.Control_Size{.Sm, .Md, .Lg}
				size_names := [?]string{"Sm", "Md", "Lg"}
				for size_idx in 0 ..< len(sizes) {
					if kit.row(k, {id = fmt.tprintf("sz_%d", size_idx), width = ui.size_grow(), gap_lp = 6, cross_align = .Center, flags = {.Wrap_Children}}) {
						kit.mono(k, size_names[size_idx], .Dim, 11.0)
						if kit.button_f(k, "Primary###p_%d", size_idx, desc = {variant = .Primary, size = sizes[size_idx]}).clicked {
							state.click_count += 1
						}
						if kit.button_f(k, "Default###d_%d", size_idx, desc = {variant = .Default, size = sizes[size_idx]}).clicked {
							state.click_count += 1
						}
						if kit.button_f(k, "Ghost###g_%d", size_idx, desc = {variant = .Ghost, size = sizes[size_idx]}).clicked {
							state.click_count += 1
						}
						if kit.button_f(k, "Danger###x_%d", size_idx, desc = {variant = .Danger, size = sizes[size_idx]}).clicked {
							state.click_count += 1
						}
					}
				}
				if kit.row(k, {id = "switches_row", width = ui.size_grow(), gap_lp = 14, cross_align = .Center, flags = {.Wrap_Children}}) {
					kit.toggle(k, "Feature A", &state.switch_a)
					kit.toggle(k, "Feature B", &state.switch_b)
					kit.mono_f(k, "Clicks: %d", state.click_count, tone = .Accent)
				}
			}

			if kit.card(k, {id = "typo_card", width = ui.size_grow(), pad_lp = {14, 12}, gap_lp = 8}) {
				kit.heading(k, "Typography & Text Overflow", 13.0)
				if kit.row(k, {id = "ovf_bar", width = ui.size_grow(), gap_lp = 4, flags = {.Wrap_Children}}) {
					modes := [?]ui.Text_Overflow{.Wrap_Word, .Wrap_Char, .Ellipsis, .Ellipsis_Middle, .Clip}
					names := [?]string{"Wrap Word", "Wrap Char", "Ellipsis", "Mid Ellipsis", "Clip"}
					for mode_idx in 0 ..< len(modes) {
						if kit.button(k, names[mode_idx], {variant = .Ghost, size = .Sm, selected = state.overflow_mode == modes[mode_idx]}).clicked {
							state.overflow_mode = modes[mode_idx]
						}
					}
				}
				if kit.well(k, {id = "ovf_well", width = ui.size_grow(), pad_lp = {10, 8}, flags = {.Clip_Children}}) {
					kit.paragraph(
						k,
						"C:/Projects/Automation/TSN/Schedules/Line_04_HighPriority_Deterministic_Cycle_2026.yang — resize the window to inspect live multi-pass text overflow.",
						.Primary,
						state.overflow_mode,
					)
				}
				kit.label(k, "Tone: Primary", .Primary)
				kit.label(k, "Tone: Secondary", .Secondary)
				kit.label(k, "Tone: Dim", .Dim)
				kit.label(k, "Tone: Accent", .Accent)
			}
		}

		if picked := demo_menus_card(k, state); picked != .None do command = picked

		if kit.card(k, {id = "tier1_card", width = ui.size_grow(), pad_lp = {14, 12}, gap_lp = 10}) {
			if kit.row(k, {id = "tier1_hdr", width = ui.size_grow(), gap_lp = 8, cross_align = .Center, flags = {.Wrap_Children}}) {
				kit.heading(k, "Tier-1 Atomic Controls", 13.0)
				kit.badge(k, "NEUTRAL", .Neutral)
				kit.badge(k, "ACCENT", .Accent)
				kit.badge(k, "OK", .Success)
				kit.badge(k, "WARN", .Warn)
				kit.badge(k, "ERR", .Danger)
				kit.spacer(k)
				tip_sig := kit.button(k, "Hover for Tooltip", {variant = .Ghost, size = .Sm})
				kit.tooltip(k, tip_sig.hovered, "Cursor-anchored floating tooltip (viewport-clamped)")
			}

			kit.divider(k, "SELECTION & VALUES")

			if kit.row(k, {id = "tier1_cols", width = ui.size_grow(), gap_lp = 16}) {
				if kit.col(k, {id = "t1_left", width = ui.size_grow(), gap_lp = 8, flags = {.Clip_Children}}) {
					all_checked := state.check_alpha && state.check_beta
					some_checked := state.check_alpha != state.check_beta
					master := all_checked
					if kit.checkbox(k, "Select All (Indeterminate demo)", &master, indeterminate = some_checked).clicked {
						state.check_alpha = master
						state.check_beta  = master
					}
					if kit.row(k, {id = "sub_chks", width = ui.size_grow(), pad_lp = {16, 0}, gap_lp = 12, flags = {.Wrap_Children}}) {
						kit.checkbox(k, "Channel Alpha", &state.check_alpha)
						kit.checkbox(k, "Channel Beta", &state.check_beta)
					}

					seg_opts := [?]string{"Fast", "Balanced", "Precise"}
					if kit.row(k, {id = "seg_row", width = ui.size_grow(), gap_lp = 8, cross_align = .Center, flags = {.Wrap_Children}}) {
						kit.label(k, "Solver Mode", .Secondary)
						_ = kit.segmented(k, "solver_seg", seg_opts[:], &state.segment_idx)
					}

					dd_opts := [?]string{"Strict Priority", "TAS 802.1Qbv", "CBS 802.1Qav", "ATS 802.1Qcr"}
					if kit.row(k, {id = "dd_row", width = ui.size_grow(), gap_lp = 8, cross_align = .Center, flags = {.Wrap_Children}}) {
						kit.label(k, "Traffic Shaper", .Secondary)
						_ = kit.dropdown(k, "shaper_dd", dd_opts[:], &state.dropdown_idx, ui.size_lp(160))
					}
				}

				if kit.col(k, {id = "t1_right", width = ui.size_grow(), gap_lp = 8, flags = {.Clip_Children}}) {
					kit.paragraph(k, "Generic Float Slider (f32: 0.0 .. 1.0)", .Dim)
					_ = kit.slider(k, "load_slider", &state.slider_val, f32(0.0), f32(1.0), "%.2f")

					kit.progress_bar(k, state.slider_val, fmt.tprintf("Utilization %.0f%%", state.slider_val * 100.0))

					kit.paragraph(k, "Generic Integer Slider (u32: 0 .. 100)", .Dim)
					_ = kit.slider(k, "int_slider", &state.slider_u32, u32(0), u32(100), "%d%%")

					kit.paragraph(k, "Generic Drag Scrubber (Drag Left/Right, Shift = Fine)", .Dim)
					_ = kit.drag(k, "gain_drag", &state.drag_val, f32(-50.0), f32(50.0), 0.1, "%.2f", "dB")
				}
			}
		}

		if kit.row(k, {id = "row_bot", width = ui.size_grow(), gap_lp = 14}) {
			if kit.card(k, {id = "inputs_card", width = ui.size_grow(), pad_lp = {14, 12}, gap_lp = 8}) {
				kit.heading(k, "Collapsible Sections & Inputs", 13.0)
				if kit.section(k, "Basic Fields", &state.section_inputs) {
					kit.paragraph(k, "Text Field (UTF-8, Ctrl+Arrows, double-click select, clipboard)", .Dim)
					_ = kit.text_field(k, "txt_in", &state.text_value, "Type here...")

					kit.paragraph(k, "Unsigned Integer Field (10 .. 10000)", .Dim)
					_ = kit.int_field(k, "u32_in", &state.int_value, 10, 10000, "ms")
				}
				if kit.section(k, "Advanced Voltage", &state.section_advanced) {
					kit.paragraph(k, "Float Field (0.01 .. 100.0)", .Dim)
					_ = kit.float_field(k, "f32_in", &state.float_value, 0.01, 100.0, "V")
				}
			}

			if kit.card(k, {id = "insp_card", width = ui.size_grow(), pad_lp = {14, 12}, gap_lp = 8}) {
				kit.heading(k, "Reflection Property Inspector", 13.0)
				kit.paragraph(k, "Enum fields use kit.dropdown automatically!", .Dim)
				_ = kit.inspect_struct(k, &state.device, "dev_cfg")
			}
		}

		if kit.card(k, {id = "images_card", width = ui.size_grow(), pad_lp = {14, 12}, gap_lp = 10}) {
			if kit.row(k, {id = "img_hdr", width = ui.size_grow(), gap_lp = 10, cross_align = .Center, flags = {.Wrap_Children}}) {
				kit.heading(k, "Images, Tinted Icons & Offscreen Render-to-Texture (P1.4)", 13.0)
				kit.spacer(k)
				kit.toggle(k, "Animate RTT", &state.animate_rtt)
			}
			if kit.row(k, {id = "img_strip", width = ui.size_grow(), gap_lp = 16, cross_align = .Center, flags = {.Wrap_Children}}) {
				if kit.col(k, {id = "img_grad_col", gap_lp = 4, cross_align = .Center}) {
					kit.image(k, gfx.texture_image(&host.rhi, state.tex_gradient), {width = ui.size_lp(64), height = ui.size_lp(64), radii_lp = 10, border_px = 1})
					kit.mono(k, "Linear + Radius", .Dim, 10.5)
				}
				if kit.col(k, {id = "img_pix_col", gap_lp = 4, cross_align = .Center}) {
					kit.image(k, gfx.texture_image(&host.rhi, state.tex_pixel_art), {width = ui.size_lp(64), height = ui.size_lp(64), radii_lp = 6, border_px = 1})
					kit.mono(k, "Nearest 8x8", .Dim, 10.5)
				}
				if kit.col(k, {id = "img_icons_col", gap_lp = 4, cross_align = .Center}) {
					if kit.row(k, {id = "tinted_icons", gap_lp = 8, cross_align = .Center}) {
						kit.image(k, gfx.texture_image(&host.rhi, state.tex_icon_gear), {width = ui.size_lp(28), height = ui.size_lp(28), tint = k.theme.lime_line})
						kit.image(k, gfx.texture_image(&host.rhi, state.tex_icon_gear), {width = ui.size_lp(28), height = ui.size_lp(28), tint = k.theme.ok})
						kit.image(k, gfx.texture_image(&host.rhi, state.tex_icon_gear), {width = ui.size_lp(28), height = ui.size_lp(28), tint = k.theme.over})
					}
					kit.mono(k, "Theme-Tinted Icons", .Dim, 10.5)
				}
				if kit.col(k, {id = "img_nil_col", gap_lp = 4, cross_align = .Center}) {
					kit.image(k, gfx.texture_image(&host.rhi, gfx.TEXTURE_NIL), {width = ui.size_lp(48), height = ui.size_lp(48), radii_lp = 6, border_px = 1})
					kit.mono(k, "Nil Sentinel", .Dim, 10.5)
				}
				if kit.col(k, {id = "img_rtt_col", gap_lp = 4, cross_align = .Center}) {
					kit.image(k, gfx.texture_image(&host.rhi, state.tex_rtt_scope), {
						width        = ui.size_lp(f32(RTT_SCOPE_W_PX)),
						height       = ui.size_lp(f32(RTT_SCOPE_H_PX)),
						radii_lp     = 8,
						border_px    = 1,
						border_color = k.theme.lit,
					})
					kit.mono(k, "Offscreen RTT Scope (gfx.submit_to_texture)", .Dim, 10.5)
				}
				if kit.col(k, {id = "img_kodak_col", gap_lp = 4, cross_align = .Center}) {
					kit.image(k, gfx.texture_image(&host.rhi, state.tex_kodak_png), {
						width     = ui.size_lp(180),
						height    = ui.size_lp(120),
						radii_lp  = 8,
						border_px = 1,
					})
					kit.mono(k, "kodim23.png (PNG RGB)", .Dim, 10.5)
				}
				if kit.col(k, {id = "img_dice_col", gap_lp = 4, cross_align = .Center}) {
					kit.image(k, gfx.texture_image(&host.rhi, state.tex_dice_qoi), {
						width     = ui.size_lp(160),
						height    = ui.size_lp(120),
						radii_lp  = 8,
						border_px = 1,
					})
					kit.mono(k, "dice.qoi (QOI Alpha)", .Dim, 10.5)
				}
			}
		}
	}

	demo_run(host, state, command)

	if state.show_modal {
		scale := host.ui.dpi_scale
		modal_w := 360.0 * scale
		modal_h := 160.0 * scale
		modal_rect := base.Rect{
			x_px      = (host.ui.viewport_size_px.x - modal_w) * 0.5,
			y_px      = (host.ui.viewport_size_px.y - modal_h) * 0.5,
			width_px  = modal_w,
			height_px = modal_h,
		}
		modal_style := kit.style_popover(k.theme)
		modal_style.border_color = k.theme.lime_line
		if ui.overlay(k.ui, modal_rect, {id = "demo_modal", pad_lp = {16, 14}, gap_lp = 10, style = modal_style}, modal = true) {
			kit.heading(k, "Modal Overlay Active", 14.0)
			kit.paragraph(k, "Background buttons and scrolling are occluded automatically while this modal is open. Press Esc or click Close.", .Secondary)
			kit.spacer(k)
			if kit.row(k, {id = "modal_btns", width = ui.size_grow(), gap_lp = 8}) {
				kit.spacer(k)
				if kit.button(k, "Close", {variant = .Primary}).clicked {
					state.show_modal = false
				}
			}
			if base.input_consume_key_press(&host.os.events, .Escape) do state.show_modal = false
		}
	}
}

main :: proc() {
	host: fw.App
	if !fw.app_init(&host, {width = ui.size_lp(1060), height = ui.size_lp(680), title = "Demo — Widgets Gallery", options = {.Quit_On_Escape}, devtools = .Always}) {
		fmt.eprintln("demo_widgets: app_init failed")
		return
	}
	defer fw.app_shutdown(&host)

	state := Widgets_Demo_State{
		dark_theme       = true,
		overflow_mode    = .Wrap_Word,
		switch_a         = true,
		check_alpha      = true,
		segment_idx      = 1,
		dropdown_idx     = 1,
		slider_val       = 0.68,
		slider_u32       = 42,
		drag_val         = -3.5,
		section_inputs   = true,
		section_advanced = true,
		text_value       = base.text_buf_make(64, "Hello native GPU UI!"),
		int_value        = 250,
		float_value      = 3.30,
		device = Sample_Device_Config{
			label       = base.text_buf_make(48, "Sensor_Ch01"),
			sample_hz   = 1000,
			gain        = 2.5,
			mode        = .Automatic,
			calibration = true,
		},
		animate_rtt      = false,
		rtt_phase_rad    = 0.6,
	}
	demo_create_textures(&host.rhi, &state)
	fw.app_run(&host, &state, demo_widgets_frame)
}
