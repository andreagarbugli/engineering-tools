package main

import "core:fmt"
import "../../framework/base"
import "../../framework/font"
import "../../framework/kit"
import "../../framework/ui"

// =================================================================================================
// Scene tree, as in a game engine: a tree with icons in one column of a table, buttons in the rows, search and a
// menu. Made of kit.table, kit.tree_cell, kit.table_cell_box, kit.search_bar and kit.list_menu.
// =================================================================================================

SCENE_NODE_MAX    :: 1024
SCENE_HOUSE_COUNT :: 48
SCENE_ENEMY_COUNT :: 20
SCENE_SHOW_MARGIN :: 3 // Rows kept visible around the one we go to

Scene_Kind :: enum u8 {
	Group,
	Mesh,
	Light,
	Camera,
	Sound,
}

Scene_Node :: struct {
	name:           base.Text_Buf(24),
	kind:           Scene_Kind,
	depth:          u16,
	triangle_count: u32,
	is_open:        bool,
	is_hidden:      bool, // With all below it
	is_locked:      bool,
}

Scene :: struct {
	nodes:       [SCENE_NODE_MAX]Scene_Node, // Parents before their children
	node_count:  int,
	selected_id: u64, // Index + 1, as in the rows
	table:       kit.Table_State,
	search:      kit.Search,
	rows:        [SCENE_NODE_MAX]kit.Tree_Row,
	shown:       []kit.Tree_Row, // Part of `rows`: those that the search leaves
	in_hidden:   [SCENE_NODE_MAX]bool, // Per node: it or a parent is hidden
	match_count: int,
	rows_dirty:  bool,
	scrolls_to:  bool, // The selected row
}

Scene_Action :: enum u32 {
	None,
	Hide,
	Lock,
	Go_To_Parent,
	Copy_Name,
	Find,
}

@(private = "file")
scene_add :: proc(scene: ^Scene, depth: u16, kind: Scene_Kind, name: string, triangle_count: u32 = 0, is_open := false) {
	assert(scene.node_count < SCENE_NODE_MAX)
	scene.nodes[scene.node_count] = {
		name           = base.text_buf_make(24, name),
		kind           = kind,
		depth          = depth,
		triangle_count = triangle_count,
		is_open        = is_open,
	}
	scene.node_count += 1
}

scene_init :: proc(scene: ^Scene) {
	columns := [?]kit.Table_Column {
		{title = "Name",      width_lp = 340, min_width_lp = 140, resizable = true},
		{title = "",          width_lp = 62,  min_width_lp = 62},
		{title = "Type",      width_lp = 110, min_width_lp = 60, resizable = true},
		{title = "Triangles", width_lp = 100, min_width_lp = 70, resizable = true, align = .Right},
	}
	kit.table_init(&scene.table, columns[:])

	scene_add(scene, 0, .Group, "World", is_open = true)
	scene_add(scene, 1, .Light, "Sun")
	scene_add(scene, 1, .Mesh, "Terrain", 131_072)
	scene_add(scene, 1, .Group, "Village", is_open = true)
	for house in 1 ..= SCENE_HOUSE_COUNT {
		scene_add(scene, 2, .Group, fmt.tprintf("House_%02d", house), is_open = house == 2)
		scene_add(scene, 3, .Mesh, "Walls", 1_200)
		scene_add(scene, 3, .Mesh, "Roof", 860)
		scene_add(scene, 3, .Mesh, "Door", 144)
		for window in 1 ..= 4 do scene_add(scene, 3, .Mesh, fmt.tprintf("Window_%d", window), 96)
		scene_add(scene, 3, .Light, "Lamp")
	}
	scene_add(scene, 0, .Group, "Characters", is_open = true)
	scene_add(scene, 1, .Group, "Player", is_open = true)
	scene_add(scene, 2, .Mesh, "Body", 24_310)
	scene_add(scene, 2, .Mesh, "Sword", 1_508)
	scene_add(scene, 2, .Camera, "Camera")
	scene_add(scene, 2, .Sound, "Footsteps")
	for enemy in 1 ..= SCENE_ENEMY_COUNT {
		scene_add(scene, 1, .Group, fmt.tprintf("Enemy_%02d", enemy))
		scene_add(scene, 2, .Mesh, "Body", 9_840)
		scene_add(scene, 2, .Mesh, "Axe", 412)
	}
	scene_add(scene, 0, .Group, "Audio")
	scene_add(scene, 1, .Sound, "Wind")
	scene_add(scene, 1, .Sound, "Birds")
	scene.rows_dirty = true
}

@(private = "file")
scene_sync_rows :: proc(scene: ^Scene) {
	if !scene.rows_dirty do return
	scene.rows_dirty = false

	is_searching := scene.search.text.len > 0
	row_count    := 0
	closed_depth := max(u16) // Deeper nodes are inside a closed one
	hidden_depth := max(u16) // ... inside a hidden one
	for &node, node_idx in scene.nodes[:scene.node_count] {
		if node.depth <= hidden_depth do hidden_depth = node.depth if node.is_hidden else max(u16)
		scene.in_hidden[node_idx] = node.is_hidden || node.depth > hidden_depth

		if node.depth > closed_depth do continue
		has_children := node_idx + 1 < scene.node_count && scene.nodes[node_idx + 1].depth > node.depth
		closed_depth  = node.depth if has_children && !node.is_open && !is_searching else max(u16)

		row := kit.Tree_Row{id = u64(node_idx) + 1, label = base.text_buf_str(&node.name), depth = node.depth}
		if has_children do row.flags += {.HasChildren}
		if node.is_open do row.flags += {.Expanded}
		scene.rows[row_count] = row
		row_count += 1
	}

	scene.shown = scene.rows[:row_count]
	if is_searching do scene.shown, scene.match_count = kit.tree_filter(scene.shown, base.text_buf_str(&scene.search.text))
}

// -1 = at the top
@(private = "file", require_results)
scene_parent :: proc(scene: ^Scene, node_idx: int) -> int {
	for idx := node_idx - 1; idx >= 0; idx -= 1 {
		if scene.nodes[idx].depth < scene.nodes[node_idx].depth do return idx
	}
	return -1
}

@(private = "file")
scene_go_to :: proc(scene: ^Scene, node_idx: int) {
	for idx := scene_parent(scene, node_idx); idx >= 0; idx = scene_parent(scene, idx) do scene.nodes[idx].is_open = true
	scene.selected_id = u64(node_idx) + 1
	scene.search      = {}
	scene.rows_dirty  = true
	scene.scrolls_to  = true
}

// A button in the row in use. In the others only what is not as usual shows, or the column is full of icons.
@(private = "file", require_results)
scene_row_button :: proc(k: kit.Kit, id_str: string, icon: font.Icon, is_set, in_use: bool, tooltip: string) -> (clicked: bool) {
	if in_use || is_set do return kit.icon_button(k, id_str, icon, {variant = .Ghost, size = .Sm, selected = is_set, tooltip = tooltip}).clicked
	_ = ui.push_box(k.ui, {id = ui.id_from_string(k.ui, id_str), size = {ui.size_lp(k.theme.control_h_lp[.Sm]), ui.size_lp(1)}})
	return false
}

@(private = "file")
scene_draw_row :: proc(k: kit.Kit, scene: ^Scene, row_in: kit.Tree_Row, in_use: bool) {
	row      := row_in
	table    := &scene.table
	node_idx := int(row.id) - 1
	node     := &scene.nodes[node_idx]
	tone     := kit.Tone.Dim if scene.in_hidden[node_idx] else .Primary
	switch node.kind {
	case .Group:  row.icon, row.icon_color = .Folder_Open if .Expanded in row.flags else .Folder, k.theme.ink2
	case .Mesh:   row.icon, row.icon_color = .Cube, k.theme.pool_blue
	case .Light:  row.icon, row.icon_color = .Sun, k.theme.amber
	case .Camera: row.icon, row.icon_color = .Eye, k.theme.pool_plum
	case .Sound:  row.icon, row.icon_color = .Timeline, k.theme.pool_teal
	}
	if tone == .Dim do row.icon_color = k.theme.dim

	if kit.tree_cell(k, table, 0, row, tone, find = base.text_buf_str(&scene.search.text)) {
		node.is_open     = !node.is_open
		scene.rows_dirty = true
	}
	if kit.table_cell_box(k, table, 1) {
		if scene_row_button(k, "hide", .Eye_Off if node.is_hidden else .Eye, node.is_hidden, in_use, "Hide with all below it") {
			node.is_hidden   = !node.is_hidden
			scene.rows_dirty = true
		}
		if scene_row_button(k, "lock", .Lock if node.is_locked else .Lock_Open, node.is_locked, in_use, "Lock") {
			node.is_locked = !node.is_locked
		}
	}
	kit.table_cell(k, table, 2, fmt.tprint(node.kind), .Dim if tone == .Dim else .Secondary)
	if node.triangle_count > 0 do kit.table_cell_f(k, table, 3, "%d", node.triangle_count, tone = tone, mono = true)
}

scene_draw :: proc(k: kit.Kit, scene: ^Scene) {
	table := &scene.table
	if kit.row(k, {id = "scene_head", width = ui.size_grow(), gap_lp = 8, cross_align = .Center}) {
		kit.heading(k, "Scene", 13.0)
		kit.spacer(k)
		kit.mono_f(k, "%d nodes", scene.node_count, tone = .Dim)
		if kit.icon_button(k, "scene_find", .Search, {variant = .Ghost, size = .Sm, tooltip = "Find  (Ctrl+F)"}).clicked do kit.search_open(&scene.search)
	}
	search := kit.search_bar(k, "scene_search", &scene.search, table.body_id, scene.match_count)
	if search.changed do scene.rows_dirty = true
	if search.entered do scene.scrolls_to = true
	if search.closed && scene.selected_id != 0 do scene_go_to(scene, int(scene.selected_id) - 1)
	scene_sync_rows(scene)
	rows := scene.shown

	selected_row := ui.INDEX_NONE
	for row, row_idx in rows do if row.id == scene.selected_id do selected_row = row_idx
	if scene.scrolls_to && selected_row != ui.INDEX_NONE {
		scene.scrolls_to = !kit.list_show_row(k.ui, table.body_id, selected_row, len(rows), table.active_row_h_lp, SCENE_SHOW_MARGIN)
	}

	if kit.table(k, "scene_table", table, len(rows), {flags = {.No_Zebra}}) {
		for row_idx in table.range.first_row ..< table.range.last_row {
			row         := rows[row_idx]
			is_selected := row.id == scene.selected_id
			if kit.table_row(k, table, row_idx, is_selected, row.id) do scene_draw_row(k, scene, row, is_selected || table.row_hovered)
		}
	}

	keys := kit.tree_navigate(k, table, rows, scene.selected_id)
	if keys.toggled_id != 0 {
		node := &scene.nodes[keys.toggled_id - 1]
		node.is_open     = !node.is_open
		scene.rows_dirty = true
	}
	if keys.clicked_id != 0 do scene.selected_id = keys.clicked_id
	if table.clicked_row != ui.INDEX_NONE do scene.selected_id = rows[table.clicked_row].id
	if search.entered do scene.selected_id = kit.tree_match(rows, base.text_buf_str(&scene.search.text), scene.selected_id)

	scene_menu(k, scene, selected_row)
	if scene.rows_dirty do ui.request_redraw(k.ui)
}

@(private = "file")
scene_menu :: proc(k: kit.Kit, scene: ^Scene, selected_row: int) {
	node_idx  := int(scene.selected_id) - 1
	none: Scene_Node
	node      := &scene.nodes[node_idx] if node_idx >= 0 else &none
	for_node  := kit.Menu_Item_Flags{} if node_idx >= 0 else {.Disabled}
	for_child := kit.Menu_Item_Flags{} if node.depth > 0 else {.Disabled}
	items := [?]kit.Menu_Item {
		{id = u32(Scene_Action.Hide), label = "Hidden", flags = for_node | ({.Checked} if node.is_hidden else {})},
		{id = u32(Scene_Action.Lock), label = "Locked", flags = for_node | ({.Checked} if node.is_locked else {})},
		{},
		{id = u32(Scene_Action.Go_To_Parent), label = "Go to the parent", icon = .Hierarchy, flags = for_child},
		{id = u32(Scene_Action.Copy_Name), label = "Copy name", icon = .Copy, flags = for_node},
		{id = u32(Scene_Action.Find), label = "Find", icon = .Search, shortcut = "Ctrl+F"},
	}
	picked, pressed_row := kit.list_menu(k, scene.table.body_id, scene.table.active_row_h_lp, selected_row, len(scene.shown), items[:])
	if pressed_row != ui.INDEX_NONE do scene.selected_id = scene.shown[pressed_row].id
	switch Scene_Action(picked) {
	case .None:
	case .Hide:
		node.is_hidden   = !node.is_hidden
		scene.rows_dirty = true
	case .Lock:         node.is_locked = !node.is_locked
	case .Go_To_Parent: scene_go_to(scene, scene_parent(scene, node_idx))
	case .Copy_Name:    _ = ui.clipboard_set(k.ui, base.text_buf_str(&node.name))
	case .Find:         kit.search_open(&scene.search)
	}
}
