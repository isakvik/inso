package inso

import "core:fmt"
import "core:log"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"


Custom_Mod :: struct {
    name:        cstring,
    script_path: string,
    enabled:     bool,

    // note(isak): the first declared_setting_count are the ones its latest run asked for, in that order. the rest
    // stay around so a typo or a commented out line doesn't lose the player's value
    settings: [dynamic]Mod_Setting,
    declared_setting_count: int,
}

MAX_MOD_SETTINGS :: 32
MAX_MOD_SETTING_NAME_LENGTH :: 64
MAX_MOD_SETTING_CHOICES :: 32
MOD_SETTING_RANGE_LIMIT :: 1e9 // note(isak): imgui asserts on slider ranges near the f32 limits
MOD_SETTING_UNITS_PER_ONE :: 1000 // note(isak): values keep three decimals, the most the menu shows

Mod_Setting_Kind :: enum {
    SLIDER,
    TOGGLE,
    CHOICE,
}

Mod_Setting :: struct {
    name: cstring,
    kind: Mod_Setting_Kind,
    value, default_value: f64, // note(isak): toggles are 0 or 1, choices are an index
    min, max, step: f64,
    choices: []cstring,
}

custom_mods_allowed :: proc() -> bool {
    return !game.tournament_client && !beatmap_has_script()
}

// note(isak): mods are sorted by name, which is also the order the scripts get called in
discover_custom_mods :: proc(alloc := context.allocator) {
    dir_handle, err := os.open(CUSTOM_MODS_FOLDER)
    if err != nil {
        log.errorf("discover_custom_mods: couldn't open '{}': {}", CUSTOM_MODS_FOLDER, err)
        return
    }
    files, _ := os.read_dir(dir_handle, 256, context.temp_allocator)
    os.close(dir_handle)

    previous_mods := slice.clone(app.custom_mods[:], context.temp_allocator)
    clear(&app.custom_mods)

    for file in files {
        if file.type == .Directory || filepath.ext(file.name) != ".lua" do continue

        name := filepath.stem(file.name)
        if name == "" do continue
        if known_mod, is_known := custom_mod_find(previous_mods, name); is_known {
            append(&app.custom_mods, known_mod^)
        } else {
            append(&app.custom_mods, Custom_Mod{
                name        = strings.clone_to_cstring(name, alloc),
                script_path = strings.concatenate({CUSTOM_MODS_FOLDER, file.name}, alloc),
                settings    = make([dynamic]Mod_Setting, 0, MAX_MOD_SETTINGS, alloc),
            })
        }
    }

    slice.sort_by(app.custom_mods[:], proc(a, b: Custom_Mod) -> bool {
        return string(a.name) < string(b.name)
    })
}

custom_mod_find :: proc(mods: []Custom_Mod, name: string) -> (mod: ^Custom_Mod, found: bool) {
    for &candidate in mods {
        if string(candidate.name) == name do return &candidate, true
    }
    return nil, false
}

custom_mod_declare_setting :: proc(script: ^Lua_Script, declaration: Mod_Setting) -> (value: f64) {
    mod, is_custom_mod := custom_mod_find(app.custom_mods[:], script.mod_name)
    if !is_custom_mod do return declaration.default_value

    index, is_known := mod_setting_index(mod.settings[:], declaration.name)
    if is_known && index < mod.declared_setting_count {
        declared := mod.settings[index]
        is_same_widget := declared.kind == declaration.kind && slice.equal(declared.choices, declaration.choices)
        return declared.value if is_same_widget else declaration.default_value
    }

    if mod.declared_setting_count >= MAX_MOD_SETTINGS {
        notify_warn("mod '%s' has more than %d settings, '%s' stays at its default", mod.name, MAX_MOD_SETTINGS, declaration.name)
        return declaration.default_value
    }

    if !is_known {
        if len(mod.settings) < MAX_MOD_SETTINGS do append(&mod.settings, Mod_Setting{})
        index = len(mod.settings) - 1
        mod.settings[index] = { name = strings.clone_to_cstring(string(declaration.name), mod.settings.allocator) }
    }
    previous := mod.settings[index]

    setting := declaration
    setting.name = previous.name
    setting.value = declaration.default_value
    setting.choices = previous.choices
    if !slice.equal(previous.choices, declaration.choices) {
        setting.choices = make([]cstring, len(declaration.choices), mod.settings.allocator)
        for choice, i in declaration.choices do setting.choices[i] = strings.clone_to_cstring(string(choice), mod.settings.allocator)
    }

    player_changed_it := is_known && previous.kind == setting.kind && !mod_setting_is_default(previous)
    if player_changed_it {
        switch setting.kind {
        case .TOGGLE: setting.value = previous.value
        case .SLIDER: setting.value = mod_setting_snap(setting, previous.value)
        case .CHOICE:
            picked_index, still_exists := slice.linear_search(setting.choices, mod_setting_picked_choice(previous))
            if still_exists do setting.value = f64(picked_index)
        }
    }

    mod.settings[index] = setting
    slice.swap(mod.settings[:], index, mod.declared_setting_count)
    mod.declared_setting_count += 1
    return setting.value
}

mod_setting_picked_choice :: proc(setting: Mod_Setting) -> cstring {
    return setting.choices[int(setting.value)]
}

mod_setting_index :: proc(settings: []Mod_Setting, name: cstring) -> (index: int, found: bool) {
    for setting, i in settings {
        if setting.name == name do return i, true
    }
    return -1, false
}

mod_setting_is_default :: proc(setting: Mod_Setting) -> bool {
    return abs(setting.value - setting.default_value) < setting.step * 0.01
}

mod_setting_snap :: proc(setting: Mod_Setting, value: f64) -> f64 {
    steps_from_default := math.round((value - setting.default_value) / setting.step)
    stepped := setting.default_value + steps_from_default * setting.step
    without_float_residue := math.round(stepped * MOD_SETTING_UNITS_PER_ONE) / MOD_SETTING_UNITS_PER_ONE
    return clamp(without_float_residue, setting.min, setting.max)
}

mod_setting_default_step :: proc(range: f64) -> f64 {
    if range >= 100 do return 1
    if range >= 10 do return 0.1
    if range >= 1 do return 0.01
    return 0.001
}

custom_mods_hot_reload :: proc() {
    directory_watch_poll(&app.custom_mods_watch)
    changed := false
    for _ in directory_watch_next_file(&app.custom_mods_watch) {
        changed = true
    }
    if !changed do return

    any_enabled := false
    for mod in app.custom_mods do any_enabled ||= mod.enabled

    discover_custom_mods()
    if any_enabled && custom_mods_allowed() {
        beatmap_open(game.beatmap.map_reference, keep_position = true)
    }
}

// note(isak): ui label for selected settings shown when setting a score
custom_mod_score_label :: proc(name: string) -> string {
    label: strings.Builder
    strings.builder_init(&label, context.temp_allocator)
    fmt.sbprintf(&label, "%s (custom", name)
    if mod, found := custom_mod_find(app.custom_mods[:], name); found {
        for setting in mod.settings[:mod.declared_setting_count] {
            if mod_setting_is_default(setting) do continue
            switch setting.kind {
            case .TOGGLE: fmt.sbprintf(&label, ", %s %s", setting.name, "on" if setting.value != 0 else "off")
            case .SLIDER: fmt.sbprintf(&label, ", %s %g", setting.name, setting.value)
            case .CHOICE: fmt.sbprintf(&label, ", %s %s", setting.name, mod_setting_picked_choice(setting))
            }
        }
    }
    strings.write_string(&label, ")")
    return strings.to_string(label)
}

running_custom_mod_names :: proc(alloc := context.temp_allocator) -> []string {
    names := make([dynamic]string, alloc)
    for script in lua_active_scripts() {
        if script.mod_name != "" do append(&names, script.mod_name)
    }
    return names[:]
}
