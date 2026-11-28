package inso

import "core:math"
import "core:strings"
import sdl "vendor:sdl3"


game_input_intent :: proc() -> Input_Intent {
    return {
        // todo(isak): disable raw input in the editor once menu mode is a thing, like stable
        capture_cursor = game.user_config.raw_input_enabled && game.input.rebinding_key == .NONE,
        confine_cursor = game.mode == .PLAY,
        show_os_cursor = game.mode == .EDITOR,
        block_hotkeys  = game.mode == .PLAY,
    }
}

// note(isak): judges every controller down-edge of this frame at its own timestamp, with the cursor where it was
process_hittesting_event_walk :: proc(visible_hobjs: []Hitobject, map_time_now: f64) {
    tsc_to_ms := 1000.0 / f64(_rdtsc_frequency)
    k1_code, k2_code := game.input.keys[.K1], game.input.keys[.K2]
    mouse_keys := game.input.mouse_keys_enabled

    k1_held, k2_held := input.keys_prev[k1_code], input.keys_prev[k2_code]
    m1_held, m2_held := .LEFT in input.buttons_prev, .RIGHT in input.buttons_prev

    for event in input.events {
        pressed: bool
        #partial switch event.kind {
        case .BUTTON:
            if event.button == .LEFT {
                pressed = event.down && mouse_keys && !k1_held
                m1_held = event.down
            } else if event.button == .RIGHT {
                pressed = event.down && mouse_keys && !k2_held
                m2_held = event.down
            }
        case .KEY:
            if event.scancode == k1_code {
                pressed = event.down && !(mouse_keys && m1_held)
                k1_held = event.down
            } else if event.scancode == k2_code {
                pressed = event.down && !(mouse_keys && m2_held)
                k2_held = event.down
            }
        }
        if !pressed do continue

        // note(isak): the music clock is frozen while paused, so a real-time age has nothing to offset from
        press_time := map_time_now
        if !game.paused {
            age_ms := f64(game.frame_clock_tsc - event.tsc) * tsc_to_ms
            press_time = map_time_now - age_ms * f64(game.time_rate)
        }
        check_controller_press(visible_hobjs, press_time, screenspace_to_playfield_osupx(event.cursor))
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
    
    if key_is_pressed(.KP_PLUS) {
        game.user_config.universal_offset_ms += key_is_down(.LSHIFT) ? 1 : 5
    }
    if key_is_pressed(.KP_MINUS) {
        game.user_config.universal_offset_ms -= key_is_down(.LSHIFT) ? 1 : 5
    }
    
    if key_is_pressed(.PAGEUP) {
        game.time_rate *= 1.5
        sound_set_speed(&game.beatmap.music, game.time_rate)
    }
    if key_is_pressed(.PAGEDOWN) {
        game.time_rate /= 1.5
        sound_set_speed(&game.beatmap.music, game.time_rate)
    }
    
    game.input.k1 = key_state(game.input.keys[.K1])
    game.input.k2 = key_state(game.input.keys[.K2])
    game.input.m1 = mouse_button_state(.LEFT) if game.input.mouse_keys_enabled else {}
    game.input.m2 = mouse_button_state(.RIGHT) if game.input.mouse_keys_enabled else {}
    
    old_mouse_pos := game.input.mouse_pos
    game.input.mouse_pos = screenspace_to_playfield_osupx(input.cursor)
    
    if lua_cares_about_event(.ON_CURSOR_MOVED) && game.input.mouse_pos != old_mouse_pos {
        lua_beatmap_on_cursor_moved(game.input.mouse_pos)
    }

    if lua_cares_about_event(.ON_KEY_DOWN) {
        for code in sdl.Scancode {
            if key_is_pressed(code) do lua_beatmap_on_key_pressed(code)
        }
    }
    if lua_cares_about_event(.ON_KEY_UP) {
        for code in sdl.Scancode {
            if key_is_released(code) do lua_beatmap_on_key_released(code)
        }
    }
    if lua_cares_about_event(.ON_CONTROLLER_PRESSED) {
        if button_is_pressed(game.input.k1) do lua_beatmap_on_controller_pressed("k1")
        if button_is_pressed(game.input.k2) do lua_beatmap_on_controller_pressed("k2")
        if button_is_pressed(game.input.m1) do lua_beatmap_on_controller_pressed("m1")
        if button_is_pressed(game.input.m2) do lua_beatmap_on_controller_pressed("m2")
    }
    if lua_cares_about_event(.ON_CONTROLLER_RELEASED) {
        if button_is_released(game.input.k1) do lua_beatmap_on_controller_released("k1")
        if button_is_released(game.input.k2) do lua_beatmap_on_controller_released("k2")
        if button_is_released(game.input.m1) do lua_beatmap_on_controller_released("m1")
        if button_is_released(game.input.m2) do lua_beatmap_on_controller_released("m2")
    }
}

EDITOR_BEAT_DIVISOR :: 4

handle_editor_input_events :: proc() {
    if key_is_pressed(.ESCAPE) || key_is_pressed(.SPACE) {
        if !audio.ready {
            notify_warn("no audio device - playback is locked")
        } else {
            beatmap_pause(&game.beatmap, !game.paused)
        }
    }
    if key_is_pressed(.F5) && !key_is_down(.LCTRL) {
        seek_time: f64
        if key_is_down(.LSHIFT) && len(game.beatmap.hitobjects) > 0 {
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
    if key_is_pressed(.R) {
        beatmap_open(game.beatmap.map_reference, keep_position = true, reload_assets = !key_is_down(.LSHIFT))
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
    
    if key_is_pressed(.Z) {
        if len(game.beatmap.hitobjects) > 0 &&
           !f64_within(beatmap_music_time_ms(&game.beatmap), game.beatmap.hitobjects[0].start_time_ms, 3) {
            editor_seek(&game.beatmap, game.beatmap.hitobjects[0].start_time_ms)
        }
        else {
            editor_seek(&game.beatmap, game.beatmap.start_time_ms)
        }
    }

    if key_is_down(.LCTRL) {
        if key_is_pressed(.LEFT)  do editor_seek_bookmark(&game.beatmap, -1)
        if key_is_pressed(.RIGHT) do editor_seek_bookmark(&game.beatmap, +1)
        if key_is_pressed(.O)     do file_dialog_open_osu()
        if key_is_pressed(.V)     do editor_seek_to_clipboard_timestamp(&game.beatmap)
        if key_is_pressed(.C) {
            if key_is_down(.LSHIFT) {
                editor_copy_playhead_timestamp(&game.beatmap)
            } else {
                editor_copy_playhead_ms(&game.beatmap)
            }
        }
    }

    if !app.ui_wants_mouse {
        steps := -int(math.round(input.scroll)) // scroll up (>0) seeks backward
        if !key_is_down(.LCTRL) {
            if key_is_pressed(.LEFT)  do steps -= 1
            if key_is_pressed(.RIGHT) do steps += 1
        }

        if steps != 0 do editor_scrub_steps(&game.beatmap, steps)
    }
    
    game.input.mouse_pos = screenspace_to_playfield_osupx(input.cursor)
}

handle_menu_input_events :: proc() {
    if key_is_pressed(.S) {
        if key_is_down(.LCTRL) && key_is_down(.LSHIFT) && key_is_down(.LALT) {
            skin_path := strings.clone(game.active_skin.path, context.temp_allocator)
            skin_rebind(skin_path)
        }
    }
}

handle_key_rebinding :: proc() {
    if game.input.rebinding_key == .NONE do return

    for event in input.events {
        if event.kind != .KEY || !event.down do continue

        game.input.keys[game.input.rebinding_key] = event.scancode
        game.user_config.keys[game.input.rebinding_key] = event.scancode
        input_swallow_key(event.scancode)
        game.input.rebinding_key = .NONE
        return
    }
}

handle_universal_input_events :: proc() {
    if key_is_pressed(.F10) {
        game.input.mouse_keys_enabled = !game.input.mouse_keys_enabled
        game.user_config.mouse_keys_enabled = game.input.mouse_keys_enabled
        notify_warn("mouse keys enabled" if game.input.mouse_keys_enabled else "mouse keys disabled")
    }
}
