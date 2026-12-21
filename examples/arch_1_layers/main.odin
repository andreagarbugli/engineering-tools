package main

import "core:fmt"
import fw "../../framework"

// =================================================================================================
// Architecture Demo 1: 4-Layer Lifetime Split (Document -> Derived Cache -> View State -> UI)
// Build & run: `build.bat arch && build\arch_1_layers.exe`
// =================================================================================================

CHANNEL_COUNT :: 8

// Layer 1 — Document (Source of Truth): saved to disk, undoable, owns monotonic `generation`.
Document :: struct {
	generation:     u64,
	rates_hz:       [CHANNEL_COUNT]f32,
	limit_total_hz: f32,
}

// Layer 2 — Derived Cache: recomputed ONLY when `built_gen != doc.generation`. Never saved/undone.
Derived_Cache :: struct {
	built_gen:       u64,
	recompute_count: u32,
	total_hz:        f32,
	peak_hz:         f32,
	peak_channel:    int,
	overloaded:      bool,
}

// Layer 3 — View / Session State: camera, filter, sort, zoom. Changing this NEVER invalidates Layer 2!
View_State :: struct {
	min_filter_hz:  f32,
	bar_scale:      f32,
	highlight_peak: bool,
	sort_desc:      bool,
}

// Layer 4 — Ephemeral UI State lives inside `fw.App` (`hot_id`, `active_id`, `focus_id`).
App_State :: struct {
	doc:     Document,
	derived: Derived_Cache,
	view:    View_State,
}

// Pure O(N) rebuild guarded by a single integer comparison (`built_gen != doc.generation`).
sync_derived_cache :: proc(doc: ^Document, cache: ^Derived_Cache) {
	if cache.built_gen == doc.generation do return

	total: f32 = 0
	peak:  f32 = 0
	peak_idx  := 0
	for rate_hz, idx in doc.rates_hz {
		total += rate_hz
		if rate_hz > peak {
			peak     = rate_hz
			peak_idx = idx
		}
	}
	cache.total_hz         = total
	cache.peak_hz          = peak
	cache.peak_channel     = peak_idx
	cache.overloaded       = total > doc.limit_total_hz
	cache.built_gen        = doc.generation
	cache.recompute_count += 1
}

arch_frame :: proc(host: ^fw.App, state: ^App_State) {
	if fw.input_consume_key_press(&host.os.events, .Escape) {
		host.os.should_quit = true
		return
	}

	sync_derived_cache(&state.doc, &state.derived)
	kit := fw.app_kit(host)

	if fw.kit_col(kit, { id = "root", width = fw.size_grow(), height = fw.size_grow(), pad_px = { 18, 16 }, gap_px = 12, flags = { .Scroll_Y } }) {
		if fw.kit_row(kit, { id = "hdr", width = fw.size_grow(), gap_px = 8, cross_align = .Center }) {
			fw.kit_heading(kit, "1. 4-Layer Lifetime Split (Document / Derived / View / UI)", 15.0)
			fw.kit_spacer(kit)
			fw.kit_badge(kit, fmt.tprintf("doc.gen = %d", state.doc.generation), .Accent)
			fw.kit_badge(kit, fmt.tprintf("recomputes = %d", state.derived.recompute_count), .Warn if state.derived.overloaded else .Neutral)
		}
		fw.kit_paragraph(kit, "Drag View controls on the right: `recomputes` stays frozen because Layer 3 never touches Layer 1/2. Edit any Document rate on the left: `doc.gen` bumps and Derived rebuilds once.", .Secondary)

		if fw.kit_row(kit, { id = "cols", width = fw.size_grow(), gap_px = 12 }) {
			// Left card: Layer 1 (Document) mutations
			if fw.kit_card(kit, { id = "doc_card", width = fw.size_grow(), pad_px = { 14, 12 }, gap_px = 8 }) {
				fw.kit_heading(kit, "Layer 1: Document (Source of Truth)", 13.0)
				if fw.kit_slider(kit, "limit", &state.doc.limit_total_hz, f32(200), f32(1200), "Budget %.0f Hz") {
					state.doc.generation += 1
				}
				fw.kit_divider(kit)
				for idx in 0 ..< CHANNEL_COUNT {
					if fw.kit_row(kit, { id = fmt.tprintf("ch_%d", idx), width = fw.size_grow(), gap_px = 8, cross_align = .Center }) {
						fw.kit_mono_f(kit, "CH%d", idx, tone = .Dim, size_px = 11.5)
						if fw.kit_slider(kit, fmt.tprintf("r_%d", idx), &state.doc.rates_hz[idx], f32(10), f32(200), "%.0f Hz") {
							state.doc.generation += 1
						}
					}
				}
			}

			// Right column: Layer 2 (Derived readout) + Layer 3 (View controls)
			if fw.kit_col(kit, { id = "right", width = fw.size_grow(), gap_px = 12 }) {
				if fw.kit_card(kit, { id = "derived_card", width = fw.size_grow(), pad_px = { 14, 12 }, gap_px = 6 }) {
					fw.kit_heading(kit, "Layer 2: Derived Cache (Read-Only)", 13.0)
					util := state.derived.total_hz / max(state.doc.limit_total_hz, 1.0)
					fw.kit_progress_bar(kit, util, fmt.tprintf("Bus Load %.0f / %.0f Hz", state.derived.total_hz, state.doc.limit_total_hz))
					fw.kit_mono_f(kit, "Peak: CH%d (%.0f Hz)  |  Status: %s", state.derived.peak_channel, state.derived.peak_hz, "OVERLOAD" if state.derived.overloaded else "OK", tone = .Accent if state.derived.overloaded else .Secondary, size_px = 11.5)
				}

				if fw.kit_card(kit, { id = "view_card", width = fw.size_grow(), pad_px = { 14, 12 }, gap_px = 8 }) {
					fw.kit_heading(kit, "Layer 3: View State (0 Derived Recomputes)", 13.0)
					_ = fw.kit_slider(kit, "flt", &state.view.min_filter_hz, f32(0), f32(180), "Min %.0f Hz")
					_ = fw.kit_slider(kit, "scl", &state.view.bar_scale, f32(0.5), f32(2.0), "Zoom %.2fx")
					if fw.kit_row(kit, { id = "v_toggles", width = fw.size_grow(), gap_px = 12, flags = { .Wrap_Children } }) {
						fw.kit_switch(kit, "Highlight Peak", &state.view.highlight_peak)
						fw.kit_switch(kit, "Sort Descending", &state.view.sort_desc)
					}
					fw.kit_divider(kit)

					// View-only index order (no mutation to Document)
					order: [CHANNEL_COUNT]int
					for idx in 0 ..< CHANNEL_COUNT do order[idx] = idx
					if state.view.sort_desc {
						for outer in 0 ..< CHANNEL_COUNT {
							for inner in outer + 1 ..< CHANNEL_COUNT {
								if state.doc.rates_hz[order[inner]] > state.doc.rates_hz[order[outer]] {
									order[outer], order[inner] = order[inner], order[outer]
								}
							}
						}
					}
					for idx in order {
						rate_hz := state.doc.rates_hz[idx]
						if rate_hz < state.view.min_filter_hz do continue
						is_peak := state.view.highlight_peak && idx == state.derived.peak_channel
						frac    := clamp((rate_hz / 200.0) * state.view.bar_scale, 0.0, 1.0)
						tag     := fmt.tprintf("CH%d: %.0f Hz%s", idx, rate_hz, "  [PEAK]" if is_peak else "")
						if fw.kit_row(kit, { id = fmt.tprintf("b_%d", idx), width = fw.size_grow() }) {
							fw.kit_progress_bar(kit, frac, tag)
						}
					}
				}
			}
		}
	}
}

main :: proc() {
	host: fw.App
	if !fw.app_init(&host, { width_px = 960, height_px = 580, title = "Arch 1 — 4-Layer Lifetime Split" }) {
		return
	}
	defer fw.app_shutdown(&host)

	state := App_State{
		doc  = { generation = 1, rates_hz = { 45, 110, 60, 165, 30, 95, 140, 75 }, limit_total_hz = 780 },
		view = { bar_scale = 1.0, highlight_peak = true },
	}
	fw.app_run(&host, &state, arch_frame)
}
