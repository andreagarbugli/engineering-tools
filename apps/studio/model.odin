package main

import "core:fmt"
import "core:testing"
import "core:time"

import fw "../../framework"

MODEL_STREAM_CAPACITY_DEFAULT :: u32(16_384)
MODEL_SEED_COUNT_DEFAULT      :: u32(256) // Bump to 10_000 in P1.2 to stress virtualized table!
CMD_QUEUE_CAPACITY            :: 64
UNDO_NODE_CAPACITY            :: 2048 // Slot 0 = root sentinel; startup-allocated slice
UNDO_COALESCE_WINDOW_MS       :: 500.0

Stream_Id :: struct {
    index: u32,
    gen:   u32, // 0 = invalid
}

TSN_Shaper_Kind :: enum u8 {
    Strict_Priority,
    TAS_802_1Qbv,
    CBS_802_1Qav,
    ATS_802_1Qcr,
}

TSN_Stream :: struct {
    name:            fw.Text_Buf(64) `ui:"Stream Name"`,
    period_us:       u32             `ui:"Cycle Period,us,min=10,max=1000000"`,
    max_frame_bytes: u32             `ui:"Max Frame,B,min=64,max=1522"`,
    pcp:             u32             `ui:"Priority (PCP),min=0,max=7"`,
    jitter_ms:       f32             `ui:"Max Jitter,ms,min=0.001,max=10.0"`,
    shaper:          TSN_Shaper_Kind `ui:"Traffic Shaper"`,
    enabled:         bool            `ui:"Schedule Enabled"`,
}

Stream_Slot :: struct {
    gen:      u32,
    occupied: bool,
    data:     TSN_Stream,
}

// =================================================================================================
// POD Commands (Single Mutation Funnel)
// =================================================================================================

Cmd_Select_Stream :: struct { id: Stream_Id }
Cmd_Update_Stream :: struct { id: Stream_Id, before: TSN_Stream, after: TSN_Stream }
Cmd_Add_Stream    :: struct { initial: TSN_Stream }
Cmd_Delete_Stream :: struct { id: Stream_Id }
Cmd_Undo          :: struct {}
Cmd_Redo          :: struct {}

App_Command :: union {
    Cmd_Select_Stream,
    Cmd_Update_Stream,
    Cmd_Add_Stream,
    Cmd_Delete_Stream,
    Cmd_Undo,
    Cmd_Redo,
}

Command_Queue :: struct {
    items: [CMD_QUEUE_CAPACITY]App_Command,
    count: u32,
}

cmd_push :: proc(q: ^Command_Queue, cmd: App_Command) -> bool {
    if q.count >= CMD_QUEUE_CAPACITY do return false
    q.items[q.count] = cmd
    q.count += 1
    return true
}

// =================================================================================================
// VCS-Style Flat-Pool Commit DAG (Branching Undo Tree, Deterministic Before/After POD)
// =================================================================================================

Undo_Kind :: enum u8 {
    Root,
    Update_Stream,
    Add_Stream,
    Delete_Stream,
}

Undo_Node :: struct {
    parent:       u32, // 0 = root
    child_latest: u32, // Default Redo branch (0 = leaf)
    child_first:  u32, // Head of child sibling list
    sibling_next: u32, // Sibling sharing the same parent
    depth:        u32, // Hops from root (for O(depth) LCA checkout)

    kind:         Undo_Kind,
    id:           Stream_Id,
    before:       TSN_Stream,
    after:        TSN_Stream,
    timestamp_ms: f64,
}

Undo_Tree :: struct {
    nodes: []Undo_Node, // Startup-allocated so App_State stays tiny
    count: u32,         // Starts at 1 (slot 0 = Root)
    head:  u32,         // Active commit index
}

undo_tree_init :: proc(t: ^Undo_Tree, capacity: u32 = UNDO_NODE_CAPACITY) {
    assert(capacity >= 4)
    t.nodes = make([]Undo_Node, capacity)
    t.nodes[0].kind = .Root
    t.count = 1
    t.head  = 0
}

undo_tree_shutdown :: proc(t: ^Undo_Tree) {
    delete(t.nodes)
    t^ = {}
}

// Rebase the active spine when pool fills (drops dead side-branches, keeps recent half of active path).
@(private = "file")
undo_tree_compact_active_branch :: proc(t: ^Undo_Tree) {
    cap_u32 := u32(len(t.nodes))
    keep_max := max(cap_u32 / 2, u32(1))

    // Walk backwards from head -> root collecting up to keep_max commits.
    chain := make([]Undo_Node, keep_max, context.temp_allocator)
    kept := u32(0)
    cur := t.head
    for _ in 0 ..< keep_max {
        if cur == 0 do break
        chain[kept] = t.nodes[cur]
        kept += 1
        cur = t.nodes[cur].parent
    }

    // Rebuild pool with root at 0 and active commits 1..kept in chronological order.
    t.nodes[0] = Undo_Node{ kind = .Root }
    for i in u32(0) ..< kept {
        dst_idx := i + 1
        src     := chain[kept - 1 - i]
        src.parent       = dst_idx - 1
        src.depth        = dst_idx
        src.child_first  = dst_idx + 1 if (i + 1 < kept) else 0
        src.child_latest = src.child_first
        src.sibling_next = 0
        t.nodes[dst_idx] = src
    }
    if kept > 0 {
        t.nodes[0].child_first  = 1
        t.nodes[0].child_latest = 1
    }
    t.count = kept + 1
    t.head  = kept
}

undo_tree_commit :: proc(t: ^Undo_Tree, kind: Undo_Kind, id: Stream_Id, before, after: TSN_Stream, now_ms: f64) -> u32 {
    // Coalesce rapid edits on the same stream ONLY if head is a leaf (never rewrite branch points).
    if t.head != 0 && kind == .Update_Stream {
        cur := &t.nodes[t.head]
        if cur.kind == .Update_Stream &&
           cur.id == id &&
           cur.child_first == 0 &&
           (now_ms - cur.timestamp_ms) <= UNDO_COALESCE_WINDOW_MS {
            cur.after        = after
            cur.timestamp_ms = now_ms
            return t.head
        }
    }

    if t.count >= u32(len(t.nodes)) {
        undo_tree_compact_active_branch(t)
    }

    idx := t.count
    t.count += 1

    parent := &t.nodes[t.head]
    t.nodes[idx] = Undo_Node{
        parent       = t.head,
        sibling_next = parent.child_first,
        depth        = parent.depth + 1,
        kind         = kind,
        id           = id,
        before       = before,
        after        = after,
        timestamp_ms = now_ms,
    }
    parent.child_first  = idx
    parent.child_latest = idx
    t.head              = idx
    return idx
}

undo_tree_can_undo :: proc(t: ^Undo_Tree) -> bool { return t.head != 0 }
undo_tree_can_redo :: proc(t: ^Undo_Tree) -> bool { return t.nodes[t.head].child_latest != 0 }

// =================================================================================================
// Pure-Data Project Model
// =================================================================================================

Project_Model :: struct {
    streams:         []Stream_Slot,
    active_ids:      []Stream_Id, // Dense live list for O(1) table indexing
    active_count:    u32,
    next_alloc_hint: u32,
    selected_stream: Stream_Id,
    revision:        u64,
    history:         Undo_Tree,
    clock_start:     time.Tick,
}

model_now_ms :: proc(m: ^Project_Model) -> f64 {
    return time.duration_milliseconds(time.tick_diff(m.clock_start, time.tick_now()))
}

model_init :: proc(m: ^Project_Model, capacity := MODEL_STREAM_CAPACITY_DEFAULT, seed_count := MODEL_SEED_COUNT_DEFAULT) {
    assert(capacity > 0 && seed_count <= capacity)
    m^ = {}
    m.streams     = make([]Stream_Slot, capacity)
    m.active_ids  = make([]Stream_Id, capacity)
    m.clock_start = time.tick_now()
    undo_tree_init(&m.history)

    shapers := [?]TSN_Shaper_Kind{ .TAS_802_1Qbv, .CBS_802_1Qav, .ATS_802_1Qcr, .Strict_Priority }
    periods := [?]u32{ 250, 500, 1000, 2000, 4000, 10000 }
    frames  := [?]u32{ 128, 256, 512, 1024, 1500 }

    for i in u32(0) ..< seed_count {
        name_str := fmt.tprintf("PLC_Axis_%04d_Cyclic", i + 1)
        period   := periods[i % u32(len(periods))]
        // Seed occasional intentional jitter violations so the Checks worker finds real diagnostics.
        jitter := f32(period) * 0.0001
        if i % 37 == 5 {
            jitter = f32(period) * 0.0008 // Past 50% period limit -> Error
        }
        stream := TSN_Stream{
            name            = fw.text_buf_make(64, name_str),
            period_us       = period,
            max_frame_bytes = frames[i % u32(len(frames))],
            pcp             = 7 - (i % 6),
            jitter_ms       = jitter,
            shaper          = shapers[i % u32(len(shapers))],
            enabled         = (i % 19 != 0),
        }
        id := model_alloc_slot(m, stream)
        if i == 0 {
            m.selected_stream = id
        }
    }
    m.revision = 1
}

model_shutdown :: proc(m: ^Project_Model) {
    undo_tree_shutdown(&m.history)
    delete(m.streams)
    delete(m.active_ids)
    m^ = {}
}

@(require_results)
model_get_stream :: proc(m: ^Project_Model, id: Stream_Id) -> ^TSN_Stream {
    if id.gen == 0 || int(id.index) >= len(m.streams) do return nil
    slot := &m.streams[id.index]
    if !slot.occupied || slot.gen != id.gen do return nil
    return &slot.data
}

@(private = "file")
model_alloc_slot :: proc(m: ^Project_Model, data: TSN_Stream) -> Stream_Id {
    cap_u32 := u32(len(m.streams))
    for step in u32(0) ..< cap_u32 {
        i    := (m.next_alloc_hint + step) % cap_u32
        slot := &m.streams[i]
        if !slot.occupied {
            slot.gen += 1
            if slot.gen == 0 do slot.gen = 1
            slot.occupied     = true
            slot.data         = data
            m.next_alloc_hint = (i + 1) % cap_u32
            id := Stream_Id{ index = i, gen = slot.gen }
            m.active_ids[m.active_count] = id
            m.active_count += 1
            return id
        }
    }
    return {}
}

@(private = "file")
model_rebuild_active_ids :: proc(m: ^Project_Model) {
    m.active_count = 0
    for i in 0 ..< len(m.streams) {
        slot := &m.streams[i]
        if slot.occupied {
            m.active_ids[m.active_count] = Stream_Id{ index = u32(i), gen = slot.gen }
            m.active_count += 1
        }
    }
    // Keep selection valid if the active stream was deleted.
    if model_get_stream(m, m.selected_stream) == nil {
        m.selected_stream = m.active_ids[0] if m.active_count > 0 else Stream_Id{}
    }
}

@(private = "file")
model_apply_node_delta :: proc(m: ^Project_Model, node: ^Undo_Node, forward: bool) {
    slot := &m.streams[node.id.index]
    switch node.kind {
    case .Root:
    case .Update_Stream:
        slot.data = node.after if forward else node.before
        m.selected_stream = node.id
    case .Add_Stream:
        slot.gen      = node.id.gen
        slot.occupied = forward
        if forward {
            slot.data = node.after
            m.selected_stream = node.id
        }
        model_rebuild_active_ids(m)
    case .Delete_Stream:
        slot.gen      = node.id.gen
        slot.occupied = !forward
        if !forward {
            slot.data = node.before
            m.selected_stream = node.id
        }
        model_rebuild_active_ids(m)
    }
}

// Executes one command; returns true if document data changed (should bump revision & re-run checks).
model_apply_command :: proc(m: ^Project_Model, cmd: App_Command, now_ms: f64) -> (data_changed: bool) {
    switch c in cmd {
    case Cmd_Select_Stream:
        if model_get_stream(m, c.id) != nil {
            m.selected_stream = c.id
        }
    case Cmd_Update_Stream:
        if cur := model_get_stream(m, c.id); cur != nil && c.before != c.after {
            cur^ = c.after
            undo_tree_commit(&m.history, .Update_Stream, c.id, c.before, c.after, now_ms)
            m.revision += 1
            data_changed = true
        }
    case Cmd_Add_Stream:
        id := model_alloc_slot(m, c.initial)
        if id.gen != 0 {
            m.selected_stream = id
            undo_tree_commit(&m.history, .Add_Stream, id, {}, c.initial, now_ms)
            m.revision += 1
            data_changed = true
        }
    case Cmd_Delete_Stream:
        if cur := model_get_stream(m, c.id); cur != nil {
            before := cur^
            m.streams[c.id.index].occupied = false
            model_rebuild_active_ids(m)
            undo_tree_commit(&m.history, .Delete_Stream, c.id, before, {}, now_ms)
            m.revision += 1
            data_changed = true
        }
    case Cmd_Undo:
        if m.history.head != 0 {
            node := &m.history.nodes[m.history.head]
            m.history.nodes[node.parent].child_latest = m.history.head
            m.history.head = node.parent
            model_apply_node_delta(m, node, forward = false)
            m.revision += 1
            data_changed = true
        }
    case Cmd_Redo:
        child := m.history.nodes[m.history.head].child_latest
        if child != 0 {
            m.history.head = child
            model_apply_node_delta(m, &m.history.nodes[child], forward = true)
            m.revision += 1
            data_changed = true
        }
    }
    return data_changed
}

@(test)
test_model_undo_tree_branching_and_coalesce :: proc(t: ^testing.T) {
    m: Project_Model
    model_init(&m, capacity = 32, seed_count = 4)
    defer model_shutdown(&m)

    id := m.selected_stream
    orig := model_get_stream(&m, id)^

    // 1. Two rapid edits within 500ms coalesce into ONE commit.
    e1 := orig; e1.period_us = 2000
    e2 := orig; e2.period_us = 4000
    testing.expect(t, model_apply_command(&m, Cmd_Update_Stream{ id, orig, e1 }, now_ms = 100.0))
    testing.expect(t, model_apply_command(&m, Cmd_Update_Stream{ id, e1, e2 }, now_ms = 250.0))
    testing.expect_value(t, m.history.count, u32(2)) // Root + 1 coalesced commit
    testing.expect_value(t, model_get_stream(&m, id).period_us, u32(4000))

    // 2. Undo returns bit-exact original; Redo returns 4000.
    testing.expect(t, model_apply_command(&m, Cmd_Undo{}, now_ms = 300.0))
    testing.expect_value(t, model_get_stream(&m, id).period_us, orig.period_us)
    testing.expect(t, model_apply_command(&m, Cmd_Redo{}, now_ms = 350.0))
    testing.expect_value(t, model_get_stream(&m, id).period_us, u32(4000))

    // 3. Undo then make a DIFFERENT edit -> branches without destroying the 4000 commit!
    testing.expect(t, model_apply_command(&m, Cmd_Undo{}, now_ms = 400.0))
    branch := orig; branch.period_us = 8000
    testing.expect(t, model_apply_command(&m, Cmd_Update_Stream{ id, orig, branch }, now_ms = 1200.0))
    testing.expect_value(t, m.history.count, u32(3))            // Root + branch A (1) + branch B (2)
    testing.expect_value(t, m.history.nodes[0].child_latest, u32(2))
    testing.expect_value(t, m.history.nodes[2].sibling_next, u32(1)) // Old branch preserved!

    // 4. Delete + Undo resurrects the exact same Stream_Id (index + gen).
    testing.expect(t, model_apply_command(&m, Cmd_Delete_Stream{ id }, now_ms = 2000.0))
    testing.expect(t, model_get_stream(&m, id) == nil)
    testing.expect_value(t, m.active_count, u32(3))

    testing.expect(t, model_apply_command(&m, Cmd_Undo{}, now_ms = 2100.0))
    resurrected := model_get_stream(&m, id)
    testing.expect(t, resurrected != nil && resurrected.period_us == 8000)
    testing.expect_value(t, m.active_count, u32(4))
}
