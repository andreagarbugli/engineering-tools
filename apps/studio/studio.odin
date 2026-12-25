package main

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:slice"

import "../../framework/base"
import "../../framework/font"
import "../../framework/ui"
import "../../framework/kit"
import "../../framework/app"

// =================================================================================================
// Studio: assets, demo data, views
// =================================================================================================

STUDIO_VIEWS_JSON :: #load("assets/views.json")
STUDIO_WORKSPACES_JSON :: #load("assets/workspaces.json")

@(rodata)
STUDIO_WORKSPACE_ORDER := [?]string {
	"Design",
	"Network",
	"Timing",
	"Node",
	"Commission",
	"Deploy",
	"Script",
	"Automation",
	"Runs",
}

@(rodata)
STUDIO_EDITOR_VIEWS := [?]string{"script", "log"}

Studio_Font :: struct {
	file:  string,
	roles: bit_set[kit.Font_Role],
}

@(rodata)
STUDIO_FONTS := [?]Studio_Font {
	{"segoeui.ttf", {.Body}},
	{"seguisb.ttf", {.Strong, .Heading}}, // Segoe UI Semibold
	{"CascadiaMono.ttf", {.Mono}},
}

// From Windows. What is missing, also on another system, stays the built-in font.
// Mapped, not read: only the used parts take memory. Never unmapped, the text needs them until the end.
studio_fonts_load :: proc(host: ^app.App) {
	windows_dir := os.get_env("WINDIR", context.temp_allocator)
	for entry in STUDIO_FONTS {
		path      := fmt.tprintf("%s/Fonts/%s", windows_dir, entry.file)
		data, err := virtual.map_file_from_path(path, {.Read})
		if err != nil do continue
		id, ok := font.load(&host.text, data)
		if !ok {
			virtual.unmap_file(data)
			continue
		}
		for role in entry.roles do host.fonts[role] = id
	}
}

studio_sync_theme :: proc(state: ^App_State) {
	t := kit.theme_make_dark() if state.theme_kind == .Dark else kit.theme_make_light()
	if state.flat_style {
		kit.theme_apply_flat(&t)
	}
	state.host.theme = t
}

studio_apply_commands :: proc(state: ^App_State) {
	if state.cmds.count == 0 do return
	now_ms := model_now_ms(&state.model)
	for i in u32(0) ..< state.cmds.count {
		_ = model_apply_command(&state.model, state.cmds.items[i], now_ms)
	}
	state.cmds.count = 0
	app.request_redraw(&state.host)
}

// Limits that depend on other fields.
@(private = "file")
studio_stream_field_rule :: proc(user_data: rawptr, field_name: string) -> kit.Field_Rule {
	stream := cast(^TSN_Stream)user_data
	rule: kit.Field_Rule

	// At most half the period.
	if field_name == "jitter_ms" {
		rule.min_f64 = 0.001
		rule.max_f64 = max(f64(stream.period_us) * 0.0005, 0.001)
		rule.has_range = true
	}

	// No schedule: timing is read-only.
	if !stream.enabled && field_name != "name" && field_name != "enabled" {
		rule.read_only = true
	}

	return rule
}

@(private = "file")
studio_draw_dock_view :: proc(
	user_data: rawptr,
	k: kit.Kit,
	view_id: string,
	group_idx: i32,
) -> (
	handled: bool,
	changed: bool,
) {
	state := cast(^App_State)user_data
	t     := k.theme
	has_keys := state.dock.active_tree.focused_group == group_idx // Ctrl+F is for the panel in use

	switch view_id {
	case "props":
		kit.heading(k, "Stream Properties")
		if kit.row(
			k,
			{id = "props_bar", width = ui.size_grow(), gap_lp = 4, cross_align = .Center},
		) {
			if kit.button(k, "Undo###cmd_undo", {size = .Sm, disabled = !base.undo_tree_can_undo(&state.model.history)}).clicked {
				cmd_push(&state.cmds, Cmd_Undo{})
			}
			if kit.button(k, "Redo###cmd_redo", {size = .Sm, disabled = !base.undo_tree_can_redo(&state.model.history)}).clicked {
				cmd_push(&state.cmds, Cmd_Redo{})
			}
			kit.spacer(k)
			if kit.button(k, "+ Add###cmd_add", {size = .Sm}).clicked {
				state.picked_action = .Add_Stream
			}
			if kit.button(k, "Del###cmd_del", {variant = .Danger, size = .Sm, disabled = .Disabled in studio_action_state(state, .Delete_Stream)}).clicked {
				state.picked_action = .Delete_Stream
			}
		}

		if cur := model_get_stream(&state.model, state.model.selected_stream); cur != nil {
			sub := k
			sub.font = .Mono
			sub.font_size_lp = t.text_lp[.Small]
			kit.paragraph_f(
				sub,
				"Stream #%d (gen %d)  ·  rev %d  ·  commits %d",
				state.model.selected_stream.index,
				state.model.selected_stream.gen,
				state.model.revision,
				state.model.history.count - 1,
				tone = .Dim,
			)

			// Edits a copy and sends a command. The ids carry the stream, so a field still being edited does not
			// move over to the stream just selected.
			edited    := cur^
			id_prefix := fmt.tprintf("stream_%d_%d", state.model.selected_stream.index, state.model.selected_stream.gen)
			if kit.inspect_struct(k, &edited, id_prefix, studio_stream_field_rule, &edited) {
				cmd_push(
					&state.cmds,
					Cmd_Update_Stream {
						id = state.model.selected_stream,
						before = cur^,
						after = edited,
					},
				)
				changed = true
			}
		} else {
			kit.label(k, "No stream selected.", .Dim)
		}
		return true, changed

	case "checks":
		kit.heading(k, "Live TSN Validation")
		if !state.worker.has_report {
			kit.mono(k, "Running background checks...", .Dim, t.text_lp[.Small])
			return true, false
		}

		rep := &state.worker.latest_report
		sub := k
		sub.font = .Mono
		sub.font_size_lp = t.text_lp[.Small]
		kit.paragraph_f(
			sub,
			"1G Util: %.1f%%  ·  Pass %d  ·  Warn %d  ·  Fail %d  ·  %.2fms",
			rep.utilization_pct,
			rep.pass_count,
			rep.warn_count,
			rep.fail_count,
			rep.compute_ms,
			tone = .Primary if rep.fail_count == 0 else .Accent,
		)

		if rep.diag_count == 0 {
			kit.label(k, "All enabled streams pass timing checks.", .Secondary)
		} else {
			for i in u32(0) ..< rep.diag_count {
				d := &rep.diags[i]
				// Red is for the few words that matter, not for whole rows.
				if kit.row(k, {id = fmt.tprintf("diag_%d", i), width = ui.size_grow(), gap_lp = 4, cross_align = .Center}) {
					if d.severity == .Error do kit.badge(k, "ERR", .Danger)
					else                    do kit.badge(k, "WARN", .Warn)
					if kit.button_f(k, "%s###open", base.text_buf_str(&d.message), desc = {variant = .Ghost, size = .Sm, width = ui.size_grow(), align_left = true}).clicked {
						cmd_push(&state.cmds, Cmd_Select_Stream{id = d.stream})
						changed = true
					}
				}
			}
			if hidden_count := rep.warn_count + rep.fail_count - rep.diag_count; hidden_count > 0 {
				kit.mono_f(k, "+%d more not listed", hidden_count, tone = .Dim)
			}
		}
		return true, changed

	case "streams":
		search := kit.search_bar(k, "streams_search", &state.streams_search, state.streams_table.body_id, state.sorted_count, has_keys)
		studio_sync_sorted_streams(state, force_resort = search.changed)
		row_count := state.sorted_count
		query     := base.text_buf_str(&state.streams_search.text)

		selected_row := ui.INDEX_NONE
		for scan_idx in 0 ..< row_count {
			if state.sorted_ids[scan_idx] == state.model.selected_stream {
				selected_row = scan_idx
				break
			}
		}
		if (search.closed || search.entered) && selected_row != ui.INDEX_NONE {
			_ = kit.list_show_row(k.ui, state.streams_table.body_id, selected_row, row_count, state.streams_table.active_row_h_lp, STUDIO_SHOW_MARGIN)
		}
		if search.entered && selected_row == ui.INDEX_NONE && row_count > 0 {
			cmd_push(&state.cmds, Cmd_Select_Stream{id = state.sorted_ids[0]})
			changed = true
		}

		if kit.table(k, "streams_tbl", &state.streams_table, row_count) {
			visible_range := state.streams_table.range
			for row_idx in visible_range.first_row ..< visible_range.last_row {
				stream_id := state.sorted_ids[row_idx]
				stream := &state.model.streams[stream_id.index].data
				is_selected := stream_id == state.model.selected_stream

				if kit.table_row(k, &state.streams_table, row_idx, is_selected, studio_tree_id_from_stream(stream_id)) {
					kit.table_cell(k, &state.streams_table, 0, base.text_buf_str(&stream.name), find = query)
					kit.table_cell_f(
						k,
						&state.streams_table,
						1,
						"%d",
						stream.period_us,
						tone = .Secondary,
						mono = true,
					)
					kit.table_cell_f(
						k,
						&state.streams_table,
						2,
						"%d",
						stream.max_frame_bytes,
						tone = .Secondary,
						mono = true,
					)
					kit.table_cell_f(
						k,
						&state.streams_table,
						3,
						"%d",
						stream.pcp,
						tone = .Secondary,
						mono = true,
					)
					kit.table_cell_f(
						k,
						&state.streams_table,
						4,
						"%.3f",
						stream.jitter_ms,
						tone = .Secondary,
						mono = true,
					)
					kit.table_cell(
						k,
						&state.streams_table,
						5,
						STUDIO_SHAPER_NAMES[stream.shaper],
						tone = .Dim,
					)
					// A switch only where it is about to be used: a column full of them is loud.
					if is_selected || state.streams_table.row_hovered {
						if kit.table_cell_box(k, &state.streams_table, 6) {
							edited := stream^
							kit.spacer(k)
							if kit.toggle(k, "##enabled", &edited.enabled).clicked {
								cmd_push(&state.cmds, Cmd_Update_Stream{id = stream_id, before = stream^, after = edited})
								changed = true
								// This switch goes away with the mouse, and the focus must not.
								if !is_selected do k.ui.focus_id = state.streams_table.body_id
							}
							kit.spacer(k)
						}
					} else {
						kit.table_cell(
							k,
							&state.streams_table,
							6,
							"on" if stream.enabled else "OFF",
							tone = .Dim if stream.enabled else .Primary,
							mono = true,
						)
					}
				}
			}
		}
		if state.streams_table.sort_changed {
			studio_sync_sorted_streams(state, force_resort = true)
			changed = true
		}
		if state.streams_table.clicked_row >= 0 && state.streams_table.clicked_row < row_count {
			cmd_push(
				&state.cmds,
				Cmd_Select_Stream{id = state.sorted_ids[state.streams_table.clicked_row]},
			)
			changed = true
		}
		if pressed_row := studio_stream_menu(state, k, selected_row, row_count); pressed_row != ui.INDEX_NONE {
			cmd_push(&state.cmds, Cmd_Select_Stream{id = state.sorted_ids[pressed_row]})
			changed = true
		}
		if next_row, nav_changed := kit.table_navigate(k, &state.streams_table, selected_row, row_count); nav_changed {
			cmd_push(&state.cmds, Cmd_Select_Stream{id = state.sorted_ids[next_row]})
			changed = true
		}
		return true, changed

	case "project":
		tree_id := ui.id_from_string(k.ui, "project_tree") // Of the tree below
		search  := kit.search_bar(k, "project_search", &state.tree_search, tree_id, state.tree_match_count, has_keys)
		query   := base.text_buf_str(&state.tree_search.text)
		if search.changed do state.tree_dirty = true
		if search.closed  do studio_show_in_tree(state)
		if search.entered do state.tree_scrolls_to = true
		studio_sync_project_tree(state)
		selected_tree_id := studio_tree_id_from_stream(state.model.selected_stream)
		if state.tree_scrolls_to {
			state.tree_scrolls_to = false
			for row, row_idx in state.tree_shown {
				if row.id != selected_tree_id do continue
				state.tree_scrolls_to = !kit.list_show_row(k.ui, tree_id, row_idx, len(state.tree_shown), kit.TREE_ROW_H_LP, STUDIO_SHOW_MARGIN)
				break
			}
		}
		if search.entered {
			match_id := kit.tree_match(state.tree_shown, query, selected_tree_id)
			if stream_id, is_stream := studio_stream_from_tree_id(match_id); is_stream && match_id != selected_tree_id {
				cmd_push(&state.cmds, Cmd_Select_Stream{id = stream_id})
				changed = true
			}
		}
		tree_result := kit.tree(
			k,
			"project_tree",
			state.tree_shown,
			selected_tree_id,
			{find = query},
		)

		toggle_id := tree_result.toggled_id
		if toggle_id == 0 && tree_result.clicked_id != 0 {
			if stream_id, is_stream := studio_stream_from_tree_id(tree_result.clicked_id);
			   is_stream {
				cmd_push(&state.cmds, Cmd_Select_Stream{id = stream_id})
				changed = true
			} else if len(query) == 0 {
				// The label toggles too.
				toggle_id = tree_result.clicked_id
			}
		}
		if toggle_id == TREE_ID_ROOT {
			state.tree_expanded[0] = !state.tree_expanded[0]
			state.tree_dirty = true
			changed = true
		} else if toggle_id >= TREE_ID_SHAPER_BASE &&
		   toggle_id < TREE_ID_SHAPER_BASE + u64(len(TSN_Shaper_Kind)) {
			slot := 1 + int(toggle_id - TREE_ID_SHAPER_BASE)
			state.tree_expanded[slot] = !state.tree_expanded[slot]
			state.tree_dirty = true
			changed = true
		}
		return true, changed

	case "ua":
		return true, studio_ua_draw(&state.ua, k, has_keys)

	case "script":
		if kit.code_editor(
			k,
			"studio_script_ed",
			&state.script_editor,
			{
				flags         = {.Frameless},
				font_id       = k.fonts[.Mono],
				tokenize_line = studio_tokenize_lua_line,
				line_comment  = "--",
			},
		) {
			changed = true
		}
		studio_draw_editor_status(k, &state.script_editor)
		return true, changed

	case "log":
		if kit.code_editor(
			k,
			"studio_notes_ed",
			&state.notes_editor,
			{
				flags   = {.Frameless},
				font_id = k.fonts[.Body],
			},
		) {
			changed = true
		}
		studio_draw_editor_status(k, &state.notes_editor)
		return true, changed

	}

	return false, false
}

STUDIO_SHOW_MARGIN :: 3 // Rows kept visible around the one we go to

Stream_Action :: enum u32 {
	None,
	Turn_On_Off,
	Copy_Name,
	Show_In_Project,
	Find,
	Delete,
}

// Right click on a row of the streams table. The items are about the selected stream.
@(private = "file", require_results)
studio_stream_menu :: proc(state: ^App_State, k: kit.Kit, selected_row, row_count: int) -> (pressed_row: int) {
	stream_id := state.model.selected_stream
	stream    := model_get_stream(&state.model, stream_id)
	project_group, has_project := studio_find_tab(&state.dock, "project")
	needs_stream := kit.Menu_Item_Flags{} if stream != nil else {.Disabled}
	items := [?]kit.Menu_Item {
		{id = u32(Stream_Action.Turn_On_Off), label = "Enabled", flags = needs_stream | ({.Checked} if stream != nil && stream.enabled else {})},
		{},
		{id = u32(Stream_Action.Copy_Name), label = "Copy name", icon = .Copy, flags = needs_stream},
		{id = u32(Stream_Action.Show_In_Project), label = "Show in the project tree", icon = .Hierarchy, flags = needs_stream if has_project else {.Disabled}},
		{id = u32(Stream_Action.Find), label = "Find", icon = .Search, shortcut = "Ctrl+F"},
		{},
		{id = u32(Stream_Action.Delete), label = "Delete stream", icon = .Trash, flags = needs_stream | {.Danger}},
	}

	picked: u32
	table := &state.streams_table
	picked, pressed_row = kit.list_menu(k, table.body_id, table.active_row_h_lp, selected_row, row_count, items[:])
	switch Stream_Action(picked) {
	case .None:
	case .Turn_On_Off:
		edited := stream^
		edited.enabled = !edited.enabled
		cmd_push(&state.cmds, Cmd_Update_Stream{id = stream_id, before = stream^, after = edited})
	case .Copy_Name:
		_ = ui.clipboard_set(k.ui, base.text_buf_str(&stream.name))
	case .Show_In_Project:
		if kit.dock_add_tab(&state.dock, &state.dock.active_tree, project_group, "project") do studio_show_in_tree(state)
	case .Find:
		kit.search_open(&state.streams_search)
	case .Delete:
		state.picked_action = .Delete_Stream
	}
	return pressed_row
}

// Opens the folder of the selected stream and scrolls to it.
@(private = "file")
studio_show_in_tree :: proc(state: ^App_State) {
	stream := model_get_stream(&state.model, state.model.selected_stream)
	if stream == nil do return
	state.tree_expanded[0]                      = true
	state.tree_expanded[1 + int(stream.shaper)] = true
	state.tree_search     = {}
	state.tree_dirty      = true
	state.tree_scrolls_to = true
}

// The group that has the view as a tab. Behind a maximized group it counts as not there.
@(private = "file", require_results)
studio_find_tab :: proc(dock: ^kit.Dock_State, view_id: string) -> (group_idx: i32, ok: bool) {
	view_idx, found := kit.dock_find_view_index(dock, view_id)
	if !found do return kit.DOCK_NODE_NIL, false
	tree := &dock.active_tree
	for &node, node_idx in tree.nodes {
		if node.kind != .Group || (tree.maximized_group != kit.DOCK_NODE_NIL && tree.maximized_group != i32(node_idx)) do continue
		if slice.contains(node.tabs[:node.tab_count], view_idx) do return i32(node_idx), true
	}
	return kit.DOCK_NODE_NIL, false
}

studio_draw_editor_status :: proc(k: kit.Kit, editor: ^kit.Code_Editor_State) {
	style := ui.Box_Style{border_color = k.theme.hair, borders_px = {1, 0, 0, 0}}
	if kit.row(
		k,
		{
			id = "ed_status",
			width = ui.size_grow(),
			height = ui.size_lp(24),
			pad_lp = {12, 0},
			gap_lp = 16,
			cross_align = .Center,
			style = style,
		},
	) {
		caret_line := base.text_buffer_line_from_byte(&editor.buf, editor.cursor_byte)
		line_start, _ := base.text_buffer_line_range(&editor.buf, caret_line)
		text_lp := k.theme.text_lp[.Caption]
		kit.mono_f(k, "Line %d, Column %d", caret_line + 1, editor.cursor_byte - line_start + 1, size_lp = text_lp)
		kit.spacer(k)
		kit.mono_f(k, "%d lines", base.text_buffer_line_count(&editor.buf), size_lp = text_lp)
	}
}

// The struct is the panel: a new option needs a field, not a new widget.
studio_draw_dock_settings :: proc(
	user_data: rawptr,
	k: kit.Kit,
	view_id: string,
	group_idx: i32,
) -> (handled: bool, changed: bool) {
	state := cast(^App_State)user_data
	switch view_id {
	case "script":
		return true, kit.inspect_struct(k, &state.script_editor.options, "script_opt", layout = .Rows)
	case "log":
		return true, kit.inspect_struct(k, &state.notes_editor.options, "notes_opt", layout = .Rows)
	}
	return false, false
}

studio_dock_init :: proc(dock: ^kit.Dock_State) {
	kit.dock_init(dock, STUDIO_VIEWS_JSON, STUDIO_WORKSPACES_JSON, STUDIO_WORKSPACE_ORDER[:])
	for view_id in STUDIO_EDITOR_VIEWS {
		view := kit.dock_find_view(dock, view_id)
		assert(view != nil, "an editor view is missing from views.json")
		view.has_settings = true
		view.edge_to_edge = true
	}
}

studio_build_scene :: proc(state: ^App_State) {
	studio_sync_theme(state)

	k := app.make_kit(&state.host)
	ctx := k.ui
	t := k.theme
	scale := ctx.dpi_scale

	TOPBAR_H_LP :: f32(36)
	STATUSBAR_H_LP :: f32(24)

	// 1. Title bar with the workspaces
	if app.title_bar(&state.host, TOPBAR_H_LP) {
		kit.mono(k, "haze", .Accent, 13.0)
		studio_menu_bar(state, k)

		ws_well_style := kit.style_well(t)
		ws_well_style.radii_lp = base.radii_all(t.radius_popup_lp)
		if kit.row(
			k,
			{
				id = "ws_well",
				pad_lp = {2, 2},
				gap_lp = 2,
				cross_align = .Center,
				style = ws_well_style,
			},
		) {
			for wi in 0 ..< state.dock.template_count {
				ws := &state.dock.templates[wi]
				if kit.workspace_tab(k, ws.name, wi == state.dock.active_workspace).clicked {
					kit.dock_select_workspace(&state.dock, wi)
				}
			}
		}

		kit.spacer(k)
		if kit.icon_button(k, "ws_reset", .Reset, {variant = .Ghost, size = .Sm, tooltip = studio_action_tooltip(state, .Reset_Workspace)}, 14.0).clicked {
			state.picked_action = .Reset_Workspace
		}
		if kit.icon_button(k, "hud_btn", .Gauge, {variant = .Ghost, size = .Sm, selected = state.host.debug_hud.open, tooltip = studio_action_tooltip(state, .Devtools)}, 14.0).clicked {
			state.host.debug_hud.open = !state.host.debug_hud.open
		}
		theme_icon: font.Icon = .Sun if state.theme_kind == .Dark else .Moon
		if kit.icon_button(k, "theme_btn", theme_icon, {variant = .Ghost, size = .Sm, tooltip = "Light theme" if state.theme_kind == .Dark else "Dark theme"}, 14.0).clicked {
			state.picked_action = .Dark_Theme
		}
		app.title_bar_window_controls(&state.host)
	}

	// 2. Dock
	gap_phys_px := t.gap_lp * scale
	dock_top_px := TOPBAR_H_LP * scale
	dock_bot_px := STATUSBAR_H_LP * scale
	dock_bounds := base.Rect {
		x_px      = gap_phys_px,
		y_px      = dock_top_px,
		width_px  = max(ctx.viewport_size_px.x - gap_phys_px * 2, 0),
		height_px = max(ctx.viewport_size_px.y - dock_top_px - dock_bot_px - gap_phys_px, 0),
	}
	kit.spacer(k)

	if checks := kit.dock_find_view(&state.dock, "checks"); checks != nil {
		checks.badge_count = int(state.worker.latest_report.fail_count)
	}
	kit.dock_workspace(k, &state.dock, dock_bounds, gap_phys_px, studio_draw_dock_view, state, state.dock_desc, studio_draw_dock_settings)

	// 3. Status bar
	if kit.row(
		k,
		{
			id = "status",
			width = ui.size_grow(),
			height = ui.size_lp(STATUSBAR_H_LP),
			pad_lp = {12, 0},
			gap_lp = 16,
			cross_align = .Center,
		},
	) {
		ws_name := state.dock.templates[state.dock.active_workspace].name
		is_changed := project_revisions(state) != state.project.saved_revisions
		kit.label_f(k, "%s%s", project_name(state), " (not saved)" if is_changed else "", tone = .Primary)
		kit.label_f(k, "Workspace: %s", ws_name, tone = .Secondary)
		kit.mono_f(k, "Splitters: %d", state.dock.active_tree.splitter_count)
		kit.spacer(k)
		kit.mono_f(k, "Boxes: %d", ctx.box_count)
	}

	studio_keys_panel(state, k)
	studio_question_panel(state, k)
}

TREE_ID_ROOT :: u64(1)
TREE_ID_SHAPER_BASE :: u64(10)
TREE_ID_STREAM_BIT :: u64(1) << 63

@(rodata)
STUDIO_SHAPER_NAMES := [TSN_Shaper_Kind]string {
	.Strict_Priority = "Strict Priority",
	.TAS_802_1Qbv    = "TAS 802.1Qbv",
	.CBS_802_1Qav    = "CBS 802.1Qav",
	.ATS_802_1Qcr    = "ATS 802.1Qcr",
}

studio_tree_id_from_stream :: proc(stream_id: Stream_Id) -> u64 {
	if stream_id.gen == 0 do return 0
	return TREE_ID_STREAM_BIT | (u64(stream_id.gen & 0x7FFF_FFFF) << 32) | u64(stream_id.index)
}

studio_stream_from_tree_id :: proc(node_id: u64) -> (stream_id: Stream_Id, is_stream: bool) {
	if (node_id & TREE_ID_STREAM_BIT) == 0 do return {}, false
	return Stream_Id{index = u32(node_id & 0xFFFF_FFFF), gen = u32((node_id >> 32) & 0x7FFF_FFFF)},
		true
}

studio_views_init :: proc(state: ^App_State) {
	columns := [?]kit.Table_Column {
		{
			title = "Stream Name",
			width_lp = 190,
			min_width_lp = 90,
			sortable = true,
			resizable = true,
		},
		{
			title = "Period (us)",
			width_lp = 95,
			min_width_lp = 60,
			align = .Right,
			sortable = true,
			resizable = true,
		},
		{title = "Frame (B)", width_lp = 85, min_width_lp = 55, align = .Right, sortable = true, resizable = true},
		{
			title = "PCP",
			width_lp = 52,
			min_width_lp = 42,
			align = .Center,
			sortable = true,
			resizable = true,
		},
		{
			title = "Jitter (ms)",
			width_lp = 95,
			min_width_lp = 60,
			align = .Right,
			sortable = true,
			resizable = true,
		},
		{title = "Shaper", width_lp = 125, min_width_lp = 70, sortable = true, resizable = true},
		{
			title = "State",
			width_lp = 72,
			min_width_lp = 52,
			align = .Center,
			sortable = true,
			resizable = true,
		},
	}
	kit.table_init(&state.streams_table, columns[:], row_height_lp = 24.0)
	studio_ua_init(&state.ua)

	capacity := len(state.model.streams)
	state.sorted_ids = make([]Stream_Id, capacity)
	state.tree_rows = make([]kit.Tree_Row, capacity + 16)
	state.tree_expanded[0] = true // Project root
	state.tree_expanded[2] = true // TAS_802_1Qbv
	state.tree_dirty = true

	kit.code_editor_init(&state.script_editor, STUDIO_SAMPLE_SCRIPT)
	state.script_editor.options.line_numbers = true
	kit.code_editor_init(&state.notes_editor, STUDIO_SAMPLE_NOTES)
}

studio_views_shutdown :: proc(state: ^App_State) {
	kit.code_editor_shutdown(&state.script_editor)
	kit.code_editor_shutdown(&state.notes_editor)
	delete(state.sorted_ids)
	delete(state.tree_rows)
	state.sorted_ids = nil
	state.tree_rows = nil
}

STUDIO_SAMPLE_SCRIPT :: `-- pilot.lua — IEEE 802.1Qbv TSN Gate Schedule Script
-- Ctrl+Wheel: zoom independently | Tab/Shift+Tab: indent | Ctrl+Z/Y: branching undo/redo

local CYCLE_TIME_US = 1000
local GUARD_BAND_US = 12.5

function synthesize_schedule(streams, link_gbps)
    local total_util = 0.0
    for idx, stream in ipairs(streams) do
        if stream.enabled and stream.shaper == "TAS_802_1Qbv" then
            local tx_us = (stream.max_frame_bytes * 8.0) / (link_gbps * 1000.0)
            total_util = total_util + (tx_us / stream.period_us)
        end
    end
    return total_util <= 0.85
end

-- Gate control list entry helper
local function make_gate(mask, duration_us)
    return {
        open_queues = mask,
        duration_us = duration_us,
        guard_band  = GUARD_BAND_US,
    }
end
`

STUDIO_SAMPLE_NOTES :: `Engineering Notes (Plain Multi-Line Text Area — tokenize_line = nil)
- Uses the exact same kit.code_editor widget without line numbers or syntax spans.
- Supports UTF-8 word navigation (Ctrl+Left/Right), double/triple click, Shift select,
  clipboard Copy/Cut/Paste, and branching Undo/Redo (Ctrl+Z / Ctrl+Y).
`

@(private = "file")
studio_is_ident_char :: proc(byte_val: u8) -> bool {
	return (byte_val >= 'a' && byte_val <= 'z') ||
		(byte_val >= 'A' && byte_val <= 'Z') ||
		(byte_val >= '0' && byte_val <= '9') ||
		byte_val == '_'
}

@(private = "file")
studio_tokenize_lua_line :: proc(
	_:         rawptr,
	_:         int,
	line_text: string,
	out_spans: []kit.Code_Span,
) -> (span_count: int) {
	line_len := len(line_text)
	byte_idx := 0
	for byte_idx < line_len && span_count < len(out_spans) {
		ch := line_text[byte_idx]

		// `-- ...`
		if ch == '-' && byte_idx + 1 < line_len && line_text[byte_idx + 1] == '-' {
			out_spans[span_count] = {u32(byte_idx), u32(line_len), .Comment}
			span_count += 1
			break
		}

		// `"..."` or `'...'`
		if ch == '"' || ch == '\'' {
			quote     := ch
			str_start := byte_idx
			byte_idx  += 1
			for byte_idx < line_len {
				if line_text[byte_idx] == '\\' && byte_idx + 1 < line_len {
					byte_idx += 2
					continue
				}
				if line_text[byte_idx] == quote {
					byte_idx += 1
					break
				}
				byte_idx += 1
			}
			out_spans[span_count] = {u32(str_start), u32(byte_idx), .String}
			span_count += 1
			continue
		}

		if ch >= '0' && ch <= '9' {
			num_start := byte_idx
			for byte_idx < line_len &&
			    ((line_text[byte_idx] >= '0' && line_text[byte_idx] <= '9') ||
			        line_text[byte_idx] == '.' ||
			        line_text[byte_idx] == 'x') {
				byte_idx += 1
			}
			out_spans[span_count] = {u32(num_start), u32(byte_idx), .Number}
			span_count += 1
			continue
		}

		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_' {
			ident_start := byte_idx
			for byte_idx < line_len && studio_is_ident_char(line_text[byte_idx]) {
				byte_idx += 1
			}
			word := line_text[ident_start:byte_idx]
			kind := kit.Code_Token_Kind.Default
			switch word {
			case "local", "function", "end", "if", "then", "else", "elseif", "for", "in", "do", "return", "and", "or", "not", "true", "false", "nil":
				kind = .Keyword
			case "ipairs", "pairs", "CYCLE_TIME_US", "GUARD_BAND_US":
				kind = .Type
			}
			if kind != .Default {
				out_spans[span_count] = {u32(ident_start), u32(byte_idx), kind}
				span_count += 1
			}
			continue
		}

		byte_idx += 1
	}
	return span_count
}

@(private = "file")
Studio_Sort_Context :: struct {
	model:     ^Project_Model,
	column:    int,
	ascending: bool,
}

// Only when the data or the sort order changed.
@(private = "file")
studio_sync_sorted_streams :: proc(state: ^App_State, force_resort: bool) {
	if !force_resort && state.sorted_rev == state.model.revision do return

	query := base.text_buf_str(&state.streams_search.text)
	state.sorted_count = 0
	for stream_id in state.model.active_ids[:state.model.active_count] {
		stream := &state.model.streams[stream_id.index].data
		if !base.text_has_words(base.text_buf_str(&stream.name), query) do continue
		state.sorted_ids[state.sorted_count] = stream_id
		state.sorted_count += 1
	}

	if state.streams_table.sort_column >= 0 && state.streams_table.sort_direction != .None {
		sort_ctx := Studio_Sort_Context {
			model     = &state.model,
			column    = state.streams_table.sort_column,
			ascending = state.streams_table.sort_direction == .Asc,
		}
		slice.sort_by_with_data(
			state.sorted_ids[:state.sorted_count],
			proc(left_id, right_id: Stream_Id, user_data: rawptr) -> bool {
				ctx := cast(^Studio_Sort_Context)user_data
				left := &ctx.model.streams[left_id.index].data
				right := &ctx.model.streams[right_id.index].data

				cmp: int
				switch ctx.column {
				case 0:
					cmp = strings.compare(
						base.text_buf_str(&left.name),
						base.text_buf_str(&right.name),
					)
				case 1:
					cmp = int(left.period_us) - int(right.period_us)
				case 2:
					cmp = int(left.max_frame_bytes) - int(right.max_frame_bytes)
				case 3:
					cmp = int(left.pcp) - int(right.pcp)
				case 4:
					cmp =
						-1 if left.jitter_ms < right.jitter_ms else (1 if left.jitter_ms > right.jitter_ms else 0)
				case 5:
					cmp = int(left.shaper) - int(right.shaper)
				case 6:
					cmp = int(left.enabled) - int(right.enabled)
				}
				if cmp == 0 {
					cmp = int(left_id.index) - int(right_id.index)
				}
				return cmp < 0 if ctx.ascending else cmp > 0
			},
			&sort_ctx,
		)
	}
	state.sorted_rev = state.model.revision
}

// Only when the data or a folder changed.
@(private = "file")
studio_sync_project_tree :: proc(state: ^App_State) {
	if !state.tree_dirty && state.tree_rev == state.model.revision do return

	shaper_counts: [TSN_Shaper_Kind]u32
	for active_idx in u32(0) ..< state.model.active_count {
		stream_id := state.model.active_ids[active_idx]
		shaper := state.model.streams[stream_id.index].data.shaper
		shaper_counts[shaper] += 1
	}

	is_searching := state.tree_search.text.len > 0 // Then all folders count as open
	has_shapers  := state.tree_expanded[0] || is_searching
	row_count    := 0
	state.tree_root_badge = base.text_buf_make(16, fmt.tprintf("%d", state.model.active_count))
	state.tree_rows[row_count] = kit.Tree_Row {
		id    = TREE_ID_ROOT,
		label = "TSN Project",
		badge = base.text_buf_str(&state.tree_root_badge),
		depth = 0,
		flags = {.HasChildren},
		icon  = .Hierarchy,
	}
	if has_shapers do state.tree_rows[row_count].flags += {.Expanded}
	row_count += 1

	if has_shapers {
		for shaper_kind in TSN_Shaper_Kind {
			expand_slot := 1 + int(shaper_kind)
			is_expanded := state.tree_expanded[expand_slot] || is_searching
			state.tree_shaper_badges[shaper_kind] = base.text_buf_make(16, fmt.tprintf("%d", shaper_counts[shaper_kind]))
			state.tree_rows[row_count] = kit.Tree_Row {
				id    = TREE_ID_SHAPER_BASE + u64(shaper_kind),
				label = STUDIO_SHAPER_NAMES[shaper_kind],
				badge = base.text_buf_str(&state.tree_shaper_badges[shaper_kind]),
				depth = 1,
				icon  = .Folder_Open if is_expanded else .Folder,
			}
			if shaper_counts[shaper_kind] > 0 do state.tree_rows[row_count].flags += {.HasChildren}
			if is_expanded do state.tree_rows[row_count].flags += {.Expanded}
			row_count += 1

			if is_expanded {
				for active_idx in u32(0) ..< state.model.active_count {
					if row_count >= len(state.tree_rows) do break
					stream_id := state.model.active_ids[active_idx]
					stream := &state.model.streams[stream_id.index].data
					if stream.shaper != shaper_kind do continue
					state.tree_rows[row_count] = kit.Tree_Row {
						id    = studio_tree_id_from_stream(stream_id),
						label = base.text_buf_str(&stream.name),
						depth = 2,
						icon  = .Timeline,
					}
					row_count += 1
				}
			}
		}
	}

	state.tree_shown = state.tree_rows[:row_count]
	if is_searching {
		state.tree_shown, state.tree_match_count = kit.tree_filter(state.tree_shown, base.text_buf_str(&state.tree_search.text))
	}
	state.tree_rev = state.model.revision
	state.tree_dirty = false
}
