package main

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
