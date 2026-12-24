package main

import "core:strings"

import "../../framework/base"
import "../../framework/font"
import "../../framework/kit"
import "../../framework/ui"

// =================================================================================================
// Address space: the nodes of an OPC UA server, as a tree with their values.
// The nodes are made up until there is a client. What a real one needs is here already: children are asked for
// when a node is opened, so every node can be loading or have failed.
// =================================================================================================

UA_NODE_COUNT  :: 40
UA_DEPTH_MAX   :: 8
UA_ANSWER_S    :: f32(0.6)       // Made-up time until the server answers
UA_NOTICE_BIT  :: u64(1) << 32   // Id of the row "Loading..." or "No answer..." below a node
UA_SHOW_MARGIN :: 3              // Rows kept visible around the one we go to

Ua_Kind :: enum u8 {
	Folder,
	Object,
	Variable,
	Method,
	Component,
	Entity,
	Asset,
	Connection,
}

Ua_Status :: enum u8 {
	None,
	Good,
	Uncertain,
	Bad,
}

Ua_Node :: struct {
	depth:       u16,
	kind:        Ua_Kind,
	name:        string,
	type:        string,
	value:       string,
	value_tone:  kit.Badge_Tone, // Not .Neutral: the value shows as a badge
	access:      string,
	status:      Ua_Status,
	related:     string, // Connection: name of the node at the other end
	fails_first: bool,   // The first question gets no answer
}

// Parents before their children.
@(rodata)
UA_NODES := [UA_NODE_COUNT]Ua_Node {
	{depth = 0, kind = .Folder,     name = "Objects"},
	{depth = 1, kind = .Folder,     name = "FxRoot"},
	{depth = 2, kind = .Component,  name = "PackagingCell",       type = "AutomationComponentType"},
	{depth = 3, kind = .Folder,     name = "Assets"},
	{depth = 4, kind = .Asset,      name = "Controller",          type = "FxAssetType"},
	{depth = 4, kind = .Asset,      name = "ServoDrive_X",        type = "FxAssetType"},
	{depth = 5, kind = .Variable,   name = "SerialNumber",        type = "String",  value = "SX-20418", access = "R", status = .Good},
	{depth = 3, kind = .Folder,     name = "FunctionalEntities"},
	{depth = 4, kind = .Entity,     name = "AxisControl",         type = "FunctionalEntityType"},
	{depth = 5, kind = .Variable,   name = "OperationalHealth",   type = "OperationalHealthOptionSet", value = "Warning", value_tone = .Warn, access = "R", status = .Good},
	{depth = 5, kind = .Folder,     name = "InputData"},
	{depth = 6, kind = .Variable,   name = "ActualSpeed",         type = "Double",  value = "1482.6", access = "R",  status = .Good},
	{depth = 6, kind = .Variable,   name = "SetSpeed",            type = "Double",  value = "1500.0", access = "RW", status = .Good},
	{depth = 6, kind = .Variable,   name = "MotorTemperature",    type = "Double",  value = "61.4",   access = "R",  status = .Uncertain},
	{depth = 5, kind = .Folder,     name = "OutputData"},
	{depth = 6, kind = .Variable,   name = "Torque",              type = "Double",  value = "12.8",   access = "R",  status = .Good},
	{depth = 5, kind = .Folder,     name = "ConnectionEndpoints"},
	{depth = 6, kind = .Connection, name = "ToConveyor",          type = "PubSubConnectionEndpointType", related = "ToPackagingCell"},
	{depth = 7, kind = .Variable,   name = "Status",              type = "ConnectionEndpointStatusEnum", value = "Operational", value_tone = .Success, access = "R", status = .Good},
	{depth = 7, kind = .Variable,   name = "IsPersistent",        type = "Boolean", value = "true",   access = "R",  status = .Good},
	{depth = 5, kind = .Method,     name = "Verify"},
	{depth = 4, kind = .Entity,     name = "Gripper",             type = "FunctionalEntityType"},
	{depth = 5, kind = .Variable,   name = "OperationalHealth",   type = "OperationalHealthOptionSet", value = "OK", value_tone = .Success, access = "R", status = .Good},
	{depth = 5, kind = .Variable,   name = "Closed",              type = "Boolean", value = "false",  access = "RW", status = .Good},
	{depth = 3, kind = .Method,     name = "EstablishConnections"},
	{depth = 3, kind = .Method,     name = "CloseConnections"},
	{depth = 2, kind = .Component,  name = "Conveyor",            type = "AutomationComponentType"},
	{depth = 3, kind = .Folder,     name = "FunctionalEntities"},
	{depth = 4, kind = .Entity,     name = "BeltControl",         type = "FunctionalEntityType"},
	{depth = 5, kind = .Variable,   name = "OperationalHealth",   type = "OperationalHealthOptionSet", value = "Failure", value_tone = .Danger, access = "R", status = .Good},
	{depth = 5, kind = .Variable,   name = "BeltSpeed",           type = "Double",  access = "R",  status = .Bad},
	{depth = 5, kind = .Folder,     name = "ConnectionEndpoints"},
	{depth = 6, kind = .Connection, name = "ToPackagingCell",     type = "PubSubConnectionEndpointType", related = "ToConveyor"},
	{depth = 7, kind = .Variable,   name = "Status",              type = "ConnectionEndpointStatusEnum", value = "Operational", value_tone = .Success, access = "R", status = .Good},
	{depth = 1, kind = .Object,     name = "Server",              type = "ServerType", fails_first = true},
	{depth = 2, kind = .Variable,   name = "ServiceLevel",        type = "Byte",    value = "255",    access = "R",  status = .Good},
	{depth = 2, kind = .Variable,   name = "Auditing",            type = "Boolean", value = "false",  access = "R",  status = .Good},
	{depth = 0, kind = .Folder,     name = "Types"},
	{depth = 1, kind = .Folder,     name = "ObjectTypes"},
	{depth = 0, kind = .Folder,     name = "Views"},
}

Ua_Browse :: enum u8 {
	Not_Asked,
	Loading,
	Failed,
	Done,
}

Ua_Node_State :: struct {
	browse:     Ua_Browse, // Its children
	is_open:    bool,
	has_failed: bool,
	wait_s:     f32,
}

Ua_View :: struct {
	table:       kit.Table_State,
	nodes:       [UA_NODE_COUNT]Ua_Node_State,
	rows:        [UA_NODE_COUNT * 2]kit.Tree_Row, // The visible ones; a node adds one notice at most
	shown:       []kit.Tree_Row, // Part of `rows`: those that the search leaves
	rows_dirty:  bool,
	search:      kit.Search,
	match_count: int,
	selected_id: u64,  // Of a row
	scrolls_to:  bool, // The selected row, when it is on screen again
}

Ua_Action :: enum u32 {
	None,
	Go_To_Related,
	Copy_Name,
	Copy_Path,
	Copy_Value,
	Find,
	Refresh,
}

studio_ua_init :: proc(view: ^Ua_View) {
	columns := [?]kit.Table_Column {
		{title = "Name",      width_lp = 208, min_width_lp = 120, resizable = true},
		{title = "Value",     width_lp = 110, min_width_lp = 60,  resizable = true},
		{title = "Data type", width_lp = 200, min_width_lp = 60,  resizable = true},
		{title = "Access",    width_lp = 60,  min_width_lp = 40,  resizable = true},
		{title = "Status",    width_lp = 90,  min_width_lp = 50,  resizable = true},
	}
	kit.table_init(&view.table, columns[:])
	view.rows_dirty = true

	// Starts with something to see: some values and a connection.
	for name in ([?]string{"ActualSpeed", "ToConveyor"}) {
		node_idx, ok := ua_find(name)
		assert(ok)
		ua_open_parents(view, node_idx)
	}
}

@(private = "file", require_results)
ua_node_from_row :: proc(row_id: u64) -> (node_idx: int, is_notice: bool) {
	return int(row_id &~ UA_NOTICE_BIT) - 1, row_id & UA_NOTICE_BIT != 0
}

@(private = "file", require_results)
ua_find :: proc(name: string) -> (node_idx: int, ok: bool) {
	for &node, idx in UA_NODES do if node.name == name do return idx, true
	return 0, false
}

// The server does not say in advance whether a node has children: there is an arrow until we asked.
@(private = "file", require_results)
ua_can_open :: proc(view: ^Ua_View, node_idx: int) -> bool {
	kind := UA_NODES[node_idx].kind
	if kind == .Variable || kind == .Method do return false
	if view.nodes[node_idx].browse != .Done do return true
	return node_idx + 1 < UA_NODE_COUNT && UA_NODES[node_idx + 1].depth > UA_NODES[node_idx].depth
}

@(private = "file")
ua_ask_children :: proc(view: ^Ua_View, node_idx: int) {
	view.nodes[node_idx].browse = .Loading
	view.nodes[node_idx].wait_s = UA_ANSWER_S
	view.rows_dirty = true
}

@(private = "file")
ua_toggle :: proc(view: ^Ua_View, node_idx: int) {
	node := &view.nodes[node_idx]
	node.is_open    = !node.is_open
	view.rows_dirty = true
	if node.is_open && (node.browse == .Not_Asked || node.browse == .Failed) do ua_ask_children(view, node_idx)
}

// A real client has to ask for these one after the other.
@(private = "file")
ua_open_parents :: proc(view: ^Ua_View, node_idx: int) {
	depth := UA_NODES[node_idx].depth
	for idx := node_idx - 1; idx >= 0 && depth > 0; idx -= 1 {
		if UA_NODES[idx].depth >= depth do continue
		depth = UA_NODES[idx].depth
		view.nodes[idx].is_open = true
		view.nodes[idx].browse  = .Done
	}
	view.rows_dirty = true
}

// "Objects/FxRoot/PackagingCell"
@(private = "file", require_results)
ua_path :: proc(node_idx: int) -> string {
	names: [UA_DEPTH_MAX]string
	first := UA_DEPTH_MAX - 1
	names[first] = UA_NODES[node_idx].name
	depth := UA_NODES[node_idx].depth
	for idx := node_idx - 1; idx >= 0 && depth > 0; idx -= 1 {
		if UA_NODES[idx].depth >= depth do continue
		depth        = UA_NODES[idx].depth
		first       -= 1
		names[first] = UA_NODES[idx].name
	}
	return strings.join(names[first:], "/", context.temp_allocator)
}

// Stands in for the client: answers come after a while.
@(private = "file")
ua_receive_answers :: proc(view: ^Ua_View, ctx: ^ui.State) {
	for &node, node_idx in view.nodes {
		if node.browse != .Loading do continue
		ui.request_redraw(ctx)
		node.wait_s -= ctx.dt_s
		if node.wait_s > 0 do continue
		fails := UA_NODES[node_idx].fails_first && !node.has_failed
		node.browse     = .Failed if fails else .Done
		node.has_failed = fails
		view.rows_dirty = true
	}
}

// Only when a node opened, closed or got its answer, or the search changed.
@(private = "file")
ua_sync_rows :: proc(view: ^Ua_View) {
	if !view.rows_dirty do return
	view.rows_dirty = false
	is_searching := view.search.text.len > 0 // In all nodes we know, also in closed ones
	row_count    := 0

	hidden_below := max(u16) // Nodes deeper than this are inside a closed one
	for &node, node_idx in UA_NODES {
		if node.depth > hidden_below do continue
		hidden_below = max(u16)

		state := &view.nodes[node_idx]
		row   := kit.Tree_Row{id = u64(node_idx) + 1, label = node.name, depth = node.depth}
		if ua_can_open(view, node_idx) {
			row.flags += {.HasChildren}
			if state.is_open do row.flags += {.Expanded}
		}
		view.rows[row_count] = row
		row_count += 1

		if state.browse == .Done && (state.is_open || is_searching) do continue
		hidden_below = node.depth
		if !state.is_open || is_searching do continue
		view.rows[row_count] = {
			id    = row.id | UA_NOTICE_BIT,
			label = "Loading..." if state.browse == .Loading else "No answer. Try again",
			depth = node.depth + 1,
		}
		row_count += 1
	}

	view.shown = view.rows[:row_count]
	if is_searching do view.shown, view.match_count = kit.tree_filter(view.shown, base.text_buf_str(&view.search.text))
}

@(private = "file", require_results)
ua_icon :: proc(theme: ^kit.Theme, kind: Ua_Kind, is_open: bool) -> (icon: font.Icon, color: base.Color) {
	switch kind {
	case .Folder:     return .Folder_Open if is_open else .Folder, theme.ink2
	case .Object:     return .Cube, theme.pool_blue
	case .Variable:   return .Diamond, theme.lime_line
	case .Method:     return .Play, theme.amber
	case .Component:  return .Hierarchy, theme.pool_teal
	case .Entity:     return .Settings, theme.pool_teal
	case .Asset:      return .Server, theme.pool_blue
	case .Connection: return .Link, theme.pool_plum
	}
	return
}

@(private = "file")
ua_draw_row :: proc(k: kit.Kit, view: ^Ua_View, row_in: kit.Tree_Row) {
	row   := row_in
	table := &view.table
	node_idx, is_notice := ua_node_from_row(row.id)
	if is_notice {
		failed := view.nodes[node_idx].browse == .Failed
		row.icon       = .Warning if failed else .Loader
		row.icon_color = k.theme.over_text if failed else k.theme.dim
		_ = kit.tree_cell(k, table, 0, row, .Secondary if failed else .Dim)
		return
	}

	node := &UA_NODES[node_idx]
	row.icon, row.icon_color = ua_icon(k.theme, node.kind, .Expanded in row.flags)
	if kit.tree_cell(k, table, 0, row, find = base.text_buf_str(&view.search.text)) do ua_toggle(view, node_idx)

	if node.value_tone == .Neutral {
		kit.table_cell(k, table, 1, node.value, mono = true)
	} else if kit.table_cell_box(k, table, 1) {
		kit.badge(k, node.value, node.value_tone)
	}
	kit.table_cell(k, table, 2, node.type, .Secondary)
	kit.table_cell(k, table, 3, node.access, .Dim, mono = true)

	// Only what is not good gets a color.
	switch node.status {
	case .None:
	case .Good:      kit.table_cell(k, table, 4, "Good", .Dim)
	case .Uncertain: if kit.table_cell_box(k, table, 4) do kit.badge(k, "Uncertain", .Warn)
	case .Bad:       if kit.table_cell_box(k, table, 4) do kit.badge(k, "Bad", .Danger)
	}
}

studio_ua_draw :: proc(view: ^Ua_View, k: kit.Kit, has_keys: bool) -> (changed: bool) {
	table  := &view.table
	search := kit.search_bar(k, "ua_search", &view.search, table.body_id, view.match_count, has_keys)
	if search.changed do view.rows_dirty = true
	if search.entered do view.scrolls_to = true
	if node_idx, _ := ua_node_from_row(view.selected_id); search.closed && node_idx >= 0 {
		ua_open_parents(view, node_idx)
		view.scrolls_to = true
	}
	ua_receive_answers(view, k.ui)
	ua_sync_rows(view)
	rows := view.shown

	selected_row := ui.INDEX_NONE
	for row, row_idx in rows do if row.id == view.selected_id do selected_row = row_idx
	if view.scrolls_to && selected_row != ui.INDEX_NONE {
		view.scrolls_to = !kit.list_show_row(k.ui, table.body_id, selected_row, len(rows), table.active_row_h_lp, UA_SHOW_MARGIN)
	}

	if kit.table(k, "ua_tbl", table, len(rows), {flags = {.No_Zebra}}) {
		for row_idx in table.range.first_row ..< table.range.last_row {
			row := rows[row_idx]
			if kit.table_row(k, table, row_idx, row.id == view.selected_id, row.id) do ua_draw_row(k, view, row)
		}
	}

	// The key Enter gives the selected row again: then it is used, like by a click.
	picked_id, retries_id: u64
	if table.clicked_row != ui.INDEX_NONE {
		picked_id  = rows[table.clicked_row].id
		retries_id = picked_id
	}
	if search.entered do picked_id = kit.tree_match(rows, base.text_buf_str(&view.search.text), view.selected_id)
	keys := kit.tree_navigate(k, table, rows, view.selected_id)
	if keys.toggled_id != 0 {
		node_idx, _ := ua_node_from_row(keys.toggled_id)
		ua_toggle(view, node_idx)
	}
	if keys.clicked_id != 0 {
		picked_id = keys.clicked_id
		if picked_id == view.selected_id do retries_id = picked_id
	}
	if retries_id != 0 {
		node_idx, is_notice := ua_node_from_row(retries_id)
		if is_notice && view.nodes[node_idx].browse == .Failed do ua_ask_children(view, node_idx)
	}

	pressed_row := ua_menu(view, k, selected_row)
	if pressed_row != ui.INDEX_NONE do picked_id = rows[pressed_row].id
	if picked_id != 0 && picked_id != view.selected_id {
		view.selected_id = picked_id
		changed          = true
	}
	if view.rows_dirty do ui.request_redraw(k.ui)
	return changed || view.rows_dirty
}

@(private = "file", require_results)
ua_menu :: proc(view: ^Ua_View, k: kit.Kit, selected_row: int) -> (pressed_row: int) {
	node_idx, is_notice := ua_node_from_row(view.selected_id)
	has_node := node_idx >= 0 && !is_notice
	node     := UA_NODES[node_idx] if has_node else {}
	off      := kit.Menu_Item_Flags{.Disabled}
	items := [?]kit.Menu_Item {
		{id = u32(Ua_Action.Go_To_Related), label = "Go to the other end", icon = .Link, flags = {} if node.related != "" else off},
		{},
		{id = u32(Ua_Action.Copy_Value), label = "Copy value", flags = {} if node.value != "" else off},
		{id = u32(Ua_Action.Copy_Name), label = "Copy name", icon = .Copy, flags = {} if has_node else off},
		{id = u32(Ua_Action.Copy_Path), label = "Copy path", flags = {} if has_node else off},
		{id = u32(Ua_Action.Find), label = "Find", icon = .Search, shortcut = "Ctrl+F"},
		{},
		{id = u32(Ua_Action.Refresh), label = "Refresh", icon = .Refresh, flags = {} if has_node && ua_can_open(view, node_idx) else off},
	}

	picked: u32
	picked, pressed_row = kit.list_menu(k, view.table.body_id, view.table.active_row_h_lp, selected_row, len(view.shown), items[:])
	switch Ua_Action(picked) {
	case .None:
	case .Go_To_Related:
		if related_idx, ok := ua_find(node.related); ok {
			view.search = {}
			ua_open_parents(view, related_idx)
			view.selected_id = u64(related_idx) + 1
			view.scrolls_to  = true
		}
	case .Copy_Name:  _ = ui.clipboard_set(k.ui, node.name)
	case .Copy_Path:  _ = ui.clipboard_set(k.ui, ua_path(node_idx))
	case .Copy_Value: _ = ui.clipboard_set(k.ui, node.value)
	case .Find:       kit.search_open(&view.search)
	case .Refresh:
		view.nodes[node_idx].is_open = true
		ua_ask_children(view, node_idx)
	}
	return pressed_row
}
