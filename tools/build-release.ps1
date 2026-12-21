# Builds the release zips in C:\DLT-mod\release (DLT Loader layout):
#   DLT-ModManager-<ver>.zip   the one-time base: drag its contents into the game folder (Steam > Browse local files)
#       Mods\DLT-ModManager.dltmod                    the Mod Manager (+ DLTHelper, + loader/UE4SS update files)
#       DrugLordTycoon\Binaries\Win64\dwmapi.dll   the DLT Loader (UE4SS proxy that installs mods from Mods\)
#       DrugLordTycoon\Binaries\Win64\ue4ss\...    UE4SS core
#       README.txt, Install.bat (optional)
#   DLT-Multiplayer-<ver>.zip  Mods\DLT-Multiplayer.dltmod + README.txt
# Every mod is ONE .dltmod data file in <game>\Mods (1.0.0 used .dll packages: flagged by antivirus ML as droppers).
param([string]$Version = '1.1.0-test.2', [string]$Rel = 'C:\DLT-mod\release')
$ErrorActionPreference = 'Stop'
$rel = $Rel; New-Item -ItemType Directory -Force $rel | Out-Null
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

# stamp -Version into both mods (the update check and the multiplayer version match read it).
# "1.1.0" = release (GitHub release); "1.1.0-test.N" = test build (publish as a GitHub PRE-release, tag v1.1.0-test.N):
# test builds also look at pre-releases for updates, release builds never do.
if ($Version -notmatch '^\d+\.\d+\.\d+(-test\.\d+)?$') { throw "version must look like 1.1.0 or 1.1.0-test.2, got $Version" }
foreach ($m in 'DLT_ModSettings', 'DLT_Multiplayer') {
    $f = "$mods\$m\Scripts\main.lua"
    $t = [IO.File]::ReadAllText($f)
    $n = [regex]::Replace($t, '"\d+\.\d+\.\d+[^"]*" -- VERSION', ('"' + $Version + '" -- VERSION'))
    if ($n -notmatch [regex]::Escape('"' + $Version + '" -- VERSION')) { throw "version stamp not found in $f" }
    [IO.File]::WriteAllText($f, $n)
}

# Win64 base files (also carried inside DLT-ModManager.dll so a new Mod Manager can update them)
$base = "$stage\win64"
New-Item -ItemType Directory -Force "$base\ue4ss" | Out-Null
Copy-Item $loader "$base\dwmapi.dll"
Copy-Item "$u\ue4ss\UE4SS.dll", "$u\ue4ss\UE4SS-settings.ini", "$u\ue4ss\LICENSE" "$base\ue4ss"
$ini = "$base\ue4ss\UE4SS-settings.ini"
(Get-Content $ini) -replace '^(\s*ConsoleEnabled\s*=).*', '$1 0' -replace '^(\s*GuiConsoleEnabled\s*=).*', '$1 0' -replace '^(\s*GuiConsoleVisible\s*=).*', '$1 0' | Set-Content $ini

# the mod DLLs
$out = "$stage\dlls"; New-Item -ItemType Directory -Force $out | Out-Null
python C:\DLT-mod\tools\pack-dltmod.py - "$out\DLT-ModManager.dltmod" "$mods\DLT_ModSettings=DLT_ModSettings" 'C:\DLT-mod\src\Mods\DLTHelper=DLTHelper' "$base=__win64"
python C:\DLT-mod\tools\pack-dltmod.py - "$out\DLT-Multiplayer.dltmod" "$mods\DLT_Multiplayer=DLT_Multiplayer"

# no Install.bat in either zip (user 2026-12-20): installing is dragging the zip's contents into the game folder
$install = @"
HOW TO INSTALL
--------------
1. Close Drug Lord Tycoon.
2. In Steam, right-click Drug Lord Tycoon > Manage > Browse local files.
   A folder named "Drug Lord Tycoon" opens.
3. Drag everything from this zip (the "Mods" and "DrugLordTycoon" folders) into that folder.
   If Windows asks, choose "Replace the files in the destination".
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
DLT MOD MANAGER  v$Version
You need this first. It lets Drug Lord Tycoon run mods (like DLT Multiplayer).

=====================================
 HOW TO INSTALL (takes 1 minute)
=====================================

STEP 1.  Close the game.

STEP 2.  Open Steam. Go to your Library.
         RIGHT-CLICK "Drug Lord Tycoon".
         Click "Manage", then click "Browse local files".
         A folder opens. This is your game folder. Leave it open.

STEP 3.  Open this zip. You will see 2 folders:
             Mods
             DrugLordTycoon
         Select BOTH folders.
         DRAG them into the game folder from Step 2.

STEP 4.  If Windows asks, click "Replace the files in the destination".

DONE! Start the game. You will see a MODS button on the main menu.

Next: install DLT Multiplayer (it's a separate download).

=====================================
 UPDATING
=====================================
The game tells you when there is an update.
Click "Update now". It does everything for you.

=====================================
 SOMETHING BROKE?
=====================================
In the game, click MODS, then "Report a bug".
Type what happened and click "Send report".

=====================================
 UNINSTALL
=====================================
In your game folder, delete the "Mods" folder.
Then open DrugLordTycoon > Binaries > Win64 and delete
"dwmapi.dll" and the "ue4ss" folder.
Your saves are safe. They are never deleted.
"@

$mpReadme = @"
DLT MULTIPLAYER  v$Version
Play Drug Lord Tycoon with your friends!

!! You need DLT Mod Manager installed FIRST. !!
   (Get it from the same place you got this.)

=====================================
 HOW TO INSTALL (takes 1 minute)
=====================================

STEP 1.  Close the game.

STEP 2.  Open Steam. Go to your Library.
         RIGHT-CLICK "Drug Lord Tycoon".
         Click "Manage", then click "Browse local files".
         A folder opens. This is your game folder.

STEP 3.  Open this zip. You will see a folder called "Mods".
         DRAG the "Mods" folder into the game folder from Step 2.

STEP 4.  If Windows asks, click "Replace the files in the destination".

DONE! Start the game.

=====================================
 HOW TO PLAY WITH A FRIEND
=====================================
Your friend needs this mod too (the same version as you).

TO HOST (your world):
  1. Load your save.
  2. Press F7.
  3. Click "Host".
  4. Send your friend the 6-letter code.

TO JOIN (your friend's world):
  1. Press F7 (or click MULTIPLAYER on the main menu).
  2. Type the code your friend sent you.
  3. Click "Join".

Press ENTER to chat.

=====================================
 YOUR SAVES
=====================================
The first time you load a save, the game asks to make a backup.
Click "Back up". The backup shows up in your save list as "<name>-backup".

=====================================
 UPDATING
=====================================
The game tells you when there is an update.
Click "Update now". It does everything for you.

=====================================
 SOMETHING BROKE?
=====================================
In the game, click MODS, then "Report a bug".
Type what happened and click "Send report".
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

Zip 'DLT-ModManager' {
    param($r)
    New-Item -ItemType Directory -Force "$r\Mods" | Out-Null
    Copy-Item "$out\DLT-ModManager.dltmod" "$r\Mods"
    $w = "$r\DrugLordTycoon\Binaries\Win64"
    New-Item -ItemType Directory -Force $w | Out-Null
    Copy-Item "$base\*" $w -Recurse
    Set-Content "$r\READ ME.txt" $loaderReadme -Encoding UTF8
}
Zip 'DLT-Multiplayer' {
    param($r)
    New-Item -ItemType Directory -Force "$r\Mods" | Out-Null
    Copy-Item "$out\DLT-Multiplayer.dltmod" "$r\Mods"
    Set-Content "$r\READ ME.txt" $mpReadme -Encoding UTF8
    # no Install.bat in the Multiplayer zip (user 2026-12-19): it's one file to drop in Mods
}
# the bare .dltmod files too: attached to the GitHub release, the in-game "Update now" downloads them
Copy-Item "$out\*.dltmod" $rel -Force
Get-ChildItem $rel -Filter *.dltmod | ForEach-Object { "{0}  {1:N1} MB" -f $_.FullName, ($_.Length / 1MB) }
