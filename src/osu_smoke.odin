package inso

import "core:math"
import "core:math/linalg"
import "core:math/rand"

// note(isak): a port of lazer's SmokeSegment/SmokeContainer: smoke lives in playfield space beneath
// followpoints and hitobjects, on the gameplay clock. a held smoke key lays points along the cursor
// path, fading out over INITIAL_FADE_S. on release, the segment's last INITIAL_FADE_S of points
// flare back in and fade out over FINAL_FADE_S, staggered along the path by the two speed divisors.
SMOKE_INITIAL_FADE_S   :: 4.0
SMOKE_INITIAL_ALPHA    :: f32(0.6)
SMOKE_REFADE_IN_SPEED  :: 3.0
SMOKE_REFADE_IN_S      :: 0.05
SMOKE_FINAL_FADE_SPEED :: 2.0
SMOKE_FINAL_FADE_S     :: 8.0

SMOKE_SCALE_S            :: 1.2
SMOKE_INITIAL_SCALE      :: f32(0.65)
SMOKE_ROTATION_S         :: 0.5
SMOKE_MAX_ROTATION_DRIFT :: f32(0.25)
SMOKE_SETTLE_S           :: max(SMOKE_SCALE_S, SMOKE_ROTATION_S)

SMOKE_HALF_EXTENT_OSUPX_PER_TEXTURE_PX :: f32(0.165)
SMOKE_POINT_INTERVAL_PER_HALF_EXTENT   :: f32(7.0 / 8.0)

// note(isak): skins disable smoke with a 1x1 cursor-smoke.png, which would otherwise spawn a point
// every seventh of an osupx
SMOKE_MIN_TEXTURE_PX :: 4

SMOKE_MAX_POINTS :: 32768

Smoke_Point :: struct {
    pos_osupx: vec2,
    angle, rotation_drift: f32,
    spawned_at_s: f64,
    segment_started_s, segment_released_s: f64,
}

// note(isak): the live points, oldest first. with infinite smoke, points that have finished
// animating get baked into the SMOKE canvas and leave the ring, so it only ever holds the last
// SMOKE_SETTLE_S of smoke and the frame cost stays flat however much has been drawn.
smoke: struct {
    points: [SMOKE_MAX_POINTS]Smoke_Point,
    head, count: int,

    held: bool,
    segment_started_s: f64,
    last_pos_osupx: vec2,
    distance_since_point: f32,

    screenshot_pending: bool,
}

smoke_point :: proc(i: int) -> ^Smoke_Point {
    return &smoke.points[(smoke.head + i) %% SMOKE_MAX_POINTS]
}

smoke_pop_front :: proc(n: int) {
    smoke.head = (smoke.head + n) %% SMOKE_MAX_POINTS
    smoke.count -= n
}

smoke_push :: proc(pos_osupx: vec2, now: f64) {
    if smoke.count == SMOKE_MAX_POINTS do smoke_pop_front(1)
    smoke_point(smoke.count)^ = {
        pos_osupx          = pos_osupx,
        angle              = rand.float32_range(0, math.TAU),
        rotation_drift     = rand.float32_range(-SMOKE_MAX_ROTATION_DRIFT, SMOKE_MAX_ROTATION_DRIFT),
        spawned_at_s       = now,
        segment_started_s  = smoke.segment_started_s,
        segment_released_s = math.inf_f64(1),
    }
    smoke.count += 1
}

smoke_clear :: proc() {
    smoke.head, smoke.count = 0, 0
    smoke.held = false
    smoke.screenshot_pending = false
    fbo_clear(&window.framebuffers[.SMOKE])
}

smoke_point_released :: proc(p: Smoke_Point) -> bool {
    return p.segment_released_s < math.inf_f64(1)
}

// note(isak): like lazer, the press itself lays no point; the first lands where the cursor was
// pressed once it has moved a full interval
smoke_press :: proc(pos_osupx: vec2, now: f64) {
    smoke.held = true
    smoke.segment_started_s = now
    smoke.last_pos_osupx = pos_osupx
    smoke.distance_since_point = 0
}

smoke_release :: proc(now: f64) {
    smoke.held = false
    for i := smoke.count - 1; i >= 0; i -= 1 {
        p := smoke_point(i)
        if smoke_point_released(p^) do break
        p.segment_released_s = now
    }
}

smoke_add_position :: proc(pos_osupx: vec2, now: f64, interval: f32) {
    delta := pos_osupx - smoke.last_pos_osupx
    dist := linalg.length(delta)
    smoke.last_pos_osupx = pos_osupx
    if dist == 0 do return

    smoke.distance_since_point += dist
    count := int(smoke.distance_since_point / interval)
    if count == 0 do return

    dir := delta / dist
    first := pos_osupx - dir * (smoke.distance_since_point - interval)
    for i in max(0, count - SMOKE_MAX_POINTS)..<count {
        smoke_push(first + dir * interval * f32(i), now)
    }
    smoke.distance_since_point = math.mod(smoke.distance_since_point, interval)
}

smoke_clock_s :: proc() -> f64 {
    return beatmap_music_time_ms(&game.beatmap) / 1000
}

smoke_process_input :: proc(now: f64, interval: f32) {
    smoke_key := game.input.keys[.SMOKE]
    allowed := game.mode == .PLAY && game.input.rebinding_key == .NONE && interval > 0
    now_wall_s := time_s_since_beginning_of_program()

    for event in input.events {
        wall_age_s := now_wall_s - input_event_time_s(event, now_wall_s)
        event_s := now - wall_age_s * f64(game.time_rate)
        #partial switch event.kind {
        case .KEY:
            if event.scancode != smoke_key do continue
            if event.down && !smoke.held && allowed {
                smoke_press(screenspace_to_playfield_osupx(event.cursor), event_s)
            } else if !event.down && smoke.held {
                smoke_release(event_s)
            }
        case .CURSOR_MOVED:
            if smoke.held do smoke_add_position(screenspace_to_playfield_osupx(event.cursor), event_s, interval)
        }
    }

    cursor_osupx := screenspace_to_playfield_osupx(input.cursor)
    wants_held := allowed && key_is_down(smoke_key)
    if wants_held && !smoke.held do smoke_press(cursor_osupx, now)
    if !wants_held && smoke.held do smoke_release(now)
    if smoke.held do smoke_add_position(cursor_osupx, now, interval)
}

// note(isak): only the segment's last INITIAL_FADE_S of points linger past release; older ones
// have already faded out for good
smoke_first_lingering_s :: proc(p: Smoke_Point) -> f64 {
    lingering_s := min(SMOKE_INITIAL_FADE_S, p.segment_released_s - p.segment_started_s)
    return p.segment_released_s - lingering_s
}

smoke_point_expired :: proc(p: Smoke_Point, now: f64) -> bool {
    if !smoke_point_released(p) do return now - p.spawned_at_s >= SMOKE_INITIAL_FADE_S

    first_lingering_s := smoke_first_lingering_s(p)
    if p.spawned_at_s < first_lingering_s do return true

    along_lingering_s := p.spawned_at_s - first_lingering_s
    final_fade_s := now - p.segment_released_s - along_lingering_s / SMOKE_FINAL_FADE_SPEED
    return final_fade_s >= SMOKE_FINAL_FADE_S
}

smoke_point_alpha :: proc(p: Smoke_Point, now: f64) -> f32 {
    if .INFINITE_SMOKE in game.mods do return SMOKE_INITIAL_ALPHA

    initial_fade_s := min(now, p.segment_released_s) - p.spawned_at_s
    alpha := (1 - f32(clamp(initial_fade_s / SMOKE_INITIAL_FADE_S, 0, 1))) * SMOKE_INITIAL_ALPHA
    if !smoke_point_released(p) do return alpha

    first_lingering_s := smoke_first_lingering_s(p)
    if p.spawned_at_s < first_lingering_s do return alpha

    since_release_s := now - p.segment_released_s
    along_lingering_s := p.spawned_at_s - first_lingering_s

    final_fade_s := since_release_s - along_lingering_s / SMOKE_FINAL_FADE_SPEED
    if final_fade_s > 0 {
        return 1 - f32(math.pow(clamp(final_fade_s / SMOKE_FINAL_FADE_S, 0, 1), 5))
    }

    refade_in_s := since_release_s - along_lingering_s / SMOKE_REFADE_IN_SPEED
    if along_lingering_s > 0 && refade_in_s > 0 {
        alpha += ease_out_quint(refade_in_s / SMOKE_REFADE_IN_S) * (1 - alpha)
    }
    return alpha
}

ease_out_quint :: proc(t: f64) -> f32 {
    return f32(1 - math.pow(1 - clamp(t, 0, 1), 5))
}

smoke_point_half_extent_osupx :: proc() -> vec2 {
    if window.skin_textures[.CURSOR_SMOKE].tex_id == 0 do return {}
    texture_px := game.active_skin.elements[.CURSOR_SMOKE].metrics
    if texture_px.x < SMOKE_MIN_TEXTURE_PX do return {}
    return texture_px * SMOKE_HALF_EXTENT_OSUPX_PER_TEXTURE_PX
}

smoke_draw_point :: proc(p: Smoke_Point, now: f64, half_extent_osupx: vec2, alpha: f32) {
    age_s := now - p.spawned_at_s
    scale := math.lerp(SMOKE_INITIAL_SCALE, 1, ease_out_quint(age_s / SMOKE_SCALE_S))
    angle := p.angle + p.rotation_drift * ease_out_quint(age_s / SMOKE_ROTATION_S)
    size := 2 * half_extent_osupx * scale
    r_draw_layout_rect(&window.renderer.quad_geometry, {p.pos_osupx.x, p.pos_osupx.y, size.x, size.y}, .CENTER,
        with_alpha(color_white, alpha), skin_texture(.CURSOR_SMOKE), angle)
}

// note(isak): the canvas is the window as the unscripted playfield transform sees it, so it maps
// 1:1 onto the screen until a script moves the playfield, and then it moves (and resamples) with it
smoke_canvas_px_per_osupx_and_center :: proc() -> (px_per_osupx: f32, playfield_center_px: vec2) {
    px_per_osupx = PLAYFIELD_BASE_sCALE * window.rect.h / PLAYFIELD_SIZE_OSUPX
    playfield_center_px = vec2{window.rect.w, window.rect.h} * 0.5 + PLAYFIELD_BASE_TRANSLATION_OSUPX * px_per_osupx
    return
}

smoke_canvas_px_from_osupx :: proc() -> mat3 {
    px_per_osupx, playfield_center_px := smoke_canvas_px_per_osupx_and_center()
    playfield_origin := mat3{
        1, 0, -PLAYFIELD_SIZE_OSUPX * 0.5,
        0, 1, -PLAYFIELD_SIZE_OSUPX * 0.5,
        0, 0,  1,
    }
    return mat3_affine(playfield_center_px, px_per_osupx, 0) * playfield_origin
}

smoke_canvas_rect_osupx :: proc() -> Rect {
    px_per_osupx, playfield_center_px := smoke_canvas_px_per_osupx_and_center()
    top_left := PLAYFIELD_SIZE_OSUPX * 0.5 - playfield_center_px / px_per_osupx
    return {top_left.x, top_left.y, window.rect.w / px_per_osupx, window.rect.h / px_per_osupx}
}

// note(isak): the canvas holds the premultiplied sum of every baked quad, so compositing it with
// one-one additive matches drawing those quads straight onto the scene
smoke_bake_settled :: proc(now: f64, half_extent_osupx: vec2) {
    settled_count := 0
    for settled_count < smoke.count && now - smoke_point(settled_count).spawned_at_s >= SMOKE_SETTLE_S {
        settled_count += 1
    }
    if settled_count == 0 do return

    layer_scissor := window.renderer.current_scissor
    canvas_transform := transform_to_mat3(window.screenspace_transform) * smoke_canvas_px_from_osupx()

    r_bind_framebuffer({ write = builtin_framebuffer(.SMOKE) })
    r_reset_scissor_mode()
    r_push_transform(mat3_to_transform(canvas_transform))
    for i in 0..<settled_count {
        smoke_draw_point(smoke_point(i)^, now, half_extent_osupx, SMOKE_INITIAL_ALPHA)
    }
    r_bind_framebuffer(r_layer_framebuffer(.HITOBJECTS))
    _r_push_scissor(layer_scissor)
    r_push_transform(game.playfield_transform)

    smoke_pop_front(settled_count)
}

smoke_update_and_draw :: proc() {
    now := smoke_clock_s()
    half_extent_osupx := smoke_point_half_extent_osupx()
    smoke_process_input(now, half_extent_osupx.x * SMOKE_POINT_INTERVAL_PER_HALF_EXTENT)

    infinite_smoke := .INFINITE_SMOKE in game.mods
    if !infinite_smoke {
        for smoke.count > 0 && smoke_point_expired(smoke_point(0)^, now) do smoke_pop_front(1)
        if smoke.count == 0 do return
    }

    previous_pipeline := window.renderer.current_pipeline
    r_bind_pipeline({ pipeline = builtin_pipeline_slot(.QUAD_ADDITIVE) })

    if infinite_smoke {
        smoke_bake_settled(now, half_extent_osupx)
        r_bind_pipeline({ pipeline = builtin_pipeline_slot(.QUAD_PREMULTIPLIED_ADDITIVE) })
        r_draw_rect(&window.renderer.quad_geometry, smoke_canvas_rect_osupx(), color_white, builtin_texture(.SMOKE))
        r_bind_pipeline({ pipeline = builtin_pipeline_slot(.QUAD_ADDITIVE) })
    }

    for i in 0..<smoke.count {
        p := smoke_point(i)^
        alpha := smoke_point_alpha(p, now)
        if alpha <= 0 do continue
        smoke_draw_point(p, now, half_extent_osupx, alpha)
    }

    r_bind_pipeline(previous_pipeline)
}

smoke_capture_completion_screenshot_if_pending :: proc() {
    if !smoke.screenshot_pending do return
    smoke.screenshot_pending = false
    screenshot_capture_back_buffer()
}
