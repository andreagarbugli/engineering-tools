#define PRIM_KIND_MASK    0xFFu
#define PRIM_KIND_RECT    0u
#define PRIM_KIND_CAPSULE 1u
#define PRIM_KIND_GLYPH   2u
#define PRIM_KIND_IMAGE   3u
#define PRIM_KIND_QUAD    4u
#define QUAD_CORNER_REACH_PX 8.0 // base.QUAD_CORNER_REACH_PX
#define PRIM_FLAG_HATCH   (1u << 8)
#define PRIM_FLAG_NEAREST (1u << 9)
#define PRIM_FLAG_GLASS   (1u << 10)
#define PRIM_FLAG_PREMUL  (1u << 11) // As in every render target

// Set by vs_main: rarely used fields the pixel shader has to fetch
#define PRIM_FEATURE_GRAD   (1u << 13)
#define PRIM_FEATURE_INSET  (1u << 14)
#define PRIM_FEATURE_SHADOW (1u << 15)
#define PRIM_FEATURE_MASK   (PRIM_FEATURE_GRAD | PRIM_FEATURE_INSET | PRIM_FEATURE_SHADOW)

#define TEX_SLOT_SCENE 0xFFFFu // gfx.TEXTURE_SLOT_SCENE

Texture2D<float>  glyph_atlas    : register(t1);
Texture2D<float4> image_tex      : register(t2);
Texture2D<float4> blur_tex       : register(t3); // 2-pass Dual Kawase blurred scene_tex
SamplerState      glyph_sampler  : register(s0); // Glyphs, PRIM_FLAG_NEAREST
SamplerState      linear_sampler : register(s1); // Images

cbuffer FrameConstants : register(b0) {
    float2 viewport_size_px;
    float  text_gamma;
    uint   instance_offset;
    float2 scene_size_px;
    float2 viewport_origin_px; // Screen origin of the active render target (0,0 on swapchain)
};

struct Primitive_Instance {
    float2 pos_px;
    float2 size_px;
    float4 radii_px;
    float4 borders_px;
    float4 clip_px;
    float4 uv_rect;
    float2 shadow_offset_px;
    float  shadow_blur_px;
    float  grad_stop;
    uint   fill_color;
    uint   fill_color_mid;
    uint   fill_color_end;
    uint   border_color;
    uint   shadow_color;
    uint   inset_color;
    float  inset_px;
    uint   kind_flags;
};

StructuredBuffer<Primitive_Instance> prims : register(t0);

// What nearly every pixel needs comes flat from vs_main. Only gradients, insets, shadows and glass read the
// 128-byte instance (6 to 10 % of the frame at 100k rects on an Iris Xe).
struct PS_Input {
    float4                 sv_pos  : SV_Position;
    float2                 px_pos  : TEXCOORD0;
    float2                 uv      : TEXCOORD1;
    nointerpolation float4 box     : TEXCOORD2; // pos_px, size_px (capsule: end points)
    nointerpolation float4 radii   : TEXCOORD3;
    nointerpolation float4 borders : TEXCOORD4;
    nointerpolation uint4  packed  : TEXCOORD5; // Fill, border, kind_flags | features, prim_id
};

float4 unpack_rgba8(uint c) {
    float r = (c >> 0)  & 0xFF;
    float g = (c >> 8)  & 0xFF;
    float b = (c >> 16) & 0xFF;
    float a = (c >> 24) & 0xFF;
    return float4(r, g, b, a) / 255.0;
}

float sd_rounded_box_4(float2 p, float2 half_size, float4 radii) {
    float2 side = (p.x > 0.0) ? radii.yz : radii.xw;
    float  r    = (p.y > 0.0) ? side.y   : side.x;
    r = min(r, min(half_size.x, half_size.y));

    float2 q = abs(p) - half_size + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

float3 sd_rounded_box_4_grad(float2 p, float2 half_size, float4 radii) {
    float2 side = (p.x > 0.0) ? radii.yz : radii.xw;
    float  r    = (p.y > 0.0) ? side.y   : side.x;
    r = min(r, min(half_size.x, half_size.y));

    float2 s = float2(p.x >= 0.0 ? 1.0 : -1.0, p.y >= 0.0 ? 1.0 : -1.0);
    float2 q = abs(p) - half_size + r;
    float  d = min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;

    float2 g;
    if (q.x > 0.0 && q.y > 0.0) {
        g = normalize(q);
    } else if (q.x > q.y) {
        g = float2(1.0, 0.0);
    } else {
        g = float2(0.0, 1.0);
    }
    return float3(d, g * s);
}

float sd_capsule(float2 p, float2 a, float2 b, float r) {
    float2 pa = p - a;
    float2 ba = b - a;
    float  h  = saturate(dot(pa, ba) / max(dot(ba, ba), 1e-6));
    return length(pa - ba * h) - r;
}

PS_Input vs_main(uint vertex_id : SV_VertexID, uint instance_id : SV_InstanceID) {
    uint prim_index = instance_id + instance_offset;
    Primitive_Instance primitive = prims[prim_index];

    float2 corner = float2(vertex_id & 1, (vertex_id >> 1) & 1);
    float2 px = 0;
    float2 uv = 0;
    float4 edge_px = 0; // Quad: distance to its four edges

    uint kind = primitive.kind_flags & PRIM_KIND_MASK;
    switch (kind)
    {
        case PRIM_KIND_CAPSULE: {
            // Oriented quad from a (pos_px) to b (size_px), half-width radii_px.x
            float2 a   = primitive.pos_px;
            float2 b   = primitive.size_px;
            float  r   = primitive.radii_px.x;
            float  pad = r + 1.5;

            // Coarse AABB clip cull before rasterization.
            if (primitive.clip_px.z > primitive.clip_px.x && primitive.clip_px.w > primitive.clip_px.y) {
                float2 bb_min = min(a, b) - pad;
                float2 bb_max = max(a, b) + pad;
                if (bb_max.x <= primitive.clip_px.x || bb_min.x >= primitive.clip_px.z ||
                    bb_max.y <= primitive.clip_px.y || bb_min.y >= primitive.clip_px.w) {
                    px = 0;
                    break;
                }
            }

            float2 ab  = b - a;
            float  len = length(ab);
            float2 dir = (len > 1e-4) ? (ab / len) : float2(1.0, 0.0);
            float2 nrm = float2(-dir.y, dir.x);

            float along  = (corner.x == 0.0) ? -pad : (len + pad);
            float across = (corner.y == 0.0) ? -pad : pad;
            px = a + dir * along + nrm * across;
        } break;

        case PRIM_KIND_RECT: {
            float2 box_min = primitive.pos_px;
            float2 box_max = primitive.pos_px + primitive.size_px;

            // 1 px margin for round corners and shadows
            float  aa_pad   = (any(primitive.radii_px > 0.0) || primitive.shadow_blur_px > 0.0) ? 1.0 : 0.0;
            float2 quad_min = box_min - aa_pad;
            float2 quad_max = box_max + aa_pad;

            if (primitive.shadow_blur_px > 0.0) {
                float pad = primitive.shadow_blur_px + 1.0;
                quad_min = min(quad_min, box_min + primitive.shadow_offset_px - pad);
                quad_max = max(quad_max, box_max + primitive.shadow_offset_px + pad);
            }

            // No pixels outside clip_px
            if (primitive.clip_px.z > primitive.clip_px.x && primitive.clip_px.w > primitive.clip_px.y)
            {
                quad_min = max(quad_min, primitive.clip_px.xy);
                quad_max = min(quad_max, primitive.clip_px.zw);

                if (quad_min.x >= quad_max.x || quad_min.y >= quad_max.y) {
                    quad_max = quad_min; // Culled
                }
            }

            px = lerp(quad_min, quad_max, corner);
        } break;

        case PRIM_KIND_GLYPH: {
            float2 quad_min = primitive.pos_px;
            float2 quad_max = primitive.pos_px + primitive.size_px;

            if (primitive.clip_px.z > primitive.clip_px.x && primitive.clip_px.w > primitive.clip_px.y) {
                quad_min = max(quad_min, primitive.clip_px.xy);
                quad_max = min(quad_max, primitive.clip_px.zw);
                if (quad_min.x >= quad_max.x || quad_min.y >= quad_max.y) {
                    quad_max = quad_min; // Culled
                }
            }

            px = lerp(quad_min, quad_max, corner);
            float2 local_t = (px - primitive.pos_px) / max(primitive.size_px, 1e-4);
            uv = lerp(primitive.uv_rect.xy, primitive.uv_rect.zw, local_t);
        } break;

        case PRIM_KIND_IMAGE: {
            float2 box_min  = primitive.pos_px;
            float2 box_max  = primitive.pos_px + primitive.size_px;
            float  aa_pad   = (any(primitive.radii_px > 0.0) || primitive.shadow_blur_px > 0.0) ? 1.0 : 0.0;
            float2 quad_min = box_min - aa_pad;
            float2 quad_max = box_max + aa_pad;

            if (primitive.shadow_blur_px > 0.0) {
                float pad = primitive.shadow_blur_px + 1.0;
                quad_min = min(quad_min, box_min + primitive.shadow_offset_px - pad);
                quad_max = max(quad_max, box_max + primitive.shadow_offset_px + pad);
            }

            if (primitive.clip_px.z > primitive.clip_px.x && primitive.clip_px.w > primitive.clip_px.y) {
                quad_min = max(quad_min, primitive.clip_px.xy);
                quad_max = min(quad_max, primitive.clip_px.zw);
                if (quad_min.x >= quad_max.x || quad_min.y >= quad_max.y) {
                    quad_max = quad_min; // Culled
                }
            }

            px = lerp(quad_min, quad_max, corner);
            float2 local_t = (px - box_min) / max(primitive.size_px, 1e-4);
            uv = lerp(primitive.uv_rect.xy, primitive.uv_rect.zw, local_t);
            if ((primitive.kind_flags >> 16) == TEX_SLOT_SCENE) uv = px / scene_size_px;
        } break;

        case PRIM_KIND_QUAD: {
            // Corners a, b, c, d around the shape, c == d: a triangle. Bit n of tex_slot: edge n belongs to a neighbour too.
            float2 c[4]   = { primitive.pos_px, primitive.size_px, primitive.radii_px.xy, primitive.radii_px.zw };
            if (primitive.clip_px.z > primitive.clip_px.x && primitive.clip_px.w > primitive.clip_px.y) {
                float2 bb_min = min(min(c[0], c[1]), min(c[2], c[3])) - QUAD_CORNER_REACH_PX;
                float2 bb_max = max(max(c[0], c[1]), max(c[2], c[3])) + QUAD_CORNER_REACH_PX;
                if (bb_max.x <= primitive.clip_px.x || bb_min.x >= primitive.clip_px.z ||
                    bb_max.y <= primitive.clip_px.y || bb_min.y >= primitive.clip_px.w) {
                    px = 0;
                    break;
                }
            }
            uint   joined = primitive.kind_flags >> 16;

            float area = 0.0;
            for (uint k = 0; k < 4; k++) area += c[k].x * c[(k + 1) & 3].y - c[(k + 1) & 3].x * c[k].y;
            float turn = (area >= 0.0) ? 1.0 : -1.0; // Either way around is fine

            // Every edge as a line: outward normal, offset
            float3 edge[4];
            bool   real[4];
            for (uint e = 0; e < 4; e++) {
                float2 along  = c[(e + 1) & 3] - c[e];
                float  len    = length(along);
                real[e]       = len > 1e-3;
                float2 normal = real[e] ? turn * float2(along.y, -along.x) / len : 0.0;
                edge[e]       = float3(normal, dot(normal, c[e]));
            }
            for (uint f = 0; f < 4; f++) {
                if (real[f]) continue; // The missing edge of a triangle: a line through its tip
                float2 normal = -edge[(f + 2) & 3].xy;
                edge[f] = float3(normal, dot(normal, c[f]));
            }

            // This corner: where its two edges meet, each moved out by 1 px unless it is joined
            uint i      = (vertex_id == 2) ? 3 : (vertex_id == 3) ? 2 : vertex_id;
            uint before = (i + 3) & 3;
            uint after  = i;
            if (!real[before]) before = (before + 3) & 3;
            if (!real[after])  after  = (after + 1) & 3;
            float3 e1  = edge[before];
            float3 e2  = edge[after];
            bool   j1  = ((joined >> before) & 1) != 0;
            bool   j2  = ((joined >> after)  & 1) != 0;
            float  w1  = e1.z + (j1 ? 0.0 : 1.0);
            float  w2  = e2.z + (j2 ? 0.0 : 1.0);
            float  det = e1.x * e2.y - e1.y * e2.x;
            px = c[i];
            if (!(j1 && j2) && abs(det) > 1e-3) { // Between two joined edges: exactly the corner, or pinholes appear
                float2 move = float2(w1 * e2.y - w2 * e1.y, w2 * e1.x - w1 * e2.x) / det - c[i];
                px += move * min(1.0, QUAD_CORNER_REACH_PX / max(length(move), 1e-4));
            }

            // Distances to straight lines are linear, so interpolating them is exact
            [unroll] for (uint g = 0; g < 4; g++) edge_px[g] = dot(edge[g].xy, px) - edge[g].z;
        } break;

        default: {
            float2 err_size = max(primitive.size_px, float2(16.0, 16.0));
            px = lerp(primitive.pos_px, primitive.pos_px + err_size, corner);
        } break;
    }

    float2 local_px = px - viewport_origin_px;
    float2 ndc;
    ndc.x = (local_px.x / viewport_size_px.x) * 2.0 - 1.0;
    ndc.y = 1.0 - (local_px.y / viewport_size_px.y) * 2.0;

    PS_Input o;
    o.sv_pos  = float4(ndc, 0.0, 1.0);
    o.px_pos  = px;
    o.uv      = uv;
    o.box     = float4(primitive.pos_px, primitive.size_px);
    o.radii   = primitive.radii_px;
    o.borders = (kind == PRIM_KIND_CAPSULE || kind == PRIM_KIND_QUAD) ? primitive.clip_px : primitive.borders_px;
    if (kind == PRIM_KIND_QUAD) { o.px_pos = edge_px.xy; o.uv = edge_px.zw; }

    uint features = 0;
    if (primitive.grad_stop      > 0.0) features |= PRIM_FEATURE_GRAD;
    if (primitive.inset_px       > 0.0) features |= PRIM_FEATURE_INSET;
    if (primitive.shadow_blur_px > 0.0) features |= PRIM_FEATURE_SHADOW;
    o.packed = uint4(primitive.fill_color, primitive.border_color, primitive.kind_flags | features, prim_index);
    return o;
}

float4 ps_main(PS_Input input) : SV_Target {
    float4 out_color  = 0;
    uint   kind_flags = input.packed.z;
    uint   kind       = kind_flags & PRIM_KIND_MASK;
    [branch] switch (kind)
    {
        case PRIM_KIND_RECT: {
            float2 size_px = input.box.zw;
            float2 box_min = input.box.xy;
            float2 box_max = box_min + size_px;
            float4 borders = input.borders;

            // Fast path: sharp rects without a shadow. vs_main has already clamped the quad to them.
            [branch] if (all(input.radii == 0.0) && (kind_flags & (PRIM_FEATURE_MASK | PRIM_FLAG_HATCH)) == 0) {
                float4 col = unpack_rgba8(input.packed.x);
                [branch] if (any(borders > 0.0)) {
                    bool in_border = (borders.x > 0.0 && input.px_pos.y <  box_min.y + borders.x) ||
                                     (borders.y > 0.0 && input.px_pos.x >= box_max.x - borders.y) ||
                                     (borders.z > 0.0 && input.px_pos.y >= box_max.y - borders.z) ||
                                     (borders.w > 0.0 && input.px_pos.x <  box_min.x + borders.w);
                    if (in_border) {
                        col = unpack_rgba8(input.packed.y);
                    }
                }
                out_color = float4(col.rgb * col.a, col.a);
                break;
            }

            // Fast path: deep inside a solid box (including pills and opaque shadowed panels), only the fill shows.
            bool no_surface_fx = (kind_flags & (PRIM_FEATURE_GRAD | PRIM_FEATURE_INSET | PRIM_FLAG_HATCH)) == 0;
            bool skip_shadow   = (kind_flags & PRIM_FEATURE_SHADOW) == 0 || (input.packed.x >> 24) == 255u;
            [branch] if (no_surface_fx && skip_shadow) {
                float  max_r     = max(max(input.radii.x, input.radii.y), max(input.radii.z, input.radii.w)) + 1.0;
                float2 from_min  = input.px_pos - box_min;
                float2 from_max  = box_max - input.px_pos;
                bool   in_border = (from_min.y > borders.x + 1.0) && (from_max.x > borders.y + 1.0) &&
                                   (from_max.y > borders.z + 1.0) && (from_min.x > borders.w + 1.0);
                float2 inside    = min(from_min, from_max);
                [branch] if (in_border && (inside.x > max_r || inside.y > max_r)) {
                    float4 col = unpack_rgba8(input.packed.x);
                    out_color = float4(col.rgb * col.a, col.a);
                    break;
                }
            }

            // Outer edge
            float2 half_size = size_px * 0.5;
            float2 center    = box_min + half_size;

            float d_outer   = sd_rounded_box_4(input.px_pos - center, half_size, input.radii);
            float outer_cov = smoothstep(0.5, -0.5, d_outer);

            // Fill, hatch, inset and border, not in the shadow outside
            float4 surf_pm = 0;
            [branch] if (outer_cov > 0.0) {
                float4 fill_col = unpack_rgba8(input.packed.x);
                [branch] if ((kind_flags & PRIM_FEATURE_GRAD) != 0) {
                    Primitive_Instance p = prims[input.packed.w];
                    float  t       = saturate((input.px_pos.y - box_min.y) / max(size_px.y, 1.0));
                    float4 end_col = unpack_rgba8(p.fill_color_end);
                    [branch] if (p.grad_stop >= 1.0) {
                        fill_col = lerp(fill_col, end_col, t);
                    } else {
                        float4 mid_col = unpack_rgba8(p.fill_color_mid);
                        if (t < p.grad_stop) {
                            fill_col = lerp(fill_col, mid_col, t / p.grad_stop);
                        } else {
                            fill_col = lerp(mid_col, end_col, (t - p.grad_stop) / (1.0 - p.grad_stop));
                        }
                    }
                }

                float4 fill_pm = float4(fill_col.rgb * fill_col.a, fill_col.a);

                [branch] if ((kind_flags & PRIM_FLAG_HATCH) != 0) {
                    // 45 degree stripes, 3 px wide, every 8 px
                    float diag      = input.px_pos.x + input.px_pos.y;
                    float cell      = frac(diag / 8.0) * 8.0;
                    float stripe    = smoothstep(2.5, 3.5, cell) * (1.0 - smoothstep(5.5, 6.5, cell));
                    float4 hatch_pm = float4(0.0, 0.0, 0.0, 0.28 * stripe);

                    fill_pm = hatch_pm + fill_pm * (1.0 - hatch_pm.a);
                }

                [branch] if ((kind_flags & PRIM_FEATURE_INSET) != 0) {
                    Primitive_Instance p = prims[input.packed.w];
                    float top_y   = box_min.y + borders.x;
                    float inset_t = (input.px_pos.y >= top_y) ? saturate(1.0 - (input.px_pos.y - top_y) / p.inset_px) : 0.0;
                    float4 in_col = unpack_rgba8(p.inset_color);
                    float  in_a   = in_col.a * inset_t;
                    float4 in_pm  = float4(in_col.rgb * in_a, in_a);

                    fill_pm = in_pm + fill_pm * (1.0 - in_pm.a);
                }

                surf_pm = fill_pm;
                [branch] if (any(borders > 0.0)) {
                    float d_inner;
                    [branch] if (borders.x == borders.y && borders.x == borders.z && borders.x == borders.w) {
                        // Same width on all sides: concentric with the outer edge
                        d_inner = d_outer + borders.x;
                    } else {
                        // Different widths: a smaller inner box. Sides of 0 move out by 2 px
                        float4 inset = float4(
                            borders.x > 0.0 ? borders.x : -2.0,
                            borders.y > 0.0 ? borders.y : -2.0,
                            borders.z > 0.0 ? borders.z : -2.0,
                            borders.w > 0.0 ? borders.w : -2.0
                        );
                        float2 inner_min  = box_min + float2(inset.w, inset.x);
                        float2 inner_max  = box_max - float2(inset.y, inset.z);
                        float2 inner_half = max((inner_max - inner_min) * 0.5, 0.0);
                        float2 inner_ctr  = (inner_min + inner_max) * 0.5;
                        float4 inner_radii = max(input.radii - float4(
                            max(borders.w, borders.x),
                            max(borders.y, borders.x),
                            max(borders.y, borders.z),
                            max(borders.w, borders.z)
                        ), 0.0);
                        d_inner = sd_rounded_box_4(input.px_pos - inner_ctr, inner_half, inner_radii);
                    }

                    float  inner_cov  = smoothstep(0.5, -0.5, d_inner);
                    float4 border_col = unpack_rgba8(input.packed.y);
                    float4 border_pm  = float4(border_col.rgb * border_col.a, border_col.a);

                    surf_pm = lerp(border_pm, fill_pm, inner_cov);
                }

                surf_pm *= outer_cov;
            }

            // Shadow, not behind opaque pixels
            [branch] if ((kind_flags & PRIM_FEATURE_SHADOW) != 0 && surf_pm.a < 0.999) {
                Primitive_Instance p = prims[input.packed.w];
                float  d_sh       = sd_rounded_box_4(input.px_pos - (center + p.shadow_offset_px), half_size, input.radii);
                float  shadow_cov = smoothstep(p.shadow_blur_px, -p.shadow_blur_px, d_sh);
                float4 sh_col     = unpack_rgba8(p.shadow_color);
                float  sh_a       = sh_col.a * shadow_cov;
                float4 shadow_pm  = float4(sh_col.rgb * sh_a, sh_a);

                surf_pm = surf_pm + shadow_pm * (1.0 - surf_pm.a);
            }

            out_color = surf_pm;
        } break;

        case PRIM_KIND_CAPSULE: {
            // vs_main cannot clip an oriented quad, so it passes the clip rect in `borders`.
            float4 clip_px = input.borders;
            [branch] if (clip_px.z > clip_px.x && clip_px.w > clip_px.y) {
                if (input.px_pos.x < clip_px.x || input.px_pos.y < clip_px.y ||
                    input.px_pos.x > clip_px.z || input.px_pos.y > clip_px.w) {
                    discard;
                }
            }
            float  d   = sd_capsule(input.px_pos, input.box.xy, input.box.zw, input.radii.x);
            float  cov = smoothstep(0.5, -0.5, d);
            float4 col = unpack_rgba8(input.packed.x);
            float  a   = col.a * cov;
            out_color = float4(col.rgb * a, a);
        } break;

        case PRIM_KIND_GLYPH: {
            float cov = glyph_atlas.SampleLevel(glyph_sampler, input.uv, 0);
            if (cov <= 0.0) {
                discard;
            }
            [branch] if (text_gamma != 1.0) {
                cov = pow(abs(cov), text_gamma);
            }
            float4 col = unpack_rgba8(input.packed.x);
            float  a   = col.a * cov;

            out_color = float4(col.rgb * a, a);
        } break;

        case PRIM_KIND_IMAGE: {
            uint tex_slot = kind_flags >> 16;

            float4 tex_col;
            [branch] if (tex_slot == 0u) {
                // No texture: magenta checkerboard
                uint2 cell = uint2(floor(input.px_pos / 8.0));
                bool  odd  = ((cell.x ^ cell.y) & 1u) != 0u;
                tex_col = float4(odd ? float3(1.0, 0.0, 1.0) : float3(0.08, 0.0, 0.08), 1.0);
            } else if ((kind_flags & PRIM_FLAG_NEAREST) != 0u) {
                tex_col = image_tex.SampleLevel(glyph_sampler, input.uv, 0);
            } else {
                tex_col = image_tex.SampleLevel(linear_sampler, input.uv, 0);
            }

            float4 tint    = unpack_rgba8(input.packed.x);
            float4 tinted  = tex_col * tint;
            // A render target already holds rgb * a: scale it by the tint's alpha only.
            float  rgb_a   = ((kind_flags & PRIM_FLAG_PREMUL) != 0u) ? tint.a : tinted.a;
            float4 surf_pm = float4(tinted.rgb * rgb_a, tinted.a);

            // Fast path: sharp, no border
            [branch] if (any(input.radii > 0.0) || any(input.borders > 0.0) || (kind_flags & PRIM_FEATURE_SHADOW) != 0) {
                float2 box_min   = input.box.xy;
                float2 half_size = input.box.zw * 0.5;
                float2 center    = box_min + half_size;
                float  d_outer   = sd_rounded_box_4(input.px_pos - center, half_size, input.radii);
                float  outer_cov = smoothstep(0.5, -0.5, d_outer);

                [branch] if (any(input.borders > 0.0) && outer_cov > 0.0) {
                    float  d_inner    = d_outer + input.borders.x;
                    float  inner_cov  = smoothstep(0.5, -0.5, d_inner);
                    float4 border_col = unpack_rgba8(input.packed.y);
                    float4 border_pm  = float4(border_col.rgb * border_col.a, border_col.a);
                    surf_pm = lerp(border_pm, surf_pm, inner_cov);
                }
                surf_pm *= outer_cov;

                [branch] if ((kind_flags & PRIM_FEATURE_SHADOW) != 0 && surf_pm.a < 0.999) {
                    Primitive_Instance p = prims[input.packed.w];
                    float  d_sh       = sd_rounded_box_4(input.px_pos - (center + p.shadow_offset_px), half_size, input.radii);
                    float  shadow_cov = smoothstep(p.shadow_blur_px, -p.shadow_blur_px, d_sh);
                    float4 sh_col     = unpack_rgba8(p.shadow_color);
                    float  sh_a       = sh_col.a * shadow_cov;
                    float4 shadow_pm  = float4(sh_col.rgb * sh_a, sh_a);
                    surf_pm = surf_pm + shadow_pm * (1.0 - surf_pm.a);
                }
            }

            out_color = surf_pm;
        } break;

        case PRIM_KIND_QUAD: {
            // px_pos and uv hold the distances to the four edges, borders the clip rect
            float4 clip_px = input.borders;
            float2 at      = input.sv_pos.xy + viewport_origin_px;
            [branch] if (clip_px.z > clip_px.x && (any(at < clip_px.xy) || any(at > clip_px.zw))) discard;

            uint4  joined = (uint4(1, 2, 4, 8) & (kind_flags >> 16)) != 0;
            float4 cover  = max(saturate(0.5 - float4(input.px_pos, input.uv)), float4(joined));
            // Opposite edges together: right for lines thinner than 1 px too
            float  cov = saturate(cover.x + cover.z - 1.0) * saturate(cover.y + cover.w - 1.0);
            float4 col = unpack_rgba8(input.packed.x);
            float  a   = col.a * cov;
            out_color  = float4(col.rgb * a, a);
        } break;

        default: {
            uint2  cell = uint2(floor(input.px_pos / 8.0));
            bool   odd  = ((cell.x ^ cell.y) & 1u) != 0u;
            float3 rgb  = odd ? float3(1.0, 0.0, 1.0) : float3(0.08, 0.0, 0.08);

            out_color = float4(rgb, 1.0);
        } break;
    }

    return out_color;
}

// Separate pixel shader for PRIM_FLAG_GLASS so its register pressure never degrades occupancy of ps_main.
// inset_px       -> blur radius in px, 0 = clear
// grad_stop      -> refraction and colour fringe at the rim, 0..2
// fill_color     -> tint
// fill_color_mid -> highlight at the rim
float4 ps_glass(PS_Input input) : SV_Target {
    uint               kind_flags = input.packed.z;
    uint               tex_slot   = kind_flags >> 16;
    Primitive_Instance p          = prims[input.packed.w];
    float2             box_min    = p.pos_px;
    float2             half_size  = p.size_px * 0.5;
    float2             center     = box_min + half_size;
    float2             rel        = input.px_pos - center;
    float3             dg         = sd_rounded_box_4_grad(rel, half_size, p.radii_px);
    float              d_outer    = dg.x;
    float              outer_cov  = smoothstep(0.5, -0.5, d_outer);

    float4 surf_pm = 0;
    [branch] if (outer_cov > 0.0) {
        float2 normal_2d = dg.yz;
        float2 uv_per_px = (p.uv_rect.zw - p.uv_rect.xy) / max(p.size_px, 1e-4);
        float2 uv_min    = min(p.uv_rect.xy, p.uv_rect.zw);
        float2 uv_max    = max(p.uv_rect.xy, p.uv_rect.zw);
        if (tex_slot == TEX_SLOT_SCENE) {
            uv_per_px = 1.0 / scene_size_px;
            uv_min    = 0.5 * uv_per_px;
            uv_max    = (viewport_size_px - 0.5) * uv_per_px;
        }
        float  rim_px    = clamp(min(half_size.x, half_size.y) * 0.45, 8.0, 28.0);
        float  edge_t    = saturate(1.0 + d_outer / rim_px);
        float  bend      = edge_t * edge_t * edge_t * p.grad_stop;

        float2 sample_uv = clamp(input.uv - normal_2d * (bend * 18.0) * uv_per_px, uv_min, uv_max);
        float2 chrom_uv  = -normal_2d * (bend * 3.5) * uv_per_px;

        float3 bg_rgb;
        [branch] if (p.inset_px > 0.25 && tex_slot == TEX_SLOT_SCENE) {
            // Frosted over scene: pre-blurred by 2-pass half-res Dual Kawase (1-3 bilinear taps instead of 15 full-res).
            if (p.grad_stop > 0.01) {
                bg_rgb.r = blur_tex.SampleLevel(linear_sampler, clamp(sample_uv + chrom_uv, uv_min, uv_max), 0).r;
                bg_rgb.g = blur_tex.SampleLevel(linear_sampler, sample_uv, 0).g;
                bg_rgb.b = blur_tex.SampleLevel(linear_sampler, clamp(sample_uv - chrom_uv, uv_min, uv_max), 0).b;
            } else {
                bg_rgb = blur_tex.SampleLevel(linear_sampler, sample_uv, 0).rgb;
            }
        } else if (p.inset_px > 0.25) {
            // Frosted over a regular image texture: compact 4-tap rotated box filter.
            float2 d = uv_per_px * (p.inset_px * 0.5);
            float3 acc = image_tex.SampleLevel(linear_sampler, clamp(sample_uv + float2(-d.x, -d.y), uv_min, uv_max), 0).rgb;
            acc       += image_tex.SampleLevel(linear_sampler, clamp(sample_uv + float2( d.x, -d.y), uv_min, uv_max), 0).rgb;
            acc       += image_tex.SampleLevel(linear_sampler, clamp(sample_uv + float2(-d.x,  d.y), uv_min, uv_max), 0).rgb;
            acc       += image_tex.SampleLevel(linear_sampler, clamp(sample_uv + float2( d.x,  d.y), uv_min, uv_max), 0).rgb;
            bg_rgb     = acc * 0.25;
        } else {
            bg_rgb.r = image_tex.SampleLevel(linear_sampler, clamp(sample_uv + chrom_uv, uv_min, uv_max), 0).r;
            bg_rgb.g = image_tex.SampleLevel(linear_sampler, sample_uv, 0).g;
            bg_rgb.b = image_tex.SampleLevel(linear_sampler, clamp(sample_uv - chrom_uv, uv_min, uv_max), 0).b;
        }

        // Tint, sheen from the top, highlight at the rim
        float4 tint      = unpack_rgba8(p.fill_color);
        float3 glass_rgb = lerp(bg_rgb, tint.rgb, tint.a);

        float4 spec_col  = unpack_rgba8(p.fill_color_mid);
        float  rim_mask  = smoothstep(-3.0, -0.35, d_outer);
        float  spec_dir  = pow(saturate(dot(normal_2d, normalize(float2(-0.62, -0.78)))), 2.0);
        float  back_dir  = pow(saturate(dot(normal_2d, normalize(float2( 0.62,  0.78)))), 3.0) * 0.45;
        float  sheen_t   = saturate(1.0 - (input.px_pos.y - box_min.y) / max(p.size_px.y * 0.45, 1.0));
        glass_rgb       += spec_col.rgb * (spec_col.a * rim_mask * (0.25 + 0.75 * (spec_dir + back_dir)));
        glass_rgb       += spec_col.rgb * (spec_col.a * sheen_t * 0.07);

        surf_pm = float4(saturate(glass_rgb), 1.0);

        [branch] if (any(p.borders_px > 0.0)) {
            float  d_inner    = d_outer + p.borders_px.x;
            float  inner_cov  = smoothstep(0.5, -0.5, d_inner);
            float4 border_col = unpack_rgba8(p.border_color);
            float4 border_pm  = float4(border_col.rgb * border_col.a, border_col.a);
            surf_pm = lerp(border_pm + surf_pm * (1.0 - border_pm.a), surf_pm, inner_cov);
        }
        surf_pm *= outer_cov;
    }

    [branch] if (p.shadow_blur_px > 0.0 && surf_pm.a < 0.999) {
        float  d_sh       = sd_rounded_box_4(rel - p.shadow_offset_px, half_size, p.radii_px);
        float  shadow_cov = smoothstep(p.shadow_blur_px, -p.shadow_blur_px, d_sh);
        float4 sh_col     = unpack_rgba8(p.shadow_color);
        float  sh_a       = sh_col.a * shadow_cov;
        float4 shadow_pm  = float4(sh_col.rgb * sh_a, sh_a);
        surf_pm = surf_pm + shadow_pm * (1.0 - surf_pm.a);
    }

    return surf_pm;
}

// =================================================================================================
// 2-Pass Dual Kawase Blur (scissored half-res ping-pong over scene_tex)
// =================================================================================================

struct Fullscreen_PS_In {
    float4 sv_pos : SV_Position;
    float2 uv     : TEXCOORD0;
};

Fullscreen_PS_In vs_fullscreen(uint vid : SV_VertexID) {
    Fullscreen_PS_In o;
    float2 pos = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? -3.0 : 1.0);
    o.sv_pos   = float4(pos, 0.0, 1.0);
    o.uv       = float2(pos.x * 0.5 + 0.5, 0.5 - pos.y * 0.5);
    return o;
}

// viewport_size_px = source texture size; text_gamma = blur offset in texels; scene_size_px = max valid UV.
float4 ps_kawase_down(Fullscreen_PS_In input) : SV_Target {
    float2 uv_min = 0.5 / viewport_size_px;
    float2 uv_max = scene_size_px;
    float2 hp     = (0.5 * text_gamma) / viewport_size_px;
    float2 uv     = clamp(input.uv, uv_min, uv_max);
    float4 sum    = image_tex.SampleLevel(linear_sampler, uv, 0) * 4.0;
    sum += image_tex.SampleLevel(linear_sampler, clamp(uv + float2(-hp.x, -hp.y), uv_min, uv_max), 0);
    sum += image_tex.SampleLevel(linear_sampler, clamp(uv + float2( hp.x, -hp.y), uv_min, uv_max), 0);
    sum += image_tex.SampleLevel(linear_sampler, clamp(uv + float2(-hp.x,  hp.y), uv_min, uv_max), 0);
    sum += image_tex.SampleLevel(linear_sampler, clamp(uv + float2( hp.x,  hp.y), uv_min, uv_max), 0);
    return sum * (1.0 / 8.0);
}

float4 ps_kawase_up(Fullscreen_PS_In input) : SV_Target {
    float2 uv_min = 0.5 / viewport_size_px;
    float2 uv_max = scene_size_px;
    float2 hp     = (0.5 * text_gamma) / viewport_size_px;
    float2 uv     = clamp(input.uv, uv_min, uv_max);
    float4 sum    = 0;
    sum += image_tex.SampleLevel(linear_sampler, clamp(uv + float2(-hp.x * 2.0,  0.0), uv_min, uv_max), 0);
    sum += image_tex.SampleLevel(linear_sampler, clamp(uv + float2(-hp.x,        hp.y), uv_min, uv_max), 0) * 2.0;
    sum += image_tex.SampleLevel(linear_sampler, clamp(uv + float2( 0.0,         hp.y * 2.0), uv_min, uv_max), 0);
    sum += image_tex.SampleLevel(linear_sampler, clamp(uv + float2( hp.x,        hp.y), uv_min, uv_max), 0) * 2.0;
    sum += image_tex.SampleLevel(linear_sampler, clamp(uv + float2( hp.x * 2.0,  0.0), uv_min, uv_max), 0);
    sum += image_tex.SampleLevel(linear_sampler, clamp(uv + float2( hp.x,       -hp.y), uv_min, uv_max), 0) * 2.0;
    sum += image_tex.SampleLevel(linear_sampler, clamp(uv + float2( 0.0,        -hp.y * 2.0), uv_min, uv_max), 0);
    sum += image_tex.SampleLevel(linear_sampler, clamp(uv + float2(-hp.x,       -hp.y), uv_min, uv_max), 0) * 2.0;
    return sum * (1.0 / 12.0);
}
