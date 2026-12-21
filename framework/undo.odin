package framework

import "core:testing"

// =================================================================================================
// Generic VCS-Style Flat-Pool Commit DAG (`Undo_Tree($T)`)
// Branching history (Undo -> Edit never destroys old branches), O(1) undo/redo, 0 per-edit allocs.
// =================================================================================================

UNDO_TREE_CAPACITY_DEFAULT :: u32(2048)
UNDO_NODE_SENTINEL :: u32(0)

Undo_Node :: struct($T: typeid) {
	parent:       u32,
	child_latest: u32,
	child_first:  u32,
	sibling_next: u32,
	depth:        u32,
	timestamp_ms: f64,
	payload:      T,
}

Undo_Tree :: struct($T: typeid) {
	nodes: []Undo_Node(T),
	count: u32,
	head:  u32,
}

undo_tree_init :: proc(tree: ^Undo_Tree($T), capacity: u32 = UNDO_TREE_CAPACITY_DEFAULT, allocator := context.allocator) {
    assert(tree != nil)
    assert(capacity >= 4)

    tree^ = {}
    tree.nodes = make([]Undo_Node(T), capacity, allocator)
    tree.count = 1
    tree.head  = 0
}

undo_tree_shutdown :: proc(tree: ^Undo_Tree($T), allocator := context.allocator) {
    delete(tree.nodes, allocator)
    tree^ = {}
}

undo_tree_can_undo :: proc(tree: ^Undo_Tree($T)) -> bool {
    return tree.head != UNDO_NODE_SENTINEL
}

undo_tree_can_redo :: proc(tree: ^Undo_Tree($T)) -> bool {
    ok := len(tree.nodes) > 0 && tree.nodes[tree.head].child_latest != UNDO_NODE_SENTINEL
    return ok
}

// Returns the active node ONLY if it is a non-root leaf (safe to coalesce in place without rewriting branch points).
@(require_results)
undo_tree_peek_leaf :: proc(tree: ^Undo_Tree($T)) -> (^Undo_Node(T), bool) {
    if tree.head == UNDO_NODE_SENTINEL do return nil, false

	cur := &tree.nodes[tree.head]
	if cur.child_first != UNDO_NODE_SENTINEL do return nil, false

	return cur, true
}


@(private = "file")
undo_tree_compact_active_branch :: proc(tree: ^Undo_Tree($T)) {
	capacity := u32(len(tree.nodes))
	keep_max := max(capacity / 2, u32(1))

	chain := make([]Undo_Node(T), keep_max, context.temp_allocator)
	kept  := u32(0)
	cur   := tree.head
	for _ in 0 ..< keep_max {
		if cur == UNDO_NODE_SENTINEL do break

		chain[kept] = tree.nodes[cur]
		kept += 1
		cur   = tree.nodes[cur].parent
	}

	tree.nodes[0] = {}

	for step_idx in u32(0) ..< kept {
		dst_idx := step_idx + 1
		node    := chain[kept - 1 - step_idx]
		node.parent       = dst_idx - 1
		node.depth        = dst_idx
		node.child_first  = dst_idx + 1 if (step_idx + 1 < kept) else 0
		node.child_latest = node.child_first
		node.sibling_next = UNDO_NODE_SENTINEL
		tree.nodes[dst_idx] = node
	}

	if kept > 0 {
		tree.nodes[0].child_first  = 1
		tree.nodes[0].child_latest = 1
	}

	tree.count = kept + 1
	tree.head  = kept
}


undo_tree_push :: proc(tree: ^Undo_Tree($T), payload: T, now_ms: f64) -> u32 {
	if tree.count >= u32(len(tree.nodes)) {
		undo_tree_compact_active_branch(tree)
	}

	node_idx := tree.count
	tree.count += 1

	parent := &tree.nodes[tree.head]
	tree.nodes[node_idx] = Undo_Node(T){
		parent       = tree.head,
		sibling_next = parent.child_first,
		depth        = parent.depth + 1,
		timestamp_ms = now_ms,
		payload      = payload,
	}

	parent.child_first  = node_idx
	parent.child_latest = node_idx
	tree.head           = node_idx

	return node_idx
}

@(require_results)
undo_tree_step_undo :: proc(tree: ^Undo_Tree($T)) -> (node: ^Undo_Node(T), ok: bool) {
	if tree.head == UNDO_NODE_SENTINEL do return nil, false

	cur := &tree.nodes[tree.head]
	tree.nodes[cur.parent].child_latest = tree.head
	tree.head = cur.parent

	return cur, true
}

@(require_results)
undo_tree_step_redo :: proc(tree: ^Undo_Tree($T)) -> (node: ^Undo_Node(T), ok: bool) {
	child_idx := tree.nodes[tree.head].child_latest
	if child_idx == UNDO_NODE_SENTINEL do return nil, false

	tree.head = child_idx

	return &tree.nodes[child_idx], true
}

@(test)
test_generic_undo_tree_branch_and_compact :: proc(testing_ctx: ^testing.T) {
	tree: Undo_Tree(int)
	undo_tree_init(&tree, capacity = 6)
	defer undo_tree_shutdown(&tree)

	_ = undo_tree_push(&tree, 10, 1.0)
	_ = undo_tree_push(&tree, 20, 2.0)
	undone, undo_ok := undo_tree_step_undo(&tree)
	testing.expect(testing_ctx, undo_ok && undone.payload == 20)

	// Branch without losing commit 20
	branch_idx := undo_tree_push(&tree, 30, 3.0)
	testing.expect_value(testing_ctx, tree.nodes[branch_idx].sibling_next, u32(2))

	// Push past capacity=6 to verify active-branch compaction keeps latest commits intact
	for val in 40 ..= 80 {
		_ = undo_tree_push(&tree, val, f64(val))
	}
	testing.expect(testing_ctx, tree.count <= 6)
	top_node, top_ok := undo_tree_step_undo(&tree)
	testing.expect(testing_ctx, top_ok && top_node.payload == 80)
}
