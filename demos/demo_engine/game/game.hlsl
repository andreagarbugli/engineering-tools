// The game's own look, behind solids.hlsl: haze in the distance, tiles on the blocks, a shadow under the ball.

cbuffer Game : register(b1) {
    float4 sky_top;
    float4 sky_low;
    float3 ball_rel_m;   // From the eye, as everything
    float  ball_radius_m;
    float3 tile_origin;  // Eye modulo one tile, so tiles stay on the blocks and not on the camera
    float  haze_per_m;
    float4 right_half;   // Directions of the picture's corners, for the sky
    float4 up_half;
};

struct Game_In {
    float4 clip   : SV_Position;
    float3 normal : NORMAL;
    float4 color  : COLOR;
    float3 rel_m  : TEXCOORD0;
    nointerpolation uint flags : FLAGS;
};

static const uint FLAG_GLOWS = 2u;

Game_In vs_game(Vertex_In v) {
    Game_In o;
    o.rel_m  = v.center_m + turn(v.pos * v.size_m, v.yaw_rad);
    o.clip   = mul(clip_from_rel, float4(o.rel_m, 1.0));
    o.normal = turn(v.normal / v.size_m, v.yaw_rad);
    o.color  = v.color;
    o.flags  = v.flags;
    return o;
}

float3 sky(float3 dir) {
    float up = normalize(dir).z;
    return lerp(sky_low.rgb, sky_top.rgb, saturate(up * 1.6 + 0.25));
}

float4 ps_game(Game_In i) : SV_Target {
    float3 n      = normalize(i.normal);
    float3 albedo = pow(abs(i.color.rgb), 2.2);
    bool   glows  = (i.flags & FLAG_GLOWS) != 0;

    if (!glows && n.z > 0.7) { // Tiles of one metre on top
        float2 tile  = i.rel_m.xy + tile_origin.xy;
        float2 cell  = floor(tile);
        float  odd   = frac((cell.x + cell.y) * 0.5) * 2.0;
        float2 width = max(fwidth(tile), 1e-5);
        float2 joint = saturate((abs(frac(tile - 0.5) - 0.5) - 0.02) / width + 0.5);
        albedo *= lerp(0.86, 1.06, odd) * lerp(0.7, 1.0, min(joint.x, joint.y));
    }

    // The one thing a jump needs to be fair: where will I land? A round shadow straight below the ball.
    float3 to_ball = ball_rel_m - i.rel_m;
    float  shade   = 0.0;
    if (!glows && to_ball.z > 0.0 && n.z > 0.2) {
        float spread = ball_radius_m * (1.0 + to_ball.z * 0.12);
        shade = 1.0 - smoothstep(spread * 0.55, spread * 1.15, length(to_ball.xy));
        shade *= 0.75 * saturate(1.0 - to_ball.z / 14.0);
    }

    float  sun  = saturate(dot(n, SUN_DIR)) * (1.0 - shade);
    float  open = 0.5 + 0.5 * n.z;
    float3 lit  = albedo * (sun * 0.85 + lerp(float3(0.20, 0.17, 0.20), float3(0.42, 0.50, 0.62), open) * (1.0 - shade * 0.5));
    if (glows) lit = albedo * (0.75 + 0.5 * sun);

    float3 color = pow(saturate(lit), 1.0 / 2.2);
    float  haze  = 1.0 - exp(-length(i.rel_m) * haze_per_m);
    return float4(lerp(color, sky(i.rel_m), haze), 1.0);
}

struct Sky_In {
    float4 clip : SV_Position;
    float3 dir  : TEXCOORD0;
};

Sky_In vs_sky(uint id : SV_VertexID) { // One triangle over the whole picture, at depth 0 = infinitely far
    float2 at = float2(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0);
    Sky_In o;
    o.clip = float4(at, 0.0, 1.0);
    o.dir  = forward + right_half.xyz * at.x + up_half.xyz * at.y;
    return o;
}

float4 ps_sky(Sky_In i) : SV_Target {
    return float4(sky(i.dir), 1.0);
}
