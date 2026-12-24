# VBMP Steam P2P 辅助进程：游戏里的 VBMP 开房 / 加入时自动启动（main.lua），不用手动运行。
#
# 为什么要单独一个进程：游戏自带的 SteamCore 插件里，SteamID 是没有反射字段的结构体，经过
# UE4SS 的 Lua 以后变成 0（2026-11-05 实测，docs/networking.md）。这里直接加载游戏自带的
# steam_api64.dll（Steamworks SDK 1.61），在同一个 Steam 账号、同一个 appid 下用真正的
# 64 位 SteamID 收发 P2P 包。和游戏之间用已经测通的通道文件交换（帧 = 2 字节小端长度 + 内容）：
#   房主：每个队友一对文件，VBMP_link_A2B.bin / B2A.bin（第 2 个玩家）、A2C / C2A、A2D / D2A；
#   客户端在自己的电脑上总是用 B2A（写）和 A2B（读）。最多 4 人（0.16.0；以前只接一个队友）。
#
# Steam 接口（全部核对过 steam_api64.dll 的导出表和 Steamworks.NET 的签名）：
#   SteamInternal_SteamAPI_Init(versions, errmsg[1024]) / SteamAPI_ManualDispatch_*
#   SteamUser023.GetSteamID, SteamFriends017.{GetPersonaName, GetFriendCount, GetFriendByIndex,
#   GetFriendRelationship, GetFriendPersonaName, GetFriendRichPresence, SetRichPresence,
#   ClearRichPresence, GetFriendGamePlayed}, SteamNetworking006.{SendP2PPacket,
#   IsP2PPacketAvailable, ReadP2PPacket, AcceptP2PSessionWithUser, AllowP2PPacketRelay}
#   回调 P2PSessionRequest_t = 1202、P2PSessionConnectFail_t = 1203（k_iSteamNetworkingCallbacks 1200）
#
# 发现：房主设置 rich presence vbmp=host，客户端设置 vbmp=client。客户端在好友里找 vbmp=host 的人；
# 找不到时，如果只有一个好友正在玩 VOID/BREAKER（appid 2615540），就连他。
# 房主只接受好友（EFriendRelationship 3）的会话请求。事件走可靠通道（和 TCP 桥接一样有序可靠），位置类消息走不可靠通道（Loose）。
#
#   -Role probe   诊断：打印自己的 SteamID、好友数，给自己发一个包
#   -Role list    把正在开房的好友写进 VBMP_steam_hosts.txt（联机屏幕的"加入好友"）
#   -Role watch -Token <t>   主菜单里一直看好友：谁开房了、谁邀请了我，写进 VBMP_steam_watch.txt；
#                 VBMP_steam_watch_session.txt 的内容不再是 "watch <t>" 时退出
#   -Role invite -HostId <好友>   用游戏自己的 appid 发一条 Steam 邀请（好友列表里的"邀请加入游戏"）；
#                 对方接受时 Steam 会带着 "vbmp_join=<我的 SteamID>" 启动游戏
#   -Role selftest   不碰 Steam：用假的收发函数检查多人的分发（tools/ci）
#   -Role host / client -Token <t>   正常运行；Saved\VBMP_steam_session.txt 的内容不再是 "<Role> <t>"
#                                    或者游戏进程退出时，自动退出
param(
    [ValidateSet('host', 'client', 'probe', 'list', 'watch', 'invite', 'selftest')][string]$Role = 'probe',
    [string]$Token = '',
    [string]$Dir = (Join-Path $env:LOCALAPPDATA 'VOIDBREAKER\Saved'),
    [string]$HostId = '',
    [string]$Dll = '',
    # Steam app id the helper runs as: 480 (Spacewar, Steam's test app, usable by every account).
    # Under the game's own id (2615540) the helper shares P2P with the game process: with the
    # game running, a P2P packet the helper sent to itself never arrived (5 s), as 480 it arrived
    # in 1 s (2026-11-06); the first real two-account join got no answer at all under 2615540.
    # Both players must use the same id (rich presence and P2P are per app).
    [int]$AppId = 480
)
$ErrorActionPreference = 'Stop'

if (-not $Dll -and $Role -ne 'selftest') {
    # <game>\VOIDBREAKER\Binaries\Win64\ue4ss\Mods\VBMP\steam\ -> <game>\Engine\Binaries\ThirdParty\Steamworks\
    $d = $PSScriptRoot
    for ($i = 0; $i -lt 9 -and $d; $i++) {
        $cand = Get-ChildItem (Join-Path $d 'Engine\Binaries\ThirdParty\Steamworks') -Recurse -Filter steam_api64.dll -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cand) { $Dll = $cand.FullName; break }
        $d = Split-Path $d
    }
}
if ($Role -ne 'selftest' -and (-not $Dll -or -not (Test-Path $Dll))) { throw "steam_api64.dll not found (game folder)" }

$code = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class VbmpSteam
{
    const string D = "steam_api64.dll";
    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr LoadLibrary(string path);

    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern int SteamInternal_SteamAPI_Init(byte[] versions, IntPtr errMsg);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern void SteamAPI_Shutdown();
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern int SteamAPI_GetHSteamPipe();
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern void SteamAPI_ManualDispatch_Init();
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern void SteamAPI_ManualDispatch_RunFrame(int pipe);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] static extern bool SteamAPI_ManualDispatch_GetNextCallback(int pipe, IntPtr msg);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern void SteamAPI_ManualDispatch_FreeLastCallback(int pipe);

    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern IntPtr SteamAPI_SteamUser_v023();
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern IntPtr SteamAPI_SteamFriends_v017();
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern IntPtr SteamAPI_SteamNetworking_v006();

    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern ulong SteamAPI_ISteamUser_GetSteamID(IntPtr self);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern IntPtr SteamAPI_ISteamFriends_GetPersonaName(IntPtr self);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern int SteamAPI_ISteamFriends_GetFriendCount(IntPtr self, int flags);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern ulong SteamAPI_ISteamFriends_GetFriendByIndex(IntPtr self, int i, int flags);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern int SteamAPI_ISteamFriends_GetFriendRelationship(IntPtr self, ulong id);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern IntPtr SteamAPI_ISteamFriends_GetFriendPersonaName(IntPtr self, ulong id);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern IntPtr SteamAPI_ISteamFriends_GetFriendRichPresence(IntPtr self, ulong id, byte[] key);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] static extern bool SteamAPI_ISteamFriends_SetRichPresence(IntPtr self, byte[] key, byte[] value);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern void SteamAPI_ISteamFriends_ClearRichPresence(IntPtr self);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern int SteamAPI_ISteamFriends_GetFriendPersonaState(IntPtr self, ulong id);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] static extern bool SteamAPI_ISteamFriends_InviteUserToGame(IntPtr self, ulong id, byte[] connect);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern void SteamAPI_ISteamFriends_RequestFriendRichPresence(IntPtr self, ulong id);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] static extern bool SteamAPI_ISteamFriends_GetFriendGamePlayed(IntPtr self, ulong id, byte[] info24);

    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] static extern bool SteamAPI_ISteamNetworking_SendP2PPacket(IntPtr self, ulong to, byte[] data, uint len, int sendType, int channel);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] static extern bool SteamAPI_ISteamNetworking_IsP2PPacketAvailable(IntPtr self, out uint size, int channel);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] static extern bool SteamAPI_ISteamNetworking_ReadP2PPacket(IntPtr self, byte[] dest, uint cap, out uint size, out ulong from, int channel);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] static extern bool SteamAPI_ISteamNetworking_AcceptP2PSessionWithUser(IntPtr self, ulong id);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] static extern bool SteamAPI_ISteamNetworking_GetP2PSessionState(IntPtr self, ulong id, byte[] state20);
    [DllImport(D, CallingConvention = CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] static extern bool SteamAPI_ISteamNetworking_AllowP2PPacketRelay(IntPtr self, [MarshalAs(UnmanagedType.I1)] bool allow);

    const int FRIEND_IMMEDIATE = 0x04, REL_FRIEND = 3, SEND_RELIABLE = 2, SEND_UNRELIABLE_NODELAY = 1, APPID = 2615540;   // the game (appmanifest)
    public static int P2PAppId = APPID;   // what the helper initialises Steam as (-AppId)
    public static string Version = "";    // Mods/VBMP/version.txt; published as rich presence vbmpver (0.9.2+)
    const int CB_SESSION_REQUEST = 1202, CB_CONNECT_FAIL = 1203;
    const int MAX_PACKET = 60000;

    static IntPtr user, friends, net;
    static int pipe;
    static ulong me;
    static string myName = "";
    static string dir, statusPath, sessionPath, role, token;
    static long framesOut, framesIn, bytesOut, bytesIn, looseOut;

    // One other player: the Steam user, and the pair of link files the game uses for them. The
    // host has three (0.16.0), a client one, the host's.
    class Slot
    {
        public char Letter; public string OutPath, InPath;
        public ulong Peer, Last;                 // Last: who had it before, they get it back
        public string Name = "";
        public DateTime Heard, Freed = DateTime.MinValue;
        public bool Heard1;                      // anything came from this peer yet
        public long OutOffset; public List<byte> Pending = new List<byte>();
        public byte[] In = new byte[1 << 16]; public int InLen;
        public bool LooseOk = true;              // see Loose()
        public DateTime LastPong = DateTime.MinValue, KeyUntil = DateTime.MinValue, NextKey = DateTime.MinValue;
        public long Frames, FramesAtPong;
    }
    static readonly List<Slot> slots = new List<Slot>();

    // Steam behind three functions, so the selftest can stand in for it.
    static Func<ulong, byte[], int, bool> send = delegate (ulong to, byte[] pkt, int type) { return SteamAPI_ISteamNetworking_SendP2PPacket(net, to, pkt, (uint)pkt.Length, type, 0); };
    static Func<ulong, bool> isFriend = delegate (ulong id) { return SteamAPI_ISteamFriends_GetFriendRelationship(friends, id) == REL_FRIEND; };
    static Func<ulong, string> nameOf = delegate (ulong id) { return S(SteamAPI_ISteamFriends_GetFriendPersonaName(friends, id)); };

    static Slot SlotOf(ulong id) { foreach (var s in slots) if (s.Peer == id && id != 0) return s; return null; }
    static int Connected() { int n = 0; foreach (var s in slots) if (s.Peer != 0) n++; return n; }
    static string Names() { var l = new List<string>(); foreach (var s in slots) if (s.Peer != 0) l.Add(s.Name); return string.Join("、", l); }
    static bool AnyHeard() { foreach (var s in slots) if (s.Peer != 0 && s.Heard1) return true; return false; }

    static byte[] Z(string s) { return Encoding.UTF8.GetBytes(s + "\0"); }
    static string S(IntPtr p)
    {
        if (p == IntPtr.Zero) return "";
        int n = 0; while (Marshal.ReadByte(p, n) != 0) n++;
        var b = new byte[n]; Marshal.Copy(p, b, 0, n); return Encoding.UTF8.GetString(b);
    }
    static string logPath;
    static void Log(string s)
    {
        string line = DateTime.Now.ToString("HH:mm:ss") + "  " + s;
        Console.WriteLine(line);
        if (logPath != null) try { File.AppendAllText(logPath, line + "\r\n", new UTF8Encoding(false)); } catch { }
    }
    static string Name(ulong id) { return nameOf(id); }

    static void WriteStatus(string state, string detail)
    {
        if (statusPath == null) return;
        var sb = new StringBuilder();
        sb.Append("state=").Append(state).Append('\n');
        sb.Append("detail=").Append(detail).Append('\n');
        sb.Append("me=").Append(myName).Append('\n');
        foreach (var s in slots) if (s.Peer != 0) sb.Append("peer=").Append(s.Name).Append('\n');
        sb.Append(string.Format("traffic=out {0} / {1} KB, in {2} / {3} KB\n", framesOut, bytesOut / 1024, framesIn, bytesIn / 1024));
        try { File.WriteAllText(statusPath, sb.ToString(), new UTF8Encoding(false)); } catch { }
    }

    static bool Init()
    {
        Environment.SetEnvironmentVariable("SteamAppId", P2PAppId.ToString());
        Environment.SetEnvironmentVariable("SteamGameId", P2PAppId.ToString());
        SteamAPI_ManualDispatch_Init();
        IntPtr err = Marshal.AllocHGlobal(1024);
        Marshal.WriteByte(err, 0, 0);
        int r = SteamInternal_SteamAPI_Init(Encoding.ASCII.GetBytes("SteamUser023\0SteamFriends017\0SteamNetworking006\0\0"), err);
        string msg = S(err);
        Marshal.FreeHGlobal(err);
        if (r != 0) { Log("Steam 初始化失败（" + r + "）：" + msg); WriteStatus("error", "Steam 初始化失败：" + msg); return false; }
        user = SteamAPI_SteamUser_v023();
        friends = SteamAPI_SteamFriends_v017();
        net = SteamAPI_SteamNetworking_v006();
        pipe = SteamAPI_GetHSteamPipe();
        me = SteamAPI_ISteamUser_GetSteamID(user);
        myName = S(SteamAPI_ISteamFriends_GetPersonaName(friends));
        SteamAPI_ISteamNetworking_AllowP2PPacketRelay(net, true);
        Log("Steam 已初始化：" + myName + "（SteamID 共 " + me.ToString().Length + " 位，appid " + P2PAppId + "）");
        return true;
    }

    static int callbacksLogged = 0;
    static readonly HashSet<ulong> seenSenders = new HashSet<ulong>();
    static readonly HashSet<ulong> knocked = new HashSet<ulong>();
    static readonly byte[] KNOCK = new byte[] { 0xFF };   // 1 byte: never a valid frame (2-byte length + payload)
    static readonly byte[] BYE = KNOCK;   // client -> host: "I am leaving". 0xFF, because hosts before 0.9.1 ignore it (0xFE would land in their data stream)
    // Slot.Heard, host: when that peer was last heard. A peer silent for PEER_TIMEOUT is forgotten, so the
    // same friend (or another) can join again. Before 0.9.1 a peer was never removed: after
    // leaving once, the friend could not rejoin until the host stopped hosting (2026-11-13: the
    // client sent 58 packets, got 0; the host had stopped knocking because its list was full).
    // 60 s, longer than the game's own 45 s: a client loading the host world can stall for
    // seconds (2026-11-13: two loads back to back), and a leaving client says so with BYE.
    const double PEER_TIMEOUT = 60;

    // Watchdog: if the main loop stops turning (or the game is gone), leave. A stuck helper stays
    // registered with Steam as app 480 and can swallow the friend's packets, so a second helper
    // started later only knocks and never hears anything (suspected 2026-11-13).
    static long lastLoopTicks = DateTime.Now.Ticks;
    static void StartWatchdog()
    {
        var t = new Thread(delegate ()
        {
            while (true)
            {
                Thread.Sleep(2000);
                double stalled = (DateTime.Now.Ticks - Interlocked.Read(ref lastLoopTicks)) / (double)TimeSpan.TicksPerSecond;
                string why = stalled > 20 ? "主循环 " + (int)stalled + " 秒没有动" : (!GameRunning() ? "游戏已经不在了" : null);
                if (why != null)
                {
                    Log("看门狗：" + why + "，退出");
                    try { WriteStatus("stopped", "联机已结束"); } catch { }
                    Environment.Exit(3);
                }
            }
        });
        t.IsBackground = true;
        t.Start();
    }

    // Host, every 2 s: accept and knock on every friend whose presence says vbmp=client. Sending
    // to a user opens the session from our side, so this does not depend on the
    // P2PSessionRequest_t callback reaching this process (the game process runs SteamAPI for the
    // same app and user too; first real test 2026-11-06: the client sent 80+ packets, the host's
    // helper never reported anything).
    // Steam only pushes rich presence between friends "in the same game". A joiner runs the game
    // (2615540) and the helper (480), and the host's Steam may show them as playing the game, so
    // the host's helper never saw vbmp=client and never knocked (2026-11-13: host 0.9.1 waiting,
    // the client's session to the host stuck at "connecting", 4 packets queued, no error).
    // So the host asks for every friend's presence every 10 s, and also knocks on friends that
    // play VOIDBREAKER or app 480 when their presence cannot be read.
    static DateTime nextPresenceAsk = DateTime.MinValue, nextBlindKnock = DateTime.MinValue;
    static readonly HashSet<ulong> blindLogged = new HashSet<ulong>();
    static void KnockOnJoiners()
    {
        int n = SteamAPI_ISteamFriends_GetFriendCount(friends, FRIEND_IMMEDIATE);
        bool ask = DateTime.Now > nextPresenceAsk;
        if (ask) nextPresenceAsk = DateTime.Now.AddSeconds(10);
        bool blind = DateTime.Now > nextBlindKnock;
        if (blind) nextBlindKnock = DateTime.Now.AddSeconds(Connected() == 0 ? 10 : 30);
        var info = new byte[24];
        for (int i = 0; i < n; i++)
        {
            ulong f = SteamAPI_ISteamFriends_GetFriendByIndex(friends, i, FRIEND_IMMEDIATE);
            if (SlotOf(f) != null) continue;
            if (ask) SteamAPI_ISteamFriends_RequestFriendRichPresence(friends, f);
            string rp = S(SteamAPI_ISteamFriends_GetFriendRichPresence(friends, f, Z("vbmp")));
            if (rp == "client")
            {
                SteamAPI_ISteamNetworking_AcceptP2PSessionWithUser(net, f);
                bool ok = SteamAPI_ISteamNetworking_SendP2PPacket(net, f, KNOCK, 1, SEND_RELIABLE, 0);
                if (knocked.Add(f)) Log("主动连接想加入的好友 " + Name(f) + "（发送" + (ok ? "成功" : "失败") + "）");
            }
            else if (rp == "" && blind && SteamAPI_ISteamFriends_GetFriendGamePlayed(friends, f, info))
            {
                ulong app = BitConverter.ToUInt64(info, 0) & 0xFFFFFF;
                if (app != (ulong)APPID && app != 480) continue;
                SteamAPI_ISteamNetworking_AcceptP2PSessionWithUser(net, f);
                bool ok = SteamAPI_ISteamNetworking_SendP2PPacket(net, f, KNOCK, 1, SEND_RELIABLE, 0);
                if (blindLogged.Add(f)) Log("好友 " + Name(f) + " 在玩（app " + app + "），读不到他的 VBMP 状态，也主动连接（发送" + (ok ? "成功" : "失败") + "）");
            }
        }
    }

    static void IgnoreRequest(ulong remote) { }

    // Positions and the like (kinds from codec.lua) are worthless once a newer one exists, so they go
    // unreliable: on the reliable channel one lost packet held back everything behind it (all
    // players and enemies froze, then jumped). Packets hold whole frames either way, so helpers
    // older than 0.14.0 read them the same. Every second one short window still goes reliable.
    // PING/PONG go the same way and prove it works: if no PONG comes for PONG_WAIT s while other
    // frames do, everything is sent reliable again for the rest of the session.
    const int UNRELIABLE_MAX = 1200, KIND_STATE = 4, KIND_PING = 6, KIND_PONG = 7, KIND_ENEMY_STATE = 13, KIND_PLAYER_FIRE = 32;
    const double PONG_WAIT = 20;
    static bool Loose(int kind) { return kind == KIND_STATE || kind == KIND_ENEMY_STATE || kind == KIND_PING || kind == KIND_PONG || kind == KIND_PLAYER_FIRE; }
    // byte 4 of a frame's payload: "VB", version, kind (codec.lua)
    static int Kind(byte[] b, int frame, int n) { return n >= 4 ? b[frame + 5] : 0; }

    static void SendAll(Slot s, MemoryStream ms, bool loose)
    {
        if (ms.Length == 0) return;
        byte[] pkt = ms.ToArray();
        if (!send(s.Peer, pkt, loose ? SEND_UNRELIABLE_NODELAY : SEND_RELIABLE) && !loose) Log("发给 " + s.Name + " 失败");
        bytesOut += pkt.Length;
        ms.SetLength(0);
    }

    // Sends every whole frame in arr to the slot's player; returns the bytes used.
    static int SendFrames(Slot s, byte[] arr)
    {
        DateTime now = DateTime.Now;
        if (now > s.NextKey) { s.KeyUntil = now.AddMilliseconds(60); s.NextKey = now.AddSeconds(1); }
        var rel = new MemoryStream(); var unr = new MemoryStream();
        int pos = 0;
        while (arr.Length - pos >= 2)
        {
            int n = arr[pos] | (arr[pos + 1] << 8);
            if (arr.Length - pos < 2 + n) break;
            int kind = Kind(arr, pos, n);
            bool loose = s.LooseOk && Loose(kind) && 2 + n <= UNRELIABLE_MAX && (now > s.KeyUntil || kind == KIND_PING || kind == KIND_PONG);
            var ms = loose ? unr : rel;
            if (ms.Length > 0 && ms.Length + 2 + n > (loose ? UNRELIABLE_MAX : MAX_PACKET)) SendAll(s, ms, loose);
            ms.Write(arr, pos, 2 + n);
            pos += 2 + n; framesOut++; if (loose) looseOut++;
        }
        SendAll(s, rel, false); SendAll(s, unr, true);
        return pos;
    }

    static void WatchPongs(Slot s, byte[] b, int len)
    {
        for (int pos = 0; len - pos >= 2; )
        {
            int n = b[pos] | (b[pos + 1] << 8);
            if (len - pos < 2 + n) break;
            if (Kind(b, pos, n) == KIND_PONG) { s.LastPong = DateTime.Now; s.FramesAtPong = s.Frames; }
            pos += 2 + n;
        }
        if (s.LastPong == DateTime.MinValue) { s.LastPong = DateTime.Now; s.FramesAtPong = s.Frames; }
        if (s.LooseOk && s.Frames - s.FramesAtPong > 20 && (DateTime.Now - s.LastPong).TotalSeconds > PONG_WAIT)
        {
            s.LooseOk = false;
            Log("和 " + s.Name + " 之间的不可靠包收不到回应，全部改走可靠通道");
        }
    }

    // ---------------------------------------------------------------- the players' slots

    static void OpenSlots(bool host)
    {
        slots.Clear();
        foreach (char l in host ? new[] { 'B', 'C', 'D' } : new[] { 'B' })
        {
            string down = Path.Combine(dir, "VBMP_link_A2" + l + ".bin"), up = Path.Combine(dir, "VBMP_link_" + l + "2A.bin");
            var s = new Slot { Letter = l, OutPath = host ? down : up, InPath = host ? up : down };
            s.OutOffset = LastBoundary(s.OutPath);
            slots.Add(s);
        }
    }

    // Somebody new: the place they had before, else one nobody used yet, else the one free longest.
    static Slot Seat(ulong id)
    {
        Slot best = null;
        foreach (var s in slots)
        {
            if (s.Peer != 0) continue;
            if (s.Last == id) { best = s; break; }
            if (best == null || s.Freed < best.Freed) best = s;
        }
        if (best == null) return null;
        best.Peer = best.Last = id; best.Name = Name(id);
        best.Heard = DateTime.Now; best.Heard1 = false; best.InLen = 0;
        best.LooseOk = true; best.LastPong = DateTime.MinValue; best.Frames = best.FramesAtPong = 0;
        return best;
    }

    static void Free(Slot s)
    {
        knocked.Remove(s.Peer);
        s.Peer = 0; s.Heard1 = false; s.InLen = 0; s.Freed = DateTime.Now;
    }

    // What the game wrote for this player: whole frames go out; with nobody there they are dropped
    // (HELLO is sent again every second anyway).
    static bool Pump(Slot s)
    {
        long len = FileLen(s.OutPath);
        if (len < s.OutOffset) { s.OutOffset = 0; s.Pending.Clear(); }
        bool any = len > s.OutOffset;
        if (any)
        {
            byte[] data = ReadRange(s.OutPath, s.OutOffset, Math.Min(len - s.OutOffset, 4 << 20));
            s.OutOffset += data.Length;
            s.Pending.AddRange(data);
        }
        if (s.Pending.Count > 0)
        {
            byte[] arr = s.Pending.ToArray(); int f;
            int used = s.Peer != 0 ? SendFrames(s, arr) : CompleteFrames(arr, arr.Length, out f);
            if (used > 0) s.Pending.RemoveRange(0, used);
        }
        return any;
    }

    static void Take(Slot s, byte[] buf, int got)
    {
        s.Heard = DateTime.Now; s.Heard1 = true;
        if (s.InLen + got > s.In.Length) Array.Resize(ref s.In, Math.Max(s.In.Length * 2, s.InLen + got));
        Buffer.BlockCopy(buf, 0, s.In, s.InLen, got); s.InLen += got;
        int frames; int whole = CompleteFrames(s.In, s.InLen, out frames);
        if (whole == 0) return;
        Append(s.InPath, s.In, 0, whole);
        s.Frames += frames;
        WatchPongs(s, s.In, whole);
        Buffer.BlockCopy(s.In, whole, s.In, 0, s.InLen - whole); s.InLen -= whole;
        framesIn += frames; bytesIn += whole;
    }

    // Host: a REJECT frame (codec.lua: "VB", version 1, kind 3, sender, text) for somebody there is no place for.
    static readonly Dictionary<ulong, DateTime> toldFull = new Dictionary<ulong, DateTime>();
    static void TellFull(ulong id)
    {
        DateTime at;
        if (toldFull.TryGetValue(id, out at) && (DateTime.Now - at).TotalSeconds < 3) return;
        if (!toldFull.ContainsKey(id)) Log("房间满了，" + Name(id) + " 进不来");
        toldFull[id] = DateTime.Now;
        byte[] text = Encoding.UTF8.GetBytes("房间已满（最多 4 人）");
        var ms = new MemoryStream(); var w = new BinaryWriter(ms);
        w.Write((ushort)(13 + text.Length)); w.Write((byte)'V'); w.Write((byte)'B'); w.Write((byte)1); w.Write((byte)3); w.Write((long)1);
        w.Write((byte)text.Length); w.Write(text); w.Flush();
        send(id, ms.ToArray(), SEND_RELIABLE);
    }

    static void HostPacket(ulong from, byte[] buf, int got)
    {
        var s = SlotOf(from);
        if (got == 1 && buf[0] == 0xFF)
        {
            if (s != null) { Log(s.Name + " 离开了"); Free(s); }
            knocked.Remove(from);
            return;
        }
        if (s == null)
        {
            if (!isFriend(from)) { if (knocked.Add(from)) Log("忽略非好友 " + Name(from) + " 的包"); return; }
            s = Seat(from);
            if (s == null) { TellFull(from); return; }
            Log(s.Name + " 连上了（位置 " + s.Letter + "）");
            WriteStatus("connected", "已连上 " + Names());
        }
        Take(s, buf, got);
    }

    static void DropSilent()
    {
        foreach (var s in slots)
            if (s.Peer != 0 && (DateTime.Now - s.Heard).TotalSeconds > PEER_TIMEOUT)
            {
                Log(s.Name + " " + PEER_TIMEOUT + " 秒没有消息，当作已离开");
                Free(s);
            }
    }

    // P2PSessionState_t: uint8 active, connecting, error, usingRelay; int32 bytesQueued, packetsQueued;
    // uint32 remoteIP; uint16 remotePort (20 bytes)
    static string SessionState(ulong id)
    {
        var st = new byte[20];
        if (!SteamAPI_ISteamNetworking_GetP2PSessionState(net, id, st)) return "没有会话";
        return string.Format("活动 {0}，正在连接 {1}，错误 {2}，中继 {3}，排队 {4} 包", st[0], st[1], st[2], st[3], BitConverter.ToInt32(st, 8));
    }

    // Returns the remote ids of P2P session requests seen this frame (accepted or not).
    static void Dispatch(Action<ulong> onRequest)
    {
        SteamAPI_ManualDispatch_RunFrame(pipe);
        IntPtr msg = Marshal.AllocHGlobal(24);   // CallbackMsg_t: int user, int id, uint8* param, int size (pack 8)
        try
        {
            while (SteamAPI_ManualDispatch_GetNextCallback(pipe, msg))
            {
                int id = Marshal.ReadInt32(msg, 4);
                IntPtr param = Marshal.ReadIntPtr(msg, 8);
                if (callbacksLogged < 40) { callbacksLogged++; Log("Steam 回调 " + id); }
                if (id == CB_SESSION_REQUEST && param != IntPtr.Zero)
                {
                    ulong remote = (ulong)Marshal.ReadInt64(param, 0);
                    if (onRequest != null) onRequest(remote);
                }
                else if (id == CB_CONNECT_FAIL && param != IntPtr.Zero)
                {
                    ulong remote = (ulong)Marshal.ReadInt64(param, 0);
                    int e = Marshal.ReadByte(param, 8);
                    Log("P2P 连接失败：" + Name(remote) + "，错误 " + e);
                }
                SteamAPI_ManualDispatch_FreeLastCallback(pipe);
            }
        }
        finally { Marshal.FreeHGlobal(msg); }
    }

    // ---------------------------------------------------------------- link files

    static long FileLen(string p) { try { var fi = new FileInfo(p); return fi.Exists ? fi.Length : 0; } catch { return 0; } }
    static byte[] ReadRange(string p, long from, long count)
    {
        try
        {
            using (var fs = new FileStream(p, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                if (fs.Length < from + count) count = Math.Max(0, fs.Length - from);
                fs.Seek(from, SeekOrigin.Begin);
                var buf = new byte[count]; int got = 0;
                while (got < count) { int n = fs.Read(buf, got, (int)(count - got)); if (n <= 0) break; got += n; }
                if (got < count) Array.Resize(ref buf, got);
                return buf;
            }
        }
        catch { return new byte[0]; }
    }
    static void Append(string p, byte[] data, int off, int count)
    {
        for (int i = 0; i < 50; i++)
        {
            try { using (var fs = new FileStream(p, FileMode.Append, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete)) fs.Write(data, off, count); return; }
            catch (IOException) { Thread.Sleep(2); }
        }
        Log("写不进 " + p);
    }
    static int CompleteFrames(byte[] buf, int len, out int frames)
    {
        int pos = 0; frames = 0;
        while (len - pos >= 2)
        {
            int n = buf[pos] | (buf[pos + 1] << 8);
            if (len - pos < 2 + n) break;
            pos += 2 + n; frames++;
        }
        return pos;
    }
    static long LastBoundary(string p)
    {
        byte[] all = ReadRange(p, 0, FileLen(p)); int f;
        return CompleteFrames(all, all.Length, out f);
    }

    static bool SessionWanted()
    {
        try { return File.ReadAllText(sessionPath).Trim() == role + " " + token; } catch { return false; }
    }
    static bool GameRunning()
    {
        return Process.GetProcessesByName("VOIDBREAKER-Win64-Shipping").Length > 0;
    }

    // ---------------------------------------------------------------- probe

    public static int Probe(string d)
    {
        if (!Init()) return 1;
        int n = SteamAPI_ISteamFriends_GetFriendCount(friends, FRIEND_IMMEDIATE);
        int inGame = 0, vbmp = 0;
        var info = new byte[24];
        for (int i = 0; i < n; i++)
        {
            ulong f = SteamAPI_ISteamFriends_GetFriendByIndex(friends, i, FRIEND_IMMEDIATE);
            if (SteamAPI_ISteamFriends_GetFriendGamePlayed(friends, f, info) && (BitConverter.ToUInt64(info, 0) & 0xFFFFFF) == APPID) inGame++;
            if (S(SteamAPI_ISteamFriends_GetFriendRichPresence(friends, f, Z("vbmp"))) != "") vbmp++;
        }
        Log("好友 " + n + " 个，正在玩 VOID/BREAKER 的 " + inGame + " 个，开着 VBMP 的 " + vbmp + " 个");
        bool rp = SteamAPI_ISteamFriends_SetRichPresence(friends, Z("vbmp"), Z("probe"));
        Log("设置 rich presence：" + rp + "，读回自己的：'" + S(SteamAPI_ISteamFriends_GetFriendRichPresence(friends, me, Z("vbmp"))) + "'");
        bool sent = SteamAPI_ISteamNetworking_SendP2PPacket(net, me, new byte[] { 86, 66, 1, 2, 3 }, 5, SEND_RELIABLE, 0);
        Log("给自己发包：" + sent);
        var buf = new byte[MAX_PACKET];
        var until = DateTime.Now.AddSeconds(5);
        bool got = false;
        while (DateTime.Now < until && !got)
        {
            Dispatch(delegate (ulong r) { Log("收到会话请求（来自自己：" + (r == me) + "）"); SteamAPI_ISteamNetworking_AcceptP2PSessionWithUser(net, r); });
            uint size;
            while (SteamAPI_ISteamNetworking_IsP2PPacketAvailable(net, out size, 0))
            {
                uint len; ulong from;
                if (SteamAPI_ISteamNetworking_ReadP2PPacket(net, buf, (uint)buf.Length, out len, out from, 0))
                {
                    Log("收到 " + len + " 字节，来自自己：" + (from == me));
                    // connected now: does the unreliable channel (positions) work too?
                    if (len == 5) Log("给自己发不可靠包：" + SteamAPI_ISteamNetworking_SendP2PPacket(net, me, new byte[] { 86, 66, 9 }, 3, SEND_UNRELIABLE_NODELAY, 0));
                    else got = true;
                }
            }
            Thread.Sleep(20);
        }
        if (!got) Log("5 秒内没收到自己发的全部包");
        SteamAPI_ISteamFriends_ClearRichPresence(friends);
        SteamAPI_Shutdown();
        return 0;
    }

    // ---------------------------------------------------------------- list (main-menu panel)

    // Writes Saved\VBMP_steam_hosts.txt: "host\t<id>\t<name>" for friends hosting VBMP, then
    // "playing\t<id>\t<name>" for friends in VOID/BREAKER without VBMP; first line "ok" or "error\t<msg>".
    public static int List(string d)
    {
        string path = Path.Combine(d, "VBMP_steam_hosts.txt");
        string tmp = path + ".tmp";
        var sb = new StringBuilder();
        if (!Init()) { File.WriteAllText(path, "error\tSteam 初始化失败\n", new UTF8Encoding(false)); return 1; }
        sb.Append("ok\n");
        int n = SteamAPI_ISteamFriends_GetFriendCount(friends, FRIEND_IMMEDIATE);
        var info = new byte[24];
        var playing = new StringBuilder();
        for (int i = 0; i < n; i++)
        {
            ulong f = SteamAPI_ISteamFriends_GetFriendByIndex(friends, i, FRIEND_IMMEDIATE);
            string rp = S(SteamAPI_ISteamFriends_GetFriendRichPresence(friends, f, Z("vbmp")));
            string name = Name(f).Replace("\t", " ").Replace("\n", " ");
            if (rp == "host") sb.Append("host\t").Append(f).Append('\t').Append(name).Append('\n');
            else if (SteamAPI_ISteamFriends_GetFriendGamePlayed(friends, f, info) && (BitConverter.ToUInt64(info, 0) & 0xFFFFFF) == APPID)
                playing.Append("playing\t").Append(f).Append('\t').Append(name).Append('\n');
        }
        sb.Append(playing.ToString());
        File.WriteAllText(tmp, sb.ToString(), new UTF8Encoding(false));
        if (File.Exists(path)) File.Delete(path);
        File.Move(tmp, path);
        SteamAPI_Shutdown();
        return 0;
    }

    // ---------------------------------------------------------------- host / client

    static ulong FindHost(string fixedHost)
    {
        ulong fixedId;
        if (ulong.TryParse(fixedHost, out fixedId) && fixedId != 0) return isFriend(fixedId) ? fixedId : 0;
        int n = SteamAPI_ISteamFriends_GetFriendCount(friends, FRIEND_IMMEDIATE);
        var playing = new List<ulong>();
        var info = new byte[24];
        for (int i = 0; i < n; i++)
        {
            ulong f = SteamAPI_ISteamFriends_GetFriendByIndex(friends, i, FRIEND_IMMEDIATE);
            if (S(SteamAPI_ISteamFriends_GetFriendRichPresence(friends, f, Z("vbmp"))) == "host") return f;
            if (SteamAPI_ISteamFriends_GetFriendGamePlayed(friends, f, info) && (BitConverter.ToUInt64(info, 0) & 0xFFFFFF) == APPID) playing.Add(f);
        }
        return playing.Count == 1 ? playing[0] : 0;
    }

    public static int Run(string r, string t, string d, string fixedHost)
    {
        role = r; token = t; dir = d;
        Directory.CreateDirectory(dir);
        logPath = Path.Combine(dir, "VBMP_steam.log");
        try { if (FileLen(logPath) > (1 << 20)) File.Delete(logPath); } catch { }
        Log("---- VBMP Steam " + role);
        statusPath = Path.Combine(dir, "VBMP_steam_status.txt");
        sessionPath = Path.Combine(dir, "VBMP_steam_session.txt");
        bool host = role == "host";
        if (!Init()) return 1;
        OpenSlots(host);
        SteamAPI_ISteamFriends_SetRichPresence(friends, Z("vbmp"), Z(host ? "host" : "client"));
        if (Version != "") SteamAPI_ISteamFriends_SetRichPresence(friends, Z("vbmpver"), Z(Version));
        string hostVer = "";
        DateTime foundAt = DateTime.MinValue;
        WriteStatus(host ? "hosting" : "searching", host ? "等待好友加入" : "正在找开房的好友");
        Log(host ? "开房中：好友加入时会自动连上" : "正在好友里找开房的人……");

        var buf = new byte[1 << 20];
        ulong hostId = 0;
        string friendsPath = Path.Combine(dir, "VBMP_steam_friends.txt"), cmdPath = Path.Combine(dir, "VBMP_steam_cmd.txt");
        try { File.Delete(friendsPath); File.Delete(cmdPath); } catch { }
        DateTime nextScan = DateTime.MinValue, nextCheck = DateTime.MinValue, nextReport = DateTime.Now.AddSeconds(10), nextStatus = DateTime.MinValue, nextFriends = DateTime.MinValue;

        StartWatchdog();
        while (true)
        {
            Interlocked.Exchange(ref lastLoopTicks, DateTime.Now.Ticks);
            if (DateTime.Now > nextCheck)
            {
                nextCheck = DateTime.Now.AddSeconds(1);
                if (!SessionWanted()) { Log("游戏结束了这次联机，退出"); break; }
                if (!GameRunning()) { Log("游戏已退出，退出"); break; }
                if (host) { DropSilent(); InviteCommands(cmdPath); }
            }
            if (host && DateTime.Now > nextFriends)
            {
                nextFriends = DateTime.Now.AddSeconds(5);
                try { WriteFriends(friendsPath); } catch (Exception e) { Log("好友列表出错：" + e.Message); nextFriends = DateTime.Now.AddMinutes(1); }
            }
            bool idle = true;

            Dispatch(delegate (ulong remote)
            {
                if (host)
                {
                    if (isFriend(remote))
                    {
                        SteamAPI_ISteamNetworking_AcceptP2PSessionWithUser(net, remote);
                        Log("接受了 " + Name(remote) + " 的连接");
                    }
                    else Log("拒绝了非好友的连接请求");
                }
                else if (remote == hostId) SteamAPI_ISteamNetworking_AcceptP2PSessionWithUser(net, remote);
            });

            if (host && Connected() < slots.Count && DateTime.Now > nextScan)
            {
                nextScan = DateTime.Now.AddSeconds(2);
                try { KnockOnJoiners(); } catch (Exception e) { Log("主动连接出错：" + e.Message); }
            }

            if (!host && hostId == 0 && DateTime.Now > nextScan)
            {
                nextScan = DateTime.Now.AddSeconds(2);
                hostId = FindHost(fixedHost);
                if (hostId != 0)
                {
                    SteamAPI_ISteamNetworking_AcceptP2PSessionWithUser(net, hostId);
                    slots[0].OutOffset = LastBoundary(slots[0].OutPath); slots[0].Pending.Clear();
                    Seat(hostId);
                    foundAt = DateTime.Now;
                    hostVer = S(SteamAPI_ISteamFriends_GetFriendRichPresence(friends, hostId, Z("vbmpver")));
                    Log("找到房主：" + slots[0].Name + "（房主的 VBMP " + (hostVer != "" ? hostVer : "是 0.9.1 或更早，没有版本信息") + "，我的 " + Version + "）");
                    WriteStatus("connecting", "找到房主 " + slots[0].Name);
                }
                else WriteStatus("searching", "没有找到开房的好友（房主要先开房；双方必须是 Steam 好友）");
            }

            foreach (var sl in slots) if (Pump(sl)) idle = false;

            // incoming
            uint size;
            while (SteamAPI_ISteamNetworking_IsP2PPacketAvailable(net, out size, 0))
            {
                if (size > buf.Length) buf = new byte[size];
                uint got; ulong from;
                if (!SteamAPI_ISteamNetworking_ReadP2PPacket(net, buf, (uint)buf.Length, out got, out from, 0)) break;
                idle = false;
                if (seenSenders.Add(from))
                    Log(string.Format("第一次收到 {0} 的包：{1} 字节，好友关系 {2}", Name(from), got,
                        SteamAPI_ISteamFriends_GetFriendRelationship(friends, from)));
                if (host) { HostPacket(from, buf, (int)got); continue; }
                if (from != hostId) { if (knocked.Add(from)) Log("忽略不是房主的 " + Name(from) + " 发来的包"); continue; }
                if (got == 1 && buf[0] == 0xFF)
                {
                    // the host's knock (see KnockOnJoiners): opens the session, carries no data
                    if (knocked.Add(from)) Log("收到房主的连接");
                    continue;
                }
                if (!slots[0].Heard1) { Log("和房主连上了"); WriteStatus("connected", "已连上房主 " + slots[0].Name); }
                Take(slots[0], buf, (int)got);
            }

            if (DateTime.Now > nextStatus)
            {
                nextStatus = DateTime.Now.AddSeconds(2);
                string state = AnyHeard() ? "connected" : (host ? "hosting" : (hostId != 0 ? "connecting" : "searching"));
                string detail = state == "connected" ? "已连上 " + Names() : (host ? "等待好友加入" : (hostId != 0 ? "正在连接房主 " + slots[0].Name : "没有找到开房的好友（房主要先开房；双方必须是 Steam 好友）"));
                if (state == "connecting" && bytesIn == 0 && (DateTime.Now - foundAt).TotalSeconds > 20)
                    detail = hostVer == ""
                        ? "房主 " + slots[0].Name + " 没有回应：他的 VBMP 是旧版本。请他重启游戏两次更新到最新版，再重新开房"
                        : "房主 " + slots[0].Name + " 没有回应：请他点 [离开联机] 再 [继续并开房]，然后你重新加入";
                WriteStatus(state, detail);
            }
            if (DateTime.Now > nextReport)
            {
                nextReport = DateTime.Now.AddSeconds(10);
                Log(string.Format("发出 {0} 包（不可靠 {4}）/ {1} KB   收到 {2} 包 / {3} KB", framesOut, bytesOut / 1024, framesIn, bytesIn / 1024, looseOut)
                    + (!host && hostId != 0 && bytesIn == 0 ? "   会话：" + SessionState(hostId) : ""));
            }
            if (idle) Thread.Sleep(2);
        }
        // tell the host we are gone, so it can take us (or someone else) again at once
        if (!host && hostId != 0)
        {
            for (int i = 0; i < 3; i++) SteamAPI_ISteamNetworking_SendP2PPacket(net, hostId, BYE, 1, SEND_RELIABLE, 0);
            for (int i = 0; i < 25; i++) { Dispatch(new Action<ulong>(IgnoreRequest)); Thread.Sleep(20); }   // let it go out before shutdown
        }
        WriteStatus("stopped", "联机已结束");
        SteamAPI_ISteamFriends_ClearRichPresence(friends);
        SteamAPI_Shutdown();
        return 0;
    }

    // ---------------------------------------------------------------- inviting

    // Two ways at once. In our rich presence "vbmpinv" the ids we invited: a friend whose game is in
    // the main menu runs -Role watch and sees it at once. And a real Steam invitation, sent as the
    // game itself (-Role invite, a process of its own because of the other app id): it shows in
    // Steam's chat even when the friend's game is not running, and accepting it starts the game.
    static readonly List<ulong> invited = new List<ulong>();
    static void InviteCommands(string path)
    {
        string[] lines;
        try { if (!File.Exists(path)) return; lines = File.ReadAllLines(path); File.Delete(path); } catch { return; }
        foreach (string line in lines)
        {
            ulong id;
            if (!line.StartsWith("invite ") || !ulong.TryParse(line.Substring(7).Trim(), out id) || !isFriend(id)) continue;
            invited.Remove(id); invited.Add(id);
            while (invited.Count > 8) invited.RemoveAt(0);
            bool ok = SteamAPI_ISteamFriends_SetRichPresence(friends, Z("vbmpinv"), Z(string.Join(",", invited)));
            Log("邀请了 " + Name(id) + "（" + (ok ? "已发布" : "发布失败") + "）");
        }
    }

    static void Replace(string path, string text)
    {
        string tmp = path + ".tmp";
        File.WriteAllText(tmp, text, new UTF8Encoding(false));
        if (File.Exists(path)) File.Delete(path);
        File.Move(tmp, path);
    }

    static string OneLine(string s) { return s.Replace("\t", " ").Replace("\r", " ").Replace("\n", " "); }

    // Friends who are online, for the invite page: "<id>\t<0 online, 1 in the game, 2 VBMP open, 3 here>\t<name>"
    static void WriteFriends(string path)
    {
        var sb = new StringBuilder("ok\n");
        var info = new byte[24];
        int n = SteamAPI_ISteamFriends_GetFriendCount(friends, FRIEND_IMMEDIATE);
        for (int i = 0; i < n; i++)
        {
            ulong f = SteamAPI_ISteamFriends_GetFriendByIndex(friends, i, FRIEND_IMMEDIATE);
            if (SteamAPI_ISteamFriends_GetFriendPersonaState(friends, f) == 0) continue;
            int state = 0;
            if (SlotOf(f) != null) state = 3;
            else if (S(SteamAPI_ISteamFriends_GetFriendRichPresence(friends, f, Z("vbmp"))) != "") state = 2;
            else if (SteamAPI_ISteamFriends_GetFriendGamePlayed(friends, f, info) && (BitConverter.ToUInt64(info, 0) & 0xFFFFFF) == APPID) state = 1;
            sb.Append(f).Append('\t').Append(state).Append('\t').Append(OneLine(Name(f))).Append('\n');
        }
        Replace(path, sb.ToString());
    }

    public static int Invite(string friend)
    {
        ulong id;
        if (!ulong.TryParse(friend, out id) || id == 0) return 2;
        logPath = null;
        if (!Init()) return 1;
        if (!isFriend(id)) { SteamAPI_Shutdown(); return 3; }
        bool ok = SteamAPI_ISteamFriends_InviteUserToGame(friends, id, Z("vbmp_join=" + me));
        Log("Steam 邀请：" + (ok ? "已发出" : "失败"));
        for (int i = 0; i < 50; i++) { Dispatch(null); Thread.Sleep(20); }     // let it go out
        SteamAPI_Shutdown();
        return ok ? 0 : 4;
    }

    // Main menu: every few seconds, friends who host ("host\t<id>\t<name>\t<1 = invited me>"), then
    // friends in the game without a room ("playing\t..."), like List().
    public static int Watch(string t, string d)
    {
        role = "watch"; token = t; dir = d;
        sessionPath = Path.Combine(dir, "VBMP_steam_watch_session.txt");
        string path = Path.Combine(dir, "VBMP_steam_watch.txt");
        if (!Init()) { Replace(path, "error\tSteam 初始化失败\n"); return 1; }
        SteamAPI_ISteamFriends_SetRichPresence(friends, Z("vbmp"), Z("menu"));
        string last = "";
        DateTime next = DateTime.MinValue, ask = DateTime.MinValue;
        StartWatchdog();
        while (SessionWanted() && GameRunning())
        {
            Interlocked.Exchange(ref lastLoopTicks, DateTime.Now.Ticks);
            Dispatch(null);
            if (DateTime.Now > next)
            {
                next = DateTime.Now.AddSeconds(3);
                bool askNow = DateTime.Now > ask;
                if (askNow) ask = DateTime.Now.AddSeconds(15);
                var sb = new StringBuilder("ok\n"); var playing = new StringBuilder(); var info = new byte[24];
                int n = SteamAPI_ISteamFriends_GetFriendCount(friends, FRIEND_IMMEDIATE);
                for (int i = 0; i < n; i++)
                {
                    ulong f = SteamAPI_ISteamFriends_GetFriendByIndex(friends, i, FRIEND_IMMEDIATE);
                    if (askNow) SteamAPI_ISteamFriends_RequestFriendRichPresence(friends, f);
                    if (S(SteamAPI_ISteamFriends_GetFriendRichPresence(friends, f, Z("vbmp"))) == "host")
                    {
                        string inv = "," + S(SteamAPI_ISteamFriends_GetFriendRichPresence(friends, f, Z("vbmpinv"))) + ",";
                        sb.Append("host\t").Append(f).Append('\t').Append(OneLine(Name(f))).Append('\t').Append(inv.Contains("," + me + ",") ? 1 : 0).Append('\n');
                    }
                    else if (SteamAPI_ISteamFriends_GetFriendGamePlayed(friends, f, info) && (BitConverter.ToUInt64(info, 0) & 0xFFFFFF) == APPID)
                        playing.Append("playing\t").Append(f).Append('\t').Append(OneLine(Name(f))).Append("\t0\n");
                }
                string text = sb.ToString() + playing;
                if (text != last || !File.Exists(path)) { Replace(path, text); last = text; }
            }
            Thread.Sleep(250);
        }
        SteamAPI_ISteamFriends_ClearRichPresence(friends);
        SteamAPI_Shutdown();
        try { File.Delete(path); } catch { }
        return 0;
    }

    // ---------------------------------------------------------------- selftest (tools/ci/test_steam_helper.ps1)

    static byte[] Frame(byte kind, string body)
    {
        byte[] t = Encoding.UTF8.GetBytes(body);
        var b = new byte[14 + t.Length];
        b[0] = (byte)(12 + t.Length); b[2] = (byte)'V'; b[3] = (byte)'B'; b[4] = 1; b[5] = kind;
        Buffer.BlockCopy(t, 0, b, 14, t.Length);
        return b;
    }

    public static int SelfTest(string d)
    {
        dir = d; role = "host"; int bad = 0, n = 0;
        Action<string, bool> check = delegate (string what, bool ok) { n++; if (!ok) { bad++; Console.WriteLine("FAIL " + what); } };
        var sent = new Dictionary<ulong, List<byte[]>>();
        send = delegate (ulong to, byte[] pkt, int type) { if (!sent.ContainsKey(to)) sent[to] = new List<byte[]>(); sent[to].Add(pkt); return true; };
        isFriend = delegate (ulong id) { return id < 100; };
        nameOf = delegate (ulong id) { return "P" + id; };
        Func<ulong, int> got = delegate (ulong id) { return sent.ContainsKey(id) ? sent[id].Count : 0; };
        Func<char, string> up = delegate (char l) { return Path.Combine(d, "VBMP_link_" + l + "2A.bin"); };
        Func<char, string> down = delegate (char l) { return Path.Combine(d, "VBMP_link_A2" + l + ".bin"); };
        foreach (char l in "BCD") { File.WriteAllBytes(up(l), new byte[0]); File.WriteAllBytes(down(l), new byte[0]); }
        byte[] f = Frame(1, "hello");
        OpenSlots(true);
        HostPacket(11, f, f.Length); HostPacket(12, f, f.Length); HostPacket(13, f, f.Length);
        check("one place each", SlotOf(11).Letter == 'B' && SlotOf(12).Letter == 'C' && SlotOf(13).Letter == 'D');
        check("frames in their own files", FileLen(up('B')) == f.Length && FileLen(up('C')) == f.Length && FileLen(up('D')) == f.Length);
        HostPacket(500, f, f.Length);
        check("no strangers", SlotOf(500) == null && got(500) == 0);
        HostPacket(14, f, f.Length);
        check("a fifth player is told", got(14) == 1 && sent[14][0][5] == 3 && Encoding.UTF8.GetString(sent[14][0]).Contains("房间已满"));
        HostPacket(14, f, f.Length);
        check("not at every packet", got(14) == 1);
        Append(down('C'), f, 0, f.Length);
        foreach (var s in slots) Pump(s);
        check("only the player it is for", got(12) == 1 && got(11) == 0 && got(13) == 0 && sent[12][0].Length == f.Length);
        Append(down('B'), f, 0, 5); foreach (var s in slots) Pump(s);
        check("half a frame waits", got(11) == 0);
        Append(down('B'), f, 5, f.Length - 5); foreach (var s in slots) Pump(s);
        check("and goes when complete", got(11) == 1);
        HostPacket(13, f, 5); HostPacket(12, f, f.Length); HostPacket(13, Tail(f, 5), f.Length - 5);
        check("two players' halves do not mix", FileLen(up('D')) == 2 * f.Length && FileLen(up('C')) == 2 * f.Length);
        HostPacket(12, BYE, 1);
        check("goodbye frees the place", SlotOf(12) == null && Connected() == 2);
        Append(down('C'), f, 0, f.Length); foreach (var s in slots) Pump(s);
        check("nothing to a player who left", got(12) == 1);
        HostPacket(14, f, f.Length);
        check("the next one gets the place", SlotOf(14) != null && SlotOf(14).Letter == 'C');
        SlotOf(11).Heard = DateTime.Now.AddSeconds(-PEER_TIMEOUT - 1); DropSilent();
        check("a silent player is dropped", SlotOf(11) == null && SlotOf(13) != null);
        HostPacket(14, BYE, 1); HostPacket(11, f, f.Length);
        check("a player gets their old place back", SlotOf(11).Letter == 'B');
        OpenSlots(false);
        check("a client has one link", slots.Count == 1 && slots[0].OutPath == up('B') && slots[0].InPath == down('B'));
        Console.WriteLine("steam helper: " + (n - bad) + "/" + n + " ok");
        return bad == 0 ? 0 : 1;
    }
    static byte[] Tail(byte[] b, int from) { var t = new byte[b.Length - from]; Buffer.BlockCopy(b, from, t, 0, t.Length); return t; }

    public static void Load(string dll)
    {
        if (LoadLibrary(dll) == IntPtr.Zero) throw new Exception("LoadLibrary failed: " + dll + " (" + Marshal.GetLastWin32Error() + ")");
    }
}
'@

Add-Type -TypeDefinition $code -Language CSharp
if ($Role -eq 'selftest') { exit [VbmpSteam]::SelfTest($Dir) }
[VbmpSteam]::Load($Dll)
if ($Role -eq 'invite') { [VbmpSteam]::P2PAppId = 2615540; exit [VbmpSteam]::Invite($HostId) }
[VbmpSteam]::P2PAppId = $AppId
$verFile = Join-Path (Split-Path $PSScriptRoot) 'version.txt'
if (Test-Path $verFile) { [VbmpSteam]::Version = (Get-Content $verFile -Raw).Trim() }
try { [Console]::Title = "VBMP Steam 联机 - $Role（不要关）" } catch { }
# Only one session helper per PC: end leftovers of earlier sessions (a stuck one keeps the
# Steam app 480 registration and can take the friend's packets; see StartWatchdog).
if ($Role -in 'host', 'client', 'watch') {
    try {
        Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
            Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'vbmp-steam\.ps1' -and $_.CommandLine -match $(if ($Role -eq 'watch') { '-Role watch\b' } else { '-Role (host|client|watch)\b' }) } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    } catch { }
}
if ($Role -eq 'probe') { exit [VbmpSteam]::Probe($Dir) }
if ($Role -eq 'list') { exit [VbmpSteam]::List($Dir) }
if ($Role -eq 'watch') { exit [VbmpSteam]::Watch($Token, $Dir) }
exit [VbmpSteam]::Run($Role, $Token, $Dir, $HostId)
