# Runs ON the gaming PC. Dual-instance test start, both processes at the same time:
# A through Steam (launch_game.ps1), B as soon as A's process exists (launch_second.ps1), wait
# for both main menus, press Continue in both (never New Game), then optionally host on A and
# join from B. Everything is polled locally, so it is much faster than driving it over ssh.
# Snapshot the save first (save_slots.ps1); tools\dualtest-start.ps1 does.
#   dual_start.ps1 [-Join] [-MenuOnlyB] [-Extra 1|2]
# -Extra: one or two more players, C and D, as games without graphics (-nullrhi: about 1 GB of memory,
# nothing on the graphics card; VBDev skips the menu animations, which stand still there).
# B stays in the main menu with -MenuOnlyB (join from the menu, like a real second player).
param([switch]$Join, [switch]$MenuOnlyB, [ValidateRange(0, 2)][int]$Extra = 0, [int]$Timeout = 330)
$ErrorActionPreference = 'Stop'
$saved = Join-Path $env:LOCALAPPDATA 'VOIDBREAKER\Saved'
$t0 = Get-Date
function Say([string]$s) { '{0,5:n0} s  {1}' -f ((Get-Date) - $t0).TotalSeconds, $s }
function Left { $Timeout - ((Get-Date) - $t0).TotalSeconds }
function Send-Lua([string]$slot, [string]$code) {
    $id = [guid]::NewGuid().ToString('N').Substring(0, 8)
    [IO.File]::WriteAllText("$saved\VBDev_cmd_$slot.lua", "-- id: $id`n$code`n", (New-Object Text.UTF8Encoding($false)))
    $id
}
function Read-Out([string]$slot, [string]$id) {
    try { $o = [IO.File]::ReadAllLines("$saved\VBDev_out_$slot.txt") } catch { return $null }
    if ($o.Count -ge 2 -and $o[0] -eq "-- id: $id" -and $o -contains '-- end') { return ($o | Select-Object -Skip 1 | Where-Object { $_ -ne '-- end' }) }
    return $null
}
# Run one line of Lua in every slot until each answers "true..."
function Wait-All([string[]]$slots, [string]$code, [string]$what) {
    $open = @{}; foreach ($s in $slots) { $open[$s] = $null }
    while ($open.Count -gt 0) {
        if ((Left) -le 0) { throw "timed out waiting for $what in $($open.Keys -join ', ')" }
        foreach ($s in @($open.Keys)) { $open[$s] = Send-Lua $s $code }
        for ($i = 0; $i -lt 12 -and $open.Count -gt 0; $i++) {
            Start-Sleep -Milliseconds 250
            foreach ($s in @($open.Keys)) {
                $r = Read-Out $s $open[$s]
                if ($r -and "$r" -match '^true') { Say "$s $what"; $open.Remove($s) }
            }
        }
    }
}
if (Get-Process -Name 'VOIDBREAKER-Win64-Shipping' -ErrorAction SilentlyContinue) { throw 'the game is already running' }
Remove-Item "$saved\VBMP_slots.txt", "$saved\VBDev_out_*.txt", "$saved\VBDev_cmd*.lua", "$saved\VBMP_cmd*.txt" -ErrorAction SilentlyContinue
# The client's own save copy and its "carry the gains home" marker: put aside what is there, so a
# test never carries its gains into a real save (dual_stop.ps1 puts them back).
$aside = Join-Path $env:USERPROFILE 'vbmp\dual_aside'
if (-not (Test-Path $aside)) {
    New-Item -ItemType Directory $aside | Out-Null
    foreach ($n in 'VBMP_client.sav', 'VBMP_client_pending.txt', 'VBMP_client_C.sav', 'VBMP_client_pending_C.txt', 'VBMP_client_D.sav', 'VBMP_client_pending_D.txt') {
        if (Test-Path "$saved\SaveGames\$n") { Move-Item "$saved\SaveGames\$n" $aside }
    }
    # The list of save backups too: only the newest 20 stay, and the backups of a day of tests had
    # pushed the player's own out of it (2026-12-24).
    Set-Content "$aside\index_put_aside" '1' -Encoding ascii
    if (Test-Path "$saved\VBMP_backups.txt") { Move-Item "$saved\VBMP_backups.txt" $aside }
}
& "$PSScriptRoot\launch_game.ps1" | Out-Null
while (-not (Get-Process -Name 'VOIDBREAKER-Win64-Shipping' -ErrorAction SilentlyContinue)) {
    if ((Left) -le 0) { throw 'instance A never started' }; Start-Sleep -Milliseconds 300
}
Say 'A process up'
& "$PSScriptRoot\launch_second.ps1" | Out-Null
$all = @('A', 'B', 'C', 'D')[0..(1 + $Extra)]
if ($Extra) {                                  # they start faster than B and would take its slot
    while ((Left) -gt 0 -and "$(try { [IO.File]::ReadAllText("$saved\VBMP_slots.txt") } catch { })" -notmatch '=B@') { Start-Sleep -Milliseconds 300 }
    1..$Extra | ForEach-Object { & "$PSScriptRoot\launch_second.ps1" -More '-nullrhi -nosound' | Out-Null }
}
# Both slots must be claimed before anyone loads a level: a loading process stops its heartbeat
# and its slot would be handed out again (instance.lua, STALE).
while ((Left) -gt 0) {
    $sl = try { [IO.File]::ReadAllText("$saved\VBMP_slots.txt") } catch { '' }
    if (-not ($all | Where-Object { $sl -notmatch "=$_@" })) { break }
    Start-Sleep -Milliseconds 300
}
Say 'all slots claimed'
@(Get-Process -Name 'VOIDBREAKER-Win64-Shipping', 'VOIDBREAKER' -ErrorAction SilentlyContinue).Id | Set-Content (Join-Path $env:USERPROFILE 'vbmp\dual_pids.txt')
Wait-All $all 'out(find("WBP_PlayMenu_C") ~= nil)' 'main menu'
$cont = 'local w = find("WBP_PlayMenu_C"); w["BndEvt__WBP_PlayMenu_BTN_Continue_K2Node_ComponentBoundEvent_4_CommonButtonBaseClicked__DelegateSignature"](w, w.BTN_Continue); out("true")'
$go = if ($MenuOnlyB) { @('A') } else { $all }
foreach ($s in $go) { Send-Lua $s $cont | Out-Null }
Start-Sleep -Seconds 2
Wait-All $go 'out(player() ~= nil, world())' 'in game'
if ($Join) {
    Set-Content "$saved\VBMP_cmd_A.txt" 'lanhost' -Encoding ascii
    Start-Sleep -Milliseconds 800
    $wait = @($all | Where-Object { $_ -ne 'A' })
    foreach ($s in $wait) { Set-Content "$saved\VBMP_cmd_$s.txt" 'lanjoin' -Encoding ascii }
    while ((Left) -gt 0 -and $wait) {
        Start-Sleep -Milliseconds 400
        foreach ($s in $wait) {
            $last = Select-String -Path "$saved\VB_mods.log" -Pattern "VBMP $s\] worldsync: in the host world" | Select-Object -Last 1
            if ($last -and [datetime]::ParseExact($last.Line.Substring(0, 19), 'yyyy-MM-dd HH:mm:ss', $null) -gt $t0) {
                Say "$s is in the host world"; $wait = @($wait | Where-Object { $_ -ne $s })
            }
        }
    }
}
Say 'done'
