package main

import "../../framework/base"
import "../../framework/ui"
import "../../framework/kit"
import "../../framework/app"

// =================================================================================================
// The smallest app: no docking, no JSON
// =================================================================================================

Minimal_State :: struct {
	name:      base.Text_Buf(64),
	dark_mode: bool,
	clicks:    int,
}

main :: proc() {
	host: app.App
	if app.init(
		&host,
		app.Desc {
			width      = ui.size_lp(640),
			height     = ui.size_lp(360),
			title      = "Minimal Example",
			theme_kind = .Light,
			ui         = {box_capacity = 256, cache_capacity = 512, scroll_capacity = 16},
		},
	) {
		defer app.shutdown(&host)

		state := Minimal_State {
			name = base.text_buf_make(64, "Odin Framework Example"),
		}
		app.run(&host, &state, {frame = minimal_frame})
	}
}


minimal_frame :: proc(host: ^app.App, state: ^Minimal_State, k: kit.Kit) {
	host.theme = kit.theme_make_dark() if state.dark_mode else kit.theme_make_light()

	if kit.col(
		k,
		{
			id     = "root",
			width  = ui.size_grow(),
			height = ui.size_grow(),
			pad_lp = {24, 24},
			gap_lp = 14,
			flags  = {.Scroll_Y, .Scroll_X},
		},
	) {
		kit.heading(k, "Minimal Framework Example", 16.0)
		kit.paragraph(
			k,
			"Standalone native GPU UI with zero docking or app assets. Resize the window narrower to see live Clay-style multi-pass text wrapping.",
			.Secondary,
		)

		if kit.card(k, {id = "card", width = ui.size_lp(360), pad_lp = {16, 14}, gap_lp = 10}) {
			kit.label(k, "Your Name", .Secondary)
			kit.text_field(k, "name", &state.name, "Type something...")

			if kit.row(k, {id = "actions", gap_lp = 10, cross_align = .Center}) {
				if kit.button_f(k, "Clicked %d###btn", state.clicks, desc = {variant = .Primary}).clicked {
					state.clicks += 1
				}
				kit.toggle(k, "Dark Theme###dark_sw", &state.dark_mode)
			}
		}
	}
}
