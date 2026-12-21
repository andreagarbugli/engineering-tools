package framework

import "core:testing"
import "core:unicode/utf8"
import stbtt "vendor:stb/truetype"

// =================================================================================================
// Embedded Public-Domain Vector Icons (System UIcons — The Unlicense, 0 Copyright / 0 Attribution)
// Rasterized lazily via Font_Id.Icons into the existing glyph atlas (0 extra textures or draw calls).
// =================================================================================================

UI_Icon :: enum rune {
	// Navigation & Arrows
	Arrow_Left       = 0xe809,
	Arrow_Right      = 0xe80b,
	Arrow_Up         = 0xe819,
	Arrow_Down       = 0xe80e,
	Chevron_Left     = 0xe852,
	Chevron_Right    = 0xe853,
	Chevron_Up       = 0xe856,
	Chevron_Down     = 0xe847,
	Undo             = 0xe982,
	Redo             = 0xe93d,
	Refresh          = 0xe93f,
	Reset            = 0xe946,

	// Window & Chrome Controls
	Close            = 0xe87b, // crisp cross
	Close_Small      = 0xe868,
	Plus             = 0xe92d,
	Minus            = 0xe90a,
	Check            = 0xe84c,
	Check_Circle     = 0xe84d,
	Maximise         = 0xe8fd,
	Minimise         = 0xe908,
	Expand           = 0xe89c,
	Contract         = 0xe876,
	Fullscreen       = 0xe8bc,
	Window           = 0xe9a6,
	Menu             = 0xe8fe,
	Menu_More        = 0xe8ff,
	Panel_Left       = 0xe915,
	Panel_Right      = 0xe916,
	Panel_Bottom     = 0xe913,
	Split            = 0xe966,

	// Search, Zoom & Canvas
	Search           = 0xe952,
	Zoom_In          = 0xe9ab,
	Zoom_Out         = 0xe9ac,
	Zoom_Reset       = 0xe9ad,
	Crosshair        = 0xe87c,
	Target           = 0xe971,
	Hand             = 0xe8cc,
	Move             = 0xe90c,
	Drag             = 0xe892,
	Grid             = 0xe8cb,

	// Engineering, Files & Tools
	Folder           = 0xe8b6,
	Folder_Open      = 0xe8b8,
	Document         = 0xe88a,
	Code             = 0xe86f,
	Terminal         = 0xe972,
	Database         = 0xe880,
	Server           = 0xe953,
	Hierarchy        = 0xe8d3,
	Branch           = 0xe834,
	Timeline         = 0xe977,
	Table            = 0xe96d,
	List             = 0xe8f0,
	Sliders          = 0xe95f,
	Settings         = 0xe954,
	Gauge            = 0xe8be,
	Filter           = 0xe8ad,
	Link             = 0xe8ed,
	Unlink           = 0xe983,
	Cube             = 0xe87d,
	Cubes            = 0xe87e,
	Diamond          = 0xe881,
	Circle           = 0xe85c,

	// Actions, State & Theme
	Play             = 0xe92b,
	Save             = 0xe8b4,
	Download         = 0xe88e,
	Upload           = 0xe986,
	Copy             = 0xe860,
	Trash            = 0xe97d,
	Lock             = 0xe8f4,
	Lock_Open        = 0xe8f3,
	Eye              = 0xe8a0,
	Eye_Off          = 0xe89f,
	Info             = 0xe8db,
	Warning          = 0xe99d,
	Warning_Circle   = 0xe99b,
	Loader           = 0xe8f1,
	Sun              = 0xe968,
	Moon             = 0xe90b,
}

// Encodes any UI_Icon (or raw System UIcons rune) into a temporary UTF-8 string (0 heap allocs).
@(require_results)
ui_icon_str :: proc(icon: UI_Icon) -> string {
	return ui_icon_rune_str(rune(icon))
}

@(require_results)
ui_icon_rune_str :: proc(codepoint: rune) -> string {
	encoded, byte_len := utf8.encode_rune(codepoint)
	dst := make([]u8, byte_len, context.temp_allocator)
	copy(dst, encoded[:byte_len])
	return string(dst)
}

// Crisp DPI-scaled vector icon rendered through the shared glyph atlas (single batch, any RGBA tint).
kit_icon :: proc(
	kit:          UI_Kit,
	icon:         UI_Icon,
	icon_size_px: f32      = 15.0,
	tone:         Kit_Tone = .Secondary,
) {
	kit_icon_color(kit, icon, icon_size_px, kit_tone_color(kit.theme, tone))
}

kit_icon_color :: proc(
	kit:          UI_Kit,
	icon:         UI_Icon,
	icon_size_px: f32,
	color:        Color_Rgba8_Packed,
) {
	box_size := max(icon_size_px, 12.0)
	_ = ui_push_box(kit.ui, {
		id    = ui_id_from_int(kit.ui, "__ico", int(icon)),
		flags = { .Draw_Text },
		size  = { size_px(box_size), size_px(box_size) },
		text  = ui_icon_str(icon),
		style = UI_Box_Style{
			font_id       = .Icons,
			font_size_px  = icon_size_px,
			text_centered = true,
			text_color    = color,
		},
	})
}

// Tactile square/compact icon button (great for toolbars, dock tabs, canvas HUD, and title bars).
kit_icon_button :: proc(
	kit:          UI_Kit,
	id_str:       string,
	icon:         UI_Icon,
	desc:         Kit_Button_Desc = { variant = .Ghost, size = .Sm },
	icon_size_px: f32             = 14.0,
	loc           := #caller_location,
) -> UI_Signal {
	theme     := kit.theme
	box_flags := UI_Box_Flags{ .Draw_Text }
	if !desc.disabled {
		box_flags += { .Clickable, .Focusable }
	}

	box_id := ui_id_from_string(kit.ui, id_str, loc)
	signal := ui_interact(kit.ui, box_id, box_flags)

	height_lp: f32 = 24.0
	switch desc.size {
	case .Sm: height_lp = 22.0
	case .Md: height_lp = 26.0
	case .Lg: height_lp = 30.0
	}
	width_sz := desc.width if desc.width.kind != .Fit else size_px(height_lp)

	style := UI_Box_Style{
		font_id       = .Icons,
		font_size_px  = icon_size_px,
		radii_px      = radii_all(5),
		text_centered = true,
	}

	switch desc.variant {
	case .Default:
		box_flags += { .Draw_Background, .Draw_Border }
		style.borders_px = borders_all(1)
		if desc.disabled {
			style.fill_color   = theme.face1
			style.border_color = theme.hair
			style.text_color   = theme.dim
		} else if signal.active {
			style.fill_color   = theme.key_active1
			style.border_color = theme.lit
			style.text_color   = theme.ink
		} else if signal.hovered {
			style.fill_color   = theme.face2
			style.border_color = theme.lit
			style.text_color   = theme.ink
		} else {
			style.fill_color   = theme.face1
			style.border_color = theme.edge2
			style.text_color   = theme.ink2
		}
	case .Primary:
		box_flags += { .Draw_Background, .Draw_Border }
		style.borders_px   = borders_all(1)
		style.fill_color   = theme.lime
		style.border_color = theme.key_primary_edge
		style.text_color   = theme.on_lime
	case .Ghost:
		if !desc.disabled && (signal.active || signal.hovered) {
			box_flags += { .Draw_Background }
			style.fill_color = theme.face2 if signal.active else color_with_alpha(theme.face2, 170)
		}
		style.text_color = theme.dim if desc.disabled else (theme.ink if (signal.hovered || signal.active) else theme.ink2)
	case .Danger:
		if !desc.disabled && (signal.active || signal.hovered) {
			box_flags += { .Draw_Background }
			style.fill_color = theme.over if signal.active else color_with_alpha(theme.over, 210)
			style.text_color = rgba8(255, 255, 255, 255)
		} else {
			style.text_color = theme.dim if desc.disabled else theme.ink2
		}
	}

	if signal.focused && !desc.disabled {
		box_flags += { .Draw_Border }
		style.borders_px   = borders_all(1)
		style.border_color = theme.lime_line
	}

	_ = ui_push_box(kit.ui, {
		id    = box_id,
		flags = box_flags,
		size  = { width_sz, size_px(height_lp) },
		style = style,
		text  = ui_icon_str(icon),
	})
	return signal
}

@(test)
test_embedded_system_uicons_all_glyphs_present :: proc(testing_ctx: ^testing.T) {
	info: stbtt.fontinfo
	testing.expect(testing_ctx, stbtt.InitFont(&info, raw_data(FONT_ICONS_TTF), 0) != false)

	for icon in UI_Icon {
		glyph_idx := stbtt.FindGlyphIndex(&info, rune(icon))
		testing.expectf(testing_ctx, glyph_idx != 0, "UI_Icon.%v (0x%04X) missing from system-uicons.ttf", icon, u32(icon))
	}
}
