package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "../../framework/app"
import "../../framework/base"
import "../../framework/kit"
import "../../framework/ui"
import "../../examples/shared/gpu"
import "../../examples/shared/view3d"
import "../../examples/shared/view3d_ui"

// =================================================================================================
// Demo: a building model with up to a million elements, on a laptop's own graphics.
//
//   Not drawn at all     Chunks outside the picture
//   Drawn in part        Chunks far away: only their large elements, which come first in every chunk. Fewer while the camera moves
//   Never sent again     Filter, colors, construction week and selection are a few numbers for the shader (bim.hlsl)
//   Never waited for     A thread makes the chunks, the UI uploads a few MB of them per frame
//
//   model.odin   Table, chunks, loader thread
//   main.odin    Panes, drawing, picking
// =================================================================================================

VIEWS_JSON :: `{"views": [
    {"id":"view_3d",    "title":"District", "group":"Views", "doc":true},
    {"id":"quantities", "title":"Quantities", "group":"Tools", "doc":false},
    {"id":"element",    "title":"Element", "group":"Tools", "doc":false}
]}`

WORKSPACES_JSON :: `{"workspaces": {
    "Model": {"t":"s", "d":"r", "w":1, "k":[
        {"t":"g", "w":76, "tabs":["view_3d"], "on":"view_3d"},
        {"t":"s", "d":"c", "w":24, "k":[
            {"t":"g", "w":64, "tabs":["quantities"], "on":"quantities"},
            {"t":"g", "w":36, "tabs":["element"], "on":"element"}
        ]}
    ]}
}}`

@(rodata)
WORKSPACE_ORDER := [?]string{"Model"}

SITE_ORIGIN_M      :: [3]f64{692_000, 4_930_000, 0} // Map coordinates: far beyond what f32 can place to a millimetre
TOPBAR_H_LP        :: f32(40)
UPLOAD_BYTES_FRAME :: 2 << 20 // Per frame, so a large model never stops the UI
LOD_PX             :: f32(1.2) // Smaller than this on screen: not drawn
LOD_MOVING_PX      :: f32(4)   // While the camera is dragged. The full picture follows when the mouse lets go
EDGE_PX            :: f32(26)  // Smaller than this: no edges
WEEKS_PER_S        :: f32(9)
WEEK_MARK_NONE     :: max(u32)
PALETTE_COUNT      :: 32
BIM_HLSL           :: view3d.SOLIDS_HLSL + #load("bim.hlsl", string)
BUILDING_COUNTS    :: [3]i32{12, 60, 124}

Categories :: bit_set[Category; u32] // As the shader reads it

Color_Mode :: enum u32 { Category, Storey, Structure, Building }

@(rodata)
CATEGORY_NAMES := [Category]string{
    .Slab = "Slabs", .Column = "Columns", .Beam = "Beams", .Wall = "Walls", .Window = "Windows", .Door = "Doors", .Duct = "Ducts and pipes",
    .Light = "Lights", .Sprinkler = "Sprinklers", .Furniture = "Furniture",
}
@(rodata)
CATEGORY_COLORS := [Category]base.Color{ // 0xAABBGGRR
    .Slab = 0xFF_A8_AC_AE, .Column = 0xFF_80_88_90, .Beam = 0xFF_68_80_A8, .Wall = 0xFF_D8_DC_E0, .Window = 0xFF_D8_B0_78, .Door = 0xFF_50_80_B0,
    .Duct = 0xFF_80_C0_60, .Light = 0xFF_90_E8_FF, .Sprinkler = 0xFF_50_50_F0, .Furniture = 0xFF_78_A8_D0,
}

Bim_Constants :: struct #align (16) {
    site_rel_m:    [3]f32,
    category_mask: u32,
    storey_low:    u32,
    storey_high:   u32,
    week:          u32,
    week_marked:   u32,
    color_mode:    Color_Mode,
    selected_id:   u32,
    _:             [2]u32,
    palette:       [PALETTE_COUNT][4]f32,
}
#assert(size_of(Bim_Constants) == 48 + PALETTE_COUNT * 16)

@(rodata)
ELEMENT_ATTRIBUTES := [?]gpu.Attribute{
    {.F32x3, 0, u32(offset_of(view3d.Vertex, pos))},
    {.F32x3, 0, u32(offset_of(view3d.Vertex, normal))},
    {.F32x3, 0, u32(offset_of(view3d.Vertex, normal_b))},
    {.F32x3, 1, u32(offset_of(Element, center_m))},
    {.F32,   1, u32(offset_of(Element, yaw_rad))},
    {.F32x3, 1, u32(offset_of(Element, size_m))},
    {.U32,   1, u32(offset_of(Element, info))},
    {.U32,   1, u32(offset_of(Element, id))},
}

State :: struct {
    host:              ^app.App,
    model:             ^Model,
    loader:            Loader,
    solids:            view3d.Solids,
    element_pipeline:  gpu.Pipeline,
    edge_pipeline:     gpu.Pipeline,
    elements:          gpu.Buffer,
    gpu:               gpu.State, // Below the handles: from here on the field hides the package
    pane:              view3d_ui.Pane,
    device_generation: u32,
    dock:              kit.Dock_State,

    size_choice:       int, // Of BUILDING_COUNTS
    wanted:            Load_Job,
    is_sent:           bool,
    is_loaded:         bool, // The last chunk has arrived
    chunk_count:       int,  // Handed over by the loader
    element_count:     u32,
    uploaded_count:    u32,  // Elements on the GPU
    shown_chunk_count: int,  // Chunks completely on the GPU

    shown:             Categories,
    storey_low:        i32,
    storey_high:       i32,
    week:              f32,
    is_building:       bool, // The weeks run
    color_mode:        Color_Mode,
    selected_id:       u32,

    drawn_count:       u32,
    drawn_chunk_count: int,
}

// =================================================================================================
// Loading
// =================================================================================================

model_load :: proc(state: ^State) {
    counts      := BUILDING_COUNTS
    state.wanted = {state.wanted.load_id + 1, counts[state.size_choice]}
    state.is_sent, state.is_loaded                                                         = false, false
    state.chunk_count, state.element_count, state.uploaded_count, state.shown_chunk_count = 0, 0, 0, 0 // From here on nobody reads the old model
    state.selected_id = 0
}

loader_pump :: proc(state: ^State) {
    if !state.is_sent do state.is_sent = loader_send(&state.loader, state.wanted)
    for ready in base.spsc_pop(&state.loader.ready) {
        if ready.load_id != state.wanted.load_id do continue // Of a model that is no longer wanted
        chunk               := &state.model.chunks[ready.chunk_idx]
        state.chunk_count    = int(ready.chunk_idx) + 1
        state.element_count  = chunk.first + chunk.count[0] + chunk.count[1]
        state.is_loaded      = ready.is_last
    }

    // Rows arrive in order, so what is missing on the GPU is always one piece
    if state.uploaded_count < state.element_count {
        last := min(state.uploaded_count + UPLOAD_BYTES_FRAME / size_of(Element), state.element_count)
        gpu.buffer_write(&state.gpu, state.elements, gpu.bytes(state.model.elements[state.uploaded_count:last]), state.uploaded_count * size_of(Element))
        state.uploaded_count = last
        for state.shown_chunk_count < state.chunk_count {
            chunk := &state.model.chunks[state.shown_chunk_count]
            if chunk.first + chunk.count[0] + chunk.count[1] > state.uploaded_count do break
            state.shown_chunk_count += 1
        }
        ui.request_redraw(&state.host.ui)
    }
}

// =================================================================================================
// What is shown
// =================================================================================================

// The same rule as in bim.hlsl
@(require_results)
info_is_shown :: proc(state: ^State, info: Info) -> bool {
    return info.category in state.shown && i32(info.storey) >= state.storey_low && i32(info.storey) <= state.storey_high && u32(info.week) <= u32(state.week)
}

@(require_results)
is_storey_shown :: proc(state: ^State, chunk: ^Chunk) -> bool {
    return i32(chunk.storey) >= state.storey_low && i32(chunk.storey) <= state.storey_high
}

palette_fill :: proc(state: ^State, palette: ^[PALETTE_COUNT][4]f32) {
    // Neighbours in the list get colors far apart: the hue moves on by the golden angle
    hue :: proc(at, strength, light: f32) -> [4]f32 {
        k := [3]f32{0, 2.094, 4.189}
        c := light + strength * [3]f32{math.cos(at - k.x), math.cos(at - k.y), math.cos(at - k.z)}
        return {clamp(c.x, 0, 1), clamp(c.y, 0, 1), clamp(c.z, 0, 1), 1}
    }
    switch state.color_mode {
    case .Category:  for color, category in CATEGORY_COLORS do palette[int(category)] = base.color_to_f32(color)
    case .Storey:    for &color, idx in palette do color = hue(3.9 - f32(min(idx, STOREY_MAX)) / STOREY_MAX * 4.2, 0.26, 0.62)
    case .Structure: palette[0], palette[1] = {0.80, 0.82, 0.84, 1}, {0.90, 0.42, 0.20, 1}
    case .Building:  for &color, idx in palette do color = hue(f32(idx) * 2.39996, 0.22, 0.64)
    }
}

// A ball around the chunk against the picture's four sides. Behind the camera counts as outside.
@(require_results)
chunk_in_view :: proc(view: view3d.View, center_rel_m: [3]f32, radius_m: f32) -> bool {
    axis  :: proc(v: [3]f64) -> [3]f32 { return {f32(v.x), f32(v.y), f32(v.z)} }
    half  := [2]f32{f32(view.half_size.x), f32(view.half_size.y)}
    side  := [2]f32{abs(linalg.dot(center_rel_m, axis(view.right))), abs(linalg.dot(center_rel_m, axis(view.up)))}
    if view.is_ortho do return side.x <= half.x + radius_m && side.y <= half.y + radius_m
    depth := linalg.dot(center_rel_m, axis(view.forward))
    if depth < -radius_m do return false
    return side.x <= depth * half.x + radius_m * math.sqrt(1 + half.x * half.x) && side.y <= depth * half.y + radius_m * math.sqrt(1 + half.y * half.y)
}

elements_draw :: proc(state: ^State, view: view3d.View, site_rel_m: [3]f32, lod_px: f32) {
    g, model    := &state.gpu, state.model
    px_per_unit := f32(f64(view.rect.height_px) * 0.5 / view.half_size.y) // At one metre, or everywhere if flat
    shapes      := CHUNK_SHAPES
    state.drawn_count, state.drawn_chunk_count = 0, 0
    for pass in 0 ..< 2 {
        is_edges := pass == 1
        gpu.set_pipeline(g, state.edge_pipeline if is_edges else state.element_pipeline)
        gpu.set_vertex_buffer(g, 0, state.solids.vertices)
        gpu.set_vertex_buffer(g, 1, state.elements)
        for &chunk in model.chunks[:state.shown_chunk_count] {
            if !is_storey_shown(state, &chunk) do continue
            center := (chunk.low_m + chunk.high_m) * 0.5 + site_rel_m
            radius := linalg.length(chunk.high_m - chunk.low_m) * 0.5
            if !chunk_in_view(view, center, radius) do continue
            near_m   := f32(1) if view.is_ortho else max(linalg.length(center) - radius, f32(view3d.CAMERA_NEAR_M))
            size_min := (EDGE_PX if is_edges else lod_px) * near_m / px_per_unit
            step     := lod_step(size_min)
            first    := chunk.first
            for count, shape_idx in chunk.count {
                mesh  := state.solids.edge_meshes[shapes[shape_idx]] if is_edges else state.solids.solid_meshes[shapes[shape_idx]]
                large := u32(chunk.lod_counts[shape_idx][step])
                if large > 0 do gpu.draw(g, mesh.vertex_count, large, mesh.first_vertex, first)
                if !is_edges do state.drawn_count += large
                first += count
            }
            if !is_edges do state.drawn_chunk_count += 1
        }
    }
}

// =================================================================================================
// 3D view
// =================================================================================================

view_3d_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
    state   := cast(^State)user_data
    theme   := &state.host.theme
    pane, g := &state.pane, &state.gpu
    view, clip, ok := view3d_ui.pane_view(pane, box)
    if !ok do return

    constants := view3d.view_constants(view, 2500)
    constants.grid_color, constants.accent_color = base.color_to_f32(theme.faint), base.color_to_f32(theme.lime)
    bim := Bim_Constants{
        site_rel_m = view3d.view_rel(view, SITE_ORIGIN_M), category_mask = transmute(u32)state.shown,
        storey_low = u32(state.storey_low), storey_high = u32(state.storey_high), week = u32(state.week),
        week_marked = u32(state.week) if state.week < WEEK_LAST else WEEK_MARK_NONE, color_mode = state.color_mode, selected_id = state.selected_id,
    }
    palette_fill(state, &bim.palette)

    lod_px := LOD_MOVING_PX if pane.drag != .None else LOD_PX
    loaded := [3]u32{state.wanted.load_id, u32(state.shown_chunk_count), u32(lod_px * 10)}
    hash   := view3d.picture_hash(gpu.bytes_of(&constants), nil, u64(theme.well))
    hash    = view3d.picture_hash(gpu.bytes_of(&bim), nil, hash)
    hash    = view3d.picture_hash(gpu.bytes_of(&loaded), nil, hash)
    if view3d_ui.pane_needs_picture(pane, view, hash) && gpu.pass_begin(g, pane.target, view3d_ui.pane_size_px(view), base.color_to_f32(theme.well)) {
        defer gpu.pass_end(g)
        gpu.set_constants(g, 0, &constants)
        gpu.set_constants(g, 1, &bim)
        elements_draw(state, view, bim.site_rel_m, lod_px)
        view3d.grid_draw(&state.solids, g)
    }
    view3d_ui.pane_show(pane, ctx, g, view, clip)
    view3d_ui.corner_axes_draw(ctx, theme, view, clip)

    scale := ctx.dpi_scale
    at_px := [2]f32{view.rect.x_px, view.rect.y_px} + 10 * scale
    text  := fmt.tprintf("%d elements, %d drawn in %d chunks, %.1f million triangles, %.1f ms GPU, picture %d",
        state.uploaded_count, state.drawn_count, state.drawn_chunk_count, f32(g.stats.triangle_count) / 1e6, gpu.pass_ms(g), pane.picture_count)
    _ = ui.draw_text(ctx, at_px, 11 * scale, theme.ink2, text, clip)
    if state.color_mode == .Category do for name, category in CATEGORY_NAMES {
        if category not_in state.shown do continue
        at_px.y += 17 * scale
        ui.draw_line(ctx, at_px + [2]f32{0, 7} * scale, at_px + [2]f32{14, 7} * scale, 6 * scale, CATEGORY_COLORS[category], clip)
        _ = ui.draw_text(ctx, at_px + [2]f32{20, 0} * scale, 11 * scale, theme.ink2, name, clip)
    }
}

// Chunks first: of a million elements only a few thousand are ever tested.
@(require_results)
element_pick :: proc(state: ^State, view: view3d.View, pos_px: [2]f32) -> (id: u32) {
    origin_m, dir := view3d.view_ray(view, pos_px)
    origin_m      -= SITE_ORIGIN_M
    nearest       := math.F64_MAX
    wide          :: proc(v: [3]f32) -> [3]f64 { return {f64(v.x), f64(v.y), f64(v.z)} }
    shapes        := CHUNK_SHAPES
    for &chunk in state.model.chunks[:state.shown_chunk_count] {
        if !is_storey_shown(state, &chunk) do continue
        from, to := view3d.shape_ray_range(.Box, wide((chunk.low_m + chunk.high_m) * 0.5), wide(chunk.high_m - chunk.low_m), 0, origin_m, dir) or_continue
        if to < 0 || from > nearest do continue
        for element, idx in state.model.elements[chunk.first:][:chunk.count[0] + chunk.count[1]] {
            if !info_is_shown(state, element.info) do continue
            shape := shapes[0 if u32(idx) < chunk.count[0] else 1]
            enter, _ := view3d.shape_ray_range(shape, wide(element.center_m), wide(element.size_m), f64(element.yaw_rad), origin_m, dir) or_continue
            if enter <= 0 || enter >= nearest do continue
            nearest, id = enter, element.id
        }
    }
    return id
}

view_3d :: proc(state: ^State, k: kit.Kit) {
    id    := ui.id_from_string(k.ui, "view_3d_canvas")
    input := view3d_ui.pane_input(&state.pane, k.ui, id)
    if input.is_ready && input.clicked {
        state.selected_id = element_pick(state, input.view, input.mouse_px)
        ui.request_redraw(k.ui)
    }
    if input.sig.focused {
        if base.input_consume_key_press(k.ui.events, .F) do frame_view(state)
    }
    view3d_ui.pane_box(k, id, view_3d_draw, state)
}

// The selected element, or everything.
frame_view :: proc(state: ^State) {
    center, radius := [3]f64{0, 0, 15}, 0.62 * math.sqrt(f64(state.wanted.building_count)) * f64(BUILDING_SIZE_M.x + STREET_M)
    if state.selected_id != 0 {
        element := &state.model.elements[state.selected_id - 1]
        center   = {f64(element.center_m.x), f64(element.center_m.y), f64(element.center_m.z)}
        radius   = max(f64(linalg.length(element.size_m)), 2)
    }
    view3d_ui.pane_frame(&state.pane, SITE_ORIGIN_M + center, radius)
    ui.request_redraw(&state.host.ui)
}

// =================================================================================================
// Panels
// =================================================================================================

quantities_panel :: proc(state: ^State, k: kit.Kit) {
    // The loader counted per chunk, so this adds up a few thousand numbers, not a million rows
    totals: [Category]Total
    for &chunk in state.model.chunks[:state.shown_chunk_count] {
        if !is_storey_shown(state, &chunk) do continue
        for total, category in chunk.totals {
            if u32(total.week) > u32(state.week) do continue
            totals[category].count     += total.count
            totals[category].volume_m3 += total.volume_m3
        }
    }
    sum: Total
    for name, category in CATEGORY_NAMES {
        if kit.row(k, {id = name, width = ui.size_grow(), gap_lp = 6, cross_align = .Center}) {
            is_shown := category in state.shown
            if kit.checkbox(k, name, &is_shown).clicked do state.shown ~= {category}
            kit.spacer(k)
            kit.mono_f(k, "%d", totals[category].count, tone = .Primary if is_shown else .Dim)
            if kit.row(k, {id = "volume", width = ui.size_lp(82)}) {
                kit.spacer(k)
                kit.mono_f(k, "%.0f m3", totals[category].volume_m3)
            }
        }
        if category not_in state.shown do continue
        sum.count     += totals[category].count
        sum.volume_m3 += totals[category].volume_m3
    }
    kit.divider(k)
    kit.mono_f(k, "%d shown, %.0f m3", sum.count, sum.volume_m3, tone = .Primary)
    if kit.row(k, {id = "quick", gap_lp = 6}) {
        if kit.button(k, "All", {size = .Sm}).clicked do state.shown = ~{}
        if kit.button(k, "Structure", {size = .Sm}).clicked do state.shown = {.Slab, .Column, .Beam}
        if kit.button(k, "Services", {size = .Sm}).clicked do state.shown = {.Slab, .Duct, .Light, .Sprinkler}
    }
    kit.label(k, "Storeys from and to", .Secondary)
    if kit.slider(k, "from", &state.storey_low, 0, STOREY_MAX - 1, "%d")  do state.storey_high = max(state.storey_high, state.storey_low)
    if kit.slider(k, "to", &state.storey_high, 0, STOREY_MAX - 1, "%d") do state.storey_low = min(state.storey_low, state.storey_high)
}

element_panel :: proc(state: ^State, k: kit.Kit) {
    if state.selected_id == 0 {
        kit.label(k, "Click an element", .Dim)
        return
    }
    element := &state.model.elements[state.selected_id - 1]
    info    := element.info
    kit.heading(k, fmt.tprintf("%s, no. %d", CATEGORY_NAMES[info.category], element.id), 14)
    kit.mono_f(k, "Building %d, storey %d", info.building + 1, info.storey)
    kit.mono_f(k, "%.2f x %.2f x %.2f m", element.size_m.x, element.size_m.y, element.size_m.z)
    kit.mono_f(k, "Built in week %d", info.week)
    kit.mono_f(k, "Carries load" if info.is_bearing else "Carries no load")
    if kit.row(k, {id = "actions", gap_lp = 6}) {
        if kit.button(k, "Look closer", {size = .Sm}).clicked do frame_view(state)
        if kit.button(k, "Only this storey", {size = .Sm}).clicked do state.storey_low, state.storey_high = i32(info.storey), i32(info.storey)
        if kit.button(k, "Hide kind", {size = .Sm}).clicked do state.shown -= {info.category}
    }
}

topbar :: proc(state: ^State, k: kit.Kit) {
    if kit.row(k, {id = "topbar", width = ui.size_grow(), height = ui.size_lp(TOPBAR_H_LP), pad_lp = {10, 0}, gap_lp = 8, cross_align = .Center}) {
        if kit.segmented(k, "size", {"100 000", "500 000", "1 million"}, &state.size_choice) {
            model_load(state)
            frame_view(state)
        }
        mode := int(state.color_mode)
        if kit.segmented(k, "colors", {"Category", "Storey", "Structure", "Building"}, &mode) do state.color_mode = Color_Mode(mode)
        if kit.button(k, "Pause###weeks" if state.is_building else "Build###weeks", {variant = .Primary, size = .Sm, min_width_lp = 60}).clicked {
            state.is_building = !state.is_building
            if state.is_building && state.week >= WEEK_LAST do state.week = 0
        }
        if kit.slider(k, "week", &state.week, 0, WEEK_LAST, "week %.0f", width = ui.size_grow()) do state.is_building = false
        if !state.is_loaded do kit.badge(k, "Loading", .Accent)
        view3d_ui.pane_buttons(&state.pane, k)
    }
}

draw_pane :: proc(user_data: rawptr, k: kit.Kit, view_id: string, _: i32) -> (handled: bool, changed: bool) {
    state := cast(^State)user_data
    switch view_id {
    case "view_3d":    view_3d(state, k)
    case "quantities": quantities_panel(state, k)
    case "element":    element_panel(state, k)
    case:              return false, false
    }
    return true, false
}

demo_frame :: proc(host: ^app.App, state: ^State, k: kit.Kit) {
    if state.device_generation != host.device_generation {
        state.device_generation = host.device_generation
        if !gpu_init(state) {
            app.quit(host)
            return
        }
    }
    loader_pump(state)
    if state.is_building {
        state.week = min(state.week + host.ui.dt_s * WEEKS_PER_S, WEEK_LAST)
        if state.week >= WEEK_LAST do state.is_building = false
        ui.request_redraw(&host.ui)
    }
    topbar(state, k)
    gap_px := k.theme.gap_lp * host.ui.dpi_scale
    top_px := TOPBAR_H_LP * host.ui.dpi_scale
    bounds := base.Rect{gap_px, top_px, max(host.ui.viewport_size_px.x - gap_px * 2, 0), max(host.ui.viewport_size_px.y - top_px - gap_px, 0)}
    kit.spacer(k)
    kit.dock_workspace(k, &state.dock, bounds, gap_px, draw_pane, state)
}

@(require_results)
gpu_init :: proc(state: ^State) -> (ok: bool) {
    g := &state.gpu
    gpu.shutdown(g)
    gpu.init(g, &state.host.rhi)            or_return
    view3d.solids_init(&state.solids, g)    or_return
    view3d_ui.pane_init_gpu(&state.pane, g) or_return
    desc := gpu.Pipeline_Desc{
        name = "bim.hlsl", source = BIM_HLSL, vs_entry = "vs_element", ps_entry = "ps_solid", attributes = ELEMENT_ATTRIBUTES[:],
        slots = {{size_of(view3d.Vertex), false}, {size_of(Element), true}},
    }
    state.element_pipeline = gpu.pipeline_create(g, desc) or_return
    desc.topology, desc.cull, desc.vs_entry, desc.ps_entry = .Lines, .None, "vs_element_edge", "ps_edge"
    state.edge_pipeline    = gpu.pipeline_create(g, desc) or_return
    state.elements         = gpu.buffer_create(g, {size_bytes = ELEMENT_COUNT_MAX * size_of(Element)}) or_return
    state.uploaded_count, state.shown_chunk_count = 0, 0 // After a GPU reset the loader's table is still there: upload it again
    return true
}

state_init :: proc(state: ^State, host: ^app.App) -> (ok: bool) {
    state.host              = host
    state.model             = new(Model)
    state.shown             = ~{}
    state.storey_high       = STOREY_MAX - 1
    state.week              = WEEK_LAST
    gpu_init(state) or_return
    model_load(state)
    state.pane.camera.yaw_rad, state.pane.camera.pitch_rad = 0.6, 0.5
    frame_view(state)
    kit.dock_init(&state.dock, transmute([]u8)string(VIEWS_JSON), transmute([]u8)string(WORKSPACES_JSON), WORKSPACE_ORDER[:])
    kit.dock_find_view(&state.dock, "view_3d").edge_to_edge = true
    loader_init(&state.loader, state.model, host)
    return true
}

state_shutdown :: proc(state: ^State) {
    loader_shutdown(&state.loader) // Before the model it writes to
    kit.dock_shutdown(&state.dock)
    gpu.shutdown(&state.gpu)
    free(state.model)
}

main :: proc() {
    host := new(app.App)
    defer free(host)
    if !app.init(host, {width = ui.size_lp(1520), height = ui.size_lp(860), title = "Demo: building model", options = {.Quit_On_Escape}, devtools = .Always}) {
        fmt.eprintln("demo_bim: app.init failed")
        return
    }
    defer app.shutdown(host)

    state := new(State)
    defer free(state)
    if !state_init(state, host) {
        fmt.eprintln("demo_bim: no 3D renderer")
        return
    }
    defer state_shutdown(state)

    app.run(host, state, {frame = demo_frame})
}
