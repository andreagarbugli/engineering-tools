package main

import "base:runtime"
import "core:sync"
import "core:thread"
import "core:time"
import w32 "core:sys/windows"

import "../../framework/base"
import "../../framework/app"

// =================================================================================================
// Shell: a program running in a Windows pseudo console (ConPTY)
// =================================================================================================

SHELL_CHUNK_BYTES       :: 4096
SHELL_CHUNK_CAPACITY    :: 64          // Full: the reader waits, and so does the program
SHELL_INPUT_PIPE_BYTES  :: 1024 * 1024 // More than the largest paste, so writing never blocks a frame
SHELL_COMMAND_UNITS_MAX :: 32 * 1024
SHELL_STOP_WAIT_MS      :: 50

Shell_Chunk :: struct {
    len:  u32,
    data: [SHELL_CHUNK_BYTES]u8,
}

// NOTE(garbu): must not move while open: two threads keep its address.
Shell :: struct {
    host:         ^app.App,
    console:      w32.HPCON,
    process:      w32.HANDLE,
    exit_wait:    w32.HANDLE,
    input:        w32.HANDLE, // We write what the user types
    output:       w32.HANDLE, // The reader thread reads what the program prints
    reader:       ^thread.Thread,
    chunks:       base.SPSC_Ring(Shell_Chunk, SHELL_CHUNK_CAPACITY),
    wake_pending: bool, // Atomic: one wake message for many chunks
    stopping:     bool, // Atomic
    exited:       bool, // Atomic
}

foreign import kernel32 "system:kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
    // core:sys/windows has only the other two.
    ResizePseudoConsole :: proc(hPC: w32.HPCON, size: w32.COORD) -> w32.HRESULT ---
}

@(require_results)
shell_open :: proc(shell: ^Shell, host: ^app.App, command: string, cols, rows: u16) -> (ok: bool) {
    shell.host = host
    defer if !ok do shell_close(shell)

    console_input, console_output: w32.HANDLE
    defer {
        // The console has its own copies.
        if console_input  != nil do w32.CloseHandle(console_input)
        if console_output != nil do w32.CloseHandle(console_output)
    }
    if !w32.CreatePipe(&console_input, &shell.input, nil, SHELL_INPUT_PIPE_BYTES) do return false
    if !w32.CreatePipe(&shell.output, &console_output, nil, 0) do return false
    if w32.FAILED(w32.CreatePseudoConsole({ i16(cols), i16(rows) }, console_input, console_output, 0, &shell.console)) do return false

    attributes_bytes: w32.SIZE_T
    _ = w32.InitializeProcThreadAttributeList(nil, 1, 0, &attributes_bytes) // Fails, but tells the size
    attributes_mem, alloc_err := make([]u8, int(attributes_bytes), context.temp_allocator)
    if alloc_err != nil do return false
    attributes := cast(w32.LPPROC_THREAD_ATTRIBUTE_LIST)raw_data(attributes_mem)
    if !w32.InitializeProcThreadAttributeList(attributes, 1, 0, &attributes_bytes) do return false
    defer w32.DeleteProcThreadAttributeList(attributes)
    attribute_ok := w32.UpdateProcThreadAttribute(
        attributes, 0, w32.PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, rawptr(shell.console), size_of(shell.console), nil, nil,
    )
    if !attribute_ok do return false

    startup := w32.STARTUPINFOEXW{
        StartupInfo = {
            cb      = size_of(w32.STARTUPINFOEXW),
            dwFlags = w32.STARTF_USESTDHANDLES, // Empty handles: else the program prints to our own redirected output
        },
        lpAttributeList = attributes,
    }
    // CreateProcessW writes into the command line, so it needs a buffer.
    command_units := make([]u16, SHELL_COMMAND_UNITS_MAX, context.temp_allocator)
    if len(command) >= SHELL_COMMAND_UNITS_MAX || w32.utf8_to_utf16_buf(command_units[:SHELL_COMMAND_UNITS_MAX - 1], command) == nil do return false

    // Whoever started us may have turned Ctrl+C off, and the program would inherit that.
    _ = w32.SetConsoleCtrlHandler(nil, false)
    info: w32.PROCESS_INFORMATION
    started := w32.CreateProcessW(
        nil, cstring16(raw_data(command_units)), nil, nil, false, w32.EXTENDED_STARTUPINFO_PRESENT, nil, nil, &startup.StartupInfo, &info,
    )
    if !started do return false
    w32.CloseHandle(info.hThread)
    shell.process = info.hProcess

    shell.reader = thread.create_and_start_with_data(shell, shell_read_thread)
    if shell.reader == nil do return false
    // The output pipe stays open after the program ends, so its end needs a wait of its own.
    return bool(w32.RegisterWaitForSingleObject(&shell.exit_wait, shell.process, shell_on_exit, shell, w32.INFINITE, w32.WT_EXECUTEONLYONCE))
}

// Ends the program and everything else in its console.
shell_close :: proc(shell: ^Shell) {
    sync.atomic_store(&shell.stopping, true)
    if shell.exit_wait != nil do w32.UnregisterWaitEx(shell.exit_wait, w32.INVALID_HANDLE_VALUE) // Waits for a running callback
    // Before Windows 11 24H2 this blocks until all output is read: the reader goes on, and throws it away.
    if shell.console != nil do w32.ClosePseudoConsole(shell.console)
    if shell.reader != nil {
        // A program that is slow to end would keep the pipe open. Again and again, as the reader may be between two reads.
        for w32.WaitForSingleObject(shell.reader.win32_thread, SHELL_STOP_WAIT_MS) == w32.WAIT_TIMEOUT {
            w32.CancelIoEx(shell.output, nil)
        }
        thread.destroy(shell.reader)
    }
    if shell.process != nil do w32.CloseHandle(shell.process)
    if shell.input   != nil do w32.CloseHandle(shell.input)
    if shell.output  != nil do w32.CloseHandle(shell.output)
    shell^ = {}
}

shell_resize :: proc(shell: ^Shell, cols, rows: u16) {
    if shell.console != nil do ResizePseudoConsole(shell.console, { i16(cols), i16(rows) })
}

shell_write :: proc(shell: ^Shell, data: []u8) {
    if shell.input == nil || len(data) == 0 do return
    written: w32.DWORD
    w32.WriteFile(shell.input, raw_data(data), w32.DWORD(len(data)), &written, nil) // Fails only once the program is gone
}

@(private = "file")
shell_wake_app :: proc "contextless" (shell: ^Shell) {
    if sync.atomic_exchange(&shell.wake_pending, true) do return
    context = runtime.default_context()
    app.wake(shell.host)
}

@(private = "file")
shell_on_exit :: proc "system" (user_data: w32.PVOID, _: w32.BOOLEAN) {
    shell := cast(^Shell)user_data
    sync.atomic_store(&shell.exited, true)
    shell_wake_app(shell)
}

@(private = "file")
shell_read_thread :: proc(user_data: rawptr) {
    shell := cast(^Shell)user_data
    chunk: Shell_Chunk
    for {
        if !w32.ReadFile(shell.output, &chunk.data, SHELL_CHUNK_BYTES, &chunk.len, nil) || chunk.len == 0 do break
        for !base.spsc_push(&shell.chunks, chunk) {
            if sync.atomic_load(&shell.stopping) do break
            time.sleep(time.Millisecond)
        }
        shell_wake_app(shell)
    }
}
