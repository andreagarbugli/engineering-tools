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

Dock_Drop_Mode :: enum u8 {
    Hybrid,  // Clamped body-edge bands + centered outer-edge pills + tab-strip reorder
    Compass, // 5-button center compass per pane + centered outer-edge pills + tab-strip reorder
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
    zone:          Dock_Drop_Zone,
    target_group:  i32,     // -1 for .None or .Outer_*
    hovered_group: i32,     // Group currently under cursor (used to anchor .Compass overlay)
    insert_index:  int,     // Slot index for .Tab_Insert
    preview_rect:  UI_Rect, // Physical px overlay rect (or 3 px bar for .Tab_Insert)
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
}

Dock_State :: struct {
    views:               [DOCK_VIEW_CATALOG_MAX]Dock_View_Info,
    view_count:          int,

    templates:           [DOCK_WORKSPACE_MAX]Dock_Workspace,
    template_count:      int,

    active_workspace:    int,
    active_tree:         Dock_Tree,
    active_tab_rects:    [DOCK_NODE_CAPACITY][DOCK_TABS_PER_GROUP_MAX]UI_Rect, // Stored once (not in templates!)
    drag:                Dock_Drag_State,
    add_popup_group:     i32, // -1 = closed
    add_popup_anchor_px: [2]f32,

    // Startup arena for strings cloned out of parsed JSON (freed once on shutdown)
    string_mem:          []byte,
    string_arena:        mem.Arena,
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
    dock.add_popup_group = -1
    dock_select_workspace(dock, 0)

    when ODIN_DEBUG {
        dock_fuzz_test(dock, 200)
    }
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
    dock.active_tab_rects = {}
    dock.drag             = {}
    dock.add_popup_group  = -1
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

// =================================================================================================
// Tab Drag-and-Drop: Hit-Testing (`dock_hit_test_drop`) & Placement (`dock_place`)
// =================================================================================================

@(private = "file")
dock_free_slot_count :: proc(tree: ^Dock_Tree) -> int {
    free_count := 0
    for n in tree.nodes {
        if n.kind == .None do free_count += 1
    }
    return free_count
}

@(private = "file")
dock_node_depth :: proc(tree: ^Dock_Tree, idx: i32) -> int {
    depth := 0
    cur   := idx
    for _ in 0 ..< DOCK_NODE_CAPACITY {
        if cur < 0 || int(cur) >= DOCK_NODE_CAPACITY do break
        parent := tree.nodes[cur].parent
        if parent < 0 do break
        depth += 1
        cur = parent
    }
    return depth
}

@(private = "file")
dock_tree_max_depth :: proc(tree: ^Dock_Tree) -> int {
    if tree.root < 0 do return 0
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

// Single source of truth for the 4 centered outer-workspace dock pills.
@(require_results)
dock_outer_pill_rect :: proc(bounds: UI_Rect, zone: Dock_Drop_Zone, scale: f32) -> UI_Rect {
    long_px  := 60.0 * scale
    short_px := 22.0 * scale
    inset_px := 4.0 * scale
    #partial switch zone {
    case .Outer_Left:
        return { bounds.x_px + inset_px, bounds.y_px + (bounds.height_px - long_px) * 0.5, short_px, long_px }
    case .Outer_Right:
        return { bounds.x_px + bounds.width_px - short_px - inset_px, bounds.y_px + (bounds.height_px - long_px) * 0.5, short_px, long_px }
    case .Outer_Top:
        return { bounds.x_px + (bounds.width_px - long_px) * 0.5, bounds.y_px + inset_px, long_px, short_px }
    case .Outer_Bottom:
        return { bounds.x_px + (bounds.width_px - long_px) * 0.5, bounds.y_px + bounds.height_px - short_px - inset_px, long_px, short_px }
    }
    return {}
}

// Single source of truth for the 5-button Docking Compass centered inside a pane's body.
@(require_results)
dock_compass_button_rect :: proc(group_rect: UI_Rect, zone: Dock_Drop_Zone, scale: f32) -> UI_Rect {
    strip_h := 30.0 * scale
    body_h  := max(group_rect.height_px - strip_h, 0)
    cx      := group_rect.x_px + group_rect.width_px * 0.5
    cy      := group_rect.y_px + strip_h + body_h * 0.5
    btn     := 28.0 * scale
    step    := 32.0 * scale

    #partial switch zone {
    case .Center: return { cx - btn * 0.5,        cy - btn * 0.5,        btn, btn }
    case .Left:   return { cx - btn * 0.5 - step, cy - btn * 0.5,        btn, btn }
    case .Right:  return { cx - btn * 0.5 + step, cy - btn * 0.5,        btn, btn }
    case .Top:    return { cx - btn * 0.5,        cy - btn * 0.5 - step, btn, btn }
    case .Bottom: return { cx - btn * 0.5,        cy - btn * 0.5 + step, btn, btn }
    }
    return {}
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
    for i in 0 ..< DOCK_NODE_CAPACITY {
        g := &tree.nodes[i]
        if g.kind != .Group || g.rect.width_px <= 0 || g.rect.height_px <= 0 do continue
        if ui_rect_contains(g.rect, cursor_px) do return i32(i)
    }

    best_idx: i32 = -1
    best_dist_sq: f32 = 1e30
    for i in 0 ..< DOCK_NODE_CAPACITY {
        g := &tree.nodes[i]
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
            best_idx     = i32(i)
        }
    }
    return best_idx
}

// Determines which drop zone `cursor_px` is over in either `.Hybrid` or `.Compass` mode, plus the
// hovered group, exact tab-strip `insert_index`, and physical-pixel preview rect.
@(require_results)
dock_hit_test_drop :: proc(
    dock:          ^Dock_State,
    bounds:        UI_Rect,
    cursor_px:     [2]f32,
    src_group:     i32,
    src_tab:       int,
    src_tab_count: int,
    mode:          Dock_Drop_Mode,
    gap_phys_px:   f32,
    scale:         f32,
) -> Dock_Drop_Target {
    assert(dock != nil)
    tree := &dock.active_tree
    if !ui_rect_contains(bounds, cursor_px) do return { target_group = -1, hovered_group = -1 }

    hovered_group := dock_find_group_at(tree, cursor_px, gap_phys_px * 0.75)

    // 1. Explicit centered outer-workspace edge pills (never hijack left-aligned top-row tabs!).
    can_outer := tree.maximized_group < 0 && (dock_group_count(tree) > 1 || src_tab_count > 1)
    if can_outer && bounds.width_px > 0 && bounds.height_px > 0 {
        outer_zones := [4]Dock_Drop_Zone{ .Outer_Left, .Outer_Right, .Outer_Top, .Outer_Bottom }
        for oz in outer_zones {
            pill := dock_outer_pill_rect(bounds, oz, scale)
            if ui_rect_contains(pill, cursor_px) {
                return Dock_Drop_Target{
                    zone          = oz,
                    target_group  = -1,
                    hovered_group = hovered_group,
                    preview_rect  = dock_zone_preview_rect(bounds, {}, oz),
                }
            }
        }
    }

    if hovered_group < 0 do return { target_group = -1, hovered_group = -1 }
    g := &tree.nodes[hovered_group]
    r := g.rect

    // 2. Tab strip hit-test (same-pane reorder AND cross-pane exact-slot insert, in BOTH modes).
    strip_h := 30.0 * scale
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
            return { target_group = -1, hovered_group = hovered_group }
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
            zone          = .Tab_Insert,
            target_group  = hovered_group,
            hovered_group = hovered_group,
            insert_index  = insert_idx,
            preview_rect  = { bar_x - bar_w * 0.5, r.y_px + 4.0 * scale, bar_w, strip_h - 8.0 * scale },
        }
    }

    // Cannot split or join a single-tab group onto itself.
    if hovered_group == src_group && src_tab_count <= 1 {
        return { target_group = -1, hovered_group = hovered_group }
    }

    // 3. Pane body drop zones: `.Compass` explicit buttons vs `.Hybrid` clamped bands.
    if mode == .Compass {
        compass_zones := [5]Dock_Drop_Zone{ .Center, .Left, .Right, .Top, .Bottom }
        for cz in compass_zones {
            if cz == .Center && hovered_group == src_group do continue
            btn := dock_compass_button_rect(r, cz, scale)
            if ui_rect_contains(btn, cursor_px) {
                return Dock_Drop_Target{
                    zone          = cz,
                    target_group  = hovered_group,
                    hovered_group = hovered_group,
                    preview_rect  = dock_zone_preview_rect(bounds, r, cz),
                }
            }
        }
        return { target_group = -1, hovered_group = hovered_group }
    }

    // `.Hybrid` mode: measure strictly inside the body rect (below tab strip) with clamped pixel bands
    // so wide/short or tall/narrow panes never distort the 4 edge strips.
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
            zone          = zone,
            target_group  = hovered_group,
            hovered_group = hovered_group,
            preview_rect  = dock_zone_preview_rect(bounds, r, zone),
        }
    }

    if hovered_group == src_group {
        return { target_group = -1, hovered_group = hovered_group }
    }
    return Dock_Drop_Target{
        zone          = .Center,
        target_group  = hovered_group,
        hovered_group = hovered_group,
        preview_rect  = r,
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
    insert_index: int = -1,
) -> bool {
    assert(tree != nil)
    if zone == .None do return false
    if src_group < 0 || int(src_group) >= DOCK_NODE_CAPACITY do return false
    src := &tree.nodes[src_group]
    if src.kind != .Group || src_tab < 0 || src_tab >= src.tab_count do return false

    switch zone {
    case .None:
        return false

    case .Tab_Insert:
        if dst_group < 0 || int(dst_group) >= DOCK_NODE_CAPACITY do return false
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
        if dst_group < 0 || int(dst_group) >= DOCK_NODE_CAPACITY || dst_group == src_group do return false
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
        if dst_group < 0 || int(dst_group) >= DOCK_NODE_CAPACITY do return false
        dst := &tree.nodes[dst_group]
        if dst.kind != .Group do return false
        if src_group == dst_group && src.tab_count <= 1 do return false

        axis       := Dock_Axis.Row if (zone == .Left || zone == .Right) else Dock_Axis.Col
        before     := zone == .Left || zone == .Top
        dst_parent := dst.parent

        // Fast path: if dst's parent already splits along `axis`, splice sibling directly (no depth increase).
        can_splice_parent := dst_parent >= 0 &&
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
            pos    := -1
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
            tree.maximized_group = -1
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

        if dst_parent < 0 {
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
        tree.maximized_group = -1
        dock_prune_and_tidy(tree)
        assert(dock_validate(tree), "dock invariant violated after split dock_place")
        return true

    case .Outer_Left, .Outer_Right, .Outer_Top, .Outer_Bottom:
        if dock_total_tab_count(tree) <= 1 do return false
        if dock_free_slot_count(tree) < 2 do return false

        axis   := Dock_Axis.Row if (zone == .Outer_Left || zone == .Outer_Right) else Dock_Axis.Col
        before := zone == .Outer_Left || zone == .Outer_Top

        // Wrapping root with a different axis increases depth by 1; verify against DOCK_DEPTH_MAX.
        root_same_axis := tree.root >= 0 && tree.nodes[tree.root].kind == .Split &&
            tree.nodes[tree.root].axis == axis &&
            tree.nodes[tree.root].child_count < DOCK_CHILDREN_MAX
        if !root_same_axis && dock_tree_max_depth(tree) >= DOCK_DEPTH_MAX do return false

        view_id := dock_detach_tab(tree, src_group, src_tab)
        dock_prune_and_tidy(tree)

        old_root := tree.root
        assert(old_root >= 0)

        new_group := dock_alloc_node(tree, Dock_Node{
            kind      = .Group,
            weight    = 0.25,
            tab_count = 1,
            tabs      = { 0 = view_id },
        })
        new_root := dock_alloc_node(tree, Dock_Node{
            kind        = .Split,
            parent      = -1,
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
        tree.maximized_group         = -1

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
    if group_idx < 0 || int(group_idx) >= DOCK_NODE_CAPACITY do return false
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

// Deterministic 200-random-moves invariant fuzz test across every loaded workspace template.
dock_fuzz_test :: proc(dock: ^Dock_State, moves_per_workspace: int = 200) {
    assert(dock != nil && dock.view_count > 0)

    rng: u64 = 0x9e3779b97f4a7c15
    next_u64 :: proc(state: ^u64) -> u64 {
        x := state^
        x ~= x << 13
        x ~= x >> 7
        x ~= x << 17
        state^ = x
        return x
    }

    zones := [?]Dock_Drop_Zone{
        .Tab_Insert, .Center, .Left, .Right, .Top, .Bottom,
        .Outer_Left, .Outer_Right, .Outer_Top, .Outer_Bottom,
    }

    tree := new(Dock_Tree, context.temp_allocator)
    groups: [DOCK_NODE_CAPACITY]i32

    for wi in 0 ..< dock.template_count {
        tree^ = dock.templates[wi].tree
        assert(dock_validate(tree), "workspace template failed dock_validate")

        for _ in 0 ..< moves_per_workspace {
            group_count := 0
            for i in 0 ..< DOCK_NODE_CAPACITY {
                if tree.nodes[i].kind == .Group {
                    groups[group_count] = i32(i)
                    group_count += 1
                }
            }
            assert(group_count > 0)

            action := next_u64(&rng) % 10
            src_g  := groups[int(next_u64(&rng) % u64(group_count))]
            src_t  := int(next_u64(&rng) % u64(tree.nodes[src_g].tab_count))

            if action == 0 {
                _ = dock_close_tab(tree, src_g, src_t)
            } else if action == 1 {
                v := dock.views[int(next_u64(&rng) % u64(dock.view_count))].id
                _ = dock_add_tab(tree, src_g, v)
            } else {
                dst_g := groups[int(next_u64(&rng) % u64(group_count))]
                zone  := zones[int(next_u64(&rng) % u64(len(zones)))]
                ins   := int(next_u64(&rng) % u64(tree.nodes[dst_g].tab_count + 1))
                _ = dock_place(tree, src_g, src_t, dst_g, zone, ins)
            }

            dock_solve_rects(tree, { 0, 0, 1440, 900 }, 6)
            assert(dock_validate(tree), "dock fuzz test violated tree invariant")
        }
    }
}
