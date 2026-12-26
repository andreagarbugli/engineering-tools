// The whole field is one triangle over the picture. Each pixel looks up its place in the grid.

cbuffer Flow : register(b0) {
    float2 origin;        // Cell under the top left pixel, y down
    float  cells_per_px;
    float  range;         // Value with the strongest color
    float2 grid;
    uint   mode;
    uint   shape;
    float2 body_pos;      // y up
    float  body_size;
    float  body_cos;
    float  body_sin;
    float3 unused;
    float4 ground_color;
    float4 calm_color;    // Value 0 of the two-sided maps
    float4 body_color;
};

StructuredBuffer<float4> cells : register(t0); // Speed x and y, pressure, solid

struct Pixel_In {
    float4 clip : SV_Position;
};

Pixel_In vs_flow(uint id : SV_VertexID) {
    Pixel_In o;
    o.clip = float4(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0, 0.0, 1.0);
    return o;
}

float4 cell_at(int2 at) {
    at = clamp(at, 0, int2(grid) - 1);
    return cells[at.y * uint(grid.x) + at.x];
}

float4 field(float2 p) { // Between the four nearest cells
    p -= 0.5;
    int2   at = int2(floor(p));
    float2 t  = p - at;
    return lerp(lerp(cell_at(at), cell_at(at + int2(1, 0)), t.x), lerp(cell_at(at + int2(0, 1)), cell_at(at + int2(1, 1)), t.x), t.y);
}

float body_distance(float2 at) { // As in solver.odin
    float2 d = at - body_pos;
    float2 p = float2(d.x * body_cos + d.y * body_sin, d.y * body_cos - d.x * body_sin);
    if (shape == 0) return length(p) - body_size * 0.5;
    if (shape == 1) return max(abs(p.x), abs(p.y)) - body_size * 0.5;
    float x = p.x / body_size + 0.5;
    if (x < 0.0 || x > 1.0) return length(float2(max(-x, x - 1.0) * body_size, p.y));
    return abs(p.y) - 0.75 * (0.2969 * sqrt(x) - 0.1260 * x - 0.3516 * x * x + 0.2843 * x * x * x - 0.1036 * x * x * x * x) * body_size;
}

float3 two_sided(float v) { // Blue below 0, orange above, the calm color between
    float  a = saturate(abs(v));
    float3 strong = v < 0.0 ? float3(0.16, 0.50, 0.95) : float3(0.98, 0.45, 0.16);
    float3 bright = v < 0.0 ? float3(0.72, 0.90, 1.00) : float3(1.00, 0.90, 0.62);
    float3 c = lerp(calm_color.rgb, strong, smoothstep(0.0, 0.55, a));
    return lerp(c, bright, smoothstep(0.55, 1.0, a));
}

float3 one_sided(float v) { // Dark violet, magenta, orange, light yellow
    v = saturate(v);
    const float3 C[5] = {float3(0.05, 0.03, 0.12), float3(0.32, 0.07, 0.43), float3(0.73, 0.21, 0.33), float3(0.97, 0.55, 0.16), float3(0.99, 0.95, 0.66)};
    float at = v * 4.0;
    int   i  = min(int(at), 3);
    return lerp(C[i], C[i + 1], at - i);
}

float4 ps_flow(Pixel_In i) : SV_Target {
    float2 p = origin + i.clip.xy * cells_per_px;
    if (any(p < 0.0) || any(p > grid)) return ground_color;
    p.y = grid.y - p.y;

    float4 here = field(p);
    float3 color;
    if (mode == 0) { // Turning: how much the speed changes across. Left minus right, over two cells
        float turn = field(p + float2(1, 0)).y - field(p - float2(1, 0)).y - field(p + float2(0, 1)).x + field(p - float2(0, 1)).x;
        color = two_sided(turn * 0.5 / range);
    } else if (mode == 1) {
        color = one_sided(length(here.xy) / range);
    } else {
        color = two_sided(here.z / range);
    }
    float edge = body_distance(p) / cells_per_px;
    return float4(lerp(body_color.rgb, color, saturate(edge + 0.5)), 1.0);
}
