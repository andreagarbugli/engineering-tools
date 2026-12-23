package main

import "core:fmt"
import fw "../../framework"
import "../../framework/base"
import "../../framework/ui"
import "../../framework/kit"

// =================================================================================================
// Demo: docking, with every option of kit.Dock_UI_Desc
// =================================================================================================

DEMO_VIEWS_JSON :: `{
  "views": [
    {"id":"flex",    "title":"Flexbox Sandbox", "group":"Layout", "doc":true},
    {"id":"canvas",  "title":"Viewport",        "group":"Layout", "doc":true},
    {"id":"outline", "title":"Outline",         "group":"Tools",  "doc":false},
    {"id":"props",   "title":"Dock Style",      "group":"Tools",  "doc":false},
    {"id":"console", "title":"Console",         "group":"Tools",  "doc":false},
    {"id":"metrics", "title":"Metrics",         "group":"Tools",  "doc":false},
    {"id":"extra_a", "title":"Extra Tab A",     "group":"Tools",  "doc":false},
    {"id":"extra_b", "title":"Extra Tab B",     "group":"Tools",  "doc":false}
  ]
}`

DEMO_WORKSPACES_JSON :: `{
  "workspaces": {
    "Split": {
      "t": "s", "d": "r", "w": 1,
      "k": [
        {"t": "g", "w": 22, "tabs": ["outline", "extra_a", "extra_b"], "on": "outline"},
        {
          "t": "s", "d": "c", "w": 52,
          "k": [
            {"t": "g", "w": 68, "tabs": ["flex", "canvas"], "on": "flex"},
            {"t": "g", "w": 32, "tabs": ["console", "metrics"], "on": "console"}
          ]
        },
        {"t": "g", "w": 26, "tabs": ["props"], "on": "props"}
      ]
    },
    "Focus": {
      "t": "s", "d": "r", "w": 1,
      "k": [
        {"t": "g", "w": 70, "tabs": ["flex", "canvas", "console"], "on": "flex"},
        {"t": "g", "w": 30, "tabs": ["props", "outline"], "on": "props"}
      ]
    }
  }
}`

@(rodata)
DEMO_WORKSPACE_ORDER := [?]string{"Split", "Focus"}

Docking_Demo_State :: struct {
	dock:             kit.Dock_State,
	dock_desc:        kit.Dock_UI_Desc,
	dark_theme:       bool,
	hide_focus_edge:  bool,
	hover_pane_edge:  bool,
	flex_gap_lp:      f32,
	flex_align_idx:   int,
}

draw_layout_block :: proc(k: kit.Kit, label: string, width: ui.Size, height: ui.Size, accent := false) {
	style := ui.Box_Style{
		fill_color    = k.theme.lime if accent else k.theme.face1,
		border_color  = k.theme.edge2,
		borders_px    = base.borders_all(1),
		radii_lp      = base.radii_all(6),
		font_id       = .Mono_500,
		font_size_lp  = 11.5,
		text_centered = true,
		text_color    = k.theme.on_lime if accent else k.theme.ink,
	}
	_ = ui.push_box(
		k.ui,
		{
			id     = ui.id_from_string(k.ui, label),
			flags  = {.Draw_Background, .Draw_Border, .Draw_Text, .Clip_Children},
			size   = {width, height},
			pad_lp = {8, 4},
			style  = style,
			text   = label,
		},
	)
}

demo_draw_dock_view :: proc(user_data: rawptr, k: kit.Kit, view_id: string, group_idx: i32) -> (handled: bool, changed: bool) {
	_ = group_idx
	state := cast(^Docking_Demo_State)user_data

	switch view_id {
	case "flex":
		kit.heading(k, "5-Pass Flexbox Sandbox", 14.0)
		kit.paragraph(k, "Drag splitters or tabs to resize this pane live and watch Fit, Fixed, Percent, and Grow boxes adapt.", .Secondary)

		aligns := [?]ui.Align{.Start, .Center, .End}
		align_names := [?]string{"Start", "Center", "End"}
		if kit.row(k, {id = "flex_ctrl", gap_lp = 6, cross_align = .Center}) {
			kit.mono(k, "Cross Align:", .Dim, 11.0)
			for idx in 0 ..< len(aligns) {
				if kit.button(k, align_names[idx], {variant = .Ghost, size = .Sm, selected = state.flex_align_idx == idx}).clicked {
					state.flex_align_idx = idx
					changed = true
				}
			}
		}

		if kit.well(k, {id = "flex_row_box", width = ui.size_grow(), height = ui.size_lp(90), pad_lp = {10, 10}, gap_lp = state.flex_gap_lp}) {
			if kit.row(k, {id = "flex_demo_row", width = ui.size_grow(), height = ui.size_grow(), gap_lp = state.flex_gap_lp, cross_align = aligns[state.flex_align_idx]}) {
				draw_layout_block(k, "Fit", ui.size_fit(), ui.size_lp(30))
				draw_layout_block(k, "Fixed 90px", ui.size_lp(90), ui.size_lp(44))
				draw_layout_block(k, "Grow (1)", ui.size_grow(1.0), ui.size_lp(56), accent = true)
				draw_layout_block(k, "Grow (2)", ui.size_grow(2.0), ui.size_lp(38))
			}
		}

		if kit.well(k, {id = "pct_box", width = ui.size_grow(), pad_lp = {10, 10}, gap_lp = 6}) {
			kit.mono(k, "Percent Row: 25% | 50% | 25%", .Dim, 11.0)
			if kit.row(k, {id = "pct_row", width = ui.size_grow(), gap_lp = 6}) {
				draw_layout_block(k, "25%", ui.size_percent(0.25), ui.size_lp(32))
				draw_layout_block(k, "50%", ui.size_percent(0.50), ui.size_lp(32), accent = true)
				draw_layout_block(k, "25%##right", ui.size_percent(0.25), ui.size_lp(32))
			}
		}
		return true, changed

	case "props":
		kit.heading(k, "Live Dock_UI_Desc Knobs", 13.0)

		kit.label(k, "Tab Style", .Dim)
		tab_names := [?]string{"Underline", "Pill", "Folder"}
		tab_idx := int(state.dock_desc.tab_style)
		if kit.segmented(k, "tab_styles", tab_names[:], &tab_idx) {
			state.dock_desc.tab_style = kit.Dock_Tab_Style(tab_idx)
			changed = true
		}

		kit.label(k, "Splitter Style", .Dim)
		sp_names := [?]string{"Center", "Cursor", "Dots", "Line"}
		sp_idx := int(state.dock_desc.splitter_style)
		if kit.segmented(k, "sp_styles", sp_names[:], &sp_idx) {
			state.dock_desc.splitter_style = kit.Dock_Splitter_Style(sp_idx)
			changed = true
		}

		kit.label(k, "Tab Overflow Mode", .Dim)
		ovf_names := [?]string{"Menu", "< >", "Scroll"}
		ovf_idx := int(state.dock_desc.tab_overflow)
		if kit.segmented(k, "ovf_styles", ovf_names[:], &ovf_idx) {
			state.dock_desc.tab_overflow = kit.Dock_Tab_Overflow(ovf_idx)
			changed = true
		}

		kit.label(k, "Close Button Mode", .Dim)
		close_names := [?]string{"Always", "Hover", "Never"}
		close_idx := int(state.dock_desc.tab_close_mode)
		if kit.segmented(k, "close_modes", close_names[:], &close_idx) {
			state.dock_desc.tab_close_mode = kit.Dock_Tab_Close_Mode(close_idx)
			changed = true
		}

		kit.toggle(k, "Hide Focus Border", &state.hide_focus_edge)
		kit.toggle(k, "Highlight Hovered Pane", &state.hover_pane_edge)
		return true, changed

	case "metrics":
		kit.heading(k, "Live Dock Tree Metrics", 13.0)
		kit.mono_f(k, "Total Tabs: %d", kit.dock_total_tab_count(&state.dock.active_tree), tone = .Primary)
		kit.mono_f(k, "Splitters: %d", state.dock.active_tree.splitter_count, tone = .Secondary)
		kit.mono_f(k, "UI Boxes: %d", k.ui.box_count, tone = .Secondary)
		return true, false
	}

	return false, false
}

demo_docking_frame :: proc(host: ^fw.App, state: ^Docking_Demo_State) {
	host.theme = kit.theme_make_dark() if state.dark_theme else kit.theme_make_light()

	state.dock_desc.flags = {}
	if state.hide_focus_edge do state.dock_desc.flags += {.Hide_Focus_Border}
	if state.hover_pane_edge do state.dock_desc.flags += {.Highlight_Hover_Pane}

	k     := fw.app_kit(host)
	scale := host.ui.dpi_scale
	TOPBAR_H_LP :: f32(36)

	if kit.row(k, {id = "topbar", width = ui.size_grow(), height = ui.size_lp(TOPBAR_H_LP), pad_lp = {10, 0}, gap_lp = 10, cross_align = .Center}) {
		kit.mono(k, "docking-demo", .Primary, 12.5)
		for ws_idx in 0 ..< state.dock.template_count {
			template := &state.dock.templates[ws_idx]
			if kit.workspace_tab(k, template.name, ws_idx == state.dock.active_workspace).clicked {
				kit.dock_select_workspace(&state.dock, ws_idx)
			}
		}
		kit.spacer(k)
		if kit.button(k, "Reset Layout", {size = .Sm}).clicked {
			kit.dock_reset_workspace(&state.dock)
		}
		kit.toggle(k, "Dark", &state.dark_theme)
	}

	gap_phys_px := k.theme.gap_lp * scale
	dock_top_px := TOPBAR_H_LP * scale
	dock_bounds := base.Rect{
		x_px      = gap_phys_px,
		y_px      = dock_top_px,
		width_px  = max(host.ui.viewport_size_px.x - gap_phys_px * 2, 0),
		height_px = max(host.ui.viewport_size_px.y - dock_top_px - gap_phys_px, 0),
	}
	kit.spacer(k)
	kit.dock_workspace(k, &state.dock, dock_bounds, gap_phys_px, demo_draw_dock_view, state, state.dock_desc)
}

main :: proc() {
	host: fw.App
	if !fw.app_init(&host, {width = ui.size_lp(1180), height = ui.size_lp(720), title = "Demo — Layout & Docking Playground", options = {.Quit_On_Escape}, devtools = .Always}) {
		fmt.eprintln("demo_docking: app_init failed")
		return
	}
	defer fw.app_shutdown(&host)

	state := new(Docking_Demo_State)
	defer free(state)
	state.dark_theme  = true
	state.flex_gap_lp = 8.0
	state.flex_align_idx = 1

	views_bytes      := transmute([]u8)string(DEMO_VIEWS_JSON)
	workspaces_bytes := transmute([]u8)string(DEMO_WORKSPACES_JSON)
	kit.dock_init(&state.dock, views_bytes, workspaces_bytes, DEMO_WORKSPACE_ORDER[:])
	defer kit.dock_shutdown(&state.dock)
	kit.dock_find_view(&state.dock, "console").badge_count = 3
	kit.dock_find_view(&state.dock, "canvas").modified     = true

	fw.app_run(&host, state, demo_docking_frame)
}
