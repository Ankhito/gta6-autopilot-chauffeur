--!strict
-- ============================================================================
-- ViceDrive - Auto-Pilot Chauffeur & Safe Fast-Travel (GTA VI 1.0.2.1)
-- Built for VISE 0.9.10+ (C ABI 1.1) - Zero game files modified.
-- Author: nocturnalworship5-glitch
-- License: MIT (SPDX-License-Identifier: MIT)
-- Repository: https://github.com/nocturnalworship5-glitch/gta6-autopilot-chauffeur
--
-- Features:
--   1. Native-Styled In-Game Smartphone App ("ViceDrive", Ctrl+Shift+U or opt-in Phone Grid):
--        * Multi-screen phone interface clipped inside GTA VI's calibrated phone
--          rect (`phone_app` + opt-in `game_ui` home tile registration).
--        * Navigate with Arrow Keys / Enter / Backspace OR Controller D-Pad / A / B.
--        * Home screen, 10 Curated Leonida Destinations, 5 Persistent Favorite
--          Spots, and live Settings.
--   2. Road-Following AI Chauffeur (`Ctrl+Shift+N`):
--        * Drives your current vehicle along Leonida roads straight to your map
--          waypoint, any curated landmark, or any saved favorite spot via
--          binary-verified `TASK::_TASK_VEHICLE_DRIVE_TO_COORD_2`.
--        * 4 Driving Styles (`Ctrl+Shift+Y`): Chill (55 km/h), Cruise (85 km/h),
--          Fast (125 km/h), and Rush (175 km/h).
--        * Live distance + ETA countdown, automatic re-routing if you move your
--          map waypoint mid-drive, smooth arrival handoff, and instant manual
--          takeover the moment you steer or brake!
--   3. Collision-Streamed Zero-Fall-Through Safe Fast-Travel (`Ctrl+Shift+T`):
--        * Pre-streams destination terrain & collision via `SET_FOCUS_POS_AND_VEL`
--          + `LOAD_SCENE_START_SPHERE` + `REQUEST_COLLISION_AT_COORD` +
--          `HAS_COLLISION_LOADED_AROUND_POSITION`.
--        * Probes exact loaded ground elevation via `WorldNav.resolve_ground_z`
--          so 2D map waypoints (Z=0) NEVER drop you or your car through the map!
--        * Brings your vehicle safely onto solid pavement and always cleans up
--          `LOAD_SCENE_STOP` + `CLEAR_FOCUS` even on cancel or unload.
--   4. 10 Binary-Verified Leonida Destinations + 5 Saved Favorite Slots (`Ctrl+Shift+V`):
--        * Vice City Coast, Eastern Metro, Downtown Tower, Vice Beach South,
--          Vice Keys Waterfront, Keys Coral Channel, South Coast Beach,
--          Grassrivers Edge, Port Gellhorn, and Mt. Kalaga Peak.
--        * For every spot: Chauffeur Drive There, Safe Fast-Travel, or Set GPS.
--
-- Controls (DLSS-G focus-safe Ctrl+Shift combos - zero Alt WM_SYSKEYDOWN focus loss!):
--   Ctrl + Shift + U : Toggle ViceDrive In-Game Phone App (non-FG DX12 overlay)
--   Ctrl + Shift + N : Start / Stop Auto-Pilot Chauffeur to Map Waypoint
--   Ctrl + Shift + Y : Cycle Driving Style (Chill -> Cruise -> Fast -> Rush)
--   Ctrl + Shift + T : Safe Fast-Travel to Map Waypoint (brings car safely)
--   Ctrl + Shift + V : Save Current Spot to Active Favorite Slot (1..5)
--
-- Threading Contract:
--   * ALL `vise.native.call` invocations happen strictly inside `vise.on_tick`.
--   * UI callbacks (`vise.ui.on_menu` / `vise.ui.on_hud`) and event/menu
--     handlers ONLY read cached state, save preferences, and queue flags.
--
-- Cross-script Event Bus contract:
--   Listens to "vise.mods.restore_all"   -> stops chauffeur & cancels warp cleanly
--   Listens to "golden_hour:photo_mode"  -> auto-hides trip pill & phone overlay
--   Emits      "autopilot:started"       -> { dest, style, speed_kmh, dist_m }
--   Emits      "autopilot:arrived"       -> { dest }
--   Emits      "autopilot:warped"        -> { dest, x, y, z, vehicle }
-- ============================================================================

local ViseHelpers = require("vise_helpers")
local VehicleHelpers = require("vehicle_helpers")
local WorldNav = require("world_nav")
local MenuBridge = require("menu_bridge")
local PhoneApp = require("phone_app")
local GameUI = require("game_ui")

-- Binary-verified GTA VI 1.0.2.1 Leonida playable map XY clamp bounds
local LEONIDA_MIN_X = -10156.0
local LEONIDA_MAX_X = 4712.0
local LEONIDA_MIN_Y = -8574.0
local LEONIDA_MAX_Y = 10742.0

local MAX_FAVORITES = 5
local ARRIVAL_DIST_M = 18.0
local MANUAL_GRACE_S = 0.75
local WAYPOINT_REROUTE_M = 28.0

local STREAM_MIN_WAIT_S = 0.25
local STREAM_TIMEOUT_S = 7.5
local STREAM_READY_SAMPLES = 3
local SETTLE_DURATION_S = 0.16

-- ---------------------------------------------------------------------------
-- 1. Types, Driving Styles & Binary-Verified Leonida Destinations
-- ---------------------------------------------------------------------------
type DrivingStyle = {
    id: string,
    name: string,
    label: string,
    speed_mps: number,
    speed_kmh: number,
}

type Destination = {
    id: string,
    name: string,
    region: string,
    x: number,
    y: number,
    z: number,
    heading_rad: number,
}

type FavoriteSlot = {
    name: string,
    saved: boolean,
    x: number,
    y: number,
    z: number,
    heading_rad: number,
}

type WarpRequest = {
    name: string,
    x: number,
    y: number,
    z: number,
    heading_rad: number?,
    probe_ground: boolean,
}

type DriveRequest = {
    name: string,
    x: number,
    y: number,
    z: number,
    is_waypoint: boolean,
}

local DRIVING_STYLES: { DrivingStyle } = {
    { id = "chill", name = "Chill", label = "Chill (55 km/h)", speed_mps = 15.5, speed_kmh = 56 },
    { id = "cruise", name = "Cruise", label = "Cruise (85 km/h)", speed_mps = 23.5, speed_kmh = 85 },
    { id = "fast", name = "Fast", label = "Fast (125 km/h)", speed_mps = 35.0, speed_kmh = 126 },
    { id = "rush", name = "Rush", label = "Rush (175 km/h)", speed_mps = 48.5, speed_kmh = 175 },
}

local STYLE_CHOICES: { string } = { "Chill", "Cruise", "Fast", "Rush" }

-- All coordinates binary-verified for GTA VI 1.0.2.1 (matching VISE's leonida_tour.luau).
local DESTINATIONS: { Destination } = {
    { id = "vice_coast", name = "Vice City Coast", region = "Vice City", x = -1102.21, y = 789.84, z = 5.5, heading_rad = 0.0 },
    { id = "vice_metro", name = "Eastern Metro", region = "Vice City", x = -488.0, y = 1252.0, z = 6.5, heading_rad = 0.7854 },
    { id = "vice_tower", name = "Downtown Tower", region = "Vice City", x = -16.9, y = -905.0, z = 185.0, heading_rad = 3.1416 },
    { id = "vice_beach", name = "Vice Beach South", region = "Vice City", x = 123.02, y = -1631.72, z = 15.0, heading_rad = 1.5708 },
    { id = "keys_west", name = "Vice Keys West", region = "Vice Keys", x = -2275.58, y = -5708.98, z = 4.33, heading_rad = 0.5236 },
    { id = "keys_east", name = "Keys Channel", region = "Vice Keys", x = -998.34, y = -5725.02, z = 4.0, heading_rad = -0.5236 },
    { id = "south_beach", name = "South Coast Beach", region = "South Coast", x = -3066.57, y = -3686.25, z = 2.28, heading_rad = 0.0 },
    { id = "grassrivers", name = "Grassrivers Edge", region = "South Coast", x = -4495.0, y = -3739.0, z = 6.5, heading_rad = -1.0472 },
    { id = "port_gellhorn", name = "Port Gellhorn", region = "Port Gellhorn", x = -6373.7, y = 3844.0, z = 17.5, heading_rad = 2.3562 },
    { id = "mt_kalaga", name = "Mt. Kalaga Peak", region = "North Peaks", x = -2868.0, y = 6081.0, z = 156.0, heading_rad = 3.1416 },
}

local DEFAULT_FAV_NAMES: { string } = {
    "Safehouse",
    "Favorite #2",
    "Scenic Spot",
    "Beach Strip",
    "Custom Pin",
}

-- ---------------------------------------------------------------------------
-- 2. Pure Formatting & Math Helpers (zero native calls; safe anywhere)
-- ---------------------------------------------------------------------------
local function clamp(v: number, lo: number, hi: number): number
    if v ~= v then
        return lo
    end
    if v < lo then
        return lo
    end
    if v > hi then
        return hi
    end
    return v
end

local function clamp_int(v: number, lo: number, hi: number): number
    return math.floor(clamp(v, lo, hi) + 0.5)
end

local function format_dist(meters: number): string
    if meters ~= meters or meters < 0.0 then
        return "--"
    end
    if meters >= 1000.0 then
        return string.format("%.2f km", meters / 1000.0)
    end
    return string.format("%.0f m", meters)
end

local function format_eta(dist_m: number, speed_mps: number): string
    if dist_m <= 5.0 then
        return "0:00"
    end
    local eff_speed = math.max(speed_mps, 8.0)
    local sec = math.floor(dist_m / eff_speed + 0.5)
    local m = math.floor(sec / 60)
    local s = sec % 60
    return string.format("%d:%02d", m, s)
end

-- ---------------------------------------------------------------------------
-- 3. Persistent User Preferences & 5 Saved Favorites (`vise.storage`)
-- ---------------------------------------------------------------------------
local function load_bool(key: string, fallback: boolean): boolean
    local v = vise.storage.get(key)
    return if type(v) == "boolean" then v else fallback
end

local function load_num(key: string, fallback: number, lo: number, hi: number): number
    local v = vise.storage.get(key)
    if type(v) == "number" and v == v then
        return clamp(v, lo, hi)
    end
    return fallback
end

local function load_str(key: string, fallback: string): string
    local v = vise.storage.get(key)
    return if type(v) == "string" and #v > 0 then v else fallback
end

local style_index: number = clamp_int(load_num("style_index", 2, 1, #DRIVING_STYLES), 1, #DRIVING_STYLES)
local selected_fav_slot: number = clamp_int(load_num("selected_fav_slot", 1, 1, MAX_FAVORITES), 1, MAX_FAVORITES)
local cancel_on_input: boolean = load_bool("cancel_on_input", true)
local brake_on_arrival: boolean = load_bool("brake_on_arrival", true)
local keep_vehicle_on_warp: boolean = load_bool("keep_vehicle_on_warp", true)
local follow_phone: boolean = load_bool("follow_phone", false)
local register_phone_tile: boolean = load_bool("register_phone_tile", false)
local show_trip_pill: boolean = load_bool("show_trip_pill", true)
local use_mph: boolean = load_bool("use_mph", false)

local favorites: { FavoriteSlot } = {}
for i = 1, MAX_FAVORITES do
    local pfx = "fav_" .. tostring(i) .. "_"
    favorites[i] = {
        name = load_str(pfx .. "name", DEFAULT_FAV_NAMES[i]),
        saved = load_bool(pfx .. "saved", false),
        x = load_num(pfx .. "x", 0.0, LEONIDA_MIN_X, LEONIDA_MAX_X),
        y = load_num(pfx .. "y", 0.0, LEONIDA_MIN_Y, LEONIDA_MAX_Y),
        z = load_num(pfx .. "z", 10.0, -50.0, 2000.0),
        heading_rad = load_num(pfx .. "hdg", 0.0, -6.3, 6.3),
    }
end

local function persist_favorite(slot_idx: number)
    local f = favorites[slot_idx]
    local pfx = "fav_" .. tostring(slot_idx) .. "_"
    vise.storage.set(pfx .. "name", f.name)
    vise.storage.set(pfx .. "saved", f.saved)
    vise.storage.set(pfx .. "x", math.floor(f.x * 100.0 + 0.5) / 100.0)
    vise.storage.set(pfx .. "y", math.floor(f.y * 100.0 + 0.5) / 100.0)
    vise.storage.set(pfx .. "z", math.floor(f.z * 100.0 + 0.5) / 100.0)
    vise.storage.set(pfx .. "hdg", math.floor(f.heading_rad * 10000.0 + 0.5) / 10000.0)
end

-- ---------------------------------------------------------------------------
-- 4. Runtime State & Pending Queues (render thread NEVER calls natives)
-- ---------------------------------------------------------------------------
local has_player_pos = false
local player_x, player_y, player_z = 0.0, 0.0, 0.0
local player_in_veh = false
local cur_speed_mps = 0.0
local has_waypoint = false
local wp_x, wp_y, wp_z = 0.0, 0.0, 0.0
local photo_mode_hidden = false

-- Chauffeur state
local drive_active = false
local drive_dest_name = ""
local drive_dest_x, drive_dest_y, drive_dest_z = 0.0, 0.0, 0.0
local drive_is_waypoint = false
local drive_vehicle: string? = nil
local drive_elapsed_s = 0.0
local drive_dist_m = 0.0
local drive_eta_str = "--"

-- Streaming safe fast-travel state machine
local warp_phase: "idle" | "streaming" | "settling" = "idle"
local warp_name = ""
local warp_target: string? = nil
local warp_is_vehicle = false
local warp_x, warp_y, warp_z = 0.0, 0.0, 0.0
local warp_heading_rad: number? = nil
local warp_probe_ground = true
local warp_elapsed_s = 0.0
local warp_settle_s = 0.0
local warp_ready_samples = 0
local warp_load_scene_active = false

-- Phone App navigation screen state
local phone_screen: "home" | "destinations" | "dest_action" | "favorites" | "fav_action" | "options" = "home"
local phone_selected_dest = 1
local phone_selected_fav = 1
local phone_home_registered = false
local phone_grid_id: number? = nil
local phone_rows_dirty = true

-- Pending tick queues
local pending_drive_waypoint = false
local pending_drive_req: DriveRequest? = nil
local pending_stop_drive_reason: string? = nil
local pending_reapply_style = false
local pending_warp_waypoint = false
local pending_warp_req: WarpRequest? = nil
local pending_set_gps: { x: number, y: number, z: number, name: string }? = nil
local pending_save_fav_slot: number? = nil
local pending_clear_fav_slot: number? = nil
local pending_restore = false

-- Timers & accumulators
local poll_accum_s = 0.0
local bridge_poll_accum_s = 0.0
local last_menu_sync_s = 0.0
local toast_text: string? = nil
local toast_timer_id: number? = nil

local function show_toast(msg: string, duration_ms: number?)
    toast_text = msg
    if toast_timer_id ~= nil then
        pcall(vise.timer.cancel, toast_timer_id)
        toast_timer_id = nil
    end
    toast_timer_id = vise.timer.after(duration_ms or 2400, function()
        toast_text = nil
        toast_timer_id = nil
    end)
end

local function cancel_timers()
    if toast_timer_id ~= nil then
        pcall(vise.timer.cancel, toast_timer_id)
        toast_timer_id = nil
    end
    toast_text = nil
end

local function active_style(): DrivingStyle
    return DRIVING_STYLES[style_index] or DRIVING_STYLES[2]
end

local function format_speed_label(mps: number): string
    if use_mph then
        return string.format("%.0f mph", VehicleHelpers.mps_to_mph(mps))
    end
    return string.format("%.0f km/h", VehicleHelpers.mps_to_kmh(mps))
end

-- ---------------------------------------------------------------------------
-- 5. `vise-menu` Extensions Bridge (`menu_bridge`)
-- ---------------------------------------------------------------------------
local bridge = MenuBridge.new()
local menu_page = bridge:add_menu(
    "autopilot_chauffeur",
    "ViceDrive Auto-Pilot & Warp",
    "In-game ViceDrive phone app, AI road chauffeur, collision-safe fast-travel & favorites."
)

local app: PhoneApp.AppInstance

local function sync_menu_state()
    local st = active_style()
    menu_page:set_toggle("phone_open", if app ~= nil then app.visible else false)
    menu_page:set_toggle("chauffeur_active", drive_active)
    menu_page:set_toggle("cancel_on_input", cancel_on_input)
    menu_page:set_toggle("keep_vehicle_warp", keep_vehicle_on_warp)
    menu_page:set_toggle("show_trip_pill", show_trip_pill)
    menu_page:set_label("cycle_style", "Driving Style: " .. st.label .. " [Ctrl+Shift+Y]")
end

local function set_driving_style(idx: number)
    local wrapped = ((idx - 1) % #DRIVING_STYLES) + 1
    style_index = wrapped
    vise.storage.set("style_index", style_index)
    if drive_active then
        pending_reapply_style = true
    end
    phone_rows_dirty = true
    sync_menu_state()
    show_toast("Chauffeur Style: " .. active_style().label, 1800)
end

local function queue_toggle_chauffeur_waypoint()
    if drive_active then
        pending_stop_drive_reason = "Stopped by user"
    else
        pending_drive_waypoint = true
    end
end

local function queue_drive_destination(dest: Destination)
    pending_drive_req = {
        name = dest.name,
        x = dest.x,
        y = dest.y,
        z = dest.z,
        is_waypoint = false,
    }
end

local function queue_warp_destination(dest: Destination)
    pending_warp_req = {
        name = dest.name,
        x = dest.x,
        y = dest.y,
        z = dest.z,
        heading_rad = dest.heading_rad,
        probe_ground = false,
    }
end

local function queue_drive_favorite(idx: number)
    local f = favorites[idx]
    if f == nil or not f.saved then
        show_toast("Favorite #" .. tostring(idx) .. " is empty", 1600)
        return
    end
    pending_drive_req = {
        name = f.name,
        x = f.x,
        y = f.y,
        z = f.z,
        is_waypoint = false,
    }
end

local function queue_warp_favorite(idx: number)
    local f = favorites[idx]
    if f == nil or not f.saved then
        show_toast("Favorite #" .. tostring(idx) .. " is empty", 1600)
        return
    end
    pending_warp_req = {
        name = f.name,
        x = f.x,
        y = f.y,
        z = f.z,
        heading_rad = f.heading_rad,
        probe_ground = false,
    }
end

-- ---------------------------------------------------------------------------
-- 6. Native-Styled In-Game Smartphone App (`PhoneApp.create_app`)
-- ---------------------------------------------------------------------------
local function rebuild_phone_rows()
    phone_rows_dirty = false
    local rows: { PhoneApp.AppRow } = {}

    if phone_screen == "home" then
        app.title = "ViceDrive"
        app.subtitle = if drive_active
            then ("Driving -> " .. drive_dest_name)
            elseif warp_phase ~= "idle" then ("Streaming -> " .. warp_name)
            else "Auto-Pilot & Safe Fast-Travel"

        local wp_detail = if has_waypoint and has_player_pos
            then format_dist(WorldNav.dist2d(player_x, player_y, wp_x, wp_y))
            elseif has_waypoint then "Pin Set"
            else "No Pin"

        table.insert(rows, { kind = "header", label = "Auto-Pilot Chauffeur" })
        table.insert(rows, {
            kind = "action",
            label = if drive_active then "Stop Chauffeur" else "Drive to Waypoint",
            detail = if drive_active then drive_eta_str else wp_detail,
            on_select = function()
                queue_toggle_chauffeur_waypoint()
                phone_rows_dirty = true
            end,
        })
        table.insert(rows, {
            kind = "choice",
            label = "Driving Style",
            choices = STYLE_CHOICES,
            value = style_index,
            on_change = function(val: any)
                if type(val) == "number" then
                    set_driving_style(val)
                end
            end,
        })

        table.insert(rows, { kind = "header", label = "Fast-Travel & Spots" })
        table.insert(rows, {
            kind = "action",
            label = "Fast-Travel Waypoint",
            detail = wp_detail,
            on_select = function()
                pending_warp_waypoint = true
                app.visible = false
            end,
        })
        table.insert(rows, {
            kind = "action",
            label = "Leonida Destinations",
            detail = tostring(#DESTINATIONS) .. " spots >",
            on_select = function()
                phone_screen = "destinations"
                phone_rows_dirty = true
            end,
        })
        table.insert(rows, {
            kind = "action",
            label = "Saved Favorites",
            detail = tostring(MAX_FAVORITES) .. " slots >",
            on_select = function()
                phone_screen = "favorites"
                phone_rows_dirty = true
            end,
        })
        table.insert(rows, {
            kind = "action",
            label = "Settings",
            detail = "Options >",
            on_select = function()
                phone_screen = "options"
                phone_rows_dirty = true
            end,
        })
        table.insert(rows, { kind = "info", label = "Ctrl+Shift: N Drive | T Warp | U Phone" })

    elseif phone_screen == "destinations" then
        app.title = "Destinations"
        app.subtitle = "10 Verified Leonida Landmarks"
        for i, dest in ipairs(DESTINATIONS) do
            local dist_lbl = if has_player_pos
                then format_dist(WorldNav.dist2d(player_x, player_y, dest.x, dest.y))
                else dest.region
            table.insert(rows, {
                kind = "action",
                label = dest.name,
                detail = dist_lbl,
                on_select = function()
                    phone_selected_dest = i
                    phone_screen = "dest_action"
                    phone_rows_dirty = true
                end,
            })
        end

    elseif phone_screen == "dest_action" then
        local dest = DESTINATIONS[phone_selected_dest] or DESTINATIONS[1]
        app.title = dest.name
        app.subtitle = dest.region
        table.insert(rows, { kind = "header", label = "Choose Action" })
        table.insert(rows, {
            kind = "action",
            label = "Chauffeur Drive Here",
            detail = active_style().name,
            on_select = function()
                queue_drive_destination(dest)
                app.visible = false
            end,
        })
        table.insert(rows, {
            kind = "action",
            label = "Safe Fast-Travel Here",
            detail = "Instant",
            on_select = function()
                queue_warp_destination(dest)
                app.visible = false
            end,
        })
        table.insert(rows, {
            kind = "action",
            label = "Set GPS Waypoint",
            detail = "Map Pin",
            on_select = function()
                pending_set_gps = { x = dest.x, y = dest.y, z = dest.z, name = dest.name }
                app.visible = false
            end,
        })
        table.insert(rows, {
            kind = "action",
            label = "< Back to Destinations",
            detail = "",
            on_select = function()
                phone_screen = "destinations"
                phone_rows_dirty = true
            end,
        })

    elseif phone_screen == "favorites" then
        app.title = "Saved Favorites"
        app.subtitle = "Persistent Custom Spots"
        for i = 1, MAX_FAVORITES do
            local f = favorites[i]
            local det = if not f.saved
                then "EMPTY"
                elseif has_player_pos then format_dist(WorldNav.dist2d(player_x, player_y, f.x, f.y))
                else "Saved"
            table.insert(rows, {
                kind = "action",
                label = string.format("#%d %s", i, f.name),
                detail = det,
                on_select = function()
                    phone_selected_fav = i
                    selected_fav_slot = i
                    vise.storage.set("selected_fav_slot", selected_fav_slot)
                    phone_screen = "fav_action"
                    phone_rows_dirty = true
                end,
            })
        end

    elseif phone_screen == "fav_action" then
        local idx = phone_selected_fav
        local f = favorites[idx] or favorites[1]
        app.title = string.format("#%d %s", idx, f.name)
        app.subtitle = if f.saved then "Saved Spot" else "Empty Slot"
        table.insert(rows, {
            kind = "action",
            label = "Save Current Location",
            detail = "Ctrl+Shift+V",
            on_select = function()
                pending_save_fav_slot = idx
                phone_rows_dirty = true
            end,
        })
        if f.saved then
            table.insert(rows, {
                kind = "action",
                label = "Chauffeur Drive Here",
                detail = active_style().name,
                on_select = function()
                    queue_drive_favorite(idx)
                    app.visible = false
                end,
            })
            table.insert(rows, {
                kind = "action",
                label = "Safe Fast-Travel Here",
                detail = "Instant",
                on_select = function()
                    queue_warp_favorite(idx)
                    app.visible = false
                end,
            })
            table.insert(rows, {
                kind = "action",
                label = "Clear Slot",
                detail = "Delete",
                on_select = function()
                    pending_clear_fav_slot = idx
                    phone_rows_dirty = true
                end,
            })
        end
        table.insert(rows, {
            kind = "action",
            label = "< Back to Favorites",
            detail = "",
            on_select = function()
                phone_screen = "favorites"
                phone_rows_dirty = true
            end,
        })

    elseif phone_screen == "options" then
        app.title = "ViceDrive Options"
        app.subtitle = "Chauffeur & Warp Settings"
        table.insert(rows, {
            kind = "toggle",
            label = "Manual Input Cancels",
            value = cancel_on_input,
            on_change = function(v: any)
                cancel_on_input = v == true
                vise.storage.set("cancel_on_input", cancel_on_input)
                sync_menu_state()
            end,
        })
        table.insert(rows, {
            kind = "toggle",
            label = "Auto-Brake on Arrival",
            value = brake_on_arrival,
            on_change = function(v: any)
                brake_on_arrival = v == true
                vise.storage.set("brake_on_arrival", brake_on_arrival)
            end,
        })
        table.insert(rows, {
            kind = "toggle",
            label = "Bring Car on Warp",
            value = keep_vehicle_on_warp,
            on_change = function(v: any)
                keep_vehicle_on_warp = v == true
                vise.storage.set("keep_vehicle_on_warp", keep_vehicle_on_warp)
                sync_menu_state()
            end,
        })
        table.insert(rows, {
            kind = "toggle",
            label = "Register Phone Grid Tile",
            value = register_phone_tile,
            on_change = function(v: any)
                register_phone_tile = v == true
                vise.storage.set("register_phone_tile", register_phone_tile)
            end,
        })
        table.insert(rows, {
            kind = "toggle",
            label = "Auto-Open With Phone",
            value = follow_phone,
            on_change = function(v: any)
                follow_phone = v == true
                vise.storage.set("follow_phone", follow_phone)
            end,
        })
        table.insert(rows, {
            kind = "toggle",
            label = "Show Active Trip Pill",
            value = show_trip_pill,
            on_change = function(v: any)
                show_trip_pill = v == true
                vise.storage.set("show_trip_pill", show_trip_pill)
                sync_menu_state()
            end,
        })
        table.insert(rows, {
            kind = "toggle",
            label = "Speed in MPH",
            value = use_mph,
            on_change = function(v: any)
                use_mph = v == true
                vise.storage.set("use_mph", use_mph)
            end,
        })
    end

    app:set_rows(rows)
end

app = PhoneApp.create_app({
    id = "vicedrive",
    title = "ViceDrive",
    subtitle = "Auto-Pilot & Safe Fast-Travel",
    theme = {
        bg = { 0.05, 0.07, 0.12, 0.96 },
        header_bg = { 0.08, 0.12, 0.22, 0.98 },
        accent = { 0.24, 0.80, 0.98, 1.00 },
        row_bg = { 0.09, 0.12, 0.20, 0.92 },
        row_selected = { 0.14, 0.24, 0.36, 0.98 },
        text = { 0.95, 0.97, 1.00, 1.00 },
        muted = { 0.62, 0.70, 0.82, 1.00 },
        danger = { 0.95, 0.34, 0.38, 1.00 },
        border = { 0.24, 0.62, 0.88, 0.88 },
    },
    on_back = function()
        if phone_screen == "dest_action" then
            phone_screen = "destinations"
            phone_rows_dirty = true
        elseif phone_screen == "fav_action" then
            phone_screen = "favorites"
            phone_rows_dirty = true
        elseif phone_screen ~= "home" then
            phone_screen = "home"
            phone_rows_dirty = true
        else
            app.visible = false
            sync_menu_state()
        end
    end,
})

rebuild_phone_rows()

-- Register `vise-menu` Extensions items (compact footprint)
menu_page:add_toggle("phone_open", "ViceDrive Phone App [Ctrl+Shift+U]", "Open or close the ViceDrive smartphone app overlay.", false, function(on: boolean)
    app.visible = on
    if on then
        phone_screen = "home"
        phone_rows_dirty = true
    end
    sync_menu_state()
end)
menu_page:add_toggle("chauffeur_active", "Auto-Pilot to Waypoint [Ctrl+Shift+N]", "Engage or disengage road-following AI chauffeur to your map pin.", false, function(on: boolean)
    if on and not drive_active then
        pending_drive_waypoint = true
    elseif not on and drive_active then
        pending_stop_drive_reason = "Stopped from menu"
    end
end)
menu_page:add_action("cycle_style", "Driving Style: Cruise (85 km/h) [Ctrl+Shift+Y]", "Cycle Chill, Cruise, Fast, and Rush driving speeds.", function()
    set_driving_style(style_index + 1)
end)
menu_page:add_action("warp_waypoint", "Safe Fast-Travel to Waypoint [Ctrl+Shift+T]", "Collision-streamed zero-fall-through warp to your active map pin.", function()
    pending_warp_waypoint = true
end)
menu_page:add_action("save_fav", "Save Current Spot to Favorite [Ctrl+Shift+V]", "Save your current coordinates and heading into the active favorite slot.", function()
    pending_save_fav_slot = selected_fav_slot
end)
menu_page:add_action("warp_vice_beach", "Fast-Travel: Vice Beach South", "Warp cleanly to Vice Beach South & East Bay.", function()
    queue_warp_destination(DESTINATIONS[4])
end)
menu_page:add_action("warp_keys", "Fast-Travel: Vice Keys Waterfront", "Warp cleanly to Vice Keys southern archipelago.", function()
    queue_warp_destination(DESTINATIONS[5])
end)
menu_page:add_action("warp_gellhorn", "Fast-Travel: Port Gellhorn", "Warp cleanly to Port Gellhorn in northwest Leonida.", function()
    queue_warp_destination(DESTINATIONS[9])
end)
menu_page:add_action("warp_kalaga", "Fast-Travel: Mt. Kalaga Peak", "Warp cleanly to Mt. Kalaga scenic peak (154m).", function()
    queue_warp_destination(DESTINATIONS[10])
end)
menu_page:add_toggle("cancel_on_input", "Cancel Chauffeur on Manual Input", "Instantly hand back control when you steer or brake.", cancel_on_input, function(on: boolean)
    cancel_on_input = on
    vise.storage.set("cancel_on_input", cancel_on_input)
    phone_rows_dirty = true
    sync_menu_state()
end)
menu_page:add_toggle("keep_vehicle_warp", "Keep Vehicle on Fast-Travel", "Bring your active car along and land it squarely on pavement.", keep_vehicle_on_warp, function(on: boolean)
    keep_vehicle_on_warp = on
    vise.storage.set("keep_vehicle_on_warp", keep_vehicle_on_warp)
    phone_rows_dirty = true
    sync_menu_state()
end)
menu_page:add_toggle("show_trip_pill", "Show Active Trip Pill", "Show compact bottom-center ETA/status pill while Chauffeur or Warp is active.", show_trip_pill, function(on: boolean)
    show_trip_pill = on
    vise.storage.set("show_trip_pill", show_trip_pill)
    phone_rows_dirty = true
    sync_menu_state()
end)

sync_menu_state()
bridge:sync(true)

-- DLSS-G focus-safe Ctrl+Shift hotkeys (never triggers Windows Alt WM_SYSKEYDOWN focus loss!)
local key_toggle_phone = MenuBridge.bind_key("U", { ctrl = true, shift = true })
local key_cycle_style = MenuBridge.bind_key("Y", { ctrl = true, shift = true })
local key_toggle_drive = MenuBridge.bind_key("N", { ctrl = true, shift = true })
local key_warp_wp = MenuBridge.bind_key("T", { ctrl = true, shift = true })
local key_save_fav = MenuBridge.bind_key("V", { ctrl = true, shift = true })

-- Cross-script event subscriptions
vise.events.on("vise.mods.restore_all", function()
    pending_restore = true
end)

vise.events.on("golden_hour:photo_mode", function(payload: any)
    if type(payload) == "table" and type(payload.active) == "boolean" then
        photo_mode_hidden = payload.active
    end
end)

-- ---------------------------------------------------------------------------
-- 7. Native Chauffeur & Collision-Streamed Warp Engine (`vise.on_tick` ONLY)
-- ---------------------------------------------------------------------------
local function stop_chauffeur_native(reason: string, arrived: boolean?)
    local was_active = drive_active
    local prev_dest = drive_dest_name
    local veh = drive_vehicle

    drive_active = false
    drive_vehicle = nil
    drive_elapsed_s = 0.0
    drive_eta_str = "--"

    local ped = ViseHelpers.player_ped()
    if ped ~= nil then
        -- Verified GTA VI 1.0.2.1 ABI: TASK::CLEAR_PED_TASKS ("h,b->") keeps ped smoothly seated.
        pcall(vise.native.call, "TASK::CLEAR_PED_TASKS", "h,b->", ped, true)
    end

    if arrived == true and brake_on_arrival and veh ~= nil and VehicleHelpers.is_valid_vehicle(veh) then
        local ok_s, spd = VehicleHelpers.get_speed_mps(veh)
        if ok_s and spd < 12.0 then
            ViseHelpers.set_vehicle_forward_speed(veh, 0.0, false)
        end
    end

    if was_active then
        phone_rows_dirty = true
        sync_menu_state()
        if arrived == true then
            show_toast("Arrived at " .. prev_dest, 2400)
            pcall(vise.events.emit, "autopilot:arrived", { dest = prev_dest })
        else
            show_toast("Chauffeur OFF (" .. reason .. ")", 1800)
        end
        vise.log("autopilot_chauffeur: stopped (" .. reason .. ")")
    end
end

local function start_chauffeur_native(req: DriveRequest)
    local ped = ViseHelpers.player_ped()
    if ped == nil then
        show_toast("Player unavailable", 1600)
        return
    end
    local veh = VehicleHelpers.current_vehicle(ped)
    if veh == nil then
        show_toast("Get inside a vehicle to use Chauffeur!", 2200)
        return
    end

    local tx = clamp(req.x, LEONIDA_MIN_X, LEONIDA_MAX_X)
    local ty = clamp(req.y, LEONIDA_MIN_Y, LEONIDA_MAX_Y)
    local tz = req.z
    local st = active_style()

    -- Ensure engine is on and issue verified road-following drive task
    pcall(vise.native.call, "VEHICLE::SET_VEHICLE_ENGINE_ON", "h,b,b,b->", veh, true, true, false)
    local ok = ViseHelpers.drive_vehicle_to_coord(veh, tx, ty, tz, st.speed_mps)
    if not ok then
        show_toast("Chauffeur task failed", 1800)
        return
    end

    drive_active = true
    drive_dest_name = req.name
    drive_dest_x, drive_dest_y, drive_dest_z = tx, ty, tz
    drive_is_waypoint = req.is_waypoint
    drive_vehicle = veh
    drive_elapsed_s = 0.0
    if has_player_pos then
        drive_dist_m = WorldNav.dist2d(player_x, player_y, tx, ty)
        drive_eta_str = format_eta(drive_dist_m, st.speed_mps)
    else
        drive_dist_m = 0.0
        drive_eta_str = "--"
    end

    phone_rows_dirty = true
    sync_menu_state()
    show_toast(string.format("Chauffeur -> %s (%s)", req.name, st.name), 2400)
    pcall(vise.events.emit, "autopilot:started", {
        dest = req.name,
        style = st.id,
        speed_kmh = st.speed_kmh,
        dist_m = math.floor(drive_dist_m + 0.5),
    })
    vise.log(string.format(
        "autopilot_chauffeur: driving to '%s' (%.0f, %.0f) at %d km/h",
        req.name,
        tx,
        ty,
        st.speed_kmh
    ))
end

local function has_manual_override_input(): boolean
    if app.visible then
        return false
    end
    if vise.input.is_down("W") or vise.input.is_down("S") or vise.input.is_down("A") or vise.input.is_down("D") or vise.input.is_down("SPACE") then
        return true
    end
    if vise.input.pad_connected() then
        if math.abs(vise.input.pad_axis("LX")) > 0.45 then
            return true
        end
        if vise.input.pad_axis("RT") > 0.45 or vise.input.pad_axis("LT") > 0.45 then
            return true
        end
    end
    return false
end

local function cancel_warp_native(reason: string)
    if warp_target ~= nil and ViseHelpers.entity_exists(warp_target) then
        pcall(vise.native.call, "ENTITY::FREEZE_ENTITY_POSITION", "h,b->", warp_target, false)
    end
    if warp_load_scene_active then
        ViseHelpers.load_scene_stop()
        warp_load_scene_active = false
    end
    pcall(vise.native.call, "STREAMING::CLEAR_FOCUS", "->")
    warp_phase = "idle"
    warp_target = nil
    warp_elapsed_s = 0.0
    warp_settle_s = 0.0
    warp_ready_samples = 0
    phone_rows_dirty = true
    if reason ~= "" then
        show_toast(reason, 1800)
    end
end

local function begin_safe_warp_native(req: WarpRequest)
    local ped = ViseHelpers.player_ped()
    if ped == nil then
        show_toast("Cannot fast-travel right now", 1800)
        return
    end
    if ViseHelpers.is_player_switch_in_progress() then
        show_toast("Wait for character switch to finish", 1800)
        return
    end

    if drive_active then
        stop_chauffeur_native("Fast-travel started", false)
    end
    if warp_phase ~= "idle" then
        cancel_warp_native("")
    end

    local target: string = ped
    local is_veh = false
    if keep_vehicle_on_warp then
        local veh = VehicleHelpers.current_vehicle(ped)
        if veh ~= nil then
            target = veh
            is_veh = true
        end
    end

    warp_name = req.name
    warp_target = target
    warp_is_vehicle = is_veh
    warp_x = clamp(req.x, LEONIDA_MIN_X, LEONIDA_MAX_X)
    warp_y = clamp(req.y, LEONIDA_MIN_Y, LEONIDA_MAX_Y)
    warp_z = if req.probe_ground and math.abs(req.z) < 0.5 then 35.0 else req.z
    warp_heading_rad = req.heading_rad
    warp_probe_ground = req.probe_ground
    warp_elapsed_s = 0.0
    warp_settle_s = 0.0
    warp_ready_samples = 0
    warp_phase = "streaming"

    pcall(vise.native.call, "ENTITY::FREEZE_ENTITY_POSITION", "h,b->", target, true)
    pcall(vise.native.call, "STREAMING::SET_FOCUS_POS_AND_VEL", "v3,v3->", warp_x, warp_y, warp_z, 0.0, 0.0, 0.0)
    if ViseHelpers.is_load_scene_active() then
        ViseHelpers.load_scene_stop()
    end
    warp_load_scene_active = ViseHelpers.load_scene_start_sphere(warp_x, warp_y, warp_z, 60.0, 0)
    pcall(vise.native.call, "STREAMING::REQUEST_COLLISION_AT_COORD", "v3->", warp_x, warp_y, warp_z)

    phone_rows_dirty = true
    show_toast("Streaming -> " .. req.name .. "...", 3000)
    vise.log(string.format("autopilot_chauffeur: streaming warp to '%s' (%.1f, %.1f, %.1f)", req.name, warp_x, warp_y, warp_z))
end

local function finish_warp_placement_native(target: string)
    local resolved_z = warp_z
    if warp_probe_ground then
        -- Probe exact loaded terrain height so 2D map waypoints never fall through the map!
        local gz, _found = WorldNav.resolve_ground_z(warp_x, warp_y, math.max(warp_z, 35.0), 25.0)
        resolved_z = gz
    end
    local land_z = resolved_z + (if warp_is_vehicle then 0.65 else 0.35)

    pcall(
        vise.native.call,
        "ENTITY::SET_ENTITY_COORDS_NO_OFFSET",
        "h,v3,b,b,b,f32->",
        target,
        warp_x,
        warp_y,
        land_z,
        false,
        false,
        false,
        0.0
    )
    if warp_heading_rad ~= nil then
        pcall(vise.native.call, "ENTITY::SET_ENTITY_HEADING", "h,f32->", target, warp_heading_rad)
    end
    if warp_is_vehicle then
        ViseHelpers.set_vehicle_on_ground_properly(target, true, 0, true)
    else
        pcall(vise.native.call, "ENTITY::PLACE_ENTITY_ON_GROUND_PROPERLY", "h,b->b", target, false)
    end
    pcall(vise.native.call, "ENTITY::FREEZE_ENTITY_POSITION", "h,b->", target, false)

    warp_z = land_z
    warp_phase = "settling"
    warp_settle_s = 0.0
end

local function save_favorite_native(slot_idx: number)
    local idx = clamp_int(slot_idx, 1, MAX_FAVORITES)
    selected_fav_slot = idx
    vise.storage.set("selected_fav_slot", selected_fav_slot)

    local ped = ViseHelpers.player_ped()
    if ped == nil then
        show_toast("Cannot save spot right now", 1600)
        return
    end
    local veh = VehicleHelpers.current_vehicle(ped)
    local ent = veh or ped
    local ok_p, x, y, z = ViseHelpers.entity_coords(ent)
    if not ok_p then
        show_toast("Failed to read coordinates", 1600)
        return
    end
    local ok_h, hdg = ViseHelpers.entity_heading(ent)
    local f = favorites[idx]
    f.saved = true
    f.x = clamp(x, LEONIDA_MIN_X, LEONIDA_MAX_X)
    f.y = clamp(y, LEONIDA_MIN_Y, LEONIDA_MAX_Y)
    f.z = z
    f.heading_rad = if ok_h then hdg else 0.0
    persist_favorite(idx)

    phone_rows_dirty = true
    show_toast(string.format("Saved #%d %s", idx, f.name), 2000)
    vise.log(string.format("autopilot_chauffeur: saved favorite #%d at (%.1f, %.1f, %.1f)", idx, f.x, f.y, f.z))
end

local function unregister_phone_home_tile()
    if phone_grid_id ~= nil and type(vise.gameui) == "table" and type(vise.gameui.phone) == "table" then
        pcall(vise.gameui.phone.app_remove, phone_grid_id)
    end
    phone_grid_id = nil
end

if type(vise.on_unload) == "function" then
    pcall(vise.on_unload, function(reason: string?)
        cancel_timers()
        unregister_phone_home_tile()
        if reason ~= "shutdown" and vise.native.available() then
            if drive_active then
                stop_chauffeur_native(reason or "unload", false)
            end
            if warp_phase ~= "idle" then
                cancel_warp_native("")
            end
        else
            drive_active = false
            warp_phase = "idle"
        end
        if reason ~= "reload" then
            pcall(function()
                bridge:sync(true)
            end)
        end
        vise.log("autopilot_chauffeur: unloaded cleanly (" .. tostring(reason or "unload") .. ")")
    end)
end

if not vise.native.available() then
    vise.log("autopilot_chauffeur: loaded in offline mode (natives unavailable)")
else
    vise.log("autopilot_chauffeur: ready (Ctrl+Shift+U Phone | Ctrl+Shift+N Chauffeur | Ctrl+Shift+Y Style | Ctrl+Shift+T Safe Warp | Ctrl+Shift+V Save Spot)")
end

-- ---------------------------------------------------------------------------
-- 8. Main Tick Loop (all native calls & state machines live strictly here)
-- ---------------------------------------------------------------------------
vise.on_tick(function(dt: number)
    local safe_dt = clamp(if dt > 0.0 then dt else (1.0 / 60.0), 0.001, 0.1)

    -- 1) Opt-in GameUI phone home tile dispatch (disabled by default to avoid
    --    Scaleform phone grid hooks & per-frame GameUI.update overhead when idle!)
    if (register_phone_tile or follow_phone) and type(vise.gameui) == "table" and vise.gameui.available() then
        pcall(GameUI.update)
        if register_phone_tile and not phone_home_registered then
            phone_home_registered = true
            local ok_reg, id = pcall(PhoneApp.register_home, {
                id = "vicedrive",
                label = "ViceDrive",
                icon_path = "examples/ui_kit_examples/icon_pin.png",
                on_open = function()
                    app.visible = true
                    phone_screen = "home"
                    phone_rows_dirty = true
                    sync_menu_state()
                end,
            })
            if ok_reg and type(id) == "number" then
                phone_grid_id = id
            end
        end
        if follow_phone and type(vise.gameui.phone) == "table" then
            local open_now = vise.gameui.phone.is_open()
            if open_now ~= app.visible then
                app.visible = open_now
                if open_now then
                    phone_rows_dirty = true
                end
            end
        end
    end

    -- 2) Poll `vise-menu` Extensions commands at 2 Hz (avoids per-frame disk I/O!)
    bridge_poll_accum_s += safe_dt
    if bridge_poll_accum_s >= 0.5 then
        bridge_poll_accum_s = 0.0
        bridge:poll()
    end

    -- 3) Rising-edge Alt hotkeys (check multi-modifier first)
    if key_cycle_style() then
        set_driving_style(style_index + 1)
    elseif key_toggle_phone() then
        app.visible = not app.visible
        if app.visible then
            phone_screen = "home"
            phone_rows_dirty = true
        end
        sync_menu_state()
    elseif key_toggle_drive() then
        queue_toggle_chauffeur_waypoint()
    elseif key_warp_wp() then
        pending_warp_waypoint = true
    elseif key_save_fav() then
        pending_save_fav_slot = selected_fav_slot
    end

    -- 4) Drive Phone App keyboard/gamepad navigation while open
    if app.visible and not photo_mode_hidden then
        app:handle_input()
    end

    if phone_rows_dirty then
        rebuild_phone_rows()
    end

    -- 5) Sync dirty `custom_menu.json` at most 4 Hz
    last_menu_sync_s += safe_dt
    if bridge:is_dirty() and last_menu_sync_s >= 0.25 then
        last_menu_sync_s = 0.0
        bridge:sync(false)
    end

    if pending_restore then
        pending_restore = false
        if vise.native.available() then
            if drive_active then
                stop_chauffeur_native("Restore all", false)
            end
            if warp_phase ~= "idle" then
                cancel_warp_native("Warp cancelled")
            end
        end
        app.visible = false
        sync_menu_state()
        return
    end

    if not vise.native.available() then
        has_player_pos = false
        return
    end

    -- 6) Flush queued native actions
    if pending_clear_fav_slot ~= nil then
        local slot = pending_clear_fav_slot
        pending_clear_fav_slot = nil
        local f = favorites[slot]
        if f ~= nil then
            f.saved = false
            f.x, f.y, f.z, f.heading_rad = 0.0, 0.0, 0.0, 0.0
            persist_favorite(slot)
            phone_rows_dirty = true
            show_toast("Cleared Favorite #" .. tostring(slot), 1600)
        end
    end

    if pending_save_fav_slot ~= nil then
        local slot = pending_save_fav_slot
        pending_save_fav_slot = nil
        save_favorite_native(slot)
    end

    if pending_set_gps ~= nil then
        local gps = pending_set_gps
        pending_set_gps = nil
        ViseHelpers.set_new_waypoint_at_coord(gps.x, gps.y, gps.z, 0)
        show_toast("GPS Set -> " .. gps.name, 1800)
    end

    if pending_stop_drive_reason ~= nil then
        local r = pending_stop_drive_reason
        pending_stop_drive_reason = nil
        stop_chauffeur_native(r, false)
    end

    if pending_drive_waypoint then
        pending_drive_waypoint = false
        local ok_wp, wx, wy, wz = ViseHelpers.get_waypoint_coords()
        if not ok_wp then
            show_toast("Set a map waypoint first!", 2000)
        else
            start_chauffeur_native({
                name = "Map Waypoint",
                x = wx,
                y = wy,
                z = wz,
                is_waypoint = true,
            })
        end
    end

    if pending_drive_req ~= nil then
        local req = pending_drive_req
        pending_drive_req = nil
        start_chauffeur_native(req)
    end

    if pending_reapply_style then
        pending_reapply_style = false
        if drive_active and drive_vehicle ~= nil and VehicleHelpers.is_valid_vehicle(drive_vehicle) then
            ViseHelpers.drive_vehicle_to_coord(drive_vehicle, drive_dest_x, drive_dest_y, drive_dest_z, active_style().speed_mps)
        end
    end

    if pending_warp_waypoint then
        pending_warp_waypoint = false
        local ok_wp, wx, wy, wz = ViseHelpers.get_waypoint_coords()
        if not ok_wp then
            show_toast("Set a map waypoint first!", 2000)
        else
            begin_safe_warp_native({
                name = "Map Waypoint",
                x = wx,
                y = wy,
                z = wz,
                heading_rad = nil,
                probe_ground = true,
            })
        end
    end

    if pending_warp_req ~= nil then
        local req = pending_warp_req
        pending_warp_req = nil
        begin_safe_warp_native(req)
    end

    -- 7) True zero-cost idle path: poll player pos, vehicle speed & waypoint at 4 Hz
    --    ONLY while Chauffeur, Safe Warp, or the Phone App is actively in use!
    if drive_active or warp_phase ~= "idle" or app.visible then
        poll_accum_s += safe_dt
        if poll_accum_s >= 0.25 then
            poll_accum_s = 0.0
            local ok_pos, px, py, pz = WorldNav.player_coords()
            if ok_pos then
                player_x, player_y, player_z = px, py, pz
                has_player_pos = true
            else
                has_player_pos = false
            end

            local veh = VehicleHelpers.current_vehicle()
            if veh ~= nil then
                player_in_veh = true
                local ok_s, spd = VehicleHelpers.get_speed_mps(veh)
                cur_speed_mps = if ok_s then spd else 0.0
            else
                player_in_veh = false
                cur_speed_mps = 0.0
            end

            local ok_wp, wx, wy, wz = ViseHelpers.get_waypoint_coords()
            if ok_wp then
                has_waypoint = true
                wp_x, wp_y, wp_z = wx, wy, wz
            else
                has_waypoint = false
            end

            if app.visible and phone_screen == "home" then
                phone_rows_dirty = true
            end
        end
    end

    -- 8) Active Chauffeur Watchdog (manual takeover, arrival, waypoint re-route)
    if drive_active then
        drive_elapsed_s += safe_dt
        local cur_veh = VehicleHelpers.current_vehicle()
        if cur_veh == nil or (drive_vehicle ~= nil and cur_veh ~= drive_vehicle) then
            stop_chauffeur_native("Exited vehicle", false)
        elseif cancel_on_input and drive_elapsed_s >= MANUAL_GRACE_S and has_manual_override_input() then
            stop_chauffeur_native("Manual takeover", false)
        elseif has_player_pos then
            -- Re-route seamlessly if the player moves their map pin mid-trip
            if drive_is_waypoint and has_waypoint then
                if WorldNav.dist2d(drive_dest_x, drive_dest_y, wp_x, wp_y) > WAYPOINT_REROUTE_M then
                    drive_dest_x, drive_dest_y, drive_dest_z = wp_x, wp_y, wp_z
                    ViseHelpers.drive_vehicle_to_coord(cur_veh, drive_dest_x, drive_dest_y, drive_dest_z, active_style().speed_mps)
                    show_toast("Chauffeur Re-Routed to New Pin", 1600)
                end
            end

            drive_dist_m = WorldNav.dist2d(player_x, player_y, drive_dest_x, drive_dest_y)
            local ref_spd = math.max(cur_speed_mps, active_style().speed_mps * 0.65)
            drive_eta_str = format_eta(drive_dist_m, ref_spd)

            if drive_dist_m <= ARRIVAL_DIST_M then
                stop_chauffeur_native("Arrived", true)
            end
        end
    end

    -- 9) Collision-Streamed Safe Fast-Travel State Machine
    if warp_phase == "streaming" then
        warp_elapsed_s += safe_dt
        local target = warp_target
        if target == nil or not ViseHelpers.entity_exists(target) then
            cancel_warp_native("Warp cancelled")
            return
        end

        pcall(vise.native.call, "STREAMING::REQUEST_COLLISION_AT_COORD", "v3->", warp_x, warp_y, warp_z)
        local scene_ok = if warp_load_scene_active then ViseHelpers.is_load_scene_loaded() else true
        local ok_col, col_ready = pcall(
            vise.native.call,
            "ENTITY::HAS_COLLISION_LOADED_AROUND_POSITION",
            "v3->b",
            warp_x,
            warp_y,
            warp_z
        )
        if scene_ok and ok_col and col_ready == true then
            warp_ready_samples += 1
        else
            warp_ready_samples = 0
        end

        if (warp_elapsed_s >= STREAM_MIN_WAIT_S and warp_ready_samples >= STREAM_READY_SAMPLES)
            or warp_elapsed_s >= STREAM_TIMEOUT_S then
            finish_warp_placement_native(target)
        end
    elseif warp_phase == "settling" then
        warp_settle_s += safe_dt
        if warp_settle_s >= SETTLE_DURATION_S then
            if warp_load_scene_active then
                ViseHelpers.load_scene_stop()
                warp_load_scene_active = false
            end
            pcall(vise.native.call, "STREAMING::CLEAR_FOCUS", "->")
            local arrived_name = warp_name
            local ax, ay, az = warp_x, warp_y, warp_z
            local used_veh = warp_is_vehicle
            warp_phase = "idle"
            warp_target = nil
            phone_rows_dirty = true
            show_toast("Arrived -> " .. arrived_name, 2200)
            pcall(vise.events.emit, "autopilot:warped", {
                dest = arrived_name,
                x = ax,
                y = ay,
                z = az,
                vehicle = used_veh,
            })
            vise.log(string.format("autopilot_chauffeur: fast-traveled to '%s' (%.1f, %.1f, %.1f)", arrived_name, ax, ay, az))
        end
    end
end)

-- ---------------------------------------------------------------------------
-- 9. Overlay Control Panel (`vise.ui.on_menu` - ZERO native calls)
-- ---------------------------------------------------------------------------
vise.ui.on_menu(function()
    vise.ui.push_color("title_bg", 0.07, 0.13, 0.24, 0.96)
    vise.ui.push_color("border", 0.24, 0.80, 0.98, 0.90)
    vise.ui.push_color("button", 0.11, 0.20, 0.34, 0.92)
    vise.ui.push_color("button_hover", 0.24, 0.72, 0.96, 0.94)

    vise.ui.window("ViceDrive - Auto-Pilot & Safe Fast-Travel", function()
        local wp_status = if has_waypoint and has_player_pos
            then format_dist(WorldNav.dist2d(player_x, player_y, wp_x, wp_y))
            elseif has_waypoint then "Active"
            else "None"
        vise.ui.text(string.format(
            "Chauffeur: %s  |  Style: %s  |  Waypoint: %s",
            if drive_active then ("DRIVING (" .. drive_eta_str .. ")") else "IDLE",
            active_style().name,
            wp_status
        ))
        vise.ui.separator()

        if vise.ui.button(if app.visible then "Close Phone App (Ctrl+Shift+U)" else "Open Phone App (Ctrl+Shift+U)") then
            app.visible = not app.visible
            if app.visible then
                phone_screen = "home"
                phone_rows_dirty = true
            end
            sync_menu_state()
        end
        vise.ui.same_line()
        if vise.ui.button(if drive_active then "Stop Chauffeur (Ctrl+Shift+N)" else "Drive Waypoint (Ctrl+Shift+N)") then
            queue_toggle_chauffeur_waypoint()
        end
        vise.ui.same_line()
        if vise.ui.button("Fast-Travel Pin (Ctrl+Shift+T)") then
            pending_warp_waypoint = true
        end

        vise.ui.text("Driving Style (Ctrl+Shift+Y):")
        for i, st in ipairs(DRIVING_STYLES) do
            if i > 1 then
                vise.ui.same_line()
            end
            if vise.ui.button(st.name) then
                set_driving_style(i)
            end
        end

        vise.ui.separator()
        vise.ui.text("Quick Safe Fast-Travel (10 Verified Leonida Spots):")
        for i, dest in ipairs(DESTINATIONS) do
            if i % 2 == 0 then
                vise.ui.same_line()
            end
            if vise.ui.button(dest.name) then
                queue_warp_destination(dest)
            end
        end

        vise.ui.separator()
        vise.ui.text("Saved Favorites (Ctrl+Shift+V saves active slot #" .. tostring(selected_fav_slot) .. "):")
        for i = 1, MAX_FAVORITES do
            local f = favorites[i]
            local det = if f.saved and has_player_pos
                then format_dist(WorldNav.dist2d(player_x, player_y, f.x, f.y))
                elseif f.saved then "Saved"
                else "Empty"
            vise.ui.text(string.format("#%d %s [%s]", i, f.name, det))
            vise.ui.same_line()
            if vise.ui.button("Save##" .. tostring(i)) then
                pending_save_fav_slot = i
            end
            if f.saved then
                vise.ui.same_line()
                if vise.ui.button("Drive##" .. tostring(i)) then
                    queue_drive_favorite(i)
                end
                vise.ui.same_line()
                if vise.ui.button("Warp##" .. tostring(i)) then
                    queue_warp_favorite(i)
                end
            end
        end

        vise.ui.separator()
        local n_cancel, c_chg = vise.ui.checkbox("Manual Input Cancels Chauffeur", cancel_on_input)
        if c_chg then
            cancel_on_input = n_cancel
            vise.storage.set("cancel_on_input", cancel_on_input)
            phone_rows_dirty = true
            sync_menu_state()
        end
        vise.ui.same_line()
        local n_veh, v_chg = vise.ui.checkbox("Bring Car on Warp", keep_vehicle_on_warp)
        if v_chg then
            keep_vehicle_on_warp = n_veh
            vise.storage.set("keep_vehicle_on_warp", keep_vehicle_on_warp)
            phone_rows_dirty = true
            sync_menu_state()
        end

        local n_brk, b_chg = vise.ui.checkbox("Auto-Brake on Arrival", brake_on_arrival)
        if b_chg then
            brake_on_arrival = n_brk
            vise.storage.set("brake_on_arrival", brake_on_arrival)
            phone_rows_dirty = true
        end
        vise.ui.same_line()
        local n_pill, p_chg = vise.ui.checkbox("Show Trip Pill", show_trip_pill)
        if p_chg then
            show_trip_pill = n_pill
            vise.storage.set("show_trip_pill", show_trip_pill)
            phone_rows_dirty = true
            sync_menu_state()
        end
    end, {
        x = 40,
        y = 460,
        w = 430,
        auto_resize = true,
        bg = { 0.04, 0.06, 0.11, 0.93 },
    })

    vise.ui.pop_color(4)
end)

-- ---------------------------------------------------------------------------
-- 10. HUD Overlay: ViceDrive Phone App + Bottom-Center Active Trip Pill
-- ---------------------------------------------------------------------------
vise.ui.on_hud(function()
    if photo_mode_hidden then
        return
    end

    -- 1) Draw native-styled ViceDrive smartphone app clipped inside phone screen rect
    if app.visible and app.installed then
        app:draw()
    end

    -- 2) Draw compact bottom-center trip pill ONLY while Chauffeur/Warp is active or toast shown
    local show_pill_now = (show_trip_pill and (drive_active or warp_phase ~= "idle")) or (toast_text ~= nil)
    if not show_pill_now then
        return
    end

    local vw, vh = vise.ui.viewport_size()
    if vw <= 0 or vh <= 0 then
        vw, vh = 1920, 1080
    end

    local w = 388
    local h = 58
    local x = math.floor((vw - w) * 0.5)
    local y = vh - h - 28

    local ar, ag, ab = 0.24, 0.80, 0.98
    if warp_phase ~= "idle" then
        ar, ag, ab = 0.82, 0.48, 0.99
    elseif drive_active then
        ar, ag, ab = 0.20, 0.88, 0.78
    end

    local drew_grad = vise.ui.draw_rect_gradient(x, y, w, h, 0.05, 0.08, 0.14, 0.88, 0.03, 0.04, 0.09, 0.82, 0)
    if not drew_grad then
        vise.ui.draw_rect(x, y, w, h, 0.05, 0.08, 0.14, 0.86, 8.0)
    end
    vise.ui.draw_rect(x, y, 4, h, ar, ag, ab, 0.98, 2.0)
    vise.ui.draw_rect_outline(x, y, w, h, ar, ag, ab, 0.34, 8.0, 1.0)

    if warp_phase ~= "idle" then
        vise.ui.draw_text(x + 14, y + 8, "VICEDRIVE SAFE FAST-TRAVEL  |  STREAMING", ar, ag, ab, 1.0)
        vise.ui.draw_text(x + 14, y + 29, "Loading collision & terrain for " .. warp_name .. "...", 0.94, 0.96, 1.0, 1.0)
    elseif drive_active then
        local hdr = string.format("VICEDRIVE CHAUFFEUR  |  %s  |  %s", active_style().name, format_speed_label(cur_speed_mps))
        vise.ui.draw_text(x + 14, y + 8, hdr, ar, ag, ab, 1.0)
        local body = if toast_text ~= nil
            then toast_text
            else string.format(
                "%s  |  %s  |  ETA %s  (Steer/Ctrl+Shift+N to take over)",
                drive_dest_name,
                format_dist(drive_dist_m),
                drive_eta_str
            )
        vise.ui.draw_text(x + 14, y + 29, body, 0.95, 0.97, 1.0, 1.0)
    elseif toast_text ~= nil then
        vise.ui.draw_text(x + 14, y + 8, "VICEDRIVE", ar, ag, ab, 1.0)
        vise.ui.draw_text(x + 14, y + 29, toast_text, 0.95, 0.97, 1.0, 1.0)
    end
end)
