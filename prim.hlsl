cbuffer FrameConstants : register(b0) {
    float2 viewport_size_px;
    float2 _pad;
};

struct Prim_Instance {
    float2 pos_px;
    float2 size_px;
    float4 radii_px;         // TL, TR, BR, BL
    float4 borders_px;       // Top, Right, Bottom, Left
    float2 shadow_offset_px;
    float  shadow_blur_px;
    uint   fill_color;
    uint   border_color;
    uint   shadow_color;
    uint2  _pad;
};

StructuredBuffer<Prim_Instance> prims : register(t0);

struct PS_Input {
    float4               sv_pos  : SV_Position;
    float2               px_pos  : TEXCOORD0;
    nointerpolation uint prim_id : TEXCOORD1;
};

float4 unpack_rgba8(uint c) {
    return float4(c & 0xFF, (c >> 8) & 0xFF, (c >> 16) & 0xFF, (c >> 24) & 0xFF) / 255.0;
}

// Signed distance to a rounded box centered at 0, with per-corner radii (TL, TR, BR, BL).
float sd_rounded_box_4(float2 p, float2 half_size, float4 radii) {
    float2 side = (p.x > 0.0) ? radii.yz : radii.xw;
    float  r    = (p.y > 0.0) ? side.y   : side.x;
    r = min(r, min(half_size.x, half_size.y));

    float2 q = abs(p) - half_size + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

PS_Input vs_main(uint vid : SV_VertexID, uint iid : SV_InstanceID) {
    Prim_Instance p = prims[iid];

    float2 box_min = p.pos_px;
    float2 box_max = p.pos_px + p.size_px;

    // 1 px AA margin so rounded edges never clip against the quad boundary.
    float2 quad_min = box_min - 1.0;
    float2 quad_max = box_max + 1.0;

    // Expand quad only when this primitive casts a drop shadow.
    if (p.shadow_blur_px > 0.0) {
        float pad = p.shadow_blur_px + 1.0;
        quad_min = min(quad_min, box_min + p.shadow_offset_px - pad);
        quad_max = max(quad_max, box_max + p.shadow_offset_px + pad);
    }

    // TRIANGLESTRIP corners: 0=(0,0), 1=(1,0), 2=(0,1), 3=(1,1)
    float2 corner = float2(vid & 1, (vid >> 1) & 1);
    float2 px = lerp(quad_min, quad_max, corner);

    float2 ndc;
    ndc.x = (px.x / viewport_size_px.x) * 2.0 - 1.0;
    ndc.y = 1.0 - (px.y / viewport_size_px.y) * 2.0;

    PS_Input o;
    o.sv_pos  = float4(ndc, 0.0, 1.0);
    o.px_pos  = px;
    o.prim_id = iid;
    return o;
}

float4 ps_main(PS_Input input) : SV_Target {
    Prim_Instance p = prims[input.prim_id];

    float2 box_min   = p.pos_px;
    float2 box_max   = p.pos_px + p.size_px;
    float2 half_size = p.size_px * 0.5;
    float2 center    = box_min + half_size;

    float d_outer   = sd_rounded_box_4(input.px_pos - center, half_size, p.radii_px);
    float outer_cov = smoothstep(0.5, -0.5, d_outer);

    float4 fill_col = unpack_rgba8(p.fill_color);
    float4 fill_pm  = float4(fill_col.rgb * fill_col.a, fill_col.a);
    float4 surf_pm  = fill_pm;

    if (any(p.borders_px > 0.0)) {
        // Push zero-width sides outward by 2 px so border color never bleeds into borderless AA edges.
        float4 inset = float4(
            p.borders_px.x > 0.0 ? p.borders_px.x : -2.0, // top
            p.borders_px.y > 0.0 ? p.borders_px.y : -2.0, // right
            p.borders_px.z > 0.0 ? p.borders_px.z : -2.0, // bottom
            p.borders_px.w > 0.0 ? p.borders_px.w : -2.0  // left
        );

        float2 inner_min  = box_min + float2(inset.w, inset.x);
        float2 inner_max  = box_max - float2(inset.y, inset.z);
        float2 inner_half = max((inner_max - inner_min) * 0.5, 0.0);
        float2 inner_ctr  = (inner_min + inner_max) * 0.5;

        float4 inner_radii = max(p.radii_px - float4(
            max(p.borders_px.w, p.borders_px.x), // TL: left, top
            max(p.borders_px.y, p.borders_px.x), // TR: right, top
            max(p.borders_px.y, p.borders_px.z), // BR: right, bottom
            max(p.borders_px.w, p.borders_px.z)  // BL: left, bottom
        ), 0.0);

        float d_inner   = sd_rounded_box_4(input.px_pos - inner_ctr, inner_half, inner_radii);
        float inner_cov = smoothstep(0.5, -0.5, d_inner);

        float4 border_col = unpack_rgba8(p.border_color);
        float4 border_pm  = float4(border_col.rgb * border_col.a, border_col.a);
        surf_pm = lerp(border_pm, fill_pm, inner_cov);
    }
    surf_pm *= outer_cov;

    if (p.shadow_blur_px > 0.0) {
        float  d_sh       = sd_rounded_box_4(input.px_pos - (center + p.shadow_offset_px), half_size, p.radii_px);
        float  shadow_cov = smoothstep(p.shadow_blur_px, -p.shadow_blur_px, d_sh);
        float4 sh_col     = unpack_rgba8(p.shadow_color);
        float  sh_a       = sh_col.a * shadow_cov;
        float4 shadow_pm  = float4(sh_col.rgb * sh_a, sh_a);
        return surf_pm + shadow_pm * (1.0 - surf_pm.a);
    }

    return surf_pm;
}
