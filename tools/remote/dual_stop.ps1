# Runs ON the gaming PC. End a dual-instance test: close the two games dual_start.ps1 started (by
# process id, never anything the user started) and remove the second instance's helper file.
# With -Restore <slot> the save slot is put back too.
param([string]$Restore)
$ErrorActionPreference = 'Stop'
$pidFile = Join-Path $env:USERPROFILE 'vbmp\dual_pids.txt'
$ids = @(Get-Content $pidFile -ErrorAction SilentlyContinue | ForEach-Object { [int]$_ })
function Get-Own { if ($ids) { Get-Process -Id $ids -ErrorAction SilentlyContinue } }      # an empty -Id is an error
foreach ($id in $ids) {
    Get-Process -Id $id -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'VOIDBREAKER*' } | Stop-Process -Force
}
# On a busy PC a killed game can take most of a minute to go. The save must not be put back before.
for ($i = 0; $i -lt 240 -and (Get-Own); $i++) { Start-Sleep -Milliseconds 250 }
$stuck = @(Get-Own | ForEach-Object { $_.Id })
if ($stuck) { throw "the test's own game $($stuck -join ', ') has not gone after 60 s: nothing restored, run this again" }
Remove-Item $pidFile -ErrorAction SilentlyContinue
"stopped: $($ids -join ', ')"
$left = Get-Process -Name 'VOIDBREAKER-Win64-Shipping' -ErrorAction SilentlyContinue
if ($left) { "still running, not started by the test: $($left.Id -join ', ')" }
& "$PSScriptRoot\launch_second.ps1" -Cleanup
$aside = Join-Path $env:USERPROFILE 'vbmp\dual_aside'
if ((Test-Path $aside) -and -not $left) {
    $games = Join-Path $env:LOCALAPPDATA 'VOIDBREAKER\Saved\SaveGames'
    foreach ($n in 'VBMP_client.sav', 'VBMP_client_pending.txt', 'VBMP_client_C.sav', 'VBMP_client_pending_C.txt', 'VBMP_client_D.sav', 'VBMP_client_pending_D.txt') {
        Remove-Item (Join-Path $games $n) -ErrorAction SilentlyContinue      # the test's own
        if (Test-Path (Join-Path $aside $n)) { Move-Item (Join-Path $aside $n) $games }
    }
    # The backups the test made (its own index), then the player's index back.
    $saved = Join-Path $env:LOCALAPPDATA 'VOIDBREAKER\Saved'
    $index = Join-Path $saved 'VBMP_backups.txt'
    if (Test-Path (Join-Path $aside 'index_put_aside')) {
        foreach ($line in @(Get-Content $index -Encoding UTF8 -ErrorAction SilentlyContinue)) {
            $f = ($line -split "`t")[0]
            if ((Split-Path $f -Leaf) -match '^VBMP_backup_\w+_\d{8}-\d{6}\.sav$') { Remove-Item (Join-Path $saved (Split-Path $f -Leaf)) -ErrorAction SilentlyContinue }
        }
        Remove-Item $index -ErrorAction SilentlyContinue
        if (Test-Path (Join-Path $aside 'VBMP_backups.txt')) { Move-Item (Join-Path $aside 'VBMP_backups.txt') $saved }
        Remove-Item (Join-Path $aside 'index_put_aside')
    }
    Remove-Item $aside
}
if ($Restore) { & "$PSScriptRoot\save_slots.ps1" -Action restore -Name $Restore }
