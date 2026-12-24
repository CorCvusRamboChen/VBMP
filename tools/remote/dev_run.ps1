# Runs ON the gaming PC. One round of VBDev Lua in one or both games, over a single ssh
# connection: reads "=== A" / "=== B" sections from stdin, runs them at the same time, prints
# each answer. Driven by tools\gx.sh; polls locally, so a round takes about a second.
#   ... | powershell -File dev_run.ps1 [-Log <n>]     -Log n: also the last n VB_mods.log lines
param([int]$Log = 0, [int]$TimeoutSec = 15)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
$saved = Join-Path $env:LOCALAPPDATA 'VOIDBREAKER\Saved'
$in = (New-Object IO.StreamReader([Console]::OpenStandardInput(), (New-Object Text.UTF8Encoding($false)))).ReadToEnd()
$jobs = @()
foreach ($m in [regex]::Matches($in, '(?ms)^=== ([A-D])\r?\n(.*?)(?=^=== [A-D]\r?$|\z)')) {
    $slot = $m.Groups[1].Value
    $id = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $cmd = "$saved\VBDev_cmd_$slot.lua"
    [IO.File]::WriteAllText("$cmd.tmp", "-- id: $id`n$($m.Groups[2].Value)`n", (New-Object Text.UTF8Encoding($false)))
    Move-Item "$cmd.tmp" $cmd -Force
    $jobs += [pscustomobject]@{ Slot = $slot; Id = $id; Done = $false }
}
$end = (Get-Date).AddSeconds($TimeoutSec)
while (($jobs | Where-Object { -not $_.Done }) -and (Get-Date) -lt $end) {
    foreach ($j in $jobs | Where-Object { -not $_.Done }) {
        try { $o = [IO.File]::ReadAllText("$saved\VBDev_out_$($j.Slot).txt") } catch { continue }
        if ($o.StartsWith("-- id: $($j.Id)") -and $o.TrimEnd().EndsWith('-- end')) {
            $j.Done = $true
            "=== $($j.Slot)"
            ($o -replace '^-- id: \w+\r?\n', '' -replace '-- end\s*$', '').TrimEnd()
        }
    }
    Start-Sleep -Milliseconds 40
}
foreach ($j in $jobs | Where-Object { -not $_.Done }) { "=== $($j.Slot)"; "TIMEOUT after $TimeoutSec s" }
if ($Log -gt 0) { '=== log'; Get-Content "$saved\VB_mods.log" -Tail $Log -Encoding UTF8 | Where-Object { $_ -notmatch '\[VBTrace\]|: hooked ' } }
