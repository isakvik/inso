local SECONDS_PER_ROLL = mod_setting_slider("seconds per roll", 15, 1, 60)
local CLOCKWISE = mod_setting_toggle("clockwise", true)

local DIRECTION = CLOCKWISE and 1 or -1
local SCALE_THAT_FITS_EVERY_ANGLE = 384 / 512
local SHIFT_TO_SCREEN_CENTER_OSUPX = -8

function on_init()
    Playfield.set_scale(SCALE_THAT_FITS_EVERY_ANGLE)
    Playfield.set_translation(0, SHIFT_TO_SCREEN_CENTER_OSUPX)
end

function on_update(time_ms)
    local rolls = time_ms / 1000 / SECONDS_PER_ROLL
    Playfield.set_rotation(rolls * 2 * math.pi * DIRECTION)
end
