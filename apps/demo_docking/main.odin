package main

import "core:fmt"
import fw "../../framework"
import "../../framework/base"
import "../../framework/ui"

// =================================================================================================
// Demo: docking, with every option of Dock_UI_Desc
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
	dock:             fw.Dock_State,
	dock_desc:        fw.Dock_UI_Desc,
	dark_theme:       bool,
	hide_focus_edge:  bool,
	hover_pane_edge:  bool,
	flex_gap_lp:      f32,
	flex_align_idx:   int,
}

draw_layout_block :: proc(kit: fw.UI_Kit, label: string, width: ui.Size, height: ui.Size, accent := false) {
	style := ui.Box_Style{
		fill_color    = kit.theme.lime if accent else kit.theme.face1,
		border_color  = kit.theme.edge2,
		borders_px    = base.borders_all(1),
		radii_lp      = base.radii_all(6),
		font_id       = .Mono_500,
		font_size_lp  = 11.5,
		text_centered = true,
		text_color    = kit.theme.on_lime if accent else kit.theme.ink,
	}
	_ = ui.push_box(
		kit.ui,
		{
			id     = ui.id_from_string(kit.ui, label),
			flags  = {.Draw_Background, .Draw_Border, .Draw_Text, .Clip_Children},
			size   = {width, height},
			pad_lp = {8, 4},
			style  = style,
			text   = label,
		},
	)
}

demo_draw_dock_view :: proc(user_data: rawptr, kit: fw.UI_Kit, view_id: string, group_idx: i32) -> (handled: bool, changed: bool) {
	_ = group_idx
	state := cast(^Docking_Demo_State)user_data

	switch view_id {
	case "flex":
		fw.kit_heading(kit, "5-Pass Flexbox Sandbox", 14.0)
		fw.kit_paragraph(kit, "Drag splitters or tabs to resize this pane live and watch Fit, Fixed, Percent, and Grow boxes adapt.", .Secondary)

		aligns := [?]ui.Align{.Start, .Center, .End}
		align_names := [?]string{"Start", "Center", "End"}
		if fw.kit_row(kit, {id = "flex_ctrl", gap_lp = 6, cross_align = .Center}) {
			fw.kit_mono(kit, "Cross Align:", .Dim, 11.0)
			for idx in 0 ..< len(aligns) {
				if fw.kit_button(kit, align_names[idx], {variant = .Ghost, size = .Sm, selected = state.flex_align_idx == idx}).clicked {
					state.flex_align_idx = idx
					changed = true
				}
			}
		}

		if fw.kit_well(kit, {id = "flex_row_box", width = ui.size_grow(), height = ui.size_lp(90), pad_lp = {10, 10}, gap_lp = state.flex_gap_lp}) {
			if fw.kit_row(kit, {id = "flex_demo_row", width = ui.size_grow(), height = ui.size_grow(), gap_lp = state.flex_gap_lp, cross_align = aligns[state.flex_align_idx]}) {
				draw_layout_block(kit, "Fit", ui.size_fit(), ui.size_lp(30))
				draw_layout_block(kit, "Fixed 90px", ui.size_lp(90), ui.size_lp(44))
				draw_layout_block(kit, "Grow (1)", ui.size_grow(1.0), ui.size_lp(56), accent = true)
				draw_layout_block(kit, "Grow (2)", ui.size_grow(2.0), ui.size_lp(38))
			}
		}

		if fw.kit_well(kit, {id = "pct_box", width = ui.size_grow(), pad_lp = {10, 10}, gap_lp = 6}) {
			fw.kit_mono(kit, "Percent Row: 25% | 50% | 25%", .Dim, 11.0)
			if fw.kit_row(kit, {id = "pct_row", width = ui.size_grow(), gap_lp = 6}) {
				draw_layout_block(kit, "25%", ui.size_percent(0.25), ui.size_lp(32))
				draw_layout_block(kit, "50%", ui.size_percent(0.50), ui.size_lp(32), accent = true)
				draw_layout_block(kit, "25%##right", ui.size_percent(0.25), ui.size_lp(32))
			}
		}
		return true, changed

	case "props":
		fw.kit_heading(kit, "Live Dock_UI_Desc Knobs", 13.0)

		fw.kit_label(kit, "Tab Style", .Dim)
		tab_names := [?]string{"Underline", "Pill", "Folder"}
		tab_idx := int(state.dock_desc.tab_style)
		if fw.kit_segmented(kit, "tab_styles", tab_names[:], &tab_idx) {
			state.dock_desc.tab_style = fw.Dock_Tab_Style(tab_idx)
			changed = true
		}

		fw.kit_label(kit, "Splitter Style", .Dim)
		sp_names := [?]string{"Center", "Cursor", "Dots", "Line"}
		sp_idx := int(state.dock_desc.splitter_style)
		if fw.kit_segmented(kit, "sp_styles", sp_names[:], &sp_idx) {
			state.dock_desc.splitter_style = fw.Dock_Splitter_Style(sp_idx)
			changed = true
		}

		fw.kit_label(kit, "Tab Overflow Mode", .Dim)
		ovf_names := [?]string{"Menu", "< >", "Scroll"}
		ovf_idx := int(state.dock_desc.tab_overflow)
		if fw.kit_segmented(kit, "ovf_styles", ovf_names[:], &ovf_idx) {
			state.dock_desc.tab_overflow = fw.Dock_Tab_Overflow(ovf_idx)
			changed = true
		}

		fw.kit_label(kit, "Close Button Mode", .Dim)
		close_names := [?]string{"Always", "Hover", "Never"}
		close_idx := int(state.dock_desc.tab_close_mode)
		if fw.kit_segmented(kit, "close_modes", close_names[:], &close_idx) {
			state.dock_desc.tab_close_mode = fw.Dock_Tab_Close_Mode(close_idx)
			changed = true
		}

		fw.kit_switch(kit, "Hide Focus Border", &state.hide_focus_edge)
		fw.kit_switch(kit, "Highlight Hovered Pane", &state.hover_pane_edge)
		return true, changed

	case "metrics":
		fw.kit_heading(kit, "Live Dock Tree Metrics", 13.0)
		fw.kit_mono_f(kit, "Total Tabs: %d", fw.dock_total_tab_count(&state.dock.active_tree), tone = .Primary)
		fw.kit_mono_f(kit, "Splitters: %d", state.dock.active_tree.splitter_count, tone = .Secondary)
		fw.kit_mono_f(kit, "UI Boxes: %d", kit.ui.box_count, tone = .Secondary)
		return true, false
	}

	return false, false
}

demo_docking_frame :: proc(host: ^fw.App, state: ^Docking_Demo_State) {
	host.theme = fw.theme_make_dark() if state.dark_theme else fw.theme_make_light()

	state.dock_desc.flags = {}
	if state.hide_focus_edge do state.dock_desc.flags += {.Hide_Focus_Border}
	if state.hover_pane_edge do state.dock_desc.flags += {.Highlight_Hover_Pane}

	kit   := fw.app_kit(host)
	scale := host.ui.dpi_scale
	TOPBAR_H_LP :: f32(36)

	if fw.kit_row(kit, {id = "topbar", width = ui.size_grow(), height = ui.size_lp(TOPBAR_H_LP), pad_lp = {10, 0}, gap_lp = 10, cross_align = .Center}) {
		fw.kit_mono(kit, "docking-demo", .Primary, 12.5)
		for ws_idx in 0 ..< state.dock.template_count {
			template := &state.dock.templates[ws_idx]
			if fw.kit_workspace_tab(kit, template.name, ws_idx == state.dock.active_workspace).clicked {
				fw.dock_select_workspace(&state.dock, ws_idx)
			}
		}
		fw.kit_spacer(kit)
		if fw.kit_button(kit, "Reset Layout", {size = .Sm}).clicked {
			fw.dock_reset_workspace(&state.dock)
		}
		fw.kit_switch(kit, "Dark", &state.dark_theme)
	}

	gap_phys_px := kit.theme.gap_lp * scale
	dock_top_px := TOPBAR_H_LP * scale
	dock_bounds := base.Rect{
		x_px      = gap_phys_px,
		y_px      = dock_top_px,
		width_px  = max(host.ui.viewport_size_px.x - gap_phys_px * 2, 0),
		height_px = max(host.ui.viewport_size_px.y - dock_top_px - gap_phys_px, 0),
	}
	fw.kit_spacer(kit)
	fw.kit_dock_workspace(kit, &state.dock, dock_bounds, gap_phys_px, demo_draw_dock_view, state, state.dock_desc)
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
	fw.dock_init(&state.dock, views_bytes, workspaces_bytes, DEMO_WORKSPACE_ORDER[:])
	defer fw.dock_shutdown(&state.dock)
	fw.dock_find_view(&state.dock, "console").badge_count = 3
	fw.dock_find_view(&state.dock, "canvas").modified     = true

	fw.app_run(&host, state, demo_docking_frame)
}
