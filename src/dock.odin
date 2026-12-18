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
