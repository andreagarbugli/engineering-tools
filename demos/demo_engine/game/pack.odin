package game

import "core:hash/xxhash"
import "core:mem"

// =================================================================================================
// The scene as the exe reads it: one header, then the rows as they lie in memory. Nothing to parse.
// The editor keeps the readable file (JSON), this is what it makes from it.
//
//   A pack file      [Pack_Header][Entity * count]
//   A finished game  [the game's exe][the same pack][Pack_Tail]
//
// Windows starts an exe by its headers and ignores what follows, so the game finds its level in its own file.
// =================================================================================================

PACK_MAGIC   :: u32(0x4B50_5A48) // "HZPK"
PACK_VERSION :: u32(1)           // Up when Entity changes: an old pack is refused, not misread
PACK_BYTES_MAX :: size_of(Pack_Header) + ENTITY_COUNT_MAX * size_of(Entity)

Pack_Header :: struct {
    magic:        u32,
    version:      u32,
    entity_bytes: u32,
    entity_count: u32,
    hash:         u64, // Of all that follows it
    start_m:      [3]f32,
    name_len:     u32,
    name:         [32]u8,
}
#assert(size_of(Pack_Header) == 72)
#assert(size_of(Entity) % 4 == 0)

// At the very end of the exe, so the game reads this first.
Pack_Tail :: struct {
    pack_bytes: u64,
    magic:      u32,
    version:    u32,
}
#assert(size_of(Pack_Tail) == 16)

@(private = "file")
HASHED_FROM :: offset_of(Pack_Header, start_m)

@(require_results)
pack_write :: proc(scene: ^Scene, allocator := context.temp_allocator) -> (pack: []u8) {
    rows_bytes := int(scene.count) * size_of(Entity)
    pack        = make([]u8, size_of(Pack_Header) + rows_bytes, allocator)
    header     := cast(^Pack_Header)raw_data(pack)
    header^     = {
        magic = PACK_MAGIC, version = PACK_VERSION, entity_bytes = size_of(Entity), entity_count = scene.count,
        start_m = scene.start_m, name_len = u32(scene.name.len),
    }
    copy(header.name[:], scene.name.data[:])
    mem.copy(raw_data(pack[size_of(Pack_Header):]), &scene.entities[0], rows_bytes)
    header.hash = u64(xxhash.XXH3_64_with_seed(pack[HASHED_FROM:], 0))
    return pack
}

// Everything is checked before it is used: the bytes come from a disk, not from us.
@(require_results)
pack_read :: proc(pack: []u8, scene: ^Scene) -> (ok: bool) {
    if len(pack) < size_of(Pack_Header) do return false
    header: Pack_Header
    mem.copy(&header, raw_data(pack), size_of(header))
    if header.magic != PACK_MAGIC || header.version != PACK_VERSION                         do return false
    if header.entity_bytes != size_of(Entity) || header.entity_count > ENTITY_COUNT_MAX     do return false
    if len(pack) != size_of(Pack_Header) + int(header.entity_count) * size_of(Entity)       do return false
    if header.hash != u64(xxhash.XXH3_64_with_seed(pack[HASHED_FROM:], 0))                  do return false
    if int(header.name_len) > len(scene.name.data)                                          do return false

    loaded := Scene{start_m = header.start_m, count = header.entity_count}
    loaded.name.len = int(header.name_len)
    copy(loaded.name.data[:], header.name[:])
    mem.copy(&loaded.entities[0], raw_data(pack[size_of(Pack_Header):]), int(header.entity_count) * size_of(Entity))
    for &entity in loaded.entities[:loaded.count] {
        if entity.role > max(Role) || entity.shape > max(type_of(entity.shape))             do return false
        if entity.name.len < 0 || entity.name.len > len(entity.name.data)                   do return false
    }
    scene^ = loaded
    return true
}
