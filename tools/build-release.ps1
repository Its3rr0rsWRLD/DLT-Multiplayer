# Builds the two release zips in C:\DLT-mod\release:
#   DLT-Multiplayer-<ver>.zip  (DLT Multiplayer + DLTHelper; installs the Mod Menu itself if it's missing)
#   DLT-ModMenu-<ver>.zip      (DLT Mod Menu + DLTHelper)
# Each holds README.txt and a Win64 folder whose contents go into the game's Binaries\Win64. No scripts, no mods.txt:
# every mod has its own enabled.txt, so other UE4SS mods a player already has keep working.
param([string]$Version = '1.0.0')
$ErrorActionPreference = 'Stop'
$rel = 'C:\DLT-mod\release'
$u = 'C:\DLT-mod\tools\ue4ss'
New-Item -ItemType Directory -Force $rel | Out-Null

function New-Package($name, $mods, $readme) {
    $root = Join-Path $rel "stage\$name"
    if (Test-Path $root) { Remove-Item $root -Recurse -Force }
    $w = "$root\Win64"
    New-Item -ItemType Directory -Force "$w\ue4ss\Mods" | Out-Null
    Copy-Item "$u\dwmapi.dll" $w
    Copy-Item "$u\ue4ss\UE4SS.dll", "$u\ue4ss\UE4SS-settings.ini", "$u\ue4ss\LICENSE" "$w\ue4ss"
    $ini = "$w\ue4ss\UE4SS-settings.ini"
    (Get-Content $ini) -replace '^(\s*ConsoleEnabled\s*=).*', '$1 0' -replace '^(\s*GuiConsoleEnabled\s*=).*', '$1 0' -replace '^(\s*GuiConsoleVisible\s*=).*', '$1 0' | Set-Content $ini
    & C:\DLT-mod\tools\pack-mods.ps1 -Out "$w\ue4ss\Mods" -Mods $mods | Out-Null
    Copy-Item 'C:\DLT-mod\src\Mods\DLTHelper' "$w\ue4ss\Mods\DLTHelper" -Recurse
    foreach ($m in @($mods) + 'DLTHelper') { Set-Content "$w\ue4ss\Mods\$m\enabled.txt" '' }
    Set-Content "$w\ue4ss\Mods\DLT_Data\settings\.keep" ''
    Set-Content "$w\ue4ss\Mods\DLT_Data\schemas\.keep" ''
    # nothing from testing may ship
    $bad = Get-ChildItem $root -Recurse -File | Where-Object { $_.Name -match '\.log$|netdir|fakever|lastcode|players_|report\.json|dep_installed' }
    if ($bad) { throw "test files in package: $($bad.FullName -join ', ')" }
    Set-Content "$root\README.txt" $readme -Encoding UTF8
    $zip = "$rel\$name-$Version.zip"
    if (Test-Path $zip) { Remove-Item $zip }
    Compress-Archive -Path "$root\*" -DestinationPath $zip
    "{0}  {1:N1} MB" -f $zip, ((Get-Item $zip).Length / 1MB)
}

$howto = @"
HOW TO INSTALL
--------------
1. Close Drug Lord Tycoon.
2. In Steam, right-click Drug Lord Tycoon > Manage > Browse local files.
3. Open the DrugLordTycoon folder, then Binaries, then Win64.
   (The full path ends in:  Drug Lord Tycoon\DrugLordTycoon\Binaries\Win64)
4. Open the Win64 folder inside this zip and drag EVERYTHING in it into the game's Win64 folder.
   If Windows asks, choose "Replace the files in the destination".
5. Start the game. A MODS button is now on the main menu.

To check it worked: the main menu has a MODS button.
"@

$uninstall = @"
HOW TO UNINSTALL
----------------
Delete these from the game's Win64 folder:  dwmapi.dll  and the  ue4ss  folder.
(If you use other UE4SS mods, only delete the DLT_ folders and DLTHelper inside ue4ss\Mods instead.)
Your saves are never touched.
"@

$mp = @"
DLT MULTIPLAYER  v$Version
Online co-op for Drug Lord Tycoon. Shared money, your own inventory, the host's world loads for everyone.

$howto

HOW TO PLAY
-----------
- Host: load your save, press F7 (or MULTIPLAYER on the main menu), click Host, and send your friend the 6-letter code.
- Join: press F7, type the code, click Join. You'll load into the host's world.
- Press Enter to chat.
- Everyone needs the same version of DLT Multiplayer.

REQUIRED: DLT MOD MENU
----------------------
DLT Multiplayer needs the DLT Mod Menu mod. You don't have to download it:
if it's missing, DLT Multiplayer installs it automatically the first time you start the game
and shows a popup. Restart the game once after that popup.

FOUND A BUG?
------------
MODS > Report a bug. Describe what happened and press Send report. Your mod log is sent with it.

$uninstall
"@

$menu = @"
DLT MOD MENU  v$Version
Adds a MODS button to Drug Lord Tycoon's main menu and pause menu, where DLT mods' settings can be changed.

$howto

FOUND A BUG?
------------
MODS > Report a bug. Describe what happened and press Send report. Your mod log is sent with it.

$uninstall
"@

New-Package 'DLT-Multiplayer' @('DLT_Multiplayer') $mp
New-Package 'DLT-ModMenu' @('DLT_ModSettings') $menu
