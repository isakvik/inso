package inso

import "base:runtime"
import c "core:c"
import "core:c/libc"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:reflect"

import lua "luajit"
import sdl "vendor:sdl3"


// note(isak): implementation detail: we're using luajit, which in practice seems to be some kind of
// wrapper of lua 5.1 that adds some extra stuff from 5.2 or so

MAX_RUNNING_SCRIPTS :: 16

lua_scripts: struct {
    slots: [MAX_RUNNING_SCRIPTS]Lua_Script,
    active_count: int,
    odin_context: runtime.Context,

    in_init: bool,
    in_judgement_dispatch: bool,
    last_callback: cstring,
}

Lua_Script :: struct {
    mod_name: string, // note(isak): empty for the beatmap's own script
    root_folder: string,

    state: ^lua.State,
    registered_events: bit_set[Lua_Beatmap_Event_Type],
    event_registrations: [dynamic]Lua_Event_Registration,
    scheduled_events: [dynamic]Scheduled_Event,
    next_schedule_order: u64,
    watchdog_depth: int,
    memory_used, memory_limit: int,

    hide_skin_cursor: bool,
    cursor_layer: Layer_ID,
    cursor_opacity: f32,
    cursor_size_multiplier: f32,

    playback_rate: f32,
    playback_rate_shifts_pitch: bool,
}

Lua_Function :: struct {
    name:        cstring,
    func:        lua.CFunction,
    signature:   string,  // typed call form shown in the docs, e.g. "(float x, float y) hitobject:get_pos( void )"
    description: string,
}

Lua_Class :: struct {
    name: cstring,
    static_funcs: []Lua_Function,
    instance_funcs: []Lua_Function,
}


Lua_Event_Registration :: struct {
    name:         string,
    name_ref:     lua.Ref,  // luaL_ref pinning the name string against GC so name stays valid
    callback_ref: lua.Ref,  // luaL_ref into LUA_REGISTRYINDEX
    class:        Lua_Class_Type,
    handle_key:   u64,      // raw handle bits used for GC identification
    is_global:    bool,     // if true: no object arg, callback receives only extra args
}

Scheduled_Event :: struct {
    fire_at_ms:       f64,

    // note(isak): if callback_ref is set, call directly, or if unset, use event_name
    callback_ref:     lua.Ref,
    event_name:       string,  // borrows the name_ref'd Lua string's bytes; valid while name_ref is held
    name_ref:         lua.Ref, // luaL_ref pinning the name string against GC; released when the event fires
    
    persistent:       bool,
    persistent_fired: bool,
    schedule_order:   u64,
}


//////////////////////////////////////////////////////
// note(isak): lua core

LUA_WATCHDOG_INSTRUCTION_COUNT :: 1_000_000
LUA_WATCHDOG_INSTRUCTION_COUNT_ON_INIT :: 20_000_000

LUA_BEATMAP_MEMORY_LIMIT :: 512 * mem.Megabyte
LUA_CUSTOM_MOD_MEMORY_LIMIT :: 64 * mem.Megabyte

// note(isak): luajit doesn't verify bytecode, so loading it lets a script corrupt memory and escape
// the sandbox. every chunk goes through lua_load_text_chunk, which only accepts source text
LUA_BYTECODE_SIGNATURE :: '\x1b'

// note(isak): block loaders from base/string that accept bytecode or arbitrary paths, string.dump, 
// and newproxy that has a __gc which runs script code outside any watchdog dispatch
LUA_UNSAFE_BASE_GLOBALS :: [?]cstring{ "dofile", "loadfile", "load", "loadstring", "newproxy" }

lua_active_scripts :: proc() -> []Lua_Script {
    return lua_scripts.slots[:lua_scripts.active_count]
}

// note(isak): a script is the userdata of its own allocator, which every coroutine of its vm shares
lua_script_of :: proc "contextless" (L: ^lua.State) -> ^Lua_Script {
    script: rawptr
    lua.getallocf(L, &script)
    return cast(^Lua_Script)script
}

// note(isak): a map with its own script never runs custom mods, even if that script fails to load
lua_load_scripts_for_active_map :: proc() {
    if beatmap_has_script() {
        lua_script_load(game.active_inso_map.lua_entry_point, game.active_mapset.folder_path, LUA_BEATMAP_MEMORY_LIMIT)
        return
    }
    if !custom_mods_allowed() do return

    for &mod in app.custom_mods {
        if !mod.enabled do continue
        mod.declared_setting_count = 0
        lua_script_load(mod.script_path, CUSTOM_MODS_FOLDER, LUA_CUSTOM_MOD_MEMORY_LIMIT, string(mod.name))
    }
}

lua_script_load :: proc(script_path, root_folder: string, memory_limit: int, mod_name: string = "") {
    if lua_scripts.active_count >= MAX_RUNNING_SCRIPTS {
        notify_warn("not loading '%s', already running the maximum of %d scripts", script_path, MAX_RUNNING_SCRIPTS)
        return
    }

    source, err := read_entire_file(script_path, context.temp_allocator)
    if err != nil {
        log.errorf("loading lua script '{}' failed, error: {}", script_path, err)
        notify_error("loading lua script '%s' failed, error: %v", script_path, err)
        return
    }
    if len(source) == 0 {
        log.errorf("loading lua script '{}' failed, empty file", script_path)
        notify_error("loading lua script '%s' failed, empty file", script_path)
        return
    }

    script := &lua_scripts.slots[lua_scripts.active_count]
    script^ = {
        mod_name = mod_name,
        root_folder = root_folder,
        memory_limit = memory_limit,
        cursor_opacity = 1,
        cursor_size_multiplier = 1,
        playback_rate = 1,
        event_registrations = make([dynamic]Lua_Event_Registration, memory.allocators[.MAP_DATA]),
        scheduled_events = make([dynamic]Scheduled_Event, memory.allocators[.MAP_DATA]),
    }
    lua_scripts.odin_context = context

    L := lua.newstate(lua_budgeted_alloc, script)
    if L == nil {
        log.errorf("loading lua script '{}' failed, could not create lua state", script_path)
        notify_error("loading lua script '%s' failed, could not create lua state", script_path)
        return
    }
    script.state = L

    lua.open_base(L)
    lua.open_table(L)
    lua.open_string(L)
    lua.open_math(L)
    // note(isak): unsafe libraries. you want a map where every note you hit deletes a random file from your PC?
    // this is how you get that
    //lua.open_io(L)
    //lua.open_os(L)
    lua_remove_unsafe_globals(L)

    lua_register_global_funcs(L)
    lua_register_classes(L)
    for e in luaapi_enum_constants {
        lua_register_enum(L, e.t, e.name)
    }

    if lua_load_text_chunk(L, source, script_path) != lua.OK {
        lua_log_error(L, "Lua initialization error:")
        lua.close(L)
        return
    }
    if !lua_pcall_with_watchdog(L, 0, 0, "Lua initialization error:") {
        lua.close(L)
        return
    }

    lua_check_registered_events(script)
    lua_scripts.active_count += 1
}

lua_remove_unsafe_globals :: proc(L: ^lua.State) {
    for name in LUA_UNSAFE_BASE_GLOBALS {
        lua.pushnil(L)
        lua.setglobal(L, name)
    }
    lua.getglobal(L, "string")
    lua.pushnil(L)
    lua.setfield(L, -2, "dump")
    lua.pop(L, 1)
}

// note(isak): pushes the compiled chunk on success, the error message otherwise
lua_load_text_chunk :: proc(L: ^lua.State, source: []byte, chunk_name: string) -> lua.Status {
    if len(source) > 0 && source[0] == LUA_BYTECODE_SIGNATURE {
        lua.pushstring(L, fmt.ctprintf("%s: precompiled bytecode scripts are not allowed", chunk_name))
        return lua.ERRSYNTAX
    }
    source_text := cast(cstring)raw_data(source)
    return lua.L_loadbufferx(L, source_text, c.size_t(len(source)), fmt.ctprintf("@%s", chunk_name), "t")
}

lua_budgeted_alloc :: proc "c" (script: rawptr, ptr: rawptr, old_size, new_size: c.size_t) -> rawptr {
    script := cast(^Lua_Script)script
    if new_size == 0 {
        script.memory_used -= int(old_size)
        libc.free(ptr)
        return nil
    }
    previous_size := int(old_size) if ptr != nil else 0
    growth := int(new_size) - previous_size

    // note(isak): luajit exits the whole process when an allocation fails outside a pcall, so what the engine
    // pushes between dispatches is allowed to go over the limit
    script_is_running := script.watchdog_depth > 0
    if script_is_running && growth > 0 && script.memory_used + growth > script.memory_limit do return nil
    
    result := libc.realloc(ptr, new_size)
    if result != nil do script.memory_used += growth
    return result
}

lua_cleanup :: proc() {
    for script in lua_active_scripts() {
        lua.close(script.state)
    }
    lua_scripts = {}
}

// note(isak): once tripped, the hook re-arms at a 1-instruction interval so every instruction errors
// until control is back in odin. otherwise a script could pcall its way past the watchdog
lua_watchdog_hook :: proc "c" (L: ^lua.State, ar: ^lua.Debug) {
    lua.sethook(L, lua_watchdog_hook, i32(lua.MASKCOUNT), 1)
    lua.L_error(L, "Lua execution error: Exceeded %d million instructions. Check for infinite loops or increase frame budget",
        lua_watchdog_instruction_count() / 1_000_000)
}

lua_watchdog_instruction_count :: proc "contextless" () -> i32 {
    return LUA_WATCHDOG_INSTRUCTION_COUNT_ON_INIT if lua_scripts.in_init else LUA_WATCHDOG_INSTRUCTION_COUNT
}

// note(isak): the instruction budget covers the outermost dispatch. api calls that re-enter lua
// (trigger_event and friends) nest inside it and share its budget instead of refreshing it
lua_pcall_with_watchdog :: proc(L: ^lua.State, nargs, nresults: i32, error_prefix: string = "Lua error:") -> bool {
    script := lua_script_of(L)
    if script.watchdog_depth == 0 {
        lua.sethook(L, lua_watchdog_hook, i32(lua.MASKCOUNT), lua_watchdog_instruction_count())
    }
    script.watchdog_depth += 1
    status := lua.pcall(L, nargs, nresults, 0)
    script.watchdog_depth -= 1
    
    if status != lua.OK {
        lua_log_error(L, error_prefix)
        return false
    }
    return true
}

lua_register_global_funcs :: proc(L: ^lua.State) {
    for global_func in luaapi_global_funcs {
        lua.pushcfunction(L, global_func.func)
        lua.setglobal(L, global_func.name)
    }
}

lua_register_classes :: proc(L: ^lua.State) {
    for class in lua_classes {
        // note(isak): sets up object methods like instance:set_xyz(...)
        if len(class.instance_funcs) > 0 {
            lua.L_newmetatable(L, class.name)
            lua.pushvalue(L, -1)
            lua.setfield(L, -2, "__index")
            for reg in class.instance_funcs {
                lua.pushcfunction(L, reg.func)
                lua.setfield(L, -2, reg.name)
            }
            lua.pop(L, 1)
        }

        // note(isak): sets up type methods like Class.new(...)
        if len(class.static_funcs) > 0 {
            lua.newtable(L)
            for reg in class.static_funcs {
                lua.pushcfunction(L, reg.func)
                lua.setfield(L, -2, reg.name)
            }
            lua.setglobal(L, class.name)
        }
    }
}

lua_register_enum :: proc(L: ^lua.State, e: typeid, tablename: cstring) {
    lua.newtable(L) // storage table
    
    names  := reflect.enum_field_names(e)
    values := reflect.enum_field_values(e)
    for name, i in names {
        lua.pushinteger(L, cast(lua.Integer)values[i])
        fieldname: cstring = strings.unsafe_string_to_cstring(name)
        lua.setfield(L, -2, fieldname)
    }

    lua.newtable(L) // indexable proxy table
    lua.newtable(L) // metatable

    // Move the Storage table into the metatable's __index 
    // This makes the Proxy "redirect" all reads to the Storage table
    lua.pushvalue(L, -3)
    lua.setfield(L, -2, "__index")

    lua.pushcfunction(L, proc "c" (L: ^lua.State) -> i32 {
        return lua.L_error(L, "Cannot modify registered constants.")
    })
    lua.setfield(L, -2, "__newindex")

    lua.setmetatable(L, -2)

    lua.setglobal(L, tablename)
    lua.pop(L, 1)
}

// note(isak): luajit exits the whole process on errors outside a pcall, and a script's __index on _G can raise one,
// so the lookup has to be raw
lua_push_event_callback :: proc(L: ^lua.State, event: Lua_Beatmap_Event_Type) {
    lua.pushstring(L, lua_beatmap_event_names[event])
    lua.rawget(L, lua.GLOBALSINDEX)
}

lua_check_registered_events :: proc(script: ^Lua_Script) {
    L := script.state
    for event in Lua_Beatmap_Event_Type {
        lua_push_event_callback(L, event)
        if (lua.isfunction(L, -1)) {
            script.registered_events |= {event}
        }
        lua.pop(L, 1)
    }
}

lua_cares_about_event :: proc(event: Lua_Beatmap_Event_Type) -> bool {
    for script in lua_active_scripts() {
        if event in script.registered_events do return true
    }
    return false
}

lua_cursor_opacity :: proc() -> f32 {
    opacity := f32(1)
    for script in lua_active_scripts() do opacity *= script.cursor_opacity
    return opacity
}

lua_cursor_size_multiplier :: proc() -> f32 {
    multiplier := f32(1)
    for script in lua_active_scripts() do multiplier *= script.cursor_size_multiplier
    return multiplier
}

lua_int :: proc "c" (L: ^lua.State, at: i32) -> lua.Integer { return lua.L_checkinteger(L, at) }
lua_number :: proc "c" (L: ^lua.State, at: i32) -> lua.Number { return lua.L_checknumber(L, at) }
lua_boolean :: proc "c" (L: ^lua.State, at: i32) -> b32 { return lua.toboolean(L, lua.Index(at)) }
lua_string :: proc "c" (L: ^lua.State, at: i32) -> string {
    len: uint
    ptr := cast(^u8)lua.L_checklstring(L, at, &len)
    return string(slice.from_ptr(ptr, int(len)))
}

lua_return_self :: proc "c" (L: ^lua.State) -> i32 {
    lua.pushvalue(L, 1)
    return 1
}

// note(isak): creates a reference to the string at the given stack index in the registry so its
// TString never gets GCed. valid until L_unref is called. used for event names we save across calls
lua_create_string_ref :: proc "c" (L: ^lua.State, at: i32) -> (borrowed: string, ref: lua.Ref) {
    borrowed = lua_string(L, at)
    lua.pushvalue(L, lua.Index(at))
    ref = lua.L_ref(L, lua.REGISTRYINDEX)
    return
}

lua_log_error :: proc "c" (L: ^lua.State, log_str: string = "Lua error:", location := #caller_location) {
    context = lua_scripts.odin_context

    from_lua := lua.tostring(L, -1)
    lua.pop(L, 1)
    
    log.error(log_str, "\n", from_lua, sep = "", location = location)
    notify_error("%s - %s", log_str, from_lua)
    //intrinsics.debug_trap()
}

// note(isak): pushes a handle and associates it with the given name
lua_create_userdata :: proc "c" (L: ^lua.State, handle: $T, name: cstring) {
    data := cast(^T)lua.newuserdata(L, size_of(T))
    data^ = handle
    lua.L_getmetatable(L, name)
    lua.setmetatable(L, -2)
}

//////////////////////////////////////////////////////
// note(isak): custom event hook API

// note(isak): pushes the object userdata for the given class + handle_key onto the Lua stack.
// called at trigger time
_lua_push_event_target :: proc(L: ^lua.State, class: Lua_Class_Type, handle_key: u64) {
    #partial switch class {
    case .HITOBJECT: lua_create_userdata(L, int(handle_key), lua_classes[.HITOBJECT].name)
    case .DRAWABLE: lua_create_userdata(L, transmute(Drawable_Handle)handle_key, lua_classes[.DRAWABLE].name)
    case .ELEMENT: lua_create_userdata(L, Element_ID(handle_key), lua_classes[.ELEMENT].name)
    case:
        lua.pushnil(L)
    }
}

_log_lua_gc :: proc(class: Lua_Class_Type, handle_key: u64) {
    if !app.debug_log_lua_gc do return
    log.infof("lua gc: collected %s handle %v", lua_classes[class].name, handle_key)
}

// note(isak): releases an object's registered callback and name refs back to the Lua registry
lua_unregister_events_for_handle :: proc(class: Lua_Class_Type, handle_key: u64) {
    for &script in lua_active_scripts() {
        i := 0
        for i < len(script.event_registrations) {
            reg := script.event_registrations[i]
            if reg.class == class && reg.handle_key == handle_key {
                lua.L_unref(script.state, lua.REGISTRYINDEX, c.int(reg.callback_ref))
                lua.L_unref(script.state, lua.REGISTRYINDEX, c.int(reg.name_ref))
                unordered_remove(&script.event_registrations, i)
            } else {
                i += 1
            }
        }
    }
}

// note(isak): dispatch from this copy, never the live list. a callback can register more listeners, which
// would otherwise join the dispatch that is running, and could keep doing so forever
lua_event_listeners_named :: proc(script: ^Lua_Script, name: string) -> []Lua_Event_Registration {
    listeners := make([dynamic]Lua_Event_Registration, context.temp_allocator)
    for reg in script.event_registrations {
        if reg.name == name do append(&listeners, reg)
    }
    return listeners[:]
}

// note(isak): shared implementation for all three :register_event instance methods
_register_event :: proc(L: ^lua.State, class: Lua_Class_Type, handle_key: u64) -> i32 {
    if !lua.isfunction(L, 3) {
        return lua.L_error(L, "register_event: argument 3 must be a function")
    }
    event_name, name_ref := lua_create_string_ref(L, 2)
    lua.pushvalue(L, 3)
    callback_ref := lua.L_ref(L, lua.REGISTRYINDEX)
    append(&lua_script_of(L).event_registrations, Lua_Event_Registration{
        name         = event_name,
        name_ref     = name_ref,
        callback_ref = callback_ref,
        class        = class,
        handle_key   = handle_key,
    })
    return lua_return_self(L)
}

_schedule_callback :: proc "c" (L: ^lua.State, fire_at_ms: f64) -> i32 {
    context = lua_scripts.odin_context
    if !lua.isfunction(L, 2) {
        return lua.L_error(L, "schedule: argument 2 must be a function")
    }
    lua.pushvalue(L, 2)
    callback_ref := lua.L_ref(L, lua.REGISTRYINDEX)
    lua_schedule(lua_script_of(L), Scheduled_Event{
        fire_at_ms   = fire_at_ms,
        callback_ref = callback_ref,
        name_ref     = lua.NOREF,
    })
    return 0
}

lua_schedule :: proc(script: ^Lua_Script, event: Scheduled_Event) {
    event := event
    event.persistent = lua_scripts.in_init
    event.schedule_order = script.next_schedule_order
    script.next_schedule_order += 1
    append(&script.scheduled_events, event)
}


// note(isak): called each frame from beatmap_on_update. fires any scheduled events whose
// fire_at_ms has passed
lua_drain_scheduled_events :: proc(time_ms: f64) {
    for &script in lua_active_scripts() {
        L := script.state
        for ev in _script_take_due_scheduled_events(&script, time_ms) {
            if ev.callback_ref != lua.NOREF {
                lua.rawgeti(L, lua.REGISTRYINDEX, lua.Integer(ev.callback_ref))
                lua_pcall_with_watchdog(L, 0, 0, "schedule_at error:")
                if !ev.persistent do lua.L_unref(L, lua.REGISTRYINDEX, c.int(ev.callback_ref))
                continue
            }

            for reg in lua_event_listeners_named(&script, ev.event_name) {
                lua.rawgeti(L, lua.REGISTRYINDEX, lua.Integer(reg.callback_ref))
                if !reg.is_global {
                    _lua_push_event_target(L, reg.class, reg.handle_key)
                }
                n_args := i32(0) if reg.is_global else i32(1)
                lua_pcall_with_watchdog(L, n_args, 0, "schedule_event error:")
            }
            if !ev.persistent do lua.L_unref(L, lua.REGISTRYINDEX, c.int(ev.name_ref))
        }
    }
}

// note(isak): whatever the callbacks schedule waits for the next drain. every dispatch here gets a fresh watchdog
// budget, so a callback that schedules itself as already due would otherwise spin this drain forever
_script_take_due_scheduled_events :: proc(script: ^Lua_Script, time_ms: f64) -> []Scheduled_Event {
    due := make([dynamic]Scheduled_Event, context.temp_allocator)
    i := 0
    for i < len(script.scheduled_events) {
        ev := &script.scheduled_events[i]
        if ev.persistent_fired || ev.fire_at_ms > time_ms {
            i += 1
            continue
        }

        append(&due, ev^)
        if ev.persistent {
            ev.persistent_fired = true
            i += 1
        } else {
            unordered_remove(&script.scheduled_events, i)
        }
    }

    slice.sort_by(due[:], proc(a, b: Scheduled_Event) -> bool {
        if a.fire_at_ms != b.fire_at_ms do return a.fire_at_ms < b.fire_at_ms
        return a.schedule_order < b.schedule_order
    })
    return due[:]
}

lua_rearm_scheduled_events :: proc(time_ms: f64) {
    for &script in lua_active_scripts() {
        L := script.state
        i := 0
        for i < len(script.scheduled_events) {
            ev := &script.scheduled_events[i]
            if ev.persistent {
                if ev.fire_at_ms > time_ms do ev.persistent_fired = false
                i += 1
                continue
            }
            if ev.callback_ref != lua.NOREF {
                lua.L_unref(L, lua.REGISTRYINDEX, c.int(ev.callback_ref))
            } else {
                lua.L_unref(L, lua.REGISTRYINDEX, c.int(ev.name_ref))
            }
            unordered_remove(&script.scheduled_events, i)
        }
    }
}

// note(isak): this appends self for chainable setters, _lua_get doesn't
_lua_op :: proc "c" (
    L: ^lua.State,
    resolve: proc "c" (L: ^lua.State) -> (^$T, bool),
    op: proc "c" (L: ^lua.State, it: ^T) -> i32,
) -> i32 {
    context = lua_scripts.odin_context
    it, ok := resolve(L)
    if !ok do return 0
    return op(L, it) + lua_return_self(L)
}

_lua_get :: proc "c" (
    L: ^lua.State,
    resolve: proc "c" (L: ^lua.State) -> (^$T, bool),
    op: proc "c" (L: ^lua.State, it: ^T) -> i32,
) -> i32 {
    context = lua_scripts.odin_context
    it, ok := resolve(L)
    if !ok do return 0
    return op(L, it)
}




lua_scancode_from_key_arg :: proc(L: ^lua.State, arg_index: i32) -> (sdl.Scancode, bool) {
    if lua.type(L, lua.Index(arg_index)) == lua.TNUMBER {
        scancode_index := int(lua.L_checkinteger(L, arg_index))
        if scancode_index < 0 || scancode_index >= len(Keyboard_State) {
            return cast(sdl.Scancode)0, false
        }
        return cast(sdl.Scancode)scancode_index, true
    }

    key_name := lua.L_checkstring(L, arg_index)
    return sdl.GetScancodeFromName(key_name), true
}
