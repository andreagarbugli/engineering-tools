// Behind solids.hlsl. Three pipelines of its own: the exact part without any mesh, the stock, the toolpath.

cbuffer Cam : register(b1) {
    float3 part_size;     // mm
    float  corner;
    float3 pocket_size;
    float  pocket_round;
    float3 eye_mm;
    float  bore_radius;
    float  hole_radius;
    float  hole_inset;
    float  time_s;
    float  px_per_unit;   // Pixels per mm at distance 1, or everywhere if ortho
    float4 right_half;    // Directions of the picture's corners
    float4 up_half;
    float2 stock_low;
    float  stock_cell;
    float  stock_top;
    uint2  stock_count;
    uint2  stock_stride;  // Of the buffer
    float4 part_color;
};

// -------------------------------------------------------------------------------------------------
// The part as a distance function: one number says how far any point is from the surface. A ray walks by that much
// until it arrives. Changing a size changes one constant, there is no mesh to build and a corner stays round at any zoom.
// -------------------------------------------------------------------------------------------------

float round_rect(float2 p, float2 half_size, float radius) {
    float2 q = abs(p) - half_size + radius;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
}

float extrude(float d, float z, float low, float high) {
    float2 w = float2(d, max(low - z, z - high));
    return min(max(w.x, w.y), 0.0) + length(max(w, 0.0));
}

float hole_distance(float2 p) { // One of four, the others are mirrored
    return length(abs(p) - part_size.xy * 0.5 + hole_inset) - hole_radius;
}

float part_distance(float3 p) {
    float floor_z = part_size.z - pocket_size.z;
    float d = extrude(round_rect(p.xy, part_size.xy * 0.5, corner), p.z, 0.0, part_size.z);
    if (pocket_size.z > 0.0) d = max(d, -extrude(round_rect(p.xy, pocket_size.xy * 0.5, pocket_round), p.z, floor_z, part_size.z + 100.0));
    if (bore_radius > 0.0)   d = max(d, bore_radius - length(p.xy));
    if (hole_radius > 0.0)   d = max(d, -hole_distance(p.xy));
    return d;
}

struct Ray_In {
    float4 clip : SV_Position;
    sample float2 at : TEXCOORD0; // `sample`: one ray per MSAA sample, so outlines are smooth
};

Ray_In vs_part(uint id : SV_VertexID) {
    Ray_In o;
    o.at   = float2(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0);
    o.clip = float4(o.at, 0.0, 1.0);
    return o;
}

struct Part_Out {
    float4 color : SV_Target;
    float  depth : SV_Depth; // So the toolpath and the tool go in front of it and behind it
};

Part_Out ps_part(Ray_In i) {
    float3 aside  = right_half.xyz * i.at.x + up_half.xyz * i.at.y;
    float3 origin = is_ortho ? eye_mm + aside : eye_mm;
    float3 dir    = normalize(is_ortho ? forward : forward + aside);

    // Only inside the box around it
    float3 inv  = 1.0 / (abs(dir) < 1e-6 ? 1e-6 : dir);
    float3 t0   = (float3(-part_size.xy * 0.5, 0.0) - origin) * inv;
    float3 t1   = (float3(part_size.xy * 0.5, part_size.z) - origin) * inv;
    float3 near3 = min(t0, t1), far3 = max(t0, t1);
    float  t    = max(max(near3.x, near3.y), max(near3.z, is_ortho ? -5000.0 : 0.05));
    float  end  = min(min(far3.x, far3.y), far3.z);
    if (t > end) discard;

    const int STEP_COUNT_MAX = 96;
    float d = 1.0;
    [loop] for (int n = 0; n < STEP_COUNT_MAX && t <= end + 0.01; n++) {
        d = part_distance(origin + dir * t);
        if (d < 0.004) break;
        t += d;
    }
    if (d > 0.05) discard;

    float3 p = origin + dir * t;
    const float2 E = float2(0.01, 0.0);
    float3 normal = normalize(float3(
        part_distance(p + E.xyy) - part_distance(p - E.xyy),
        part_distance(p + E.yxy) - part_distance(p - E.yxy),
        part_distance(p + E.yyx) - part_distance(p - E.yyx)));

    // Edges are where two surfaces meet, and the distance to each is known. So they are exact too, one pixel wide.
    float floor_z = part_size.z - pocket_size.z;
    float outline = round_rect(p.xy, part_size.xy * 0.5, corner);
    float pocket  = round_rect(p.xy, pocket_size.xy * 0.5, pocket_round);
    float hole    = hole_distance(p.xy);
    float bore    = length(p.xy) - bore_radius;
    float ends    = min(abs(p.z), abs(p.z - part_size.z));
    float edge    = length(float2(outline, ends));
    if (hole_radius > 0.0)   edge = min(edge, length(float2(hole, ends)));
    if (pocket_size.z > 0.0) edge = min(edge, min(length(float2(pocket, p.z - part_size.z)), length(float2(pocket, p.z - floor_z))));
    if (bore_radius > 0.0)   edge = min(edge, length(float2(bore, min(abs(p.z), abs(p.z - floor_z)))));
    float edge_px = edge * (is_ortho ? px_per_unit : px_per_unit / max(dot(p - eye_mm, forward), 0.05));

    Part_Out o;
    float3 color = lit(normal, part_color.rgb);
    o.color = float4(lerp(edge_color.rgb, color, saturate(edge_px - 0.5)), 1.0);
    float4 clip = mul(clip_from_rel, float4(p - eye_mm, 1.0));
    o.depth = clip.z / clip.w;
    return o;
}

// -------------------------------------------------------------------------------------------------
// Stock: a grid that takes its heights from a buffer. The outermost row stands at z = 0 and makes the walls.
// -------------------------------------------------------------------------------------------------

StructuredBuffer<float> heights : register(t0);

struct Stock_In {
    float4 clip    : SV_Position;
    float3 rel_mm  : TEXCOORD0;
    float2 cell    : TEXCOORD1; // Height, excess
};

// How much stands above the finished part, below 0 the tool cut into it. part_height in part.odin has the same rules.
float excess_at(float2 p, float height) {
    const float EDGE = 0.1;
    float outline = round_rect(p, part_size.xy * 0.5, corner);
    float pocket  = round_rect(p, pocket_size.xy * 0.5, pocket_round);
    float bore    = length(p) - bore_radius;
    float hole    = hole_distance(p);
    if (outline > -EDGE || min(abs(pocket), min(abs(bore), abs(hole))) < EDGE) return 0.0;
    if (bore < 0.0 || hole < 0.0) return height;
    return height - part_size.z + (pocket < 0.0 ? pocket_size.z : 0.0);
}

Stock_In vs_stock(uint id : SV_VertexID) {
    uint2  grid   = uint2(id % (stock_stride.x + 2), id / (stock_stride.x + 2));
    int2   at     = clamp(int2(grid) - 1, 0, int2(stock_count) - 1);
    bool   is_rim = any(grid == 0) || any(grid > stock_count);
    float  height = heights[at.y * stock_stride.x + at.x];
    float3 pos_mm = float3(stock_low + (at + 0.5) * stock_cell, is_rim ? 0.0 : height);
    Stock_In o;
    o.rel_mm = pos_mm - eye_mm;
    o.clip   = mul(clip_from_rel, float4(o.rel_mm, 1.0));
    o.cell   = float2(height, excess_at(pos_mm.xy, height));
    return o;
}

float4 ps_stock(Stock_In i) : SV_Target {
    if (i.cell.x < 0.01) discard; // Cut through
    float3 n     = normalize(cross(ddy(i.rel_mm), ddx(i.rel_mm)));
    if (dot(n, is_ortho ? forward : i.rel_mm) > 0.0) n = -n;
    float3 raw   = float3(0.52, 0.55, 0.60);
    float3 done  = part_color.rgb;
    float3 color = i.cell.x > stock_top - 0.01 ? raw : done;
    if (n.z > 0.5) {
        color = lerp(color, float3(0.30, 0.52, 0.92), 0.65 * saturate((i.cell.y - 0.05) * 4.0) * (i.cell.x < stock_top - 0.01)); // Left over
        color = lerp(color, float3(0.95, 0.25, 0.20), saturate((-i.cell.y - 0.05) * 4.0));                                        // Too deep
    }
    return float4(lit(n, color), 1.0);
}

// -------------------------------------------------------------------------------------------------
// Toolpath: each point knows its time, so running or scrubbing uploads nothing
// -------------------------------------------------------------------------------------------------

struct Path_In {
    float3 pos_mm : ATTR0;
    float  at_s   : ATTR1;
    float4 color  : ATTR2;
};

struct Path_Out {
    float4 clip  : SV_Position;
    float4 color : COLOR;
};

Path_Out vs_path(Path_In v) {
    Path_Out o;
    o.clip    = mul(clip_from_rel, float4(v.pos_mm - eye_mm, 1.0));
    o.clip.z  = o.clip.z * edge_bias.x + edge_bias.y;
    o.color   = v.color;
    o.color.a = v.at_s <= time_s ? v.color.a : v.color.a * 0.25;
    return o;
}

float4 ps_path(Path_Out i) : SV_Target {
    return i.color;
}
