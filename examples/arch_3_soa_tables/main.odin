package main

import "core:fmt"
import fw "../../framework"
import "../../framework/base"
import "../../framework/ui"
import "../../framework/kit"

// =================================================================================================
// Architecture Demo 3: Typed Generational Slot-Map + Hot/Cold SoA + Sparse Selection Bitmask
// Build & run: `.\build.bat arch_3`, then `build\debug\arch\arch_3_soa_tables.exe`
// =================================================================================================

NODE_CAP :: 64 // Fits cleanly in a single `u64` sparse selection bitmask!

// Value handle (0 = NIL, never a raw pointer -> deleting/reusing a slot invalidates old handles).
Node_Handle :: struct {
	slot: u16, // 1..NODE_CAP-1 (0 reserved as NIL sentinel)
	gen:  u16,
}

Node_Cold :: struct {
	name:  base.Text_Buf(24),
	group: string,
}

// ECS-Lite: hot numeric arrays sit contiguous for fast scans; cold UI text stays out of L1 cache!
Node_Table :: struct {
	// Hot SoA (touched by simulations / batch math / overload scans)
	alive:    [NODE_CAP]bool,
	gen:      [NODE_CAP]u16,
	rate_hz:  [NODE_CAP]f32,
	load_pct: [NODE_CAP]f32,

	// Cold AoS (touched only when rendering visible rows)
	cold:     [NODE_CAP]Node_Cold,

	// Sparse ECS-style overlay: 1 bit per slot (8 bytes total for 64 entities!)
	selected_mask: u64,
	live_count:    int,
	next_serial:   int,
}

table_valid :: proc(tbl: ^Node_Table, h: Node_Handle) -> bool {
	return h.slot > 0 && int(h.slot) < NODE_CAP && tbl.alive[h.slot] && tbl.gen[h.slot] == h.gen
}

table_spawn :: proc(tbl: ^Node_Table, rate_hz, load_pct: f32, group: string) -> Node_Handle {
	for slot in u16(1) ..< u16(NODE_CAP) {
		if !tbl.alive[slot] {
			tbl.next_serial += 1
			tbl.alive[slot]    = true
			tbl.gen[slot]      = max(tbl.gen[slot], 1)
			tbl.rate_hz[slot]  = rate_hz
			tbl.load_pct[slot] = load_pct
			tbl.cold[slot]     = { name = base.text_buf_make(24, fmt.tprintf("PLC_Node_%02d", tbl.next_serial)), group = group }
			tbl.live_count    += 1
			return Node_Handle{ slot = slot, gen = tbl.gen[slot] }
		}
	}
	return {}
}

table_destroy_slot :: proc(tbl: ^Node_Table, slot: u16) {
	if slot == 0 || int(slot) >= NODE_CAP || !tbl.alive[slot] do return
	tbl.cold[slot]     = {}
	tbl.alive[slot]    = false
	tbl.gen[slot]     += 1 // Immediately invalidates every stale handle pointing to this slot!
	tbl.selected_mask &= ~(u64(1) << slot)
	tbl.live_count    -= 1
}

// Hot-only scan: reads ONLY `alive[]` + `load_pct[]` — never pulls `cold[]` strings into cache!
table_hot_scan :: proc(tbl: ^Node_Table) -> (avg_load: f32, overloaded: int) {
	sum: f32 = 0
	for slot in 1 ..< NODE_CAP {
		if !tbl.alive[slot] do continue
		sum += tbl.load_pct[slot]
		if tbl.load_pct[slot] > 80.0 do overloaded += 1
	}
	if tbl.live_count > 0 do avg_load = sum / f32(tbl.live_count)
	return avg_load, overloaded
}

App_State :: struct {
	tbl:          Node_Table,
	pinned_probe: Node_Handle, // Held across delete/respawn to prove generational safety!
}

arch_frame :: proc(host: ^fw.App, state: ^App_State) {
	k := fw.app_kit(host)
	avg_load, overloaded := table_hot_scan(&state.tbl)
	probe_valid          := table_valid(&state.tbl, state.pinned_probe)

	if kit.col(k, { id = "root", width = ui.size_grow(), height = ui.size_grow(), pad_lp = { 18, 16 }, gap_lp = 10 }) {
		if kit.row(k, { id = "hdr", width = ui.size_grow(), gap_lp = 8, cross_align = .Center }) {
			kit.heading(k, "3. Generational Slot-Map + Hot/Cold SoA + Bitmask Overlay", 15.0)
			kit.spacer(k)
			kit.badge(k, fmt.tprintf("Live %d/%d", state.tbl.live_count, NODE_CAP - 1), .Accent)
			kit.badge(k, fmt.tprintf("Avg %.0f%% | >80%%: %d", avg_load, overloaded), .Danger if overloaded > 0 else .Neutral)
		}
		kit.paragraph(k, "Select rows (u64 bitmask), delete them, then Spawn to see freed slots reused with an incremented generation — the Pinned Handle Probe catches stale references safely.", .Secondary)

		// Action bar
		if kit.row(k, { id = "bar", width = ui.size_grow(), gap_lp = 8, cross_align = .Center, flags = { .Wrap_Children } }) {
			if kit.button(k, "+ Spawn Node", { variant = .Primary, size = .Sm }).clicked {
				_ = table_spawn(&state.tbl, 100.0 + f32((state.tbl.next_serial * 37) % 400), 35.0 + f32((state.tbl.next_serial * 19) % 55), "Motion")
			}
			if kit.button(k, "Batch +10% Load (Selected)", { disabled = state.tbl.selected_mask == 0, size = .Sm }).clicked {
				for slot in u16(1) ..< u16(NODE_CAP) {
					if (state.tbl.selected_mask & (u64(1) << slot)) != 0 && state.tbl.alive[slot] {
						state.tbl.load_pct[slot] = min(state.tbl.load_pct[slot] + 10.0, 100.0)
					}
				}
			}
			if kit.button(k, "Delete Selected", { disabled = state.tbl.selected_mask == 0, variant = .Danger, size = .Sm }).clicked {
				for slot in u16(1) ..< u16(NODE_CAP) {
					if (state.tbl.selected_mask & (u64(1) << slot)) != 0 {
						table_destroy_slot(&state.tbl, slot)
					}
				}
			}
			kit.spacer(k)
			probe_str := fmt.tprintf("Pinned (slot=%d,gen=%d): %s", state.pinned_probe.slot, state.pinned_probe.gen, "VALID" if probe_valid else "STALE!")
			kit.badge(k, probe_str, .Accent if probe_valid else .Danger)
		}

		// Dense scrollable row list reading cold strings only for visible alive slots
		if kit.card(k, { id = "list", width = ui.size_grow(), height = ui.size_grow(), pad_lp = { 12, 10 }, gap_lp = 6, flags = { .Scroll_Y } }) {
			for slot in u16(1) ..< u16(NODE_CAP) {
				if !state.tbl.alive[slot] do continue
				sel := (state.tbl.selected_mask & (u64(1) << slot)) != 0
				if kit.row(k, { id = fmt.tprintf("row_%d", slot), width = ui.size_grow(), gap_lp = 10, cross_align = .Center }) {
					if kit.checkbox(k, fmt.tprintf("##sel_%d", slot), &sel).clicked {
						if sel do state.tbl.selected_mask |= (u64(1) << slot)
						else   do state.tbl.selected_mask &= ~(u64(1) << slot)
					}
					kit.mono_f(k, "[s=%02d g=%d]", slot, state.tbl.gen[slot], tone = .Dim, size_lp = 11.0)
					kit.label(k, base.text_buf_str(&state.tbl.cold[slot].name), .Primary)
					kit.badge(k, state.tbl.cold[slot].group, .Neutral)
					kit.spacer(k)
					kit.mono_f(k, "%.0f Hz | %.0f%%", state.tbl.rate_hz[slot], state.tbl.load_pct[slot], tone = .Accent if state.tbl.load_pct[slot] > 80 else .Secondary, size_lp = 11.5)
					if kit.button(k, fmt.tprintf("Pin##p_%d", slot), { size = .Sm }).clicked {
						state.pinned_probe = Node_Handle{ slot = slot, gen = state.tbl.gen[slot] }
					}
				}
			}
		}
	}
}

main :: proc() {
	host: fw.App
	if !fw.app_init(&host, { width = ui.size_lp(960), height = ui.size_lp(540), title = "Arch 3 — Generational SoA & Sparse Bitmask", options = { .Quit_On_Escape } }) {
		return
	}
	defer fw.app_shutdown(&host)

	state: App_State
	state.pinned_probe = table_spawn(&state.tbl, 250, 42, "Servo")
	_ = table_spawn(&state.tbl, 500, 68, "Servo")
	_ = table_spawn(&state.tbl, 100, 86, "Vision")
	_ = table_spawn(&state.tbl, 1000, 55, "Safety")
	_ = table_spawn(&state.tbl, 200, 74, "PLC")

	fw.app_run(&host, &state, arch_frame)
}
