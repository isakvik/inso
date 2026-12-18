package inso

import "core:c"
import "base:runtime"
import "core:fmt"
import "core:log"
import os "core:os"
import "core:path/filepath"
import "core:thread"
import gl "vendor:OpenGL"
import sdl "vendor:sdl3"
import stbi "vendor:stb/image"

SCREENSHOT_FOLDER :: "screenshots"

Screenshot_Job :: struct {
    path:          cstring,
    width, height: i32,
    keep_alpha:    bool,
    pixels:        []u8,
}

screenshot_capture_if_requested :: proc() {
    if game.input.rebinding_key != .NONE || app.ui_wants_text_input do return

    screenshot_key := game.input.keys[.SCREENSHOT]
    if screenshot_key == .UNKNOWN || !key_is_pressed(screenshot_key) do return

    screenshot_capture_back_buffer()
}

// note(isak): the arenas aren't thread safe, so the job and the self-cleaning Thread (freed with its
// creation allocator) both live on the heap allocator.
screenshot_capture_back_buffer :: proc() {
    width, height: i32
    sdl.GetWindowSizeInPixels(window.handle, &width, &height)
    if width <= 0 || height <= 0 do return

    folder, _ := filepath.join({app.base_dir, SCREENSHOT_FOLDER}, context.temp_allocator)
    if !os.exists(folder) {
        if err := os.make_directory(folder); err != nil {
            notify_error("screenshot: couldn't create '%s' (%v)", folder, err)
            return
        }
    }

    context.allocator = runtime.heap_allocator()

    job := new(Screenshot_Job)
    job.path       = screenshot_timestamped_path(folder)
    job.width      = width
    job.height     = height
    job.keep_alpha = window_wants_opaque()
    job.pixels     = make([]u8, int(width) * int(height) * 4)

    gl.BindFramebuffer(gl.READ_FRAMEBUFFER, 0)
    gl.ReadBuffer(gl.BACK)
    gl.ReadPixels(0, 0, width, height, gl.RGBA, gl.UNSIGNED_BYTE, raw_data(job.pixels))

    worker_context := runtime.default_context()
    worker_context.logger = context.logger
    thread.create_and_start_with_poly_data(job, screenshot_encode_and_write, worker_context, self_cleanup = true)

    notify_info("screenshot saved to %s", job.path)
}

screenshot_timestamped_path :: proc(folder: string) -> cstring {
    ticks: sdl.Time
    now: sdl.DateTime
    _ = sdl.GetCurrentTime(&ticks)
    _ = sdl.TimeToDateTime(ticks, &now, true)

    return fmt.caprintf("%s/%04d-%02d-%02d_%02d-%02d-%02d.%03d.png", folder,
        now.year, now.month, now.day,
        now.hour, now.minute, now.second, now.nanosecond / 1_000_000)
}

screenshot_encode_and_write :: proc(job: ^Screenshot_Job) {
    defer {
        delete(job.path)
        delete(job.pixels)
        free(job)
    }

    row_bytes := int(job.width) * 4
    swap_row := make([]u8, row_bytes)
    defer delete(swap_row)
    for top in 0..<int(job.height) / 2 {
        bottom := int(job.height) - 1 - top
        top_row    := job.pixels[top    * row_bytes:][:row_bytes]
        bottom_row := job.pixels[bottom * row_bytes:][:row_bytes]
        copy(swap_row, top_row)
        copy(top_row, bottom_row)
        copy(bottom_row, swap_row)
    }

    if !job.keep_alpha {
        for alpha_index := 3; alpha_index < len(job.pixels); alpha_index += 4 {
            job.pixels[alpha_index] = 255
        }
    }

    if stbi.write_png(job.path, job.width, job.height, 4, raw_data(job.pixels), c.ptrdiff_t(row_bytes)) == 0 {
        log.errorf("screenshot: couldn't write '%s'", job.path)
    }
}
