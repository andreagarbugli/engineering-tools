#+build !js
package platform

import "core:fmt"
import core_os "core:os"

// Desktop filesystem helpers. Excluded on Web/WASM builds where storage is asynchronous.

// The old file stays until the new one is complete and on the disk, also in a crash or a power cut.
@(require_results)
replace_file :: proc(path: string, data: []u8) -> core_os.Error {
    temp_path := fmt.tprintf("%s.new", path)
    file, open_err := core_os.create(temp_path)
    if open_err != nil do return open_err

    _, err := core_os.write(file, data)
    if err == nil do err = core_os.sync(file)
    if close_err := core_os.close(file); err == nil do err = close_err
    if err == nil do err = core_os.rename(temp_path, path)
    if err != nil do _ = core_os.remove(temp_path)
    return err
}
