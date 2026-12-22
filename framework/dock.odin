package framework

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"

// =================================================================================================
// Headless Docking Split Tree (Fixed Tables, Zero Recursion, Zero UI/RHI/App Coupling)
// =================================================================================================

DOCK_NODE_NIL           :: i32(0) // Reserved nil sentinel at nodes[0] (zero-init = valid nil)
DOCK_NODE_CAPACITY      :: 64     // Slot 0 reserved nil + 63 live splits/groups combined
DOCK_CHILDREN_MAX       :: 16
DOCK_TABS_PER_GROUP_MAX :: 32
DOCK_DEPTH_MAX          :: 8
DOCK_WORKSPACE_MAX      :: 16
DOCK_VIEW_CATALOG_MAX   :: 64
DOCK_SPLITTER_MAX       :: 64
DOCK_STRING_ARENA_BYTES :: 32 * 1024
DOCK_LAYOUT_VERSION     :: 1

Dock_Node_Kind :: enum u8 {
    None,
    Split,
    Group,
}

Dock_Axis :: enum u8 {
    Row = 0, // Left-to-right ("r")
    Col = 1, // Top-to-bottom ("c")
}

Dock_Node :: struct {
    kind:        Dock_Node_Kind,
    parent:      i32, // DOCK_NODE_NIL (0) for root
    weight:      f32, // Share relative to siblings

    // Split fields (kind == .Split)
    axis:        Dock_Axis,
    children:    [DOCK_CHILDREN_MAX]i32,
    child_count: int,

    // Group fields (kind == .Group)
    tabs:        [DOCK_TABS_PER_GROUP_MAX]string,
    tab_count:   int,
    active_tab:  int,

    // Solved physical-pixel bounds (written by dock_solve_rects)
    rect:        UI_Rect,
}

Dock_Splitter :: struct {
    split_node:     i32,
    left_child_pos: int, // Separates children[pos] and children[pos + 1]
    axis:           Dock_Axis,
    rect:           UI_Rect,
}

Dock_Tree :: struct {
    nodes:           [DOCK_NODE_CAPACITY]Dock_Node,
    root:            i32, // DOCK_NODE_NIL (0) = empty
    focused_group:   i32, // DOCK_NODE_NIL (0) = none
    maximized_group: i32, // DOCK_NODE_NIL (0) = none
    splitters:       [DOCK_SPLITTER_MAX]Dock_Splitter,
    splitter_count:  int,
}

Dock_View_Info :: struct {
    id:     string,
    title:  string,
    group:  string,
    is_doc: bool,

    // Set by the app at any time, shown on the tab
    badge_count: int,  // 0 = none
    modified:    bool, // Unsaved changes: a dot takes the place of the close button
}

Dock_Workspace :: struct {
    name: string,
    tree: Dock_Tree, // As loaded, never edited: `dock_reset_workspace` goes back to it
    live: Dock_Tree, // The user's layout while another workspace is shown (see `Dock_State.active_tree`)
}

Dock_Drop_Zone :: enum u8 {
    None,
    Tab_Insert,
    Center,
    Left,
    Right,
    Top,
    Bottom,
    Outer_Left,
    Outer_Right,
    Outer_Top,
    Outer_Bottom,
}

Dock_Drop_Target :: struct {
    zone:         Dock_Drop_Zone,
    target_group: i32,     // DOCK_NODE_NIL (0) for .None or .Outer_*
    insert_index: int,     // Slot index for .Tab_Insert
    preview_rect: UI_Rect, // Physical px overlay rect (or 3 px bar for .Tab_Insert)
}

Dock_Drag_State :: struct {
    active:          bool,
    src_group:       i32,
    src_tab:         int,
    view_id:         string,

    // Smooth idle-safe animation state for the drop preview rect & fade
    preview_rect:    UI_Rect,
    preview_alpha:   f32,
    preview_inited:  bool,
    last_zone:       Dock_Drop_Zone,

    // Slot held open in a tab strip while the tab would land there (DOCK_NODE_NIL = no slot)
    slot_group:      i32,
    slot_index:      int,
    slot_width_px:   f32, // Animated
}

Dock_State :: struct {
    views:               [DOCK_VIEW_CATALOG_MAX]Dock_View_Info,
    view_count:          int,

    templates:           [DOCK_WORKSPACE_MAX]Dock_Workspace,
    template_count:      int,

    active_workspace:    int,
    active_tree:         Dock_Tree, // Layout on screen; written back to its workspace's `live` on a switch
    active_tab_rects:    [DOCK_NODE_CAPACITY][DOCK_TABS_PER_GROUP_MAX]UI_Rect, // Stored once (not in templates!)
    drag:                     Dock_Drag_State,
    splitter_grab_px:         f32, // Cursor offset inside the splitter when it was grabbed (no jump on press)
    add_popup_group:          i32, // DOCK_NODE_NIL (0) = closed
    add_popup_anchor_px:      [2]f32,
    overflow_popup_group:     i32, // DOCK_NODE_NIL (0) = closed
    overflow_popup_anchor_px: [2]f32,
    pending_reveal_group:     i32, // DOCK_NODE_NIL (0) = none; auto-scrolls active tab into view on next frame

    // Startup arena for strings cloned out of parsed JSON (freed once on shutdown)
    string_mem:          []byte,
    string_arena:        mem.Arena,
}

// =================================================================================================
// Lifecycle & Non-Recursive JSON Loading
// =================================================================================================

dock_init :: proc(
    dock:            ^Dock_State,
    views_json:      []byte,
    workspaces_json: []byte,
    workspace_order: []string = nil,
) {
    assert(dock != nil)
    dock^ = {}
    dock.string_mem = make([]byte, DOCK_STRING_ARENA_BYTES)
    mem.arena_init(&dock.string_arena, dock.string_mem)
    str_alloc := mem.arena_allocator(&dock.string_arena)

    dock_load_views_json(dock, views_json, str_alloc)
    dock_load_workspaces_json(dock, workspaces_json, workspace_order, str_alloc)

    assert(dock.template_count > 0)
    for &workspace in dock.templates[:dock.template_count] {
        workspace.live = workspace.tree
    }
    dock_show_tree(dock, dock.templates[0].live)
}

dock_shutdown :: proc(dock: ^Dock_State) {
    assert(dock != nil)
    delete(dock.string_mem)
    dock.string_mem = nil
}

// Shows another workspace the way the user left it. Selecting the current one again changes nothing.
dock_select_workspace :: proc(dock: ^Dock_State, workspace_index: int) {
    assert(workspace_index >= 0 && workspace_index < dock.template_count)
    if workspace_index == dock.active_workspace do return
    dock.templates[dock.active_workspace].live = dock.active_tree
    dock.active_workspace = workspace_index
    dock_show_tree(dock, dock.templates[workspace_index].live)
}

// Puts the current workspace back to the layout it was loaded with.
dock_reset_workspace :: proc(dock: ^Dock_State) {
    dock_show_tree(dock, dock.templates[dock.active_workspace].tree)
}

@(private = "file")
dock_show_tree :: proc(dock: ^Dock_State, tree: Dock_Tree) {
    dock.active_tree          = tree
    dock.active_tab_rects     = {}
    dock.drag                 = {}
    dock.add_popup_group      = DOCK_NODE_NIL
    dock.overflow_popup_group = DOCK_NODE_NIL
    dock.pending_reveal_group = DOCK_NODE_NIL
}

@(require_results)
dock_valid_node :: proc(node_idx: i32) -> bool {
    return node_idx > DOCK_NODE_NIL && int(node_idx) < DOCK_NODE_CAPACITY
}

@(require_results)
dock_find_view :: proc(dock: ^Dock_State, view_id: string) -> ^Dock_View_Info {
    for i in 0 ..< dock.view_count {
        if dock.views[i].id == view_id {
            return &dock.views[i]
        }
    }
    return nil
}

@(private = "file")
dock_alloc_node :: proc(tree: ^Dock_Tree, node: Dock_Node) -> i32 {
    for node_idx := i32(1); int(node_idx) < DOCK_NODE_CAPACITY; node_idx += 1 {
        if tree.nodes[node_idx].kind == .None {
            tree.nodes[node_idx] = node
            return node_idx
        }
    }
    panic("DOCK_NODE_CAPACITY exceeded")
}

@(private = "file")
dock_json_number :: proc(val: json.Value, fallback: f32) -> f32 {
    #partial switch v in val {
    case json.Float:   return f32(v)
    case json.Integer: return f32(v)
    }
    return fallback
}

@(private = "file")
dock_load_views_json :: proc(dock: ^Dock_State, raw_json: []byte, str_alloc: mem.Allocator) {
    parsed, err := json.parse(raw_json, allocator = context.temp_allocator)
    assert(err == .None, "failed to parse views.json")

    root_obj := parsed.(json.Object)
    views_arr := root_obj["views"].(json.Array)

    for item in views_arr {
        assert(dock.view_count < DOCK_VIEW_CATALOG_MAX, "DOCK_VIEW_CATALOG_MAX exceeded")
        obj := item.(json.Object)

        id_str    := obj["id"].(json.String)
        title_str := obj["title"].(json.String)
        group_str := obj["group"].(json.String)
        is_doc    := obj["doc"].(json.Boolean)

        dock.views[dock.view_count] = Dock_View_Info{
            id     = strings.clone(id_str, str_alloc),
            title  = strings.clone(title_str, str_alloc),
            group  = strings.clone(group_str, str_alloc),
            is_doc = bool(is_doc),
        }
        dock.view_count += 1
    }
}

// Reads one workspace tree. `ok` is false for anything that is not a usable tree: a saved layout is a
// file on the user's disk, so it can be old, cut short or edited by hand. `skip_unknown_views` drops
// tabs of views this version no longer has; without it such an id is an error (a typo in our own JSON).
@(private = "file", require_results)
dock_parse_tree_non_recursive :: proc(dock: ^Dock_State, root_obj: json.Object, skip_unknown_views: bool) -> (tree: Dock_Tree, ok: bool) {
    Parse_Frame :: struct {
        obj:        json.Object,
        parent_idx: i32,
        depth:      int,
    }

    stack: [DOCK_NODE_CAPACITY]Parse_Frame
    stack_count := 1
    stack[0] = Parse_Frame{ obj = root_obj, parent_idx = DOCK_NODE_NIL, depth = 0 }

    for stack_count > 0 {
        stack_count -= 1
        frame := stack[stack_count]
        if frame.depth > DOCK_DEPTH_MAX || dock_free_slot_count(&tree) == 0 do return {}, false

        kind_str := frame.obj["t"].(json.String) or_return
        weight   := dock_json_number(frame.obj["w"], 1.0)
        if !(weight >= 0.01 && weight <= 1e6) do weight = 1.0 // Also catches NaN

        node := Dock_Node{ parent = frame.parent_idx, weight = weight }
        switch kind_str {
        case "s":
            dir_str  := frame.obj["d"].(json.String) or_return
            node.kind = .Split
            node.axis = .Row if dir_str == "r" else .Col

        case "g":
            tabs_arr    := frame.obj["tabs"].(json.Array) or_return
            active_id, _ := frame.obj["on"].(json.String)
            if len(tabs_arr) > DOCK_TABS_PER_GROUP_MAX do return {}, false

            node.kind = .Group
            for tab_val in tabs_arr {
                tab_str := tab_val.(json.String) or_return
                view    := dock_find_view(dock, tab_str)
                if view == nil {
                    if skip_unknown_views do continue
                    return {}, false
                }
                if tab_str == active_id do node.active_tab = node.tab_count
                node.tabs[node.tab_count] = view.id
                node.tab_count += 1
            }

        case:
            return {}, false
        }

        node_idx := dock_alloc_node(&tree, node)
        if node.kind == .Split {
            // Push children onto LIFO stack in reverse order so they attach left-to-right / top-to-bottom.
            kids := frame.obj["k"].(json.Array) or_return
            if len(kids) > DOCK_CHILDREN_MAX || stack_count + len(kids) > len(stack) do return {}, false
            #reverse for kid in kids {
                stack[stack_count] = Parse_Frame{
                    obj        = kid.(json.Object) or_return,
                    parent_idx = node_idx,
                    depth      = frame.depth + 1,
                }
                stack_count += 1
            }
        } else if tree.focused_group == DOCK_NODE_NIL && node.tab_count > 0 {
            tree.focused_group = node_idx
        }

        if frame.parent_idx == DOCK_NODE_NIL {
            tree.root = node_idx
        } else {
            parent := &tree.nodes[frame.parent_idx]
            parent.children[parent.child_count] = node_idx
            parent.child_count += 1
        }
    }

    if dock_total_tab_count(&tree) == 0 do return {}, false
    dock_prune_and_tidy(&tree)
    return tree, dock_validate(&tree)
}

@(private = "file")
dock_add_template :: proc(dock: ^Dock_State, name: string, value: json.Value, str_alloc: mem.Allocator) {
    assert(dock.template_count < DOCK_WORKSPACE_MAX, "DOCK_WORKSPACE_MAX exceeded")
    tree, ok := dock_parse_tree_non_recursive(dock, value.(json.Object), skip_unknown_views = false)
    assert(ok, "invalid workspace tree in workspaces.json")
    dock.templates[dock.template_count] = Dock_Workspace{ name = strings.clone(name, str_alloc), tree = tree }
    dock.template_count += 1
}

@(private = "file")
dock_load_workspaces_json :: proc(
    dock:            ^Dock_State,
    raw_json:        []byte,
    workspace_order: []string,
    str_alloc:       mem.Allocator,
) {
    parsed, err := json.parse(raw_json, allocator = context.temp_allocator)
    assert(err == .None, "failed to parse workspaces.json")

    root_obj := parsed.(json.Object)
    ws_map   := root_obj["workspaces"].(json.Object)

    // Load any explicitly ordered workspaces first, then any remaining entries in the JSON map.
    for name in workspace_order {
        if ws_val, ok := ws_map[name]; ok do dock_add_template(dock, name, ws_val, str_alloc)
    }
    for name, ws_val in ws_map {
        already_loaded := false
        for ti in 0 ..< dock.template_count {
            if dock.templates[ti].name == name {
                already_loaded = true
                break
            }
        }
        if already_loaded do continue
        dock_add_template(dock, name, ws_val, str_alloc)
    }
}

// =================================================================================================
// Saved Layouts (the user's version of every workspace, in the same node format as workspaces.json)
// =================================================================================================

// Writes every workspace as the user left it. Goes to `allocator`; the caller stores it.
@(require_results)
dock_layout_to_json :: proc(dock: ^Dock_State, allocator := context.temp_allocator) -> string {
    assert(dock != nil && dock.template_count > 0)
    out := strings.builder_make(allocator)
    fmt.sbprintf(&out, "{{\n \"version\": %d,\n \"active\": %q,\n \"workspaces\": {{", DOCK_LAYOUT_VERSION, dock.templates[dock.active_workspace].name)

    for &workspace, ws_idx in dock.templates[:dock.template_count] {
        tree := &dock.active_tree if ws_idx == dock.active_workspace else &workspace.live
        if ws_idx > 0 do strings.write_byte(&out, ',')
        fmt.sbprintf(&out, "\n  %q: ", workspace.name)

        // Depth-first with an explicit stack: `next_child` is how far each open split has got.
        Write_Frame :: struct { node: i32, next_child: int }
        stack: [DOCK_DEPTH_MAX + 2]Write_Frame
        stack_count := 1
        stack[0] = { node = tree.root }
        for stack_count > 0 {
            frame := &stack[stack_count - 1]
            node  := &tree.nodes[frame.node]
            if node.kind == .Group {
                fmt.sbprintf(&out, "{{\"t\":\"g\",\"w\":%.5f,\"on\":%q,\"tabs\":[", node.weight, node.tabs[node.active_tab])
                for tab_id, tab_idx in node.tabs[:node.tab_count] {
                    if tab_idx > 0 do strings.write_byte(&out, ',')
                    fmt.sbprintf(&out, "%q", tab_id)
                }
                strings.write_string(&out, "]}")
                stack_count -= 1
                continue
            }
            if frame.next_child == 0 {
                fmt.sbprintf(&out, "{{\"t\":\"s\",\"d\":%q,\"w\":%.5f,\"k\":[", "r" if node.axis == .Row else "c", node.weight)
            }
            if frame.next_child == node.child_count {
                strings.write_string(&out, "]}")
                stack_count -= 1
                continue
            }
            if frame.next_child > 0 do strings.write_byte(&out, ',')
            child := node.children[frame.next_child]
            frame.next_child += 1
            assert(stack_count < len(stack), "dock tree deeper than DOCK_DEPTH_MAX")
            stack[stack_count] = { node = child }
            stack_count += 1
        }
    }
    strings.write_string(&out, "\n }\n}\n")
    return strings.to_string(out)
}

// Restores what dock_layout_to_json wrote. A workspace that is missing or damaged in the file keeps its
// built-in layout; `ok` is false when the file as a whole is not a layout, and then nothing changes.
dock_layout_from_json :: proc(dock: ^Dock_State, raw_json: []byte) -> (ok: bool) {
    assert(dock != nil && dock.template_count > 0)
    parsed, err := json.parse(raw_json, allocator = context.temp_allocator)
    if err != .None do return false

    root_obj := parsed.(json.Object) or_return
    if int(dock_json_number(root_obj["version"], 0)) != DOCK_LAYOUT_VERSION do return false
    ws_map := root_obj["workspaces"].(json.Object) or_return

    for &workspace in dock.templates[:dock.template_count] {
        ws_obj, is_obj := ws_map[workspace.name].(json.Object)
        if !is_obj do continue
        if tree, tree_ok := dock_parse_tree_non_recursive(dock, ws_obj, skip_unknown_views = true); tree_ok do workspace.live = tree
    }
    if active_name, has_active := root_obj["active"].(json.String); has_active {
        for &workspace, ws_idx in dock.templates[:dock.template_count] {
            if workspace.name == active_name do dock.active_workspace = ws_idx
        }
    }
    dock_show_tree(dock, dock.templates[dock.active_workspace].live)
    return true
}

// =================================================================================================
// Non-Recursive Rect Solver (Explicit Bounded Stack)
// =================================================================================================

dock_solve_rects :: proc(tree: ^Dock_Tree, bounds: UI_Rect, gap_px: f32) {
    assert(tree != nil)
    tree.splitter_count = 0
    if tree.root == DOCK_NODE_NIL do return

    // Clear all rects so inactive/hidden groups don't keep stale geometry.
    for &n in tree.nodes {
        n.rect = {}
    }

    if dock_valid_node(tree.maximized_group) && tree.nodes[tree.maximized_group].kind == .Group {
        tree.nodes[tree.maximized_group].rect = bounds
        return
    }

    tree.nodes[tree.root].rect = bounds

    stack: [DOCK_NODE_CAPACITY]i32
    stack_count := 1
    stack[0] = tree.root

    for stack_count > 0 {
        stack_count -= 1
        node_idx := stack[stack_count]
        node     := &tree.nodes[node_idx]
        if node.kind != .Split || node.child_count == 0 do continue

        total_weight: f32 = 0
        for ci in 0 ..< node.child_count {
            total_weight += max(tree.nodes[node.children[ci]].weight, 0.01)
        }

        total_gaps_px := gap_px * f32(max(node.child_count - 1, 0))
        available_px  := max((node.rect.width_px if node.axis == .Row else node.rect.height_px) - total_gaps_px, 0)
        cursor_px     := node.rect.x_px if node.axis == .Row else node.rect.y_px

        for ci in 0 ..< node.child_count {
            child_idx := node.children[ci]
            child     := &tree.nodes[child_idx]

            // Last child snaps to the exact trailing edge to prevent 1 px rounding gaps.
            span_px: f32
            if ci == node.child_count - 1 {
                end_px  := (node.rect.x_px + node.rect.width_px) if node.axis == .Row else (node.rect.y_px + node.rect.height_px)
                span_px  = max(end_px - cursor_px, 0)
            } else {
                span_px = math.round(available_px * (max(child.weight, 0.01) / total_weight))
            }

            if node.axis == .Row {
                child.rect = UI_Rect{
                    x_px      = cursor_px,
                    y_px      = node.rect.y_px,
                    width_px  = span_px,
                    height_px = node.rect.height_px,
                }
            } else {
                child.rect = UI_Rect{
                    x_px      = node.rect.x_px,
                    y_px      = cursor_px,
                    width_px  = node.rect.width_px,
                    height_px = span_px,
                }
            }

            // Record splitter rect in the gap between child[ci] and child[ci + 1].
            if ci < node.child_count - 1 && tree.splitter_count < DOCK_SPLITTER_MAX {
                sp_rect: UI_Rect
                if node.axis == .Row {
                    sp_rect = { cursor_px + span_px, node.rect.y_px, gap_px, node.rect.height_px }
                } else {
                    sp_rect = { node.rect.x_px, cursor_px + span_px, node.rect.width_px, gap_px }
                }
                tree.splitters[tree.splitter_count] = Dock_Splitter{
                    split_node     = node_idx,
                    left_child_pos = ci,
                    axis           = node.axis,
                    rect           = sp_rect,
                }
                tree.splitter_count += 1
            }

            cursor_px += span_px + gap_px

            if child.kind == .Split {
                assert(stack_count < DOCK_NODE_CAPACITY)
                stack[stack_count] = child_idx
                stack_count += 1
            }
        }
    }
}

// =================================================================================================
// Tree Queries, Mutations (Resize / Close / Maximize), Non-Recursive Prune+Tidy, & Invariants
// =================================================================================================

@(require_results)
dock_group_count :: proc(tree: ^Dock_Tree) -> int {
    assert(tree != nil)
    count := 0
    for n in tree.nodes {
        if n.kind == .Group do count += 1
    }
    return count
}

@(require_results)
dock_total_tab_count :: proc(tree: ^Dock_Tree) -> int {
    assert(tree != nil)
    count := 0
    for n in tree.nodes {
        if n.kind == .Group do count += n.tab_count
    }
    return count
}

@(private = "file")
dock_first_group :: proc(tree: ^Dock_Tree) -> i32 {
    for node_idx := i32(1); int(node_idx) < DOCK_NODE_CAPACITY; node_idx += 1 {
        if tree.nodes[node_idx].kind == .Group do return node_idx
    }
    return DOCK_NODE_NIL
}

@(private = "file")
dock_remove_child_from_parent :: proc(tree: ^Dock_Tree, parent_idx: i32, child_idx: i32) {
    if parent_idx == DOCK_NODE_NIL do return
    parent := &tree.nodes[parent_idx]
    assert(parent.kind == .Split)

    pos := -1
    for ci in 0 ..< parent.child_count {
        if parent.children[ci] == child_idx {
            pos = ci
            break
        }
    }
    if pos < 0 do return

    for ci := pos; ci < parent.child_count - 1; ci += 1 {
        parent.children[ci] = parent.children[ci + 1]
    }
    parent.child_count -= 1
    parent.children[parent.child_count] = 0
}

// Moves splitter `splitter_idx` directly to `cursor_axis_px` (X for .Row, Y for .Col), preserving
// the sum of the two adjacent siblings' weights so other siblings stay stationary.
@(require_results)
dock_resize_splitter_to_cursor :: proc(
    tree:           ^Dock_Tree,
    splitter_idx:   int,
    cursor_axis_px: f32,
    gap_px:         f32,
    min_pane_px:    f32,
) -> bool {
    assert(tree != nil)
    if splitter_idx < 0 || splitter_idx >= tree.splitter_count do return false

    sp    := tree.splitters[splitter_idx]
    split := &tree.nodes[sp.split_node]
    if split.kind != .Split || sp.left_child_pos < 0 || sp.left_child_pos + 1 >= split.child_count {
        return false
    }

    a := &tree.nodes[split.children[sp.left_child_pos]]
    b := &tree.nodes[split.children[sp.left_child_pos + 1]]

    pair_start_px := a.rect.x_px if sp.axis == .Row else a.rect.y_px
    a_px          := a.rect.width_px if sp.axis == .Row else a.rect.height_px
    b_px          := b.rect.width_px if sp.axis == .Row else b.rect.height_px
    pair_px       := a_px + b_px
    if pair_px <= 1.0 do return false

    pair_weight := max(a.weight, 0.01) + max(b.weight, 0.01)
    min_px      := min(min_pane_px, pair_px * 0.5)
    desired_px  := cursor_axis_px - pair_start_px - gap_px * 0.5
    new_a_px    := clamp(desired_px, min_px, pair_px - min_px)
    new_b_px    := pair_px - new_a_px

    new_a_weight := max(pair_weight * (new_a_px / pair_px), 0.01)
    new_b_weight := max(pair_weight * (new_b_px / pair_px), 0.01)
    if math.abs(new_a_weight - a.weight) < 1e-4 && math.abs(new_b_weight - b.weight) < 1e-4 {
        return false
    }

    a.weight = new_a_weight
    b.weight = new_b_weight
    return true
}

// Gives the two panes beside a splitter the same size.
dock_equalize_splitter :: proc(tree: ^Dock_Tree, splitter_idx: int) {
    assert(tree != nil && splitter_idx >= 0 && splitter_idx < tree.splitter_count)
    sp    := tree.splitters[splitter_idx]
    split := &tree.nodes[sp.split_node]
    a     := &tree.nodes[split.children[sp.left_child_pos]]
    b     := &tree.nodes[split.children[sp.left_child_pos + 1]]
    a.weight = (a.weight + b.weight) * 0.5
    b.weight = a.weight
}

dock_toggle_maximize :: proc(tree: ^Dock_Tree, group_idx: i32) {
    assert(tree != nil)
    if tree.maximized_group == group_idx {
        tree.maximized_group = DOCK_NODE_NIL
        return
    }
    if dock_valid_node(group_idx) && tree.nodes[group_idx].kind == .Group {
        tree.maximized_group = group_idx
        tree.focused_group   = group_idx
    }
}

// Closes one tab and prunes/tidies the tree. Refuses to close the last remaining tab in the tree.
@(require_results)
dock_close_tab :: proc(tree: ^Dock_Tree, group_idx: i32, tab_idx: int) -> bool {
    assert(tree != nil)
    if !dock_valid_node(group_idx) do return false
    group := &tree.nodes[group_idx]
    if group.kind != .Group || tab_idx < 0 || tab_idx >= group.tab_count do return false
    if dock_total_tab_count(tree) <= 1 do return false

    for ti := tab_idx; ti < group.tab_count - 1; ti += 1 {
        group.tabs[ti] = group.tabs[ti + 1]
    }
    group.tab_count -= 1
    group.tabs[group.tab_count] = ""

    if group.tab_count > 0 {
        if tab_idx < group.active_tab {
            group.active_tab -= 1
        }
        group.active_tab = clamp(group.active_tab, 0, group.tab_count - 1)
    } else {
        group.active_tab = 0
        dock_prune_and_tidy(tree)
    }

    assert(dock_validate(tree), "dock tree invariant violated after dock_close_tab")
    return true
}

// Non-recursive fixed-point prune & tidy:
// 1. Drops empty groups and empty splits.
// 2. Lifts 1-child splits (preserving weight).
// 3. Flattens same-axis nested splits (rescaling child weights to preserve exact pixel shares).
dock_prune_and_tidy :: proc(tree: ^Dock_Tree) {
    assert(tree != nil)

    for _ in 0 ..< DOCK_NODE_CAPACITY {
        changed := false

        for node_idx := i32(1); int(node_idx) < DOCK_NODE_CAPACITY; node_idx += 1 {
            idx := node_idx
            n   := &tree.nodes[node_idx]
            if n.kind == .None do continue

            // 1. Empty group or empty split -> remove from parent and free slot.
            if (n.kind == .Group && n.tab_count == 0) || (n.kind == .Split && n.child_count == 0) {
                parent_idx := n.parent
                dock_remove_child_from_parent(tree, parent_idx, idx)
                if tree.root == idx do tree.root = DOCK_NODE_NIL
                n^      = {}
                changed = true
                continue
            }

            // 2. 1-child split -> replace split with its sole child, keeping split's weight.
            if n.kind == .Split && n.child_count == 1 {
                only_idx   := n.children[0]
                parent_idx := n.parent
                tree.nodes[only_idx].parent = parent_idx
                tree.nodes[only_idx].weight = n.weight

                if parent_idx == DOCK_NODE_NIL {
                    tree.root = only_idx
                } else {
                    parent := &tree.nodes[parent_idx]
                    for ci in 0 ..< parent.child_count {
                        if parent.children[ci] == idx {
                            parent.children[ci] = only_idx
                            break
                        }
                    }
                }
                n^      = {}
                changed = true
                continue
            }

            // 3. Same-axis nested split -> splice children directly into parent split.
            if n.kind == .Split && n.parent != DOCK_NODE_NIL {
                parent_idx := n.parent
                parent     := &tree.nodes[parent_idx]
                if parent.kind == .Split && parent.axis == n.axis &&
                   parent.child_count - 1 + n.child_count <= DOCK_CHILDREN_MAX {
                    pos := -1
                    for ci in 0 ..< parent.child_count {
                        if parent.children[ci] == idx {
                            pos = ci
                            break
                        }
                    }
                    if pos >= 0 {
                        // Rescale spliced children so their combined share equals `n.weight`.
                        sub_weight_sum: f32 = 0
                        for ci in 0 ..< n.child_count {
                            sub_weight_sum += max(tree.nodes[n.children[ci]].weight, 0.01)
                        }
                        scale := n.weight / max(sub_weight_sum, 0.01)

                        shift := n.child_count - 1
                        for ci := parent.child_count - 1; ci > pos; ci -= 1 {
                            parent.children[ci + shift] = parent.children[ci]
                        }
                        for ci in 0 ..< n.child_count {
                            child_idx := n.children[ci]
                            parent.children[pos + ci]    = child_idx
                            tree.nodes[child_idx].parent = parent_idx
                            tree.nodes[child_idx].weight = max(tree.nodes[child_idx].weight * scale, 0.01)
                        }
                        parent.child_count += shift
                        n^      = {}
                        changed = true
                        continue
                    }
                }
            }
        }

        if !changed do break
    }

    // Repair focused / maximized pointers if their target group was pruned.
    if tree.maximized_group != DOCK_NODE_NIL {
        if !dock_valid_node(tree.maximized_group) || tree.nodes[tree.maximized_group].kind != .Group {
            tree.maximized_group = DOCK_NODE_NIL
        }
    }
    if !dock_valid_node(tree.focused_group) || tree.nodes[tree.focused_group].kind != .Group {
        tree.focused_group = dock_first_group(tree)
    }
}

// Non-recursive structural invariant checker (reused by M3.4 200-random-moves verification).
@(require_results)
dock_validate :: proc(tree: ^Dock_Tree) -> bool {
    assert(tree != nil)
    if tree.nodes[DOCK_NODE_NIL].kind != .None do return false
    if !dock_valid_node(tree.root) do return false
    if tree.nodes[tree.root].kind == .None || tree.nodes[tree.root].parent != DOCK_NODE_NIL do return false

    live_count := 0
    for node_idx := i32(1); int(node_idx) < DOCK_NODE_CAPACITY; node_idx += 1 {
        if tree.nodes[node_idx].kind != .None do live_count += 1
    }

    Visit :: struct {
        idx:   i32,
        depth: int,
    }
    visited: [DOCK_NODE_CAPACITY]bool
    stack:   [DOCK_NODE_CAPACITY]Visit
    stack_count := 1
    stack[0] = Visit{ idx = tree.root, depth = 0 }
    reached_count := 0

    for stack_count > 0 {
        stack_count -= 1
        v := stack[stack_count]
        if v.depth > DOCK_DEPTH_MAX do return false
        if !dock_valid_node(v.idx) do return false
        if visited[v.idx] do return false // Cycle!
        visited[v.idx] = true
        reached_count += 1

        n := &tree.nodes[v.idx]
        if n.weight <= 0 do return false

        switch n.kind {
        case .None:
            return false
        case .Group:
            if n.tab_count < 1 || n.tab_count > DOCK_TABS_PER_GROUP_MAX do return false
            if n.active_tab < 0 || n.active_tab >= n.tab_count do return false
        case .Split:
            if n.child_count < 2 || n.child_count > DOCK_CHILDREN_MAX do return false
            for ci in 0 ..< n.child_count {
                c_idx := n.children[ci]
                if !dock_valid_node(c_idx) do return false
                child := &tree.nodes[c_idx]
                if child.parent != v.idx do return false
                if child.kind == .Split && child.axis == n.axis &&
                   n.child_count - 1 + child.child_count <= DOCK_CHILDREN_MAX {
                    return false // Unflattened same-axis split
                }
                assert(stack_count < DOCK_NODE_CAPACITY)
                stack[stack_count] = Visit{ idx = c_idx, depth = v.depth + 1 }
                stack_count += 1
            }
        }
    }

    if reached_count != live_count do return false // Orphan nodes left behind
    if !dock_valid_node(tree.focused_group) || tree.nodes[tree.focused_group].kind != .Group do return false
    if tree.maximized_group != DOCK_NODE_NIL && (!dock_valid_node(tree.maximized_group) || tree.nodes[tree.maximized_group].kind != .Group) do return false
    return true
}

// =================================================================================================
// Tab Drag-and-Drop: Hit-Testing (`dock_hit_test_drop`) & Placement (`dock_place`)
// =================================================================================================

@(private = "file")
dock_free_slot_count :: proc(tree: ^Dock_Tree) -> int {
    free_count := 0
    for node_idx := i32(1); int(node_idx) < DOCK_NODE_CAPACITY; node_idx += 1 {
        if tree.nodes[node_idx].kind == .None do free_count += 1
    }
    return free_count
}

@(private = "file")
dock_node_depth :: proc(tree: ^Dock_Tree, idx: i32) -> int {
    depth := 0
    cur   := idx
    for _ in 0 ..< DOCK_NODE_CAPACITY {
        if !dock_valid_node(cur) do break
        parent := tree.nodes[cur].parent
        if parent == DOCK_NODE_NIL do break
        depth += 1
        cur = parent
    }
    return depth
}

@(private = "file")
dock_tree_max_depth :: proc(tree: ^Dock_Tree) -> int {
    if tree.root == DOCK_NODE_NIL do return 0
    Visit :: struct {
        idx:   i32,
        depth: int,
    }
    stack: [DOCK_NODE_CAPACITY]Visit
    stack_count := 1
    stack[0] = Visit{ idx = tree.root, depth = 0 }
    max_depth := 0

    for stack_count > 0 {
        stack_count -= 1
        v := stack[stack_count]
        if v.depth > max_depth do max_depth = v.depth
        n := &tree.nodes[v.idx]
        if n.kind == .Split {
            for ci in 0 ..< n.child_count {
                assert(stack_count < DOCK_NODE_CAPACITY)
                stack[stack_count] = Visit{ idx = n.children[ci], depth = v.depth + 1 }
                stack_count += 1
            }
        }
    }
    return max_depth
}

@(private = "file")
dock_detach_tab :: proc(tree: ^Dock_Tree, group_idx: i32, tab_idx: int) -> string {
    group   := &tree.nodes[group_idx]
    view_id := group.tabs[tab_idx]
    for ti := tab_idx; ti < group.tab_count - 1; ti += 1 {
        group.tabs[ti] = group.tabs[ti + 1]
    }
    group.tab_count -= 1
    group.tabs[group.tab_count] = ""
    if group.tab_count > 0 {
        if tab_idx < group.active_tab {
            group.active_tab -= 1
        }
        group.active_tab = clamp(group.active_tab, 0, group.tab_count - 1)
    } else {
        group.active_tab = 0
    }
    return view_id
}

DOCK_STRIP_H_PX     :: f32(30.0)  // Tab strip on top of every pane
DOCK_GUIDE_CELL_PX  :: f32(32.0)
DOCK_GUIDE_GAP_PX   :: f32(4.0)
DOCK_GUIDE_REACH_PX :: f32(120.0) // An outer cell shows once the mouse is this close to its window edge

DOCK_PANE_ZONES  :: [5]Dock_Drop_Zone{ .Center, .Left, .Right, .Top, .Bottom }
DOCK_OUTER_ZONES :: [4]Dock_Drop_Zone{ .Outer_Left, .Outer_Right, .Outer_Top, .Outer_Bottom }

// Cell of the drop guide: a cross in the middle of a pane, or one cell at each edge of the workspace.
// Used for drawing and for hit testing. An empty rect means the cell is not offered.
@(require_results)
dock_guide_cell_rect :: proc(area: UI_Rect, zone: Dock_Drop_Zone, scale: f32) -> UI_Rect {
    cell_px  := DOCK_GUIDE_CELL_PX * scale
    step_px  := cell_px + DOCK_GUIDE_GAP_PX * scale
    strip_px := DOCK_STRIP_H_PX * scale
    inset_px := 8.0 * scale
    center   := [2]f32{ area.x_px + area.width_px * 0.5, area.y_px + area.height_px * 0.5 }
    if zone <= .Bottom do center.y += strip_px * 0.5

    switch zone {
    case .None, .Tab_Insert: return {}
    case .Center:
    case .Left:         center.x -= step_px
    case .Right:        center.x += step_px
    case .Top:          center.y -= step_px
    case .Bottom:       center.y += step_px
    case .Outer_Left:   center.x  = area.x_px + inset_px + cell_px * 0.5
    case .Outer_Right:  center.x  = area.x_px + area.width_px - inset_px - cell_px * 0.5
    case .Outer_Top:    center.y  = area.y_px + strip_px + inset_px + cell_px * 0.5 // Below the tabs, never over them
    case .Outer_Bottom: center.y  = area.y_px + area.height_px - inset_px - cell_px * 0.5
    }
    if zone <= .Bottom {
        need_px := step_px * 3 + inset_px
        if area.width_px < need_px || area.height_px - strip_px < need_px do return {} // Small pane: its edges still work
    }
    return { math.round(center.x - cell_px * 0.5), math.round(center.y - cell_px * 0.5), cell_px, cell_px }
}

@(require_results)
dock_outer_cell_in_reach :: proc(bounds: UI_Rect, zone: Dock_Drop_Zone, cursor_px: [2]f32, scale: f32) -> bool {
    reach_px := DOCK_GUIDE_REACH_PX * scale
    #partial switch zone {
    case .Outer_Left:   return cursor_px.x < bounds.x_px + reach_px
    case .Outer_Right:  return cursor_px.x > bounds.x_px + bounds.width_px - reach_px
    case .Outer_Top:    return cursor_px.y < bounds.y_px + reach_px
    case .Outer_Bottom: return cursor_px.y > bounds.y_px + bounds.height_px - reach_px
    }
    return false
}

@(private = "file")
dock_zone_preview_rect :: proc(bounds: UI_Rect, r: UI_Rect, zone: Dock_Drop_Zone) -> UI_Rect {
    #partial switch zone {
    case .Center:       return r
    case .Left:         return { r.x_px, r.y_px, r.width_px * 0.5, r.height_px }
    case .Right:        return { r.x_px + r.width_px * 0.5, r.y_px, r.width_px * 0.5, r.height_px }
    case .Top:          return { r.x_px, r.y_px, r.width_px, r.height_px * 0.5 }
    case .Bottom:       return { r.x_px, r.y_px + r.height_px * 0.5, r.width_px, r.height_px * 0.5 }
    case .Outer_Left:   return { bounds.x_px, bounds.y_px, bounds.width_px * 0.25, bounds.height_px }
    case .Outer_Right:  return { bounds.x_px + bounds.width_px * 0.75, bounds.y_px, bounds.width_px * 0.25, bounds.height_px }
    case .Outer_Top:    return { bounds.x_px, bounds.y_px, bounds.width_px, bounds.height_px * 0.25 }
    case .Outer_Bottom: return { bounds.x_px, bounds.y_px + bounds.height_px * 0.75, bounds.width_px, bounds.height_px * 0.25 }
    }
    return {}
}

// Finds the group under `cursor_px`, snapping cleanly across `gap_tol_px` splitter gaps so the
// drop preview never flickers when crossing between adjacent panes.
@(require_results)
dock_find_group_at :: proc(tree: ^Dock_Tree, cursor_px: [2]f32, gap_tol_px: f32) -> i32 {
    for node_idx := i32(1); int(node_idx) < DOCK_NODE_CAPACITY; node_idx += 1 {
        g := &tree.nodes[node_idx]
        if g.kind != .Group || g.rect.width_px <= 0 || g.rect.height_px <= 0 do continue
        if ui_rect_contains(g.rect, cursor_px) do return node_idx
    }

    best_idx: i32 = DOCK_NODE_NIL
    best_dist_sq: f32 = 1e30
    for node_idx := i32(1); int(node_idx) < DOCK_NODE_CAPACITY; node_idx += 1 {
        g := &tree.nodes[node_idx]
        if g.kind != .Group || g.rect.width_px <= 0 || g.rect.height_px <= 0 do continue
        expanded := UI_Rect{
            g.rect.x_px - gap_tol_px,
            g.rect.y_px - gap_tol_px,
            g.rect.width_px + gap_tol_px * 2,
            g.rect.height_px + gap_tol_px * 2,
        }
        if !ui_rect_contains(expanded, cursor_px) do continue

        cx := clamp(cursor_px.x, g.rect.x_px, g.rect.x_px + g.rect.width_px)
        cy := clamp(cursor_px.y, g.rect.y_px, g.rect.y_px + g.rect.height_px)
        dx := cursor_px.x - cx
        dy := cursor_px.y - cy
        d2 := dx * dx + dy * dy
        if d2 < best_dist_sq {
            best_dist_sq = d2
            best_idx     = node_idx
        }
    }
    return best_idx
}

// Determines which drop zone `cursor_px` is over (centered outer-edge pills, tab-strip reorder,
// or clamped pane-body split/center bands) and returns its physical-pixel preview rect.
@(require_results)
dock_hit_test_drop :: proc(
    dock:          ^Dock_State,
    bounds:        UI_Rect,
    cursor_px:     [2]f32,
    src_group:     i32,
    src_tab:       int,
    src_tab_count: int,
    gap_phys_px:   f32,
    scale:         f32,
) -> Dock_Drop_Target {
    assert(dock != nil)
    tree := &dock.active_tree
    if !ui_rect_contains(bounds, cursor_px) do return {}

    // 1. Guide cells at the edges of the workspace.
    can_outer := tree.maximized_group == DOCK_NODE_NIL && (dock_group_count(tree) > 1 || src_tab_count > 1)
    if can_outer && bounds.width_px > 0 && bounds.height_px > 0 {
        for oz in DOCK_OUTER_ZONES {
            if ui_rect_contains(dock_guide_cell_rect(bounds, oz, scale), cursor_px) {
                return Dock_Drop_Target{
                    zone         = oz,
                    target_group = DOCK_NODE_NIL,
                    preview_rect = dock_zone_preview_rect(bounds, {}, oz),
                }
            }
        }
    }

    hovered_group := dock_find_group_at(tree, cursor_px, gap_phys_px * 0.75)
    if hovered_group == DOCK_NODE_NIL do return {}
    g := &tree.nodes[hovered_group]
    r := g.rect

    // 2. Tab strip hit-test (same-pane reorder AND cross-pane exact-slot insert).
    strip_h := DOCK_STRIP_H_PX * scale
    if cursor_px.y < r.y_px + strip_h {
        tab_rects  := &dock.active_tab_rects[hovered_group]
        insert_idx := g.tab_count
        for ti in 0 ..< g.tab_count {
            tr := tab_rects[ti]
            if tr.width_px <= 0 do continue
            mid_x := tr.x_px + tr.width_px * 0.5
            if cursor_px.x < mid_x {
                insert_idx = ti
                break
            }
        }

        // Dropping a tab right back into its own current slot is a no-op.
        if hovered_group == src_group && (insert_idx == src_tab || insert_idx == src_tab + 1) {
            return {}
        }

        bar_x := r.x_px + 6.0 * scale
        if insert_idx < g.tab_count && tab_rects[insert_idx].width_px > 0 {
            bar_x = tab_rects[insert_idx].x_px
        } else if g.tab_count > 0 && tab_rects[g.tab_count - 1].width_px > 0 {
            last := tab_rects[g.tab_count - 1]
            bar_x = last.x_px + last.width_px
        }

        bar_w := max(3.0 * scale, 2.0)
        return Dock_Drop_Target{
            zone         = .Tab_Insert,
            target_group = hovered_group,
            insert_index = insert_idx,
            preview_rect = { bar_x - bar_w * 0.5, r.y_px + 4.0 * scale, bar_w, strip_h - 8.0 * scale },
        }
    }

    // Cannot split or join a single-tab group onto itself.
    if hovered_group == src_group && src_tab_count <= 1 {
        return {}
    }

    // 3. Guide cells in the middle of the pane.
    for zone in DOCK_PANE_ZONES {
        if zone == .Center && hovered_group == src_group do continue
        if ui_rect_contains(dock_guide_cell_rect(r, zone, scale), cursor_px) {
            return Dock_Drop_Target{ zone = zone, target_group = hovered_group, preview_rect = dock_zone_preview_rect(bounds, r, zone) }
        }
    }

    // 4. Pane body drop zones: strictly below tab strip with clamped pixel bands so wide/short
    // or tall/narrow panes never distort the 4 edge strips.
    body_y := r.y_px + strip_h
    body_h := max(r.height_px - strip_h, 1.0)
    body_w := max(r.width_px, 1.0)

    band_x := clamp(body_w * 0.28, 28.0 * scale, 110.0 * scale)
    band_y := clamp(body_h * 0.28, 28.0 * scale, 110.0 * scale)

    dl   := (cursor_px.x - r.x_px) / band_x
    dr   := (r.x_px + body_w - cursor_px.x) / band_x
    dt   := (cursor_px.y - body_y) / band_y
    db   := (body_y + body_h - cursor_px.y) / band_y
    best := min(min(dl, dr), min(dt, db))

    if best < 1.0 {
        zone: Dock_Drop_Zone
        if best == dl      do zone = .Left
        else if best == dr do zone = .Right
        else if best == dt do zone = .Top
        else               do zone = .Bottom

        return Dock_Drop_Target{
            zone         = zone,
            target_group = hovered_group,
            preview_rect = dock_zone_preview_rect(bounds, r, zone),
        }
    }

    if hovered_group == src_group {
        return {}
    }
    return Dock_Drop_Target{
        zone         = .Center,
        target_group = hovered_group,
        preview_rect = r,
    }
}

// Moves tab `(src_group, src_tab)` into `dst_group` (including exact-slot `.Tab_Insert` reorder)
// or splits/wraps according to `zone`, then prunes/tidies and asserts all tree invariants.
@(require_results)
dock_place :: proc(
    tree:         ^Dock_Tree,
    src_group:    i32,
    src_tab:      int,
    dst_group:    i32,
    zone:         Dock_Drop_Zone,
    insert_index: int = INDEX_NONE,
) -> bool {
    assert(tree != nil)
    if zone == .None do return false
    if !dock_valid_node(src_group) do return false
    src := &tree.nodes[src_group]
    if src.kind != .Group || src_tab < 0 || src_tab >= src.tab_count do return false

    switch zone {
    case .None:
        return false

    case .Tab_Insert:
        if !dock_valid_node(dst_group) do return false
        dst := &tree.nodes[dst_group]
        if dst.kind != .Group do return false

        if src_group == dst_group {
            // Same-pane tab reorder
            target_idx := insert_index if insert_index >= 0 else src.tab_count
            if target_idx > src_tab do target_idx -= 1
            target_idx = clamp(target_idx, 0, src.tab_count - 1)
            if target_idx == src_tab do return false

            view_id := dock_detach_tab(tree, src_group, src_tab)
            for ti := src.tab_count; ti > target_idx; ti -= 1 {
                src.tabs[ti] = src.tabs[ti - 1]
            }
            src.tabs[target_idx] = view_id
            src.tab_count       += 1
            src.active_tab       = target_idx
            tree.focused_group   = src_group
            assert(dock_validate(tree), "dock invariant violated after tab reorder")
            return true
        }

        // Cross-pane exact-slot insert
        if dst.tab_count >= DOCK_TABS_PER_GROUP_MAX do return false
        target_idx := clamp(insert_index if insert_index >= 0 else dst.tab_count, 0, dst.tab_count)
        view_id    := dock_detach_tab(tree, src_group, src_tab)
        for ti := dst.tab_count; ti > target_idx; ti -= 1 {
            dst.tabs[ti] = dst.tabs[ti - 1]
        }
        dst.tabs[target_idx] = view_id
        dst.tab_count       += 1
        dst.active_tab       = target_idx
        tree.focused_group   = dst_group

        dock_prune_and_tidy(tree)
        assert(dock_validate(tree), "dock invariant violated after .Tab_Insert dock_place")
        return true

    case .Center:
        if !dock_valid_node(dst_group) || dst_group == src_group do return false
        dst := &tree.nodes[dst_group]
        if dst.kind != .Group || dst.tab_count >= DOCK_TABS_PER_GROUP_MAX do return false

        view_id := dock_detach_tab(tree, src_group, src_tab)
        dst.tabs[dst.tab_count] = view_id
        dst.active_tab          = dst.tab_count
        dst.tab_count          += 1
        tree.focused_group      = dst_group

        dock_prune_and_tidy(tree)
        assert(dock_validate(tree), "dock invariant violated after .Center dock_place")
        return true

    case .Left, .Right, .Top, .Bottom:
        if !dock_valid_node(dst_group) do return false
        dst := &tree.nodes[dst_group]
        if dst.kind != .Group do return false
        if src_group == dst_group && src.tab_count <= 1 do return false

        axis       := Dock_Axis.Row if (zone == .Left || zone == .Right) else Dock_Axis.Col
        before     := zone == .Left || zone == .Top
        dst_parent := dst.parent

        // Fast path: if dst's parent already splits along `axis`, splice sibling directly (no depth increase).
        can_splice_parent := dst_parent != DOCK_NODE_NIL &&
            tree.nodes[dst_parent].kind == .Split &&
            tree.nodes[dst_parent].axis == axis &&
            tree.nodes[dst_parent].child_count < DOCK_CHILDREN_MAX

        if can_splice_parent {
            if dock_free_slot_count(tree) < 1 do return false
            view_id   := dock_detach_tab(tree, src_group, src_tab)
            half_w    := max(dst.weight * 0.5, 0.01)
            dst.weight = half_w

            new_group := dock_alloc_node(tree, Dock_Node{
                kind      = .Group,
                parent    = dst_parent,
                weight    = half_w,
                tab_count = 1,
                tabs      = { 0 = view_id },
            })

            parent := &tree.nodes[dst_parent]
            pos    := INDEX_NONE
            for ci in 0 ..< parent.child_count {
                if parent.children[ci] == dst_group {
                    pos = ci
                    break
                }
            }
            assert(pos >= 0)
            insert_pos := pos if before else pos + 1
            for ci := parent.child_count; ci > insert_pos; ci -= 1 {
                parent.children[ci] = parent.children[ci - 1]
            }
            parent.children[insert_pos] = new_group
            parent.child_count         += 1

            tree.focused_group   = new_group
            tree.maximized_group = DOCK_NODE_NIL
            dock_prune_and_tidy(tree)
            assert(dock_validate(tree), "dock invariant violated after same-axis split dock_place")
            return true
        }

        // General path: wrap `dst_group` in a new `.Split` node.
        if dock_free_slot_count(tree) < 2 do return false
        if dock_node_depth(tree, dst_group) >= DOCK_DEPTH_MAX do return false

        view_id    := dock_detach_tab(tree, src_group, src_tab)
        dst_weight := dst.weight

        new_group := dock_alloc_node(tree, Dock_Node{
            kind      = .Group,
            weight    = 0.5,
            tab_count = 1,
            tabs      = { 0 = view_id },
        })
        new_split := dock_alloc_node(tree, Dock_Node{
            kind        = .Split,
            parent      = dst_parent,
            weight      = dst_weight,
            axis        = axis,
            child_count = 2,
            children    = {
                0 = new_group if before else dst_group,
                1 = dst_group if before else new_group,
            },
        })

        tree.nodes[dst_group].parent = new_split
        tree.nodes[dst_group].weight = 0.5
        tree.nodes[new_group].parent = new_split

        if dst_parent == DOCK_NODE_NIL {
            tree.root = new_split
        } else {
            parent := &tree.nodes[dst_parent]
            for ci in 0 ..< parent.child_count {
                if parent.children[ci] == dst_group {
                    parent.children[ci] = new_split
                    break
                }
            }
        }

        tree.focused_group   = new_group
        tree.maximized_group = DOCK_NODE_NIL
        dock_prune_and_tidy(tree)
        assert(dock_validate(tree), "dock invariant violated after split dock_place")
        return true

    case .Outer_Left, .Outer_Right, .Outer_Top, .Outer_Bottom:
        if dock_total_tab_count(tree) <= 1 do return false
        if dock_free_slot_count(tree) < 2 do return false

        axis   := Dock_Axis.Row if (zone == .Outer_Left || zone == .Outer_Right) else Dock_Axis.Col
        before := zone == .Outer_Left || zone == .Outer_Top

        // Wrapping root with a different axis increases depth by 1; verify against DOCK_DEPTH_MAX.
        root_same_axis := tree.root != DOCK_NODE_NIL && tree.nodes[tree.root].kind == .Split &&
            tree.nodes[tree.root].axis == axis &&
            tree.nodes[tree.root].child_count < DOCK_CHILDREN_MAX
        if !root_same_axis && dock_tree_max_depth(tree) >= DOCK_DEPTH_MAX do return false

        view_id := dock_detach_tab(tree, src_group, src_tab)
        dock_prune_and_tidy(tree)

        old_root := tree.root
        assert(old_root != DOCK_NODE_NIL)

        new_group := dock_alloc_node(tree, Dock_Node{
            kind      = .Group,
            weight    = 0.25,
            tab_count = 1,
            tabs      = { 0 = view_id },
        })
        new_root := dock_alloc_node(tree, Dock_Node{
            kind        = .Split,
            parent      = DOCK_NODE_NIL,
            weight      = 1.0,
            axis        = axis,
            child_count = 2,
            children    = {
                0 = new_group if before else old_root,
                1 = old_root if before else new_group,
            },
        })

        tree.nodes[old_root].parent  = new_root
        tree.nodes[old_root].weight  = 0.75
        tree.nodes[new_group].parent = new_root
        tree.root                    = new_root
        tree.focused_group           = new_group
        tree.maximized_group         = DOCK_NODE_NIL

        dock_prune_and_tidy(tree)
        assert(dock_validate(tree), "dock invariant violated after .Outer dock_place")
        return true
    }

    return false
}

// Appends `view_id` to `group_idx` (or activates it if already present in that group).
@(require_results)
dock_add_tab :: proc(tree: ^Dock_Tree, group_idx: i32, view_id: string) -> bool {
    assert(tree != nil)
    if !dock_valid_node(group_idx) do return false
    group := &tree.nodes[group_idx]
    if group.kind != .Group do return false

    for ti in 0 ..< group.tab_count {
        if group.tabs[ti] == view_id {
            group.active_tab   = ti
            tree.focused_group = group_idx
            return true
        }
    }

    if group.tab_count >= DOCK_TABS_PER_GROUP_MAX do return false
    group.tabs[group.tab_count] = view_id
    group.active_tab            = group.tab_count
    group.tab_count            += 1
    tree.focused_group          = group_idx

    assert(dock_validate(tree), "dock invariant violated after dock_add_tab")
    return true
}
