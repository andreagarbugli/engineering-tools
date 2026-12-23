package main

import "core:os"
import "core:strings"
import w32 "core:sys/windows"

import fw "../../framework"
import "../../framework/ui"
import "../../framework/kit"

// =================================================================================================
// Demo: a terminal
// =================================================================================================

//   demo_terminal.exe            -> Windows PowerShell
//   demo_terminal.exe cmd.exe    -> any other program, with its arguments

PRIM_CAPACITY :: 128 * 1024 // One per character: a 4K screen of small text has 40,000

app:      fw.App
terminal: Terminal

main :: proc() {
    app_ok := fw.app_init(&app, {
        title         = "Terminal",
        width         = ui.size_lp(960),
        height        = ui.size_lp(600),
        prim_capacity = PRIM_CAPACITY,
        devtools      = .Never, // Every key goes to the program
    })
    if !app_ok do os.exit(1)
    defer fw.app_shutdown(&app)

    command := strings.join(os.args[1:], " ", context.temp_allocator)
    if command == "" do command = powershell_command()
    opened := terminal_open(&terminal, &app, command)
    defer if opened do terminal_close(&terminal)

    fw.app_run(&app, &terminal, proc(app: ^fw.App, terminal: ^Terminal) {
        k := fw.app_kit(app)
        if terminal.screen == nil {
            kit.label(k, "The program could not be started")
            return
        }
        terminal_read_output(terminal)
        terminal_view(k, terminal, "terminal")
        if terminal_has_exited(terminal) do fw.app_quit(app)
    })
}

// With its folder: Windows would first look for a powershell.exe in the current one.
powershell_command :: proc() -> string {
    folder: [w32.MAX_PATH]u16
    length := w32.GetSystemDirectoryW(raw_data(&folder), len(folder))
    system, _ := w32.utf16_to_utf8(folder[:length], context.temp_allocator)
    return strings.concatenate({ `"`, system, `\WindowsPowerShell\v1.0\powershell.exe" -NoLogo` }, context.temp_allocator)
}
