package main

import "core:strings"
import "core:testing"

import fw "../../framework"

// Deterministic 200-random-moves invariant fuzz test across every studio workspace template.
// Run on demand via: `odin test apps/studio`
@(test)
test_dock_fuzz_invariants :: proc(t: ^testing.T) {
    dock := new(fw.Dock_State)
    defer free(dock)
    fw.dock_init(dock, STUDIO_VIEWS_JSON, STUDIO_WORKSPACES_JSON, STUDIO_WORKSPACE_ORDER[:])
    defer fw.dock_shutdown(dock)

    testing.expect(t, dock.template_count > 0, "expected workspace templates")
    testing.expect(t, dock.view_count > 0, "expected view catalog entries")

    rng: u64 = 0x9e3779b97f4a7c15
    next_u64 :: proc(state: ^u64) -> u64 {
        x := state^
        x ~= x << 13
        x ~= x >> 7
        x ~= x << 17
        state^ = x
        return x
    }

    zones := [?]fw.Dock_Drop_Zone{
        .Tab_Insert, .Center, .Left, .Right, .Top, .Bottom,
        .Outer_Left, .Outer_Right, .Outer_Top, .Outer_Bottom,
    }

    tree := new(fw.Dock_Tree, context.temp_allocator)
    groups: [fw.DOCK_NODE_CAPACITY]i32

    for wi in 0 ..< dock.template_count {
        tree^ = dock.templates[wi].tree
        testing.expect(t, fw.dock_validate(tree), "workspace template failed dock_validate")

        for _ in 0 ..< 200 {
            group_count := 0
            for i in 0 ..< fw.DOCK_NODE_CAPACITY {
                if tree.nodes[i].kind == .Group {
                    groups[group_count] = i32(i)
                    group_count += 1
                }
            }
            testing.expect(t, group_count > 0, "dock tree lost all groups")

            action := next_u64(&rng) % 10
            src_g  := groups[int(next_u64(&rng) % u64(group_count))]
            src_t  := int(next_u64(&rng) % u64(tree.nodes[src_g].tab_count))

            if action == 0 {
                _ = fw.dock_close_tab(tree, src_g, src_t)
            } else if action == 1 {
                v := dock.views[int(next_u64(&rng) % u64(dock.view_count))].id
                _ = fw.dock_add_tab(tree, src_g, v)
            } else {
                dst_g := groups[int(next_u64(&rng) % u64(group_count))]
                zone  := zones[int(next_u64(&rng) % u64(len(zones)))]
                ins   := int(next_u64(&rng) % u64(tree.nodes[dst_g].tab_count + 1))
                _ = fw.dock_place(tree, src_g, src_t, dst_g, zone, ins)
            }

            fw.dock_solve_rects(tree, { 0, 0, 1440, 900 }, 6)
            testing.expect(t, fw.dock_validate(tree), "dock fuzz test violated tree invariant")
        }
    }
}

@(private = "file")
dock_trees_equal :: proc(a, b: ^fw.Dock_Tree) -> bool {
    Pair :: struct { a, b: i32 }
    stack: [fw.DOCK_NODE_CAPACITY]Pair
    stack_count := 1
    stack[0] = { a.root, b.root }
    for stack_count > 0 {
        stack_count -= 1
        pair := stack[stack_count]
        node_a, node_b := &a.nodes[pair.a], &b.nodes[pair.b]
        if node_a.kind != node_b.kind || abs(node_a.weight - node_b.weight) > 0.001 do return false
        if node_a.kind == .Group {
            if node_a.tab_count != node_b.tab_count || node_a.active_tab != node_b.active_tab do return false
            for tab_idx in 0 ..< node_a.tab_count do if node_a.tabs[tab_idx] != node_b.tabs[tab_idx] do return false
            continue
        }
        if node_a.axis != node_b.axis || node_a.child_count != node_b.child_count do return false
        for child_idx in 0 ..< node_a.child_count {
            stack[stack_count] = { node_a.children[child_idx], node_b.children[child_idx] }
            stack_count += 1
        }
    }
    return true
}

@(private = "file")
first_group :: proc(tree: ^fw.Dock_Tree) -> i32 {
    for node, node_idx in tree.nodes do if node.kind == .Group do return i32(node_idx)
    return 0
}

@(test)
test_dock_layout_survives_save_and_load :: proc(t: ^testing.T) {
    saved, loaded := new(fw.Dock_State), new(fw.Dock_State)
    defer free(saved)
    defer free(loaded)
    fw.dock_init(saved, STUDIO_VIEWS_JSON, STUDIO_WORKSPACES_JSON, STUDIO_WORKSPACE_ORDER[:])
    defer fw.dock_shutdown(saved)
    fw.dock_init(loaded, STUDIO_VIEWS_JSON, STUDIO_WORKSPACES_JSON, STUDIO_WORKSPACE_ORDER[:])
    defer fw.dock_shutdown(loaded)

    // Change two workspaces; the first one is no longer on screen when the file is written.
    group := first_group(&saved.active_tree)
    testing.expect(t, fw.dock_close_tab(&saved.active_tree, group, 0))
    fw.dock_select_workspace(saved, 2)
    group = first_group(&saved.active_tree)
    testing.expect(t, fw.dock_place(&saved.active_tree, group, 0, saved.active_tree.root, .Outer_Bottom, 0))

    text := fw.dock_layout_to_json(saved)
    testing.expect(t, fw.dock_layout_from_json(loaded, transmute([]byte)text))
    testing.expect_value(t, loaded.active_workspace, 2)
    for ws_idx in 0 ..< saved.template_count {
        fw.dock_select_workspace(saved, ws_idx)
        fw.dock_select_workspace(loaded, ws_idx)
        testing.expectf(t, dock_trees_equal(&saved.active_tree, &loaded.active_tree), "workspace %d differs after loading", ws_idx)
    }

    // Reset still goes back to the built-in layout, not to the loaded one.
    fw.dock_select_workspace(loaded, 0)
    fw.dock_reset_workspace(loaded)
    testing.expect(t, dock_trees_equal(&loaded.active_tree, &loaded.templates[0].tree))
}

@(test)
test_dock_bad_layout_files_are_refused :: proc(t: ^testing.T) {
    dock := new(fw.Dock_State)
    defer free(dock)
    fw.dock_init(dock, STUDIO_VIEWS_JSON, STUDIO_WORKSPACES_JSON, STUDIO_WORKSPACE_ORDER[:])
    defer fw.dock_shutdown(dock)
    good := fw.dock_layout_to_json(dock)

    // Cut short at any point: refused as a whole.
    for cut := 0; cut < len(good) - 4; cut += 97 {
        testing.expectf(t, !fw.dock_layout_from_json(dock, transmute([]byte)good[:cut]), "accepted a file cut at %d bytes", cut)
    }
    testing.expect(t, !fw.dock_layout_from_json(dock, transmute([]byte)string("[]")))
    testing.expect(t, !fw.dock_layout_from_json(dock, transmute([]byte)string(`{"version": 99, "workspaces": {}}`)))

    // A workspace that is damaged, or full of views that no longer exist, keeps its built-in layout.
    name      := dock.templates[0].name
    bad_trees := [?]string{
        `5`,
        `{"t":"x"}`,
        `{"t":"g","tabs":[]}`,
        `{"t":"g","tabs":[1,2]}`,
        `{"t":"g","tabs":["no_such_view"]}`,
        `{"t":"s","d":"r","k":[]}`,
        `{"t":"s","d":"r","k":[{"t":"g"}]}`,
        `{"t":"s","d":"r","w":-1e30,"k":[7]}`,
    }
    for bad_tree in bad_trees {
        text := strings.concatenate({ `{"version": 1, "active": "`, name, `", "workspaces": {"`, name, `": `, bad_tree, `}}` }, context.temp_allocator)
        testing.expectf(t, fw.dock_layout_from_json(dock, transmute([]byte)text), "refused the whole file for %s", bad_tree)
        testing.expect(t, fw.dock_validate(&dock.active_tree))
        testing.expectf(t, dock_trees_equal(&dock.active_tree, &dock.templates[0].tree), "took over the tree %s", bad_tree)
    }
}
