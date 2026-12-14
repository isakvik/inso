#+build linux
package inso

import "base:runtime"
import "core:dynlib"
import "core:log"
import sdl "vendor:sdl3"
import xlib "vendor:x11/xlib"


X11_POINTER_DEVICE_ID_LIMIT :: 256

XI_VALUATOR_CLASS :: 2
XI_MODE_ABSOLUTE  :: 1

X11_Pointer_Kind :: enum u8 {
    UNKNOWN,
    RELATIVE,
    ABSOLUTE,
}

XI_Any_Class_Info :: struct {
    type:     i32,
    sourceid: i32,
}

XI_Valuator_Class_Info :: struct {
    type:       i32,
    sourceid:   i32,
    number:     i32,
    label:      xlib.Atom,
    min:        f64,
    max:        f64,
    value:      f64,
    resolution: i32,
    mode:       i32,
}

XI_Device_Info :: struct {
    deviceid:    i32,
    name:        cstring,
    use:         i32,
    attachment:  i32,
    enabled:     b32,
    num_classes: i32,
    classes:     [^]^XI_Any_Class_Info,
}

// note(isak): sdl differences an absolute device's raw values into relative motion in device units and
// reports every pointer as a mouse, so tablets under relative mode fling the cursor. sdl already selects
// XI_RawMotion on the root in every state, so its x11 hook sees which device moved, captured or not
x11_input: struct {
    xi_opcode:        i32,
    pointer_kinds:    [X11_POINTER_DEVICE_ID_LIMIT]X11_Pointer_Kind,
    odin_context:     runtime.Context,
    query_device:     proc "c" (display: ^xlib.Display, deviceid: i32, ndevices_return: ^i32) -> [^]XI_Device_Info,
    free_device_info: proc "c" (info: [^]XI_Device_Info),
}

x11_install_pointer_kind_hook :: proc() -> bool {
    display := (^xlib.Display)(sdl.GetPointerProperty(sdl.GetWindowProperties(window.handle), sdl.PROP_WINDOW_X11_DISPLAY_POINTER, nil))
    if display == nil {
        log.error("x11 pointer kind hook: sdl gave no x11 display")
        return false
    }

    libx11, x11_loaded := dynlib.load_library("libX11.so.6")
    libxi,  xi_loaded  := dynlib.load_library("libXi.so.6")
    if !x11_loaded || !xi_loaded {
        log.errorf("x11 pointer kind hook: couldn't load libX11 (%v) or libXi (%v), tablets won't release raw input", x11_loaded, xi_loaded)
        return false
    }

    query_extension := (proc "c" (display: ^xlib.Display, name: cstring, major_opcode, first_event, first_error: ^i32) -> b32)(dynlib.symbol_address(libx11, "XQueryExtension"))
    x11_input.query_device = (type_of(x11_input.query_device))(dynlib.symbol_address(libxi, "XIQueryDevice"))
    x11_input.free_device_info = (type_of(x11_input.free_device_info))(dynlib.symbol_address(libxi, "XIFreeDeviceInfo"))
    if query_extension == nil || x11_input.query_device == nil || x11_input.free_device_info == nil {
        log.error("x11 pointer kind hook: missing XQueryExtension, XIQueryDevice or XIFreeDeviceInfo")
        return false
    }

    first_event, first_error: i32
    if !query_extension(display, "XInputExtension", &x11_input.xi_opcode, &first_event, &first_error) {
        log.error("x11 pointer kind hook: the x server has no XInputExtension")
        return false
    }

    x11_input.odin_context = context
    sdl.SetX11EventHook(x11_pointer_kind_hook, nil)
    return true
}

x11_pointer_is_known_absolute :: proc(device_id: u32) -> bool {
    return device_id < X11_POINTER_DEVICE_ID_LIMIT && x11_input.pointer_kinds[device_id] == .ABSOLUTE
}

x11_pointer_kind_hook :: proc "c" (userdata: rawptr, xevent: rawptr) -> bool {
    cookie := &(^xlib.XEvent)(xevent).xcookie
    if cookie.type != .GenericEvent || cookie.extension != x11_input.xi_opcode || cookie.data == nil do return true
    context = x11_input.odin_context

    #partial switch xlib.XIEventType(cookie.evtype) {
    case .HierarchyChanged, .DeviceChanged:
        x11_input.pointer_kinds = {}
    case .RawMotion:
        raw := (^xlib.XIRawEvent)(cookie.data)
        if !x11_raw_event_moves_pointer(raw) do break
        kind := x11_pointer_kind(cookie.display, x11_raw_event_source_device(raw))
        input_note_device_activity(i64(current_time_tsc()), absolute = kind == .ABSOLUTE)
    }
    return true
}

x11_raw_event_moves_pointer :: proc(raw: ^xlib.XIRawEvent) -> bool {
    POINTER_AXES_MASK :: 0b11
    return raw.valuators.mask_len > 0 && raw.valuators.mask[0] & POINTER_AXES_MASK != 0
}

// note(isak): sdl reports sourceid as the mouse id. old x servers left it 0 on raw events
x11_raw_event_source_device :: proc(raw: ^xlib.XIRawEvent) -> i32 {
    return raw.sourceid if raw.sourceid != 0 else raw.deviceid
}

x11_pointer_kind :: proc(display: ^xlib.Display, device_id: i32) -> X11_Pointer_Kind {
    if device_id <= 0 || device_id >= X11_POINTER_DEVICE_ID_LIMIT do return .RELATIVE
    cached := &x11_input.pointer_kinds[device_id]
    if cached^ == .UNKNOWN {
        cached^ = x11_query_pointer_kind(display, device_id)
    }
    return cached^
}

x11_query_pointer_kind :: proc(display: ^xlib.Display, device_id: i32) -> X11_Pointer_Kind {
    device_count: i32
    devices := x11_input.query_device(display, device_id, &device_count)
    if devices == nil do return .RELATIVE
    defer x11_input.free_device_info(devices)
    if device_count == 0 do return .RELATIVE

    device := devices[0]
    for class in device.classes[:device.num_classes] {
        if class.type != XI_VALUATOR_CLASS do continue
        valuator := (^XI_Valuator_Class_Info)(class)
        is_pointer_axis := valuator.number == 0 || valuator.number == 1
        if is_pointer_axis && valuator.mode == XI_MODE_ABSOLUTE do return .ABSOLUTE
    }
    return .RELATIVE
}
