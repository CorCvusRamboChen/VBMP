#!/bin/bash
# Run Lua in the test games on the gaming PC in one ssh round (needs VBDev enabled).
#   tools/gx.sh [-l N] A file.lua B file.lua      files, or inline code: A 'out(1)'
# -l N prints the last N mod log lines too. Copies dev_run.ps1 over with -s (after editing it).
HOST=user@192.168.1.197; KEY=~/.ssh/id_ed25519; LOG=0
here="$(cd "$(dirname "$0")" && pwd)"
if [ "$1" = -s ]; then shift; scp -q -i $KEY -o BatchMode=yes "$here"/remote/*.ps1 $HOST:vbmp/scripts/ 2>/dev/null; fi
if [ "$1" = -l ]; then LOG=$2; shift 2; fi
{ while [ $# -ge 2 ]; do echo "=== $1"; if [ -f "$2" ]; then cat "$2"; else printf '%s\n' "$2"; fi; echo; shift 2; done; } |
  ssh -i $KEY -o BatchMode=yes $HOST "powershell -NoProfile -ExecutionPolicy Bypass -File vbmp\\scripts\\dev_run.ps1 -Log $LOG" 2>&1 |
  grep -av 'post-quantum\|store now\|openssh.com'
