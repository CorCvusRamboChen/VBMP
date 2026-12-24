# Dual-instance test start: snapshot the save, deploy the mods, then start both games at once on
# the gaming PC (tools\remote\dual_start.ps1). End it with (over ssh)
# vbmp\scripts\dual_stop.ps1 -Restore <slot>.
#   dualtest-start.ps1 -SaveSlot dual-1224-a [-Join] [-MenuOnlyB] [-Extra 1|2] [-NoDeploy] [-Trace]
param(
    [string]$SaveSlot = ('dual-' + (Get-Date -Format 'MMdd-HHmm')),
    [switch]$Join,
    [switch]$MenuOnlyB,
    [int]$Extra = 0,
    [switch]$NoDeploy,
    [switch]$Trace,
    [string]$GamingPc = 'user@192.168.1.197',
    [string]$Key = (Join-Path $env:USERPROFILE '.ssh\id_ed25519')
)
$ErrorActionPreference = 'Stop'
$ssh = @('-i', $Key, '-o', 'BatchMode=yes')
scp @ssh (Join-Path $PSScriptRoot 'remote\dual_start.ps1') (Join-Path $PSScriptRoot 'remote\dual_stop.ps1') (Join-Path $PSScriptRoot 'remote\launch_second.ps1') (Join-Path $PSScriptRoot 'remote\dev_run.ps1') "${GamingPc}:vbmp/scripts/" | Out-Null
$ps = 'powershell -NoProfile -ExecutionPolicy Bypass -File vbmp\scripts\'
ssh @ssh -n $GamingPc ($ps + 'save_slots.ps1 -Action save -Name ' + $SaveSlot)
# VBTrace hooks dozens of game functions (slow, and it reads their parameters): only on request
$on = @('VBDev', 'VBMP', 'VBTools'); $off = @('VBMPDump')
if ($Trace) { $on += 'VBTrace' } else { $off += 'VBTrace' }
if (-not $NoDeploy) { & (Join-Path $PSScriptRoot 'deploy.ps1') -Enable $on -Disable $off | Out-Null }
$opt = ''
if ($Join) { $opt += ' -Join' }
if ($MenuOnlyB) { $opt += ' -MenuOnlyB' }
if ($Extra) { $opt += " -Extra $Extra" }
ssh @ssh -n $GamingPc ($ps + 'dual_start.ps1' + $opt)
