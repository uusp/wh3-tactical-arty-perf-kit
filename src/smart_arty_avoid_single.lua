-- !smart_arty_avoid_single.pack
-- Non-intrusive Fire-at-Will target filter for canister/shotgun & splash artillery units.
-- Redirects passive Fire-at-Will shots away from single-entity / low-model units (<=12 men)
-- onto dense multi-entity formations (>=24 men) within current range and firing arc,
-- while 100% respecting manual player focus-fire orders and preserving Guard Mode.

if not bm or type(bm.register_phase_change_callback) ~= "function" then
    return
end

local CHECK_INTERVAL_MS = 1800
local LOW_ENTITY_THRESHOLD = 12
local MIN_BLOB_ENTITIES = 24
local ARC_COS_LIMIT = 0.73 -- ~43 deg half-angle (fits standard 90-100 deg artillery/gun arcs without carriage shuffle)
local ARC_KEEP_COS_LIMIT = 0.64 -- ~50 deg half-angle before releasing script target back to idle FAW
local ECHO_WINDOW_MS = 800

local SPLASH_OR_SHOTGUN_PATTERNS = {
    -- Flamethrowers & Explosive Grenade / Poison-Wind troops (verified via db.pack main_units_tables & projectiles_tables)
    "penhuobing", "irondrake", "warpfire", "flamer",
    "outriders_1", "gunnery_mob_bombers", "deck_droppers_bombers", "globadier", "poison_wind",
    -- Indirect / Explosive Splash Artillery (excludes single-bolt snipers & multi-pellet direct anti-large monster-melters like iron_hail/blunderbuss/organ_gun)
    "rocket", "fire_rain", "helstorm", "sky_junk",
    "mortar", "dreadquake", "avalanche", "queen_bess",
    "flame_cannon", "magma_cannon",
    "plagueclaw", "trebuchet", "grudge_thrower", "rock_lobber",
    "screaming_skull", "casket", "hellcannon"
}

local SPLASH_EXCLUDE_PATTERNS = {
    "irondrakes_2",     -- Trollhammer Torpedo (anti-large sniper)
    "exalted_flamer"    -- Exalted Flamer of Tzeentch (anti-large single-entity killer)
}

local OMNI_ARC_PATTERNS = {
    "sky_junk", "thunderbarge", "land_ship", "steam_tank"
}

local state = {
    is_script_issuing = false,
    unit_eligible_cache = {},
    unit_omni_cache = {},
    su_cache = {},
    manual_target_uid = {},
    script_target_uid = {},
    pending_echo = {},
}

local function safe_call(fn)
    local ok, res = pcall(fn)
    if ok then return res end
    return nil
end

local function get_uid(u)
    if not u then return nil end
    local id = safe_call(function() return u:unique_ui_id() end)
    if id ~= nil then return tostring(id) end
    return nil
end

local function get_alive(u)
    local n = safe_call(function() return u:number_of_men_alive() end)
    if type(n) == "number" then return n end
    return 0
end

local function is_unit_eligible(u, uid)
    local cached = state.unit_eligible_cache[uid]
    if cached ~= nil then
        return cached, state.unit_omni_cache[uid]
    end
    local utype = tostring(safe_call(function() return u:type() end) or ""):lower()
    local eligible = false
    for i = 1, #SPLASH_OR_SHOTGUN_PATTERNS do
        if string.find(utype, SPLASH_OR_SHOTGUN_PATTERNS[i], 1, true) then
            eligible = true
            break
        end
    end
    if eligible then
        for i = 1, #SPLASH_EXCLUDE_PATTERNS do
            if string.find(utype, SPLASH_EXCLUDE_PATTERNS[i], 1, true) then
                eligible = false
                break
            end
        end
    end
    local omni = false
    if eligible then
        for i = 1, #OMNI_ARC_PATTERNS do
            if string.find(utype, OMNI_ARC_PATTERNS[i]) then
                omni = true
                break
            end
        end
    end
    state.unit_eligible_cache[uid] = eligible
    state.unit_omni_cache[uid] = omni
    return eligible, omni
end

local function get_selected_player_uids()
    local out_ids = {}
    safe_call(function()
        local root = cco("CcoBattleRoot", "")
        if not root then return end
        local sel = root:Call("SelectionContext")
        if not sel then return end
        local n = tonumber(sel:Call("NumUnits") or 0) or 0
        for i = 0, n - 1 do
            local bu = sel:Call("UnitList.At(" .. tostring(i) .. ")")
            if bu then
                local id = bu:Call("UniqueUiId")
                if id ~= nil then
                    out_ids[#out_ids + 1] = tostring(id)
                end
            end
        end
    end)
    return out_ids
end

local function in_firing_cone(shooter, target, omni, cos_threshold)
    if omni then return true end
    local spos = safe_call(function() return shooter:position() end)
    local tpos = safe_call(function() return target:position() end)
    local bdeg = safe_call(function() return shooter:bearing() end)
    if not spos or not tpos or type(bdeg) ~= "number" then
        return false
    end
    local dx = tpos:get_x() - spos:get_x()
    local dz = tpos:get_z() - spos:get_z()
    local dist2 = dx * dx + dz * dz
    if dist2 < 1.0 then return false end
    local dist = math.sqrt(dist2)
    local brad = bdeg * math.pi / 180.0
    local fwd_x = math.sin(brad)
    local fwd_z = math.cos(brad)
    local cos_ang = (dx * fwd_x + dz * fwd_z) / dist
    return cos_ang >= cos_threshold
end

local function get_uc(u, uid)
    local cached = state.su_cache[uid]
    if cached and cached.unit == u and cached.uc then
        return cached.uc
    end
    local uc = safe_call(function() return create_unitcontroller(u) end)
    if uc then
        state.su_cache[uid] = { unit = u, uc = uc }
    end
    return uc
end

local function dispatch_redirect(u, uid, target, was_guard, was_faw)
    local uc = get_uc(u, uid)
    if not uc then return false end
    local t_uid = get_uid(target)
    local now_ms = safe_call(function() return bm:time_elapsed_ms() end) or 0
    state.pending_echo[uid] = { target_uid = t_uid, ms = now_ms }
    state.is_script_issuing = true
    local ok = pcall(function()
        uc:attack_unit(target, true, true)
        if was_guard then
            uc:change_behaviour_active("defend", true)
        end
        if was_faw then
            uc:change_behaviour_active("fire_at_will", true)
        end
        uc:release_control()
    end)
    state.is_script_issuing = false
    if ok then
        state.script_target_uid[uid] = t_uid
        return true
    end
    state.pending_echo[uid] = nil
    return false
end

local function release_stale_script_target(u, uid, was_guard, was_faw)
    local uc = get_uc(u, uid)
    state.script_target_uid[uid] = nil
    if not uc then return end
    state.is_script_issuing = true
    pcall(function()
        uc:halt()
        if was_guard then
            uc:change_behaviour_active("defend", true)
        end
        if was_faw then
            uc:change_behaviour_active("fire_at_will", true)
        end
        uc:release_control()
    end)
    state.is_script_issuing = false
end

local function find_best_blob(shooter, omni, active_blobs)
    local best = nil
    local best_score = -999999
    for i = 1, #active_blobs do
        local cand = active_blobs[i]
        local u_en = cand.unit
        local in_rng = safe_call(function() return shooter:unit_in_range(u_en) end)
        if in_rng == true and in_firing_cone(shooter, u_en, omni, ARC_COS_LIMIT) then
            local dist = safe_call(function() return shooter:unit_distance(u_en) end) or 200
            -- Prefer high entity count; gently penalize units already locked in melee to reduce friendly fire
            local score = cand.alive * 1.6 - dist * 0.15 - (cand.in_melee and 18 or 0)
            if score > best_score then
                best_score = score
                best = u_en
            end
        end
    end
    return best
end

local function tick_scan()
    local player_alliance = safe_call(function() return bm:get_player_alliance() end)
    local enemy_alliance = safe_call(function() return bm:get_non_player_alliance() end)
    if not player_alliance or not enemy_alliance then return end

    -- Collect active visible multi-entity enemy formations (>= MIN_BLOB_ENTITIES)
    local active_blobs = {}
    local enemy_by_uid = {}
    local en_armies = enemy_alliance:armies()
    for a = 1, en_armies:count() do
        local en_units = en_armies:item(a):units()
        for i = 1, en_units:count() do
            local eu = en_units:item(i)
            local alive = get_alive(eu)
            if alive > 0 then
                local euid = get_uid(eu)
                if euid then enemy_by_uid[euid] = eu end
                if alive >= MIN_BLOB_ENTITIES then
                    local routing = safe_call(function() return eu:is_routing() or eu:is_shattered() end)
                    local vis = safe_call(function() return eu:is_visible_to_alliance(player_alliance) end)
                    if (not routing) and vis ~= false then
                        local in_m = safe_call(function() return eu:is_in_melee() end) == true
                        active_blobs[#active_blobs + 1] = { unit = eu, uid = euid, alive = alive, in_melee = in_m }
                    end
                end
            end
        end
    end

    local p_armies = player_alliance:armies()
    for a = 1, p_armies:count() do
        local army = p_armies:item(a)
        if safe_call(function() return army:is_player_controlled() end) == true then
            local p_units = army:units()
            for i = 1, p_units:count() do
                local u = p_units:item(i)
                local uid = get_uid(u)
                if uid and get_alive(u) > 0 then
                    local eligible, omni = is_unit_eligible(u, uid)
                    if eligible then
                        local faw = safe_call(function() return u:is_behaviour_active("fire_at_will") end) == true
                        local ammo = safe_call(function() return u:ammo_left() end) or 0
                        local in_melee = safe_call(function() return u:is_in_melee() end) == true
                        local moving = safe_call(function() return u:is_moving() end) == true
                        local guard = safe_call(function() return u:is_behaviour_active("defend") end) == true

                        if faw and ammo > 0 and (not in_melee) then
                            local ct = safe_call(function() return u:current_target() end)
                            local ct_uid = ct and get_uid(ct) or nil

                            -- 1. Never override an explicit manual focus-fire order from the player
                            if ct_uid and state.manual_target_uid[uid] == ct_uid then
                                -- Respect player manual order
                            else
                                -- 2. If currently holding a script-assigned blob that left range/arc or routed, release back to idle FAW
                                local prev_script_uid = state.script_target_uid[uid]
                                if prev_script_uid then
                                    local prev_u = enemy_by_uid[prev_script_uid]
                                    local still_good = false
                                    if prev_u and get_alive(prev_u) > LOW_ENTITY_THRESHOLD then
                                        local r = safe_call(function() return prev_u:is_routing() or prev_u:is_shattered() end)
                                        local ir = safe_call(function() return u:unit_in_range(prev_u) end) == true
                                        if (not r) and ir and in_firing_cone(u, prev_u, omni, ARC_KEEP_COS_LIMIT) then
                                            still_good = true
                                        end
                                    end
                                    if not still_good then
                                        local replacement = (#active_blobs > 0) and find_best_blob(u, omni, active_blobs) or nil
                                        if replacement then
                                            dispatch_redirect(u, uid, replacement, guard, faw)
                                        elseif guard then
                                            release_stale_script_target(u, uid, guard, faw)
                                        else
                                            state.script_target_uid[uid] = nil
                                        end
                                    end
                                elseif ct and (not moving) and #active_blobs > 0 then
                                    -- 3. Passive FAW auto-locked onto a single-entity / low-model target (<= 12 men)
                                    local ct_alive = get_alive(ct)
                                    if ct_alive > 0 and ct_alive <= LOW_ENTITY_THRESHOLD then
                                        local best_blob = find_best_blob(u, omni, active_blobs)
                                        if best_blob then
                                            dispatch_redirect(u, uid, best_blob, guard, faw)
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
end

local function on_player_attack_cmd(event)
    if state.is_script_issuing then return end
    local clicked = safe_call(function() return event:get_unit() end)
    local clicked_uid = clicked and get_uid(clicked) or nil
    local now_ms = safe_call(function() return bm:time_elapsed_ms() end) or 0
    local sel = get_selected_player_uids()
    for i = 1, #sel do
        local uid = sel[i]
        local echo = state.pending_echo[uid]
        if echo and (now_ms - echo.ms) <= ECHO_WINDOW_MS and echo.target_uid == clicked_uid then
            state.pending_echo[uid] = nil
        else
            state.pending_echo[uid] = nil
            state.manual_target_uid[uid] = clicked_uid
            state.script_target_uid[uid] = nil
        end
    end
end

local function on_player_clear_cmd()
    if state.is_script_issuing then return end
    local sel = get_selected_player_uids()
    for i = 1, #sel do
        local uid = sel[i]
        state.manual_target_uid[uid] = nil
        state.script_target_uid[uid] = nil
    end
end

bm:register_phase_change_callback(
    "Deployed",
    function()
        pcall(function()
            bm:unregister_command_handler_callback("Attack Unit", "smart_arty_avoid_single_atk")
            bm:register_command_handler_callback("Attack Unit", function(ev) pcall(on_player_attack_cmd, ev) end, "smart_arty_avoid_single_atk")
            local clear_cmds = { "Move", "Move Orientation Width", "Move Rotation Angle", "Halt", "Attack Ground" }
            for i = 1, #clear_cmds do
                local c = clear_cmds[i]
                local k = "smart_arty_avoid_single_clr_" .. tostring(i)
                bm:unregister_command_handler_callback(c, k)
                bm:register_command_handler_callback(c, function() pcall(on_player_clear_cmd) end, k)
            end
            bm:remove_callback("smart_arty_avoid_single_loop")
            bm:repeat_callback(function() pcall(tick_scan) end, CHECK_INTERVAL_MS, "smart_arty_avoid_single_loop")
        end)
    end
)
