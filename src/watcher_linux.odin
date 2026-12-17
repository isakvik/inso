#+build linux
package inso

import "core:log"
import "core:os"
import "core:strings"
import "core:sys/linux"

INOTIFY_BUF_SIZE :: 4096

Directory_Watch :: struct {
    initialized: bool,
    recursive: bool,
    inotify_fd: linux.Fd,
    buf: [INOTIFY_BUF_SIZE]u8,
    buf_len: int,
    buf_offset: int,
    path: string,
}

directory_watch_init :: proc(watch: ^Directory_Watch, path: string, recursive := true) {
    watch^ = Directory_Watch{ path = path, recursive = recursive }

    fd, err := linux.inotify_init1({ .NONBLOCK })
    if err != .NONE {
        log.error("inotify_init1 failed:", err)
        return
    }

    watch.inotify_fd = fd
    if !_directory_watch_add(watch, path) {
        linux.close(fd)
        return
    }
    watch.initialized = true
}

directory_watch_close :: proc(watch: ^Directory_Watch) {
    if !watch.initialized do return
    linux.close(watch.inotify_fd)
    watch.initialized = false
}

directory_watch_poll :: proc(watch: ^Directory_Watch) {
    if !watch.initialized do return
    n, err := linux.read(watch.inotify_fd, watch.buf[:])
    watch.buf_offset = 0
    watch.buf_len    = n if err == .NONE else 0
}

directory_watch_next_file :: proc(watch: ^Directory_Watch) -> (filename: string, ok: bool) {
    event_base_size :: size_of(linux.Inotify_Event)
    for watch.buf_offset + event_base_size <= watch.buf_len {
        ev := (^linux.Inotify_Event)(rawptr(&watch.buf[watch.buf_offset]))
        watch.buf_offset += event_base_size + int(ev.len)

        directory_appeared := .ISDIR in ev.mask && ev.mask & { .CREATE, .MOVED_TO } != {}
        if directory_appeared && watch.recursive do _directory_watch_add(watch, watch.path)

        if ev.len > 0 {
            name_ptr := rawptr(uintptr(rawptr(ev)) + size_of(linux.Inotify_Event))
            return string(cstring(name_ptr)), true
        }
    }
    return "", false
}

// note(isak): inotify only watches a single directory, so every subdirectory needs its own watch. adding one that's
// already there does nothing, which makes this safe to rerun from the top whenever a new directory shows up
_directory_watch_add :: proc(watch: ^Directory_Watch, path: string) -> (ok: bool) {
    path_cstr := strings.clone_to_cstring(path, context.temp_allocator)
    _, watch_err := linux.inotify_add_watch(watch.inotify_fd, path_cstr,
        { .CLOSE_WRITE, .MOVED_TO, .MOVED_FROM, .CREATE, .DELETE })
    if watch_err != .NONE {
        log.error("inotify_add_watch failed:", path, watch_err)
        return false
    }
    if !watch.recursive do return true

    dir_handle, open_err := os.open(path)
    if open_err != nil do return true
    files, _ := os.read_dir(dir_handle, -1, context.temp_allocator)
    os.close(dir_handle)

    for file in files {
        if file.type != .Directory do continue
        _directory_watch_add(watch, strings.concatenate({path, "/", file.name}, context.temp_allocator))
    }
    return true
}
