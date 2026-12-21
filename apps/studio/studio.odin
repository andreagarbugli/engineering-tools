package main

import "core:fmt"
import "core:strings"
import "core:time"
import "core:slice"

import fw "../../framework"

// =================================================================================================
// Engineering Studio Scene (Workspace Assets, Domain Demo Structs, View Dispatch, & Perf HUD)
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

studio_sync_theme :: proc(app: ^App_State) {
	t := fw.theme_make_dark() if app.theme_kind == .Dark else fw.theme_make_light()
	if app.flat_style {
		fw.theme_apply_flat(&t)
	}
	app.host.theme = t
}

studio_apply_commands :: proc(app: ^App_State) {
	if app.cmds.count == 0 do return
	now_ms := model_now_ms(&app.model)
	for i in u32(0) ..< app.cmds.count {
		_ = model_apply_command(&app.model, app.cmds.items[i], now_ms)
	}
	app.cmds.count = 0
	fw.app_request_redraw(&app.host)
}

// Dynamic field rule callback for the Inspector view (hybrid reflection + live constraints).
@(private = "file")
studio_stream_field_rule :: proc(user_data: rawptr, field_name: string) -> fw.Kit_Field_Rule {
	stream := cast(^TSN_Stream)user_data
	rule: fw.Kit_Field_Rule

	// Live dynamic constraint: max jitter cannot exceed half the current cycle period.
	if field_name == "jitter_ms" {
		rule.min_f64 = 0.001
		rule.max_f64 = max(f64(stream.period_us) * 0.0005, 0.001)
		rule.has_range = true
	}

	// Dynamic read-only state: disabling schedule locks all timing parameters except name & enabled.
	if !stream.enabled && field_name != "name" && field_name != "enabled" {
		rule.read_only = true
	}

	return rule
}

@(private = "file")
studio_draw_dock_view :: proc(
	user_data: rawptr,
	k: fw.UI_Kit,
	view_id: string,
	group_idx: i32,
) -> (
	handled: bool,
	changed: bool,
) {
	_ = group_idx
	app := cast(^App_State)user_data

	switch view_id {
	case "props":
		fw.kit_heading(k, "Stream Properties", 13.0)
		if fw.kit_row(
			k,
			{id = "props_bar", width = fw.size_grow(), gap_px = 4, cross_align = .Center},
		) {
			if fw.kit_button(k, "Undo###cmd_undo", {size = .Sm, disabled = !fw.undo_tree_can_undo(&app.model.history)}).clicked {
				cmd_push(&app.cmds, Cmd_Undo{})
			}
			if fw.kit_button(k, "Redo###cmd_redo", {size = .Sm, disabled = !fw.undo_tree_can_redo(&app.model.history)}).clicked {
				cmd_push(&app.cmds, Cmd_Redo{})
			}
			fw.kit_spacer(k)
			if fw.kit_button(k, "+ Add###cmd_add", {size = .Sm}).clicked {
				new_stream := TSN_Stream {
					name            = fw.text_buf_make(64, "New_Cyclic_Stream"),
					period_us       = 1000,
					max_frame_bytes = 256,
					pcp             = 6,
					jitter_ms       = 0.025,
					shaper          = .TAS_802_1Qbv,
					enabled         = true,
				}
				cmd_push(&app.cmds, Cmd_Add_Stream{initial = new_stream})
			}
			if fw.kit_button(k, "Del###cmd_del", {variant = .Danger, size = .Sm, disabled = app.model.active_count == 0}).clicked {
				cmd_push(&app.cmds, Cmd_Delete_Stream{id = app.model.selected_stream})
			}
		}

		if cur := model_get_stream(&app.model, app.model.selected_stream); cur != nil {
			sub := k
			sub.font = .Mono_400
			sub.font_size_px = 11.0
			fw.kit_paragraph_f(
				sub,
				"Stream #%d (gen %d)  ·  rev %d  ·  commits %d",
				app.model.selected_stream.index,
				app.model.selected_stream.gen,
				app.model.revision,
				app.model.history.count - 1,
				tone = .Dim,
			)

			// Copy to local stack struct -> zero-refactor pure command funnel!
			edited := cur^
			if fw.kit_inspect_struct(k, &edited, "stream", studio_stream_field_rule, &edited) {
				cmd_push(
					&app.cmds,
					Cmd_Update_Stream {
						id = app.model.selected_stream,
						before = cur^,
						after = edited,
					},
				)
				changed = true
			}
		} else {
			fw.kit_label(k, "No stream selected.", .Dim)
		}
		return true, changed

	case "checks":
		fw.kit_heading(k, "Live TSN Validation", 13.0)
		if !app.worker.has_report {
			fw.kit_mono(k, "Running background checks...", .Dim, 11.5)
			return true, false
		}

		rep := &app.worker.latest_report
		sub := k
		sub.font = .Mono_400
		sub.font_size_px = 11.0
		fw.kit_paragraph_f(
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
			fw.kit_label(k, "All enabled streams pass timing checks.", .Secondary)
		} else {
			for i in u32(0) ..< rep.diag_count {
				d := &rep.diags[i]
				prefix := "[ERR] " if d.severity == .Error else "[WRN] "
				variant: fw.Kit_Button_Variant = .Danger if d.severity == .Error else .Ghost
				if fw.kit_button_f(k, "%s%s###diag_%d", prefix, fw.text_buf_str(&d.message), i, desc = {variant = variant, size = .Sm, width = fw.size_grow(), align_left = true}).clicked {
					cmd_push(&app.cmds, Cmd_Select_Stream{id = d.stream})
					changed = true
				}
			}
		}
		return true, changed

	case "streams":
		studio_sync_sorted_streams(app, force_resort = false)
		active_count := int(app.model.active_count)

		if fw.kit_table(k, "streams_tbl", &app.streams_table, active_count) {
			visible_range := app.streams_table.range
			for row_idx in visible_range.first_row ..< visible_range.last_row {
				stream_id := app.sorted_ids[row_idx]
				stream := &app.model.streams[stream_id.index].data
				is_selected := stream_id == app.model.selected_stream

				if fw.kit_table_row(k, &app.streams_table, row_idx, is_selected) {
					fw.kit_table_cell(k, &app.streams_table, 0, fw.text_buf_str(&stream.name))
					fw.kit_table_cell_f(
						k,
						&app.streams_table,
						1,
						"%d",
						stream.period_us,
						tone = .Secondary,
						mono = true,
					)
					fw.kit_table_cell_f(
						k,
						&app.streams_table,
						2,
						"%d",
						stream.max_frame_bytes,
						tone = .Secondary,
						mono = true,
					)
					fw.kit_table_cell_f(
						k,
						&app.streams_table,
						3,
						"%d",
						stream.pcp,
						tone = .Secondary,
						mono = true,
					)
					fw.kit_table_cell_f(
						k,
						&app.streams_table,
						4,
						"%.3f",
						stream.jitter_ms,
						tone = .Secondary,
						mono = true,
					)
					fw.kit_table_cell(
						k,
						&app.streams_table,
						5,
						STUDIO_SHAPER_NAMES[stream.shaper],
						tone = .Dim,
					)
					fw.kit_table_cell(
						k,
						&app.streams_table,
						6,
						"ON" if stream.enabled else "OFF",
						tone = .Accent if stream.enabled else .Dim,
						mono = true,
					)
				}
			}
		}
		if app.streams_table.sort_changed {
			studio_sync_sorted_streams(app, force_resort = true)
			changed = true
		}
		if app.streams_table.clicked_row >= 0 && app.streams_table.clicked_row < active_count {
			cmd_push(
				&app.cmds,
				Cmd_Select_Stream{id = app.sorted_ids[app.streams_table.clicked_row]},
			)
			changed = true
		}
		// Keyboard navigation (Up/Down/PageUp/PageDown/Home/End + auto-scroll)
		selected_row := -1
		for scan_idx in 0 ..< active_count {
			if app.sorted_ids[scan_idx] == app.model.selected_stream {
				selected_row = scan_idx
				break
			}
		}
		if next_row, nav_changed := fw.kit_table_navigate(k, &app.streams_table, selected_row, active_count); nav_changed {
			cmd_push(&app.cmds, Cmd_Select_Stream{id = app.sorted_ids[next_row]})
			changed = true
		}
		return true, changed

	case "project":
		studio_sync_project_tree(app)
		selected_tree_id := studio_tree_id_from_stream(app.model.selected_stream)
		tree_result := fw.kit_tree(
			k,
			"project_tree",
			app.tree_rows[:app.tree_row_count],
			selected_tree_id,
		)

		toggle_id := tree_result.toggled_id
		if toggle_id == 0 && tree_result.clicked_id != 0 {
			if stream_id, is_stream := studio_stream_from_tree_id(tree_result.clicked_id);
			   is_stream {
				cmd_push(&app.cmds, Cmd_Select_Stream{id = stream_id})
				changed = true
			} else {
				// Clicking a folder label toggles it too for quick navigation.
				toggle_id = tree_result.clicked_id
			}
		}
		if toggle_id == TREE_ID_ROOT {
			app.tree_expanded[0] = !app.tree_expanded[0]
			app.tree_dirty = true
			changed = true
		} else if toggle_id >= TREE_ID_SHAPER_BASE &&
		   toggle_id < TREE_ID_SHAPER_BASE + u64(len(TSN_Shaper_Kind)) {
			slot := 1 + int(toggle_id - TREE_ID_SHAPER_BASE)
			app.tree_expanded[slot] = !app.tree_expanded[slot]
			app.tree_dirty = true
			changed = true
		}
		return true, changed

	case "script":
		if fw.kit_row(k, {id = "script_bar", width = fw.size_grow(), gap_px = 8, cross_align = .Center}) {
			caret_line := fw.text_buffer_line_from_byte(&app.script_editor.buf, app.script_editor.cursor_byte)
			line_start, _ := fw.text_buffer_line_range(&app.script_editor.buf, caret_line)
			fw.kit_mono_f(
				k,
				"Ln %d, Col %d  ·  %d lines  ·  %.1fpx  ·  undo %d",
				caret_line + 1,
				app.script_editor.cursor_byte - line_start + 1,
				fw.text_buffer_line_count(&app.script_editor.buf),
				app.script_editor.font_size_px,
				app.script_editor.undo.count - 1,
				tone = .Dim,
			)
		}
		if fw.kit_code_editor(
			k,
			"studio_script_ed",
			&app.script_editor,
			{
				flags         = {.Show_Line_Numbers, .Highlight_Current_Line},
				font_id       = .Mono_400,
				tokenize_line = studio_tokenize_lua_line,
			},
		) {
			changed = true
		}
		return true, changed

	case "log":
		if fw.kit_code_editor(
			k,
			"studio_notes_ed",
			&app.notes_editor,
			{
				flags   = {.Highlight_Current_Line},
				font_id = .Sans_400,
			},
		) {
			changed = true
		}
		return true, changed

	}

	return false, false
}

studio_build_scene :: proc(app: ^App_State) {
	studio_sync_theme(app)

	k := fw.app_kit(&app.host)
	ui := k.ui
	t := k.theme
	scale := ui.dpi_scale

	TOPBAR_H_PX :: f32(36)
	STATUSBAR_H_PX :: f32(24)

	// 1. Integrated frameless title / workspace bar (native drag, Aero Snap, Win11 HTMAXBUTTON!)
	if fw.kit_title_bar(&app.host, TOPBAR_H_PX) {
		fw.kit_mono(k, "haze", .Accent, 13.0)

		ws_well_style := fw.style_well(t)
		ws_well_style.radii_px = fw.radii_all(7)
		if fw.kit_row(
			k,
			{
				id = "ws_well",
				pad_px = {2, 2},
				gap_px = 2,
				cross_align = .Center,
				style = ws_well_style,
			},
		) {
			for wi in 0 ..< app.dock.template_count {
				ws := &app.dock.templates[wi]
				if fw.kit_workspace_tab(k, ws.name, wi == app.dock.active_workspace).clicked {
					fw.dock_select_workspace(&app.dock, wi)
				}
			}
		}

		fw.kit_spacer(k)
		if fw.kit_icon_button(k, "ws_reset", .Refresh, {variant = .Ghost, size = .Sm}, 14.0).clicked {
			fw.dock_select_workspace(&app.dock, app.dock.active_workspace)
		}
		if fw.kit_icon_button(k, "hud_btn", .Gauge, {variant = .Primary if app.host.debug_hud.open else .Ghost, size = .Sm}, 14.0).clicked {
			app.host.debug_hud.open = !app.host.debug_hud.open
		}
		fw.kit_switch(k, "Flat###flat_sw", &app.flat_style)
		theme_icon: fw.UI_Icon = .Sun if app.theme_kind == .Dark else .Moon
		if fw.kit_icon_button(k, "theme_btn", theme_icon, {variant = .Ghost, size = .Sm}, 14.0).clicked {
			app.theme_kind = .Light if app.theme_kind == .Dark else .Dark
		}
		fw.kit_title_bar_window_controls(&app.host)
	}

	// 2. Solve headless Dock_Tree into exact viewport bounds and render every docked group
	gap_phys_px := t.gap_px * scale
	dock_top_px := TOPBAR_H_PX * scale
	dock_bot_px := STATUSBAR_H_PX * scale
	dock_bounds := fw.UI_Rect {
		x_px      = gap_phys_px,
		y_px      = dock_top_px,
		width_px  = max(ui.viewport_size_px.x - gap_phys_px * 2, 0),
		height_px = max(ui.viewport_size_px.y - dock_top_px - dock_bot_px - gap_phys_px, 0),
	}
	fw.kit_spacer(k)

	fw.kit_dock_workspace(k, &app.dock, dock_bounds, gap_phys_px, studio_draw_dock_view, app)

	// 3. Bottom status bar
	if fw.kit_row(
		k,
		{
			id = "status",
			width = fw.size_grow(),
			height = fw.size_px(STATUSBAR_H_PX),
			pad_px = {12, 0},
			gap_px = 16,
			cross_align = .Center,
		},
	) {
		ws_name := app.dock.templates[app.dock.active_workspace].name
		fw.kit_label_f(k, "Workspace: %s", ws_name, tone = .Secondary)
		fw.kit_mono_f(k, "Splitters: %d", app.dock.active_tree.splitter_count)
		fw.kit_spacer(k)
		fw.kit_mono_f(k, "Boxes: %d", ui.box_count)
	}

	// 4. Optional floating performance HUD (toggled with F3)
	if app.show_hud {
		draws, instances := fw.rhi_frame_stats(&app.host.rhi)
		gpu_ms := fw.rhi_gpu_last_ms(&app.host.rhi)
		hud_w := 410.0 * scale
		hud_h := 28.0 * scale
		hud_rect := fw.UI_Rect {
			x_px      = ui.viewport_size_px.x - hud_w - 12.0 * scale,
			y_px      = ui.viewport_size_px.y - STATUSBAR_H_PX * scale - hud_h - 8.0 * scale,
			width_px  = hud_w,
			height_px = hud_h,
		}
		hud_style := fw.UI_Box_Style {
			fill_color       = t.menu,
			border_color     = t.menu_edge,
			borders_px       = fw.borders_all(1),
			radii_px         = fw.radii_all(6),
			shadow_color     = t.pop_shadow,
			shadow_offset_px = {0, 6},
			shadow_blur_px   = 16,
		}
		if fw.ui_overlay(
			ui,
			{id = "perf_hud", floating_rect = hud_rect, pad_px = {10, 6}, style = hud_style},
		) {
			fw.kit_mono_f(
				k,
				"cpu %.2fms · gpu %.2fms · draws %d · inst %d · zoom %.0f%% · allocs %d",
				time.duration_milliseconds(app.host.cpu_last_duration),
				gpu_ms,
				draws,
				instances,
				app.host.ui_zoom * 100.0,
				alloc_counter.alloc_frame_count,
				tone = .Primary,
				size_px = 11.0,
			)
		}
	}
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

studio_views_init :: proc(app: ^App_State) {
	columns := [?]fw.Kit_Table_Column {
		{
			title = "Stream Name",
			width_px = 190,
			min_width_px = 90,
			sortable = true,
			resizable = true,
		},
		{
			title = "Period (us)",
			width_px = 95,
			min_width_px = 60,
			sortable = true,
			resizable = true,
		},
		{title = "Frame (B)", width_px = 85, min_width_px = 55, sortable = true, resizable = true},
		{
			title = "PCP",
			width_px = 52,
			min_width_px = 42,
			align = .Center,
			sortable = true,
			resizable = true,
		},
		{
			title = "Jitter (ms)",
			width_px = 95,
			min_width_px = 60,
			sortable = true,
			resizable = true,
		},
		{title = "Shaper", width_px = 125, min_width_px = 70, sortable = true, resizable = true},
		{
			title = "State",
			width_px = 72,
			min_width_px = 52,
			align = .Center,
			sortable = true,
			resizable = true,
		},
	}
	fw.kit_table_init(&app.streams_table, columns[:], row_height_px = 24.0)

	capacity := len(app.model.streams)
	app.sorted_ids = make([]Stream_Id, capacity)
	app.tree_rows = make([]fw.Kit_Tree_Row, capacity + 16)
	app.tree_expanded[0] = true // Expand Project root by default
	app.tree_expanded[2] = true // Expand TAS_802_1Qbv by default so you see streams immediately
	app.tree_dirty = true

	fw.kit_code_editor_init(&app.script_editor, STUDIO_SAMPLE_SCRIPT)
	fw.kit_code_editor_init(&app.notes_editor, STUDIO_SAMPLE_NOTES)
}

studio_views_shutdown :: proc(app: ^App_State) {
	fw.kit_code_editor_shutdown(&app.script_editor)
	fw.kit_code_editor_shutdown(&app.notes_editor)
	delete(app.sorted_ids)
	delete(app.tree_rows)
	app.sorted_ids = nil
	app.tree_rows = nil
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
- Uses the exact same kit_code_editor widget without line numbers or syntax spans.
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
	out_spans: []fw.Kit_Code_Span,
) -> (span_count: int) {
	line_len := len(line_text)
	byte_idx := 0
	for byte_idx < line_len && span_count < len(out_spans) {
		ch := line_text[byte_idx]

		// Line comment: `-- ...`
		if ch == '-' && byte_idx + 1 < line_len && line_text[byte_idx + 1] == '-' {
			out_spans[span_count] = {u16(byte_idx), u16(line_len), .Comment}
			span_count += 1
			break
		}

		// Quoted string: `"..."` or `'...'`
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
			out_spans[span_count] = {u16(str_start), u16(byte_idx), .String}
			span_count += 1
			continue
		}

		// Number literal
		if ch >= '0' && ch <= '9' {
			num_start := byte_idx
			for byte_idx < line_len &&
			    ((line_text[byte_idx] >= '0' && line_text[byte_idx] <= '9') ||
			        line_text[byte_idx] == '.' ||
			        line_text[byte_idx] == 'x') {
				byte_idx += 1
			}
			out_spans[span_count] = {u16(num_start), u16(byte_idx), .Number}
			span_count += 1
			continue
		}

		// Identifier / keyword
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_' {
			ident_start := byte_idx
			for byte_idx < line_len && studio_is_ident_char(line_text[byte_idx]) {
				byte_idx += 1
			}
			word := line_text[ident_start:byte_idx]
			kind := fw.Kit_Code_Token_Kind.Default
			switch word {
			case "local", "function", "end", "if", "then", "else", "elseif", "for", "in", "do", "return", "and", "or", "not", "true", "false", "nil":
				kind = .Keyword
			case "ipairs", "pairs", "CYCLE_TIME_US", "GUARD_BAND_US":
				kind = .Type
			}
			if kind != .Default {
				out_spans[span_count] = {u16(ident_start), u16(byte_idx), kind}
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

// Re-sorts active Stream_Ids ONLY when model.revision or table sort column/direction changes (0 work on scroll/idle).
@(private = "file")
studio_sync_sorted_streams :: proc(app: ^App_State, force_resort: bool) {
	if !force_resort && app.sorted_rev == app.model.revision do return

	active_count := int(app.model.active_count)
	copy(app.sorted_ids[:active_count], app.model.active_ids[:active_count])

	if app.streams_table.sort_column >= 0 && app.streams_table.sort_direction != .None {
		sort_ctx := Studio_Sort_Context {
			model     = &app.model,
			column    = app.streams_table.sort_column,
			ascending = app.streams_table.sort_direction == .Asc,
		}
		slice.sort_by_with_data(
			app.sorted_ids[:active_count],
			proc(left_id, right_id: Stream_Id, user_data: rawptr) -> bool {
				ctx := cast(^Studio_Sort_Context)user_data
				left := &ctx.model.streams[left_id.index].data
				right := &ctx.model.streams[right_id.index].data

				cmp: int
				switch ctx.column {
				case 0:
					cmp = strings.compare(
						fw.text_buf_str(&left.name),
						fw.text_buf_str(&right.name),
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
	app.sorted_rev = app.model.revision
}

// Rebuilds the flat visible Project tree non-recursively when model.revision or folder expand state changes.
@(private = "file")
studio_sync_project_tree :: proc(app: ^App_State) {
	if !app.tree_dirty && app.tree_rev == app.model.revision do return

	shaper_counts: [TSN_Shaper_Kind]u32
	for active_idx in u32(0) ..< app.model.active_count {
		stream_id := app.model.active_ids[active_idx]
		shaper := app.model.streams[stream_id.index].data.shaper
		shaper_counts[shaper] += 1
	}

	row_count := 0
	app.tree_root_badge = fw.text_buf_make(16, fmt.tprintf("%d", app.model.active_count))
	app.tree_rows[row_count] = fw.Kit_Tree_Row {
		id    = TREE_ID_ROOT,
		label = "TSN Project",
		badge = fw.text_buf_str(&app.tree_root_badge),
		depth = 0,
		flags = {.HasChildren},
	}
	if app.tree_expanded[0] do app.tree_rows[row_count].flags += {.Expanded}
	row_count += 1

	if app.tree_expanded[0] {
		for shaper_kind in TSN_Shaper_Kind {
			expand_slot := 1 + int(shaper_kind)
			is_expanded := app.tree_expanded[expand_slot]
			app.tree_shaper_badges[shaper_kind] = fw.text_buf_make(16, fmt.tprintf("%d", shaper_counts[shaper_kind]))
			app.tree_rows[row_count] = fw.Kit_Tree_Row {
				id    = TREE_ID_SHAPER_BASE + u64(shaper_kind),
				label = STUDIO_SHAPER_NAMES[shaper_kind],
				badge = fw.text_buf_str(&app.tree_shaper_badges[shaper_kind]),
				depth = 1,
			}
			if shaper_counts[shaper_kind] > 0 do app.tree_rows[row_count].flags += {.HasChildren}
			if is_expanded do app.tree_rows[row_count].flags += {.Expanded}
			row_count += 1

			if is_expanded {
				for active_idx in u32(0) ..< app.model.active_count {
					if row_count >= len(app.tree_rows) do break
					stream_id := app.model.active_ids[active_idx]
					stream := &app.model.streams[stream_id.index].data
					if stream.shaper != shaper_kind do continue
					app.tree_rows[row_count] = fw.Kit_Tree_Row {
						id    = studio_tree_id_from_stream(stream_id),
						label = fw.text_buf_str(&stream.name),
						depth = 2,
					}
					row_count += 1
				}
			}
		}
	}

	app.tree_row_count = row_count
	app.tree_rev = app.model.revision
	app.tree_dirty = false
}
