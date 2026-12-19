# Builds the release zips in C:\DLT-mod\release (DLT Loader layout):
#   DLT-ModLoader-<ver>.zip   the one-time base: drag its contents into the game folder (Steam > Browse local files)
#       Mods\DLT-ModManager.dll                       the Mod Manager (+ DLTHelper, + loader/UE4SS update files)
#       DrugLordTycoon\Binaries\Win64\dwmapi.dll   the DLT Loader (UE4SS proxy that installs mods from Mods\)
#       DrugLordTycoon\Binaries\Win64\ue4ss\...    UE4SS core
#       README.txt, Install.bat (optional)
#   DLT-Multiplayer-<ver>.zip  Mods\DLT-Multiplayer.dll + README.txt
# Every mod is ONE dll in <game>\Mods. Updating a mod = replacing its dll.
param([string]$Version = '1.0.0')
$ErrorActionPreference = 'Stop'
$rel = 'C:\DLT-mod\release'
$u = 'C:\DLT-mod\tools\ue4ss'
$stub = 'C:\DLT-mod\loader\dltmod_stub.dll'
$loader = 'C:\DLT-mod\loader\dwmapi.dll'
$stage = "$rel\stage"
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
New-Item -ItemType Directory -Force $stage | Out-Null
Get-ChildItem $rel -Filter *.zip -ErrorAction SilentlyContinue | Remove-Item

# mod folders (each with its own copy of the DLT Lua library)
$mods = "$stage\modsrc"
& C:\DLT-mod\tools\pack-mods.ps1 -Out $mods -Mods @('DLT_ModSettings', 'DLT_Multiplayer') -NoBundle | Out-Null

# Win64 base files (also carried inside DLT-ModManager.dll so a new Mod Manager can update them)
$base = "$stage\win64"
New-Item -ItemType Directory -Force "$base\ue4ss" | Out-Null
Copy-Item $loader "$base\dwmapi.dll"
Copy-Item "$u\ue4ss\UE4SS.dll", "$u\ue4ss\UE4SS-settings.ini", "$u\ue4ss\LICENSE" "$base\ue4ss"
$ini = "$base\ue4ss\UE4SS-settings.ini"
(Get-Content $ini) -replace '^(\s*ConsoleEnabled\s*=).*', '$1 0' -replace '^(\s*GuiConsoleEnabled\s*=).*', '$1 0' -replace '^(\s*GuiConsoleVisible\s*=).*', '$1 0' | Set-Content $ini

# the mod DLLs
$out = "$stage\dlls"; New-Item -ItemType Directory -Force $out | Out-Null
python C:\DLT-mod\tools\pack-dltmod.py $stub "$out\DLT-ModManager.dll" "$mods\DLT_ModSettings=DLT_ModSettings" 'C:\DLT-mod\src\Mods\DLTHelper=DLTHelper' "$base=__win64"
python C:\DLT-mod\tools\pack-dltmod.py $stub "$out\DLT-Multiplayer.dll" "$mods\DLT_Multiplayer=DLT_Multiplayer"

$install = @"
HOW TO INSTALL
--------------
Close Drug Lord Tycoon, then double-click Install.bat.
(Prefer to do it by hand? See MANUAL INSTALL below.)
"@

$manual = @"
MANUAL INSTALL
--------------
1. Close Drug Lord Tycoon.
2. In Steam, right-click Drug Lord Tycoon > Manage > Browse local files.
   A folder named "Drug Lord Tycoon" opens.
3. Drag everything from this zip into that folder.
   If Windows asks, choose "Replace the files in the destination".
"@

$loaderReadme = @"
DLT MOD LOADER + MOD MANAGER  v$Version
Mod support for Drug Lord Tycoon. Install this once; after that every mod is a single file.

$install

Start the game: a MODS button is now on the main menu.

INSTALLING MODS
---------------
Every mod is one .dll file. Put it in the Mods folder inside the game folder:
   Drug Lord Tycoon\Mods\
To update a mod, replace its .dll. To remove a mod, delete its .dll.
Updates to the loader itself come with new versions of DLT-ModManager.dll; the game tells you when to restart.

FOUND A BUG?
------------
MODS > Report a bug. Describe what happened and press Send report. Your mod log is sent with it.

$manual

UNINSTALL
---------
Delete the Mods folder, and in DrugLordTycoon\Binaries\Win64 delete dwmapi.dll and the ue4ss folder.
Your saves are never touched.
"@

$mpReadme = @"
DLT MULTIPLAYER  v$Version
Online co-op for Drug Lord Tycoon. Shared money, your own inventory, the host's world loads for everyone.

REQUIRED: install DLT Mod Loader first (one time). It comes with the DLT Mod Manager, which this mod needs.

$install
It puts DLT-Multiplayer.dll in the game's Mods folder. That's all this mod is.

HOW TO PLAY
-----------
- Host: load your save, press F7 (or MULTIPLAYER on the main menu), click Host, and send your friend the 6-letter code.
- Join: press F7, type the code, click Join. You'll load into the host's world.
- Press Enter to chat.
- Everyone needs the same version of DLT Multiplayer.
- The first time you load each save, you're offered a backup (it shows in your save list as "<name>-backup").
  A safety copy is also kept in the game folder under Save Backups.

UPDATE / REMOVE
---------------
Replace or delete Drug Lord Tycoon\Mods\DLT-Multiplayer.dll.

FOUND A BUG?
------------
MODS > Report a bug.

$manual
"@

$installBat = @'
@echo off
rem Copies the folders next to this file ("Mods", and "DrugLordTycoon" if present) into your Drug Lord Tycoon
rem game folder. It only copies files; nothing is run or downloaded. You can also drag them in yourself (READ ME.txt).
setlocal
for /f "tokens=2,*" %%a in ('reg query "HKCU\Software\Valve\Steam" /v SteamPath 2^>nul ^| find "SteamPath"') do set "STEAM=%%b"
set "GAME=%STEAM:/=\%\steamapps\common\Drug Lord Tycoon"
if not exist "%GAME%\DrugLordTycoon\Binaries\Win64" (
  echo Couldn't find Drug Lord Tycoon in your main Steam library.
  echo Install it by hand instead: see MANUAL INSTALL in READ ME.txt.
  pause & exit /b 1
)
tasklist | find /i "DrugLordTycoon" >nul && (echo Close Drug Lord Tycoon first, then run this again. & pause & exit /b 1)
if exist "%~dp0Mods" xcopy "%~dp0Mods" "%GAME%\Mods\" /E /I /Y >nul
if exist "%~dp0DrugLordTycoon" xcopy "%~dp0DrugLordTycoon" "%GAME%\DrugLordTycoon\" /E /I /Y >nul
echo Installed into %GAME%
echo Start the game: a MODS button is on the main menu.
pause
'@

function Zip($name, [scriptblock]$fill) {
    $root = "$stage\$name"
    New-Item -ItemType Directory -Force $root | Out-Null
    & $fill $root
    $bad = Get-ChildItem $root -Recurse -File | Where-Object { $_.Name -match '\.log$|netdir|fakever|lastcode|players_|report\.json|dep_installed|webhook|backuptest|backup_asked' }
    if ($bad) { throw "test files in package: $($bad.FullName -join ', ')" }
    $zip = "$rel\$name-$Version.zip"
    Compress-Archive -Path "$root\*" -DestinationPath $zip
    "{0}  {1:N1} MB" -f $zip, ((Get-Item $zip).Length / 1MB)
}

Zip 'DLT-ModLoader' {
    param($r)
    New-Item -ItemType Directory -Force "$r\Mods" | Out-Null
    Copy-Item "$out\DLT-ModManager.dll" "$r\Mods"
    $w = "$r\DrugLordTycoon\Binaries\Win64"
    New-Item -ItemType Directory -Force $w | Out-Null
    Copy-Item "$base\*" $w -Recurse
    Set-Content "$r\READ ME.txt" $loaderReadme -Encoding UTF8
    Set-Content "$r\Install.bat" $installBat -Encoding ASCII
}
Zip 'DLT-Multiplayer' {
    param($r)
    New-Item -ItemType Directory -Force "$r\Mods" | Out-Null
    Copy-Item "$out\DLT-Multiplayer.dll" "$r\Mods"
    Set-Content "$r\READ ME.txt" $mpReadme -Encoding UTF8
    Set-Content "$r\Install.bat" $installBat -Encoding ASCII
}
