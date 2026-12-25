// WebGL 2.0 (GLSL ES 3.00) shaders for framework/gfx (1:1 parity with prim.hlsl & prim_gl45.glsl).
// Primitives live in an RGBA32F data texture (8 texels per 128-byte Primitive_Instance, 512 instances/row = 4096 texels wide).

precision highp float;
precision highp int;
precision highp sampler2D;

#define PRIM_KIND_MASK       0xFFu
#define PRIM_KIND_RECT       0u
#define PRIM_KIND_CAPSULE    1u
#define PRIM_KIND_GLYPH      2u
#define PRIM_KIND_IMAGE      3u
#define PRIM_KIND_QUAD       4u
#define QUAD_CORNER_REACH_PX 8.0
#define PRIM_FLAG_HATCH      (1u << 8)
#define PRIM_FLAG_NEAREST    (1u << 9)
#define PRIM_FLAG_GLASS      (1u << 10)
#define PRIM_FLAG_PREMUL     (1u << 11)

#define PRIM_FEATURE_GRAD    (1u << 13)
#define PRIM_FEATURE_INSET   (1u << 14)
#define PRIM_FEATURE_SHADOW  (1u << 15)
#define PRIM_FEATURE_MASK    (PRIM_FEATURE_GRAD | PRIM_FEATURE_INSET | PRIM_FEATURE_SHADOW)

#define TEX_SLOT_SCENE       0xFFFFu

uniform vec2  u_viewport_size_px;
uniform float u_text_gamma;
uniform uint  u_instance_offset;
uniform vec2  u_scene_size_px;
uniform vec2  u_viewport_origin_px;
uniform float u_y_flip;

uniform sampler2D u_prim_tex;

struct Primitive_Instance {
    vec2  pos_px;
    vec2  size_px;
    vec4  radii_px;
    vec4  borders_px;
    vec4  clip_px;
    vec4  uv_rect;
    vec2  shadow_offset_px;
    float shadow_blur_px;
    float grad_stop;
    uint  fill_color;
    uint  fill_color_mid;
    uint  fill_color_end;
    uint  border_color;
    uint  shadow_color;
    uint  inset_color;
    float inset_px;
    uint  kind_flags;
};

Primitive_Instance load_prim(uint idx) {
    int col = int(idx & 511u) * 8;
    int row = int(idx >> 9u);
    vec4 t0 = texelFetch(u_prim_tex, ivec2(col + 0, row), 0);
    vec4 t1 = texelFetch(u_prim_tex, ivec2(col + 1, row), 0);
    vec4 t2 = texelFetch(u_prim_tex, ivec2(col + 2, row), 0);
    vec4 t3 = texelFetch(u_prim_tex, ivec2(col + 3, row), 0);
    vec4 t4 = texelFetch(u_prim_tex, ivec2(col + 4, row), 0);
    vec4 t5 = texelFetch(u_prim_tex, ivec2(col + 5, row), 0);
    vec4 t6 = texelFetch(u_prim_tex, ivec2(col + 6, row), 0);
    vec4 t7 = texelFetch(u_prim_tex, ivec2(col + 7, row), 0);

    Primitive_Instance p;
    p.pos_px           = t0.xy;
    p.size_px          = t0.zw;
    p.radii_px         = t1;
    p.borders_px       = t2;
    p.clip_px          = t3;
    p.uv_rect          = t4;
    p.shadow_offset_px = t5.xy;
    p.shadow_blur_px   = t5.z;
    p.grad_stop        = t5.w;
    p.fill_color       = floatBitsToUint(t6.x);
    p.fill_color_mid   = floatBitsToUint(t6.y);
    p.fill_color_end   = floatBitsToUint(t6.z);
    p.border_color     = floatBitsToUint(t6.w);
    p.shadow_color     = floatBitsToUint(t7.x);
    p.inset_color      = floatBitsToUint(t7.y);
    p.inset_px         = t7.z;
    p.kind_flags       = floatBitsToUint(t7.w);
    return p;
}

#if defined(PASS_VS)

out vec2       v_px_pos;
out vec2       v_uv;
flat out vec4  v_box;
flat out vec4  v_radii;
flat out vec4  v_borders;
flat out uvec4 v_packed;

void main() {
    uint vertex_id  = uint(gl_VertexID);
    uint prim_index = uint(gl_InstanceID) + u_instance_offset;
    Primitive_Instance primitive = load_prim(prim_index);

    vec2 corner  = vec2(float(vertex_id & 1u), float((vertex_id >> 1u) & 1u));
    vec2 px      = vec2(0.0);
    vec2 uv      = vec2(0.0);
    vec4 edge_px = vec4(0.0);

    uint kind = primitive.kind_flags & PRIM_KIND_MASK;
    switch (kind) {
        case PRIM_KIND_CAPSULE: {
            vec2  a   = primitive.pos_px;
            vec2  b   = primitive.size_px;
            float r   = primitive.radii_px.x;
            float pad = r + 1.5;

            if (primitive.clip_px.z > primitive.clip_px.x && primitive.clip_px.w > primitive.clip_px.y) {
                vec2 bb_min = min(a, b) - pad;
                vec2 bb_max = max(a, b) + pad;
                if (bb_max.x <= primitive.clip_px.x || bb_min.x >= primitive.clip_px.z ||
                    bb_max.y <= primitive.clip_px.y || bb_min.y >= primitive.clip_px.w) {
                    px = vec2(0.0);
                    break;
                }
            }

            vec2  ab  = b - a;
            float len = length(ab);
            vec2  dir = (len > 1e-4) ? (ab / len) : vec2(1.0, 0.0);
            vec2  nrm = vec2(-dir.y, dir.x);

            float along  = (corner.x == 0.0) ? -pad : (len + pad);
            float across = (corner.y == 0.0) ? -pad : pad;
            px = a + dir * along + nrm * across;
        } break;

        case PRIM_KIND_RECT: {
            vec2  box_min  = primitive.pos_px;
            vec2  box_max  = primitive.pos_px + primitive.size_px;
            float aa_pad   = (any(greaterThan(primitive.radii_px, vec4(0.0))) || primitive.shadow_blur_px > 0.0) ? 1.0 : 0.0;
            vec2  quad_min = box_min - aa_pad;
            vec2  quad_max = box_max + aa_pad;

            if (primitive.shadow_blur_px > 0.0) {
                float pad = primitive.shadow_blur_px + 1.0;
                quad_min = min(quad_min, box_min + primitive.shadow_offset_px - pad);
                quad_max = max(quad_max, box_max + primitive.shadow_offset_px + pad);
            }

            if (primitive.clip_px.z > primitive.clip_px.x && primitive.clip_px.w > primitive.clip_px.y) {
                quad_min = max(quad_min, primitive.clip_px.xy);
                quad_max = min(quad_max, primitive.clip_px.zw);
                if (quad_min.x >= quad_max.x || quad_min.y >= quad_max.y) {
                    quad_max = quad_min;
                }
            }

            px = mix(quad_min, quad_max, corner);
        } break;

        case PRIM_KIND_GLYPH: {
            vec2 quad_min = primitive.pos_px;
            vec2 quad_max = primitive.pos_px + primitive.size_px;

            if (primitive.clip_px.z > primitive.clip_px.x && primitive.clip_px.w > primitive.clip_px.y) {
                quad_min = max(quad_min, primitive.clip_px.xy);
                quad_max = min(quad_max, primitive.clip_px.zw);
                if (quad_min.x >= quad_max.x || quad_min.y >= quad_max.y) {
                    quad_max = quad_min;
                }
            }

            px = mix(quad_min, quad_max, corner);
            vec2 local_t = (px - primitive.pos_px) / max(primitive.size_px, vec2(1e-4));
            uv = mix(primitive.uv_rect.xy, primitive.uv_rect.zw, local_t);
        } break;

        case PRIM_KIND_IMAGE: {
            vec2  box_min  = primitive.pos_px;
            vec2  box_max  = primitive.pos_px + primitive.size_px;
            float aa_pad   = (any(greaterThan(primitive.radii_px, vec4(0.0))) || primitive.shadow_blur_px > 0.0) ? 1.0 : 0.0;
            vec2  quad_min = box_min - aa_pad;
            vec2  quad_max = box_max + aa_pad;

            if (primitive.shadow_blur_px > 0.0) {
                float pad = primitive.shadow_blur_px + 1.0;
                quad_min = min(quad_min, box_min + primitive.shadow_offset_px - pad);
                quad_max = max(quad_max, box_max + primitive.shadow_offset_px + pad);
            }

            if (primitive.clip_px.z > primitive.clip_px.x && primitive.clip_px.w > primitive.clip_px.y) {
                quad_min = max(quad_min, primitive.clip_px.xy);
                quad_max = min(quad_max, primitive.clip_px.zw);
                if (quad_min.x >= quad_max.x || quad_min.y >= quad_max.y) {
                    quad_max = quad_min;
                }
            }

            px = mix(quad_min, quad_max, corner);
            vec2 local_t = (px - box_min) / max(primitive.size_px, vec2(1e-4));
            uv = mix(primitive.uv_rect.xy, primitive.uv_rect.zw, local_t);
            if ((primitive.kind_flags >> 16u) == TEX_SLOT_SCENE) {
                uv = px / u_scene_size_px;
            }
        } break;

        case PRIM_KIND_QUAD: {
            vec2 c[4];
            c[0] = primitive.pos_px;
            c[1] = primitive.size_px;
            c[2] = primitive.radii_px.xy;
            c[3] = primitive.radii_px.zw;

            if (primitive.clip_px.z > primitive.clip_px.x && primitive.clip_px.w > primitive.clip_px.y) {
                vec2 bb_min = min(min(c[0], c[1]), min(c[2], c[3])) - QUAD_CORNER_REACH_PX;
                vec2 bb_max = max(max(c[0], c[1]), max(c[2], c[3])) + QUAD_CORNER_REACH_PX;
                if (bb_max.x <= primitive.clip_px.x || bb_min.x >= primitive.clip_px.z ||
                    bb_max.y <= primitive.clip_px.y || bb_min.y >= primitive.clip_px.w) {
                    px = vec2(0.0);
                    break;
                }
            }
            uint joined = primitive.kind_flags >> 16u;

            float area = 0.0;
            for (uint k = 0u; k < 4u; k++) {
                area += c[k].x * c[(k + 1u) & 3u].y - c[(k + 1u) & 3u].x * c[k].y;
            }
            float turn = (area >= 0.0) ? 1.0 : -1.0;

            vec3 edge[4];
            bool real[4];
            for (uint e = 0u; e < 4u; e++) {
                vec2  along  = c[(e + 1u) & 3u] - c[e];
                float len    = length(along);
                real[e]      = len > 1e-3;
                vec2  normal = real[e] ? turn * vec2(along.y, -along.x) / len : vec2(0.0);
                edge[e]      = vec3(normal, dot(normal, c[e]));
            }
            for (uint f = 0u; f < 4u; f++) {
                if (real[f]) continue;
                vec2 normal = -edge[(f + 2u) & 3u].xy;
                edge[f] = vec3(normal, dot(normal, c[f]));
            }

            uint i      = (vertex_id == 2u) ? 3u : (vertex_id == 3u) ? 2u : vertex_id;
            uint before = (i + 3u) & 3u;
            uint after  = i;
            if (!real[before]) before = (before + 3u) & 3u;
            if (!real[after])  after  = (after + 1u) & 3u;
            vec3  e1  = edge[before];
            vec3  e2  = edge[after];
            bool  j1  = ((joined >> before) & 1u) != 0u;
            bool  j2  = ((joined >> after)  & 1u) != 0u;
            float w1  = e1.z + (j1 ? 0.0 : 1.0);
            float w2  = e2.z + (j2 ? 0.0 : 1.0);
            float det = e1.x * e2.y - e1.y * e2.x;
            px = c[i];
            if (!(j1 && j2) && abs(det) > 1e-3) {
                vec2 move = vec2(w1 * e2.y - w2 * e1.y, w2 * e1.x - w1 * e2.x) / det - c[i];
                px += move * min(1.0, QUAD_CORNER_REACH_PX / max(length(move), 1e-4));
            }

            edge_px.x = dot(edge[0].xy, px) - edge[0].z;
            edge_px.y = dot(edge[1].xy, px) - edge[1].z;
            edge_px.z = dot(edge[2].xy, px) - edge[2].z;
            edge_px.w = dot(edge[3].xy, px) - edge[3].z;
        } break;

        default: {
            vec2 err_size = max(primitive.size_px, vec2(16.0));
            px = mix(primitive.pos_px, primitive.pos_px + err_size, corner);
        } break;
    }

    vec2 local_px = px - u_viewport_origin_px;
    vec2 ndc;
    ndc.x = (local_px.x / u_viewport_size_px.x) * 2.0 - 1.0;
    ndc.y = (1.0 - (local_px.y / u_viewport_size_px.y) * 2.0) * u_y_flip;

    gl_Position = vec4(ndc, 0.0, 1.0);
    v_px_pos    = (kind == PRIM_KIND_QUAD) ? edge_px.xy : px;
    v_uv        = (kind == PRIM_KIND_QUAD) ? edge_px.zw : uv;
    v_box       = vec4(primitive.pos_px, primitive.size_px);
    v_radii     = primitive.radii_px;
    v_borders   = (kind == PRIM_KIND_CAPSULE || kind == PRIM_KIND_QUAD) ? primitive.clip_px : primitive.borders_px;

    uint features = 0u;
    if (primitive.grad_stop      > 0.0) features |= PRIM_FEATURE_GRAD;
    if (primitive.inset_px       > 0.0) features |= PRIM_FEATURE_INSET;
    if (primitive.shadow_blur_px > 0.0) features |= PRIM_FEATURE_SHADOW;
    v_packed = uvec4(primitive.fill_color, primitive.border_color, primitive.kind_flags | features, prim_index);
}

#endif // PASS_VS

#if defined(PASS_FS_MAIN) || defined(PASS_FS_GLASS)

uniform sampler2D u_glyph_atlas;
uniform sampler2D u_image_tex;
uniform sampler2D u_blur_tex;
uniform sampler2D u_image_tex_nearest;

in vec2       v_px_pos;
in vec2       v_uv;
flat in vec4  v_box;
flat in vec4  v_radii;
flat in vec4  v_borders;
flat in uvec4 v_packed;

out vec4 frag_color;

vec4 unpack_rgba8(uint c) {
    float r = float((c >> 0u)  & 0xFFu);
    float g = float((c >> 8u)  & 0xFFu);
    float b = float((c >> 16u) & 0xFFu);
    float a = float((c >> 24u) & 0xFFu);
    return vec4(r, g, b, a) / 255.0;
}

float sd_rounded_box_4(vec2 p, vec2 half_size, vec4 radii) {
    vec2  side = (p.x > 0.0) ? radii.yz : radii.xw;
    float r    = (p.y > 0.0) ? side.y   : side.x;
    r = min(r, min(half_size.x, half_size.y));
    vec2 q = abs(p) - half_size + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

vec3 sd_rounded_box_4_grad(vec2 p, vec2 half_size, vec4 radii) {
    vec2  side = (p.x > 0.0) ? radii.yz : radii.xw;
    float r    = (p.y > 0.0) ? side.y   : side.x;
    r = min(r, min(half_size.x, half_size.y));

    vec2  s = vec2(p.x >= 0.0 ? 1.0 : -1.0, p.y >= 0.0 ? 1.0 : -1.0);
    vec2  q = abs(p) - half_size + r;
    float d = min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;

    vec2 g;
    if (q.x > 0.0 && q.y > 0.0) {
        g = normalize(q);
    } else if (q.x > q.y) {
        g = vec2(1.0, 0.0);
    } else {
        g = vec2(0.0, 1.0);
    }
    return vec3(d, g * s);
}

float sd_capsule(vec2 p, vec2 a, vec2 b, float r) {
    vec2  pa = p - a;
    vec2  ba = b - a;
    float h  = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    return length(pa - ba * h) - r;
}

#endif // PASS_FS_MAIN || PASS_FS_GLASS

#if defined(PASS_FS_MAIN)

void main() {
    vec4 out_color  = vec4(0.0);
    uint kind_flags = v_packed.z;
    uint kind       = kind_flags & PRIM_KIND_MASK;

    switch (kind) {
        case PRIM_KIND_RECT: {
            vec2 size_px = v_box.zw;
            vec2 box_min = v_box.xy;
            vec2 box_max = box_min + size_px;
            vec4 borders = v_borders;

            if (all(equal(v_radii, vec4(0.0))) && (kind_flags & (PRIM_FEATURE_MASK | PRIM_FLAG_HATCH)) == 0u) {
                vec4 col = unpack_rgba8(v_packed.x);
                if (any(greaterThan(borders, vec4(0.0)))) {
                    bool in_border = (borders.x > 0.0 && v_px_pos.y <  box_min.y + borders.x) ||
                                     (borders.y > 0.0 && v_px_pos.x >= box_max.x - borders.y) ||
                                     (borders.z > 0.0 && v_px_pos.y >= box_max.y - borders.z) ||
                                     (borders.w > 0.0 && v_px_pos.x <  box_min.x + borders.w);
                    if (in_border) col = unpack_rgba8(v_packed.y);
                }
                out_color = vec4(col.rgb * col.a, col.a);
                break;
            }

            bool no_surface_fx = (kind_flags & (PRIM_FEATURE_GRAD | PRIM_FEATURE_INSET | PRIM_FLAG_HATCH)) == 0u;
            bool skip_shadow   = (kind_flags & PRIM_FEATURE_SHADOW) == 0u || (v_packed.x >> 24u) == 255u;
            if (no_surface_fx && skip_shadow) {
                float max_r     = max(max(v_radii.x, v_radii.y), max(v_radii.z, v_radii.w)) + 1.0;
                vec2  from_min  = v_px_pos - box_min;
                vec2  from_max  = box_max - v_px_pos;
                bool  in_border = (from_min.y > borders.x + 1.0) && (from_max.x > borders.y + 1.0) &&
                                  (from_max.y > borders.z + 1.0) && (from_min.x > borders.w + 1.0);
                vec2  inside    = min(from_min, from_max);
                if (in_border && (inside.x > max_r || inside.y > max_r)) {
                    vec4 col = unpack_rgba8(v_packed.x);
                    out_color = vec4(col.rgb * col.a, col.a);
                    break;
                }
            }

            vec2  half_size = size_px * 0.5;
            vec2  center    = box_min + half_size;
            float d_outer   = sd_rounded_box_4(v_px_pos - center, half_size, v_radii);
            float outer_cov = smoothstep(0.5, -0.5, d_outer);

            vec4 surf_pm = vec4(0.0);
            if (outer_cov > 0.0) {
                vec4 fill_col = unpack_rgba8(v_packed.x);
                if ((kind_flags & PRIM_FEATURE_GRAD) != 0u) {
                    Primitive_Instance p = load_prim(v_packed.w);
                    float t       = clamp((v_px_pos.y - box_min.y) / max(size_px.y, 1.0), 0.0, 1.0);
                    vec4  end_col = unpack_rgba8(p.fill_color_end);
                    if (p.grad_stop >= 1.0) {
                        fill_col = mix(fill_col, end_col, t);
                    } else {
                        vec4 mid_col = unpack_rgba8(p.fill_color_mid);
                        if (t < p.grad_stop) {
                            fill_col = mix(fill_col, mid_col, t / p.grad_stop);
                        } else {
                            fill_col = mix(mid_col, end_col, (t - p.grad_stop) / (1.0 - p.grad_stop));
                        }
                    }
                }

                vec4 fill_pm = vec4(fill_col.rgb * fill_col.a, fill_col.a);

                if ((kind_flags & PRIM_FLAG_HATCH) != 0u) {
                    float diag      = v_px_pos.x + v_px_pos.y;
                    float cell      = fract(diag / 8.0) * 8.0;
                    float stripe    = smoothstep(2.5, 3.5, cell) * (1.0 - smoothstep(5.5, 6.5, cell));
                    vec4  hatch_pm  = vec4(0.0, 0.0, 0.0, 0.28 * stripe);
                    fill_pm = hatch_pm + fill_pm * (1.0 - hatch_pm.a);
                }

                if ((kind_flags & PRIM_FEATURE_INSET) != 0u) {
                    Primitive_Instance p = load_prim(v_packed.w);
                    float top_y   = box_min.y + borders.x;
                    float inset_t = (v_px_pos.y >= top_y) ? clamp(1.0 - (v_px_pos.y - top_y) / p.inset_px, 0.0, 1.0) : 0.0;
                    vec4  in_col  = unpack_rgba8(p.inset_color);
                    float in_a    = in_col.a * inset_t;
                    vec4  in_pm   = vec4(in_col.rgb * in_a, in_a);
                    fill_pm = in_pm + fill_pm * (1.0 - in_pm.a);
                }

                surf_pm = fill_pm;
                if (any(greaterThan(borders, vec4(0.0)))) {
                    float d_inner;
                    if (borders.x == borders.y && borders.x == borders.z && borders.x == borders.w) {
                        d_inner = d_outer + borders.x;
                    } else {
                        vec4 inset = vec4(
                            borders.x > 0.0 ? borders.x : -2.0,
                            borders.y > 0.0 ? borders.y : -2.0,
                            borders.z > 0.0 ? borders.z : -2.0,
                            borders.w > 0.0 ? borders.w : -2.0
                        );
                        vec2 inner_min   = box_min + vec2(inset.w, inset.x);
                        vec2 inner_max   = box_max - vec2(inset.y, inset.z);
                        vec2 inner_half  = max((inner_max - inner_min) * 0.5, vec2(0.0));
                        vec2 inner_ctr   = (inner_min + inner_max) * 0.5;
                        vec4 inner_radii = max(v_radii - vec4(
                            max(borders.w, borders.x),
                            max(borders.y, borders.x),
                            max(borders.y, borders.z),
                            max(borders.w, borders.z)
                        ), vec4(0.0));
                        d_inner = sd_rounded_box_4(v_px_pos - inner_ctr, inner_half, inner_radii);
                    }

                    float inner_cov  = smoothstep(0.5, -0.5, d_inner);
                    vec4  border_col = unpack_rgba8(v_packed.y);
                    vec4  border_pm  = vec4(border_col.rgb * border_col.a, border_col.a);
                    surf_pm = mix(border_pm, fill_pm, inner_cov);
                }

                surf_pm *= outer_cov;
            }

            if ((kind_flags & PRIM_FEATURE_SHADOW) != 0u && surf_pm.a < 0.999) {
                Primitive_Instance p = load_prim(v_packed.w);
                float d_sh       = sd_rounded_box_4(v_px_pos - (center + p.shadow_offset_px), half_size, v_radii);
                float shadow_cov = smoothstep(p.shadow_blur_px, -p.shadow_blur_px, d_sh);
                vec4  sh_col     = unpack_rgba8(p.shadow_color);
                float sh_a       = sh_col.a * shadow_cov;
                vec4  shadow_pm  = vec4(sh_col.rgb * sh_a, sh_a);
                surf_pm = surf_pm + shadow_pm * (1.0 - surf_pm.a);
            }

            out_color = surf_pm;
        } break;

        case PRIM_KIND_CAPSULE: {
            vec4 clip_px = v_borders;
            if (clip_px.z > clip_px.x && clip_px.w > clip_px.y) {
                if (v_px_pos.x < clip_px.x || v_px_pos.y < clip_px.y ||
                    v_px_pos.x > clip_px.z || v_px_pos.y > clip_px.w) {
                    discard;
                }
            }
            float d   = sd_capsule(v_px_pos, v_box.xy, v_box.zw, v_radii.x);
            float cov = smoothstep(0.5, -0.5, d);
            vec4  col = unpack_rgba8(v_packed.x);
            float a   = col.a * cov;
            out_color = vec4(col.rgb * a, a);
        } break;

        case PRIM_KIND_GLYPH: {
            float cov = textureLod(u_glyph_atlas, v_uv, 0.0).r;
            if (cov <= 0.0) discard;
            if (u_text_gamma != 1.0) cov = pow(abs(cov), u_text_gamma);
            vec4  col = unpack_rgba8(v_packed.x);
            float a   = col.a * cov;
            out_color = vec4(col.rgb * a, a);
        } break;

        case PRIM_KIND_IMAGE: {
            uint tex_slot = kind_flags >> 16u;
            vec4 tex_col;
            if (tex_slot == 0u) {
                uvec2 cell = uvec2(floor(v_px_pos / 8.0));
                bool  odd  = ((cell.x ^ cell.y) & 1u) != 0u;
                tex_col = vec4(odd ? vec3(1.0, 0.0, 1.0) : vec3(0.08, 0.0, 0.08), 1.0);
            } else if ((kind_flags & PRIM_FLAG_NEAREST) != 0u) {
                tex_col = textureLod(u_image_tex_nearest, v_uv, 0.0);
            } else {
                tex_col = textureLod(u_image_tex, v_uv, 0.0);
            }

            vec4  tint    = unpack_rgba8(v_packed.x);
            vec4  tinted  = tex_col * tint;
            float rgb_a   = ((kind_flags & PRIM_FLAG_PREMUL) != 0u) ? tint.a : tinted.a;
            vec4  surf_pm = vec4(tinted.rgb * rgb_a, tinted.a);

            if (any(greaterThan(v_radii, vec4(0.0))) || any(greaterThan(v_borders, vec4(0.0))) || (kind_flags & PRIM_FEATURE_SHADOW) != 0u) {
                vec2  box_min   = v_box.xy;
                vec2  half_size = v_box.zw * 0.5;
                vec2  center    = box_min + half_size;
                float d_outer   = sd_rounded_box_4(v_px_pos - center, half_size, v_radii);
                float outer_cov = smoothstep(0.5, -0.5, d_outer);

                if (any(greaterThan(v_borders, vec4(0.0))) && outer_cov > 0.0) {
                    float d_inner    = d_outer + v_borders.x;
                    float inner_cov  = smoothstep(0.5, -0.5, d_inner);
                    vec4  border_col = unpack_rgba8(v_packed.y);
                    vec4  border_pm  = vec4(border_col.rgb * border_col.a, border_col.a);
                    surf_pm = mix(border_pm, surf_pm, inner_cov);
                }
                surf_pm *= outer_cov;

                if ((kind_flags & PRIM_FEATURE_SHADOW) != 0u && surf_pm.a < 0.999) {
                    Primitive_Instance p = load_prim(v_packed.w);
                    float d_sh       = sd_rounded_box_4(v_px_pos - (center + p.shadow_offset_px), half_size, v_radii);
                    float shadow_cov = smoothstep(p.shadow_blur_px, -p.shadow_blur_px, d_sh);
                    vec4  sh_col     = unpack_rgba8(p.shadow_color);
                    float sh_a       = sh_col.a * shadow_cov;
                    vec4  shadow_pm  = vec4(sh_col.rgb * sh_a, sh_a);
                    surf_pm = surf_pm + shadow_pm * (1.0 - surf_pm.a);
                }
            }

            out_color = surf_pm;
        } break;

        case PRIM_KIND_QUAD: {
            vec4 clip_px  = v_borders;
            vec2 local_xy = vec2(gl_FragCoord.x, (u_y_flip > 0.0) ? (u_viewport_size_px.y - gl_FragCoord.y) : gl_FragCoord.y);
            vec2 at       = local_xy + u_viewport_origin_px;
            if (clip_px.z > clip_px.x && (any(lessThan(at, clip_px.xy)) || any(greaterThan(at, clip_px.zw)))) discard;

            uvec4 joined_bits = uvec4(1u, 2u, 4u, 8u) & uvec4(kind_flags >> 16u);
            vec4  joined      = vec4(notEqual(joined_bits, uvec4(0u)));
            vec4  cover       = max(clamp(0.5 - vec4(v_px_pos, v_uv), 0.0, 1.0), joined);
            float cov         = clamp(cover.x + cover.z - 1.0, 0.0, 1.0) * clamp(cover.y + cover.w - 1.0, 0.0, 1.0);
            vec4  col         = unpack_rgba8(v_packed.x);
            float a           = col.a * cov;
            out_color         = vec4(col.rgb * a, a);
        } break;

        default: {
            uvec2 cell = uvec2(floor(v_px_pos / 8.0));
            bool  odd  = ((cell.x ^ cell.y) & 1u) != 0u;
            vec3  rgb  = odd ? vec3(1.0, 0.0, 1.0) : vec3(0.08, 0.0, 0.08);
            out_color  = vec4(rgb, 1.0);
        } break;
    }

    frag_color = out_color;
}

#endif // PASS_FS_MAIN

#if defined(PASS_FS_GLASS)

void main() {
    uint               kind_flags = v_packed.z;
    uint               tex_slot   = kind_flags >> 16u;
    Primitive_Instance p          = load_prim(v_packed.w);
    vec2               box_min    = p.pos_px;
    vec2               half_size  = p.size_px * 0.5;
    vec2               center     = box_min + half_size;
    vec2               rel        = v_px_pos - center;
    vec3               dg         = sd_rounded_box_4_grad(rel, half_size, p.radii_px);
    float              d_outer    = dg.x;
    float              outer_cov  = smoothstep(0.5, -0.5, d_outer);

    vec4 surf_pm = vec4(0.0);
    if (outer_cov > 0.0) {
        vec2 normal_2d = dg.yz;
        vec2 uv_per_px = (p.uv_rect.zw - p.uv_rect.xy) / max(p.size_px, vec2(1e-4));
        vec2 uv_min    = min(p.uv_rect.xy, p.uv_rect.zw);
        vec2 uv_max    = max(p.uv_rect.xy, p.uv_rect.zw);
        if (tex_slot == TEX_SLOT_SCENE) {
            uv_per_px = 1.0 / u_scene_size_px;
            uv_min    = 0.5 * uv_per_px;
            uv_max    = (u_viewport_size_px - 0.5) * uv_per_px;
        }
        float rim_px = clamp(min(half_size.x, half_size.y) * 0.45, 8.0, 28.0);
        float edge_t = clamp(1.0 + d_outer / rim_px, 0.0, 1.0);
        float bend   = edge_t * edge_t * edge_t * p.grad_stop;

        vec2 sample_uv = clamp(v_uv - normal_2d * (bend * 18.0) * uv_per_px, uv_min, uv_max);
        vec2 chrom_uv  = -normal_2d * (bend * 3.5) * uv_per_px;

        vec3 bg_rgb;
        if (p.inset_px > 0.25 && tex_slot == TEX_SLOT_SCENE) {
            if (p.grad_stop > 0.01) {
                bg_rgb.r = textureLod(u_blur_tex, clamp(sample_uv + chrom_uv, uv_min, uv_max), 0.0).r;
                bg_rgb.g = textureLod(u_blur_tex, sample_uv, 0.0).g;
                bg_rgb.b = textureLod(u_blur_tex, clamp(sample_uv - chrom_uv, uv_min, uv_max), 0.0).b;
            } else {
                bg_rgb = textureLod(u_blur_tex, sample_uv, 0.0).rgb;
            }
        } else if (p.inset_px > 0.25) {
            vec2 d   = uv_per_px * (p.inset_px * 0.5);
            vec3 acc = textureLod(u_image_tex, clamp(sample_uv + vec2(-d.x, -d.y), uv_min, uv_max), 0.0).rgb;
            acc     += textureLod(u_image_tex, clamp(sample_uv + vec2( d.x, -d.y), uv_min, uv_max), 0.0).rgb;
            acc     += textureLod(u_image_tex, clamp(sample_uv + vec2(-d.x,  d.y), uv_min, uv_max), 0.0).rgb;
            acc     += textureLod(u_image_tex, clamp(sample_uv + vec2( d.x,  d.y), uv_min, uv_max), 0.0).rgb;
            bg_rgb   = acc * 0.25;
        } else {
            bg_rgb.r = textureLod(u_image_tex, clamp(sample_uv + chrom_uv, uv_min, uv_max), 0.0).r;
            bg_rgb.g = textureLod(u_image_tex, sample_uv, 0.0).g;
            bg_rgb.b = textureLod(u_image_tex, clamp(sample_uv - chrom_uv, uv_min, uv_max), 0.0).b;
        }

        vec4 tint      = unpack_rgba8(p.fill_color);
        vec3 glass_rgb = mix(bg_rgb, tint.rgb, tint.a);

        vec4  spec_col  = unpack_rgba8(p.fill_color_mid);
        float rim_mask  = smoothstep(-3.0, -0.35, d_outer);
        float spec_dir  = pow(clamp(dot(normal_2d, normalize(vec2(-0.62, -0.78))), 0.0, 1.0), 2.0);
        float back_dir  = pow(clamp(dot(normal_2d, normalize(vec2( 0.62,  0.78))), 0.0, 1.0), 3.0) * 0.45;
        float sheen_t   = clamp(1.0 - (v_px_pos.y - box_min.y) / max(p.size_px.y * 0.45, 1.0), 0.0, 1.0);
        glass_rgb      += spec_col.rgb * (spec_col.a * rim_mask * (0.25 + 0.75 * (spec_dir + back_dir)));
        glass_rgb      += spec_col.rgb * (spec_col.a * sheen_t * 0.07);

        surf_pm = vec4(clamp(glass_rgb, 0.0, 1.0), 1.0);

        if (any(greaterThan(p.borders_px, vec4(0.0)))) {
            float d_inner    = d_outer + p.borders_px.x;
            float inner_cov  = smoothstep(0.5, -0.5, d_inner);
            vec4  border_col = unpack_rgba8(p.border_color);
            vec4  border_pm  = vec4(border_col.rgb * border_col.a, border_col.a);
            surf_pm = mix(border_pm + surf_pm * (1.0 - border_pm.a), surf_pm, inner_cov);
        }
        surf_pm *= outer_cov;
    }

    if (p.shadow_blur_px > 0.0 && surf_pm.a < 0.999) {
        float d_sh       = sd_rounded_box_4(rel - p.shadow_offset_px, half_size, p.radii_px);
        float shadow_cov = smoothstep(p.shadow_blur_px, -p.shadow_blur_px, d_sh);
        vec4  sh_col     = unpack_rgba8(p.shadow_color);
        float sh_a       = sh_col.a * shadow_cov;
        vec4  shadow_pm  = vec4(sh_col.rgb * sh_a, sh_a);
        surf_pm = surf_pm + shadow_pm * (1.0 - surf_pm.a);
    }

    frag_color = surf_pm;
}

#endif // PASS_FS_GLASS

#if defined(PASS_VS_FULLSCREEN)

out vec2 v_uv;

void main() {
    uint vid = uint(gl_VertexID);
    vec2 pos = vec2((vid == 1u) ? 3.0 : -1.0, (vid == 2u) ? 3.0 : -1.0);
    gl_Position = vec4(pos, 0.0, 1.0);
    v_uv = pos * 0.5 + 0.5;
}

#endif // PASS_VS_FULLSCREEN

#if defined(PASS_FS_KAWASE_DOWN)

uniform sampler2D u_image_tex;
in vec2 v_uv;
out vec4 frag_color;

void main() {
    vec2 uv_min = 0.5 / u_viewport_size_px;
    vec2 uv_max = u_scene_size_px;
    vec2 hp     = (0.5 * u_text_gamma) / u_viewport_size_px;
    vec2 uv     = clamp(v_uv, uv_min, uv_max);
    vec4 sum    = textureLod(u_image_tex, uv, 0.0) * 4.0;
    sum += textureLod(u_image_tex, clamp(uv + vec2(-hp.x, -hp.y), uv_min, uv_max), 0.0);
    sum += textureLod(u_image_tex, clamp(uv + vec2( hp.x, -hp.y), uv_min, uv_max), 0.0);
    sum += textureLod(u_image_tex, clamp(uv + vec2(-hp.x,  hp.y), uv_min, uv_max), 0.0);
    sum += textureLod(u_image_tex, clamp(uv + vec2( hp.x,  hp.y), uv_min, uv_max), 0.0);
    frag_color = sum * (1.0 / 8.0);
}

#endif // PASS_FS_KAWASE_DOWN

#if defined(PASS_FS_KAWASE_UP)

uniform sampler2D u_image_tex;
in vec2 v_uv;
out vec4 frag_color;

void main() {
    vec2 uv_min = 0.5 / u_viewport_size_px;
    vec2 uv_max = u_scene_size_px;
    vec2 hp     = (0.5 * u_text_gamma) / u_viewport_size_px;
    vec2 uv     = clamp(v_uv, uv_min, uv_max);
    vec4 sum    = vec4(0.0);
    sum += textureLod(u_image_tex, clamp(uv + vec2(-hp.x * 2.0,  0.0),        uv_min, uv_max), 0.0);
    sum += textureLod(u_image_tex, clamp(uv + vec2(-hp.x,        hp.y),       uv_min, uv_max), 0.0) * 2.0;
    sum += textureLod(u_image_tex, clamp(uv + vec2( 0.0,         hp.y * 2.0), uv_min, uv_max), 0.0);
    sum += textureLod(u_image_tex, clamp(uv + vec2( hp.x,        hp.y),       uv_min, uv_max), 0.0) * 2.0;
    sum += textureLod(u_image_tex, clamp(uv + vec2( hp.x * 2.0,  0.0),        uv_min, uv_max), 0.0);
    sum += textureLod(u_image_tex, clamp(uv + vec2( hp.x,       -hp.y),       uv_min, uv_max), 0.0) * 2.0;
    sum += textureLod(u_image_tex, clamp(uv + vec2( 0.0,        -hp.y * 2.0), uv_min, uv_max), 0.0);
    sum += textureLod(u_image_tex, clamp(uv + vec2(-hp.x,       -hp.y),       uv_min, uv_max), 0.0) * 2.0;
    frag_color = sum * (1.0 / 12.0);
}

#endif // PASS_FS_KAWASE_UP
