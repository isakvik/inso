#+build !windows
package inso

import sdl "vendor:sdl3"


Raw_Input_Event_Kind :: enum u8 {
    MOUSE_MOTION,
    MOUSE_POSITION,
    POINTER_ACTIVITY,
    MOUSE_BUTTON,
    KEY,
}

Raw_Input_Event :: struct {
    tsc:      i64,
    kind:     Raw_Input_Event_Kind,
    value:    [2]i32,
    button:   Mouse_Button,
    scancode: sdl.Scancode,
    down:     bool,
}

raw_input_thread_start :: proc() -> bool { return false }
raw_input_thread_registered :: proc() -> bool { return false }
raw_input_thread_drain :: proc() -> []Raw_Input_Event { return nil }
raw_input_thread_set_hotkeys_blocked :: proc(blocked: bool) -> bool { return true }
