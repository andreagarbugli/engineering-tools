package view3d

import "core:math"
import "core:math/linalg"
import "../../../framework/base"

// =================================================================================================
// Camera. Metres, z up. World positions are f64: 4 930 km from the origin, one f32 step is half a metre.
// Knows neither the UI nor the GPU.
// =================================================================================================

CAMERA_FOV_Y_RAD      :: f64(0.8)
CAMERA_NEAR_M         :: f64(0.05)
CAMERA_DISTANCE_MIN_M :: f64(0.05)
CAMERA_DISTANCE_MAX_M :: f64(5_000)
ORTHO_DEPTH_M         :: f64(5_000) // In front of the eye and behind it

@(rodata)
AXES := [3][3]f64{{1, 0, 0}, {0, 1, 0}, {0, 0, 1}}

// Turns around `target_m`. Yaw 0 looks north, pitch 90 degrees straight down.
Camera :: struct {
    target_m:   [3]f64,
    distance_m: f64,
    yaw_rad:    f64,
    pitch_rad:  f64,
    is_ortho:   bool,
}

// The camera in one pane. Input makes it from last frame's rect, drawing from this frame's.
View :: struct {
    eye_m:              [3]f64,
    right, up, forward: [3]f64,
    rect:               base.Rect,
    half_size:          [2]f64, // Of the picture: metres if ortho, else metres per metre of distance
    is_ortho:           bool,
}

@(require_results)
view_make :: proc(camera: Camera, rect: base.Rect) -> (view: View) {
    assert(rect.width_px > 0 && rect.height_px > 0 && camera.distance_m > 0)
    sin_yaw, cos_yaw     := math.sincos(camera.yaw_rad)
    sin_pitch, cos_pitch := math.sincos(camera.pitch_rad)
    // `right` comes from the yaw alone, so looking straight down is no special case.
    view.right     = {cos_yaw, sin_yaw, 0}
    view.forward   = {-sin_yaw * cos_pitch, cos_yaw * cos_pitch, -sin_pitch}
    view.up        = linalg.cross(view.right, view.forward)
    view.eye_m     = camera.target_m - view.forward * camera.distance_m
    view.rect      = rect
    view.is_ortho  = camera.is_ortho
    half_h        := math.tan(CAMERA_FOV_Y_RAD * 0.5) * (camera.distance_m if camera.is_ortho else 1)
    view.half_size = {half_h * f64(rect.width_px) / f64(rect.height_px), half_h}
    return view
}

@(require_results)
view_clip_from_rel :: proc(view: View) -> matrix[4, 4]f32 {
    x := view.right / view.half_size.x
    y := view.up / view.half_size.y
    f := view.forward
    clip: matrix[4, 4]f64
    if view.is_ortho {
        z   := f * (-0.5 / ORTHO_DEPTH_M)
        clip = {
            x.x, x.y, x.z, 0,
            y.x, y.y, y.z, 0,
            z.x, z.y, z.z, 0.5,
            0,   0,   0,   1,
        }
    } else { // Depth = near / distance: 1 at the near plane, 0 at infinity, so there is no far plane
        clip = {
            x.x, x.y, x.z, 0,
            y.x, y.y, y.z, 0,
            0,   0,   0,   CAMERA_NEAR_M,
            f.x, f.y, f.z, 0,
        }
    }
    return cast(matrix[4, 4]f32)clip
}

@(require_results)
view_px_from_world :: proc(view: View, pos_m: [3]f64) -> (pos_px: [2]f32, is_in_front: bool) {
    rel   := pos_m - view.eye_m
    depth := 1 if view.is_ortho else linalg.dot(rel, view.forward)
    if depth < CAMERA_NEAR_M do return {}, false
    ndc := [2]f64{linalg.dot(rel, view.right), linalg.dot(rel, view.up)} / view.half_size / depth
    return {
        view.rect.x_px + view.rect.width_px  * f32(0.5 + 0.5 * ndc.x),
        view.rect.y_px + view.rect.height_px * f32(0.5 - 0.5 * ndc.y),
    }, true
}

// -1 to 1, y up
@(require_results)
view_ndc :: proc(view: View, pos_px: [2]f32) -> [2]f64 {
    return {
        f64((pos_px.x - view.rect.x_px) / view.rect.width_px) * 2 - 1,
        1 - f64((pos_px.y - view.rect.y_px) / view.rect.height_px) * 2,
    }
}

@(require_results)
view_ray :: proc(view: View, pos_px: [2]f32) -> (origin_m, dir: [3]f64) {
    at    := view_ndc(view, pos_px) * view.half_size
    aside := view.right * at.x + view.up * at.y
    if view.is_ortho do return view.eye_m + aside - view.forward * ORTHO_DEPTH_M, view.forward
    return view.eye_m, view.forward + aside
}

// How many metres one pixel covers there: handles keep their size on screen.
@(require_results)
view_m_per_px :: proc(view: View, pos_m: [3]f64) -> f64 {
    depth := 1 if view.is_ortho else max(linalg.dot(pos_m - view.eye_m, view.forward), CAMERA_NEAR_M)
    return 2 * view.half_size.y * depth / f64(view.rect.height_px)
}

camera_zoom :: proc(camera: ^Camera, view: View, notches: f32, mouse_px: [2]f32) {
    old_m := camera.distance_m
    camera.distance_m = clamp(old_m * math.pow(f64(1.15), -f64(notches)), CAMERA_DISTANCE_MIN_M, CAMERA_DISTANCE_MAX_M)
    // The point under the mouse stays there, at the depth of the target.
    half_h := math.tan(CAMERA_FOV_Y_RAD * 0.5)
    at     := view_ndc(view, mouse_px) * [2]f64{half_h * f64(view.rect.width_px) / f64(view.rect.height_px), half_h}
    camera.target_m += (view.right * at.x + view.up * at.y) * (old_m - camera.distance_m)
}

// `aspect` = width / height of the pane: in a narrow one the width decides.
camera_frame :: proc(camera: ^Camera, center_m: [3]f64, radius_m, aspect: f64) {
    half_angle := math.atan(math.tan(CAMERA_FOV_Y_RAD * 0.5) * min(aspect, 1))
    camera.target_m   = center_m
    camera.distance_m = clamp(radius_m / math.sin(half_angle), CAMERA_DISTANCE_MIN_M, CAMERA_DISTANCE_MAX_M)
}

// Subtract first: only small numbers become f32.
@(require_results)
view_rel :: proc(view: View, pos_m: [3]f64) -> [3]f32 {
    rel := pos_m - view.eye_m
    return {f32(rel.x), f32(rel.y), f32(rel.z)}
}

// Where on the line through `pos_m` the ray passes closest. ok = false: the line points at the viewer.
@(require_results)
axis_at_ray :: proc(pos_m, axis, origin_m, dir: [3]f64) -> (along_m: f64, ok: bool) {
    w   := pos_m - origin_m
    b   := linalg.dot(axis, dir)
    dd  := linalg.dot(dir, dir)
    den := dd - b * b
    if den < dd * 1e-3 do return 0, false
    return (b * linalg.dot(w, dir) - dd * linalg.dot(w, axis)) / den, true
}
