package kit

import "core:slice"
import "core:strings"

import "../base"
import "../font"
import "../ui"

// =================================================================================================
// Search: a field above a list, and the mark on what it found. The app filters its own rows, with
// base.text_has_words or tree_filter.
// =================================================================================================

SEARCH_TEXT_MAX :: 64 // In bytes

Search :: struct {
	text:        base.Text_Buf(SEARCH_TEXT_MAX), // "" while it is closed
	is_open:     bool,
	takes_focus: bool,
}

Search_Result :: struct {
	changed: bool, // Filter the rows again
	entered: bool, // On to the list: select a match, for a tree with tree_match
	closed:  bool, // All rows are back: scroll to the selected one
}

search_open :: proc(search: ^Search) {
	search.is_open     = true
	search.takes_focus = true
}

// Above the list. Ctrl+F opens it and Escape closes it, if `takes_keys`: with several lists on screen, only the one in
// use should.
search_bar :: proc(
	k: Kit,
	id_str: string,
	search: ^Search,
	list_id: base.Id,
	match_count: int,
	takes_keys := true,
	loc := #caller_location,
) -> (
	result: Search_Result,
) {
	ctx      := k.ui
	has_keys := takes_keys && ui.keyboard_allowed(ctx) && ctx.menu.id == base.ID_NIL
	if has_keys && base.input_consume_key_press(ctx.events, .F, {ui.primary_modifier()}) do search_open(search)
	if !search.is_open do return {}

	// Not from a field or a drag, which cancel with it.
	is_free := has_keys && ctx.text_edit.id == base.ID_NIL && ctx.active_id == base.ID_NIL
	closes  := is_free && base.input_consume_key_press(ctx.events, .Escape)
	if row(k, {id = id_str, width = ui.size_grow(), gap_lp = 6, cross_align = .Center}, loc) {
		field_id := ui.id_from_string(ctx, "text", loc)
		if search.takes_focus {
			ui.set_focus(ctx, field_id)
			ctx.focus_by_keyboard = true
		}

		icon(k, .Search, 14, .Dim)
		was_blurred := ctx.text_edit_blur // By a click elsewhere: that commits too, but is not Enter
		found_none  := match_count == 0 && search.text.len > 0
		res, sig    := text_field_raw(k, "text", base.text_buf_str(&search.text), "Search", k.fonts[.Body], ui.size_grow(), found_none, SEARCH_TEXT_MAX, loc)
		if (res.changed || res.committed) && res.text != base.text_buf_str(&search.text) {
			search.text    = base.text_buf_make(SEARCH_TEXT_MAX, res.text)
			result.changed = true
		}
		closes ||= res.cancelled

		// Ctrl+F on an open search: typing replaces the old text.
		if search.takes_focus && ctx.text_edit.id == field_id {
			search.takes_focus = false
			if !res.changed {
				ctx.text_edit.mark   = 0
				ctx.text_edit.cursor = ctx.text_edit.len
			}
		}

		is_enter := res.committed && !was_blurred && ctx.focus_id == base.ID_NIL
		if is_enter || sig.focused && has_keys && base.input_consume_key_press(ctx.events, .Down) {
			result.entered = true
			ui.set_focus(ctx, list_id)
		}

		if search.text.len > 0 do mono_f(k, "%d", match_count, tone = .Dim)
		if icon_button(k, "close", .Close, {variant = .Ghost, size = .Sm, tooltip = "Close  (Esc)"}, 12).clicked do closes = true
	}

	if result.changed do ui.scroll_set_y(ctx, list_id, 0)
	if closes {
		result       = {changed = result.changed || search.text.len > 0, closed = true}
		search^      = {}
		ui.set_focus(ctx, list_id)
		ui.request_redraw(ctx)
	}
	return result
}

TEXT_MARKS_MAX :: 8 // Words after these are searched, but not marked

@(private)
Text_Mark :: struct {
	text:         string,
	ranges:       [TEXT_MARKS_MAX][2]int, // First and last byte of each mark, see text_mark_ranges
	range_count:  int,
	font_id:      font.Id,
	font_size_lp: f32,
	align:        f32, // Where the text is in its box. 0 = left, 1 = right
	color:        base.Color,
}

// For the custom_draw_data of the box with the text. nil = nothing to mark.
@(private, require_results)
text_mark_make :: proc(k: Kit, text, find: string, font_id: font.Id, font_size_lp: f32, align: f32 = 0) -> ^Text_Mark {
	if len(find) == 0 do return nil
	ranges, range_count, matched := text_mark_ranges(text, find)
	if !matched || range_count == 0 do return nil
	return new_clone(
		Text_Mark{text, ranges, range_count, font_id, font_size_lp, align, base.color_with_alpha(k.theme.amber, 80)},
		context.temp_allocator,
	)
}

// Single pass: verifies every query word matches and collects merged, non-overlapping highlight ranges.
@(private, require_results)
text_mark_ranges :: proc(text, find: string) -> (ranges: [TEXT_MARKS_MAX][2]int, count: int, all_matched: bool) {
	rest      := find
	word_seen := false
	for word in strings.fields_iterator(&rest) {
		word_seen = true
		first, last, ok := base.text_find(text, word)
		if !ok do return {}, 0, false
		if count < TEXT_MARKS_MAX {
			ranges[count] = {first, last}
			count += 1
		}
	}
	if !word_seen do return {}, 0, false
	slice.sort_by(ranges[:count], proc(a, b: [2]int) -> bool {return a[0] < b[0] || a[0] == b[0] && a[1] > b[1]})

	found     := ranges
	kept      := 0
	marked_to := 0
	for range in found[:count] {
		if range[1] <= marked_to do continue
		ranges[kept] = {max(range[0], marked_to), range[1]}
		marked_to    = range[1]
		kept        += 1
	}
	return ranges, kept, true
}

// Below the text, and only as far as the box shows it.
@(private)
text_mark_draw :: proc(ctx: ^ui.State, box: ^ui.Box, user_data: rawptr) {
	mark     := cast(^Text_Mark)user_data
	font_px  := mark.font_size_lp * ctx.dpi_scale
	left_px  := box.rect.x_px + box.pad_lp.x * ctx.dpi_scale
	room_px  := max(box.rect.width_px - box.pad_lp.x * 2 * ctx.dpi_scale, 0)
	text_px  := left_px + max(room_px - box.text_size_px.x, 0) * mark.align
	y_px     := box.rect.y_px + (box.rect.height_px - box.text_size_px.y) * 0.5
	style    := ui.Box_Style{fill_color = mark.color, radii_lp = base.radii_all(2)}
	for range in mark.ranges[:mark.range_count] {
		from_px := text_px + ui.text_x_for_byte(ctx, font_px, mark.text, range[0], mark.font_id)
		to_px   := min(text_px + ui.text_x_for_byte(ctx, font_px, mark.text, range[1], mark.font_id), left_px + room_px)
		if to_px <= from_px do continue
		ui.draw_surface(ctx, {from_px, y_px, to_px - from_px, box.text_size_px.y}, box.clip_px, &style, {.Draw_Background})
	}
}
