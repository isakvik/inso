package inso

import "base:intrinsics"
import "core:c"
import "core:log"
import "core:mem"
import os "core:os"
import "core:strings"
import "core:path/filepath"

import sdl "vendor:sdl3"

Map_Reference :: struct {
    folder_path:  string,
    osu_filename: string, // note(isak): which .osu file to load within the folder
    hash: u64,
    external: bool, // note(isak): kept on folder rediscover
}

Skin_Reference :: struct {
    folder_path: string,
    external: bool, // note(isak): kept on folder rediscover
}

app: struct {
    base_dir: string,
    logger: log.Logger,

    disable_raw_input: bool,

    debug_display_frame_graph:      bool,
    debug_display_frame_profiler:   bool,
    debug_display_memory_profiler:  bool,
    debug_display_fontatlas:        bool, // todo(isak): never written to
    debug_display_slider_bounds:    bool,
    debug_display_textures:         bool,
    debug_display_playfield_cursor: bool,

    debug_log_lua_gc: bool,

    map_references:      [dynamic]Map_Reference,
    map_reference_names: [dynamic]cstring, // note(isak): parallel for imgui

    external_map_open: bool,

    // note(isak): completed/path are written from sdl's dialog0 thread, read on the main
    // thread via file_dialog_poll. everything else is main-thread only
    file_open_dialog: struct {
        is_open: bool,
        purpose: File_Dialog_Purpose,
        restore_mode: Window_Mode,
        completed: bool,
        path_len: int,
        path_buffer: [4096]u8,
    },

    skin_references:      [dynamic]Skin_Reference,
    skin_reference_names: [dynamic]cstring, // note(isak): parallel for imgui

    custom_mods: [dynamic]Custom_Mod,
    custom_mods_watch: Directory_Watch,
    
    ui_enabled: bool,
    ui_wants_mouse: bool,
    ui_wants_keyboard: bool,
    ui_wants_text_input: bool,
    map_dropdown: Imgui_Dropdown,
    skin_dropdown: Imgui_Dropdown,
    audio_device_dropdown: Imgui_Dropdown,
    audio_device_names: [dynamic]cstring, // note(isak): parallel for imgui
    audio_device_row: map[Audio_Device]int, // note(isak): enumerated device index -> dropdown row
    offset_window_open: bool,
    mods_window_open: bool,

}

app_init :: proc() {
    err: os.Error
    app.base_dir, err = os.get_working_directory(context.allocator)
    if err != os.General_Error.None {
        log.panic("couldn't fetch working directory:", err)
    }

    if "build" == filepath.base(app.base_dir) {
        app.base_dir = filepath.dir(app.base_dir)
        os.set_working_directory(app.base_dir)
    }

    app.logger = logging_create_logger()
    crash_stats_init()
}

app_cleanup :: proc() {
    crash_stats_cleanup()
    logging_destroy_logger(app.logger)
}

//////////////////////////////////////////////////////
// note(isak): io api

file_size :: proc(path: string) -> (result: i64, err: os.Error) {
    f := os.open(path) or_return
	defer os.close(f)
	return os.file_size(f)
}

read_entire_file :: proc(path: string, allocator := context.allocator) -> (result: []u8, err: os.Error) {
    expected_size, size_err := file_size(path)
    if size_err != os.General_Error.None {
        return os.read_entire_file(path, allocator)
    }

    retries := 1
    if expected_size > 0 {
        retries = 8
    }

    for attempt in 0..<retries {
        result, err = os.read_entire_file(path, allocator)
        if err != os.General_Error.None {
            return result, err
        }
        if len(result) > 0 || expected_size == 0 {
            return result, err
        }
        if attempt + 1 < retries {
            sdl.Delay(1)
        }
    }
    return result, err
}

read_entire_file_to_string :: proc(path: string, allocator := context.allocator) -> (string, os.Error) {
    data, err := read_entire_file(path, allocator)
    return string(data), err
}

read_entire_file_to_cstring :: proc(path: string, allocator := context.allocator) -> (cstring, int, os.Error) {
    data, err := read_entire_file(path, allocator)
    if err != os.General_Error.None {
        return nil, 0, err
    }
    terminated := make([]u8, len(data) + 1, allocator)
    copy(terminated, data)
    return cstring(raw_data(terminated)), len(data), err
}


//////////////////////////////////////////////////////
// note(isak): io dialog (async sdl dialogs)

File_Dialog_Purpose :: enum {
    OSU_MAP,
    SKIN_FOLDER,
}

// note(isak): sdl requires the filter list to stay valid until the dialog callback runs
osu_file_dialog_filters := [?]sdl.DialogFileFilter {
    { name = ".osu Files", pattern = "osu" },
    { name = "All Files",  pattern = "*" },
}

file_dialog_open_osu :: proc() {
    if _file_dialog_begin(.OSU_MAP) {
        sdl.ShowOpenFileDialog(_file_dialog_done_proc, nil, window.handle,
            raw_data(osu_file_dialog_filters[:]), i32(len(osu_file_dialog_filters)),
            nil, false)
    }
}

file_dialog_open_skin_folder :: proc() {
    if _file_dialog_begin(.SKIN_FOLDER) {
        when ODIN_OS == .Windows {
            win32_folder_dialog_show()
        } else {
            sdl.ShowOpenFolderDialog(_file_dialog_done_proc, nil, window.handle, nil, false)
        }
    }
}

_file_dialog_begin :: proc(purpose: File_Dialog_Purpose) -> bool {
    if app.file_open_dialog.is_open do return false
    app.file_open_dialog.is_open = true
    app.file_open_dialog.purpose = purpose

    app.file_open_dialog.restore_mode = window.mode
    if window.mode == .EXCLUSIVE_FULLSCREEN {
        window_set_mode(.BORDERLESS_FULLSCREEN)
    }
    return true
}

// note(isak): runs on sdl's dialog thread on windows
_file_dialog_done_proc :: proc "c" (userdata: rawptr, filelist: [^]cstring, filter: c.int) {
    path_len := 0
    if filelist != nil && filelist[0] != nil {
        path := ([^]u8)(filelist[0])
        for path_len < len(app.file_open_dialog.path_buffer) && path[path_len] != 0 {
            app.file_open_dialog.path_buffer[path_len] = path[path_len]
            path_len += 1
        }
    }
    app.file_open_dialog.path_len = path_len
    intrinsics.atomic_store_explicit(&app.file_open_dialog.completed, true, .Release)
}

file_dialog_poll :: proc() {
    if !intrinsics.atomic_load_explicit(&app.file_open_dialog.completed, .Acquire) do return
    app.file_open_dialog.completed = false
    app.file_open_dialog.is_open = false

    if app.file_open_dialog.path_len > 0 {
        // todo(isak): @leak, but pretty small
        path := strings.clone(string(app.file_open_dialog.path_buffer[:app.file_open_dialog.path_len]),
            memory.allocators[.GLOBAL])
        switch app.file_open_dialog.purpose {
        case .OSU_MAP:     open_external_map(path)
        case .SKIN_FOLDER: open_external_skin(path)
        }
    }
    if window.mode != app.file_open_dialog.restore_mode {
        window_set_mode(app.file_open_dialog.restore_mode)
    }
}
