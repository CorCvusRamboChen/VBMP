# Dual test: freezes one of the two test games for a while (a dropped connection), then lets it go on.
#   freeze.ps1 -Which B -Seconds 14      only the processes listed in vbmp\dual_pids.txt
param([ValidateSet('A', 'B')][string]$Which = 'B', [int]$Seconds = 14)
Add-Type -Namespace Vb -Name Nt -MemberDefinition @'
[DllImport("ntdll.dll")] public static extern int NtSuspendProcess(IntPtr h);
[DllImport("ntdll.dll")] public static extern int NtResumeProcess(IntPtr h);
'@
$mine = Get-Content "$env:USERPROFILE\vbmp\dual_pids.txt" | Where-Object { $_ -match '^\d+$' }
$games = Get-Process -Id $mine -ErrorAction SilentlyContinue | Where-Object { $_.WorkingSet64 -gt 500MB } | Sort-Object StartTime
if (@($games).Count -ne 2) { "expected 2 test games, found $(@($games).Count)"; exit 1 }
$p = if ($Which -eq 'A') { $games[0] } else { $games[1] }
$h = $p.Handle
[void][Vb.Nt]::NtSuspendProcess($h)
try { Start-Sleep -Seconds $Seconds } finally { [void][Vb.Nt]::NtResumeProcess($h) }
"froze $Which ($($p.Id)) for $Seconds s"
