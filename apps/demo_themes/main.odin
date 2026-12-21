package main

import "core:fmt"
import fw "../../framework"

// =================================================================================================
// Demo: User-Space Theme Studio
// Proves `fw.UI_Theme` is 100% caller-owned POD data: 7 distinct themes (Dark, Light, Solarized
// Dark/Light, Nord, SCADA High-Contrast, Retro Win95) + live Flat / Radius / Shadow knobs.
// =================================================================================================

Theme_Preset :: enum u8 {
	Default_Dark,
	Default_Light,
	Solarized_Dark,
	Solarized_Light,
	Nord,
	SCADA_High_Contrast,
	Retro_Win95,
}

@(rodata)
THEME_PRESET_NAMES := [Theme_Preset]string{
	.Default_Dark        = "Default Dark",
	.Default_Light       = "Default Light",
	.Solarized_Dark      = "Solarized Dark",
	.Solarized_Light     = "Solarized Light",
	.Nord                = "Nord",
	.SCADA_High_Contrast = "SCADA Contrast",
	.Retro_Win95         = "Retro Win95",
}

Theme_Demo_State :: struct {
	preset:         Theme_Preset,
	flat_mode:      bool,
	radius_px:      f32,
	shadow_blur_px: f32,
	sample_name:    fw.Text_Buf(64),
	sample_port:    u32,
	sample_enabled: bool,
	click_count:    int,
}

rgb_f32 :: proc(hex: u32) -> [4]f32 {
	red   := f32((hex >> 16) & 0xFF) / 255.0
	green := f32((hex >> 8) & 0xFF) / 255.0
	blue  := f32(hex & 0xFF) / 255.0
	return {red, green, blue, 1.0}
}

// Helper: derives a full coherent UI_Theme from ~10 base colors (zero framework edits needed!).
make_custom_theme :: proc(
	base_dark: bool,
	ground_hex, isle_hex, sheet_hex, well_hex, face_hex, edge_hex: u32,
	ink_hex, ink2_hex, dim_hex: u32,
	accent_hex, on_accent_hex, danger_hex: u32,
) -> fw.UI_Theme {
	theme := fw.theme_make_dark() if base_dark else fw.theme_make_light()

	theme.ground     = fw.hex_rgba(ground_hex)
	theme.ground_f32 = rgb_f32(ground_hex)
	theme.isle       = fw.hex_rgba(isle_hex)
	theme.sheet      = fw.hex_rgba(sheet_hex)
	theme.well       = fw.hex_rgba(well_hex)
	theme.well2      = fw.hex_rgba(well_hex)
	theme.well_edge  = fw.hex_rgba(edge_hex)
	theme.edge       = fw.hex_rgba(edge_hex)
	theme.edge2      = fw.hex_rgba(edge_hex)
	theme.hair       = fw.hex_rgba(edge_hex)
	theme.lit        = fw.hex_rgba(accent_hex)

	theme.ink        = fw.hex_rgba(ink_hex)
	theme.ink2       = fw.hex_rgba(ink2_hex)
	theme.dim        = fw.hex_rgba(dim_hex)
	theme.faint      = fw.hex_rgba(dim_hex)

	theme.face1      = fw.hex_rgba(face_hex)
	theme.face2      = fw.hex_rgba(isle_hex)
	theme.sel1       = fw.hex_rgba(face_hex)
	theme.sel2       = fw.hex_rgba(face_hex)
	theme.raised     = fw.hex_rgba(face_hex)
	theme.menu       = fw.hex_rgba(sheet_hex)
	theme.menu_edge  = fw.hex_rgba(edge_hex)
	theme.menu_hover = fw.hex_rgba(face_hex)

	theme.key1        = fw.hex_rgba(face_hex)
	theme.key2        = fw.hex_rgba(isle_hex)
	theme.key3        = fw.hex_rgba(isle_hex)
	theme.key_edge    = fw.hex_rgba(edge_hex)
	theme.key_hover1  = fw.hex_rgba(face_hex)
	theme.key_hover2  = fw.hex_rgba(face_hex)
	theme.key_hover3  = fw.hex_rgba(isle_hex)
	theme.key_active1 = fw.hex_rgba(well_hex)
	theme.key_active2 = fw.hex_rgba(well_hex)
	theme.key_active3 = fw.hex_rgba(well_hex)

	theme.lime               = fw.hex_rgba(accent_hex)
	theme.lime_line          = fw.hex_rgba(accent_hex)
	theme.on_lime            = fw.hex_rgba(on_accent_hex)
	theme.key_primary1       = fw.hex_rgba(accent_hex)
	theme.key_primary2       = fw.hex_rgba(accent_hex)
	theme.key_primary3       = fw.hex_rgba(accent_hex)
	theme.key_primary_edge   = fw.hex_rgba(accent_hex)
	theme.key_primary_hover1 = fw.hex_rgba(accent_hex)
	theme.key_primary_hover2 = fw.hex_rgba(accent_hex)
	theme.key_primary_hover3 = fw.hex_rgba(accent_hex)
	theme.key_primary_active1 = fw.hex_rgba(accent_hex)
	theme.key_primary_active2 = fw.hex_rgba(accent_hex)
	theme.key_primary_active3 = fw.hex_rgba(accent_hex)

	theme.over = fw.hex_rgba(danger_hex)
	return theme
}

build_preset_theme :: proc(state: ^Theme_Demo_State) -> fw.UI_Theme {
	theme: fw.UI_Theme
	switch state.preset {
	case .Default_Dark:
		theme = fw.theme_make_dark()
	case .Default_Light:
		theme = fw.theme_make_light()
	case .Solarized_Dark:
		theme = make_custom_theme(
			true,
			0x002b36, 0x073642, 0x0a3d4a, 0x00212b, 0x114957, 0x1b5968,
			0xeee8d5, 0x93a1a1, 0x657b83,
			0xb58900, 0x002b36, 0xdc322f,
		)
	case .Solarized_Light:
		theme = make_custom_theme(
			false,
			0xfdf6e3, 0xeee8d5, 0xf7f0dc, 0xe5dec9, 0xe2dac4, 0xcbc2ab,
			0x073642, 0x586e75, 0x839496,
			0x268bd2, 0xfdf6e3, 0xdc322f,
		)
	case .Nord:
		theme = make_custom_theme(
			true,
			0x242933, 0x2e3440, 0x3b4252, 0x1f242d, 0x434c5e, 0x4c566a,
			0xeceff4, 0xd8dee9, 0x8892a4,
			0x88c0d0, 0x242933, 0xbf616a,
		)
	case .SCADA_High_Contrast:
		theme = make_custom_theme(
			true,
			0x000000, 0x0a0d12, 0x10151e, 0x000000, 0x1a2230, 0x4a607a,
			0xffffff, 0xd0e2ff, 0x8aa4c2,
			0x00ff88, 0x000000, 0xff2a2a,
		)
	case .Retro_Win95:
		theme = make_custom_theme(
			false,
			0x008080, 0xc0c0c0, 0xd4d0c8, 0xffffff, 0xb8b8b8, 0x404040,
			0x000000, 0x202020, 0x606060,
			0x000080, 0xffffff, 0xaa0000,
		)
		theme.radius_panel_px = 0
		theme.radius_key_px   = 0
		theme.radius_well_px  = 0
		theme.key_shadow_blur_px = 0
	}

	if state.flat_mode {
		fw.theme_apply_flat(&theme)
	}
	if state.preset != .Retro_Win95 {
		theme.radius_panel_px    = state.radius_px + 2.0 if state.radius_px > 0 else 0
		theme.radius_key_px      = state.radius_px
		theme.radius_well_px     = state.radius_px
		theme.key_shadow_blur_px = 0 if state.flat_mode else state.shadow_blur_px
	}
	return theme
}

draw_swatch :: proc(kit: fw.UI_Kit, label: string, color: fw.Color_Rgba8_Packed) {
	if fw.kit_row(kit, {id = label, gap_px = 6, cross_align = .Center}) {
		_ = fw.ui_push_box(
			kit.ui,
			{
				id    = fw.ui_id_from_string(kit.ui, "__sw"),
				flags = {.Draw_Background, .Draw_Border},
				size  = {fw.size_px(18), fw.size_px(18)},
				style = fw.UI_Box_Style{
					fill_color   = color,
					border_color = kit.theme.edge2,
					borders_px   = fw.borders_all(1),
					radii_px     = fw.radii_all(4),
				},
			},
		)
		fw.kit_mono(kit, label, .Secondary, 11.0)
	}
}

demo_themes_frame :: proc(host: ^fw.App, state: ^Theme_Demo_State) {
	if fw.input_consume_key_press(&host.os.events, .Escape) && host.ui.text_edit.id == fw.UI_ID_NIL {
		host.os.should_quit = true
		return
	}
	if fw.input_consume_key_press(&host.os.events, .F12) {
		if host.ui.debug_flags == {} {
			host.ui.debug_flags = {.Highlight_Overflow, .Highlight_Duplicate_Ids}
		} else {
			host.ui.debug_flags = {}
		}
	}

	host.theme = build_preset_theme(state)
	kit := fw.app_kit(host)

	if fw.kit_scroll_col(kit, {id = "root", width = fw.size_grow(), height = fw.size_grow(), pad_px = {20, 18}, gap_px = 14}) {
		fw.kit_heading(kit, "User-Space Theme Studio", 18.0)
		fw.kit_paragraph(
			kit,
			"Every palette below is authored purely in user space as a plain fw.UI_Theme POD struct without touching framework/.",
			.Secondary,
		)

		// Preset selector strip
		if fw.kit_card(kit, {id = "presets", width = fw.size_grow(), pad_px = {12, 10}, gap_px = 10}) {
			fw.kit_heading(kit, "Theme Presets", 13.0)
			if fw.kit_row(kit, {id = "preset_row", width = fw.size_grow(), gap_px = 6, cross_align = .Center, flags = {.Wrap_Children}}) {
				for preset in Theme_Preset {
					is_selected := state.preset == preset
					variant: fw.Kit_Button_Variant = .Primary if is_selected else .Default
					if fw.kit_button(kit, THEME_PRESET_NAMES[preset], {variant = variant, size = .Sm}).clicked {
						state.preset = preset
					}
				}
			}
			if fw.kit_row(kit, {id = "knobs_row", width = fw.size_grow(), gap_px = 14, cross_align = .Center, flags = {.Wrap_Children}}) {
				fw.kit_switch(kit, "Flat Surface Mode", &state.flat_mode)
				if fw.kit_row(kit, {id = "rad_grp", gap_px = 8, cross_align = .Center}) {
					fw.kit_label(kit, "Radius", .Dim)
					_ = fw.kit_slider(kit, "rad_slider", &state.radius_px, f32(0.0), f32(12.0), "%.0fpx", fw.size_px(150))
				}
				if fw.kit_row(kit, {id = "shd_grp", gap_px = 8, cross_align = .Center}) {
					fw.kit_label(kit, "Shadow", .Dim)
					_ = fw.kit_slider(kit, "shd_slider", &state.shadow_blur_px, f32(0.0), f32(16.0), "%.0fpx", fw.size_px(150))
				}
			}
		}

		// Side-by-side live component preview + token swatches
		if fw.kit_row(kit, {id = "preview_split", width = fw.size_grow(), gap_px = 14}) {
			if fw.kit_card(kit, {id = "controls_card", width = fw.size_grow(), pad_px = {14, 12}, gap_px = 10}) {
				fw.kit_heading(kit, "Live Controls Preview", 13.0)
				if fw.kit_row(kit, {id = "btn_row", width = fw.size_grow(), gap_px = 6, cross_align = .Center, flags = {.Wrap_Children}}) {
					if fw.kit_button_f(kit, "Primary (%d)", state.click_count, desc = {variant = .Primary}).clicked {
						state.click_count += 1
					}
					_ = fw.kit_button(kit, "Default", {variant = .Default})
					_ = fw.kit_button(kit, "Ghost", {variant = .Ghost})
					_ = fw.kit_button(kit, "Danger", {variant = .Danger})
					_ = fw.kit_button(kit, "Disabled", {disabled = true})
				}

				fw.kit_label(kit, "Endpoint Name", .Secondary)
				_ = fw.kit_text_field(kit, "ep_name", &state.sample_name)

				if fw.kit_row(kit, {id = "port_row", width = fw.size_grow(), gap_px = 10, cross_align = .Center}) {
					fw.kit_label(kit, "TCP Port", .Secondary)
					_ = fw.kit_u32_field(kit, "ep_port", &state.sample_port, 1, 65535, "port", fw.size_grow())
					fw.kit_switch(kit, "Active", &state.sample_enabled)
				}

				if fw.kit_well(kit, {id = "well_sample", axis = .Col, width = fw.size_grow(), pad_px = {10, 8}, gap_px = 4}) {
					fw.kit_mono_f(kit, "Active Theme: %s", THEME_PRESET_NAMES[state.preset], tone = .Accent)
					fw.kit_mono_f(
						kit,
						"radius=%.0fpx  shadow=%.0fpx  inset=%.0fpx",
						kit.theme.radius_key_px, kit.theme.key_shadow_blur_px, kit.theme.key_inset_px,
						tone = .Dim,
					)
				}
			}

			if fw.kit_card(kit, {id = "swatch_card", width = fw.size_px(240), pad_px = {14, 12}, gap_px = 8}) {
				fw.kit_heading(kit, "Token Swatches", 13.0)
				draw_swatch(kit, "ground", kit.theme.ground)
				draw_swatch(kit, "isle", kit.theme.isle)
				draw_swatch(kit, "sheet", kit.theme.sheet)
				draw_swatch(kit, "well", kit.theme.well)
				draw_swatch(kit, "face1", kit.theme.face1)
				draw_swatch(kit, "edge", kit.theme.edge)
				draw_swatch(kit, "ink", kit.theme.ink)
				draw_swatch(kit, "lime (accent)", kit.theme.lime)
				draw_swatch(kit, "over (danger)", kit.theme.over)
			}
		}
	}
}

main :: proc() {
	host: fw.App
	if !fw.app_init(&host, {width_px = 980, height_px = 600, title = "Demo — Theme Studio"}) {
		fmt.eprintln("demo_themes: app_init failed")
		return
	}
	defer fw.app_shutdown(&host)

	state := Theme_Demo_State{
		preset         = .Nord,
		radius_px      = 6.0,
		shadow_blur_px = 6.0,
		sample_name    = fw.text_buf_make(64, "plc-gateway.internal"),
		sample_port    = 4840,
		sample_enabled = true,
	}
	fw.app_run(&host, &state, demo_themes_frame)
}
