local COMBOS_AT_ONCE = mod_setting_slider("combos at once", 1, 1, 8, 1)
local APPROACH_CIRCLE_START_SCALE = 4

local function every_hitobject()
    return Hitobject.get_in_range_ms(-1e9, 1e9)
end

local function approach_at_normal_speed(normal_preempt, frozen_preempt)
    local normal_shrink = APPROACH_CIRCLE_START_SCALE - 1
    local start_scale = 1 + normal_shrink * frozen_preempt / normal_preempt
    return Animation.new():scale(0, 1, start_scale, start_scale, 1, 1)
end

function on_init()
    local combo_count = 0
    local freeze_start_ms = 0
    for _, hobj in ipairs(every_hitobject()) do
        if hobj:get_combo_number() == 1 then
            if combo_count % COMBOS_AT_ONCE == 0 then
                freeze_start_ms = hobj:get_start_time()
            end
            combo_count = combo_count + 1
        end
        local normal_preempt = hobj:get_preempt()
        local frozen_preempt = normal_preempt + hobj:get_start_time() - freeze_start_ms
        hobj:set_preempt(frozen_preempt)
        hobj:set_approach_animation(approach_at_normal_speed(normal_preempt, frozen_preempt))
    end
end
