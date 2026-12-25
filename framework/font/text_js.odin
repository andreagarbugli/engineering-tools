#+build js
package font

import "core:math"

// =================================================================================================
// Pure-Odin TrueType Parser & Analytic Scanline Rasterizer for Web/WASM (zero C dependencies)
// =================================================================================================

@(private = "file") TTF_EDGE_MAX         :: 2048
@(private = "file") TTF_POINTS_MAX       :: 1024
@(private = "file") TTF_CONTOURS_MAX     :: 128
@(private = "file") TTF_SUBDIV_STEPS     :: 6
@(private = "file") TTF_COMP_PARTS_MAX   :: 32
@(private = "file") TTF_SCANLINE_MAX_W   :: 1024

_Font :: struct {
	head_off:        int,
	hhea_off:        int,
	maxp_off:        int,
	hmtx_off:        int,
	cmap_sub_off:    int,
	cmap_format:     u16,
	loca_off:        int,
	glyf_off:        int,
	loca_is_long:    bool,
	num_glyphs:      int,
	num_hmetrics:    int,
}

@(private = "file")
ttf_u16 :: #force_inline proc(b: []byte, off: int) -> u16 {
	if off < 0 || off + 2 > len(b) do return 0
	return (u16(b[off]) << 8) | u16(b[off + 1])
}

@(private = "file")
ttf_i16 :: #force_inline proc(b: []byte, off: int) -> i16 {
	return i16(ttf_u16(b, off))
}

@(private = "file")
ttf_u32 :: #force_inline proc(b: []byte, off: int) -> u32 {
	if off < 0 || off + 4 > len(b) do return 0
	return (u32(b[off]) << 24) | (u32(b[off + 1]) << 16) | (u32(b[off + 2]) << 8) | u32(b[off + 3])
}

@(private = "file")
ttf_tag :: #force_inline proc(s: string) -> u32 {
	return (u32(s[0]) << 24) | (u32(s[1]) << 16) | (u32(s[2]) << 8) | u32(s[3])
}

@(private = "file")
ttf_find_table :: proc(blob: []byte, font_start: int, tag: u32) -> (offset: int, length: int, ok: bool) {
	if font_start < 0 || font_start + 12 > len(blob) do return 0, 0, false
	num_tables := int(ttf_u16(blob, font_start + 4))
	if font_start + 12 + num_tables * 16 > len(blob) do return 0, 0, false
	for i in 0 ..< num_tables {
		rec := font_start + 12 + i * 16
		if ttf_u32(blob, rec) == tag {
			off := int(ttf_u32(blob, rec + 8))
			ln  := int(ttf_u32(blob, rec + 12))
			if off >= 0 && ln >= 0 && off + ln <= len(blob) {
				return off, ln, true
			}
			return 0, 0, false
		}
	}
	return 0, 0, false
}

@(private, require_results)
font_open :: proc(font: ^Font, blob: []byte, face: int) -> bool {
	if face < 0 || len(blob) < 12 do return false
	start := 0
	if ttf_u32(blob, 0) == ttf_tag("ttcf") {
		num_fonts := int(ttf_u32(blob, 8))
		if face >= num_fonts || 12 + (face + 1) * 4 > len(blob) do return false
		start = int(ttf_u32(blob, 12 + face * 4))
	} else if face != 0 {
		return false
	}

	head_off, head_len, head_ok := ttf_find_table(blob, start, ttf_tag("head"))
	hhea_off, hhea_len, hhea_ok := ttf_find_table(blob, start, ttf_tag("hhea"))
	maxp_off, maxp_len, maxp_ok := ttf_find_table(blob, start, ttf_tag("maxp"))
	hmtx_off, _,        hmtx_ok := ttf_find_table(blob, start, ttf_tag("hmtx"))
	cmap_off, cmap_len, cmap_ok := ttf_find_table(blob, start, ttf_tag("cmap"))
	loca_off, _,        loca_ok := ttf_find_table(blob, start, ttf_tag("loca"))
	glyf_off, _,        glyf_ok := ttf_find_table(blob, start, ttf_tag("glyf"))

	if !head_ok || head_len < 54 || !hhea_ok || hhea_len < 36 || !maxp_ok || maxp_len < 6 ||
	   !hmtx_ok || !cmap_ok || cmap_len < 4 || !loca_ok || !glyf_ok {
		return false
	}

	units_per_em := f32(ttf_u16(blob, head_off + 18))
	if !(units_per_em > 0) do return false

	// Pick best Unicode cmap subtable (prefer Format 12, else Format 4).
	num_sub := int(ttf_u16(blob, cmap_off + 2))
	best_off := -1
	best_fmt := u16(0)
	for i in 0 ..< num_sub {
		rec := cmap_off + 4 + i * 8
		if rec + 8 > len(blob) do break
		plat := ttf_u16(blob, rec)
		enc  := ttf_u16(blob, rec + 2)
		sub  := cmap_off + int(ttf_u32(blob, rec + 4))
		if sub + 4 > len(blob) do continue
		fmt_id := ttf_u16(blob, sub)
		if (plat == 3 && enc == 10 && fmt_id == 12) || (plat == 0 && fmt_id == 12) {
			best_off = sub
			best_fmt = 12
			break
		}
		if ((plat == 3 && (enc == 1 || enc == 0)) || plat == 0) && fmt_id == 4 && best_fmt != 4 {
			best_off = sub
			best_fmt = 4
		}
	}
	if best_off < 0 do return false

	font.head_off     = head_off
	font.hhea_off     = hhea_off
	font.maxp_off     = maxp_off
	font.hmtx_off     = hmtx_off
	font.cmap_sub_off = best_off
	font.cmap_format  = best_fmt
	font.loca_off     = loca_off
	font.glyf_off     = glyf_off
	font.loca_is_long = ttf_i16(blob, head_off + 50) != 0
	font.num_glyphs   = int(ttf_u16(blob, maxp_off + 4))
	font.num_hmetrics = int(ttf_u16(blob, hhea_off + 34))
	font.ascent       = f32(ttf_i16(blob, hhea_off + 4))
	font.descent      = f32(ttf_i16(blob, hhea_off + 6))
	font.line_gap     = f32(ttf_i16(blob, hhea_off + 8))
	font.units_per_em = units_per_em
	font.blob         = blob
	font.shaper_ready = true
	return true
}

@(private)
font_close :: proc(font: ^Font) {
	font^ = Font{ slot = font.slot, generation = font.generation }
}

// Return ok = false so text.odin uses the built-in rune-by-rune path via font_glyph (with fallback chains).
@(private, require_results)
font_shape :: proc(
	font:        ^Font,
	text:        string,
	glyphs:      []Shaped_Glyph,
	glyph_bytes: []u32,
) -> (count: int, advance_fu: i32, ok: bool) {
	_ = font; _ = text; _ = glyphs; _ = glyph_bytes
	return 0, 0, false
}

@(private = "file")
ttf_find_glyph :: proc(font: ^Font, ch: rune) -> u16 {
	b   := font.blob
	cp  := u32(ch)
	sub := font.cmap_sub_off
	if font.cmap_format == 12 {
		ngroups := int(ttf_u32(b, sub + 12))
		lo, hi  := 0, ngroups - 1
		for lo <= hi {
			mid := (lo + hi) / 2
			rec := sub + 16 + mid * 12
			s   := ttf_u32(b, rec)
			e   := ttf_u32(b, rec + 4)
			if cp < s {
				hi = mid - 1
			} else if cp > e {
				lo = mid + 1
			} else {
				return u16(ttf_u32(b, rec + 8) + (cp - s))
			}
		}
		return 0
	}
	if font.cmap_format == 4 && cp <= 0xFFFF {
		seg_count := int(ttf_u16(b, sub + 6)) / 2
		end_off   := sub + 14
		start_off := end_off + seg_count * 2 + 2
		delta_off := start_off + seg_count * 2
		range_off := delta_off + seg_count * 2
		for i in 0 ..< seg_count {
			end_code := u32(ttf_u16(b, end_off + i * 2))
			if cp > end_code do continue
			start_code := u32(ttf_u16(b, start_off + i * 2))
			if cp < start_code do return 0
			id_range := int(ttf_u16(b, range_off + i * 2))
			if id_range == 0 {
				delta := i32(ttf_i16(b, delta_off + i * 2))
				return u16((i32(cp) + delta) & 0xFFFF)
			}
			glyph_off := range_off + i * 2 + id_range + int(cp - start_code) * 2
			gid := ttf_u16(b, glyph_off)
			if gid == 0 do return 0
			delta := i32(ttf_i16(b, delta_off + i * 2))
			return u16((i32(gid) + delta) & 0xFFFF)
		}
	}
	return 0
}

@(private, require_results)
font_glyph :: proc(font: ^Font, ch: rune) -> Shaped_Glyph {
	gid := ttf_find_glyph(font, ch)
	if font.num_hmetrics <= 0 do return { id = gid }
	idx := min(int(gid), font.num_hmetrics - 1)
	adv := ttf_u16(font.blob, font.hmtx_off + idx * 4)
	return Shaped_Glyph{ id = gid, advance_x = i16(adv) }
}

@(private = "file")
ttf_glyph_offset :: proc(font: ^Font, glyph_id: u16) -> (off: int, has_outline: bool) {
	idx := int(glyph_id)
	if idx < 0 || idx >= font.num_glyphs do return 0, false
	g0, g1: int
	if font.loca_is_long {
		g0 = int(ttf_u32(font.blob, font.loca_off + idx * 4))
		g1 = int(ttf_u32(font.blob, font.loca_off + (idx + 1) * 4))
	} else {
		g0 = int(ttf_u16(font.blob, font.loca_off + idx * 2)) * 2
		g1 = int(ttf_u16(font.blob, font.loca_off + (idx + 1) * 2)) * 2
	}
	if g1 <= g0 || font.glyf_off + g0 + 10 > len(font.blob) do return 0, false
	return font.glyf_off + g0, true
}

@(private, require_results)
glyph_box :: proc(font: ^Font, glyph_id: u16, scale, shift_x_px: f32) -> (x0, y0, x1, y1: i32) {
	off, ok := ttf_glyph_offset(font, glyph_id)
	if !ok do return 0, 0, 0, 0
	gx0 := f32(ttf_i16(font.blob, off + 2))
	gy0 := f32(ttf_i16(font.blob, off + 4))
	gx1 := f32(ttf_i16(font.blob, off + 6))
	gy1 := f32(ttf_i16(font.blob, off + 8))
	x0 = i32(math.floor(gx0 * scale + shift_x_px))
	y0 = i32(math.floor(-gy1 * scale))
	x1 = i32(math.ceil(gx1 * scale + shift_x_px))
	y1 = i32(math.ceil(-gy0 * scale))
	return x0, y0, x1, y1
}

@(private = "file")
TTF_Edge :: struct {
	x0, y0, x1, y1: f32,
	dir:            f32, // +1 downward, -1 upward
}

@(private = "file")
ttf_push_edge :: proc(edges: ^[TTF_EDGE_MAX]TTF_Edge, count: ^int, ax, ay, bx, by: f32) {
	if abs(by - ay) < 1e-5 || count^ >= TTF_EDGE_MAX do return
	if ay < by {
		edges[count^] = { ax, ay, bx, by, 1.0 }
	} else {
		edges[count^] = { bx, by, ax, ay, -1.0 }
	}
	count^ += 1
}

@(private = "file")
ttf_push_quad :: proc(edges: ^[TTF_EDGE_MAX]TTF_Edge, count: ^int, x0, y0, cx, cy, x1, y1: f32) {
	px, py := x0, y0
	for step in 1 ..= TTF_SUBDIV_STEPS {
		t  := f32(step) / f32(TTF_SUBDIV_STEPS)
		it := 1.0 - t
		nx := it * it * x0 + 2.0 * it * t * cx + t * t * x1
		ny := it * it * y0 + 2.0 * it * t * cy + t * t * y1
		ttf_push_edge(edges, count, px, py, nx, ny)
		px, py = nx, ny
	}
}

@(private = "file")
ttf_collect_simple :: proc(
	font:         ^Font,
	off:          int,
	m00, m01, m10, m11, tx, ty: f32,
	edges:        ^[TTF_EDGE_MAX]TTF_Edge,
	edge_count:   ^int,
) {
	b := font.blob
	n_contours := int(ttf_i16(b, off))
	if n_contours <= 0 || n_contours > TTF_CONTOURS_MAX do return

	ends: [TTF_CONTOURS_MAX]int
	p := off + 10
	for i in 0 ..< n_contours {
		ends[i] = int(ttf_u16(b, p))
		p += 2
	}
	num_pts := ends[n_contours - 1] + 1
	if num_pts <= 0 || num_pts > TTF_POINTS_MAX do return

	inst_len := int(ttf_u16(b, p))
	p += 2 + inst_len
	if p >= len(b) do return

	flags: [TTF_POINTS_MAX]u8
	xs:    [TTF_POINTS_MAX]f32
	ys:    [TTF_POINTS_MAX]f32

	fi := 0
	for fi < num_pts && p < len(b) {
		fl := b[p]; p += 1
		flags[fi] = fl; fi += 1
		if (fl & 8) != 0 && p < len(b) {
			rep := int(b[p]); p += 1
			for _ in 0 ..< rep {
				if fi >= num_pts do break
				flags[fi] = fl; fi += 1
			}
		}
	}

	cur_x := i32(0)
	for i in 0 ..< num_pts {
		fl := flags[i]
		if (fl & 2) != 0 {
			if p >= len(b) do return
			dx := i32(b[p]); p += 1
			cur_x += dx if (fl & 16) != 0 else -dx
		} else if (fl & 16) == 0 {
			if p + 2 > len(b) do return
			cur_x += i32(ttf_i16(b, p)); p += 2
		}
		xs[i] = f32(cur_x)
	}

	cur_y := i32(0)
	for i in 0 ..< num_pts {
		fl := flags[i]
		if (fl & 4) != 0 {
			if p >= len(b) do return
			dy := i32(b[p]); p += 1
			cur_y += dy if (fl & 32) != 0 else -dy
		} else if (fl & 32) == 0 {
			if p + 2 > len(b) do return
			cur_y += i32(ttf_i16(b, p)); p += 2
		}
		ys[i] = f32(cur_y)
	}

	// Transform points into bitmap-local pixel coordinates (y down).
	for i in 0 ..< num_pts {
		ox, oy := xs[i], ys[i]
		xs[i] = m00 * ox + m01 * oy + tx
		ys[i] = m10 * ox + m11 * oy + ty
	}

	start := 0
	for c in 0 ..< n_contours {
		end := ends[c]
		n   := end - start + 1
		if n < 2 {
			start = end + 1
			continue
		}

		// Find contour start on-curve point.
		sx, sy: f32
		idx0 := start
		if (flags[start] & 1) != 0 {
			sx, sy = xs[start], ys[start]
			idx0 = start + 1
		} else if (flags[end] & 1) != 0 {
			sx, sy = xs[end], ys[end]
			idx0 = start
		} else {
			sx = (xs[start] + xs[end]) * 0.5
			sy = (ys[start] + ys[end]) * 0.5
			idx0 = start
		}

		px, py := sx, sy
		has_ctrl := false
		cx, cy: f32
		for step in 0 ..< n {
			idx := start + ((idx0 - start + step) % n)
			x, y := xs[idx], ys[idx]
			on_curve := (flags[idx] & 1) != 0
			if on_curve {
				if has_ctrl {
					ttf_push_quad(edges, edge_count, px, py, cx, cy, x, y)
					has_ctrl = false
				} else {
					ttf_push_edge(edges, edge_count, px, py, x, y)
				}
				px, py = x, y
			} else {
				if has_ctrl {
					mx, my := (cx + x) * 0.5, (cy + y) * 0.5
					ttf_push_quad(edges, edge_count, px, py, cx, cy, mx, my)
					px, py = mx, my
				}
				cx, cy = x, y
				has_ctrl = true
			}
		}
		if has_ctrl {
			ttf_push_quad(edges, edge_count, px, py, cx, cy, sx, sy)
		} else {
			ttf_push_edge(edges, edge_count, px, py, sx, sy)
		}
		start = end + 1
	}
}

@(private)
glyph_rasterize :: proc(font: ^Font, glyph_id: u16, scale, shift_x_px: f32, pixels: []u8, width_px, height_px, pitch_bytes: i32) {
	assert(width_px <= pitch_bytes && int(pitch_bytes) * int(height_px) <= len(pixels))
	for row in 0 ..< int(height_px) {
		for col in 0 ..< int(width_px) {
			pixels[row * int(pitch_bytes) + col] = 0
		}
	}
	if width_px <= 0 || height_px <= 0 || width_px > TTF_SCANLINE_MAX_W do return

	off, ok := ttf_glyph_offset(font, glyph_id)
	if !ok do return
	bx0, by0, _, _ := glyph_box(font, glyph_id, scale, shift_x_px)
	tx := shift_x_px - f32(bx0)
	ty := -f32(by0)

	edges: [TTF_EDGE_MAX]TTF_Edge
	edge_count := 0

	n_contours := ttf_i16(font.blob, off)
	if n_contours >= 0 {
		ttf_collect_simple(font, off, scale, 0, 0, -scale, tx, ty, &edges, &edge_count)
	} else {
		// Compound glyph (bounded non-recursive loop).
		b := font.blob
		p := off + 10
		for _ in 0 ..< TTF_COMP_PARTS_MAX {
			if p + 4 > len(b) do break
			fl  := ttf_u16(b, p); p += 2
			cid := ttf_u16(b, p); p += 2
			arg1, arg2: f32
			if (fl & 1) != 0 {
				arg1 = f32(ttf_i16(b, p)); p += 2
				arg2 = f32(ttf_i16(b, p)); p += 2
			} else {
				arg1 = f32(i8(b[p])); p += 1
				arg2 = f32(i8(b[p])); p += 1
			}
			a, bb, c, d := f32(1), f32(0), f32(0), f32(1)
			if (fl & 8) != 0 {
				s := f32(ttf_i16(b, p)) / 16384.0; p += 2
				a, d = s, s
			} else if (fl & 64) != 0 {
				a = f32(ttf_i16(b, p)) / 16384.0; p += 2
				d = f32(ttf_i16(b, p)) / 16384.0; p += 2
			} else if (fl & 128) != 0 {
				a  = f32(ttf_i16(b, p)) / 16384.0; p += 2
				bb = f32(ttf_i16(b, p)) / 16384.0; p += 2
				c  = f32(ttf_i16(b, p)) / 16384.0; p += 2
				d  = f32(ttf_i16(b, p)) / 16384.0; p += 2
			}
			if (fl & 2) == 0 {
				arg1, arg2 = 0, 0
			}
			if sub_off, sub_ok := ttf_glyph_offset(font, cid); sub_ok && ttf_i16(b, sub_off) >= 0 {
				ttf_collect_simple(
					font, sub_off,
					a * scale, c * scale, -bb * scale, -d * scale,
					arg1 * scale + tx, -arg2 * scale + ty,
					&edges, &edge_count,
				)
			}
			if (fl & 32) == 0 do break
		}
	}

	if edge_count == 0 do return

	// Analytic horizontal coverage accumulation (trapezoid area per pixel, non-zero winding).
	scanline: [TTF_SCANLINE_MAX_W + 1]f32
	w := int(width_px)
	for y in 0 ..< int(height_px) {
		for x in 0 ..= w do scanline[x] = 0
		y_top := f32(y)
		y_bot := f32(y + 1)

		for ei in 0 ..< edge_count {
			e := edges[ei]
			if e.y1 <= y_top || e.y0 >= y_bot do continue

			sy0 := max(e.y0, y_top)
			sy1 := min(e.y1, y_bot)
			dy  := sy1 - sy0
			if dy <= 1e-6 do continue

			inv_dy := 1.0 / (e.y1 - e.y0)
			sx0 := e.x0 + (e.x1 - e.x0) * (sy0 - e.y0) * inv_dy
			sx1 := e.x0 + (e.x1 - e.x0) * (sy1 - e.y0) * inv_dy
			xm  := (sx0 + sx1) * 0.5
			ix  := int(math.floor(xm))
			cov := dy * e.dir
			if ix < 0 {
				scanline[0] += cov
			} else if ix < w {
				frac := xm - f32(ix)
				scanline[ix]     += cov * (1.0 - frac)
				scanline[ix + 1] += cov * frac
			}
		}

		acc := f32(0)
		row_base := y * int(pitch_bytes)
		for x in 0 ..< w {
			acc += scanline[x]
			v   := clamp(abs(acc), 0.0, 1.0)
			pixels[row_base + x] = u8(v * 255.0 + 0.5)
		}
	}
}
