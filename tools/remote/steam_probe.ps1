# Runs ON the gaming PC (over ssh). Checks the Steam helper without the game: it starts Steam's API
# as app 480 in the desktop session (one-shot /IT task, like launch_game.ps1) and sends itself one
# reliable and one unreliable packet. Pass the helper to test; prints its output.
#   steam_probe.ps1 [-Helper vbmp\steamtest\vbmp-steam.ps1]
param([string]$Helper = 'C:\D\steamapps\common\VOIDBREAKER\VOIDBREAKER\Binaries\Win64\ue4ss\Mods\VBMP\steam\vbmp-steam.ps1')
$ErrorActionPreference = 'Stop'
$Helper = (Resolve-Path $Helper).Path
$dll = Get-ChildItem 'C:\D\steamapps\common\VOIDBREAKER\Engine\Binaries\ThirdParty\Steamworks' -Recurse -Filter steam_api64.dll | Select-Object -First 1
$out = Join-Path $env:USERPROFILE 'vbmp\steam_probe.txt'
$run = Join-Path $env:USERPROFILE 'vbmp\steam_probe_run.ps1'
Remove-Item $out -ErrorAction SilentlyContinue
"[Console]::OutputEncoding = [Text.Encoding]::UTF8`r`n& powershell -NoProfile -ExecutionPolicy Bypass -File '$Helper' -Role probe -Dll '$($dll.FullName)' *>&1 | Out-File '$out.tmp' -Encoding utf8`r`nMove-Item '$out.tmp' '$out' -Force" | Set-Content $run -Encoding ascii
$owner = (Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" | Select-Object -First 1 | Invoke-CimMethod -MethodName GetOwner)
$tn = 'VBMP_SteamProbe'
schtasks /create /tn $tn /tr "powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File $run" /sc once /st 23:59 /it /ru "$($owner.Domain)\$($owner.User)" /f | Out-Null
schtasks /run /tn $tn | Out-Null
for ($i = 0; $i -lt 80 -and -not (Test-Path $out); $i++) { Start-Sleep -Milliseconds 500 }
schtasks /delete /tn $tn /f | Out-Null
if (Test-Path $out) { Get-Content $out -Encoding UTF8 } else { 'no answer in 40 s' }
Remove-Item $run, $out -ErrorAction SilentlyContinue
