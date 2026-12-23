package framework

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:reflect"
import "core:strconv"
import "core:strings"
import "ui"

// =================================================================================================
// Property Inspector (reflection + rules)
// =================================================================================================

// Per-field overrides for kit_inspect_struct.
Kit_Field_Rule :: struct {
    label:     string,
    unit:      string,
    min_f64:   f64,
    max_f64:   f64,
    step_f64:  f64, // > 0 with a range: a slider with steps
    has_range: bool,
    hidden:    bool,
    read_only: bool,
}

Kit_Inspect_Layout :: enum u8 {
    Stacked, // Label above the control
    Rows,    // Label beside it, edge to edge
}

@(private = "file") KIT_INSPECT_VALUE_W_LP :: f32(48.0) // Fixed, so the tracks of all rows line up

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
        } else if strings.has_prefix(p, "step=") {
            if v, vok := strconv.parse_f64(p[5:]); vok do rule.step_f64 = v
        } else if part_idx == 0 && len(p) > 0 {
            rule.label = p
        } else if part_idx == 1 && len(p) > 0 {
            rule.unit = p
        }
        part_idx += 1
    }
    return rule
}

// For data from a file: the label of the first number outside the limits of its `ui` tag, "" = all fine.
@(require_results)
kit_field_out_of_range :: proc(data: any) -> (label: string) {
    for field in reflect.struct_fields_zipped(data.id) {
        rule := kit_parse_field_tag(field.name, field.tag)
        if !rule.has_range do continue
        value, is_number := reflect.as_f64(reflect.struct_field_value(data, field))
        if !is_number do continue
        if field.type.id == f32 { // 0.001 as f32 is not quite 0.001
            rule.min_f64 = f64(f32(rule.min_f64))
            rule.max_f64 = f64(f32(rule.max_f64))
        }
        if value < rule.min_f64 || value > rule.max_f64 do return rule.label
    }
    return ""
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

// Click steps on, Shift+click back.
kit_enum_picker_any :: proc(
    kit:       UI_Kit,
    id_str:    string,
    field_ptr: rawptr,
    ti_enum:   ^runtime.Type_Info_Enum,
    read_only: bool    = false,
    width:     ui.Size = { .Grow, 1.0 },
    loc        := #caller_location,
) -> (changed: bool) {
    if len(ti_enum.names) == 0 do return false
    base_int, is_int := runtime.type_info_base(ti_enum.base).variant.(^runtime.Type_Info_Integer)
    if !is_int do return false

    cur_val := kit_enum_read_i64(field_ptr, ti_enum.base.size, base_int.signed)
    cur_idx := 0
    for val, idx in ti_enum.values {
        if i64(val) == cur_val {
            cur_idx = idx
            break
        }
    }
    cur_name := ti_enum.names[cur_idx]

    if read_only {
        kit_mono(kit, cur_name, .Dim, 0, loc)
        return false
    }

    selected_idx := cur_idx
    if kit_dropdown(kit, id_str, ti_enum.names, &selected_idx, width, loc) {
        kit_enum_write_i64(field_ptr, ti_enum.base.size, base_int.signed, i64(ti_enum.values[selected_idx]))
        changed = true
    }
    return changed
}

@(private = "file")
kit_readonly_value :: proc(kit: UI_Kit, id_str: string, text: string, unit: string = "") {
    theme := kit.theme
    if ui.row(kit.ui, { id = fmt.tprintf("%s_ro", id_str), width = ui.size_grow(), gap_lp = 6, cross_align = .Center }) {
        style := style_well(theme)
        style.font_id        = .Mono_400
        style.font_size_lp   = theme.text_lp[.Control]
        style.text_vcentered = true
        style.text_color     = theme.dim
        _ = ui.push_box(kit.ui, {
            id     = ui.id_from_string(kit.ui, fmt.tprintf("%s_ro_box", id_str)),
            flags  = { .Draw_Background, .Draw_Border, .Draw_Text, .Clip_Children },
            size   = { ui.size_grow(), ui.size_lp(24) },
            pad_lp = { 7, 0 },
            style  = style,
            text   = text,
        })
        if len(unit) > 0 {
            kit_mono(kit, unit, .Dim)
        }
    }
}

@(private = "file")
kit_inspect_cell_end :: proc(kit: UI_Kit, _: string, _: string, _: bool, _: Kit_Inspect_Layout, entered: bool) {
    if entered do ui.pop_parent(kit.ui)
}

// The control goes inside.
@(private = "file", deferred_in_out = kit_inspect_cell_end)
kit_inspect_cell :: proc(kit: UI_Kit, field_id: string, label: string, read_only: bool, layout: Kit_Inspect_Layout) -> bool {
    theme := kit.theme
    tone  := Kit_Tone.Dim if read_only else .Secondary
    desc  := ui.Box_Desc{ id = fmt.tprintf("%s_c", field_id), width = ui.size_grow() }
    switch layout {
    case .Stacked:
        desc.gap_lp = 3
        if !ui.push_container(kit.ui, .Col, desc) do return false
        kit_label(kit, label, tone)
    case .Rows:
        desc.height      = ui.size_lp(theme.control_h_lp[.Md] + 6)
        desc.pad_lp      = { 10, 0 }
        desc.gap_lp      = 8
        desc.cross_align = .Center
        desc.style       = { border_color = theme.hair, borders_px = { 0, 0, 1, 0 } }
        if !ui.push_container(kit.ui, .Row, desc) do return false
        if ui.row(kit.ui, { id = "name", width = ui.size_percent(0.5), flags = { .Clip_Children } }) do kit_label(kit, label, tone)
    }
    return true
}

@(private = "file")
kit_inspect_slider :: proc(kit: UI_Kit, field_id: string, value: ^$T, min_val, max_val: T, rule: Kit_Field_Rule) -> (changed: bool) {
    unit, _ := strings.replace_all(rule.unit, "%", "%%", context.temp_allocator)
    if len(unit) > 0 do unit = fmt.tprintf(" %s", unit)
    format: string
    when intrinsics.type_is_integer(T) {
        format = fmt.tprintf("%%d%s", unit)
    } else {
        // As many decimals as the step has.
        DECIMALS_MAX :: 6
        decimals := 0
        for scaled := rule.step_f64; decimals < DECIMALS_MAX && abs(scaled - math.round(scaled)) > 1e-6; scaled *= 10 {
            decimals += 1
        }
        format = fmt.tprintf("%%.%df%s", decimals, unit)
    }
    return kit_slider(kit, field_id, value, min_val, max_val, format, step = rule.step_f64, value_w_lp = KIT_INSPECT_VALUE_W_LP)
}

@(private = "file")
kit_inspect_int :: proc(kit: UI_Kit, field_id: string, value: ^$T, rule: Kit_Field_Rule, layout: Kit_Inspect_Layout) -> (changed: bool) {
    // f64 rounds past 2^53, and a bound outside T would wrap when converted.
    min_val, max_val := min(T), max(T)
    if rule.has_range {
        min_val = T(rule.min_f64) if rule.min_f64 > f64(min(T)) && rule.min_f64 < f64(max(T)) else min(T)
        max_val = T(rule.max_f64) if rule.max_f64 > f64(min(T)) && rule.max_f64 < f64(max(T)) else max(T)
    }
    is_slider := rule.has_range && rule.step_f64 > 0
    label     := rule.label
    if rule.has_range && !is_slider && layout == .Stacked do label = fmt.tprintf("%s (%d..%d)", rule.label, min_val, max_val)
    if kit_inspect_cell(kit, field_id, label, rule.read_only, layout) {
        if rule.read_only {
            kit_readonly_value(kit, field_id, fmt.tprintf("%d", value^), rule.unit)
        } else if is_slider {
            changed = kit_inspect_slider(kit, field_id, value, min_val, max_val, rule)
        } else {
            changed = kit_int_field(kit, field_id, value, min_val, max_val, rule.unit)
        }
    }
    return changed
}

@(private = "file")
kit_inspect_float :: proc(kit: UI_Kit, field_id: string, value: ^$T, rule: Kit_Field_Rule, layout: Kit_Inspect_Layout) -> (changed: bool) {
    min_val := T(rule.min_f64) if rule.has_range else T(-1e9)
    max_val := T(rule.max_f64) if rule.has_range else T(1e9)
    is_slider := rule.has_range && rule.step_f64 > 0
    label     := rule.label
    if rule.has_range && !is_slider && layout == .Stacked do label = fmt.tprintf("%s (%g..%g)", rule.label, min_val, max_val)
    if kit_inspect_cell(kit, field_id, label, rule.read_only, layout) {
        if rule.read_only {
            kit_readonly_value(kit, field_id, kit_float_string(value^), rule.unit)
        } else if is_slider {
            changed = kit_inspect_slider(kit, field_id, value, min_val, max_val, rule)
        } else {
            changed = kit_float_field(kit, field_id, value, min_val, max_val, rule.unit)
        }
    }
    return changed
}

// Any struct. `ui:"Label,unit,min=0,max=10,step=1"` tags give the defaults, `rule_proc` overrides them.
kit_inspect_struct :: proc(
    kit:            UI_Kit,
    ptr:            ^$T,
    id_prefix:      string              = "insp",
    rule_proc:      Kit_Field_Rule_Proc = nil,
    rule_user_data: rawptr              = nil,
    layout:         Kit_Inspect_Layout  = .Stacked,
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
            if dyn.step_f64 > 0 do rule.step_f64 = dyn.step_f64
            if dyn.hidden    do rule.hidden    = true
            if dyn.read_only do rule.read_only = true
        }
        if rule.hidden do continue

        field_ptr := rawptr(uintptr(ptr) + field.offset)
        field_id  := fmt.tprintf("%s_%s", id_prefix, field.name)
        ti        := runtime.type_info_base(field.type)

        #partial switch variant in ti.variant {
        case ^runtime.Type_Info_Boolean:
            bool_ptr := cast(^bool)field_ptr
            if rule.read_only || layout == .Rows {
                if kit_inspect_cell(kit, field_id, rule.label, rule.read_only, layout) {
                    if rule.read_only {
                        kit_readonly_value(kit, field_id, "true" if bool_ptr^ else "false")
                    } else {
                        ui.spacer(kit.ui)
                        if kit_switch(kit, fmt.tprintf("###%s", field_id), bool_ptr).clicked do changed = true
                    }
                }
            } else {
                sw_label := fmt.tprintf("%s###%s", rule.label, field_id)
                if kit_switch(kit, sw_label, bool_ptr).clicked {
                    changed = true
                }
            }

        case ^runtime.Type_Info_Enum:
            if kit_inspect_cell(kit, field_id, rule.label, rule.read_only, layout) {
                if kit_enum_picker_any(kit, field_id, field_ptr, variant, rule.read_only) {
                    changed = true
                }
            }

        case ^runtime.Type_Info_Integer:
            if variant.signed {
                switch ti.size {
                case 1: changed |= kit_inspect_int(kit, field_id, cast(^i8)field_ptr, rule, layout)
                case 2: changed |= kit_inspect_int(kit, field_id, cast(^i16)field_ptr, rule, layout)
                case 4: changed |= kit_inspect_int(kit, field_id, cast(^i32)field_ptr, rule, layout)
                case 8: changed |= kit_inspect_int(kit, field_id, cast(^i64)field_ptr, rule, layout)
                }
            } else {
                switch ti.size {
                case 1: changed |= kit_inspect_int(kit, field_id, cast(^u8)field_ptr, rule, layout)
                case 2: changed |= kit_inspect_int(kit, field_id, cast(^u16)field_ptr, rule, layout)
                case 4: changed |= kit_inspect_int(kit, field_id, cast(^u32)field_ptr, rule, layout)
                case 8: changed |= kit_inspect_int(kit, field_id, cast(^u64)field_ptr, rule, layout)
                }
            }

        case ^runtime.Type_Info_Float:
            switch ti.size {
            case 4: changed |= kit_inspect_float(kit, field_id, cast(^f32)field_ptr, rule, layout)
            case 8: changed |= kit_inspect_float(kit, field_id, cast(^f64)field_ptr, rule, layout)
            }

        case ^runtime.Type_Info_Struct:
            // Any struct with `data: [N]u8` and `len: int`.
            if variant.field_count == 2 && variant.names[0] == "data" && variant.names[1] == "len" {
                arr_ti, is_arr := runtime.type_info_base(variant.types[0]).variant.(^runtime.Type_Info_Array)
                if is_arr && arr_ti.elem == type_info_of(u8) && variant.types[1] == type_info_of(int) {
                    buf_ptr := (cast([^]u8)(uintptr(field_ptr) + variant.offsets[0]))[:arr_ti.count]
                    len_ptr := cast(^int)(uintptr(field_ptr) + variant.offsets[1])
                    if kit_inspect_cell(kit, field_id, rule.label, rule.read_only, layout) {
                        if rule.read_only {
                            cur_len := clamp(len_ptr^, 0, len(buf_ptr))
                            kit_readonly_value(kit, field_id, string(buf_ptr[:cur_len]))
                        } else if kit_text_field(kit, field_id, buf_ptr, len_ptr, "Enter value...") {
                            changed = true
                        }
                    }
                }
            }
        }
    }

    return changed
}
