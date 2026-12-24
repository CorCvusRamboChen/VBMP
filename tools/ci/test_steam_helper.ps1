# CI: the Steam helper's own check of who gets which packet (vbmp-steam.ps1 -Role selftest); no Steam needed.
$dir = Join-Path ([IO.Path]::GetTempPath()) ('vbmp_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory $dir | Out-Null
try {
    $exe = (Get-Process -Id $PID).Path
    & $exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot '../../src/lua/VBMP/steam/vbmp-steam.ps1') -Role selftest -Dir $dir
    $code = $LASTEXITCODE
} finally { Remove-Item $dir -Recurse -Force }
exit $code
