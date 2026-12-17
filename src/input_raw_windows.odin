#+build windows
package inso

import "base:intrinsics"
import "core:log"
import "core:sync"
import "core:sys/windows"
import sdl "vendor:sdl3"


Raw_Input_Event_Kind :: enum u8 {
    MOUSE_MOTION,
    MOUSE_POSITION,   // note(isak): desktop px, from absolute devices
    POINTER_ACTIVITY, // note(isak): a relative report windows synthesized from pen/touch: an absolute device moved, but the delta is meaningless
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

RAW_INPUT_EVENT_CAPACITY :: 4096
RAW_INPUT_READ_BUFFER_U64S :: 8192

USB_8KHZ_INTERVAL_US :: 125

// note(isak): windows tags mouse input it synthesizes from pen and touch, and some tablet drivers tag their
// absolute output the same way. sdl drops tagged input entirely, so this thread is the only place it's seen
MOUSE_SYNTHESIZED_SIGNATURE_MASK :: 0xFFFFFF00
MOUSE_SYNTHESIZED_SIGNATURE      :: 0xFF515700

MOUSE_RAW_COORDINATES :: 0x40

raw_input_thread: struct {
    mutex:          sync.Mutex,
    buffers:        [2][RAW_INPUT_EVENT_CAPACITY]Raw_Input_Event,
    write_buffer:   int,
    write_count:    int,
    dropped_events: int,

    failure_error:  u32,     // note(isak): atomic
    raw_window:     uintptr, // note(isak): atomic, set once by the thread

    // note(isak): thread-local from here on
    read_buffer:    [RAW_INPUT_READ_BUFFER_U64S]u64, // note(isak): GetRawInputBuffer wants 8-byte alignment
    last_poll_tsc:  i64,
}

raw_input_thread_start :: proc() -> bool {
    thread := windows.CreateThread(nil, 0, _raw_input_thread_proc, nil, 0, nil)
    if thread == nil {
        log.errorf("creating the raw input thread failed! win32 error: %d", windows.GetLastError())
        return false
    }
    windows.SetThreadPriority(thread, windows.THREAD_PRIORITY_TIME_CRITICAL)
    return true
}

raw_input_thread_registered :: proc() -> bool {
    return intrinsics.atomic_load_explicit(&raw_input_thread.raw_window, .Acquire) != 0
}

raw_input_thread_drain :: proc() -> []Raw_Input_Event {
    if err := intrinsics.atomic_exchange_explicit(&raw_input_thread.failure_error, 0, .Relaxed); err != 0 {
        log.errorf("raw input thread failed, falling back to sdl input! win32 error: %d", err)
    }

    sync.mutex_lock(&raw_input_thread.mutex)
    read_buffer := raw_input_thread.write_buffer
    count := raw_input_thread.write_count
    dropped := raw_input_thread.dropped_events
    raw_input_thread.write_buffer = 1 - read_buffer
    raw_input_thread.write_count = 0
    raw_input_thread.dropped_events = 0
    sync.mutex_unlock(&raw_input_thread.mutex)

    if dropped > 0 {
        log.warnf("raw input queue overflowed, %d events dropped", dropped)
    }
    return raw_input_thread.buffers[read_buffer][:count]
}

// note(isak): re-registering replaces the keyboard registration in place, so no keystrokes fall through.
// returns false until the thread's window exists
raw_input_thread_set_hotkeys_blocked :: proc(blocked: bool) -> bool {
    hwnd := windows.HWND(intrinsics.atomic_load_explicit(&raw_input_thread.raw_window, .Acquire))
    if hwnd == nil do return false

    device := _raw_keyboard_device(hwnd, blocked)
    if windows.RegisterRawInputDevices(&device, 1, size_of(windows.RAWINPUTDEVICE)) == windows.FALSE {
        log.errorf("re-registering raw keyboard input failed! win32 error: %d", windows.GetLastError())
        return false
    }
    return true
}

// note(isak): no INPUTSINK on either device: win32 only delivers while we're foreground, and focus loss
// releases whatever is held
_raw_keyboard_device :: proc "contextless" (hwnd: windows.HWND, hotkeys_blocked: bool) -> windows.RAWINPUTDEVICE {
    return {
        usUsagePage = windows.HID_USAGE_PAGE_GENERIC,
        usUsage     = windows.HID_USAGE_GENERIC_KEYBOARD,
        dwFlags     = windows.RIDEV_NOHOTKEYS if hotkeys_blocked else 0,
        hwndTarget  = hwnd,
    }
}

_raw_mouse_device :: proc "contextless" (hwnd: windows.HWND) -> windows.RAWINPUTDEVICE {
    return {
        usUsagePage = windows.HID_USAGE_PAGE_GENERIC,
        usUsage     = windows.HID_USAGE_GENERIC_MOUSE,
        hwndTarget  = hwnd,
    }
}

_raw_input_thread_proc :: proc "system" (param: rawptr) -> windows.DWORD {
    class_name := windows.LPCWSTR(windows.L("inso_raw_input"))

    wc: windows.WNDCLASSW
    wc.lpfnWndProc = _raw_input_thread_wndproc
    wc.hInstance = windows.HINSTANCE(windows.GetModuleHandleW(nil))
    wc.lpszClassName = class_name
    if windows.RegisterClassW(&wc) == 0 {
        intrinsics.atomic_store_explicit(&raw_input_thread.failure_error, windows.GetLastError(), .Relaxed)
        return 1
    }

    hwnd := windows.CreateWindowExW(0, class_name, nil, 0, 0, 0, 0, 0, windows.HWND_MESSAGE, nil, wc.hInstance, nil)
    if hwnd == nil {
        intrinsics.atomic_store_explicit(&raw_input_thread.failure_error, windows.GetLastError(), .Relaxed)
        return 1
    }

    devices := [2]windows.RAWINPUTDEVICE { _raw_mouse_device(hwnd), _raw_keyboard_device(hwnd, hotkeys_blocked = false) }
    if windows.RegisterRawInputDevices(&devices[0], len(devices), size_of(windows.RAWINPUTDEVICE)) == windows.FALSE {
        intrinsics.atomic_store_explicit(&raw_input_thread.failure_error, windows.GetLastError(), .Relaxed)
        return 1
    }
    intrinsics.atomic_store_explicit(&raw_input_thread.raw_window, uintptr(hwnd), .Release)

    usb_8khz_interval := _qpc_frequency() * USB_8KHZ_INTERVAL_US / 1_000_000
    raw_input_thread.last_poll_tsc = _qpc_now()

    for {
        idle_begin := _qpc_now()
        if windows.MsgWaitForMultipleObjects(0, nil, windows.FALSE, windows.INFINITE, windows.QS_RAWINPUT) != windows.WAIT_OBJECT_0 {
            intrinsics.atomic_store_explicit(&raw_input_thread.raw_window, 0, .Release)
            intrinsics.atomic_store_explicit(&raw_input_thread.failure_error, windows.GetLastError(), .Relaxed)
            return 1
        }
        idle_end := _qpc_now()
        _ = windows.GetQueueStatus(windows.QS_RAWINPUT)

        // note(isak): a wake within one 8khz report of the last read is the same burst, so its stamps spread
        // back to that read instead of from the wake
        poll_start := idle_end
        if idle_end - idle_begin < usb_8khz_interval {
            poll_start = raw_input_thread.last_poll_tsc
        }
        _raw_input_clear_hidden_queue_entries()
        _raw_input_read_and_queue(poll_start)
    }
}

_raw_input_thread_wndproc :: proc "system" (
    hwnd: windows.HWND, msg: windows.UINT, wparam: windows.WPARAM, lparam: windows.LPARAM,
) -> windows.LRESULT {
    return windows.DefWindowProcW(hwnd, msg, wparam, lparam)
}

_qpc_now :: proc "contextless" () -> (result: i64) {
    windows.QueryPerformanceCounter(cast(^windows.LARGE_INTEGER)&result)
    return
}

_qpc_frequency :: proc "contextless" () -> (result: i64) {
    windows.QueryPerformanceFrequency(cast(^windows.LARGE_INTEGER)&result)
    return
}

// note(isak): windows writes some internal bookkeeping messages to this thread's input queue in addition to
// raw input messages. GetRawInputBuffer doesn't read these at all, and so the queue gradually fills until we
// start dropping input packets from the queue. PeekMessage/GetMessage processes these packets internally
_raw_input_clear_hidden_queue_entries :: proc "contextless" () {
    msg: windows.MSG
    for windows.PeekMessageW(&msg, nil, 0, windows.WM_INPUT - 1, windows.PM_REMOVE) {
        windows.DispatchMessageW(&msg)
    }
}

// note(isak): sdl's WIN_PollRawInput, so stamps match sdl's
_raw_input_read_and_queue :: proc "contextless" (poll_start: i64) {
    buffer := &raw_input_thread.read_buffer
    read_bytes: int
    poll_finish := poll_start

    for {
        size := windows.UINT(size_of(buffer^) - read_bytes)
        if size < size_of(windows.RAWINPUT) do break
        count := windows.GetRawInputBuffer(cast(windows.PRAWINPUT)(uintptr(&buffer[0]) + uintptr(read_bytes)), &size, size_of(windows.RAWINPUTHEADER))
        poll_finish = _qpc_now()
        if count == 0 || count == ~windows.UINT(0) do break

        entry := cast(^windows.RAWINPUT)(uintptr(&buffer[0]) + uintptr(read_bytes))
        for _ in 0..<count {
            entry = windows.NEXTRAWINPUTBLOCK(entry)
        }
        read_bytes = int(uintptr(entry) - uintptr(&buffer[0]))
    }
    raw_input_thread.last_poll_tsc = poll_finish

    end := uintptr(&buffer[0]) + uintptr(read_bytes)
    mouse_total: i64
    for entry := cast(^windows.RAWINPUT)&buffer[0]; uintptr(entry) < end; entry = windows.NEXTRAWINPUTBLOCK(entry) {
        if entry.header.dwType == windows.RIM_TYPEMOUSE do mouse_total += 1
    }

    sync.mutex_lock(&raw_input_thread.mutex)
    mouse_index: i64
    for entry := cast(^windows.RAWINPUT)&buffer[0]; uintptr(entry) < end; entry = windows.NEXTRAWINPUTBLOCK(entry) {
        switch entry.header.dwType {
        case windows.RIM_TYPEMOUSE:
            mouse_index += 1
            tsc := poll_finish - (poll_finish - poll_start) * (mouse_total - mouse_index) / mouse_total
            _raw_input_queue_mouse(&entry.data.mouse, tsc)
        case windows.RIM_TYPEKEYBOARD:
            _raw_input_queue_key(&entry.data.keyboard, poll_finish)
        }
    }
    sync.mutex_unlock(&raw_input_thread.mutex)
}

_raw_input_queue_mouse :: proc "contextless" (mouse: ^windows.RAWMOUSE, tsc: i64) {
    synthesized := mouse.ulExtraInformation & MOUSE_SYNTHESIZED_SIGNATURE_MASK == MOUSE_SYNTHESIZED_SIGNATURE

    if mouse.lLastX != 0 || mouse.lLastY != 0 {
        switch {
        case mouse.usFlags & windows.MOUSE_MOVE_ABSOLUTE != 0:
            _raw_input_queue(Raw_Input_Event { tsc = tsc, kind = .MOUSE_POSITION, value = _raw_absolute_to_desktop(mouse) })
        case synthesized:
            _raw_input_queue(Raw_Input_Event { tsc = tsc, kind = .POINTER_ACTIVITY })
        case:
            _raw_input_queue(Raw_Input_Event { tsc = tsc, kind = .MOUSE_MOTION, value = { mouse.lLastX, mouse.lLastY } })
        }
    }

    TRANSITIONS :: [?]struct { flag: windows.USHORT, button: Mouse_Button, down: bool } {
        { windows.RI_MOUSE_LEFT_BUTTON_DOWN,   .LEFT,   true  },
        { windows.RI_MOUSE_LEFT_BUTTON_UP,     .LEFT,   false },
        { windows.RI_MOUSE_RIGHT_BUTTON_DOWN,  .RIGHT,  true  },
        { windows.RI_MOUSE_RIGHT_BUTTON_UP,    .RIGHT,  false },
        { windows.RI_MOUSE_MIDDLE_BUTTON_DOWN, .MIDDLE, true  },
        { windows.RI_MOUSE_MIDDLE_BUTTON_UP,   .MIDDLE, false },
    }
    for transition in TRANSITIONS {
        if mouse.usButtonFlags & transition.flag == 0 do continue
        _raw_input_queue(Raw_Input_Event { tsc = tsc, kind = .MOUSE_BUTTON, button = transition.button, down = transition.down })
    }
}

_raw_absolute_to_desktop :: proc "contextless" (mouse: ^windows.RAWMOUSE) -> [2]i32 {
    if mouse.usFlags & MOUSE_RAW_COORDINATES != 0 do return { mouse.lLastX, mouse.lLastY }

    origin, size: [2]i32
    if mouse.usFlags & windows.MOUSE_VIRTUAL_DESKTOP != 0 {
        origin = { windows.GetSystemMetrics(windows.SM_XVIRTUALSCREEN), windows.GetSystemMetrics(windows.SM_YVIRTUALSCREEN) }
        size = { windows.GetSystemMetrics(windows.SM_CXVIRTUALSCREEN), windows.GetSystemMetrics(windows.SM_CYVIRTUALSCREEN) }
    } else {
        size = { windows.GetSystemMetrics(windows.SM_CXSCREEN), windows.GetSystemMetrics(windows.SM_CYSCREEN) }
    }
    return {
        origin.x + i32(i64(mouse.lLastX) * i64(size.x) / 65535),
        origin.y + i32(i64(mouse.lLastY) * i64(size.y) / 65535),
    }
}

_raw_input_queue_key :: proc "contextless" (key: ^windows.RAWKEYBOARD, tsc: i64) {
    // note(isak): VKey 255 marks fake keys: keyboard overrun, the E0 2A ghost shift around print screen
    if key.VKey == 0xFF do return

    scancode := raw_key_to_sdl_scancode(key.MakeCode, key.Flags)
    if scancode == .UNKNOWN do return
    _raw_input_queue(Raw_Input_Event { tsc = tsc, kind = .KEY, scancode = scancode, down = key.Flags & windows.RI_KEY_BREAK == 0 })
}

// note(isak): caller holds the mutex. consecutive pure motion merges into one event, so a stalled game thread
// can't overflow the queue on an 8khz mouse while every button and key transition stays exact
_raw_input_queue :: proc "contextless" (event: Raw_Input_Event) {
    write := &raw_input_thread.buffers[raw_input_thread.write_buffer]

    if count := raw_input_thread.write_count; count > 0 {
        last := &write[count - 1]
        if event.kind == .MOUSE_MOTION && last.kind == .MOUSE_MOTION {
            last.value += event.value
            last.tsc = event.tsc
            return
        }
        if (event.kind == .MOUSE_POSITION || event.kind == .POINTER_ACTIVITY) && last.kind == event.kind {
            last^ = event
            return
        }
    }

    if raw_input_thread.write_count < RAW_INPUT_EVENT_CAPACITY {
        write[raw_input_thread.write_count] = event
        raw_input_thread.write_count += 1
    } else {
        raw_input_thread.dropped_events += 1
    }
}


// note(isak): raw keyboard reports ps/2 scancode set 1 make codes; sdl scancodes are usb hid usages.
// the base table covers the unprefixed set, E0-prefixed keys (navigation cluster, right-side
// modifiers, keypad enter/divide) are handled separately, E1 only ever prefixes pause
@(rodata)
_raw_scancode_base_table := [0x7F]sdl.Scancode {
    0x01 = .ESCAPE,
    0x02 = ._1, 0x03 = ._2, 0x04 = ._3, 0x05 = ._4, 0x06 = ._5,
    0x07 = ._6, 0x08 = ._7, 0x09 = ._8, 0x0A = ._9, 0x0B = ._0,
    0x0C = .MINUS, 0x0D = .EQUALS, 0x0E = .BACKSPACE, 0x0F = .TAB,
    0x10 = .Q, 0x11 = .W, 0x12 = .E, 0x13 = .R, 0x14 = .T,
    0x15 = .Y, 0x16 = .U, 0x17 = .I, 0x18 = .O, 0x19 = .P,
    0x1A = .LEFTBRACKET, 0x1B = .RIGHTBRACKET, 0x1C = .RETURN, 0x1D = .LCTRL,
    0x1E = .A, 0x1F = .S, 0x20 = .D, 0x21 = .F, 0x22 = .G,
    0x23 = .H, 0x24 = .J, 0x25 = .K, 0x26 = .L,
    0x27 = .SEMICOLON, 0x28 = .APOSTROPHE, 0x29 = .GRAVE, 0x2A = .LSHIFT, 0x2B = .BACKSLASH,
    0x2C = .Z, 0x2D = .X, 0x2E = .C, 0x2F = .V, 0x30 = .B, 0x31 = .N, 0x32 = .M,
    0x33 = .COMMA, 0x34 = .PERIOD, 0x35 = .SLASH, 0x36 = .RSHIFT,
    0x37 = .KP_MULTIPLY, 0x38 = .LALT, 0x39 = .SPACE, 0x3A = .CAPSLOCK,
    0x3B = .F1, 0x3C = .F2, 0x3D = .F3, 0x3E = .F4, 0x3F = .F5,
    0x40 = .F6, 0x41 = .F7, 0x42 = .F8, 0x43 = .F9, 0x44 = .F10,
    0x45 = .NUMLOCKCLEAR, 0x46 = .SCROLLLOCK,
    0x47 = .KP_7, 0x48 = .KP_8, 0x49 = .KP_9, 0x4A = .KP_MINUS,
    0x4B = .KP_4, 0x4C = .KP_5, 0x4D = .KP_6, 0x4E = .KP_PLUS,
    0x4F = .KP_1, 0x50 = .KP_2, 0x51 = .KP_3, 0x52 = .KP_0, 0x53 = .KP_PERIOD,
    0x56 = .NONUSBACKSLASH, 0x57 = .F11, 0x58 = .F12, 0x59 = .KP_EQUALS,
    0x5C = .INTERNATIONAL6,
    0x64 = .F13, 0x65 = .F14, 0x66 = .F15, 0x67 = .F16, 0x68 = .F17, 0x69 = .F18,
    0x6A = .F19, 0x6B = .F20, 0x6C = .F21, 0x6D = .F22, 0x6E = .F23,
    0x70 = .INTERNATIONAL2, 0x71 = .LANG2, 0x72 = .LANG1, 0x73 = .INTERNATIONAL1,
    0x76 = .F24, 0x77 = .LANG4, 0x78 = .LANG3, 0x79 = .INTERNATIONAL4,
    0x7B = .INTERNATIONAL5, 0x7D = .INTERNATIONAL3, 0x7E = .KP_COMMA,
}

raw_key_to_sdl_scancode :: proc "contextless" (makecode: u16, flags: u16) -> sdl.Scancode {
    if flags & windows.RI_KEY_E1 != 0 do return .PAUSE

    if flags & windows.RI_KEY_E0 != 0 {
        switch makecode {
        case 0x1C: return .KP_ENTER
        case 0x1D: return .RCTRL
        case 0x35: return .KP_DIVIDE
        case 0x37: return .PRINTSCREEN
        case 0x38: return .RALT
        case 0x45: return .NUMLOCKCLEAR
        case 0x46: return .PAUSE // ctrl+break
        case 0x47: return .HOME
        case 0x48: return .UP
        case 0x49: return .PAGEUP
        case 0x4B: return .LEFT
        case 0x4D: return .RIGHT
        case 0x4F: return .END
        case 0x50: return .DOWN
        case 0x51: return .PAGEDOWN
        case 0x52: return .INSERT
        case 0x53: return .DELETE
        case 0x5B: return .LGUI
        case 0x5C: return .RGUI
        case 0x5D: return .APPLICATION
        }
        return .UNKNOWN
    }

    if int(makecode) >= len(_raw_scancode_base_table) do return .UNKNOWN
    return _raw_scancode_base_table[makecode]
}
