package framework

import "base:runtime"
import "core:fmt"
import "core:reflect"
import "core:strconv"
import "core:strings"

// =================================================================================================
// Hybrid Reflection + Dynamic-Rule Property Inspector (0 Heap Allocs)
// =================================================================================================

// Dynamic per-field overrides passed to `kit_inspect_struct` (handles dynamic bounds, hidden, read-only).
Kit_Field_Rule :: struct {
    label:     string,
    unit:      string,
    min_f64:   f64,
    max_f64:   f64,
    has_range: bool,
    hidden:    bool,
    read_only: bool,
}

Kit_Field_Rule_Proc :: #type proc(user_data: rawptr, field_name: string) -> Kit_Field_Rule

@(private = "file")
kit_parse_field_tag :: proc(field_name: string, tag: reflect.Struct_Tag) -> Kit_Field_Rule {
    rule := Kit_Field_Rule{ label = field_name }
    raw, ok := reflect.struct_tag_lookup(tag, "ui")
    if !ok || len(raw) == 0 do return rule
    if raw == "-" {
        rule.hidden = true
        return rule
    }

    part_idx := 0
    rest := raw
    for part in strings.split_iterator(&rest, ",") {
        p := strings.trim_space(part)
        if strings.has_prefix(p, "min=") {
            if v, vok := strconv.parse_f64(p[4:]); vok {
                rule.min_f64   = v
                rule.has_range = true
            }
        } else if strings.has_prefix(p, "max=") {
            if v, vok := strconv.parse_f64(p[4:]); vok {
                rule.max_f64   = v
                rule.has_range = true
            }
        } else if part_idx == 0 && len(p) > 0 {
            rule.label = p
        } else if part_idx == 1 && len(p) > 0 {
            rule.unit = p
        }
        part_idx += 1
    }
    return rule
}

@(private = "file")
kit_enum_read_i64 :: proc(ptr: rawptr, size_bytes: int, signed: bool) -> i64 {
    switch size_bytes {
    case 1: return i64((^i8)(ptr)^)  if signed else i64((^u8)(ptr)^)
    case 2: return i64((^i16)(ptr)^) if signed else i64((^u16)(ptr)^)
    case 4: return i64((^i32)(ptr)^) if signed else i64((^u32)(ptr)^)
    case 8: return (^i64)(ptr)^
    }
    return 0
}

@(private = "file")
kit_enum_write_i64 :: proc(ptr: rawptr, size_bytes: int, signed: bool, val: i64) {
    switch size_bytes {
    case 1:
        if signed { (^i8)(ptr)^  = i8(val)  } else { (^u8)(ptr)^  = u8(val)  }
    case 2:
        if signed { (^i16)(ptr)^ = i16(val) } else { (^u16)(ptr)^ = u16(val) }
    case 4:
        if signed { (^i32)(ptr)^ = i32(val) } else { (^u32)(ptr)^ = u32(val) }
    case 8:
        (^i64)(ptr)^ = val
    }
}

// Generic enum cycle button (click advances; Shift+click steps backwards).
kit_enum_picker_any :: proc(
    k:         UI_Kit,
    id_str:    string,
    field_ptr: rawptr,
    ti_enum:   ^runtime.Type_Info_Enum,
    read_only: bool    = false,
    width:     UI_Size = { .Grow, 1.0 },
    loc        := #caller_location,
) -> (changed: bool) {
    if len(ti_enum.names) == 0 do return false
    base_int, is_int := runtime.type_info_base(ti_enum.base).variant.(^runtime.Type_Info_Integer)
    if !is_int do return false

    cur_val := kit_enum_read_i64(field_ptr, ti_enum.base.size, base_int.signed)
    cur_idx := 0
    for v, idx in ti_enum.values {
        if i64(v) == cur_val {
            cur_idx = idx
            break
        }
    }
    cur_name := ti_enum.names[cur_idx]

    if read_only {
        kit_mono(k, cur_name, .Dim, 12.0, loc)
        return false
    }

    btn_label := fmt.tprintf("%s###%s", cur_name, id_str)
    sig       := kit_button(k, btn_label, { width = width }, loc)
    if sig.clicked {
        step    := -1 if (.Shift in k.ui.input.modifiers) else 1
        next_i  := (cur_idx + step + len(ti_enum.values)) % len(ti_enum.values)
        kit_enum_write_i64(field_ptr, ti_enum.base.size, base_int.signed, i64(ti_enum.values[next_i]))
        changed = true
    }
    return changed
}

@(private = "file")
kit_readonly_value :: proc(k: UI_Kit, id_str: string, text: string, unit: string = "") {
    t := k.theme
    if ui_row(k.ui, { id = fmt.tprintf("%s_ro", id_str), width = size_grow(), gap_px = 6, cross_align = .Center }) {
        style := style_well(t)
        style.font_id        = .Mono_400
        style.font_size_px   = 12.0
        style.text_vcentered = true
        style.text_color     = t.dim
        _ = ui_push_box(k.ui, UI_Box{
            id     = ui_id_from_string(k.ui, fmt.tprintf("%s_ro_box", id_str)),
            flags  = { .Draw_Background, .Draw_Border, .Draw_Text, .Clip_Children },
            size   = { size_grow(), size_px(24) },
            pad_px = { 7, 0 },
            style  = style,
            text   = text,
        })
        if len(unit) > 0 {
            kit_mono(k, unit, .Dim, 11.5)
        }
    }
}

// Hybrid reflection + dynamic-rule property inspector for any Odin struct (0 heap allocs).
// Reads optional `ui:"Label,unit"` tags as defaults and lets `rule_proc` override label, unit,
// dynamic min/max bounds, hidden, or read_only state live at runtime.
kit_inspect_struct :: proc(
    k:              UI_Kit,
    ptr:            ^$T,
    id_prefix:      string              = "insp",
    rule_proc:      Kit_Field_Rule_Proc = nil,
    rule_user_data: rawptr              = nil,
) -> (changed: bool) {
    assert(ptr != nil)

    fields := reflect.struct_fields_zipped(T)
    for field in fields {
        rule := kit_parse_field_tag(field.name, field.tag)
        if rule_proc != nil {
            dyn := rule_proc(rule_user_data, field.name)
            if len(dyn.label) > 0 do rule.label = dyn.label
            if len(dyn.unit)  > 0 do rule.unit  = dyn.unit
            if dyn.has_range {
                rule.min_f64   = dyn.min_f64
                rule.max_f64   = dyn.max_f64
                rule.has_range = true
            }
            if dyn.hidden    do rule.hidden    = true
            if dyn.read_only do rule.read_only = true
        }
        if rule.hidden do continue

        field_ptr := rawptr(uintptr(ptr) + field.offset)
        field_id  := fmt.tprintf("%s_%s", id_prefix, field.name)
        ti        := runtime.type_info_base(field.type)

        #partial switch v in ti.variant {
        case ^runtime.Type_Info_Boolean:
            b_ptr := cast(^bool)field_ptr
            if rule.read_only {
                if ui_col(k.ui, { id = fmt.tprintf("%s_c", field_id), width = size_grow(), gap_px = 3 }) {
                    kit_label(k, rule.label, .Dim)
                    kit_readonly_value(k, field_id, "true" if b_ptr^ else "false")
                }
            } else {
                sw_label := fmt.tprintf("%s###%s", rule.label, field_id)
                if kit_switch(k, sw_label, b_ptr).clicked {
                    changed = true
                }
            }

        case ^runtime.Type_Info_Enum:
            if ui_col(k.ui, { id = fmt.tprintf("%s_c", field_id), width = size_grow(), gap_px = 3 }) {
                kit_label(k, rule.label, .Dim if rule.read_only else .Secondary)
                if kit_enum_picker_any(k, field_id, field_ptr, v, rule.read_only) {
                    changed = true
                }
            }

        case ^runtime.Type_Info_Integer:
            if !v.signed && ti.size == size_of(u32) {
                u_ptr  := cast(^u32)field_ptr
                min_u  := u32(max(rule.min_f64, 0)) if rule.has_range else u32(0)
                max_u  := u32(clamp(rule.max_f64, 0, f64(max(u32)))) if rule.has_range else max(u32)
                if ui_col(k.ui, { id = fmt.tprintf("%s_c", field_id), width = size_grow(), gap_px = 3 }) {
                    lbl := fmt.tprintf("%s (%d..%d)", rule.label, min_u, max_u) if rule.has_range else rule.label
                    kit_label(k, lbl, .Dim if rule.read_only else .Secondary)
                    if rule.read_only {
                        kit_readonly_value(k, field_id, fmt.tprintf("%d", u_ptr^), rule.unit)
                    } else if kit_u32_field(k, field_id, u_ptr, min_u, max_u, rule.unit) {
                        changed = true
                    }
                }
            }

        case ^runtime.Type_Info_Float:
            if ti.size == size_of(f32) {
                f_ptr := cast(^f32)field_ptr
                min_f := f32(rule.min_f64) if rule.has_range else f32(-1e9)
                max_f := f32(rule.max_f64) if rule.has_range else f32(1e9)
                if ui_col(k.ui, { id = fmt.tprintf("%s_c", field_id), width = size_grow(), gap_px = 3 }) {
                    lbl := fmt.tprintf("%s (%g..%g)", rule.label, min_f, max_f) if rule.has_range else rule.label
                    kit_label(k, lbl, .Dim if rule.read_only else .Secondary)
                    if rule.read_only {
                        kit_readonly_value(k, field_id, fmt.tprintf("%g", f_ptr^), rule.unit)
                    } else if kit_f32_field(k, field_id, f_ptr, min_f, max_f, rule.unit) {
                        changed = true
                    }
                }
            }

        case ^runtime.Type_Info_Struct:
            // Generic fixed text-buffer detection: any struct with `data: [N]u8` and `len: int`.
            if v.field_count == 2 && v.names[0] == "data" && v.names[1] == "len" {
                arr_ti, is_arr := runtime.type_info_base(v.types[0]).variant.(^runtime.Type_Info_Array)
                if is_arr && arr_ti.elem == type_info_of(u8) && v.types[1] == type_info_of(int) {
                    buf_ptr := (cast([^]u8)(uintptr(field_ptr) + v.offsets[0]))[:arr_ti.count]
                    len_ptr := cast(^int)(uintptr(field_ptr) + v.offsets[1])
                    if ui_col(k.ui, { id = fmt.tprintf("%s_c", field_id), width = size_grow(), gap_px = 3 }) {
                        kit_label(k, rule.label, .Dim if rule.read_only else .Secondary)
                        if rule.read_only {
                            cur_len := clamp(len_ptr^, 0, len(buf_ptr))
                            kit_readonly_value(k, field_id, string(buf_ptr[:cur_len]))
                        } else if kit_text_field(k, field_id, buf_ptr, len_ptr, "Enter value...") {
                            changed = true
                        }
                    }
                }
            }
        }
    }

    return changed
}
