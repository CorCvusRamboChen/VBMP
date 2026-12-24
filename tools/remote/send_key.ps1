# Runs ON the gaming PC, in the user's desktop session (a one-off /IT scheduled task). Sends one real
# key press to ONE test game's window, by process id; the desktop's cursor and focus stay untouched.
#   send_key.ps1 -P <pid of VOIDBREAKER-Win64-Shipping> -K <virtual key> -S <scan code> [-Hold ms]
# Esc 27/1, I 73/23, M 77/50, E 69/18 (hold 4500 ms = revive). A game that has just started takes keys
# only once its window was clicked. Mouse buttons sent this way do not reach the game world, and a menu
# button gets the press but no click (checked 2026-12-24).
param([Parameter(Mandatory)][int]$P, [Parameter(Mandatory)][int]$K, [Parameter(Mandatory)][int]$S, [int]$Hold = 80)
Add-Type @"
using System; using System.Runtime.InteropServices;
public class W { 
 public delegate bool E(IntPtr h, IntPtr l);
 [DllImport("user32.dll")] public static extern bool EnumWindows(E e, IntPtr l);
 [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint p);
 [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
 [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, System.Text.StringBuilder s, int n);
 [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
 public static IntPtr Find(uint pid){ IntPtr r=IntPtr.Zero; EnumWindows((h,l)=>{uint p; GetWindowThreadProcessId(h,out p); if(p==pid && IsWindowVisible(h)){ var s=new System.Text.StringBuilder(99); GetClassName(h,s,99); if(s.ToString()=="UnrealWindow"){r=h; return false;}} return true;}, IntPtr.Zero); return r; }
}
"@
$h = [W]::Find([uint32]$P)
if ($h -eq [IntPtr]::Zero) { throw "no game window for process $P" }
[void][W]::PostMessage($h, 0x100, [IntPtr]$K, [IntPtr](($S -shl 16) -bor 1))
Start-Sleep -Milliseconds $Hold
[void][W]::PostMessage($h, 0x101, [IntPtr]$K, [IntPtr]([int64]0xC0000001 -bor ($S -shl 16)))
