package main

import "core:fmt"

import fw "../../framework"

// =================================================================================================
// Minimal Standalone App — Proves `framework/` Works With Zero Docking & Zero JSON Assets
// Build & run: `build.bat debug minimal && build\minimal.exe`
// =================================================================================================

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

		dark_mode := false
		clicks := 0

		for fw.app_step(&app) {
			if fw.app_begin_frame(&app) {
				app.theme = fw.theme_make_dark() if dark_mode else fw.theme_make_light()
				k := fw.kit_make(&app.ui, &app.theme)

				if fw.ui_col(
					k.ui,
					{
						id = "root",
						width = fw.ui_grow(),
						height = fw.ui_grow(),
						pad_px = {24, 24},
						gap_px = 14,
					},
				) {
					fw.kit_heading(k, "Minimal Framework Example", 16.0)
					fw.kit_label(
						k,
						"Standalone native GPU UI with zero docking or app assets.",
						.Secondary,
					)

					if fw.ui_col(
						k.ui,
						{
							id = "card",
							width = fw.ui_px(360),
							pad_px = {16, 14},
							gap_px = 10,
							style = fw.style_island(k.theme),
						},
					) {
						if fw.ui_row(k.ui, {id = "actions", gap_px = 10, cross_align = .Center}) {
							if fw.kit_button(k, fmt.tprintf("Clicked %d###btn", clicks), true).clicked {
								clicks += 1
								fw.app_request_redraw(&app)
							}
							if fw.kit_switch(k, "Dark Theme###dark_sw", &dark_mode).clicked {
								fw.app_request_redraw(&app)
							}
						}
					}
				}

				fw.app_end_frame(&app)
			}
		}
	}
}
