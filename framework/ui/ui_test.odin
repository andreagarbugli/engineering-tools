#+build !js
package ui

import "core:testing"

@(test)
test_canvas_is_exact_an_hour_in_at_one_ns_per_px :: proc(t: ^testing.T) {
    HOUR_NS :: f64(3600e9)
    transform := canvas_transform_make({ origin_world = { HOUR_NS, 0 }, lp_per_unit = 1 }, { 0, 0, 600, 400 }, 1)
    for ns in 0 ..< 600 {
        testing.expect(t, abs(canvas_px_from_world(transform, { HOUR_NS + f64(ns), 0 }).x - f32(ns)) < 0.01)
    }
    min_px, max_px, is_visible := canvas_clamped_span_px_from_world(transform, .Row, 0, HOUR_NS * 2)
    testing.expect(t, is_visible && min_px == -64 && max_px == 664)
}
