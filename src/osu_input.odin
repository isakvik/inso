package inso

import "core:math"
import "core:strings"
import sdl "vendor:sdl3"


Play_Input_Step :: struct {
    time_ms:      f64,
    cursor_osupx: vec2,
    k1_down:      bool,
    k2_down:      bool,
}

game_input_intent :: proc() -> Input_Intent {
    return {
        // todo(isak): disable raw input in the editor once menu mode is a thing, like stable
        capture_cursor     = game.user_config.raw_input_enabled && game.input.rebinding_key == .NONE,
        confine_cursor     = game.mode == .PLAY,
        show_os_cursor     = game.mode == .EDITOR,
        block_hotkeys      = game.mode == .PLAY,
        enable_text_input  = game.mode == .EDITOR && app.ui_wants_text_input && game.input.rebinding_key == .NONE,
        cursor_sensitivity = game.user_config.cursor_sensitivity,
    }
}

event_beatmap_time_ms :: proc(event_tsc: i64, map_time_now: f64) -> f64 {
    // note(isak): the music clock is frozen while paused, so a real-time age has nothing to offset from
    if game.paused do return map_time_now
    tsc_to_ms := 1000.0 / f64(_rdtsc_frequency)
    age_ms := max(f64(game.frame_clock_tsc - event_tsc) * tsc_to_ms, 0)
    return map_time_now - age_ms * f64(game.time_rate)
}

build_play_input_steps :: proc(map_time_now: f64) -> []Play_Input_Step {
    if game.mode != .PLAY || game.paused {
        return nil
    }

    k1_code, k2_code := game.input.keys[.K1], game.input.keys[.K2]
    mouse_keys := game.input.mouse_keys_enabled

    k1_held, k2_held := input.keys_prev[k1_code], input.keys_prev[k2_code]
    m1_held, m2_held := .LEFT in input.buttons_prev, .RIGHT in input.buttons_prev
    cursor_osupx := screenspace_to_playfield_osupx(input.cursor_prev)

    steps := make([dynamic]Play_Input_Step, 0, len(input.events) * 2 + 1, context.temp_allocator)
    has_last_time := false
    last_time_ms: f64

    for event in input.events {
        relevant := false

        next_k1, next_k2 := k1_held, k2_held
        next_m1, next_m2 := m1_held, m2_held
        next_cursor := cursor_osupx

        #partial switch event.kind {
        case .CURSOR_MOVED:
            next_cursor = screenspace_to_playfield_osupx(event.cursor)
            relevant = next_cursor != cursor_osupx
        case .BUTTON:
            if mouse_keys {
                if event.button == .LEFT {
                    next_m1 = event.down
                    next_cursor = screenspace_to_playfield_osupx(event.cursor)
                    relevant = true
                } else if event.button == .RIGHT {
                    next_m2 = event.down
                    next_cursor = screenspace_to_playfield_osupx(event.cursor)
                    relevant = true
                }
            }
        case .KEY:
            if event.scancode == k1_code {
                next_k1 = event.down
                next_cursor = screenspace_to_playfield_osupx(event.cursor)
                relevant = true
            } else if event.scancode == k2_code {
                next_k2 = event.down
                next_cursor = screenspace_to_playfield_osupx(event.cursor)
                relevant = true
            }
        }
        if !relevant do continue

        event_time := event_beatmap_time_ms(event.tsc, map_time_now)
        if has_last_time && event_time < last_time_ms {
            event_time = last_time_ms
        }

        pre_time := event_time - 1e-4
        if !has_last_time || pre_time > last_time_ms {
            append(&steps, Play_Input_Step{
                time_ms      = pre_time,
                cursor_osupx = cursor_osupx,
                k1_down      = k1_held || (mouse_keys && m1_held),
                k2_down      = k2_held || (mouse_keys && m2_held),
            })
        }

        k1_held, k2_held = next_k1, next_k2
        m1_held, m2_held = next_m1, next_m2
        cursor_osupx = next_cursor
        has_last_time = true
        last_time_ms = event_time

        append(&steps, Play_Input_Step{
            time_ms      = event_time,
            cursor_osupx = cursor_osupx,
            k1_down      = k1_held || (mouse_keys && m1_held),
            k2_down      = k2_held || (mouse_keys && m2_held),
        })
    }

    append(&steps, Play_Input_Step{
        time_ms      = map_time_now,
        cursor_osupx = screenspace_to_playfield_osupx(input.cursor),
        k1_down      = k1_held || (mouse_keys && m1_held),
        k2_down      = k2_held || (mouse_keys && m2_held),
    })
    return steps[:]
}

// note(isak): judges every controller down-edge of this frame at its own timestamp, with the cursor where it was
process_hittesting_event_walk :: proc(visible_hobjs: []Hitobject, map_time_now: f64) {
    k1_code, k2_code := game.input.keys[.K1], game.input.keys[.K2]
    mouse_keys := game.input.mouse_keys_enabled

    k1_held, k2_held := input.keys_prev[k1_code], input.keys_prev[k2_code]
    m1_held, m2_held := .LEFT in input.buttons_prev, .RIGHT in input.buttons_prev

    controller_down :: proc(key_held, button_held, mouse_keys: bool) -> bool {
        return key_held || (mouse_keys && button_held)
    }
    k1_down_since_tsc, k2_down_since_tsc := min(i64), min(i64)

    for event in input.events {
        k1_was_down := controller_down(k1_held, m1_held, mouse_keys)
        k2_was_down := controller_down(k2_held, m2_held, mouse_keys)

        pressed_key: int
        #partial switch event.kind {
        case .BUTTON:
            if event.button == .LEFT {
                if event.down && mouse_keys && !k1_held do pressed_key = 1
                m1_held = event.down
            } else if event.button == .RIGHT {
                if event.down && mouse_keys && !k2_held do pressed_key = 2
                m2_held = event.down
            }
        case .KEY:
            if event.scancode == k1_code {
                if event.down && !(mouse_keys && m1_held) do pressed_key = 1
                k1_held = event.down
            } else if event.scancode == k2_code {
                if event.down && !(mouse_keys && m2_held) do pressed_key = 2
                k2_held = event.down
            }
        }
        if !k1_was_down && controller_down(k1_held, m1_held, mouse_keys) do k1_down_since_tsc = event.tsc
        if !k2_was_down && controller_down(k2_held, m2_held, mouse_keys) do k2_down_since_tsc = event.tsc
        if pressed_key == 0 do continue

        // note(isak): lazer's rule against holding one key through sliders while tapping heads with the other.
        // the other key only counts as held from before when it went down strictly earlier, so both keys
        // landing together never lock
        other_was_down       := k2_was_down if pressed_key == 1 else k1_was_down
        other_down_since_tsc := k2_down_since_tsc if pressed_key == 1 else k1_down_since_tsc
        held_before_press    := other_was_down && other_down_since_tsc < event.tsc
        slider_locked_key    := pressed_key if held_before_press else 0

        press_time := event_beatmap_time_ms(event.tsc, map_time_now)
        check_controller_press(visible_hobjs, press_time, screenspace_to_playfield_osupx(event.cursor), slider_locked_key)
    }
}

// returns whether key_num (1 or 2) was freshly pressed this frame, applying mouse_keys exclusion
controller_key_pressed :: proc(key_num: int) -> bool {
    if key_num == 1 {
        if game.input.mouse_keys_enabled {
            return button_is_pressed(game.input.k1) && !button_is_down(game.input.m1) ||
                   button_is_pressed(game.input.m1) && !button_is_down(game.input.k1)
        }
        return button_is_pressed(game.input.k1)
    } else {
        if game.input.mouse_keys_enabled {
            return button_is_pressed(game.input.k2) && !button_is_down(game.input.m2) ||
                   button_is_pressed(game.input.m2) && !button_is_down(game.input.k2)
        }
        return button_is_pressed(game.input.k2)
    }
}

// returns whether key_num (1 or 2) is currently held
controller_key_down :: proc(key_num: int) -> bool {
    if key_num == 1 {
        return button_is_down(game.input.k1) || button_is_down(game.input.m1)
    } else {
        return button_is_down(game.input.k2) || button_is_down(game.input.m2)
    }
}

// returns which key (1 or 2) was freshly pressed this frame, 0 if neither
pressed_controller_key :: proc() -> int {
    if controller_key_pressed(1) do return 1
    if controller_key_pressed(2) do return 2
    return 0
}

//////////////////////////////////////////////////////
// note(isak): per-mode input handlers

rebindable_input_key_code :: proc(key: Rebindable_Input_Key) -> cstring {
    return sdl.GetScancodeName(game.input.keys[key])
}


handle_play_input_events :: proc() {
    if key_is_pressed(.ESCAPE) && !game.tournament_client {
        exit_time := game.mode_seek_time_on_switch if .PRACTICE in game.mods else beatmap_music_time_ms(&game.beatmap)
        game_switch_mode(.EDITOR, exit_time)
    }
    if key_is_pressed(game.input.keys[.QUICK_RETRY]) && !game.tournament_client && game.mode_switching_to == .NONE {
        game_switch_mode(.PLAY, game.mode_seek_time_on_switch)
    }
    
    offset_step_ms := key_mod_shift() ? 1 : 5
    if key_is_pressed(game.input.keys[.OFFSET_UP]) {
        universal_offset_adjust(offset_step_ms)
    }
    if key_is_pressed(game.input.keys[.OFFSET_DOWN]) {
        universal_offset_adjust(-offset_step_ms)
    }
    
    if key_is_pressed(.PAGEUP) {
        game.time_rate *= 1.5
        sound_set_speed(&game.beatmap.music, game.time_rate)
    }
    if key_is_pressed(.PAGEDOWN) {
        game.time_rate /= 1.5
        sound_set_speed(&game.beatmap.music, game.time_rate)
    }
    
    k1_code, k2_code := game.input.keys[.K1], game.input.keys[.K2]
    game.input.k1 = key_state(k1_code)
    game.input.k2 = key_state(k2_code)
    game.input.m1 = mouse_button_state(.LEFT) if game.input.mouse_keys_enabled else {}
    game.input.m2 = mouse_button_state(.RIGHT) if game.input.mouse_keys_enabled else {}
    
    wants_cursor_moved  := lua_cares_about_event(.ON_CURSOR_MOVED)
    wants_key_down      := lua_cares_about_event(.ON_KEY_DOWN)
    wants_key_up        := lua_cares_about_event(.ON_KEY_UP)
    wants_ctrl_pressed  := lua_cares_about_event(.ON_CONTROLLER_PRESSED)
    wants_ctrl_released := lua_cares_about_event(.ON_CONTROLLER_RELEASED)

    final_mouse_pos := screenspace_to_playfield_osupx(input.cursor)
    if wants_cursor_moved || wants_key_down || wants_key_up || wants_ctrl_pressed || wants_ctrl_released {
        cur_mouse_pos := game.input.mouse_pos
        for event in input.events {
            event_pos := screenspace_to_playfield_osupx(event.cursor)
            #partial switch event.kind {
            case .CURSOR_MOVED:
                if event_pos != cur_mouse_pos {
                    cur_mouse_pos = event_pos
                    game.input.mouse_pos = event_pos
                    if wants_cursor_moved do lua_beatmap_on_cursor_moved(event_pos)
                }

            case .KEY:
                game.input.mouse_pos = event_pos
                if event.down {
                    if wants_key_down do lua_beatmap_on_key_pressed(event.scancode)
                    if wants_ctrl_pressed {
                        if event.scancode == k1_code do lua_beatmap_on_controller_pressed("k1")
                        if event.scancode == k2_code do lua_beatmap_on_controller_pressed("k2")
                    }
                } else {
                    if wants_key_up do lua_beatmap_on_key_released(event.scancode)
                    if wants_ctrl_released {
                        if event.scancode == k1_code do lua_beatmap_on_controller_released("k1")
                        if event.scancode == k2_code do lua_beatmap_on_controller_released("k2")
                    }
                }

            case .BUTTON:
                game.input.mouse_pos = event_pos
                if game.input.mouse_keys_enabled {
                    if event.down && wants_ctrl_pressed {
                        if event.button == .LEFT  do lua_beatmap_on_controller_pressed("m1")
                        if event.button == .RIGHT do lua_beatmap_on_controller_pressed("m2")
                    } else if !event.down && wants_ctrl_released {
                        if event.button == .LEFT  do lua_beatmap_on_controller_released("m1")
                        if event.button == .RIGHT do lua_beatmap_on_controller_released("m2")
                    }
                }
            }
        }
        if wants_cursor_moved && final_mouse_pos != cur_mouse_pos {
            game.input.mouse_pos = final_mouse_pos
            lua_beatmap_on_cursor_moved(final_mouse_pos)
        }
    }
    game.input.mouse_pos = final_mouse_pos
}

EDITOR_BEAT_DIVISOR :: 4

handle_editor_input_events :: proc() {
    game.input.mouse_pos = screenspace_to_playfield_osupx(input.cursor)

    steps := 0
    if !app.ui_wants_mouse {
        steps = -int(math.round(input.scroll)) // scroll up (>0) seeks backward
    }

    if !app.ui_wants_keyboard {
        ctrl  := key_mod_ctrl()
        shift := key_mod_shift()

        if key_is_pressed(.ESCAPE) || key_is_pressed(.SPACE) {
            if !audio.ready {
                notify_warn("no audio device - playback is locked")
            } else {
                beatmap_pause(&game.beatmap, !game.paused)
            }
        }
        if key_is_pressed(.F5) && !ctrl {
            seek_time: f64
            if shift && len(game.beatmap.hitobjects) > 0 {
                preempt_ms := game.beatmap.hitobjects[0].custom_preempt_ms
                if preempt_ms == 0 {
                    preempt_ms = game.beatmap.preempt_ms
                }
                preempt_ms = clamp(preempt_ms, 600, 1800)
                seek_time = game.beatmap.hitobjects[0].start_time_ms - preempt_ms
            } else {
                seek_time = beatmap_music_time_ms(&game.beatmap)
            }
            game_switch_mode(.PLAY, seek_time)
        }
        if key_is_pressed(.R) && !ctrl {
            beatmap_open(game.beatmap.map_reference, keep_position = true, reload_assets = !shift)
        }
        
        if key_is_pressed(.HOME) {
            game.time_rate = 1
            sound_set_speed(&game.beatmap.music, game.time_rate)
        }
        if key_is_pressed(.PAGEUP) {
            game.time_rate *= 1.5
            sound_set_speed(&game.beatmap.music, game.time_rate)
        }
        if key_is_pressed(.PAGEDOWN) {
            game.time_rate /= 1.5
            sound_set_speed(&game.beatmap.music, game.time_rate)
        }
        
        if key_is_pressed(.Z) && !ctrl {
            if len(game.beatmap.hitobjects) > 0 &&
               !f64_within(beatmap_music_time_ms(&game.beatmap), game.beatmap.hitobjects[0].start_time_ms, 3) {
                editor_seek(&game.beatmap, game.beatmap.hitobjects[0].start_time_ms)
            }
            else {
                editor_seek(&game.beatmap, game.beatmap.start_time_ms)
            }
        }

        if ctrl {
            if key_is_pressed(.LEFT)  do editor_seek_bookmark(&game.beatmap, -1)
            if key_is_pressed(.RIGHT) do editor_seek_bookmark(&game.beatmap, +1)
            if key_is_pressed(.O)     do file_dialog_open_osu()
            if key_is_pressed(.V)     do editor_seek_to_clipboard_timestamp(&game.beatmap)
            if key_is_pressed(.C) {
                if shift {
                    editor_copy_playhead_timestamp(&game.beatmap)
                } else {
                    editor_copy_playhead_ms(&game.beatmap)
                }
            }
        } else {
            if key_is_pressed(.LEFT)  do steps -= 1
            if key_is_pressed(.RIGHT) do steps += 1
        }
    }

    if steps != 0 do editor_scrub_steps(&game.beatmap, steps)
}

handle_menu_input_events :: proc() {
    if app.ui_wants_keyboard do return

    if key_is_pressed(.S) {
        if key_mod_ctrl() && key_mod_shift() && key_mod_alt() {
            skin_path := strings.clone(game.active_skin.path, context.temp_allocator)
            skin_rebind(skin_path)
        }
    }
}

handle_key_rebinding :: proc() {
    target := game.input.rebinding_key
    if target == .NONE do return

    for event in input.events {
        if event.kind != .KEY || !event.down do continue

        scancode := event.scancode
        input_swallow_key(scancode)
        game.input.rebinding_key = .NONE

        if scancode == .ESCAPE || scancode == .UNKNOWN do return

        previous := game.input.keys[target]
        for other in Rebindable_Input_Key {
            if other == .NONE || other == target do continue
            if game.input.keys[other] == scancode {
                game.input.keys[other] = previous
                game.user_config.keys[other] = previous
            }
        }

        game.input.keys[target] = scancode
        game.user_config.keys[target] = scancode
        return
    }
}

handle_universal_input_events :: proc() {
    if key_mod_alt() && key_is_pressed(.RETURN) {
        window_cycle_mode(window.mode)
        input_swallow_key(.RETURN)
    }

    if !app.ui_wants_text_input {
        toggle_code := game.input.keys[.TOGGLE_MOUSE_KEYS]
        if toggle_code != .UNKNOWN && key_is_pressed(toggle_code) {
            game.input.mouse_keys_enabled = !game.input.mouse_keys_enabled
            game.user_config.mouse_keys_enabled = game.input.mouse_keys_enabled
            notify_warn("mouse keys enabled" if game.input.mouse_keys_enabled else "mouse keys disabled")
            input_swallow_key(toggle_code)
        }
    }
}
