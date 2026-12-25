-- !smart_ranged_tactics.pack (v2.0)
-- Unified, non-intrusive Fire-at-Will target priority optimizer for Total War: WARHAMMER III (9.0.x).
--
-- Three mutually exclusive ranged roles:
--   1. SPLASH_ARTY     : Shotguns, flamethrowers, rockets, mortars & splash multi-barrel artillery.
--                        Avoids wasting ammo on single-entity / low-model targets (<=12 men), routing
--                        units, and summoned chaff; prioritizes dense high-value enemy formations (>=24 men).
--   2. SNIPER_ARTY     : Single-bolt cannons, bolt throwers & anti-large war machines.
--                        Prioritizes enemy artillery, large monsters, cavalry/chariots, lords/wizards
--                        over cheap infantry chaff & routing targets.
--   3. STANDARD_RANGED : Ordinary archers, crossbowmen, gunners, sniper teams & missile cavalry.
--                        Prioritizes enemy wizards, active artillery, active high-value ranged units,
--                        and unengaged high-value threats over low-value melee infantry, summoned chaff,
--                        and routing units — while keeping an emergency self-defense override (<=42m)
--                        and an ammo-delta LOS stall detector for obstructed direct-fire targets.
--
-- Safety guarantees:
--   - 100% respects manual Attack Unit, Attack Ground, Attack Building, Move & Halt orders.
--   - Never redirects while moving; never twists units outside their current firing arc.
--   - Always halts and releases stale script-assigned targets to prevent unwanted chasing.
--   - Preserves Guard Mode, Fire-at-Will and Skirmish Mode flags.
--   - Automatically disarms legacy v1 !smart_arty_avoid_single callbacks at runtime if both packs exist.

if not bm or type(bm.register_phase_change_callback) ~= "function" then
    return
end

local CHECK_INTERVAL_MS = 1800
local LOW_ENTITY_THRESHOLD = 12
local MIN_BLOB_ENTITIES = 24
local ARC_COS_LIMIT = 0.73          -- ~43 deg half-angle acquisition cone
local ARC_KEEP_COS_LIMIT = 0.64     -- ~50 deg half-angle retention cone
local WALL_ARC_COS_LIMIT = 0.80     -- ~36 deg tighter cone on walls so parapet units never undock
local ECHO_WINDOW_MS = 900
local MANUAL_GRACE_MS = 2500
local SWITCH_MARGIN = 28
local MIN_SWITCH_COOLDOWN_MS = 3600
local DANGER_CLOSE_DIST = 42
local FAST_INTERCEPT_DIST = 62
local LOS_BLACKLIST_MS = 12000
local STALL_MS_DIRECT = 10500
local STALL_MS_ARCING = 12500
local STALL_MS_ARTY = 22000

local SPLASH_OR_SHOTGUN_PATTERNS = {
    -- Flamethrowers & Explosive Grenade / Poison-Wind troops (verified via db.pack main_units_tables & projectiles_tables)
    "penhuobing", "irondrake", "warpfire", "flamer",
    "outriders_1", "gunnery_mob_bombers", "deck_droppers_bombers", "globadier", "poison_wind",
    -- Indirect / Explosive Splash Artillery (excludes multi-pellet monster-melters like iron_hail/blunderbuss/organ_gun/iron_daemon & single-bolt snipers)
    "rocket", "fire_rain", "helstorm", "sky_junk",
    "mortar", "dreadquake", "avalanche", "queen_bess",
    "flame_cannon", "magma_cannon",
    "plagueclaw", "trebuchet", "grudge_thrower", "rock_lobber",
    "screaming_skull", "casket", "hellcannon"
}

-- Dedicated anti-large single-entity variants that share a substring with flame infantry (verified via db.pack)
local SPLASH_EXCLUDE_PATTERNS = {
    "irondrakes_2",     -- Dwarf Irondrakes (Trollhammer Torpedo) - anti-large torpedo sniper
    "exalted_flamer"    -- Tzeentch Exalted Flamer - high-burst anti-large single-entity monster killer
}

local DIRECT_FIRE_PATTERNS = {
    "iron_hail", "jade_hail", "blunderbuss", "grudge_raker", "leadbelcher",
    "qintongpao", "shotgun", "canister", "deck_sweeper",
    "handgun", "gunner", "thunderer", "jezzail", "crane_gun", "ratling",
    "streltsi", "arquebus", "musket", "rifle", "deck_gun", "firelock",
    "fireglaive", "pistoleer", "outrider", "free_company", "hochland",
    "long_rifle", "sniper", "huoqiang", "hechong", "hand_gun"
}

local ANTI_LARGE_SHOTGUN_PATTERNS = {
    "iron_hail", "jade_hail", "leadbelcher", "qintongpao", "deck_sweeper",
    "iron_daemon", "irondrakes_2", "exalted_flamer"
}

local OMNI_ARC_PATTERNS = {
    "sky_junk", "thunderbarge", "land_ship", "steam_tank", "sky_lantern", "war_compass",
    "waywatcher", "chameleon", "gutter_runner", "shadow_walker", "shadow_warrior",
    "pistoleer", "reaver_bow", "horse_archer", "glade_rider", "hawk_rider"
}

local state = {}

local function reset_state()
    state = {
        is_script_issuing = false,
        shooter_profile = {},
        enemy_profile = {},
        su_cache = {},
        manual_target_uid = {},
        manual_target_ms = {},
        manual_area_lock = {},
        script_assign = {},
        pending_echo = {},
        los_blacklist = {},
    }
end

reset_state()

local function safe_call(fn)
    local ok, res = pcall(fn)
    if ok then return res end
    return nil
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function matches_any(str, list)
    for i = 1, #list do
        if string.find(str, list[i], 1, true) then
            return true
        end
    end
    return false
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

local function get_cco_unit(uid)
    return safe_call(function() return cco("CcoBattleUnit", uid) end)
end

local function get_shooter_profile(u, uid)
    local prof = state.shooter_profile[uid]
    if prof then return prof end

    local start_ammo = safe_call(function() return u:starting_ammo() end) or 0
    local mrange = safe_call(function() return u:missile_range() end) or 0
    local utype = tostring(safe_call(function() return u:type() end) or ""):lower()
    local is_arty = (safe_call(function() return u:is_artillery() end) == true)
                 or (safe_call(function() return u:is_war_machine() end) == true)

    local role = "NONE"
    local is_direct_fire = false
    local omni = false

    local is_splash = matches_any(utype, SPLASH_OR_SHOTGUN_PATTERNS) and (not matches_any(utype, SPLASH_EXCLUDE_PATTERNS))

    if start_ammo >= 5 and mrange >= 55 then
        if is_splash then
            role = "SPLASH_ARTY"
            is_direct_fire = matches_any(utype, DIRECT_FIRE_PATTERNS)
        elseif is_arty then
            role = "SNIPER_ARTY"
            is_direct_fire = true
        else
            role = "STANDARD_RANGED"
            is_direct_fire = matches_any(utype, DIRECT_FIRE_PATTERNS) or matches_any(utype, ANTI_LARGE_SHOTGUN_PATTERNS)
        end
        omni = matches_any(utype, OMNI_ARC_PATTERNS)
    elseif start_ammo > 0 and is_splash then
        -- Short-range flamethrowers/bombers (e.g. 40-54m or low-ammo explosive precursors)
        role = "SPLASH_ARTY"
        is_direct_fire = true
        omni = matches_any(utype, OMNI_ARC_PATTERNS)
    end

    prof = {
        role = role,
        is_direct_fire = is_direct_fire,
        is_anti_large_shotgun = matches_any(utype, ANTI_LARGE_SHOTGUN_PATTERNS),
        is_blunderbuss = (string.find(utype, "blunderbuss", 1, true) ~= nil),
        omni = omni,
        base_range = mrange,
        utype = utype,
    }
    state.shooter_profile[uid] = prof
    return prof
end

local function get_enemy_profile(u, uid)
    local prof = state.enemy_profile[uid]
    if prof and (not prof.cco_pending or prof.cco_tries >= 3) then
        return prof
    end

    local init_men = safe_call(function() return u:initial_number_of_men() end) or get_alive(u)
    if init_men <= 0 then init_men = 1 end
    local start_ammo = safe_call(function() return u:starting_ammo() end) or 0
    local erange = safe_call(function() return u:missile_range() end) or 0
    local is_arty = (safe_call(function() return u:is_artillery() end) == true)
                 or (safe_call(function() return u:is_war_machine() end) == true)
    local is_inf = (safe_call(function() return u:is_infantry() end) == true)
    local is_cav = (safe_call(function() return u:is_cavalry() end) == true)
    local is_chariot = (safe_call(function() return u:is_chariot() end) == true)
    local is_beasts = (safe_call(function() return u:is_war_beasts() end) == true)
    local can_fly = (safe_call(function() return u:can_fly() end) == true)
    local can_magic = (safe_call(function() return u:can_use_magic() end) == true)
    local strat_val = safe_call(function() return u:strategic_value() end)
    local is_real_ranged = (start_ammo >= 5 and erange >= 55) or is_arty

    local cost = nil
    local is_spawned = false
    local is_character = false
    local cco_ok = false
    local cu = get_cco_unit(uid)
    if cu then
        local c = safe_call(function() return tonumber(cu:Call("UnitRecordContext.Cost")) end)
        if c and c > 0 then
            cost = c
            cco_ok = true
        end
        is_spawned = (safe_call(function() return cu:Call("IsSpawnedUnit") end) == true)
        is_character = (safe_call(function() return cu:Call("IsCharacter") end) == true)
                    or (safe_call(function() return cu:Call("IsGeneral") end) == true)
    end
    if not cost then
        if type(strat_val) == "number" and strat_val > 0 then
            cost = strat_val
        elseif is_character or can_magic then
            cost = 1100
        elseif is_arty then
            cost = 950
        else
            cost = 550
        end
    end

    local tries = (prof and prof.cco_tries or 0) + 1
    prof = {
        cost = cost,
        is_spawned = is_spawned,
        is_character = is_character,
        can_magic = can_magic,
        is_artillery = is_arty,
        is_real_ranged = is_real_ranged,
        is_cavalry = is_cav,
        is_chariot = is_chariot,
        is_fast = is_cav or is_chariot or is_beasts or can_fly,
        can_fly = can_fly,
        is_infantry = is_inf,
        is_large = (not is_inf),
        initial_men = init_men,
        is_single_or_monster = (init_men <= 16),
        cco_pending = not cco_ok,
        cco_tries = tries,
    }
    state.enemy_profile[uid] = prof
    return prof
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

local function is_blacklisted(uid, t_uid, now_ms)
    local bl = state.los_blacklist[uid]
    if not bl then return false end
    local until_ms = bl[t_uid]
    if not until_ms then return false end
    if now_ms >= until_ms then
        bl[t_uid] = nil
        return false
    end
    return true
end

local function add_blacklist(uid, t_uid, now_ms)
    local bl = state.los_blacklist[uid]
    if not bl then
        bl = {}
        state.los_blacklist[uid] = bl
    end
    bl[t_uid] = now_ms + LOS_BLACKLIST_MS
end

local function dispatch_redirect(u, uid, target, t_uid, score, ammo, now_ms, was_guard, was_faw, was_skirmish)
    local uc = get_uc(u, uid)
    if not uc then return false end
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
        if was_skirmish then
            uc:change_behaviour_active("skirmish", true)
        end
        uc:release_control()
    end)
    state.is_script_issuing = false
    if ok then
        state.script_assign[uid] = {
            target_uid = t_uid,
            assigned_ms = now_ms,
            last_ammo = ammo,
            last_fire_ms = now_ms,
            score = score,
        }
        return true
    end
    state.pending_echo[uid] = nil
    return false
end

local function release_stale_script_target(u, uid, was_guard, was_faw, was_skirmish)
    local uc = get_uc(u, uid)
    state.script_assign[uid] = nil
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
        if was_skirmish then
            uc:change_behaviour_active("skirmish", true)
        end
        uc:release_control()
    end)
    state.is_script_issuing = false
end

local function score_splash_arty(en, dist)
    local p = en.prof
    local cost_bonus = clamp((p.cost - 350) * 0.03, -15, 35)
    local score = en.alive * 1.55 + cost_bonus - dist * 0.15
    if p.is_real_ranged and en.ammo > 0 and (not en.in_melee) then
        score = score + 24
    end
    if en.in_melee then
        score = score - 24
    end
    if p.is_spawned then
        score = score - 65
    end
    if en.is_wavering then
        score = score + 10
    end
    return score
end

local function score_sniper_arty(en, dist)
    local p = en.prof
    local score = clamp((p.cost - 400) * 0.06, -20, 70) - dist * 0.08
    if p.is_artillery and en.ammo > 0 then
        score = score + 85
    elseif p.is_artillery then
        score = score + 45
    end
    if p.is_single_or_monster or p.initial_men <= 24 or p.is_cavalry or p.is_chariot or p.can_fly then
        score = score + 55
        if p.cost >= 900 then
            score = score + 20
        end
    end
    if p.can_magic then
        score = score + 50
    end
    if p.is_real_ranged and en.ammo > 0 and p.cost >= 750 and (not p.is_artillery) then
        score = score + 35
    end
    if p.is_spawned then
        score = score - 95
    elseif (not p.is_real_ranged) and (not p.can_magic) and (not p.is_character) and (not p.can_fly) and p.cost <= 550 and en.alive >= 30 then
        score = score - 45
    end
    if en.in_melee then
        score = score - 12
    end
    if en.is_wavering then
        score = score + 12
    end
    return score
end

local function score_standard_ranged(en, dist, sprof, shooter_range)
    local is_direct_fire = sprof.is_direct_fire
    local p = en.prof
    local score = clamp((p.cost - 300) * 0.055, -25, 75)

    -- 1. High-priority tactical targets: Wizards, Active Artillery, Active Ranged
    if p.can_magic then
        score = score + (en.in_melee and 55 or 75)
    end
    if p.is_artillery and en.ammo > 0 then
        score = score + 72
    elseif p.is_real_ranged and en.ammo > 0 then
        score = score + 54
        if not en.in_melee then
            score = score + 16
        end
        if p.cost >= 750 then
            score = score + 12
        end
    end

    -- 2. Airborne, monsters, chariots & unengaged elite cavalry
    if en.is_flying then
        score = score + 38 + (is_direct_fire and 14 or 0)
    elseif p.is_large and p.is_single_or_monster and p.cost >= 750 then
        score = score + 32 + (is_direct_fire and 16 or 0)
    elseif p.is_chariot or (p.is_cavalry and p.cost >= 800 and not en.in_melee) then
        score = score + 22 + (is_direct_fire and 8 or 0)
    end

    -- 2b. Shotgun ballistic specialization:
    --   - Iron Hail / Leadbelcher (no pellet penetration): massive burst vs Large hitboxes; poor vs tiny foot single-entities in melee
    --   - Blunderbuss (conditional): strong vs Large hitboxes AND unengaged/valuable dense formations; avoid tiny foot single-entities in melee
    --   - Grudge Raker (penetrating pellets): true all-rounder (handled cleanly by base direct-fire rules)
    if sprof.is_anti_large_shotgun then
        if p.is_large then
            score = score + (p.is_single_or_monster and 42 or 24)
        elseif p.initial_men <= 4 and en.in_melee then
            score = score - 35
        end
    elseif sprof.is_blunderbuss then
        if p.is_large and dist <= 75 then
            score = score + 24
        elseif en.alive >= 24 and (not p.is_spawned) and p.cost >= 550 and (not en.in_melee) then
            score = score + 18
        elseif p.initial_men <= 4 and p.is_infantry and en.in_melee then
            score = score - 30
        end
    end

    -- 3. Demote summoned chaff & cheap frontline melee infantry (unless charging unengaged into our face)
    local is_danger_close = (not en.in_melee) and (dist <= DANGER_CLOSE_DIST)
    if p.is_spawned then
        score = score - (is_danger_close and 20 or 85)
    elseif (not p.is_real_ranged) and (not p.can_magic) and (not p.is_character) and (not p.can_fly) and (not p.is_artillery) then
        if not is_danger_close then
            if p.cost <= 550 then
                score = score - 26 - (en.in_melee and 12 or 0)
            elseif en.in_melee then
                score = score - 10
            end
        end
    end

    -- 4. Emergency self-defense: immediate unengaged threats charging into our face
    if not en.in_melee then
        if dist <= DANGER_CLOSE_DIST then
            score = score + 190
        elseif p.is_fast and dist <= FAST_INTERCEPT_DIST then
            score = score + 65
        end
    end

    -- 5. Finish off wavering / heavily wounded non-chaff units
    if en.is_wavering then
        score = score + 18
    elseif en.hp_ratio < 0.45 and (not p.is_spawned) and p.cost >= 550 then
        score = score + 10
    end

    -- 6. Gentle distance decay + edge-of-range stability margin
    score = score - dist * (is_direct_fire and 0.18 or 0.14)
    if shooter_range > 0 and dist > (shooter_range * 0.95) then
        score = score - 12
    end
    return score
end

local function score_for_role(sprof, en, dist, shooter_range)
    local role = sprof.role
    if role == "SPLASH_ARTY" then
        return score_splash_arty(en, dist)
    elseif role == "SNIPER_ARTY" then
        return score_sniper_arty(en, dist)
    else
        return score_standard_ranged(en, dist, sprof, shooter_range)
    end
end

local function check_geom(sx, sz, fwd_x, fwd_z, omni, cos_limit, en)
    local dx = en.x - sx
    local dz = en.z - sz
    local dist2 = dx * dx + dz * dz
    if dist2 < 1.0 then return false, 0 end
    local dist = math.sqrt(dist2)
    if not omni then
        local cos_ang = (dx * fwd_x + dz * fwd_z) / dist
        if cos_ang < cos_limit then
            return false, dist
        end
    end
    return true, dist
end

local function find_best_target(u, uid, prof, sx, sz, fwd_x, fwd_z, omni, acq_cos, shooter_range, active_enemies, now_ms)
    local max_pre_r = (shooter_range > 0) and (shooter_range + 55) or 600
    local max_pre_r2 = max_pre_r * max_pre_r
    local role = prof.role

    local best_en = nil
    local best_score = -999999

    for i = 1, #active_enemies do
        local en = active_enemies[i]
        if (role ~= "SPLASH_ARTY" or en.alive >= MIN_BLOB_ENTITIES) and (not is_blacklisted(uid, en.uid, now_ms)) then
            local dx = en.x - sx
            local dz = en.z - sz
            local dist2 = dx * dx + dz * dz
            if dist2 >= 1.0 and dist2 <= max_pre_r2 then
                local dist = math.sqrt(dist2)
                local angle_ok = omni
                if not angle_ok then
                    local cos_ang = (dx * fwd_x + dz * fwd_z) / dist
                    angle_ok = (cos_ang >= acq_cos)
                end
                if angle_ok then
                    local sc = score_for_role(prof, en, dist, shooter_range)
                    if sc > best_score then
                        if safe_call(function() return u:unit_in_range(en.unit) end) == true then
                            best_score = sc
                            best_en = en
                        end
                    end
                end
            end
        end
    end

    return best_en, best_score
end

local function tick_scan()
    local player_alliance = safe_call(function() return bm:get_player_alliance() end)
    local enemy_alliance = safe_call(function() return bm:get_non_player_alliance() end)
    if not player_alliance or not enemy_alliance then return end
    local now_ms = safe_call(function() return bm:time_elapsed_ms() end) or 0

    -- Pass 1: Gather active, visible, non-routing enemy units once per tick
    local active_enemies = {}
    local active_by_uid = {}
    local en_armies = enemy_alliance:armies()
    for a = 1, en_armies:count() do
        local en_units = en_armies:item(a):units()
        for i = 1, en_units:count() do
            local eu = en_units:item(i)
            local alive = get_alive(eu)
            if alive > 0 then
                local euid = get_uid(eu)
                if euid then
                    local routing = safe_call(function() return eu:is_routing() or eu:is_shattered() end)
                    local vis = safe_call(function() return eu:is_visible_to_alliance(player_alliance) end)
                    local invuln = safe_call(function() return eu:is_invulnerable() end)
                    local valid_t = safe_call(function() return eu:is_valid_target() end)
                    if (not routing) and (vis ~= false) and (not invuln) and (valid_t ~= false) then
                        local epos = safe_call(function() return eu:position() end)
                        if epos then
                            local prof = get_enemy_profile(eu, euid)
                            local rec = {
                                unit = eu,
                                uid = euid,
                                alive = alive,
                                x = epos:get_x(),
                                z = epos:get_z(),
                                in_melee = (safe_call(function() return eu:is_in_melee() end) == true),
                                is_wavering = (safe_call(function() return eu:is_wavering() end) == true),
                                is_flying = (safe_call(function() return eu:is_currently_flying() end) == true),
                                ammo = safe_call(function() return eu:ammo_left() end) or 0,
                                hp_ratio = safe_call(function() return eu:unary_hitpoints() end) or 1.0,
                                prof = prof,
                            }
                            active_enemies[#active_enemies + 1] = rec
                            active_by_uid[euid] = rec
                        end
                    end
                end
            end
        end
    end

    -- Pass 2: Evaluate player ranged units
    local p_armies = player_alliance:armies()
    for a = 1, p_armies:count() do
        local army = p_armies:item(a)
        if safe_call(function() return army:is_player_controlled() end) == true then
            local p_units = army:units()
            for i = 1, p_units:count() do
                local u = p_units:item(i)
                local uid = get_uid(u)
                if uid and get_alive(u) > 0 then
                    local prof = get_shooter_profile(u, uid)
                    if prof.role ~= "NONE" then
                        local ctrl_ok = (safe_call(function() return u:is_player_controlled() end) == true)
                                    and (safe_call(function() return u:is_ai_controlled() end) ~= true)
                                    and (safe_call(function() return u:is_controllable() end) ~= false)
                                    and (safe_call(function() return u:is_routing() or u:is_shattered() or u:is_rampaging() or u:is_leaving_battle() end) ~= true)
                                    and (safe_call(function() return u:is_currently_garrisoned() or u:is_climbing_ladder() end) ~= true)

                        if ctrl_ok then
                            local faw = (safe_call(function() return u:is_behaviour_active("fire_at_will") end) == true)
                            local ammo = safe_call(function() return u:ammo_left() end) or 0
                            local in_melee = (safe_call(function() return u:is_in_melee() end) == true)
                            local moving = (safe_call(function() return u:is_moving() end) == true)
                            local guard = (safe_call(function() return u:is_behaviour_active("defend") end) == true)
                            local skirmish = (safe_call(function() return u:is_behaviour_active("skirmish") end) == true)

                            if faw and ammo > 0 and (not in_melee) and (not moving) then
                                local ct = safe_call(function() return u:current_target() end)
                                local ct_uid = ct and get_uid(ct) or nil

                                -- 1. Respect manual Attack Ground / Attack Building & Attack Unit orders
                                local manual_lock = (state.manual_area_lock[uid] == true)
                                if not manual_lock then
                                    local m_uid = state.manual_target_uid[uid]
                                    if m_uid then
                                        local m_ms = state.manual_target_ms[uid] or 0
                                        if ct_uid == m_uid then
                                            manual_lock = true
                                        elseif (now_ms - m_ms) <= MANUAL_GRACE_MS then
                                            manual_lock = true
                                        else
                                            state.manual_target_uid[uid] = nil
                                            state.manual_target_ms[uid] = nil
                                        end
                                    end
                                end

                                if not manual_lock then
                                    local spos = safe_call(function() return u:position() end)
                                    local bdeg = safe_call(function() return u:bearing() end)
                                    if spos and type(bdeg) == "number" then
                                        local sx = spos:get_x()
                                        local sz = spos:get_z()
                                        local brad = bdeg * math.pi / 180.0
                                        local fwd_x = math.sin(brad)
                                        local fwd_z = math.cos(brad)

                                        local on_wall = (safe_call(function() return u:is_on_top_of_wall() end) == true)
                                        local omni = prof.omni and (not on_wall)
                                        local acq_cos = on_wall and WALL_ARC_COS_LIMIT or ARC_COS_LIMIT
                                        local keep_cos = on_wall and WALL_ARC_COS_LIMIT or ARC_KEEP_COS_LIMIT
                                        local shooter_range = safe_call(function() return u:missile_range() end) or prof.base_range

                                        local assign = state.script_assign[uid]
                                        local stall_limit = (prof.role == "STANDARD_RANGED")
                                            and (prof.is_direct_fire and STALL_MS_DIRECT or STALL_MS_ARCING)
                                            or STALL_MS_ARTY

                                        -- 2. Validate existing script-assigned target (range, cone, alive, non-routing, LOS stall)
                                        local cur_en = nil
                                        local cur_valid = false
                                        local cur_score = -999999

                                        if assign then
                                            local prev_en = active_by_uid[assign.target_uid]
                                            local stalled = false

                                            if ammo < assign.last_ammo then
                                                assign.last_ammo = ammo
                                                assign.last_fire_ms = now_ms
                                            else
                                                local cu = get_cco_unit(uid)
                                                if cu and safe_call(function() return cu:Call("IsFiringMissiles") end) == true then
                                                    assign.last_fire_ms = now_ms
                                                elseif (now_ms - assign.last_fire_ms) >= stall_limit then
                                                    stalled = true
                                                    add_blacklist(uid, assign.target_uid, now_ms)
                                                end
                                            end

                                            if (not stalled) and prev_en then
                                                local size_ok = (prof.role ~= "SPLASH_ARTY") or (prev_en.alive > LOW_ENTITY_THRESHOLD)
                                                if size_ok then
                                                    local geom_ok, pdist = check_geom(sx, sz, fwd_x, fwd_z, omni, keep_cos, prev_en)
                                                    if geom_ok and safe_call(function() return u:unit_in_range(prev_en.unit) end) == true then
                                                        cur_valid = true
                                                        cur_en = prev_en
                                                        cur_score = score_for_role(prof, prev_en, pdist, shooter_range)
                                                    end
                                                end
                                            end

                                            if not cur_valid then
                                                local rep_en, rep_score = nil, -999999
                                                if #active_enemies > 0 then
                                                    rep_en, rep_score = find_best_target(u, uid, prof, sx, sz, fwd_x, fwd_z, omni, acq_cos, shooter_range, active_enemies, now_ms)
                                                end
                                                if rep_en then
                                                    dispatch_redirect(u, uid, rep_en.unit, rep_en.uid, rep_score, ammo, now_ms, guard, faw, skirmish)
                                                else
                                                    -- Always halt stale script target so non-Guard units never chase out of position
                                                    release_stale_script_target(u, uid, guard, faw, skirmish)
                                                end
                                            elseif #active_enemies > 0 and (now_ms - assign.assigned_ms) >= MIN_SWITCH_COOLDOWN_MS then
                                                -- Check if a substantially higher-priority threat entered our arc
                                                local best_en, best_score = find_best_target(u, uid, prof, sx, sz, fwd_x, fwd_z, omni, acq_cos, shooter_range, active_enemies, now_ms)
                                                if best_en and best_en.uid ~= cur_en.uid and best_score >= (cur_score + SWITCH_MARGIN) then
                                                    dispatch_redirect(u, uid, best_en.unit, best_en.uid, best_score, ammo, now_ms, guard, faw, skirmish)
                                                end
                                            end
                                        elseif #active_enemies > 0 then
                                            -- 3. Not currently holding a script target: inspect vanilla FAW target (or idle state)
                                            local best_en, best_score = find_best_target(u, uid, prof, sx, sz, fwd_x, fwd_z, omni, acq_cos, shooter_range, active_enemies, now_ms)
                                            if best_en then
                                                local should_take = false
                                                if not ct_uid then
                                                    -- Idle in FAW with valid active target in cone: preemptively pick best target
                                                    should_take = true
                                                elseif ct_uid ~= best_en.uid then
                                                    local van_en = active_by_uid[ct_uid]
                                                    if not van_en then
                                                        -- Vanilla FAW locked onto a routing/shattered/invalid target!
                                                        should_take = true
                                                    elseif prof.role == "SPLASH_ARTY" and van_en.alive <= LOW_ENTITY_THRESHOLD then
                                                        -- Splash/shotgun locked onto single-entity / low-model target
                                                        should_take = true
                                                    else
                                                        local _, vdist = check_geom(sx, sz, fwd_x, fwd_z, true, -1, van_en)
                                                        local van_score = score_for_role(prof, van_en, vdist, shooter_range)
                                                        if best_score >= (van_score + SWITCH_MARGIN) then
                                                            should_take = true
                                                        end
                                                    end
                                                end
                                                if should_take then
                                                    dispatch_redirect(u, uid, best_en.unit, best_en.uid, best_score, ammo, now_ms, guard, faw, skirmish)
                                                end
                                            end
                                        end
                                    end
                                end
                            elseif moving and faw and ammo > 0 and (not in_melee) and state.script_assign[uid] then
                                -- While moving under a script-assigned target:
                                -- If target is still valid/in-range/in-cone, this is an in-place aiming pivot (keep it).
                                -- If target died/routed/left range or cone, halt immediately so non-Guard units never chase.
                                local assign = state.script_assign[uid]
                                local prev_en = active_by_uid[assign.target_uid]
                                local still_valid = false
                                if prev_en then
                                    local spos = safe_call(function() return u:position() end)
                                    local bdeg = safe_call(function() return u:bearing() end)
                                    if spos and type(bdeg) == "number" then
                                        local sx = spos:get_x()
                                        local sz = spos:get_z()
                                        local brad = bdeg * math.pi / 180.0
                                        local fwd_x = math.sin(brad)
                                        local fwd_z = math.cos(brad)
                                        local on_wall = (safe_call(function() return u:is_on_top_of_wall() end) == true)
                                        local omni = prof.omni and (not on_wall)
                                        local keep_cos = on_wall and WALL_ARC_COS_LIMIT or ARC_KEEP_COS_LIMIT
                                        local geom_ok = check_geom(sx, sz, fwd_x, fwd_z, omni, keep_cos, prev_en)
                                        if geom_ok and safe_call(function() return u:unit_in_range(prev_en.unit) end) == true then
                                            still_valid = true
                                        end
                                    end
                                end
                                if not still_valid then
                                    release_stale_script_target(u, uid, guard, faw, skirmish)
                                end
                            elseif (not faw) or ammo <= 0 or in_melee then
                                state.script_assign[uid] = nil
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
            state.manual_area_lock[uid] = nil
            state.manual_target_uid[uid] = clicked_uid
            state.manual_target_ms[uid] = now_ms
            state.script_assign[uid] = nil
        end
    end
end

local function on_player_area_attack_cmd()
    if state.is_script_issuing then return end
    local sel = get_selected_player_uids()
    for i = 1, #sel do
        local uid = sel[i]
        state.manual_area_lock[uid] = true
        state.manual_target_uid[uid] = nil
        state.manual_target_ms[uid] = nil
        state.script_assign[uid] = nil
    end
end

local function on_player_clear_cmd()
    if state.is_script_issuing then return end
    local sel = get_selected_player_uids()
    for i = 1, #sel do
        local uid = sel[i]
        state.manual_area_lock[uid] = nil
        state.manual_target_uid[uid] = nil
        state.manual_target_ms[uid] = nil
        state.script_assign[uid] = nil
    end
end

local function disarm_legacy_v1()
    pcall(function()
        bm:remove_callback("smart_arty_avoid_single_loop")
        bm:unregister_command_handler_callback("Attack Unit", "smart_arty_avoid_single_atk")
        local legacy_clears = { "Move", "Move Orientation Width", "Move Rotation Angle", "Halt", "Attack Ground" }
        for i = 1, #legacy_clears do
            bm:unregister_command_handler_callback(legacy_clears[i], "smart_arty_avoid_single_clr_" .. tostring(i))
        end
    end)
end

bm:register_phase_change_callback(
    "Deployed",
    function()
        reset_state()
        pcall(function()
            bm:unregister_command_handler_callback("Attack Unit", "smart_ranged_tactics_atk")
            bm:register_command_handler_callback("Attack Unit", function(ev) pcall(on_player_attack_cmd, ev) end, "smart_ranged_tactics_atk")

            local area_cmds = { "Attack Ground", "Attack Building" }
            for i = 1, #area_cmds do
                local c = area_cmds[i]
                local k = "smart_ranged_tactics_area_" .. tostring(i)
                bm:unregister_command_handler_callback(c, k)
                bm:register_command_handler_callback(c, function() pcall(on_player_area_attack_cmd) end, k)
            end

            local clear_cmds = { "Move", "Move Orientation Width", "Move Rotation Angle", "Halt" }
            for i = 1, #clear_cmds do
                local c = clear_cmds[i]
                local k = "smart_ranged_tactics_clr_" .. tostring(i)
                bm:unregister_command_handler_callback(c, k)
                bm:register_command_handler_callback(c, function() pcall(on_player_clear_cmd) end, k)
            end

            -- Disarm legacy v1 script if !smart_arty_avoid_single.pack is also present
            disarm_legacy_v1()
            bm:callback(disarm_legacy_v1, 250, "smart_ranged_tactics_disarm_v1")

            bm:remove_callback("smart_ranged_tactics_loop")
            bm:repeat_callback(function() pcall(tick_scan) end, CHECK_INTERVAL_MS, "smart_ranged_tactics_loop")
        end)
    end
)
