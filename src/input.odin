package inso

import "core:log"
import "core:slice"
import imgui "dep:imgui"
import sdl "vendor:sdl3"


Mouse_Button :: enum {
    LEFT,
    RIGHT,
    MIDDLE,
}

Mouse_Buttons :: bit_set[Mouse_Button]

Button_State :: struct {
    is_down, pressed, released: bool,
}

Keyboard_State :: #sparse [sdl.Scancode]bool

Cursor_Ownership :: enum {
    FOLLOW_OS,
    CAPTURED, // note(isak): raw delta input. enables SDL3 relative input mode, cursor hidden
}

Input_Event_Kind :: enum u8 {
    CURSOR_MOVED,
    BUTTON,
    KEY,
    SCROLL,
}

Input_Event :: struct {
    tsc:      i64,
    cursor:   vec2, // note(isak): window px, as of this event
    kind:     Input_Event_Kind,
    down:     bool,
    button:   Mouse_Button,
    scancode: sdl.Scancode,
    scroll:   f32,
}

Input_Intent :: struct {
    capture_cursor:     bool,
    confine_cursor:     bool,
    show_os_cursor:     bool,
    block_hotkeys:      bool,
    enable_text_input:  bool,
    send_to_imgui:      bool,
    cursor_sensitivity: f32,
}

Capture_Blocker :: enum {
    NONE,
    NOT_REQUESTED,
    RAW_INPUT_DISABLED,
    UNFOCUSED,
    ABSOLUTE_DEVICE,
    CURSOR_LEFT_WINDOW,
    CURSOR_OUTSIDE_WINDOW,
    CAPTURE_FAILED,
}

// note(isak): imgui debug text, commented out for now
capture_blocker_names := [Capture_Blocker]string {
    .NONE                  = "captured",
    .NOT_REQUESTED         = "following os (not requested)",
    .RAW_INPUT_DISABLED    = "following os (--disable-raw-input)",
    .UNFOCUSED             = "following os (window unfocused)",
    .ABSOLUTE_DEVICE       = "following os (tablet or other absolute device in use)",
    .CURSOR_LEFT_WINDOW    = "following os (cursor left the window, waiting for it to come back)",
    .CURSOR_OUTSIDE_WINDOW = "following os (cursor outside window)",
    .CAPTURE_FAILED        = "following os (raw input unavailable, see log)",
}

input: struct {
    events:          [dynamic]Input_Event,
    cursor:          vec2,
    cursor_prev:     vec2,
    buttons:         Mouse_Buttons,
    buttons_prev:    Mouse_Buttons,
    buttons_pressed: Mouse_Buttons,
    buttons_released: Mouse_Buttons,
    keys:            Keyboard_State,
    keys_prev:       Keyboard_State,
    keys_pressed:    Keyboard_State,
    keys_released:   Keyboard_State,
    scroll:          f32,
    ownership:       Cursor_Ownership,
    capture_blocker: Capture_Blocker,
}


key_is_down :: proc(code: sdl.Scancode) -> bool {
    return input.keys[code]
}

key_is_pressed :: proc(code: sdl.Scancode) -> bool {
    return input.keys_pressed[code]
}

key_is_released :: proc(code: sdl.Scancode) -> bool {
    return input.keys_released[code]
}

key_mod_ctrl :: proc() -> bool {
    return input.keys[.LCTRL] || input.keys[.RCTRL]
}

key_mod_shift :: proc() -> bool {
    return input.keys[.LSHIFT] || input.keys[.RSHIFT]
}

key_mod_alt :: proc() -> bool {
    return input.keys[.LALT] || input.keys[.RALT]
}

key_mod_super :: proc() -> bool {
    return input.keys[.LGUI] || input.keys[.RGUI]
}

key_state :: proc(code: sdl.Scancode) -> Button_State {
    return { is_down = input.keys[code], pressed = input.keys_pressed[code], released = input.keys_released[code] }
}

mouse_button_state :: proc(button: Mouse_Button) -> Button_State {
    return {
        is_down  = button in input.buttons,
        pressed  = button in input.buttons_pressed,
        released = button in input.buttons_released,
    }
}

button_is_down :: proc(button: Button_State) -> bool {
    return button.is_down
}

input_press_position :: proc(button: Mouse_Button) -> (position: vec2, pressed: bool) {
    #reverse for event in input.events {
        if event.kind == .BUTTON && event.button == button && event.down {
            return event.cursor, true
        }
    }
    return {}, false
}

input_swallow_key :: proc(code: sdl.Scancode) {
    if input.keys[code] {
        input_platform.swallowed_keys[code] = true
    }
    input.keys[code] = false
    input.keys_prev[code] = false
    input.keys_pressed[code] = false
    input.keys_released[code] = false

    write := 0
    for event in input.events {
        if event.kind == .KEY && event.scancode == code do continue
        input.events[write] = event
        write += 1
    }
    resize(&input.events, write)

    io := imgui.GetIO()
    if key := sdl_scancode_to_imgui(code); key != .None {
        imgui.IO_AddKeyEvent(io, key, false)
    }
    imgui.IO_AddKeyEvent(io, .ImGuiMod_Ctrl,  key_mod_ctrl())
    imgui.IO_AddKeyEvent(io, .ImGuiMod_Shift, key_mod_shift())
    imgui.IO_AddKeyEvent(io, .ImGuiMod_Alt,   key_mod_alt())
    imgui.IO_AddKeyEvent(io, .ImGuiMod_Super, key_mod_super())
}


Input_Sample_Kind :: enum u8 {
    RELATIVE_MOTION,
    ABSOLUTE_POSITION,
    BUTTON,
    KEY,
    SCROLL,
    RELEASE_ALL,
}

Input_Sample :: struct {
    tsc:      i64,
    kind:     Input_Sample_Kind,
    value:    vec2,
    button:   Mouse_Button,
    scancode: sdl.Scancode,
    down:     bool,
}

input_platform: struct {
    samples:                [dynamic]Input_Sample,
    raw_input_thread_started: bool,
    hotkeys_blocked:        bool,
    confine_wanted:         bool,
    mouse_grabbed:          bool,
    awaiting_reentry:       bool,
    absolute_device_active: bool,
    frame_absolute_activity_tsc: i64,
    frame_relative_activity_tsc: i64,
    frame_pen_events:       int,
    pen_warp_echo_pending:  bool,
    os_cursor_placed:       bool,
    os_cursor_placed_at:    vec2,
    global_cursor_known:    bool,
    swallowed_keys:         Keyboard_State,
    text_input_active:      bool,
    imgui_active:           bool,
    cursor_sensitivity:     f32,
    clock_anchor_ns:        i64,
    clock_anchor_tsc:       i64,
}

input_init :: proc() {
    sdl.SetHint(sdl.HINT_MOUSE_EMULATE_WARP_WITH_RELATIVE, "0")
    sdl.SetHint(sdl.HINT_MOUSE_RELATIVE_MODE_CENTER, "0")
    sdl.SetHint(sdl.HINT_PEN_MOUSE_EVENTS, "0")

    reserve(&input.events, 1024)
    reserve(&input_platform.samples, 1024)

    _ = sdl.GetMouseState(&input.cursor.x, &input.cursor.y)
    input.cursor_prev = input.cursor
    input_platform.global_cursor_known = sdl.GetCurrentVideoDriver() != "wayland"

    if !app.disable_raw_input {
        input_platform.raw_input_thread_started = raw_input_thread_start()
        when ODIN_OS == .Linux {
            if sdl.GetCurrentVideoDriver() == "x11" {
                x11_install_pointer_kind_hook()
            }
        }
    }
}

input_raw_thread_is_active :: proc() -> bool {
    return input_platform.raw_input_thread_started && raw_input_thread_registered()
}

// note(isak): whichever source can tell a mouse from an absolute device decides which kind moved last.
// sdl's own mouse motion only stands in when there's none
input_platform_tracks_pointer_kind :: proc() -> bool {
    when ODIN_OS == .Linux {
        return input_raw_thread_is_active() || x11_input.xi_opcode != 0
    }
    return input_raw_thread_is_active()
}

input_motion_from_absolute_pointer :: proc(mouse: sdl.MouseID) -> bool {
    when ODIN_OS == .Linux {
        return x11_pointer_is_known_absolute(u32(mouse))
    } else {
        return false
    }
}

input_mouse_from_raw_thread :: proc() -> bool {
    return input.ownership == .CAPTURED && input_raw_thread_is_active()
}

input_pump :: proc(intent: Input_Intent) -> (running: bool) {
    input.cursor_prev = input.cursor
    input.buttons_prev = input.buttons
    input.buttons_pressed = {}
    input.buttons_released = {}
    input.keys_prev = input.keys
    input.keys_pressed = {}
    input.keys_released = {}
    input.scroll = 0
    clear(&input.events)
    clear(&input_platform.samples)
    input_sample_clock_anchor()
    input_platform.confine_wanted = intent.confine_cursor
    input_platform.cursor_sensitivity = intent.cursor_sensitivity if intent.cursor_sensitivity > 0 else 1.0
    input_platform.frame_absolute_activity_tsc = 0
    input_platform.frame_relative_activity_tsc = 0
    input_platform.frame_pen_events = 0

    running = true
    event: sdl.Event
    for sdl.PollEvent(&event) {
        if !input_collect_sdl_event(&event) do running = false
    }

    // note(isak): raw input events come with real timestamps on windows, but linux only has input pump time
    input_collect_raw_thread_events()
    input_update_absolute_device_active()

    if input.ownership == .FOLLOW_OS && input_platform.global_cursor_known && input_platform.frame_pen_events == 0 {
        append(&input_platform.samples, Input_Sample{
            tsc = i64(current_time_tsc()), kind = .ABSOLUTE_POSITION, value = input_global_cursor_in_window(),
        })
    }
    
    when ODIN_OS == .Windows {
        // note(isak): raw input events on windows collect in a different source, so to merge them we need a sort here
        slice.stable_sort_by(input_platform.samples[:], proc(a, b: Input_Sample) -> bool { return a.tsc < b.tsc })
    }
    input_resolve_samples()

    if window.mouse_needs_restore {
        if input.ownership == .FOLLOW_OS && !input_platform.global_cursor_known {
            _ = sdl.GetMouseState(&input.cursor.x, &input.cursor.y)
        }
        window.mouse_needs_restore = false
    }

    input_apply_ownership(intent.capture_cursor)
    when ODIN_OS == .Windows {
        // note(isak): sdl captures WM_POINTER messages, which stops windows from considering it as mouse input. 
        // we just warp the cursor to the os position, same as lazer
        if input_platform.frame_pen_events != 0 && input.ownership == .FOLLOW_OS {
            sdl.WarpMouseInWindow(window.handle, input.cursor.x, input.cursor.y)
            input_platform.pen_warp_echo_pending = true
        }
    }
    input_apply_mouse_grab(intent.confine_cursor || input_mouse_from_raw_thread())
    input_apply_os_cursor(intent.show_os_cursor)
    input_apply_hotkey_blocking(intent.block_hotkeys)
    input_apply_text_input(intent.enable_text_input)

    if intent.send_to_imgui {
        input_send_to_imgui()
    } else if input_platform.imgui_active {
        io := imgui.GetIO()
        imgui.IO_ClearInputKeys(io)
        imgui.IO_ClearInputMouse(io)
    }
    input_platform.imgui_active = intent.send_to_imgui
    return
}

input_sample_clock_anchor :: proc() {
    before := i64(sdl.GetTicksNS())
    input_platform.clock_anchor_tsc = i64(current_time_tsc())
    after := i64(sdl.GetTicksNS())
    input_platform.clock_anchor_ns = (before + after) / 2
}

// note(isak): on windows the raw thread is the source for keys, buttons and absolute positions in every
// state, and for relative motion while captured. it's the only source that sees input tablet drivers tag
// as pen/touch, which sdl discards
input_collect_raw_thread_events :: proc() {
    samples := &input_platform.samples
    mouse_from_raw := input_mouse_from_raw_thread()
    window_origin := input_window_origin()

    for raw in raw_input_thread_drain() {
        switch raw.kind {
        case .KEY:
            append(samples, Input_Sample{ tsc = raw.tsc, kind = .KEY, scancode = raw.scancode, down = raw.down })
        case .MOUSE_MOTION:
            input_note_device_activity(raw.tsc, absolute = false)
            if !mouse_from_raw do continue
            append(samples, Input_Sample{ tsc = raw.tsc, kind = .RELATIVE_MOTION, value = vec2{ f32(raw.value.x), f32(raw.value.y) } })
        case .MOUSE_POSITION:
            input_note_device_activity(raw.tsc, absolute = true)
            append(samples, Input_Sample{ tsc = raw.tsc, kind = .ABSOLUTE_POSITION, value = vec2{ f32(raw.value.x), f32(raw.value.y) } - window_origin })
        case .POINTER_ACTIVITY:
            input_note_device_activity(raw.tsc, absolute = true)
        case .MOUSE_BUTTON:
            append(samples, Input_Sample{ tsc = raw.tsc, kind = .BUTTON, button = raw.button, down = raw.down })
        }
    }
}

// note(isak): imgui replays the resolved stream, so it sees every click and keystroke in order from every
// device, including ones sdl never reports
input_send_to_imgui :: proc() {
    io := imgui.GetIO()
    lctrl, rctrl   := input.keys_prev[.LCTRL],  input.keys_prev[.RCTRL]
    lshift, rshift := input.keys_prev[.LSHIFT], input.keys_prev[.RSHIFT]
    lalt, ralt     := input.keys_prev[.LALT],   input.keys_prev[.RALT]
    lgui, rgui     := input.keys_prev[.LGUI],   input.keys_prev[.RGUI]
    ctrl  := lctrl  || rctrl
    shift := lshift || rshift
    alt   := lalt   || ralt
    super := lgui   || rgui

    for event in input.events {
        #partial switch event.kind {
        case .BUTTON:
            imgui.IO_AddMousePosEvent(io, event.cursor.x, event.cursor.y)
            imgui.IO_AddMouseButtonEvent(io, i32(event.button), event.down)
        case .KEY:
            if key := sdl_scancode_to_imgui(event.scancode); key != .None {
                imgui.IO_AddKeyEvent(io, key, event.down)
            }
            #partial switch event.scancode {
            case .LCTRL:  lctrl  = event.down
            case .RCTRL:  rctrl  = event.down
            case .LSHIFT: lshift = event.down
            case .RSHIFT: rshift = event.down
            case .LALT:   lalt   = event.down
            case .RALT:   ralt   = event.down
            case .LGUI:   lgui   = event.down
            case .RGUI:   rgui   = event.down
            }
            if new_ctrl := lctrl || rctrl; new_ctrl != ctrl {
                ctrl = new_ctrl
                imgui.IO_AddKeyEvent(io, .ImGuiMod_Ctrl, ctrl)
            }
            if new_shift := lshift || rshift; new_shift != shift {
                shift = new_shift
                imgui.IO_AddKeyEvent(io, .ImGuiMod_Shift, shift)
            }
            if new_alt := lalt || ralt; new_alt != alt {
                alt = new_alt
                imgui.IO_AddKeyEvent(io, .ImGuiMod_Alt, alt)
            }
            if new_super := lgui || rgui; new_super != super {
                super = new_super
                imgui.IO_AddKeyEvent(io, .ImGuiMod_Super, super)
            }
        }
    }
    imgui.IO_AddMousePosEvent(io, input.cursor.x, input.cursor.y)
}

input_note_device_activity :: proc(tsc: i64, absolute: bool) {
    if absolute {
        input_platform.frame_absolute_activity_tsc = max(input_platform.frame_absolute_activity_tsc, tsc)
    } else {
        input_platform.frame_relative_activity_tsc = max(input_platform.frame_relative_activity_tsc, tsc)
    }
}

input_update_absolute_device_active :: proc() {
    absolute_tsc := input_platform.frame_absolute_activity_tsc
    relative_tsc := input_platform.frame_relative_activity_tsc
    if absolute_tsc == 0 && relative_tsc == 0 do return
    input_platform.absolute_device_active = absolute_tsc > relative_tsc
}

sdl_timestamp_to_tsc :: proc(timestamp_ns: u64) -> i64 {
    if timestamp_ns == 0 do return input_platform.clock_anchor_tsc
    elapsed_ns := i64(timestamp_ns) - input_platform.clock_anchor_ns
    return input_platform.clock_anchor_tsc + i64(i128(elapsed_ns) * i128(_rdtsc_frequency) / 1_000_000_000)
}

input_sdl_event_tsc :: proc(event: ^sdl.Event) -> i64 {
    when ODIN_OS == .Windows {
        return sdl_timestamp_to_tsc(event.common.timestamp)
    } else {
        // note(isak): linux stamps sdl events with the pump time, like lazer. sdl's x11 stamps keys and buttons with
        // pump time anyway and relative motion with the server's ms clock read as ns, and its wayland stamps drift
        // (offset fixed at the first event, only ever lowered, MONOTONIC against MONOTONIC_RAW).
        // sdl's queue is in arrival order already
        return input_platform.clock_anchor_tsc
    }
}

// note(isak): sdl reports our own pen warp as mouse motion. its stamp is newer than the next pen reports' (those use
// the ~16ms windows message clock), so as a sample it would sort last and drag the cursor back
input_consume_pen_warp_echo :: proc(position: vec2) -> bool {
    if !input_platform.pen_warp_echo_pending || position != input.cursor do return false
    input_platform.pen_warp_echo_pending = false
    return true
}

input_collect_sdl_event :: proc(event: ^sdl.Event) -> (running: bool) {
    io := imgui.GetIO()
    tsc := input_sdl_event_tsc(event)
    samples := &input_platform.samples

    #partial switch event.type {
    case .MOUSE_MOTION:
        touch := event.motion.which == sdl.TOUCH_MOUSEID
        if !touch && input_consume_pen_warp_echo({ event.motion.x, event.motion.y }) do break

        if touch {
            input_note_device_activity(tsc, absolute = true)
        } else if !input_platform_tracks_pointer_kind() {
            // note(isak): an absolute pointer device (OTD uinput on wayland) can't be told apart from a mouse here
            input_note_device_activity(tsc, absolute = false)
        }

        switch {
        case input.ownership == .FOLLOW_OS || touch:
            append(samples, Input_Sample{ tsc = tsc, kind = .ABSOLUTE_POSITION, value = { event.motion.x, event.motion.y } })
        case input_motion_from_absolute_pointer(event.motion.which):
        case !input_platform.raw_input_thread_started:
            append(samples, Input_Sample{ tsc = tsc, kind = .RELATIVE_MOTION, value = { event.motion.xrel, event.motion.yrel } })
        }

    case .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP:
        button, known := sdl_mouse_button(event.button.button)
        if !known do break
        if event.button.which == sdl.TOUCH_MOUSEID || !input_raw_thread_is_active() {
            append(samples, Input_Sample{ tsc = tsc, kind = .BUTTON, button = button, down = event.button.down })
        }

    case .MOUSE_WHEEL:
        append(samples, Input_Sample{ tsc = tsc, kind = .SCROLL, value = { event.wheel.x, event.wheel.y } })
        imgui.IO_AddMouseWheelEvent(io, event.wheel.x, event.wheel.y)

    case .PEN_MOTION:
        input_platform.frame_pen_events += 1
        input_note_device_activity(tsc, absolute = true)
        append(samples, Input_Sample{ tsc = tsc, kind = .ABSOLUTE_POSITION, value = { event.pmotion.x, event.pmotion.y } })

    case .PEN_DOWN, .PEN_UP:
        input_platform.frame_pen_events += 1
        input_note_device_activity(tsc, absolute = true)
        append(samples, Input_Sample{ tsc = tsc, kind = .ABSOLUTE_POSITION, value = { event.ptouch.x, event.ptouch.y } })
        append(samples, Input_Sample{ tsc = tsc, kind = .BUTTON, button = .LEFT, down = event.ptouch.down })

    case .PEN_BUTTON_DOWN, .PEN_BUTTON_UP:
        button: Mouse_Button
        switch event.pbutton.button {
        case 1:  button = .RIGHT
        case 2:  button = .MIDDLE
        case:    return true
        }
        append(samples, Input_Sample{ tsc = tsc, kind = .BUTTON, button = button, down = event.pbutton.down })

    case .KEY_DOWN, .KEY_UP:
        if !input_raw_thread_is_active() && !event.key.repeat {
            append(samples, Input_Sample{ tsc = tsc, kind = .KEY, scancode = event.key.scancode, down = event.key.down })
        }

    case .TEXT_INPUT:
        imgui.IO_AddInputCharactersUTF8(io, event.text.text)

    case .WINDOW_RESIZED:
        window_on_resize(max(event.window.data1, 1), max(event.window.data2, 1))
        texture_slot_lookup_rebuild()
        if input.ownership == .CAPTURED do input.cursor = input_clamp_to_window(input.cursor)

    case .WINDOW_PIXEL_SIZE_CHANGED:
        window.pixel_density = sdl.GetWindowPixelDensity(window.handle)

    case .WINDOW_FOCUS_GAINED:
        window.focused = true
        imgui.IO_AddFocusEvent(io, true)

    case .WINDOW_FOCUS_LOST:
        window.focused = false
        append(samples, Input_Sample{ tsc = tsc, kind = .RELEASE_ALL })
        imgui.IO_AddFocusEvent(io, false)

    case .WINDOW_MOUSE_ENTER:
        window.mouse_inside = true
    case .WINDOW_MOUSE_LEAVE:
        window.mouse_inside = false

    case .WINDOW_MINIMIZED:
        window.minimized = true
    case .WINDOW_RESTORED:
        window.minimized = false

    case .QUIT:
        return false
    }
    return true
}

input_resolve_samples :: proc() {
    for sample in input_platform.samples {
        switch sample.kind {
        case .RELATIVE_MOTION:
            prev := input.cursor
            input.cursor += sample.value * input_platform.cursor_sensitivity
            if input_platform.confine_wanted do input.cursor = input_clamp_to_window(input.cursor)
            if input.cursor != prev do input_emit_cursor_moved(sample.tsc)

        case .ABSOLUTE_POSITION:
            position := input_clamp_to_window(sample.value) if input_platform.confine_wanted else sample.value
            if position == input.cursor do continue
            input.cursor = position
            input_emit_cursor_moved(sample.tsc)

        case .BUTTON:
            if (sample.button in input.buttons) == sample.down do continue
            if sample.down {
                input.buttons += {sample.button}
                input.buttons_pressed += {sample.button}
            } else {
                input.buttons -= {sample.button}
                input.buttons_released += {sample.button}
            }
            append(&input.events, Input_Event{ tsc = sample.tsc, cursor = input.cursor, kind = .BUTTON, button = sample.button, down = sample.down })

        case .KEY:
            if sample.down {
                input_platform.swallowed_keys[sample.scancode] = false
            } else if input_platform.swallowed_keys[sample.scancode] {
                input_platform.swallowed_keys[sample.scancode] = false
                continue
            }
            if input.keys[sample.scancode] == sample.down do continue
            input.keys[sample.scancode] = sample.down
            if sample.down do input.keys_pressed[sample.scancode] = true
            else do input.keys_released[sample.scancode] = true
            append(&input.events, Input_Event{ tsc = sample.tsc, cursor = input.cursor, kind = .KEY, scancode = sample.scancode, down = sample.down })

        case .SCROLL:
            input.scroll += sample.value.y
            append(&input.events, Input_Event{ tsc = sample.tsc, cursor = input.cursor, kind = .SCROLL, scroll = sample.value.y })

        case .RELEASE_ALL:
            input_platform.swallowed_keys = {}
            for button in input.buttons {
                append(&input.events, Input_Event{ tsc = sample.tsc, cursor = input.cursor, kind = .BUTTON, button = button })
            }
            input.buttons_released += input.buttons
            input.buttons = {}
            for down, code in input.keys {
                if !down do continue
                append(&input.events, Input_Event{ tsc = sample.tsc, cursor = input.cursor, kind = .KEY, scancode = code })
                input.keys[code] = false
                input.keys_released[code] = true
            }
        }
    }
}

input_emit_cursor_moved :: proc(tsc: i64) {
    if n := len(input.events); n > 0 && input.events[n - 1].kind == .CURSOR_MOVED {
        if input.events[n - 1].cursor == input.cursor do return
        if input.events[n - 1].tsc == tsc {
            input.events[n - 1].cursor = input.cursor
            return
        }
    }
    append(&input.events, Input_Event{ tsc = tsc, cursor = input.cursor, kind = .CURSOR_MOVED })
}

input_clamp_to_window :: proc(position: vec2) -> vec2 {
    return {
        clamp(position.x, 0, max(window.rect.w - 1, 0)),
        clamp(position.y, 0, max(window.rect.h - 1, 0)),
    }
}

input_window_origin :: proc() -> vec2 {
    window_x, window_y: i32
    sdl.GetWindowPosition(window.handle, &window_x, &window_y)
    return { f32(window_x), f32(window_y) }
}

input_global_cursor_in_window :: proc() -> vec2 {
    global: vec2
    _ = sdl.GetGlobalMouseState(&global.x, &global.y)
    return global - input_window_origin()
}

input_point_inside_window :: proc(point: vec2) -> bool {
    return point.x >= 0 && point.y >= 0 && point.x < window.rect.w && point.y < window.rect.h
}

input_os_cursor_inside_window :: proc() -> bool {
    if input_platform.global_cursor_known do return input_point_inside_window(input_global_cursor_in_window())
    return window.mouse_inside
}

input_capture_blocker :: proc(capture_wanted: bool) -> Capture_Blocker{
    if input_platform.awaiting_reentry && !input_os_cursor_inside_window() {
        input_platform.awaiting_reentry = false
    }

    switch {
    case !capture_wanted:                   return .NOT_REQUESTED
    case app.disable_raw_input:             return .RAW_INPUT_DISABLED
    case !window.focused:                   return .UNFOCUSED
    case input_platform.raw_input_thread_started && !raw_input_thread_registered(): return .CAPTURE_FAILED
    case input_platform.absolute_device_active: return .ABSOLUTE_DEVICE
    case input_platform.awaiting_reentry:   return .CURSOR_LEFT_WINDOW
    case !input_os_cursor_inside_window():  return .CURSOR_OUTSIDE_WINDOW
    }
    return .NONE
}

// note(isak): unconfined capture hands the cursor to the os where it crosses the window edge, and only takes it
// back once the os cursor has been outside, so the boundary pixel can't flip ownership every frame
input_apply_ownership :: proc(capture_wanted: bool) {
    if input.ownership == .CAPTURED && !input_platform.confine_wanted && !input_platform.absolute_device_active &&
       !input_point_inside_window(input.cursor) {
        input.cursor = input_clamp_to_window(input.cursor)
        input_platform.awaiting_reentry = true
    }
    blocker := input_capture_blocker(capture_wanted)

    switch input.ownership {
    case .FOLLOW_OS:
        if blocker != .NONE do break
        if input_capture_begin() {
            input.ownership = .CAPTURED
        } else {
            blocker = .CAPTURE_FAILED
            if input.capture_blocker != .CAPTURE_FAILED && !input_platform.raw_input_thread_started {
                log.errorf("sdl refused relative mouse mode: %s", sdl.GetError())
            }
        }
    case .CAPTURED:
        if blocker == .NONE do break
        input_capture_end(place_os_cursor = blocker != .ABSOLUTE_DEVICE)
        input.ownership = .FOLLOW_OS
    }

    if blocker != input.capture_blocker {
        input.capture_blocker = blocker
    }
}

// note(isak): windows can't use sdl's relative mode: every toggle tears down and rebuilds sdl's raw thread
// synchronously on the main thread and causes a spike on mouse exit/reenter, which is annoying
input_capture_begin :: proc() -> bool {
    if input_platform.raw_input_thread_started do return raw_input_thread_registered()
    return sdl.SetWindowRelativeMouseMode(window.handle, true)
}

input_capture_end :: proc(place_os_cursor: bool) {
    if !input_platform.raw_input_thread_started {
        _ = sdl.SetWindowRelativeMouseMode(window.handle, false)
    }
    if place_os_cursor {
        sdl.WarpMouseInWindow(window.handle, input.cursor.x, input.cursor.y)
    }
}

input_apply_mouse_grab :: proc(grabbed: bool) {
    if input_platform.mouse_grabbed == grabbed do return
    if sdl.SetWindowMouseGrab(window.handle, grabbed) {
        input_platform.mouse_grabbed = grabbed
    }
}

// note(isak): warps don't generate raw input, so placing the visible cursor never feeds back into the deltas
input_apply_os_cursor :: proc(show: bool) {
    visible := show && (input.ownership == .FOLLOW_OS || input_platform.raw_input_thread_started)
    input_apply_os_cursor_visibility(visible)

    if !visible || input.ownership != .CAPTURED {
        input_platform.os_cursor_placed = false
        return
    }
    if !input_platform.os_cursor_placed || input_platform.os_cursor_placed_at != input.cursor {
        sdl.WarpMouseInWindow(window.handle, input.cursor.x, input.cursor.y)
        input_platform.os_cursor_placed = true
        input_platform.os_cursor_placed_at = input.cursor
    }
}

input_apply_os_cursor_visibility :: proc(visible: bool) {
    if visible && window.cursor_hidden {
        if sdl.ShowCursor() do window.cursor_hidden = false
    } else if !visible && !window.cursor_hidden {
        if sdl.HideCursor() do window.cursor_hidden = true
    }
}

input_apply_hotkey_blocking :: proc(blocked: bool) {
    if !input_platform.raw_input_thread_started || input_platform.hotkeys_blocked == blocked do return
    if raw_input_thread_set_hotkeys_blocked(blocked) {
        input_platform.hotkeys_blocked = blocked
    }
}

input_apply_text_input :: proc(enabled: bool) {
    if input_platform.text_input_active == enabled do return
    ok := sdl.StartTextInput(window.handle) if enabled else sdl.StopTextInput(window.handle)
    if ok {
        input_platform.text_input_active = enabled
    }
}

sdl_mouse_button :: proc(button: u8) -> (Mouse_Button, bool) {
    switch button {
    case sdl.BUTTON_LEFT:   return .LEFT, true
    case sdl.BUTTON_RIGHT:  return .RIGHT, true
    case sdl.BUTTON_MIDDLE: return .MIDDLE, true
    }
    return {}, false
}
