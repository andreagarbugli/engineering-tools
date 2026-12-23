package main

import "core:fmt"
import "core:slice"

import fw "../../framework"
import "../../framework/base"
import "../../framework/platform"
import "../../framework/font"
import "../../framework/ui"

// =================================================================================================
// Actions: what a key, a menu item or a button starts. One row each, so they cannot disagree.
// (An App_Command is an edit of the model, with its data.)
// =================================================================================================

Studio_Action :: enum u32 {
	None,
	New,
	Open,
	Save,
	Save_As,
	Exit,
	Undo,
	Redo,
	Add_Stream,
	Delete_Stream,
	Zoom_In,
	Zoom_Out,
	Zoom_Reset,
	Dark_Theme,
	Flat_Style,
	Tabs_Underline,
	Tabs_Pill,
	Tabs_Folder,
	Full_Screen,
	Devtools,
	Workspace_1,
	Workspace_2,
	Workspace_3,
	Workspace_4,
	Workspace_5,
	Workspace_6,
	Workspace_7,
	Workspace_8,
	Workspace_9,
	Reset_Workspace,
	Maximize_Group,
	Next_Tab,
	Close_Tab,
	Show_Keys,
}
#assert(int(Studio_Action.Tabs_Folder) - int(Studio_Action.Tabs_Underline) + 1 == len(fw.Dock_Tab_Style))

Studio_Menu :: enum u8 {
	File,
	Edit,
	View,
	Window,
	Help,
}

Studio_Action_Flag :: enum u8 {
	Line_Above,
	Repeats,       // While the key is held
	Text_First,    // A text being edited has its own
	Ends_Edit,     // The open field commits first
	Key_Elsewhere, // The key belongs to the dock, DevTools or Windows
}

Key_Chord :: struct {
	key:  base.Key_Code,
	mods: base.Key_Modifier_Set,
}

Studio_Action_Info :: struct {
	menu:  Studio_Menu,
	label: string,       // "" = the name of the workspace
	icon:  font.Icon,
	keys:  [2]Key_Chord, // Menus show the first
	flags: bit_set[Studio_Action_Flag;u8],
}

@(rodata)
STUDIO_ACTIONS := [Studio_Action]Studio_Action_Info {
	.None            = {},
	.New             = {.File, "New", .Document, {{.N, {.Ctrl}}, {}}, {.Ends_Edit}},
	.Open            = {.File, "Open...", .Folder_Open, {{.O, {.Ctrl}}, {}}, {.Ends_Edit}},
	.Save            = {.File, "Save", .Save, {{.S, {.Ctrl}}, {}}, {.Ends_Edit, .Line_Above}},
	.Save_As         = {.File, "Save as...", nil, {{.S, {.Ctrl, .Shift}}, {}}, {.Ends_Edit}},
	.Exit            = {.File, "Exit", nil, {{.F4, {.Alt}}, {}}, {.Key_Elsewhere, .Ends_Edit, .Line_Above}},
	.Undo            = {.Edit, "Undo", .Undo, {{.Z, {.Ctrl}}, {}}, {.Repeats, .Text_First}},
	.Redo            = {.Edit, "Redo", .Redo, {{.Y, {.Ctrl}}, {.Z, {.Ctrl, .Shift}}}, {.Repeats, .Text_First}},
	.Add_Stream      = {.Edit, "Add stream", .Plus, {}, {.Line_Above}},
	.Delete_Stream   = {.Edit, "Delete stream", .Trash, {}, {}},
	.Zoom_In         = {.View, "Zoom in", .Zoom_In, {{.Plus, {.Ctrl}}, {.Plus, {.Ctrl, .Shift}}}, {.Repeats}},
	.Zoom_Out        = {.View, "Zoom out", .Zoom_Out, {{.Minus, {.Ctrl}}, {}}, {.Repeats}},
	.Zoom_Reset      = {.View, "Actual size", .Zoom_Reset, {{.Digit_0, {.Ctrl}}, {}}, {}},
	.Dark_Theme      = {.View, "Dark theme", nil, {}, {.Line_Above}},
	.Flat_Style      = {.View, "Flat style", nil, {}, {}},
	.Tabs_Underline  = {.View, "Underlined tabs", nil, {}, {.Line_Above}},
	.Tabs_Pill       = {.View, "Pill tabs", nil, {}, {}},
	.Tabs_Folder     = {.View, "Folder tabs", nil, {}, {}},
	.Full_Screen     = {.View, "Full screen", nil, {{.F11, {}}, {}}, {.Line_Above}},
	.Devtools        = {.View, "DevTools", nil, {{.F3, {}}, {}}, {.Key_Elsewhere}},
	.Workspace_1     = {.Window, "", nil, {{.Digit_1, {.Alt}}, {}}, {}},
	.Workspace_2     = {.Window, "", nil, {{.Digit_2, {.Alt}}, {}}, {}},
	.Workspace_3     = {.Window, "", nil, {{.Digit_3, {.Alt}}, {}}, {}},
	.Workspace_4     = {.Window, "", nil, {{.Digit_4, {.Alt}}, {}}, {}},
	.Workspace_5     = {.Window, "", nil, {{.Digit_5, {.Alt}}, {}}, {}},
	.Workspace_6     = {.Window, "", nil, {{.Digit_6, {.Alt}}, {}}, {}},
	.Workspace_7     = {.Window, "", nil, {{.Digit_7, {.Alt}}, {}}, {}},
	.Workspace_8     = {.Window, "", nil, {{.Digit_8, {.Alt}}, {}}, {}},
	.Workspace_9     = {.Window, "", nil, {{.Digit_9, {.Alt}}, {}}, {}},
	.Reset_Workspace = {.Window, "Reset workspace", .Reset, {}, {.Line_Above}},
	.Maximize_Group  = {.Window, "Maximize group", nil, {{.Enter, {.Alt}}, {}}, {}},
	.Next_Tab        = {.Window, "Next tab", nil, {{.Tab, {.Ctrl}}, {}}, {.Line_Above, .Key_Elsewhere}},
	.Close_Tab       = {.Window, "Close tab", nil, {{.W, {.Ctrl}}, {}}, {.Key_Elsewhere}},
	.Show_Keys       = {.Help, "Keyboard shortcuts", nil, {{.F1, {}}, {}}, {}},
}

// "" = no such workspace.
studio_action_label :: proc(app: ^App_State, action: Studio_Action) -> string {
	workspace_idx := int(action) - int(Studio_Action.Workspace_1)
	if workspace_idx < 0 || action > .Workspace_9 do return STUDIO_ACTIONS[action].label
	return app.dock.templates[workspace_idx].name if workspace_idx < app.dock.template_count else ""
}

studio_key_text :: proc(chord: Key_Chord) -> string {
	if chord.key == .None do return ""
	name := fmt.tprint(chord.key)
	#partial switch chord.key {
	case .Plus:                 name = "+"
	case .Minus:                name = "-"
	case .Digit_0 ..= .Digit_9: name = name[len("Digit_"):]
	}
	return fmt.tprintf(
		"%s%s%s%s",
		"Ctrl+" if .Ctrl in chord.mods else "",
		"Alt+" if .Alt in chord.mods else "",
		"Shift+" if .Shift in chord.mods else "",
		name,
	)
}

// "DevTools (F3)"
studio_action_tooltip :: proc(app: ^App_State, action: Studio_Action) -> string {
	label := studio_action_label(app, action)
	keys  := studio_key_text(STUDIO_ACTIONS[action].keys[0])
	return fmt.tprintf("%s (%s)", label, keys) if len(keys) > 0 else label
}

studio_is_editing_text :: proc(app: ^App_State) -> bool {
	ctx := &app.host.ui
	if ctx.text_edit.id != base.ID_NIL do return true
	if ctx.focus_id == base.ID_NIL do return false
	return ctx.focus_id == app.script_editor.scroll_id || ctx.focus_id == app.notes_editor.scroll_id
}

// Greyed out or checked, right now.
studio_action_state :: proc(app: ^App_State, action: Studio_Action) -> fw.Kit_Menu_Item_Flags {
	tree    := &app.dock.active_tree
	enabled := true
	checked := false
	#partial switch action {
	case .Undo:           enabled = studio_is_editing_text(app) || base.undo_tree_can_undo(&app.model.history)
	case .Redo:           enabled = studio_is_editing_text(app) || base.undo_tree_can_redo(&app.model.history)
	case .Delete_Stream:  enabled = model_get_stream(&app.model, app.model.selected_stream) != nil
	case .Dark_Theme:     checked = app.theme_kind == .Dark
	case .Flat_Style:     checked = app.flat_style
	case .Devtools:       checked = app.host.debug_hud.open
	case .Maximize_Group: checked = tree.maximized_group != fw.DOCK_NODE_NIL
	case .Tabs_Underline ..= .Tabs_Folder:
		checked = int(action) - int(Studio_Action.Tabs_Underline) == int(app.dock_desc.tab_style)
	case .Workspace_1 ..= .Workspace_9:
		checked = int(action) - int(Studio_Action.Workspace_1) == app.dock.active_workspace
	}
	return (enabled ? {} : {.Disabled}) + (checked ? {.Checked} : {})
}

// Only between app_step, which empties the event queue, and the frame. Buttons and menus set `app.picked_action`.
studio_run_action :: proc(app: ^App_State, action: Studio_Action) {
	if action == .None || .Disabled in studio_action_state(app, action) do return
	host := &app.host
	info := STUDIO_ACTIONS[action]
	fw.app_request_redraw(host)

	if .Ends_Edit in info.flags && host.ui.text_edit.id != base.ID_NIL {
		host.ui.focus_id  = base.ID_NIL // The field commits in this frame, and the action follows
		app.picked_action = action
		return
	}

	// Whoever has the key also does the work: press it for them.
	if .Text_First in info.flags && studio_is_editing_text(app) || .Key_Elsewhere in info.flags && action != .Exit {
		base.event_push(&host.os.events, {
			kind      = .Key,
			window    = host.window,
			key       = info.keys[0].key,
			modifiers = info.keys[0].mods,
			is_down   = true,
		})
		return
	}

	switch action {
	case .None, .Devtools, .Next_Tab, .Close_Tab:
	case .New:           studio_leave(app, .New)
	case .Open:          studio_leave(app, .Open)
	case .Save:          _ = studio_save(app)
	case .Save_As:       _ = studio_save(app, ask_path = true)
	case .Exit:          studio_leave(app, .Exit)
	case .Undo:          cmd_push(&app.cmds, Cmd_Undo{})
	case .Redo:          cmd_push(&app.cmds, Cmd_Redo{})
	case .Delete_Stream: cmd_push(&app.cmds, Cmd_Delete_Stream{id = app.model.selected_stream})
	case .Add_Stream:
		cmd_push(&app.cmds, Cmd_Add_Stream{initial = {
			name            = base.text_buf_make(64, "New_Cyclic_Stream"),
			period_us       = 1000,
			max_frame_bytes = 256,
			pcp             = 6,
			jitter_ms       = 0.025,
			shaper          = .TAS_802_1Qbv,
			enabled         = true,
		}})
	case .Zoom_In:         host.ui_zoom = min(host.ui_zoom + 0.125, 4.0)
	case .Zoom_Out:        host.ui_zoom = max(host.ui_zoom - 0.125, 0.75)
	case .Zoom_Reset:      host.ui_zoom = 1.0
	case .Dark_Theme:      app.theme_kind = .Light if app.theme_kind == .Dark else .Dark
	case .Flat_Style:      app.flat_style = !app.flat_style
	case .Full_Screen:     platform.window_toggle_fullscreen(&host.os, host.window)
	case .Reset_Workspace: fw.dock_reset_workspace(&app.dock)
	case .Maximize_Group:
		tree := &app.dock.active_tree
		fw.dock_toggle_maximize(tree, tree.maximized_group if tree.maximized_group != fw.DOCK_NODE_NIL else tree.focused_group)
	case .Show_Keys:       app.keys_open = !app.keys_open
	case .Tabs_Underline, .Tabs_Pill, .Tabs_Folder:
		app.dock_desc.tab_style = fw.Dock_Tab_Style(int(action) - int(Studio_Action.Tabs_Underline))
	case .Workspace_1, .Workspace_2, .Workspace_3, .Workspace_4, .Workspace_5, .Workspace_6, .Workspace_7, .Workspace_8, .Workspace_9:
		if len(studio_action_label(app, action)) > 0 {
			fw.dock_select_workspace(&app.dock, int(action) - int(Studio_Action.Workspace_1))
		}
	}
}

// Before the frame, so nothing in it takes these keys.
studio_handle_keys :: proc(app: ^App_State) {
	if app.leaving != .None || app.problem.len > 0 do return // The question has the keys
	events := &app.host.os.events
	for &info, action in STUDIO_ACTIONS {
		if app.keys_open && action != .Show_Keys do continue
		if .Key_Elsewhere in info.flags || .Text_First in info.flags && studio_is_editing_text(app) do continue
		for chord in info.keys {
			if chord.key != .None && base.input_consume_key_press(events, chord.key, chord.mods, .Repeats in info.flags) {
				studio_run_action(app, action)
				break
			}
		}
	}
}

studio_menu_bar :: proc(app: ^App_State, k: fw.UI_Kit) {
	// As long as the frame, like the boxes made from it. Room for a line above each.
	items := new([Studio_Menu][dynamic; 2 * len(Studio_Action)]fw.Kit_Menu_Item, context.temp_allocator)
	for &info, action in STUDIO_ACTIONS {
		label := studio_action_label(app, action)
		if len(label) == 0 do continue
		if .Line_Above in info.flags do append(&items[info.menu], fw.Kit_Menu_Item{})
		append(&items[info.menu], fw.Kit_Menu_Item {
			id       = u32(action),
			label    = label,
			shortcut = studio_key_text(info.keys[0]),
			icon     = info.icon,
			flags    = studio_action_state(app, action),
		})
	}
	menus: [Studio_Menu]fw.Kit_Menu
	for &menu, kind in menus do menu = {title = fmt.tprint(kind), items = items[kind][:]}
	if picked := fw.kit_menu_bar(k, "menu_bar", slice.enumerated_array(&menus)); picked != 0 {
		app.picked_action = Studio_Action(picked)
	}
}

studio_centered_rect :: proc(ctx: ^ui.State, size_lp: [2]f32) -> base.Rect {
	size_px := size_lp * ctx.dpi_scale
	pos_px  := (ctx.viewport_size_px - size_px) * 0.5
	return {pos_px.x, pos_px.y, size_px.x, size_px.y}
}

KEYS_PANEL_W_LP      :: f32(340)
KEYS_PANEL_ROW_H_LP  :: f32(22)
KEYS_PANEL_HEAD_H_LP :: f32(38)

studio_keys_panel :: proc(app: ^App_State, k: fw.UI_Kit) {
	if !app.keys_open do return
	ctx, t := k.ui, k.theme
	margin := t.gap_lp * 2

	row_count := 0
	for &info in STUDIO_ACTIONS do row_count += int(info.keys[0].key != .None)
	room_lp := ctx.viewport_size_px.y / ctx.dpi_scale - margin * 2
	rect    := studio_centered_rect(ctx, {KEYS_PANEL_W_LP, min(KEYS_PANEL_HEAD_H_LP + f32(row_count) * KEYS_PANEL_ROW_H_LP + margin, room_lp)})

	closes := false
	if ui.overlay(ctx, rect, {id = "keys_panel", style = fw.style_popover(t), flags = {.Clip_Children}}, modal = true) {
		if fw.kit_row(k, {id = "head", width = ui.size_grow(), height = ui.size_lp(KEYS_PANEL_HEAD_H_LP), pad_lp = {14, 0}, cross_align = .Center}) {
			fw.kit_heading(k, "Keyboard shortcuts", t.text_lp[.Control])
			fw.kit_spacer(k)
			closes = fw.kit_icon_button(k, "close", .Close, {variant = .Ghost, size = .Sm}).clicked
		}
		if fw.kit_scroll_col(k, {id = "keys", width = ui.size_grow(), height = ui.size_grow()}) {
			for &info, action in STUDIO_ACTIONS {
				if info.keys[0].key == .None do continue
				if fw.kit_row(k, {id = fmt.tprint(action), width = ui.size_grow(), height = ui.size_lp(KEYS_PANEL_ROW_H_LP), pad_lp = {14, 0}, cross_align = .Center}) {
					fw.kit_label(k, studio_action_label(app, action), .Secondary)
					fw.kit_spacer(k)
					fw.kit_mono(k, studio_key_text(info.keys[0]), .Primary, t.text_lp[.Small])
				}
			}
		}
	}
	if fw.ui_popup_closes(ctx, rect) || closes {
		app.keys_open = false
		ui.request_redraw(ctx)
	}
}
