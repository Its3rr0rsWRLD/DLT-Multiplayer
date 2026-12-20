# DLT Multiplayer

Online co-op for **Drug Lord Tycoon**: run your empire with friends over Steam.
Needs the [DLT Mod Manager](https://github.com/Its3rr0rsWRLD/DLT-ModManager) (the DLT mod loader).

- Host or join with a 6-character lobby code; the host's world loads for everyone, the host is authoritative
- Shared money, each player keeps their own inventory (saved on the host)
- Synced items, shelves, planters, plants, watering, stations (one player per dealer board / packaging table / computer)
- Chat on Enter, bug reports from MODS > Report a bug
- First load of each save offers a backup

## Install
Install the DLT Mod Manager first, then put `DLT-Multiplayer.dltmod` in `Drug Lord Tycoon\Mods`. See the release zips' READ ME.
Test builds (`1.1.0-test.N`) are published as GitHub pre-releases; they only play with the exact same build.

## Layout
- `Mods/DLT_Multiplayer`: the multiplayer mod (Lua)
- `DLTHelper`: small UE4SS C++ mod (property text export/import for item data, key input, bug reports)
- `tools`: packaging (`pack-dltmod.py` turns a mod folder into a single `.dltmod` file; `build-release.ps1 -Version`)

## Building DLTHelper
Put `DLTHelper` in `RE-UE4SS/cppmods`, add `add_subdirectory("DLTHelper")` to `cppmods/CMakeLists.txt`, copy
`.env.example` to `.env` with your own Discord webhook, run `python gen_webhook.py`, then
`cmake --build build --config Game__Shipping__Win64 --target DLTHelper`.
