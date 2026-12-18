package main

import "core:c"
import "core:math"
import "core:mem"

import kbts  "vendor:kb_text_shape"
import stbtt "vendor:stb/truetype"

// =================================================================================================
// Embedded IBM Plex Fonts (Sans & Mono 400/500/600) + Shaped Atlas Cache
// =================================================================================================

FONT_SANS_400_TTF :: #load("../assets/fonts/ibm-plex-sans-latin-400.ttf")
FONT_SANS_500_TTF :: #load("../assets/fonts/ibm-plex-sans-latin-500.ttf")
FONT_SANS_600_TTF :: #load("../assets/fonts/ibm-plex-sans-latin-600.ttf")
FONT_MONO_400_TTF :: #load("../assets/fonts/ibm-plex-mono-latin-400.ttf")
FONT_MONO_500_TTF :: #load("../assets/fonts/ibm-plex-mono-latin-500.ttf")
FONT_MONO_600_TTF :: #load("../assets/fonts/ibm-plex-mono-latin-600.ttf")

GLYPH_CACHE_CAPACITY         :: 8192       // Must be a power of 2 for bitmask probing
TEXT_SHAPE_MEM_PER_FONT_BYTE :: 256 * 1024 // Dedicated fixed arena per font (0 frame heap allocs)
#assert((GLYPH_CACHE_CAPACITY & (GLYPH_CACHE_CAPACITY - 1)) == 0)

Font_Id :: enum u8 {
    Sans_400,
    Sans_500,
    Sans_600,
    Mono_400,
    Mono_500,
    Mono_600,
}

Text_Font :: struct {
    stb:       stbtt.fontinfo,
    kb:        kbts.font,
    shape_ctx: ^kbts.shape_context,
}

Glyph_Key :: struct {
    font_id:         Font_Id,
    subpixel_x:      u8,  // 0..3 -> 0.0, 0.25, 0.50, 0.75 px horizontal phase
    font_size_q4_px: u16, // round(font_size_px * 4) so 11.5 / 12.5 px stay exact
    glyph_index:     u16,
}

Glyph_Entry_Flag :: enum {
    Occupied,
}
Glyph_Entry_Flags :: bit_set[Glyph_Entry_Flag; u8]

Glyph_Entry :: struct {
    key:         Glyph_Key,
    uv_rect:     [4]f32,
    offset_x_px: i16,
    offset_y_px: i16,
    width_px:    u16,
    height_px:   u16,
    flags:       Glyph_Entry_Flags,
}

text_shape_allocator:      mem.Allocator
text_shape_memory:         []byte
text_fonts:                [Font_Id]Text_Font
text_atlas_packer:         Atlas_Packer
text_atlas_pixels:         []u8
text_glyph_cache:          [GLYPH_CACHE_CAPACITY]Glyph_Entry
text_atlas_dirty_min_y_px: u16 = max(u16)
text_atlas_dirty_max_y_px: u16 = 0

text_init :: proc() {
    font_blobs := [Font_Id][]byte{
        .Sans_400 = FONT_SANS_400_TTF,
        .Sans_500 = FONT_SANS_500_TTF,
        .Sans_600 = FONT_SANS_600_TTF,
        .Mono_400 = FONT_MONO_400_TTF,
        .Mono_500 = FONT_MONO_500_TTF,
        .Mono_600 = FONT_MONO_600_TTF,
    }

    text_shape_allocator = context.allocator
    text_shape_memory    = make([]byte, len(Font_Id) * TEXT_SHAPE_MEM_PER_FONT_BYTE)

    // Each font gets its own pre-bound shape_context so switching fonts never rebuilds shape configs.
    for id in Font_Id {
        blob := font_blobs[id]
        font := &text_fonts[id]

        stb_ok := stbtt.InitFont(&font.stb, raw_data(blob), 0)
        assert(stb_ok != false)

        font.kb = kbts.FontFromMemory(
            blob, 0,
            kbts.AllocatorFromOdinAllocator(&text_shape_allocator),
        )
        assert(kbts.FontIsValid(&font.kb) != false)

        offset    := int(id) * TEXT_SHAPE_MEM_PER_FONT_BYTE
        mem_slice := text_shape_memory[offset : offset + TEXT_SHAPE_MEM_PER_FONT_BYTE]
        font.shape_ctx = kbts.PlaceShapeContextFixedMemory(mem_slice)
        assert(font.shape_ctx != nil)
        _ = kbts.ShapePushFont(font.shape_ctx, &font.kb)
    }

    text_atlas_packer = Atlas_Packer{
        width_px  = GLYPH_ATLAS_SIZE_PX,
        height_px = GLYPH_ATLAS_SIZE_PX,
    }
    text_atlas_pixels = make([]u8, GLYPH_ATLAS_SIZE_PX * GLYPH_ATLAS_SIZE_PX)
}

text_shutdown :: proc() {
    for id in Font_Id {
        kbts.FreeFont(&text_fonts[id].kb)
    }
    delete(text_shape_memory)
    delete(text_atlas_pixels)
}

text_flush_atlas_if_dirty :: proc() {
    if text_atlas_dirty_min_y_px < text_atlas_dirty_max_y_px {
        rhi_glyph_atlas_upload_rows(text_atlas_pixels, text_atlas_dirty_min_y_px, text_atlas_dirty_max_y_px)
        text_atlas_dirty_min_y_px = max(u16)
        text_atlas_dirty_max_y_px = 0
    }
}

glyph_key_hash :: proc(key: Glyph_Key) -> u64 {
    hash := u64(key.glyph_index)
    hash |= u64(key.font_size_q4_px) << 16
    hash |= u64(key.subpixel_x)      << 32
    hash |= u64(key.font_id)         << 40
    hash  = (hash ~ (hash >> 30)) * 0xbf58476d1ce4e5b9
    hash  = (hash ~ (hash >> 27)) * 0x94d049bb133111eb
    return hash ~ (hash >> 31)
}

glyph_cache_get_or_rasterize :: proc(font: ^stbtt.fontinfo, key: Glyph_Key, scale: f32) -> ^Glyph_Entry {
    mask := u64(GLYPH_CACHE_CAPACITY - 1)
    slot := glyph_key_hash(key) & mask

    for _ in 0 ..< GLYPH_CACHE_CAPACITY {
        entry := &text_glyph_cache[slot]

        if .Occupied not_in entry.flags {
            shift_x_px := f32(key.subpixel_x) * 0.25
            box_x0, box_y0, box_x1, box_y1: c.int
            stbtt.GetGlyphBitmapBoxSubpixel(
                font, c.int(key.glyph_index),
                scale, scale, shift_x_px, 0,
                &box_x0, &box_y0, &box_x1, &box_y1,
            )

            glyph_width_px  := box_x1 - box_x0
            glyph_height_px := box_y1 - box_y0

            entry^ = Glyph_Entry{
                key         = key,
                offset_x_px = i16(box_x0),
                offset_y_px = i16(box_y0),
                width_px    = u16(max(glyph_width_px, 0)),
                height_px   = u16(max(glyph_height_px, 0)),
                flags       = { .Occupied },
            }

            if glyph_width_px > 0 && glyph_height_px > 0 {
                // +1 px gutter prevents neighboring atlas glyphs from bleeding into each other.
                atlas_x_px, atlas_y_px, packed_ok := atlas_packer_alloc(
                    &text_atlas_packer, u16(glyph_width_px + 1), u16(glyph_height_px + 1),
                )
                assert(packed_ok, "glyph atlas full")

                dest_offset := int(atlas_y_px) * GLYPH_ATLAS_SIZE_PX + int(atlas_x_px)
                stbtt.MakeGlyphBitmapSubpixel(
                    font, &text_atlas_pixels[dest_offset],
                    glyph_width_px, glyph_height_px, GLYPH_ATLAS_SIZE_PX,
                    scale, scale, shift_x_px, 0,
                    c.int(key.glyph_index),
                )

                inv_atlas_size := 1.0 / f32(GLYPH_ATLAS_SIZE_PX)
                entry.uv_rect = {
                    f32(atlas_x_px) * inv_atlas_size,
                    f32(atlas_y_px) * inv_atlas_size,
                    f32(atlas_x_px + u16(glyph_width_px)) * inv_atlas_size,
                    f32(atlas_y_px + u16(glyph_height_px)) * inv_atlas_size,
                }

                dirty_bottom_px := min(atlas_y_px + u16(glyph_height_px) + 1, GLYPH_ATLAS_SIZE_PX)
                text_atlas_dirty_min_y_px = min(text_atlas_dirty_min_y_px, atlas_y_px)
                text_atlas_dirty_max_y_px = max(text_atlas_dirty_max_y_px, dirty_bottom_px)
            }

            return entry
        }

        if entry.key == key {
            return entry
        }

        slot = (slot + 1) & mask
    }

    panic("glyph cache table full")
}

@(require_results)
text_measure :: proc(font_size_px: f32, text: string, font_id: Font_Id = .Sans_400) -> [2]f32 {
    font  := &text_fonts[font_id]
    scale := stbtt.ScaleForMappingEmToPixels(&font.stb, font_size_px)

    ascent, descent, line_gap: c.int
    stbtt.GetFontVMetrics(&font.stb, &ascent, &descent, &line_gap)
    line_height_px := f32(ascent - descent) * scale

    if len(text) == 0 {
        return { 0, line_height_px }
    }

    kbts.ShapeBegin(font.shape_ctx, .KBTS_DIRECTION_LTR, .DONT_KNOW)
    kbts.ShapeUtf8(font.shape_ctx, text, .CODEPOINT_INDEX)
    kbts.ShapeEnd(font.shape_ctx)
    assert(kbts.ShapeError(font.shape_ctx) == .NONE)

    width_px: f32 = 0
    for run in kbts.ShapeRun(font.shape_ctx) {
        run := run
        for shaped in kbts.GlyphIteratorNext(&run.Glyphs) {
            width_px += f32(shaped.AdvanceX) * scale
        }
    }

    return { width_px, line_height_px }
}

draw_text :: proc(
    pos_px:       [2]f32,
    font_size_px: f32,
    color:        Color_Rgba8_Packed,
    text:         string,
    clip_px:      [4]f32  = {},
    font_id:      Font_Id = .Sans_400,
) {
    if len(text) == 0 do return

    font  := &text_fonts[font_id]
    scale := stbtt.ScaleForMappingEmToPixels(&font.stb, font_size_px) // Matches CSS font-size

    ascent, descent, line_gap: c.int
    stbtt.GetFontVMetrics(&font.stb, &ascent, &descent, &line_gap)
    baseline_y_px := math.round(pos_px.y + f32(ascent) * scale)

    kbts.ShapeBegin(font.shape_ctx, .KBTS_DIRECTION_LTR, .DONT_KNOW)
    kbts.ShapeUtf8(font.shape_ctx, text, .CODEPOINT_INDEX)
    kbts.ShapeEnd(font.shape_ctx)
    assert(kbts.ShapeError(font.shape_ctx) == .NONE)

    pen_x_px        := pos_px.x
    font_size_q4_px := u16(math.round(font_size_px * 4.0))

    for run in kbts.ShapeRun(font.shape_ctx) {
        run := run
        for shaped in kbts.GlyphIteratorNext(&run.Glyphs) {
            glyph_x_px := pen_x_px + f32(shaped.OffsetX) * scale
            glyph_y_px := baseline_y_px - f32(shaped.OffsetY) * scale // TrueType Y-up -> screen Y-down

            glyph_x_q4 := math.floor(glyph_x_px * 4.0 + 0.5)
            subpixel_x := u8(i32(glyph_x_q4) & 3)
            base_x_px  := math.floor(glyph_x_q4 / 4.0)

            key := Glyph_Key{
                font_id         = font_id,
                subpixel_x      = subpixel_x,
                font_size_q4_px = font_size_q4_px,
                glyph_index     = shaped.Id,
            }
            entry := glyph_cache_get_or_rasterize(&font.stb, key, scale)
            if entry.width_px > 0 && entry.height_px > 0 {
                push_primitive(Primitive_Instance{
                    pos_px     = { base_x_px + f32(entry.offset_x_px), math.round(glyph_y_px) + f32(entry.offset_y_px) },
                    size_px    = { f32(entry.width_px), f32(entry.height_px) },
                    clip_px    = clip_px,
                    uv_rect    = entry.uv_rect,
                    fill_color = color,
                    kind_flags = PRIM_KIND_GLYPH,
                })
            }

            pen_x_px += f32(shaped.AdvanceX) * scale
        }
    }
}
