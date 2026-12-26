// Solids, their edges and a ground grid. "rel" = metres from the eye: small numbers, so f32 is enough anywhere.

cbuffer View : register(b0) {
    float4x4 clip_from_rel;
    float4   edge_color;
    float4   accent_color;
    float4   cap_color;
    float4   grid_color;
    float2   eye_in_cell_m; // Eye modulo one major grid cell
    float    ground_rel_m;
    float    cut_rel_m;     // Nothing above this height
    float2   edge_bias;     // Pulls edges in front of their own faces: z * x + y
    float    grid_reach_m;
    float    _pad0;
    float3   forward;
    float    is_ortho;
};

static const uint   FLAG_SELECTED = 1u;
static const float3 SUN_DIR       = normalize(float3(0.35, -0.55, 0.85));

struct Vertex_In {
    float3 pos       : ATTR0; // Unit shape, -0.5 to 0.5
    float3 normal    : ATTR1;
    float3 normal_b  : ATTR2;  // Edges only: the face on the other side
    float3 center_m  : ATTR3;   // From here on: per instance
    float  yaw_rad   : ATTR4;
    float3 size_m    : ATTR5;
    float4 color     : ATTR6;
    uint   flags     : ATTR7;
};

struct Pixel_In {
    float4 clip   : SV_Position;
    float3 normal : NORMAL;
    float4 color  : COLOR;
    float  cut    : SV_ClipDistance0;
};

float3 turn(float3 v, float yaw_rad) {
    float s, c;
    sincos(yaw_rad, s, c);
    return float3(c * v.x - s * v.y, s * v.x + c * v.y, v.z);
}

Pixel_In vs_solid(Vertex_In v) {
    float3 rel_m = v.center_m + turn(v.pos * v.size_m, v.yaw_rad);
    Pixel_In o;
    o.clip   = mul(clip_from_rel, float4(rel_m, 1.0));
    o.normal = turn(v.normal / v.size_m, v.yaw_rad); // Divide: a stretched shape bends its normals the other way
    o.color  = (v.flags & FLAG_SELECTED) ? float4(lerp(v.color.rgb, accent_color.rgb, 0.35), 1.0) : v.color;
    o.cut    = cut_rel_m - rel_m.z;
    return o;
}

// Light adds up in linear, the UI blends in gamma: convert in, light, convert back.
float3 lit(float3 n, float3 color) {
    float3 albedo = pow(abs(color), 2.2);
    float  sun    = saturate(dot(n, SUN_DIR));
    float  sky    = 0.5 + 0.5 * n.z;
    float3 light  = albedo * (sun * 0.75 + lerp(0.16, 0.42, sky));
    return pow(saturate(light), 1.0 / 2.2);
}

float4 ps_solid(Pixel_In i, bool is_front : SV_IsFrontFace) : SV_Target {
    if (!is_front) {
        // Solids are closed, so a back face is only seen through the cut: paint it flat and it looks like a lid.
        float stripe = frac((i.clip.x + i.clip.y) / 9.0);
        return float4(cap_color.rgb * (stripe < 0.2 ? 0.6 : 1.0), 1.0);
    }
    return float4(lit(normalize(i.normal), i.color.rgb), 1.0);
}

Pixel_In vs_edge(Vertex_In v) {
    Pixel_In o = vs_solid(v);
    o.clip.z   = o.clip.z * edge_bias.x + edge_bias.y;

    // An edge between two faces that look away is behind its own solid. Without this it shows through at the cut.
    float3 look    = is_ortho ? forward : v.center_m + turn(v.pos * v.size_m, v.yaw_rad);
    float3 other   = turn(v.normal_b / v.size_m, v.yaw_rad);
    bool   is_seen = dot(o.normal, look) < 0.0 || dot(other, look) < 0.0;
    if (!is_seen) o.cut = -1.0;
    o.color    = (v.flags & FLAG_SELECTED) ? accent_color : edge_color;
    return o;
}

float4 ps_edge(Pixel_In i) : SV_Target {
    return i.color;
}

struct Grid_In {
    float4 clip  : SV_Position;
    float2 rel_m : TEXCOORD0;
};

Grid_In vs_grid(uint vertex_id : SV_VertexID) {
    static const float2 CORNERS[6] = { float2(-1, -1), float2(1, -1), float2(1, 1), float2(-1, -1), float2(1, 1), float2(-1, 1) };
    Grid_In o;
    o.rel_m = CORNERS[vertex_id] * grid_reach_m;
    o.clip  = mul(clip_from_rel, float4(o.rel_m, ground_rel_m, 1.0));
    return o;
}

// One pixel wide at any distance. Fades before the lines get closer than a few pixels, or they would shimmer.
float grid_lines(float2 pos_m, float step_m) {
    float2 cell     = pos_m / step_m;
    float2 per_px   = max(fwidth(cell), 1e-6);
    float2 dist_px  = abs(frac(cell - 0.5) - 0.5) / per_px;
    float2 coverage = saturate(1.0 - dist_px) * saturate(1.0 - per_px * 4.0);
    return max(coverage.x, coverage.y);
}

float4 ps_grid(Grid_In i) : SV_Target {
    float2 pos_m = i.rel_m + eye_in_cell_m;
    float  alpha = max(grid_lines(pos_m, 1.0) * 0.45, grid_lines(pos_m, 10.0));
    float  fade  = saturate(1.0 - length(i.rel_m) / grid_reach_m);
    return float4(grid_color.rgb, alpha * fade * grid_color.a);
}
