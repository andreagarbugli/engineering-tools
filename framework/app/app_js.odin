#+build js
package app

import "../base"
import "../platform"

// =================================================================================================
// Web requestAnimationFrame Loop Driver (called by Odin's odin.js runtime via exported `step`)
// =================================================================================================

@(private = "file")
JS_Loop :: struct {
    host:       ^App,
    frame_proc: Frame_Proc,
    user_data:  rawptr,
    running:    bool,
}

@(private = "file")
js_loop: JS_Loop

@(private)
js_start_loop :: proc(host: ^App, frame_proc: Frame_Proc, user_data: rawptr) {
    js_loop = JS_Loop{
        host       = host,
        frame_proc = frame_proc,
        user_data  = user_data,
        running    = true,
    }
}

@(export, link_name = "step")
js_export_step :: proc(delta_time: f64) -> bool {
    _ = delta_time
    if !js_loop.running || js_loop.host == nil || js_loop.frame_proc == nil {
        return false
    }
    host := js_loop.host
    if platform.should_quit(&host.os) {
        js_loop.running = false
        return false
    }

    free_all(context.temp_allocator)
    platform.pump_events(&host.os)
    base.input_begin_frame(&host.input, &host.os.events)

    if begin_frame(host) {
        js_loop.frame_proc(host, js_loop.user_data)
        end_frame(host, 1)
    }
    base.input_end_frame(&host.os.events)
    return !platform.should_quit(&host.os)
}
