package main

import fw "../../framework"

// =================================================================================================
// Minimal Standalone App — Proves `framework/` Works With Zero Docking & Zero JSON Assets
// Build & run: `build.bat debug minimal && build\minimal.exe`
// =================================================================================================

Minimal_State :: struct {
	name:      fw.Text_Buf(64),
	dark_mode: bool,
	clicks:    int,
}

minimal_frame :: proc(app: ^fw.App, user_data: rawptr) {
	s := cast(^Minimal_State)user_data
	app.theme = fw.theme_make_dark() if s.dark_mode else fw.theme_make_light()
	k := fw.app_kit(app)

	if fw.kit_col(
		k,
		{
			id = "root",
			width = fw.size_grow(),
			height = fw.size_grow(),
			pad_px = {24, 24},
			gap_px = 14,
			flags  = { .Scroll_Y, .Scroll_X },
		},
	) {
		fw.kit_heading(k, "Minimal Framework Example", 16.0)
		fw.kit_paragraph(
			k,
			"Standalone native GPU UI with zero docking or app assets. Resize the window narrower to see live Clay-style multi-pass text wrapping.",
			.Secondary,
		)

		if fw.kit_card(
			k,
			{id = "card", width = fw.size_px(360), pad_px = {16, 14}, gap_px = 10},
		) {
			fw.kit_label(k, "Your Name", .Secondary)
			fw.kit_text_field(k, "name", &s.name, "Type something...")

			if fw.kit_row(k, {id = "actions", gap_px = 10, cross_align = .Center}) {
				if fw.kit_button_f(k, "Clicked %d###btn", s.clicks, desc = {variant = .Primary}).clicked {
					s.clicks += 1
				}
				fw.kit_switch(k, "Dark Theme###dark_sw", &s.dark_mode)
			}
		}
	}
}

main :: proc() {
	app: fw.App
	if fw.app_init(
		&app,
		fw.App_Desc {
			width_px = 640,
			height_px = 360,
			title = "Minimal Example",
			theme_kind = .Light,
			ui = {box_capacity = 256, cache_capacity = 512, scroll_capacity = 16},
		},
	) {
		defer fw.app_shutdown(&app)

		state := Minimal_State {
			name = fw.text_buf_make(64, "Odin Framework Example"),
		}
		fw.app_run(&app, minimal_frame, &state)
	}
}
