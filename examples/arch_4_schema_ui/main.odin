package main

import "core:fmt"
import "core:time"
import fw "../../framework"

// =================================================================================================
// Architecture Demo 4: Metadata / Reflection Schema-Driven UI + Dynamic Rules + Undo Patching
// Build & run: `build.bat arch && build\arch_4_schema_ui.exe`
// =================================================================================================

Control_Mode :: enum u8 {
	Open_Loop,
	Velocity_PID,
	Torque_Closed,
}

// Pure domain struct with `ui:"Label,unit,min=...,max=..."` schema tags. Zero hand-coded UI fields!
Motor_Drive_Config :: struct {
	name:       fw.Text_Buf(32) `ui:"Drive Name"`,
	mode:       Control_Mode    `ui:"Control Mode"`,
	target_rpm: u32             `ui:"Target Speed,rpm,min=0,max=3000"`,
	high_speed: bool            `ui:"High-Speed Mode (9000 RPM)"`,
	pid_kp:     f32             `ui:"PID Proportional,Kp,min=0,max=50"`,
	pid_ki:     f32             `ui:"PID Integral,Ki,min=0,max=20"`,
	enabled:    bool            `ui:"Drive Enabled"`,
	secret_id:  u32             `ui:"-"`, // Hidden from UI via "-" tag
}

Rule_Context :: struct {
	cfg:    ^Motor_Drive_Config,
	locked: bool,
}

// Domain-side dynamic business rules (UI never hardcodes these conditions!).
motor_field_rule :: proc(user_data: rawptr, field_name: string) -> fw.Kit_Field_Rule {
	ctx := cast(^Rule_Context)user_data
	rule: fw.Kit_Field_Rule
	if ctx.locked {
		rule.read_only = true
	}
	if ctx.cfg.mode == .Open_Loop && (field_name == "pid_kp" || field_name == "pid_ki") {
		rule.hidden = true // PID gains meaningless in Open_Loop -> automatically hidden!
	}
	if field_name == "target_rpm" && ctx.cfg.high_speed {
		rule.has_range = true
		rule.min_f64   = 0
		rule.max_f64   = 9000 // Dynamic upper bound driven by domain state!
		rule.unit      = "rpm (HI)"
	}
	return rule
}

Config_Patch :: struct {
	before: Motor_Drive_Config,
	after:  Motor_Drive_Config,
}

App_State :: struct {
	cfg:        Motor_Drive_Config,
	locked:     bool,
	generation: u64,
	undo:       fw.Undo_Tree(Config_Patch),
	start:      time.Tick,
}

arch_frame :: proc(host: ^fw.App, state: ^App_State) {
	if fw.input_consume_key_press(&host.os.events, .Escape) {
		host.os.should_quit = true
		return
	}

	kit      := fw.app_kit(host)
	ctrl     := .Ctrl in host.input.modifiers
	key_undo := ctrl && fw.input_consume_key_press(&host.os.events, .Z)
	key_redo := ctrl && fw.input_consume_key_press(&host.os.events, .Y)
	btn_undo := false
	btn_redo := false

	if fw.kit_col(kit, { id = "root", width = fw.size_grow(), height = fw.size_grow(), pad_px = { 18, 16 }, gap_px = 12, flags = { .Scroll_Y } }) {
		if fw.kit_row(kit, { id = "hdr", width = fw.size_grow(), gap_px = 8, cross_align = .Center }) {
			fw.kit_heading(kit, "4. Schema / Reflection-Driven UI + Dynamic Business Rules", 15.0)
			fw.kit_spacer(kit)
			fw.kit_badge(kit, fmt.tprintf("gen=%d | history=%d", state.generation, state.undo.count - 1), .Accent)
		}
		fw.kit_paragraph(kit, "Zero per-field UI code: `kit_inspect_struct` reflects struct tags + domain `motor_field_rule`. Switch Control Mode to Open_Loop (PID fields vanish), toggle High-Speed (max RPM raises to 9000), or lock safety.", .Secondary)

		if fw.kit_row(kit, { id = "bar", width = fw.size_grow(), gap_px = 10, cross_align = .Center, flags = { .Wrap_Children } }) {
			btn_undo = fw.kit_button(kit, "Undo (Ctrl+Z)", { disabled = !fw.undo_tree_can_undo(&state.undo), size = .Sm }).clicked
			btn_redo = fw.kit_button(kit, "Redo (Ctrl+Y)", { disabled = !fw.undo_tree_can_redo(&state.undo), size = .Sm }).clicked
			fw.kit_switch(kit, "Safety Interlock (Read-Only)", &state.locked)
		}

		if fw.kit_row(kit, { id = "cols", width = fw.size_grow(), gap_px = 12 }) {
			if fw.kit_card(kit, { id = "insp_card", width = fw.size_grow(), pad_px = { 16, 14 }, gap_px = 8 }) {
				fw.kit_heading(kit, "Auto-Generated Inspector (Draft -> Undo Patch)", 13.0)
				// Inspect a stack copy so UI NEVER mutates live state before validation/undo!
				draft    := state.cfg
				rule_ctx := Rule_Context{ cfg = &draft, locked = state.locked }
				if fw.kit_inspect_struct(kit, &draft, "motor", motor_field_rule, &rule_ctx) {
					if !draft.high_speed && draft.target_rpm > 3000 {
						draft.target_rpm = 3000 // Domain invariant clamp
					}
					now_ms := time.duration_milliseconds(time.tick_diff(state.start, time.tick_now()))
					_ = fw.undo_tree_push(&state.undo, Config_Patch{ before = state.cfg, after = draft }, now_ms)
					state.cfg         = draft
					state.generation += 1
				}
			}

			if fw.kit_card(kit, { id = "state_card", width = fw.size_px(300), pad_px = { 14, 12 }, gap_px = 6 }) {
				fw.kit_heading(kit, "Live Domain Struct", 13.0)
				fw.kit_mono_f(kit, "name       = %s", fw.text_buf_str(&state.cfg.name), tone = .Primary, size_px = 11.5)
				fw.kit_mono_f(kit, "mode       = %v", state.cfg.mode, tone = .Accent, size_px = 11.5)
				fw.kit_mono_f(kit, "target_rpm = %d", state.cfg.target_rpm, tone = .Secondary, size_px = 11.5)
				fw.kit_mono_f(kit, "high_speed = %v", state.cfg.high_speed, tone = .Secondary, size_px = 11.5)
				fw.kit_mono_f(kit, "pid_kp/ki  = %.2f / %.2f", state.cfg.pid_kp, state.cfg.pid_ki, tone = .Secondary, size_px = 11.5)
				fw.kit_mono_f(kit, "enabled    = %v", state.cfg.enabled, tone = .Secondary, size_px = 11.5)
				fw.kit_mono_f(kit, "secret_id  = 0x%X (hidden)", state.cfg.secret_id, tone = .Dim, size_px = 11.0)
			}
		}
	}

	if key_undo || btn_undo {
		if node, ok := fw.undo_tree_step_undo(&state.undo); ok {
			state.cfg         = node.payload.before
			state.generation += 1
		}
	}
	if key_redo || btn_redo {
		if node, ok := fw.undo_tree_step_redo(&state.undo); ok {
			state.cfg         = node.payload.after
			state.generation += 1
		}
	}
}

main :: proc() {
	host: fw.App
	if !fw.app_init(&host, { width_px = 940, height_px = 560, title = "Arch 4 — Schema-Driven UI & Dynamic Rules" }) {
		return
	}
	defer fw.app_shutdown(&host)

	state := App_State{
		cfg = {
			name       = fw.text_buf_make(32, "Axis_01_Spindle"),
			mode       = .Velocity_PID,
			target_rpm = 1450,
			pid_kp     = 8.5,
			pid_ki     = 1.25,
			enabled    = true,
			secret_id  = 0xBEEF,
		},
		generation = 1,
		start      = time.tick_now(),
	}
	fw.undo_tree_init(&state.undo, 128)
	defer fw.undo_tree_shutdown(&state.undo)

	fw.app_run(&host, &state, arch_frame)
}
