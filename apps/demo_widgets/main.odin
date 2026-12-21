package main

import "core:fmt"
import fw "../../framework"

// =================================================================================================
// Demo: Core Widgets Gallery
// Showcases Typography, Text Overflow modes, Buttons (variants x sizes), Switches, Validated
// Inputs, Reflection Property Inspector, Overlays/Modals, and 2D Scrollable containers.
// =================================================================================================

Sample_Mode :: enum u8 {
	Manual,
	Automatic,
	Diagnostic,
}

Sample_Device_Config :: struct {
	label:       fw.Text_Buf(48) `ui:"Device Label"`,
	sample_hz:   u32             `ui:"Sample Rate,Hz,min=1,max=100000"`,
	gain:        f32             `ui:"Input Gain,x,min=0.1,max=20.0"`,
	mode:        Sample_Mode     `ui:"Operating Mode"`,
	calibration: bool            `ui:"Auto Calibrate"`,
}

Widgets_Demo_State :: struct {
	dark_theme:       bool,
	flat_style:       bool,
	scrollbar_idx:    int,
	click_count:      int,
	overflow_mode:    fw.UI_Text_Overflow,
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
	text_value:       fw.Text_Buf(64),
	int_value:        u32,
	float_value:      f32,
	device:           Sample_Device_Config,
}

demo_widgets_frame :: proc(host: ^fw.App, state: ^Widgets_Demo_State) {
	if fw.input_consume_key_press(&host.os.events, .Escape) && host.ui.text_edit.id == fw.UI_ID_NIL {
		if state.show_modal {
			state.show_modal = false
		} else {
			host.os.should_quit = true
			return
		}
	}

	theme := fw.theme_make_dark() if state.dark_theme else fw.theme_make_light()
	if state.flat_style {
		fw.theme_apply_flat(&theme)
	}
	host.theme = theme
	host.ui.scrollbar_mode = fw.UI_Scrollbar_Mode(state.scrollbar_idx)

	kit := fw.app_kit(host)

	if fw.kit_scroll_col(kit, {id = "gallery", width = fw.size_grow(), height = fw.size_grow(), pad_px = {20, 16}, gap_px = 14}) {
		// Header bar
		if fw.kit_row(kit, {id = "hdr", width = fw.size_grow(), gap_px = 10, cross_align = .Center, flags = {.Wrap_Children}}) {
			fw.kit_heading(kit, "Core Widgets Gallery", 18.0)
			fw.kit_spacer(kit)
			sb_modes := [?]string{"Auto-Hide", "Overlay", "Gutter"}
			_ = fw.kit_segmented(kit, "sb_mode_seg", sb_modes[:], &state.scrollbar_idx)
			fw.kit_switch(kit, "Dark", &state.dark_theme)
			fw.kit_switch(kit, "Flat", &state.flat_style)
			if fw.kit_button(kit, "Open Modal", {variant = .Primary, size = .Sm}).clicked {
				state.show_modal = true
			}
		}

		// Row 1: Buttons + Typography/Overflow
		if fw.kit_row(kit, {id = "row_top", width = fw.size_grow(), gap_px = 14}) {
			if fw.kit_card(kit, {id = "buttons_card", width = fw.size_grow(), pad_px = {14, 12}, gap_px = 10}) {
				fw.kit_heading(kit, "Buttons (4 Variants x 3 Sizes)", 13.0)
				sizes := [?]fw.Kit_Size{.Sm, .Md, .Lg}
				size_names := [?]string{"Sm", "Md", "Lg"}
				for size_idx in 0 ..< len(sizes) {
					if fw.kit_row(kit, {id = fmt.tprintf("sz_%d", size_idx), width = fw.size_grow(), gap_px = 6, cross_align = .Center, flags = {.Wrap_Children}}) {
						fw.kit_mono(kit, size_names[size_idx], .Dim, 11.0)
						if fw.kit_button_f(kit, "Primary###p_%d", size_idx, desc = {variant = .Primary, size = sizes[size_idx]}).clicked {
							state.click_count += 1
						}
						if fw.kit_button_f(kit, "Default###d_%d", size_idx, desc = {variant = .Default, size = sizes[size_idx]}).clicked {
							state.click_count += 1
						}
						if fw.kit_button_f(kit, "Ghost###g_%d", size_idx, desc = {variant = .Ghost, size = sizes[size_idx]}).clicked {
							state.click_count += 1
						}
						if fw.kit_button_f(kit, "Danger###x_%d", size_idx, desc = {variant = .Danger, size = sizes[size_idx]}).clicked {
							state.click_count += 1
						}
					}
				}
				if fw.kit_row(kit, {id = "switches_row", width = fw.size_grow(), gap_px = 14, cross_align = .Center, flags = {.Wrap_Children}}) {
					fw.kit_switch(kit, "Feature A", &state.switch_a)
					fw.kit_switch(kit, "Feature B", &state.switch_b)
					fw.kit_mono_f(kit, "Clicks: %d", state.click_count, tone = .Accent)
				}
			}

			if fw.kit_card(kit, {id = "typo_card", width = fw.size_grow(), pad_px = {14, 12}, gap_px = 8}) {
				fw.kit_heading(kit, "Typography & Text Overflow", 13.0)
				if fw.kit_row(kit, {id = "ovf_bar", width = fw.size_grow(), gap_px = 4, flags = {.Wrap_Children}}) {
					modes := [?]fw.UI_Text_Overflow{.Wrap_Word, .Wrap_Char, .Ellipsis, .Ellipsis_Middle, .Clip}
					names := [?]string{"Wrap Word", "Wrap Char", "Ellipsis", "Mid Ellipsis", "Clip"}
					for mode_idx in 0 ..< len(modes) {
						variant: fw.Kit_Button_Variant = .Primary if state.overflow_mode == modes[mode_idx] else .Ghost
						if fw.kit_button(kit, names[mode_idx], {variant = variant, size = .Sm}).clicked {
							state.overflow_mode = modes[mode_idx]
						}
					}
				}
				if fw.kit_well(kit, {id = "ovf_well", width = fw.size_grow(), pad_px = {10, 8}, flags = {.Clip_Children}}) {
					fw.kit_paragraph(
						kit,
						"C:/Projects/Automation/TSN/Schedules/Line_04_HighPriority_Deterministic_Cycle_2026.yang — resize the window to inspect live multi-pass text overflow.",
						.Primary,
						state.overflow_mode,
					)
				}
				fw.kit_label(kit, "Tone: Primary", .Primary)
				fw.kit_label(kit, "Tone: Secondary", .Secondary)
				fw.kit_label(kit, "Tone: Dim", .Dim)
				fw.kit_label(kit, "Tone: Accent", .Accent)
			}
		}

		// Row 2: Tier-1 Atomic Controls (Checkboxes, Segmented, Dropdown, Sliders, Badges, Progress)
		if fw.kit_card(kit, {id = "tier1_card", width = fw.size_grow(), pad_px = {14, 12}, gap_px = 10}) {
			if fw.kit_row(kit, {id = "tier1_hdr", width = fw.size_grow(), gap_px = 8, cross_align = .Center, flags = {.Wrap_Children}}) {
				fw.kit_heading(kit, "Tier-1 Atomic Controls", 13.0)
				fw.kit_badge(kit, "NEUTRAL", .Neutral)
				fw.kit_badge(kit, "ACCENT", .Accent)
				fw.kit_badge(kit, "OK", .Success)
				fw.kit_badge(kit, "WARN", .Warn)
				fw.kit_badge(kit, "ERR", .Danger)
				fw.kit_spacer(kit)
				tip_sig := fw.kit_button(kit, "Hover for Tooltip", {variant = .Ghost, size = .Sm})
				fw.kit_tooltip(kit, tip_sig.hovered, "Cursor-anchored floating tooltip (viewport-clamped)")
			}

			fw.kit_divider(kit, "SELECTION & VALUES")

			if fw.kit_row(kit, {id = "tier1_cols", width = fw.size_grow(), gap_px = 16}) {
				if fw.kit_col(kit, {id = "t1_left", width = fw.size_grow(), gap_px = 8, flags = {.Clip_Children}}) {
					all_checked := state.check_alpha && state.check_beta
					some_checked := state.check_alpha != state.check_beta
					master := all_checked
					if fw.kit_checkbox(kit, "Select All (Indeterminate demo)", &master, indeterminate = some_checked).clicked {
						state.check_alpha = master
						state.check_beta  = master
					}
					if fw.kit_row(kit, {id = "sub_chks", width = fw.size_grow(), pad_px = {16, 0}, gap_px = 12, flags = {.Wrap_Children}}) {
						fw.kit_checkbox(kit, "Channel Alpha", &state.check_alpha)
						fw.kit_checkbox(kit, "Channel Beta", &state.check_beta)
					}

					seg_opts := [?]string{"Fast", "Balanced", "Precise"}
					if fw.kit_row(kit, {id = "seg_row", width = fw.size_grow(), gap_px = 8, cross_align = .Center, flags = {.Wrap_Children}}) {
						fw.kit_label(kit, "Solver Mode", .Secondary)
						_ = fw.kit_segmented(kit, "solver_seg", seg_opts[:], &state.segment_idx)
					}

					dd_opts := [?]string{"Strict Priority", "TAS 802.1Qbv", "CBS 802.1Qav", "ATS 802.1Qcr"}
					if fw.kit_row(kit, {id = "dd_row", width = fw.size_grow(), gap_px = 8, cross_align = .Center, flags = {.Wrap_Children}}) {
						fw.kit_label(kit, "Traffic Shaper", .Secondary)
						_ = fw.kit_dropdown(kit, "shaper_dd", dd_opts[:], &state.dropdown_idx)
					}
				}

				if fw.kit_col(kit, {id = "t1_right", width = fw.size_grow(), gap_px = 8, flags = {.Clip_Children}}) {
					fw.kit_paragraph(kit, "Generic Float Slider (f32: 0.0 .. 1.0)", .Dim)
					_ = fw.kit_slider(kit, "load_slider", &state.slider_val, f32(0.0), f32(1.0), "%.2f")

					fw.kit_progress_bar(kit, state.slider_val, fmt.tprintf("Utilization %.0f%%", state.slider_val * 100.0))

					fw.kit_paragraph(kit, "Generic Integer Slider (u32: 0 .. 100)", .Dim)
					_ = fw.kit_slider(kit, "int_slider", &state.slider_u32, u32(0), u32(100), "%d%%")

					fw.kit_paragraph(kit, "Generic Drag Scrubber (Drag Left/Right, Shift = Fine)", .Dim)
					_ = fw.kit_drag(kit, "gain_drag", &state.drag_val, f32(-50.0), f32(50.0), 0.1, "%.2f", "dB")
				}
			}
		}

		// Row 3: Inputs (inside Collapsible Sections) + Reflection Property Inspector
		if fw.kit_row(kit, {id = "row_bot", width = fw.size_grow(), gap_px = 14}) {
			if fw.kit_card(kit, {id = "inputs_card", width = fw.size_grow(), pad_px = {14, 12}, gap_px = 8}) {
				fw.kit_heading(kit, "Collapsible Sections & Inputs", 13.0)
				if fw.kit_section(kit, "Basic Fields", &state.section_inputs) {
					fw.kit_paragraph(kit, "Text Field (UTF-8, Ctrl+Arrows, double-click select, clipboard)", .Dim)
					_ = fw.kit_text_field(kit, "txt_in", &state.text_value, "Type here...")

					fw.kit_paragraph(kit, "Unsigned Integer Field (10 .. 10000)", .Dim)
					_ = fw.kit_u32_field(kit, "u32_in", &state.int_value, 10, 10000, "ms")
				}
				if fw.kit_section(kit, "Advanced Voltage", &state.section_advanced) {
					fw.kit_paragraph(kit, "Float Field (0.01 .. 100.0)", .Dim)
					_ = fw.kit_f32_field(kit, "f32_in", &state.float_value, 0.01, 100.0, "V")
				}
			}

			if fw.kit_card(kit, {id = "insp_card", width = fw.size_grow(), pad_px = {14, 12}, gap_px = 8}) {
				fw.kit_heading(kit, "Reflection Property Inspector", 13.0)
				fw.kit_paragraph(kit, "Enum fields use kit_dropdown automatically!", .Dim)
				_ = fw.kit_inspect_struct(kit, &state.device, "dev_cfg")
			}
		}
	}

	// Modal Overlay Demo (blocks background hits cleanly via ui_overlay modal=true)
	if state.show_modal {
		scale := host.ui.dpi_scale
		modal_w := 360.0 * scale
		modal_h := 160.0 * scale
		modal_rect := fw.UI_Rect{
			x_px      = (host.ui.viewport_size_px.x - modal_w) * 0.5,
			y_px      = (host.ui.viewport_size_px.y - modal_h) * 0.5,
			width_px  = modal_w,
			height_px = modal_h,
		}
		modal_style := fw.UI_Box_Style{
			fill_color       = kit.theme.menu,
			border_color     = kit.theme.lime_line,
			borders_px       = fw.borders_all(1),
			radii_px         = fw.radii_all(8),
			shadow_color     = kit.theme.pop_shadow,
			shadow_offset_px = {0, 10},
			shadow_blur_px   = 24,
		}
		if fw.ui_overlay(kit.ui, {id = "demo_modal", floating_rect = modal_rect, pad_px = {16, 14}, gap_px = 10, style = modal_style}, modal = true) {
			fw.kit_heading(kit, "Modal Overlay Active", 14.0)
			fw.kit_paragraph(kit, "Background buttons and scrolling are occluded automatically while this modal is open. Press Esc or click Close.", .Secondary)
			fw.kit_spacer(kit)
			if fw.kit_row(kit, {id = "modal_btns", width = fw.size_grow(), gap_px = 8}) {
				fw.kit_spacer(kit)
				if fw.kit_button(kit, "Close", {variant = .Primary}).clicked {
					state.show_modal = false
				}
			}
		}
	}
}

main :: proc() {
	host: fw.App
	if !fw.app_init(&host, {width_px = 1060, height_px = 680, title = "Demo — Widgets Gallery"}) {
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
		text_value       = fw.text_buf_make(64, "Hello native GPU UI!"),
		int_value        = 250,
		float_value      = 3.30,
		device = Sample_Device_Config{
			label       = fw.text_buf_make(48, "Sensor_Ch01"),
			sample_hz   = 1000,
			gain        = 2.5,
			mode        = .Automatic,
			calibration = true,
		},
	}
	fw.app_run(&host, &state, demo_widgets_frame)
}
