# Assembles self-contained mod folders from src into $Out (a UE4SS Mods folder):
#  - every mod gets its own copy of the DLT library in Scripts\DLT
#  - DLT_Multiplayer carries a bundled DLT_ModSettings (auto-installed if missing)
#  - every mod gets manifest.txt (its files, used by "Remove both")
param([string]$Out, [string[]]$Mods = @('DLT_ModSettings', 'DLT_Multiplayer'), [switch]$NoBundle)
$src = 'C:\DLT-mod\src\Mods'

function Write-Manifest($dir) {
    $files = Get-ChildItem $dir -Recurse -File | Where-Object { $_.Name -notin 'manifest.txt', 'enabled.txt', 'dep_installed.flag' } |
        ForEach-Object { $_.FullName.Substring($dir.Length + 1).Replace('\', '/') }
    Set-Content "$dir\manifest.txt" $files
}

function Build-Mod($name, $dest) {
    if (Test-Path $dest) { Get-ChildItem $dest -Recurse -File | Where-Object { $_.Name -ne 'dep_installed.flag' } | Remove-Item -Force }
    robocopy "$src\$name" $dest /E /NFL /NDL /NJH /NJS /NP | Out-Null
    robocopy "$src\shared\DLT" "$dest\Scripts\DLT" /E /NFL /NDL /NJH /NJS /NP | Out-Null
}

foreach ($m in $Mods) {
    $dest = Join-Path $Out $m
    Build-Mod $m $dest
    if ($m -eq 'DLT_Multiplayer' -and -not $NoBundle) {
        $b = "$dest\bundled\DLT_ModSettings"
        Build-Mod 'DLT_ModSettings' $b
        Write-Manifest $b
    }
    Write-Manifest $dest
}
New-Item -ItemType Directory -Force "$Out\DLT_Data\schemas", "$Out\DLT_Data\settings" | Out-Null
"packed: $($Mods -join ', ') -> $Out"
