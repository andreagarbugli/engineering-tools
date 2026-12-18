package framework

import "core:mem"

ATLAS_SHELF_COUNT_MAX :: 256

Atlas_Shelf :: struct {
    y_px:        u16,
    height_px:   u16,
    cursor_x_px: u16,
}

Atlas_Packer :: struct {
    width_px:    u16,
    height_px:   u16,
    next_y_px:   u16,
    shelves:     [ATLAS_SHELF_COUNT_MAX]Atlas_Shelf,
    shelf_count: int,
}

@(require_results)
atlas_packer_alloc :: proc(packer: ^Atlas_Packer, width_px, height_px: u16) -> (x_px, y_px: u16, ok: bool) {
    assert(width_px > 0 && height_px > 0)

    // 1. Find the tightest existing shelf that fits without wasting > 4 px vertically.
    best_shelf_index := -1
    best_waste_px    := max(u16)
    for shelf_index in 0 ..< packer.shelf_count {
        shelf := &packer.shelves[shelf_index]

        if height_px <= shelf.height_px && shelf.cursor_x_px + width_px <= packer.width_px {
            waste_px := shelf.height_px - height_px
            if waste_px <= 4 && waste_px < best_waste_px {
                best_waste_px    = waste_px
                best_shelf_index = shelf_index
            }
        }
    }

    if best_shelf_index >= 0 {
        shelf := &packer.shelves[best_shelf_index]
        x_px = shelf.cursor_x_px
        y_px = shelf.y_px
        shelf.cursor_x_px += width_px
        return x_px, y_px, true
    }

    // 2. Open a new shelf, rounded up to a 4 px multiple so similar glyph heights share one bucket.
    shelf_height_px := u16(mem.align_forward_uint(uint(height_px), 4))
    is_full :=
        packer.next_y_px + shelf_height_px > packer.height_px ||
        width_px > packer.width_px ||
        packer.shelf_count >= ATLAS_SHELF_COUNT_MAX
    if is_full {
        return 0, 0, false
    }

    shelf := &packer.shelves[packer.shelf_count]
    shelf^ = Atlas_Shelf{
        y_px        = packer.next_y_px,
        height_px   = shelf_height_px,
        cursor_x_px = width_px,
    }
    packer.shelf_count += 1
    packer.next_y_px   += shelf_height_px

    return 0, shelf.y_px, true
}
