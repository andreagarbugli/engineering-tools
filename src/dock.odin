package main

import "core:encoding/json"
import "core:math"
import "core:mem"
import "core:strings"

// =================================================================================================
// Headless Docking Split Tree (Fixed Tables, Zero Recursion, Zero UI/RHI Coupling)
// =================================================================================================

WORKSPACES_JSON :: #load("../assets/workspaces.json")
VIEWS_JSON      :: #load("../assets/views.json")

DOCK_NODE_CAPACITY      :: 64 // Splits + groups combined
DOCK_CHILDREN_MAX       :: 16
DOCK_TABS_PER_GROUP_MAX :: 32
DOCK_DEPTH_MAX          :: 8
DOCK_WORKSPACE_MAX      :: 16
DOCK_VIEW_CATALOG_MAX   :: 64
DOCK_SPLITTER_MAX       :: 64
DOCK_STRING_ARENA_BYTES :: 32 * 1024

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
    parent:      i32, // -1 for root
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
    root:            i32,
    focused_group:   i32,
    maximized_group: i32, // -1 = none
    splitters:       [DOCK_SPLITTER_MAX]Dock_Splitter,
    splitter_count:  int,
}

Dock_View_Info :: struct {
    id:     string,
    title:  string,
    group:  string,
    is_doc: bool,
}

Dock_Workspace :: struct {
    name: string,
    tree: Dock_Tree,
}

Dock_State :: struct {
    views:            [DOCK_VIEW_CATALOG_MAX]Dock_View_Info,
    view_count:       int,

    templates:        [DOCK_WORKSPACE_MAX]Dock_Workspace,
    template_count:   int,

    active_workspace: int,
    active_tree:      Dock_Tree,

    // Startup arena for strings cloned out of parsed JSON (freed once on shutdown)
    string_mem:       []byte,
    string_arena:     mem.Arena,
}

@(rodata)
DOCK_WORKSPACE_ORDER := [?]string{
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

// =================================================================================================
// Lifecycle & Non-Recursive JSON Loading
// =================================================================================================

dock_init :: proc(dock: ^Dock_State) {
    assert(dock != nil)
    dock^ = {}
    dock.string_mem = make([]byte, DOCK_STRING_ARENA_BYTES)
    mem.arena_init(&dock.string_arena, dock.string_mem)
    str_alloc := mem.arena_allocator(&dock.string_arena)

    dock_load_views_json(dock, VIEWS_JSON, str_alloc)
    dock_load_workspaces_json(dock, WORKSPACES_JSON, str_alloc)

    assert(dock.template_count > 0)
    dock_select_workspace(dock, 0)
}

dock_shutdown :: proc(dock: ^Dock_State) {
    assert(dock != nil)
    delete(dock.string_mem)
    dock.string_mem = nil
}

dock_select_workspace :: proc(dock: ^Dock_State, workspace_index: int) {
    assert(workspace_index >= 0 && workspace_index < dock.template_count)
    dock.active_workspace = workspace_index
    dock.active_tree      = dock.templates[workspace_index].tree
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
    for i in 0 ..< DOCK_NODE_CAPACITY {
        if tree.nodes[i].kind == .None {
            tree.nodes[i] = node
            return i32(i)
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

@(private = "file")
dock_parse_tree_non_recursive :: proc(root_obj: json.Object, str_alloc: mem.Allocator) -> Dock_Tree {
    tree := Dock_Tree{
        root            = -1,
        focused_group   = -1,
        maximized_group = -1,
    }

    Parse_Frame :: struct {
        obj:        json.Object,
        parent_idx: i32,
        depth:      int,
    }

    stack: [DOCK_NODE_CAPACITY]Parse_Frame
    stack_count := 1
    stack[0] = Parse_Frame{ obj = root_obj, parent_idx = -1, depth = 0 }

    for stack_count > 0 {
        stack_count -= 1
        frame := stack[stack_count]
        assert(frame.depth <= DOCK_DEPTH_MAX, "DOCK_DEPTH_MAX exceeded")

        kind_str := frame.obj["t"].(json.String)
        weight   := dock_json_number(frame.obj["w"], 1.0)

        node_idx: i32 = -1
        if kind_str == "s" {
            dir_str := frame.obj["d"].(json.String)
            axis    := Dock_Axis.Row if dir_str == "r" else Dock_Axis.Col

            node_idx = dock_alloc_node(&tree, Dock_Node{
                kind   = .Split,
                parent = frame.parent_idx,
                weight = max(weight, 0.01),
                axis   = axis,
            })

            // Push children onto LIFO stack in reverse order so they attach left-to-right / top-to-bottom.
            kids := frame.obj["k"].(json.Array)
            assert(len(kids) <= DOCK_CHILDREN_MAX, "DOCK_CHILDREN_MAX exceeded")
            for k := len(kids) - 1; k >= 0; k -= 1 {
                assert(stack_count < DOCK_NODE_CAPACITY, "dock parse stack overflow")
                stack[stack_count] = Parse_Frame{
                    obj        = kids[k].(json.Object),
                    parent_idx = node_idx,
                    depth      = frame.depth + 1,
                }
                stack_count += 1
            }
        } else if kind_str == "g" {
            tabs_arr := frame.obj["tabs"].(json.Array)
            assert(len(tabs_arr) <= DOCK_TABS_PER_GROUP_MAX, "DOCK_TABS_PER_GROUP_MAX exceeded")

            active_id := ""
            if on_val, has_on := frame.obj["on"]; has_on {
                if on_str, ok := on_val.(json.String); ok {
                    active_id = on_str
                }
            }

            group_node := Dock_Node{
                kind   = .Group,
                parent = frame.parent_idx,
                weight = max(weight, 0.01),
            }
            for tab_val, ti in tabs_arr {
                tab_str := tab_val.(json.String)
                group_node.tabs[ti] = strings.clone(tab_str, str_alloc)
                if tab_str == active_id {
                    group_node.active_tab = ti
                }
            }
            group_node.tab_count = len(tabs_arr)

            node_idx = dock_alloc_node(&tree, group_node)
            if tree.focused_group < 0 {
                tree.focused_group = node_idx
            }
        } else {
            panic("unknown dock node type in workspaces.json")
        }

        if frame.parent_idx < 0 {
            tree.root = node_idx
        } else {
            parent := &tree.nodes[frame.parent_idx]
            assert(parent.child_count < DOCK_CHILDREN_MAX)
            parent.children[parent.child_count] = node_idx
            parent.child_count += 1
        }
    }

    assert(tree.root >= 0)
    dock_prune_and_tidy(&tree)
    assert(dock_validate(&tree), "invalid workspace tree in workspaces.json")
    return tree
}

@(private = "file")
dock_load_workspaces_json :: proc(dock: ^Dock_State, raw_json: []byte, str_alloc: mem.Allocator) {
    parsed, err := json.parse(raw_json, allocator = context.temp_allocator)
    assert(err == .None, "failed to parse workspaces.json")

    root_obj := parsed.(json.Object)
    ws_map   := root_obj["workspaces"].(json.Object)

    // Load workspaces in the canonical sketch order first.
    for name in DOCK_WORKSPACE_ORDER {
        if ws_val, ok := ws_map[name]; ok {
            assert(dock.template_count < DOCK_WORKSPACE_MAX, "DOCK_WORKSPACE_MAX exceeded")
            dock.templates[dock.template_count] = Dock_Workspace{
                name = strings.clone(name, str_alloc),
                tree = dock_parse_tree_non_recursive(ws_val.(json.Object), str_alloc),
            }
            dock.template_count += 1
        }
    }
}

// =================================================================================================
// Non-Recursive Rect Solver (Explicit Bounded Stack)
// =================================================================================================

dock_solve_rects :: proc(tree: ^Dock_Tree, bounds: UI_Rect, gap_px: f32) {
    assert(tree != nil)
    tree.splitter_count = 0
    if tree.root < 0 do return

    // Clear all rects so inactive/hidden groups don't keep stale geometry.
    for &n in tree.nodes {
        n.rect = {}
    }

    if tree.maximized_group >= 0 && tree.nodes[tree.maximized_group].kind == .Group {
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
    for i in 0 ..< DOCK_NODE_CAPACITY {
        if tree.nodes[i].kind == .Group do return i32(i)
    }
    return -1
}

@(private = "file")
dock_remove_child_from_parent :: proc(tree: ^Dock_Tree, parent_idx: i32, child_idx: i32) {
    if parent_idx < 0 do return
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

dock_toggle_maximize :: proc(tree: ^Dock_Tree, group_idx: i32) {
    assert(tree != nil)
    if tree.maximized_group == group_idx {
        tree.maximized_group = -1
        return
    }
    if group_idx >= 0 && int(group_idx) < DOCK_NODE_CAPACITY && tree.nodes[group_idx].kind == .Group {
        tree.maximized_group = group_idx
        tree.focused_group   = group_idx
    }
}

// Closes one tab and prunes/tidies the tree. Refuses to close the last remaining tab in the tree.
@(require_results)
dock_close_tab :: proc(tree: ^Dock_Tree, group_idx: i32, tab_idx: int) -> bool {
    assert(tree != nil)
    if group_idx < 0 || int(group_idx) >= DOCK_NODE_CAPACITY do return false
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

        for i in 0 ..< DOCK_NODE_CAPACITY {
            idx := i32(i)
            n   := &tree.nodes[i]
            if n.kind == .None do continue

            // 1. Empty group or empty split -> remove from parent and free slot.
            if (n.kind == .Group && n.tab_count == 0) || (n.kind == .Split && n.child_count == 0) {
                parent_idx := n.parent
                dock_remove_child_from_parent(tree, parent_idx, idx)
                if tree.root == idx do tree.root = -1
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

                if parent_idx < 0 {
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
            if n.kind == .Split && n.parent >= 0 {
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
    if tree.maximized_group >= 0 {
        if int(tree.maximized_group) >= DOCK_NODE_CAPACITY || tree.nodes[tree.maximized_group].kind != .Group {
            tree.maximized_group = -1
        }
    }
    if tree.focused_group < 0 || int(tree.focused_group) >= DOCK_NODE_CAPACITY || tree.nodes[tree.focused_group].kind != .Group {
        tree.focused_group = dock_first_group(tree)
    }
}

// Non-recursive structural invariant checker (reused by M3.4 200-random-moves verification).
@(require_results)
dock_validate :: proc(tree: ^Dock_Tree) -> bool {
    assert(tree != nil)
    if tree.root < 0 || int(tree.root) >= DOCK_NODE_CAPACITY do return false
    if tree.nodes[tree.root].kind == .None || tree.nodes[tree.root].parent != -1 do return false

    live_count := 0
    for n in tree.nodes {
        if n.kind != .None do live_count += 1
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
        if v.idx < 0 || int(v.idx) >= DOCK_NODE_CAPACITY do return false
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
                if c_idx < 0 || int(c_idx) >= DOCK_NODE_CAPACITY do return false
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
    if tree.focused_group < 0 || tree.nodes[tree.focused_group].kind != .Group do return false
    if tree.maximized_group >= 0 && tree.nodes[tree.maximized_group].kind != .Group do return false
    return true
}
