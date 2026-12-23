package main

import "core:fmt"
import "core:time"
import fw "../../framework"
import "../../framework/base"
import "../../framework/ui"
import "../../framework/kit"

// =================================================================================================
// Architecture Demo 4: Metadata / Reflection Schema-Driven UI + Dynamic Rules + Undo Patching
// Build & run: `.\build.bat arch_4`, then `build\debug\arch\arch_4_schema_ui.exe`
// =================================================================================================

Control_Mode :: enum u8 {
	Open_Loop,
	Velocity_PID,
	Torque_Closed,
}

// Pure domain struct with `ui:"Label,unit,min=...,max=..."` schema tags. Zero hand-coded UI fields!
Motor_Drive_Config :: struct {
	name:       base.Text_Buf(32) `ui:"Drive Name"`,
	mode:       Control_Mode    `ui:"Control Mode"`,
	target_rpm: u32             `ui:"Target Speed,rpm"`,
	high_speed: bool            `ui:"High-Speed Mode (9000 RPM)"`,
	pid_kp:     f32             `ui:"PID Proportional,Kp,min=0,max=50"`,
	pid_ki:     f32             `ui:"PID Integral,Ki,min=0,max=20"`,
	enabled:    bool            `ui:"Drive Enabled"`,
	secret_id:  u32             `ui:"-"`, // Hidden from UI via "-" tag
}

RPM_MAX            :: u32(3000)
RPM_MAX_HIGH_SPEED :: u32(9000)

motor_rpm_max :: proc(cfg: ^Motor_Drive_Config) -> u32 {
	return RPM_MAX_HIGH_SPEED if cfg.high_speed else RPM_MAX
}

Rule_Context :: struct {
	cfg:    ^Motor_Drive_Config,
	locked: bool,
}

// Domain-side dynamic business rules (UI never hardcodes these conditions!).
motor_field_rule :: proc(user_data: rawptr, field_name: string) -> kit.Field_Rule {
	ctx := cast(^Rule_Context)user_data
	rule: kit.Field_Rule
	if ctx.locked {
		rule.read_only = true
	}
	if ctx.cfg.mode == .Open_Loop && (field_name == "pid_kp" || field_name == "pid_ki") {
		rule.hidden = true // PID gains meaningless in Open_Loop -> automatically hidden!
	}
	if field_name == "target_rpm" {
		rule.has_range = true
		rule.max_f64   = f64(motor_rpm_max(ctx.cfg)) // Dynamic upper bound driven by domain state!
		if ctx.cfg.high_speed do rule.unit = "rpm (HI)"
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
	undo:       base.Undo_Tree(Config_Patch),
	start:      time.Tick,
}

// The only way to change the config, for an edit, an undo and a redo: the lock and the limits hold for all three.
motor_set :: proc(state: ^App_State, wanted: Motor_Drive_Config) {
	assert(!state.locked)
	state.cfg            = wanted
	state.cfg.target_rpm = min(state.cfg.target_rpm, motor_rpm_max(&state.cfg))
	state.generation    += 1
}

arch_frame :: proc(host: ^fw.App, state: ^App_State) {
	k        := fw.app_kit(host)
	key_undo := base.input_consume_key_press(&host.os.events, .Z, { .Ctrl })
	key_redo := base.input_consume_key_press(&host.os.events, .Y, { .Ctrl })
	btn_undo := false
	btn_redo := false
	is_edited: bool
	draft    := state.cfg // The UI edits a copy, never the live config

	if kit.col(k, { id = "root", width = ui.size_grow(), height = ui.size_grow(), pad_lp = { 18, 16 }, gap_lp = 12, flags = { .Scroll_Y } }) {
		if kit.row(k, { id = "hdr", width = ui.size_grow(), gap_lp = 8, cross_align = .Center }) {
			kit.heading(k, "4. Schema / Reflection-Driven UI + Dynamic Business Rules", 15.0)
			kit.spacer(k)
			kit.badge(k, fmt.tprintf("gen=%d | history=%d", state.generation, state.undo.count - 1), .Accent)
		}
		kit.paragraph(k, "Zero per-field UI code: `kit.inspect_struct` reflects struct tags + domain `motor_field_rule`. Switch Control Mode to Open_Loop (PID fields vanish), toggle High-Speed (max RPM raises to 9000), or lock safety: then Undo is locked too.", .Secondary)

		if kit.row(k, { id = "bar", width = ui.size_grow(), gap_lp = 10, cross_align = .Center, flags = { .Wrap_Children } }) {
			btn_undo = kit.button(k, "Undo (Ctrl+Z)", { disabled = state.locked || !base.undo_tree_can_undo(&state.undo), size = .Sm }).clicked
			btn_redo = kit.button(k, "Redo (Ctrl+Y)", { disabled = state.locked || !base.undo_tree_can_redo(&state.undo), size = .Sm }).clicked
			kit.toggle(k, "Safety Interlock (Read-Only)", &state.locked)
		}

		if kit.row(k, { id = "cols", width = ui.size_grow(), gap_lp = 12 }) {
			if kit.card(k, { id = "insp_card", width = ui.size_grow(), pad_lp = { 16, 14 }, gap_lp = 8 }) {
				kit.heading(k, "Auto-Generated Inspector (Draft -> Undo Patch)", 13.0)
				rule_ctx := Rule_Context{ cfg = &draft, locked = state.locked }
				is_edited = kit.inspect_struct(k, &draft, "motor", motor_field_rule, &rule_ctx)
			}

			if kit.card(k, { id = "state_card", width = ui.size_lp(300), pad_lp = { 14, 12 }, gap_lp = 6 }) {
				kit.heading(k, "Live Domain Struct", 13.0)
				kit.mono_f(k, "name       = %s", base.text_buf_str(&state.cfg.name), tone = .Primary, size_lp = 11.5)
				kit.mono_f(k, "mode       = %v", state.cfg.mode, tone = .Accent, size_lp = 11.5)
				kit.mono_f(k, "target_rpm = %d", state.cfg.target_rpm, tone = .Secondary, size_lp = 11.5)
				kit.mono_f(k, "high_speed = %v", state.cfg.high_speed, tone = .Secondary, size_lp = 11.5)
				kit.mono_f(k, "pid_kp/ki  = %.2f / %.2f", state.cfg.pid_kp, state.cfg.pid_ki, tone = .Secondary, size_lp = 11.5)
				kit.mono_f(k, "enabled    = %v", state.cfg.enabled, tone = .Secondary, size_lp = 11.5)
				kit.mono_f(k, "secret_id  = 0x%X (hidden)", state.cfg.secret_id, tone = .Dim, size_lp = 11.0)
			}
		}
	}

	if state.locked do return // Also for Ctrl+Z, which no disabled button stops
	if is_edited {
		before := state.cfg
		motor_set(state, draft)
		now_ms := time.duration_milliseconds(time.tick_diff(state.start, time.tick_now()))
		_ = base.undo_tree_push(&state.undo, Config_Patch{ before = before, after = state.cfg }, now_ms)
	}
	if key_undo || btn_undo {
		if node, ok := base.undo_tree_step_undo(&state.undo); ok do motor_set(state, node.payload.before)
	}
	if key_redo || btn_redo {
		if node, ok := base.undo_tree_step_redo(&state.undo); ok do motor_set(state, node.payload.after)
	}
}

main :: proc() {
	host: fw.App
	if !fw.app_init(&host, { width = ui.size_lp(940), height = ui.size_lp(560), title = "Arch 4 — Schema-Driven UI & Dynamic Rules", options = { .Quit_On_Escape } }) {
		return
	}
	defer fw.app_shutdown(&host)

	state := App_State{
		cfg = {
			name       = base.text_buf_make(32, "Axis_01_Spindle"),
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
	base.undo_tree_init(&state.undo, 128)
	defer base.undo_tree_shutdown(&state.undo)

	fw.app_run(&host, &state, arch_frame)
}
