// Behind solids.hlsl. An element stays on the GPU as it was loaded. What is shown, and in which color, is decided here
// from a few numbers: hiding all windows of a million elements uploads 600 bytes.

cbuffer Bim : register(b1) {
    float3 site_rel_m;    // Site origin from the eye
    uint   category_mask;
    uint   storey_low;
    uint   storey_high;
    uint   week;          // Built by then
    uint   week_marked;   // Built this week: in the accent color. Above WEEK_LAST = none
    uint   color_mode;
    uint   selected_id;
    uint2  unused;
    float4 palette[32];
};

struct Element_In {
    float3 pos      : ATTR0;
    float3 normal   : ATTR1;
    float3 normal_b : ATTR2;
    float3 center_m : ATTR3;
    float  yaw_rad  : ATTR4;
    float3 size_m   : ATTR5;
    uint   info     : ATTR6;
    uint   id       : ATTR7;
};

Vertex_In as_solid(Element_In e, out bool is_shown) {
    uint category   = e.info & 15u;
    uint storey     = (e.info >> 4) & 31u;
    uint building   = (e.info >> 9) & 127u;
    uint is_bearing = (e.info >> 16) & 1u;
    uint built      = (e.info >> 17) & 255u;
    is_shown = ((category_mask >> category) & 1u) != 0 && storey >= storey_low && storey <= storey_high && built <= week;

    uint key = category;
    if (color_mode == 1) key = storey;
    if (color_mode == 2) key = is_bearing;
    if (color_mode == 3) key = building & 31u;

    Vertex_In v;
    v.pos      = e.pos;
    v.normal   = e.normal;
    v.normal_b = e.normal_b;
    v.center_m = e.center_m + site_rel_m;
    v.yaw_rad  = e.yaw_rad;
    v.size_m   = e.size_m;
    v.color    = built == week_marked ? float4(lerp(palette[key].rgb, accent_color.rgb, 0.75), 1.0) : palette[key];
    v.flags    = e.id == selected_id ? FLAG_SELECTED : 0u;
    return v;
}

Pixel_In hidden() { // All corners in one place outside: no triangle is left
    Pixel_In o;
    o.clip   = float4(2.0, 2.0, 2.0, 1.0);
    o.normal = 0.0;
    o.color  = 0.0;
    o.cut    = -1.0;
    return o;
}

Pixel_In vs_element(Element_In e) {
    bool      is_shown;
    Vertex_In v = as_solid(e, is_shown);
    if (!is_shown) return hidden();
    Pixel_In o = vs_solid(v);
    if (v.flags & FLAG_SELECTED) o.color = accent_color;
    return o;
}

Pixel_In vs_element_edge(Element_In e) {
    bool      is_shown;
    Vertex_In v = as_solid(e, is_shown);
    if (!is_shown) return hidden();
    Pixel_In o = vs_edge(v);
    if (!(v.flags & FLAG_SELECTED)) o.color = float4(v.color.rgb * 0.5, 1.0); // Black ones turn into bands from far away
    return o;
}
