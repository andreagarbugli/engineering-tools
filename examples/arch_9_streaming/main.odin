package main

import "core:fmt"
import "core:math"
import "core:sync"
import "core:thread"
import "core:time"
import "../../framework/base"
import "../../framework/ui"
import "../../framework/kit"
import "../../framework/app"

// =================================================================================================
// Architecture Demo 9: Streaming (Tile Pyramid + Fixed Cache + Short Request Queue)
// Build & run: `.\build.bat arch_9`, then `build\debug\arch\arch_9_streaming.exe`
// =================================================================================================
// A recording of 4 billion samples, 16 GB, looked at with a cache of less than 1 MB. What the window shows decides what is loaded:
//
//   Pyramid   Level 0 is the samples. Each level above joins two columns into one, lowest and highest value.
//             So the picture costs the same at any zoom, and a spike of one sample never disappears
//   Cache     A fixed number of tiles. A new one takes the place of the one not used for the longest time
//   Queue     At most a few tiles on their way. Each frame asks again for what it misses *now*, so nothing has to be
//             cancelled when the user has already gone somewhere else
//   Fallback  While a tile is missing, a coarser one shows the same place. The coarsest is always there
//
// The same with 3D models: apps/demo_bim. There the finished tiles also go to the GPU, a few MB per frame.

SAMPLE_COUNT      :: i64(1) << 32 // 72 minutes
SAMPLE_RATE_HZ    :: 1_000_000
TILE_COLUMN_SHIFT :: 9
TILE_COLUMN_COUNT :: 1 << TILE_COLUMN_SHIFT
LEVEL_COUNT       :: 24 // The top one covers everything with one tile
TILE_COUNT_MAX    :: 192
IN_FLIGHT_MAX     :: 4 // Power of 2
#assert(i64(TILE_COLUMN_COUNT) << (LEVEL_COUNT - 1) == SAMPLE_COUNT)

SPIKE_BLOCK_SHIFT :: 26 // One spike somewhere in each 67 s
SPIKE_COUNT       :: SAMPLE_COUNT >> SPIKE_BLOCK_SHIFT
PEEK_COUNT_MAX    :: 64
LINE_MIN_PX       :: f64(3) // Samples further apart than this: a line between them instead of columns
ZOOM_LP_MAX       :: f64(40)

Tile_Key :: struct {
	level: i32,
	index: i32, // Position in its level: it covers TILE_COLUMN_COUNT << level samples from there
}

Tile_State :: enum u8 { Empty, Loading, Ready }

Column :: [2]f32 // Lowest and highest value

Tile :: struct {
	key:        Tile_Key,
	state:      Tile_State,
	used_frame: u64,
	columns:    [TILE_COLUMN_COUNT]Column, // The loader's while .Loading, the main thread's otherwise
}

Request :: struct {
	slot: i32,
	key:  Tile_Key,
}

App_State :: struct {
	host:           ^app.App,
	view:           ui.Canvas_View, // World x = sample number
	is_view_set:    bool,
	spike_idx:      i64,

	tiles:          [TILE_COUNT_MAX]Tile,
	frame:          u64,
	in_flight:      int,
	loaded_count:   int, // Since the start
	missing_count:  int, // Tiles the last frame would have liked to show
	drawn_count:    int, // Columns

	requests:       base.SPSC_Ring(Request, IN_FLIGHT_MAX),
	finished:       base.SPSC_Ring(i32, IN_FLIGHT_MAX), // Slots
	delay_ms:       i32, // Atomic: a slow disk
	wake_sema:      sync.Sema,
	quit_flag:      bool, // Atomic
}

// =================================================================================================
// The recording. Made up here; a real one is read from the pyramid that was calculated once, at import
// =================================================================================================

@(require_results)
spike_sample :: proc(block: i64) -> i64 {
	mixed := u64(block + 1) * 0x9E37_79B9_7F4A_7C15
	return block << SPIKE_BLOCK_SHIFT + i64(mixed >> (64 - SPIKE_BLOCK_SHIFT))
}

@(require_results)
signal_smooth :: proc(sample: i64) -> f32 {
	turns :: proc(sample: i64, hz: f64) -> f64 { return math.mod(f64(sample) * hz / SAMPLE_RATE_HZ, 1) * math.TAU }
	slow   := 0.30 * math.sin(turns(sample, 0.0011)) + 0.12 * math.sin(turns(sample, 0.017))
	loud   := 0.12 + 0.08 * math.sin(turns(sample, 0.0042))
	return f32(slow + loud * math.sin(turns(sample, 1003)))
}

@(require_results)
recording_column :: proc(first, count: i64) -> (column: Column) {
	column = { max(f32), min(f32) }
	peeks := min(count, PEEK_COUNT_MAX)
	for peek in 0 ..< peeks {
		value := signal_smooth(first + peek * (count / peeks))
		column = { min(column[0], value), max(column[1], value) }
	}
	// Exact, because a column is never longer than a block
	for block in first >> SPIKE_BLOCK_SHIFT ..= (first + count - 1) >> SPIKE_BLOCK_SHIFT {
		if at := spike_sample(block); at >= first && at < first + count do column = { 1 if count == 1 else column[0], 1 }
	}
	return column
}

// One thread, one tile at a time. Sleeps while nothing is asked for.
loader_proc :: proc(thr: ^thread.Thread) {
	state := cast(^App_State)thr.data
	for {
		sync.sema_wait(&state.wake_sema)
		if sync.atomic_load_explicit(&state.quit_flag, .Acquire) do break
		request, ok := base.spsc_pop(&state.requests)
		if !ok do continue
		time.sleep(time.Duration(sync.atomic_load_explicit(&state.delay_ms, .Relaxed)) * time.Millisecond)
		first := i64(request.key.index) << u32(request.key.level + TILE_COLUMN_SHIFT)
		count := i64(1) << u32(request.key.level)
		for &column, idx in state.tiles[request.slot].columns do column = recording_column(first + i64(idx) * count, count)
		pushed := base.spsc_push(&state.finished, request.slot)
		assert(pushed) // IN_FLIGHT_MAX fit
		app.wake(state.host)
	}
}

// =================================================================================================
// The cache, main thread only
// =================================================================================================

@(require_results)
tile_find :: proc(state: ^App_State, key: Tile_Key) -> ^Tile {
	for &tile in state.tiles do if tile.state != .Empty && tile.key == key do return &tile
	return nil
}

// Asks for a tile unless it is there, on its way, or the queue is full. Then the next frame asks again.
tile_want :: proc(state: ^App_State, key: Tile_Key) {
	if key.index < 0 || i64(key.index) >= SAMPLE_COUNT >> u32(key.level + TILE_COLUMN_SHIFT) do return
	if tile := tile_find(state, key); tile != nil {
		tile.used_frame = state.frame
		return
	}
	if state.in_flight == IN_FLIGHT_MAX do return
	oldest: ^Tile
	slot:   int
	for &tile, idx in state.tiles {
		if tile.state == .Loading || (tile.state == .Ready && tile.used_frame == state.frame) do continue
		if oldest == nil || tile.used_frame < oldest.used_frame do oldest, slot = &tile, idx
	}
	if oldest == nil do return
	oldest.key, oldest.state, oldest.used_frame = key, .Loading, state.frame // From here on the loader's
	pushed := base.spsc_push(&state.requests, Request{ i32(slot), key })
	assert(pushed)
	state.in_flight += 1
	sync.sema_post(&state.wake_sema)
}

// The tile itself or the finest coarser one. nil only before the very first tile.
@(require_results)
tile_best :: proc(state: ^App_State, key: Tile_Key) -> (tile: ^Tile, levels_up: u32) {
	for up in 0 ..< u32(LEVEL_COUNT - int(key.level)) {
		tile = tile_find(state, { key.level + i32(up), key.index >> up })
		if tile != nil && tile.state == .Ready {
			tile.used_frame = state.frame
			return tile, up
		}
	}
	return nil, 0
}

// Which tiles does this view need? A column is one to two pixels wide, unless there is nothing finer.
@(require_results)
view_tiles :: proc(transform: ui.Canvas_Transform) -> (level: i32, first, last: i32) {
	samples_per_px := 1 / transform.px_per_unit.x
	level           = i32(clamp(math.ceil(math.log2(samples_per_px)), 0, LEVEL_COUNT - 1))
	tile_samples   := f64(i64(TILE_COLUMN_COUNT) << u32(level))
	index_max      := f64(SAMPLE_COUNT >> u32(level + TILE_COLUMN_SHIFT) - 1)
	first           = i32(clamp(math.floor(transform.origin_world.x / tile_samples), 0, index_max))
	last            = i32(clamp(math.floor((transform.origin_world.x + f64(transform.size_px.x) * samples_per_px) / tile_samples), 0, index_max))
	return level, first, last
}

cache_update :: proc(state: ^App_State, transform: ui.Canvas_Transform) {
	state.frame += 1
	for _ in 0 ..< IN_FLIGHT_MAX {
		slot := base.spsc_pop(&state.finished) or_break
		state.tiles[slot].state = .Ready
		state.in_flight        -= 1
		state.loaded_count     += 1
	}

	// The most important first, because the queue is short
	tile_want(state, { LEVEL_COUNT - 1, 0 })
	level, first, last := view_tiles(transform)
	for index in first ..= last do _, _ = tile_best(state, { level, index }) // What is on the screen must not be thrown out now
	for index in first ..= last do tile_want(state, { level, index })
	tile_want(state, { level, first - 1 }) // The neighbours, for the next pan
	tile_want(state, { level, last + 1 })
	if level + 1 < LEVEL_COUNT do for index in first >> 1 ..= last >> 1 do tile_want(state, { level + 1, index }) // For zooming out
}

// =================================================================================================
// The window
// =================================================================================================

recording_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
	state     := cast(^App_State)user_data
	theme     := &state.host.theme
	clip      := ui.canvas_clip_px(box)
	rect      := box.rect
	transform := ui.canvas_transform_make(state.view, rect, ctx.dpi_scale)
	y_of      :: proc(rect: base.Rect, value: f32) -> f32 { return rect.y_px + rect.height_px * (0.5 - value * 0.44) }

	state.drawn_count, state.missing_count = 0, 0
	level, first, last := view_tiles(transform)
	is_line  := level == 0 && transform.px_per_unit.x > LINE_MIN_PX
	before:     Column // The column on the left, to join them without a gap
	before_px:  f32
	has_before: bool
	for index in first ..= last {
		tile, up := tile_best(state, { level, index })
		if tile == nil || up > 0 do state.missing_count += 1
		if tile == nil do continue
		// Part of a coarser tile stands in for this one
		part        := i64(index & (1 << up - 1))
		column_from := part << TILE_COLUMN_SHIFT >> up
		column_to   := max((part + 1) << TILE_COLUMN_SHIFT >> up, column_from + 1)
		color       := theme.lime if up == 0 else theme.dim
		first_world := f64(i64(tile.key.index) << u32(tile.key.level + TILE_COLUMN_SHIFT))
		width_px    := transform.px_per_unit.x * f64(i64(1) << u32(tile.key.level))
		left_px     := (first_world - transform.origin_world.x) * transform.px_per_unit.x
		for column_idx in column_from ..< column_to {
			at_px  := left_px + f64(column_idx) * width_px
			if at_px + width_px < -width_px || at_px > f64(rect.width_px) + width_px do continue
			column := tile.columns[column_idx]
			x_px   := rect.x_px + f32(at_px + width_px * 0.5)
			if is_line && up == 0 {
				if has_before do ui.draw_line(ctx, { before_px, y_of(rect, before[0]) }, { x_px, y_of(rect, column[0]) }, 1.5 * ctx.dpi_scale, color, clip)
			} else {
				low, high := column[0], column[1]
				if has_before do low, high = min(low, before[1]), max(high, before[0])
				y_low, y_high := y_of(rect, low), y_of(rect, high)
				ui.draw_line(ctx, { x_px, y_high - 0.5 }, { x_px, y_low + 0.5 }, f32(width_px), color, clip)
			}
			before, before_px, has_before = column, x_px, true
			state.drawn_count += 1
		}
	}
}

view_fit :: proc(state: ^App_State, rect: base.Rect, dpi_scale: f32) {
	state.view.origin_world  = 0
	state.view.lp_per_unit.x = f64(rect.width_px / dpi_scale) / f64(SAMPLE_COUNT)
	state.is_view_set        = true
}

arch_frame :: proc(host: ^app.App, state: ^App_State, k: kit.Kit) {
	id       := ui.id_from_string(k.ui, "recording")
	rect, _  := ui.prev_rect(k.ui, id)
	width_lp := f64(max(rect.width_px, 1) / k.ui.dpi_scale)
	desc     := ui.Canvas_Desc{ zoom_axes = { .Row }, lp_per_unit_min = width_lp / f64(SAMPLE_COUNT), lp_per_unit_max = ZOOM_LP_MAX, left_pans = true }
	_         = ui.canvas_input(k.ui, id, &state.view, desc)
	if rect.width_px > 0 {
		if !state.is_view_set do view_fit(state, rect, k.ui.dpi_scale)
		state.view.lp_per_unit.x  = clamp(state.view.lp_per_unit.x, desc.lp_per_unit_min, desc.lp_per_unit_max) // The window may have grown
		state.view.origin_world.x = clamp(state.view.origin_world.x, 0, f64(SAMPLE_COUNT) - width_lp / state.view.lp_per_unit.x)
		state.view.origin_world.y = 0
		cache_update(state, ui.canvas_transform_make(state.view, rect, k.ui.dpi_scale))
	}
	seconds := width_lp / state.view.lp_per_unit.x / SAMPLE_RATE_HZ
	tile_count := 0
	for &tile in state.tiles do if tile.state == .Ready do tile_count += 1

	if kit.col(k, { id = "root", width = ui.size_grow(), height = ui.size_grow(), pad_lp = { 18, 16 }, gap_lp = 12 }) {
		if kit.row(k, { id = "hdr", width = ui.size_grow(), gap_lp = 8, cross_align = .Center }) {
			kit.heading(k, "9. Streaming: Tile Pyramid, Fixed Cache, Short Queue", 15.0)
			kit.spacer(k)
			kit.badge(k, "COMPLETE" if state.missing_count == 0 else "REFINING", .Success if state.missing_count == 0 else .Warn)
			kit.badge(k, fmt.tprintf("%d of %d tiles, %d KB", tile_count, TILE_COUNT_MAX, size_of(state.tiles) / 1024), .Neutral)
		}
		kit.paragraph(k, "The wheel zooms, a drag pans. 72 minutes at one million samples per second would be 16 GB. Every thin line up to the top is a spike of a single sample. Make the disk slow and jump to the next one: the UI never waits, coarse data (gray) gets fine as the tiles arrive.", .Secondary)

		if kit.row(k, { id = "bar", width = ui.size_grow(), gap_lp = 8, cross_align = .Center }) {
			if kit.button(k, "Everything", { size = .Sm }).clicked do view_fit(state, rect, k.ui.dpi_scale)
			if kit.button(k, "Next Spike", { variant = .Primary, size = .Sm }).clicked {
				state.view.lp_per_unit.x  = width_lp / 120
				state.view.origin_world.x = f64(spike_sample(state.spike_idx)) - 60
				state.spike_idx           = (state.spike_idx + 1) % SPIKE_COUNT
			}
			delays := [3]i32{ 0, 20, 200 }
			delay  := 0
			for value, idx in delays do if value == state.delay_ms do delay = idx
			if kit.segmented(k, "disk", { "Fast disk", "20 ms", "200 ms" }, &delay) do sync.atomic_store_explicit(&state.delay_ms, delays[delay], .Relaxed)
			kit.spacer(k)
			shown := fmt.tprintf("%.1f s", seconds) if seconds >= 1 else fmt.tprintf("%.3f ms", seconds * 1000)
			kit.mono_f(k, "%s shown | %d columns drawn, %d tiles missing | %d loaded, %d on their way", shown, state.drawn_count, state.missing_count, state.loaded_count, state.in_flight)
		}
		if kit.card(k, { id = "view", width = ui.size_grow(), height = ui.size_grow(), pad_lp = { 2, 2 } }) {
			if ui.box(k.ui, .Row, { id_override = id, flags = ui.CANVAS_FLAGS, width = ui.size_grow(), height = ui.size_grow(), custom_draw = recording_draw, custom_draw_data = state }) {}
		}
	}
}

loader_start :: proc(state: ^App_State) -> (worker: ^thread.Thread) {
	worker = thread.create(loader_proc)
	worker.data = state
	thread.start(worker)
	return worker
}

// Before app.shutdown: a late wake would go to a window that is gone.
loader_stop :: proc(state: ^App_State, worker: ^thread.Thread) {
	sync.atomic_store_explicit(&state.quit_flag, true, .Release)
	sync.sema_post(&state.wake_sema)
	thread.join(worker)
	thread.destroy(worker)
}

main :: proc() {
	host: app.App
	if !app.init(&host, { width = ui.size_lp(1060), height = ui.size_lp(500), title = "Arch 9 — Streaming", options = { .Quit_On_Escape } }) {
		return
	}
	defer app.shutdown(&host)

	state := new(App_State) // Too big for the stack
	defer free(state)
	state.host = &host
	worker := loader_start(state)
	defer loader_stop(state, worker)

	app.run(&host, state, { frame = arch_frame })
}
