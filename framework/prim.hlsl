#define PRIM_KIND_MASK    0xFFu
#define PRIM_KIND_RECT    0u
#define PRIM_KIND_CAPSULE 1u
#define PRIM_KIND_GLYPH   2u
#define PRIM_KIND_IMAGE   3u
#define PRIM_FLAG_HATCH   (1u << 8)
#define PRIM_FLAG_NEAREST (1u << 9)
#define PRIM_FLAG_GLASS   (1u << 10)
#define PRIM_FLAG_PREMUL  (1u << 11) // Texture already holds premultiplied colour (render targets)

// Set by vs_main only: which rarely used fields the pixel shader has to go and fetch
#define PRIM_FEATURE_GRAD   (1u << 13)
#define PRIM_FEATURE_INSET  (1u << 14)
#define PRIM_FEATURE_SHADOW (1u << 15)
#define PRIM_FEATURE_MASK   (PRIM_FEATURE_GRAD | PRIM_FEATURE_INSET | PRIM_FEATURE_SHADOW)

Texture2D<float>  glyph_atlas    : register(t1);
Texture2D<float4> image_tex      : register(t2);
SamplerState      glyph_sampler  : register(s0); // PointClamp (glyphs + PRIM_FLAG_NEAREST images)
SamplerState      linear_sampler : register(s1); // LinearClamp (default filtered images)

cbuffer FrameConstants : register(b0) {
    float2 viewport_size_px;
    float  text_gamma;
    uint   instance_offset;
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

// What nearly every pixel needs travels from the vertex shader as flat values, instead of each pixel
// reading its 128-byte instance back from the buffer (6 to 10 % of the frame at 100k rects on an Iris
// Xe). Only gradients, insets, shadows and glass still read it, inside their own branch.
struct PS_Input {
    float4                 sv_pos  : SV_Position;
    float2                 px_pos  : TEXCOORD0;
    float2                 uv      : TEXCOORD1;
    nointerpolation float4 box     : TEXCOORD2; // pos_px, size_px (capsule: end points a, b)
    nointerpolation float4 radii   : TEXCOORD3;
    nointerpolation float4 borders : TEXCOORD4;
    nointerpolation uint4  packed  : TEXCOORD5; // fill_color, border_color, kind_flags | features, prim_id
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

float sd_capsule(float2 p, float2 a, float2 b, float r) {
    float2 pa = p - a;
    float2 ba = b - a;
    float  h  = saturate(dot(pa, ba) / max(dot(ba, ba), 1e-6));
    return length(pa - ba * h) - r;
}

PS_Input vs_main(uint vertex_id : SV_VertexID, uint instance_id : SV_InstanceID) {
    uint prim_index = instance_id + instance_offset;
    Primitive_Instance primitive = prims[prim_index];

    float2 corner = float2(vertex_id & 1, (vertex_id >> 1) & 1); // (0,0), (1,0), (0,1), (1,1)
    float2 px = 0;
    float2 uv = 0;

    uint kind = primitive.kind_flags & PRIM_KIND_MASK;
    switch (kind)
    {
        case PRIM_KIND_CAPSULE: {
            // Oriented bounding quad from a (pos_px) to b (size_px) with half-width r (radii_px.x)
            float2 a   = primitive.pos_px;
            float2 b   = primitive.size_px;
            float  r   = primitive.radii_px.x;
            float  pad = r + 1.5;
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

            // 1. Base quad (1 px AA margin only needed for rounded corners or drop shadows)
            float  aa_pad   = (any(primitive.radii_px > 0.0) || primitive.shadow_blur_px > 0.0) ? 1.0 : 0.0;
            float2 quad_min = box_min - aa_pad;
            float2 quad_max = box_max + aa_pad;

            // 2. Expand only if this primitive casts a drop shadow
            if (primitive.shadow_blur_px > 0.0) {
                float pad = primitive.shadow_blur_px + 1.0;
                quad_min = min(quad_min, box_min + primitive.shadow_offset_px - pad);
                quad_max = max(quad_max, box_max + primitive.shadow_offset_px + pad);
            }

            // 3. Clamp quad to clip_px so off-clip pixels aren't even rasterized
            if (primitive.clip_px.z > primitive.clip_px.x && primitive.clip_px.w > primitive.clip_px.y)
            {
                quad_min = max(quad_min, primitive.clip_px.xy);
                quad_max = min(quad_max, primitive.clip_px.zw);

                if (quad_min.x >= quad_max.x || quad_min.y >= quad_max.y) {
                    quad_max = quad_min; // Zero-area quad -> culled by GPU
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
                    quad_max = quad_min; // Zero-area quad -> culled by GPU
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
                    quad_max = quad_min; // Zero-area quad -> culled by GPU
                }
            }

            px = lerp(quad_min, quad_max, corner);
            float2 local_t = (px - box_min) / max(primitive.size_px, 1e-4);
            uv = lerp(primitive.uv_rect.xy, primitive.uv_rect.zw, local_t);
        } break;

        default: {
            float2 err_size = max(primitive.size_px, float2(16.0, 16.0));
            px = lerp(primitive.pos_px, primitive.pos_px + err_size, corner);
        } break;
    }

    float2 ndc;
    ndc.x = (px.x / viewport_size_px.x) * 2.0 - 1.0;
    ndc.y = 1.0 - (px.y / viewport_size_px.y) * 2.0;

    PS_Input o;
    o.sv_pos  = float4(ndc, 0.0, 1.0);
    o.px_pos  = px;
    o.uv      = uv;
    o.box     = float4(primitive.pos_px, primitive.size_px);
    o.radii   = primitive.radii_px;
    o.borders = (kind == PRIM_KIND_CAPSULE) ? primitive.clip_px : primitive.borders_px;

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

            // Fast path: sharp solid/bordered rects (tables, tree guides, hairlines, splitters) -> zero SDF / zero sqrt.
            // (vs_main already clamps quad_min/quad_max tightly to box bounds and clip_px when radii == 0 && shadow == 0.)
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

            // Stage 2: Deep inside a box without gradient, hatch, inset or shadow, only the fill shows.
            // Panels are mostly such pixels: a third of the GPU time of a studio frame on an Iris Xe.
            [branch] if ((kind_flags & (PRIM_FEATURE_MASK | PRIM_FLAG_HATCH)) == 0) {
                float4 widest  = max(input.radii, borders);
                float  edge_px = max(max(widest.x, widest.y), max(widest.z, widest.w)) + 1.0;
                float2 inside  = min(input.px_pos - box_min, box_max - input.px_pos);
                [branch] if (min(inside.x, inside.y) > edge_px) {
                    float4 col = unpack_rgba8(input.packed.x);
                    out_color = float4(col.rgb * col.a, col.a);
                    break;
                }
            }

            // Stage 3: Outer rounded-box SDF
            float2 half_size = size_px * 0.5;
            float2 center    = box_min + half_size;

            float d_outer   = sd_rounded_box_4(input.px_pos - center, half_size, input.radii);
            float outer_cov = smoothstep(0.5, -0.5, d_outer);

            // Stage 4: Fill, hatch, inset, & border (skipped entirely on outer drop-shadow halo pixels)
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
                    // 45-degree diagonal stripes every 8 px (3 px stripe width, 1 px AA)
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
                        // Fast path: uniform border is concentric with the outer SDF
                        d_inner = d_outer + borders.x;
                    } else {
                        // Asymmetric borders: shift & shrink inner box (push 0-width sides out by -2 px)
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

            // Stage 5: Optional drop shadow behind surface (skipped on opaque interior where surf_pm.a == 1)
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
            // Oriented capsule quads cannot be axis-aligned clipped in vs_main -> clip in PS.
            // vs_main passes the clip rect in `borders`, which capsules do not use.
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

            // Frosted Acrylic & Liquid Glass path (PRIM_FLAG_GLASS):
            //   inset_px       -> frost blur radius in px (0 = clear liquid lens, 6..20 = frosted acrylic)
            //   grad_stop      -> liquid curved-rim refraction & chromatic dispersion strength (0..2)
            //   fill_color     -> glass tint wash (RGB + wash alpha)
            //   fill_color_mid -> studio specular rim highlight (RGB + strength)
            [branch] if ((kind_flags & PRIM_FLAG_GLASS) != 0u && tex_slot != 0u) {
                Primitive_Instance p = prims[input.packed.w];
                float2 box_min   = p.pos_px;
                float2 half_size = p.size_px * 0.5;
                float2 center    = box_min + half_size;
                float2 rel       = input.px_pos - center;
                float  d_outer   = sd_rounded_box_4(rel, half_size, p.radii_px);
                float  outer_cov = smoothstep(0.5, -0.5, d_outer);

                float4 surf_pm = 0;
                [branch] if (outer_cov > 0.0) {
                    // 2D SDF outward normal for curved liquid rim refraction & studio specular highlight
                    float  dx        = sd_rounded_box_4(rel + float2(1.0, 0.0), half_size, p.radii_px) - d_outer;
                    float  dy        = sd_rounded_box_4(rel + float2(0.0, 1.0), half_size, p.radii_px) - d_outer;
                    float2 normal_2d = normalize(float2(dx, dy) + 1e-5);

                    float2 uv_per_px = (p.uv_rect.zw - p.uv_rect.xy) / max(p.size_px, 1e-4);
                    float  rim_px    = clamp(min(half_size.x, half_size.y) * 0.45, 8.0, 28.0);
                    float  edge_t    = saturate(1.0 + d_outer / rim_px);
                    float  bend      = edge_t * edge_t * edge_t * p.grad_stop;

                    float2 sample_uv = input.uv - normal_2d * (bend * 18.0) * uv_per_px;
                    float2 chrom_uv  = -normal_2d * (bend * 3.5) * uv_per_px;

                    float3 bg_rgb;
                    [branch] if (p.inset_px > 0.25) {
                        // 13-tap dual-ring Vogel disc frosted blur (smooth isotropic bokeh, zero grid banding)
                        static const float2 RING[12] = {
                            float2( 1.0000,  0.0000), float2( 0.5000,  0.8660), float2(-0.5000,  0.8660),
                            float2(-1.0000,  0.0000), float2(-0.5000, -0.8660), float2( 0.5000, -0.8660),
                            float2( 0.8660,  0.5000), float2( 0.0000,  1.0000), float2(-0.8660,  0.5000),
                            float2(-0.8660, -0.5000), float2( 0.0000, -1.0000), float2( 0.8660, -0.5000)
                        };
                        float2 blur_uv = uv_per_px * p.inset_px;
                        float3 acc = image_tex.SampleLevel(linear_sampler, sample_uv, 0).rgb * 2.0;
                        float  wsum = 2.0;
                        [unroll] for (int ring_inner_idx = 0; ring_inner_idx < 6; ring_inner_idx++) {
                            acc  += image_tex.SampleLevel(linear_sampler, sample_uv + RING[ring_inner_idx] * blur_uv * 0.5, 0).rgb * 1.2;
                            wsum += 1.2;
                        }
                        [unroll] for (int ring_outer_idx = 6; ring_outer_idx < 12; ring_outer_idx++) {
                            acc  += image_tex.SampleLevel(linear_sampler, sample_uv + RING[ring_outer_idx] * blur_uv, 0).rgb * 0.8;
                            wsum += 0.8;
                        }
                        bg_rgb = acc / wsum;
                        if (p.grad_stop > 0.01) {
                            // Blend subtle chromatic edge prism onto blurred glass
                            float r_c = image_tex.SampleLevel(linear_sampler, sample_uv + chrom_uv, 0).r;
                            float b_c = image_tex.SampleLevel(linear_sampler, sample_uv - chrom_uv, 0).b;
                            bg_rgb.r  = lerp(bg_rgb.r, r_c, saturate(edge_t * 0.55));
                            bg_rgb.b  = lerp(bg_rgb.b, b_c, saturate(edge_t * 0.55));
                        }
                    } else {
                        // Crystal-clear Liquid Glass lens: sharp refractive RGB prism sampling
                        bg_rgb.r = image_tex.SampleLevel(linear_sampler, sample_uv + chrom_uv, 0).r;
                        bg_rgb.g = image_tex.SampleLevel(linear_sampler, sample_uv, 0).g;
                        bg_rgb.b = image_tex.SampleLevel(linear_sampler, sample_uv - chrom_uv, 0).b;
                    }

                    // Translucent tint wash + top-down subtle liquid sheen + curved Fresnel specular rim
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

                out_color = surf_pm;
                break;
            }

            float4 tex_col;
            [branch] if (tex_slot == 0u) {
                // Nil / destroyed texture sentinel -> diagnostic magenta checkerboard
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

            // Fast path when sharp & unbordered -> zero SDF math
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

        default: {
            uint2  cell = uint2(floor(input.px_pos / 8.0));
            bool   odd  = ((cell.x ^ cell.y) & 1u) != 0u;
            float3 rgb  = odd ? float3(1.0, 0.0, 1.0) : float3(0.08, 0.0, 0.08);

            out_color = float4(rgb, 1.0);
        } break;
    }

    return out_color;
}
