# Changelog

All notable changes to **ViceDrive - Auto-Pilot Chauffeur & Safe Fast-Travel** will be documented in this file.

## [1.0.1] - 2026-12-26

### Fixed & Improved
- **True Zero-Cost Idle Path**: Eliminated 4 Hz background native polling (`player_coords`, `current_vehicle`, `get_waypoint_coords`) while Chauffeur, Safe Warp, and the Phone App are idle — **0 native calls/frame when idle**.
- **Opt-In Scaleform Phone Home Tile (`register_phone_tile = false` by default)**: Stops per-frame `GameUI.update()` calls and repeated Scaleform phone grid hooks unless explicitly opted into in ViceDrive Options (you can still open ViceDrive anytime via `Ctrl+Shift+U` or trigger Chauffeur/Warp directly via hotkeys with full DLSS Frame Generation compatibility).
- **DLSS Frame Generation Focus-Safe Hotkeys (`Ctrl+Shift+...`)**: Replaced all `Alt+...` shortcuts with `Ctrl+Shift+U/N/Y/T/V` so Windows `WM_SYSKEYDOWN` never bounces focus or resets DLSS-G.
- **Throttled Menu Bridge Polling**: Throttled `bridge:poll()` from every frame to 2 Hz, eliminating per-frame disk I/O stalls on GTA VI's script thread.

## [1.0.0] - 2026-12-26

### Added
- **In-Game Smartphone App (`ViceDrive`, `Alt+U` & Phone Grid Tile)**:
  - Native-styled multi-screen phone app (`phone_app` + `game_ui`) clipped inside GTA VI's calibrated smartphone screen rect with full Arrow Key / Enter / Backspace and Xbox/PlayStation D-Pad / A / B navigation.
  - Dedicated screens for Home, 10 Leonida Destinations, 5 Persistent Favorites, and Settings, plus optional *Auto-Open With Phone*.
- **Road-Following AI Chauffeur (`Alt+N`)**:
  - Drives your current vehicle along Leonida roads straight to your map waypoint, any curated destination, or any saved favorite spot via binary-verified `TASK::_TASK_VEHICLE_DRIVE_TO_COORD_2`.
  - **4 Driving Styles (`Ctrl+Alt+N`)**: *Chill (55 km/h)*, *Cruise (85 km/h)*, *Fast (125 km/h)*, and *Rush (175 km/h)*.
  - Live distance + ETA countdown pill, automatic mid-trip re-routing when you move your map pin, optional auto-brake on arrival, and instant manual takeover the moment you steer or brake (`TASK::CLEAR_PED_TASKS`).
- **Collision-Streamed Zero-Fall-Through Safe Fast-Travel (`Alt+T`)**:
  - Pre-streams terrain & collision (`SET_FOCUS_POS_AND_VEL` + `LOAD_SCENE_START_SPHERE` + `REQUEST_COLLISION_AT_COORD` + `HAS_COLLISION_LOADED_AROUND_POSITION`), resolves exact loaded ground elevation via `WorldNav.resolve_ground_z` so 2D map waypoints (`Z=0`) never fall through the map, brings your vehicle safely onto solid pavement, and always cleans up streaming focus on completion or unload.
- **10 Binary-Verified Leonida Destinations + 5 Persistent Favorite Slots (`Alt+V`)**:
  - Instant Chauffeur Drive, Safe Fast-Travel, or Set GPS for Vice City Coast, Eastern Metro, Downtown Tower, Vice Beach South, Vice Keys West, Keys Channel, South Coast Beach, Grassrivers Edge, Port Gellhorn, Mt. Kalaga Peak, and 5 custom saved spots.
