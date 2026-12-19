# DLT Multiplayer

Online co-op for **Drug Lord Tycoon**. Needs [DLT Mod Menu](https://github.com/Its3rr0rsWRLD/DLT-ModMenu) (installed automatically if missing).
Built on [UE4SS](https://github.com/UE4SS-RE/RE-UE4SS) v4.0.0.

- Shared money, each player keeps their own inventory (saved on the host)
- The host's world loads for everyone; the host is authoritative
- Synced items, shelves, plants, watering, stations (one player per dealer board / packaging table / computer)
- 6-character lobby codes, chat on Enter, bug reports from MODS > Report a bug

## Install
Download the zips from [Releases](../../releases) and follow README.txt inside.
DLT Multiplayer installs the Mod Menu automatically if it's missing.

## Layout
- `Mods/DLT_Multiplayer`: the multiplayer mod (Lua)
- `tools/build-release.ps1`: builds both release zips (expects the Mod Menu next to this mod)
- `Mods/shared/DLT`: shared Lua library, copied into each mod when packaging
- `DLTHelper`: small UE4SS C++ mod (property text export/import for item data, key input, bug reports)
- `tools`: packaging scripts

## Building DLTHelper
Put `DLTHelper` in `RE-UE4SS/cppmods`, add `add_subdirectory("DLTHelper")` to `cppmods/CMakeLists.txt`, copy
`.env.example` to `.env` with your own Discord webhook, run `python gen_webhook.py`, then
`cmake --build build --config Game__Shipping__Win64 --target DLTHelper`.
