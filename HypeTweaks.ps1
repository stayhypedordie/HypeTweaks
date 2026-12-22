#Requires -Version 5.1
# Hype Tweaks - Windows performance / latency / network tweaker. Every change is backed up and reversible.
param([switch]$SelfTest, [string]$ScreenshotDir, [switch]$Minimized)   # -Minimized: started with Windows   # -ScreenshotDir: test-only, renders pages to PNG off-screen

$AppName    = 'Hype Tweaks'
$ProgressPreference = 'SilentlyContinue'   # in the exe every progress bar (web downloads, module loads) pops up as its own window
# In the exe (ps2exe) every non-fatal error also pops up as its own window. Failures are reported in the status bar instead;
# code that must stop on an error already uses -ErrorAction Stop, which this does not change. The .ps1 keeps showing errors.
if ([Diagnostics.Process]::GetCurrentProcess().ProcessName -notmatch '^(powershell|pwsh)$') { $ErrorActionPreference = 'SilentlyContinue' }
$AppVersion = '1.35'                          # bump for each release; the GitHub release tag must be v<this>
$UpdateRepo = 'stayhypedordie/HypeTweaks'   # auto-update source: latest GitHub release with an .exe attached
$DataDir    = Join-Path $env:ProgramData $AppName
$BackupFile = Join-Path $DataDir 'backup.json'

if (-not $SelfTest -and -not $ScreenshotDir) {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$PSCommandPath`""
        exit
    }
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, Microsoft.VisualBasic
$NativeSrc = @'
[DllImport("user32.dll")] public static extern bool SystemParametersInfo(uint action, uint uiParam, int[] pvParam, uint winIni);
[DllImport("user32.dll", EntryPoint = "SystemParametersInfo")] public static extern bool SPIPtr(uint action, uint uiParam, IntPtr pvParam, uint winIni);
[StructLayout(LayoutKind.Sequential)] public struct FilterKeysInfo { public uint cbSize, dwFlags, iWaitMSec, iDelayMSec, iRepeatMSec, iBounceMSec; }
[DllImport("user32.dll", EntryPoint = "SystemParametersInfo")] static extern bool SPIFilter(uint action, uint uiParam, ref FilterKeysInfo fk, uint winIni);
// SPI_SETFILTERKEYS, saved to the user profile (Control Panel\Accessibility\Keyboard Response) and applied live
public static bool SetFilterKeys(uint flags, uint wait, uint delay, uint repeat, uint bounce) {
    var f = new FilterKeysInfo { cbSize = 24, dwFlags = flags, iWaitMSec = wait, iDelayMSec = delay, iRepeatMSec = repeat, iBounceMSec = bounce };
    return SPIFilter(0x33, 24, ref f, 3);
}
[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int val, int size);
[DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
[DllImport("user32.dll", EntryPoint = "SetWindowPos")] static extern bool SetWindowPosTop(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint f);
// games that go fullscreen push other topmost windows down; putting the overlay back on top every tick keeps it visible
public static void KeepOnTop(IntPtr h) { SetWindowPosTop(h, new IntPtr(-1), 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010 | 0x0040); }   // NOSIZE NOMOVE NOACTIVATE SHOWWINDOW
public static int ForegroundPid() { uint p; GetWindowThreadProcessId(GetForegroundWindow(), out p); return (int)p; }
[DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] static extern IntPtr GetWL(IntPtr h, int i);
[DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] static extern IntPtr SetWL(IntPtr h, int i, IntPtr v);
// overlay: clicks pass through, never takes focus, no taskbar / Alt+Tab entry (TRANSPARENT | TOOLWINDOW | LAYERED | NOACTIVATE)
public static void ClickThrough(IntPtr h) { long s = GetWL(h, -20).ToInt64(); SetWL(h, -20, new IntPtr(s | 0x20 | 0x80 | 0x80000 | 0x08000000)); }
[DllImport("winmm.dll")] static extern uint timeBeginPeriod(uint p);
[DllImport("winmm.dll")] static extern uint timeEndPeriod(uint p);
// How late the scheduler wakes a thread that asked to sleep 1 ms (at 1 ms timer resolution, like a game requests).
public static double[] SleepLatency(int n) {
    timeBeginPeriod(1);
    var r = new double[n]; var sw = new System.Diagnostics.Stopwatch();
    for (int i = 0; i < n; i++) { sw.Restart(); System.Threading.Thread.Sleep(1); r[i] = sw.Elapsed.TotalMilliseconds; }
    timeEndPeriod(1);
    return r;
}
// Single-thread integer work per millisecond: reacts to power plan, boost clocks and throttling.
public static double CpuScore(int ms) {
    var sw = System.Diagnostics.Stopwatch.StartNew(); long it = 0; uint x = 2463534242;
    while (sw.ElapsedMilliseconds < ms) { for (int i = 0; i < 10000; i++) { x ^= x << 13; x ^= x >> 17; x ^= x << 5; } it++; }
    if (x == 0) it++;
    return it / (double)ms;
}
// All cores at once: the same work as CpuScore on every logical processor, summed.
public static double CpuMulti(int ms) {
    int n = Environment.ProcessorCount; var res = new double[n]; var th = new System.Threading.Thread[n];
    for (int i = 0; i < n; i++) { int k = i; th[k] = new System.Threading.Thread(() => { res[k] = CpuScore(ms); }); th[k].Start(); }
    foreach (var t in th) t.Join();
    double s = 0; foreach (var r in res) s += r; return s;
}
// Memory copy speed in GB/s (128 MB blocks: bigger than any CPU cache, so this is RAM speed)
public static double MemBandwidth(int ms) {
    var a = new byte[128 << 20]; var b = new byte[128 << 20]; Buffer.BlockCopy(a, 0, b, 0, a.Length);
    var sw = System.Diagnostics.Stopwatch.StartNew(); long bytes = 0;
    while (sw.ElapsedMilliseconds < ms) { Buffer.BlockCopy(a, 0, b, 0, a.Length); bytes += a.Length; }
    return bytes * 2 / sw.Elapsed.TotalSeconds / 1e9;   // each copy reads and writes
}
[DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr CreateFile(string name, uint access, uint share, IntPtr sa, uint disp, uint flags, IntPtr tmpl);
[DllImport("kernel32.dll", SetLastError = true)] static extern bool WriteFile(IntPtr h, IntPtr buf, uint n, out uint done, IntPtr ov);
[DllImport("kernel32.dll", SetLastError = true)] static extern bool ReadFile(IntPtr h, IntPtr buf, uint n, out uint done, IntPtr ov);
[DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
[DllImport("kernel32.dll")] static extern IntPtr VirtualAlloc(IntPtr a, UIntPtr size, uint type, uint protect);
[DllImport("kernel32.dll")] static extern bool VirtualFree(IntPtr a, UIntPtr size, uint type);
// {write MB/s, read MB/s}: sequential 4 MB blocks with the Windows file cache off (it would measure RAM instead); -1 = failed
public static double[] DiskSpeed(string path, int mb) {
    const uint NOBUF = 0x20000000, WT = 0x80000000; uint blk = 4u << 20; int n = mb / 4; uint d;
    var r = new double[] { -1, -1 };
    IntPtr buf = VirtualAlloc(IntPtr.Zero, (UIntPtr)blk, 0x3000, 4);   // page-aligned, as uncached I/O requires
    try {
        var rnd = new byte[blk]; new Random(1).NextBytes(rnd); Marshal.Copy(rnd, 0, buf, (int)blk);   // random data: drives that compress cannot cheat
        IntPtr h = CreateFile(path, 0x40000000, 0, IntPtr.Zero, 2, NOBUF | WT, IntPtr.Zero);
        if (h == (IntPtr)(-1)) return r;
        var sw = System.Diagnostics.Stopwatch.StartNew(); bool ok = true;
        for (int i = 0; i < n && ok; i++) ok = WriteFile(h, buf, blk, out d, IntPtr.Zero);
        CloseHandle(h); if (!ok) return r;
        r[0] = mb / sw.Elapsed.TotalSeconds;
        h = CreateFile(path, 0x80000000, 0, IntPtr.Zero, 3, NOBUF, IntPtr.Zero);
        if (h == (IntPtr)(-1)) return r;
        sw.Restart(); ok = true;
        for (int i = 0; i < n && ok; i++) ok = ReadFile(h, buf, blk, out d, IntPtr.Zero);
        CloseHandle(h); if (ok) r[1] = mb / sw.Elapsed.TotalSeconds;
        return r;
    } finally { VirtualFree(buf, UIntPtr.Zero, 0x8000); try { System.IO.File.Delete(path); } catch { } }
}
// Every active monitor through the Windows display-config API (the one Settings > Display uses):
// {\\.\DISPLAYn, device path, name, connection, refresh Hz, HDR supported, HDR on, bits per color, width, height, max Hz at this size, x, y}
[StructLayout(LayoutKind.Sequential)] struct DcPath {
    public uint SrcLo; public int SrcHi; public uint SrcId, SrcMode, SrcFlags;
    public uint TgtLo; public int TgtHi; public uint TgtId, TgtMode, Tech, Rotation, Scaling, HzNum, HzDen, ScanLine; public int Available; public uint TgtFlags;
    public uint Flags; }
[StructLayout(LayoutKind.Sequential, Size = 64)] struct DcMode { public uint Type; }
[StructLayout(LayoutKind.Sequential)] struct DcHeader { public int Type, Size; public uint Lo; public int Hi; public uint Id; }   // LUID = 2 x 4 bytes, no padding
[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct DcTarget { public DcHeader H; public uint Flags, Tech; public ushort Maker, Product; public uint Connector;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string Name; [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Path; }
[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct DcSource { public DcHeader H; [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Gdi; }
[StructLayout(LayoutKind.Sequential)] struct DcColor { public DcHeader H; public uint Value, Encoding, Bits; }
[DllImport("user32.dll")] static extern int GetDisplayConfigBufferSizes(uint flags, out uint paths, out uint modes);
[DllImport("user32.dll")] static extern int QueryDisplayConfig(uint flags, ref uint np, [Out] DcPath[] paths, ref uint nm, [Out] DcMode[] modes, IntPtr topo);
[DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref DcTarget t);
[DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref DcSource s);
[DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref DcColor c);
public static string[][] Monitors() {
    uint np, nm; var list = new System.Collections.Generic.List<string[]>();
    if (GetDisplayConfigBufferSizes(2, out np, out nm) != 0) return list.ToArray();   // 2 = active paths only
    var paths = new DcPath[np]; var modes = new DcMode[nm];
    if (QueryDisplayConfig(2, ref np, paths, ref nm, modes, IntPtr.Zero) != 0) return list.ToArray();
    for (int i = 0; i < np; i++) {
        var p = paths[i];
        var t = new DcTarget(); t.H.Type = 2; t.H.Size = Marshal.SizeOf(t); t.H.Lo = p.TgtLo; t.H.Hi = p.TgtHi; t.H.Id = p.TgtId; DisplayConfigGetDeviceInfo(ref t);
        var s = new DcSource(); s.H.Type = 1; s.H.Size = Marshal.SizeOf(s); s.H.Lo = p.SrcLo; s.H.Hi = p.SrcHi; s.H.Id = p.SrcId; DisplayConfigGetDeviceInfo(ref s);
        var c = new DcColor(); c.H.Type = 9; c.H.Size = Marshal.SizeOf(c); c.H.Lo = p.TgtLo; c.H.Hi = p.TgtHi; c.H.Id = p.TgtId;
        bool colorOk = DisplayConfigGetDeviceInfo(ref c) == 0;
        var cur = new DevMode(); cur.Size = (short)Marshal.SizeOf(cur); EnumDisplaySettings(s.Gdi, -1, ref cur);
        var m = new DevMode(); m.Size = (short)Marshal.SizeOf(m); int max = 0;
        for (int k = 0; EnumDisplaySettings(s.Gdi, k, ref m); k++) if (m.Width == cur.Width && m.Height == cur.Height && m.Hz > max) max = m.Hz;
        list.Add(new[] { s.Gdi, t.Path, t.Name, ((int)p.Tech).ToString(), p.HzDen > 0 ? (p.HzNum / (double)p.HzDen).ToString("0.##", System.Globalization.CultureInfo.InvariantCulture) : "0",
            colorOk && (c.Value & 1) != 0 ? "1" : "0", colorOk && (c.Value & 2) != 0 ? "1" : "0", colorOk ? c.Bits.ToString() : "0",
            cur.Width.ToString(), cur.Height.ToString(), max.ToString(), cur.X.ToString(), cur.Y.ToString() });
    }
    return list.ToArray();
}
// Main monitor refresh rate: {current Hz, highest Hz at the current resolution}, and setting it (saved, like Display settings does).
[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] public struct DevMode {
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Name; public short Spec, Drv, Size, Extra; public int Fields, X, Y, Orient, Fixed;
    public short Color, Duplex, YRes, TT, Collate; [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Form;
    public short LogPixels; public int Bpp, Width, Height, Flags, Hz, Icm, IcmIntent, Media, Dither, R1, R2, PanW, PanH; }
[DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplaySettings(string dev, int mode, ref DevMode dm);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int ChangeDisplaySettings(ref DevMode dm, int flags);
public static int[] DisplayHz() {
    var cur = new DevMode(); cur.Size = (short)Marshal.SizeOf(cur);
    if (!EnumDisplaySettings(null, -1, ref cur)) return new[] { 0, 0 };
    int max = cur.Hz; var m = new DevMode(); m.Size = cur.Size;
    for (int i = 0; EnumDisplaySettings(null, i, ref m); i++) if (m.Width == cur.Width && m.Height == cur.Height && m.Bpp == cur.Bpp && m.Hz > max) max = m.Hz;
    return new[] { cur.Hz, max };
}
public static int SetHz(int hz) {
    var dm = new DevMode(); dm.Size = (short)Marshal.SizeOf(dm);
    if (!EnumDisplaySettings(null, -1, ref dm)) return -1;
    dm.Hz = hz; dm.Fields = 0x400000;   // DM_DISPLAYFREQUENCY
    return ChangeDisplaySettings(ref dm, 1);   // CDS_UPDATEREGISTRY; 0 = done
}
// Timer resolution in 100 ns units. The request lasts while this process runs (Windows drops it when the app closes).
[DllImport("ntdll.dll")] static extern int NtSetTimerResolution(uint want, bool set, out uint cur);
[DllImport("ntdll.dll")] static extern int NtQueryTimerResolution(out uint coarsest, out uint finest, out uint cur);
public static uint[] TimerRes() { uint a, b, c; NtQueryTimerResolution(out a, out b, out c); return new[] { a, b, c }; }
public static uint SetTimerRes(uint want, bool on) { uint c; NtSetTimerResolution(want, on, out c); return c; }
// Xbox-style (XInput) controllers, for the Controller page tester.
[StructLayout(LayoutKind.Sequential)] public struct Pad { public uint Packet; public ushort Buttons; public byte LT, RT; public short LX, LY, RX, RY; }
[StructLayout(LayoutKind.Sequential)] struct Vib { public ushort L, R; }
[DllImport("xinput1_4.dll")] static extern int XInputGetState(int i, out Pad p);
[DllImport("xinput1_4.dll")] static extern int XInputSetState(int i, ref Vib v);
public static int FirstPad(out Pad p) { for (int i = 0; i < 4; i++) if (XInputGetState(i, out p) == 0) return i; p = new Pad(); return -1; }
public static void Rumble(int i, ushort l, ushort r) { var v = new Vib { L = l, R = r }; XInputSetState(i, ref v); }
// Input reports per second while the sticks move (each changed report bumps Packet). Spins for ms: run it off the UI thread.
public static int PollRate(int i, int ms) {
    Pad p; if (XInputGetState(i, out p) != 0) return -1;
    uint last = p.Packet; int n = 0; var sw = System.Diagnostics.Stopwatch.StartNew();
    while (sw.ElapsedMilliseconds < ms) if (XInputGetState(i, out p) == 0 && p.Packet != last) { n++; last = p.Packet; }
    return (int)(n * 1000L / ms);
}
// ---- controller extras
[StructLayout(LayoutKind.Sequential)] public struct Battery { public byte Type, Level; }
[DllImport("xinput1_4.dll")] static extern int XInputGetBatteryInformation(int i, byte dev, out Battery b);
public static bool PadState(int i, out Pad p) { return XInputGetState(i, out p) == 0; }
// {type, level}: type 0 disconnected, 1 wired, 2 alkaline, 3 NiMH, 255 unknown; level 0 empty .. 3 full
public static int[] PadBattery(int i) { Battery b; if (XInputGetBatteryInformation(i, 0, out b) != 0) return new[] { 0, 0 }; return new int[] { b.Type, b.Level }; }

// ---- screen color: gamma ramp (any GPU, main screen). brightness/contrast -1..1, gamma 0.3..3, temp -1 (warm)..1 (cool)
[DllImport("user32.dll")] static extern IntPtr GetDC(IntPtr h);
[DllImport("user32.dll")] static extern int ReleaseDC(IntPtr h, IntPtr dc);
[DllImport("gdi32.dll")] static extern bool SetDeviceGammaRamp(IntPtr dc, ushort[] ramp);
public static ushort[] GammaRamp(double bright, double contrast, double gamma, double temp) {
    var r = new ushort[768];
    double[] mul = { temp < 0 ? 1 : 1 - 0.25 * temp, 1 - 0.08 * Math.Abs(temp), temp > 0 ? 1 : 1 + 0.35 * temp };   // R, G, B
    for (int i = 0; i < 256; i++) {
        double v = Math.Pow(i / 255.0, 1 / gamma);
        v = (v - 0.5) * (1 + contrast) + 0.5 + bright * 0.5;
        for (int c = 0; c < 3; c++) r[c * 256 + i] = (ushort)(Math.Max(0, Math.Min(1, v * mul[c])) * 65535);
    }
    return r;
}
[DllImport("gdi32.dll")] static extern bool GetDeviceGammaRamp(IntPtr dc, ushort[] ramp);
// true if the screen already shows this curve (drivers round a little); also true if the ramp cannot be read
public static bool GammaIs(double bright, double contrast, double gamma, double temp) {
    var want = GammaRamp(bright, contrast, gamma, temp); var cur = new ushort[768]; IntPtr dc = GetDC(IntPtr.Zero);
    try { if (!GetDeviceGammaRamp(dc, cur)) return true; } finally { ReleaseDC(IntPtr.Zero, dc); }
    for (int i = 0; i < 768; i++) if (Math.Abs(cur[i] - want[i]) > 600) return false;
    return true;
}
public static bool SetGamma(double bright, double contrast, double gamma, double temp) {
    IntPtr dc = GetDC(IntPtr.Zero);
    try { return SetDeviceGammaRamp(dc, GammaRamp(bright, contrast, gamma, temp)); } finally { ReleaseDC(IntPtr.Zero, dc); }
}

// ---- NVIDIA driver (NVAPI): digital vibrance and global driver settings. Every call is looked up by id; missing = not NVIDIA.
[DllImport("nvapi64.dll", EntryPoint = "nvapi_QueryInterface")] static extern IntPtr NvQI(uint id);
[UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int NvV();
[UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int NvP(IntPtr a);
[UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int NvIOutP(int i, out IntPtr h);
[UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int NvDvcGet(IntPtr h, uint o, ref DvcInfo d);
[UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int NvDvcSet(IntPtr h, uint o, uint level);
[UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int NvOutP(out IntPtr a);
[UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int NvPOutP(IntPtr a, out IntPtr b);
[UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DSet(IntPtr s, IntPtr p, byte[] setting);
[UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DGet(IntPtr s, IntPtr p, uint id, byte[] setting);
[UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DDel(IntPtr s, IntPtr p, uint id);
[StructLayout(LayoutKind.Sequential)] public struct DvcInfo { public uint Version, Current, Min, Max; }
static T Nv<T>(uint id) where T : class { IntPtr f = IntPtr.Zero; try { f = NvQI(id); } catch { } return f == IntPtr.Zero ? null : (T)(object)Marshal.GetDelegateForFunctionPointer(f, typeof(T)); }
static bool nvReady;
public static bool NvInit() {
    if (nvReady) return true;
    try { var init = Nv<NvV>(0x0150E828); nvReady = init != null && init() == 0; } catch { nvReady = false; }
    return nvReady;
}
static IntPtr[] NvDisplays() {
    var list = new System.Collections.Generic.List<IntPtr>(); var en = Nv<NvIOutP>(0x9ABDD40D);
    if (en != null) { IntPtr h; for (int i = 0; i < 8 && en(i, out h) == 0; i++) list.Add(h); }
    return list.ToArray();
}
// vibrance as NVIDIA Control Panel shows it: 50 (default) .. 100 (%); -1 = not available
public static int GetVibrance() {
    if (!NvInit()) return -1; var get = Nv<NvDvcGet>(0x4085DE45); var d = NvDisplays();
    if (get == null || d.Length == 0) return -1;
    var info = new DvcInfo { Version = (uint)Marshal.SizeOf(typeof(DvcInfo)) | 0x10000 };
    if (get(d[0], 0, ref info) != 0 || info.Max == 0) return -1;
    return 50 + (int)Math.Round(50.0 * info.Current / info.Max);
}
public static bool SetVibrance(int pct) {
    if (!NvInit()) return false; var get = Nv<NvDvcGet>(0x4085DE45); var set = Nv<NvDvcSet>(0x172409B4);
    if (get == null || set == null) return false; bool ok = false;
    foreach (var h in NvDisplays()) {
        var info = new DvcInfo { Version = (uint)Marshal.SizeOf(typeof(DvcInfo)) | 0x10000 };
        if (get(h, 0, ref info) != 0) continue;
        uint lvl = (uint)Math.Round(Math.Max(0, Math.Min(50, pct - 50)) / 50.0 * info.Max);
        ok |= set(h, 0, lvl) == 0;
    }
    return ok;
}
// global driver profile (what NVIDIA Control Panel > Manage 3D settings > Global shows). NVDRS_SETTING v1 is 12320 bytes.
const int SettingSize = 12320;
static int Drs(Func<IntPtr, IntPtr, int> work, bool save) {
    if (!NvInit()) return -2;
    var create = Nv<NvOutP>(0x0694D52E); var load = Nv<NvP>(0x375DBD6B); var baseP = Nv<NvPOutP>(0xDA8466A0);
    var saveF = Nv<NvP>(0xFCBC7E14); var destroy = Nv<NvP>(0xDAD9CFF8);
    if (create == null || load == null || baseP == null || saveF == null || destroy == null) return -2;
    IntPtr s; int r = create(out s); if (r != 0) return r;
    try {
        IntPtr p; if ((r = load(s)) != 0 || (r = baseP(s, out p)) != 0) return r;
        if ((r = work(s, p)) != 0) return r;
        return save ? saveF(s) : 0;
    } finally { destroy(s); }
}
// {status, value, userSet}: status 0 ok, -160 not set (driver default), -2 no NVIDIA driver
public static long[] NvGet(uint id) {
    var b = new byte[SettingSize]; BitConverter.GetBytes((uint)SettingSize | 0x10000).CopyTo(b, 0);
    var get = Nv<DGet>(0x73BF8338);
    int r = get == null ? -2 : Drs((s, p) => get(s, p, id, b), false);
    return new long[] { r, BitConverter.ToUInt32(b, 8220), r == 0 && BitConverter.ToUInt32(b, 4112) == 0 ? 1 : 0 };
}
public static int NvSet(uint id, uint value) {
    var set = Nv<DSet>(0x577DD202); if (set == null) return -2;
    var b = new byte[SettingSize]; BitConverter.GetBytes((uint)SettingSize | 0x10000).CopyTo(b, 0);
    BitConverter.GetBytes(id).CopyTo(b, 4100); BitConverter.GetBytes(value).CopyTo(b, 8220);   // type 0 = DWORD
    return Drs((s, p) => set(s, p, b), true);
}
public static int NvReset(uint id) {   // back to the driver default
    var del = Nv<DDel>(0xE4A26362); if (del == null) return -2;
    return Drs((s, p) => { int r = del(s, p, id); return r == -160 ? 0 : r; }, true);
}

// display modes of the main screen: "W x H @ Hz" for the current color depth, biggest first
public static string[] ListModes() {
    var cur = new DevMode(); cur.Size = (short)Marshal.SizeOf(cur); EnumDisplaySettings(null, -1, ref cur);
    var seen = new System.Collections.Generic.List<int[]>(); var m = new DevMode(); m.Size = cur.Size;
    for (int i = 0; EnumDisplaySettings(null, i, ref m); i++) {
        if (m.Bpp != cur.Bpp || m.Width < 800) continue;
        if (!seen.Exists(x => x[0] == m.Width && x[1] == m.Height && x[2] == m.Hz)) seen.Add(new[] { m.Width, m.Height, m.Hz });
    }
    seen.Sort((a, b) => a[0] != b[0] ? b[0] - a[0] : a[1] != b[1] ? b[1] - a[1] : b[2] - a[2]);
    return seen.ConvertAll(x => x[0] + " x " + x[1] + " @ " + x[2] + " Hz").ToArray();
}
public static int[] CurrentMode() { var d = new DevMode(); d.Size = (short)Marshal.SizeOf(d); EnumDisplaySettings(null, -1, ref d); return new[] { d.Width, d.Height, d.Hz }; }
public static int SetMode(int w, int h, int hz) {   // 0 = done; tested first so an unsupported mode is never applied
    var dm = new DevMode(); dm.Size = (short)Marshal.SizeOf(dm);
    if (!EnumDisplaySettings(null, -1, ref dm)) return -1;
    dm.Width = w; dm.Height = h; dm.Hz = hz; dm.Fields = 0x80000 | 0x100000 | 0x400000;
    if (ChangeDisplaySettings(ref dm, 2) != 0) return -2;   // CDS_TEST
    return ChangeDisplaySettings(ref dm, 1);
}
// stretched resolution: fixedOut 1 = stretch to fill, 0 = driver default. flags: 0 = until restart, 1 = saved, 2 = only test.
// Tested first, so an unsupported mode is never applied; drivers that ignore the scaling field still get the resolution.
public static int SetScaled(int w, int h, int hz, int fixedOut, int flags) {
    var dm = new DevMode(); dm.Size = (short)Marshal.SizeOf(dm);
    if (!EnumDisplaySettings(null, -1, ref dm)) return -1;
    dm.Width = w; dm.Height = h; dm.Hz = hz; dm.Fixed = fixedOut; dm.Fields = 0x80000 | 0x100000 | 0x400000 | 0x20000000;
    if (ChangeDisplaySettings(ref dm, 2) != 0) { dm.Fields &= ~0x20000000; if (ChangeDisplaySettings(ref dm, 2) != 0) return -2; }
    return flags == 2 ? 0 : ChangeDisplaySettings(ref dm, flags);
}
public static int CurrentFixed() { var d = new DevMode(); d.Size = (short)Marshal.SizeOf(d); EnumDisplaySettings(null, -1, ref d); return d.Fixed; }
'@
Add-Type -Namespace HT -Name Native -ErrorAction SilentlyContinue -MemberDefinition $NativeSrc   # kept in a variable: the color keeper reuses it

# Task Manager rows: updated in place so the list does not flicker or lose its scroll position
Add-Type -ReferencedAssemblies PresentationFramework, PresentationCore, WindowsBase, System.Xaml, System.Core -ErrorAction SilentlyContinue -TypeDefinition @'
using System.Runtime.InteropServices; using System; using System.Collections.Generic; using System.Collections.ObjectModel; using System.ComponentModel; using System.Diagnostics; using System.Windows.Data;
using System.Globalization; using System.Text.RegularExpressions;
namespace HT {
// accent color: every XAML string goes through Apply, which swaps the red family for the chosen color
public static class Theme {
    public static Dictionary<string, string> Map = new Dictionary<string, string>();
    public static string Apply(string s) { if (s == null || Map.Count == 0) return s; foreach (var kv in Map) s = Regex.Replace(s, Regex.Escape(kv.Key), kv.Value, RegexOptions.IgnoreCase); return s; }
    // control characters (a NUL from a registry name, say) make XAML throw; they are never meant to be shown, so drop them here for every caller
    public static object Parse(string s) { return System.Windows.Markup.XamlReader.Parse(Apply(System.Text.RegularExpressions.Regex.Replace(s, "[\\x00-\\x08\\x0B\\x0C\\x0E-\\x1F]", ""))); }
}
// mouse polling rate: every report the mouse sends arrives as one WM_INPUT once the window registers for raw mouse input
public static class RawMouse {
    [StructLayout(LayoutKind.Sequential)] struct RID { public ushort Page, Usage; public uint Flags; public IntPtr Target; }
    [DllImport("user32.dll")] static extern bool RegisterRawInputDevices(RID[] d, uint n, uint size);
    static long count; static System.Windows.Interop.HwndSource src;
    public static long Count { get { return count; } }
    static IntPtr Hook(IntPtr h, int msg, IntPtr w, IntPtr l, ref bool handled) { if (msg == 0x00FF) count++; return IntPtr.Zero; }
    public static bool Start(System.Windows.Window win) {
        IntPtr h = new System.Windows.Interop.WindowInteropHelper(win).Handle;
        if (src == null) { src = System.Windows.Interop.HwndSource.FromHwnd(h); src.AddHook(Hook); }
        return RegisterRawInputDevices(new[] { new RID { Page = 1, Usage = 2, Flags = 0x100, Target = h } }, 1, (uint)Marshal.SizeOf(typeof(RID)));   // INPUTSINK: counts even when another window has focus
    }
    public static void Stop() { RegisterRawInputDevices(new[] { new RID { Page = 1, Usage = 2, Flags = 1, Target = IntPtr.Zero } }, 1, (uint)Marshal.SizeOf(typeof(RID))); }   // REMOVE
}
// global hotkeys (work inside games): Pressed fires on the UI thread with the hotkey's id
// Auto clicker, anti-AFK and macros: SendInput with scan codes (so games see the keys) and low-level hooks to record
public static class Input {
    [StructLayout(LayoutKind.Sequential)] struct MI { public int dx, dy; public uint data, flags, time; public IntPtr extra; }
    [StructLayout(LayoutKind.Sequential)] struct KI { public ushort vk, scan; public uint flags, time; public IntPtr extra; }
    [StructLayout(LayoutKind.Explicit)] struct U { [FieldOffset(0)] public MI mi; [FieldOffset(0)] public KI ki; }
    [StructLayout(LayoutKind.Sequential)] struct INPUT { public uint type; public U u; }
    [DllImport("user32.dll")] static extern uint SendInput(uint n, INPUT[] i, int size);
    [DllImport("user32.dll")] static extern uint MapVirtualKey(uint code, uint type);
    public static int Size { get { return Marshal.SizeOf(typeof(INPUT)); } }
    static void Send(INPUT i) { SendInput(1, new[] { i }, Size); }
    public static void Move(int dx, int dy) { var i = new INPUT { type = 0 }; i.u.mi.flags = 1; i.u.mi.dx = dx; i.u.mi.dy = dy; Send(i); }
    static readonly uint[] BDown = { 0x2, 0x8, 0x20 }, BUp = { 0x4, 0x10, 0x40 };
    public static void Button(int b, bool up) { var i = new INPUT { type = 0 }; i.u.mi.flags = up ? BUp[b] : BDown[b]; Send(i); }
    public static void Key(int vk, int scan, bool ext, bool up) {
        var i = new INPUT { type = 1 }; i.u.ki.vk = (ushort)vk; i.u.ki.scan = (ushort)(scan != 0 ? scan : (int)MapVirtualKey((uint)vk, 0));
        i.u.ki.flags = 0x8u | (ext ? 1u : 0u) | (up ? 2u : 0u); Send(i);
    }
    static void Tap(int vk, int ms) { Key(vk, 0, false, false); System.Threading.Thread.Sleep(ms); Key(vk, 0, false, true); }
    static void Run(Action a) { new System.Threading.Thread(() => { try { a(); } catch { } }) { IsBackground = true }.Start(); }   // an error here (a damaged macro) must not close the app
    static bool Wait(int ms, ref int gen, int me) {   // false once stopped
        var sw = Stopwatch.StartNew();
        while (sw.ElapsedMilliseconds < ms) { if (System.Threading.Volatile.Read(ref gen) != me) return false; System.Threading.Thread.Sleep((int)Math.Max(1, Math.Min(15, ms - sw.ElapsedMilliseconds))); }
        return System.Threading.Volatile.Read(ref gen) == me;
    }
    // auto clicker
    static int cg; static volatile bool clicking; public static bool Clicking { get { return clicking; } }
    public static void StartClicker(int b, double cps, int startMs) {
        int me = System.Threading.Interlocked.Increment(ref cg); clicking = true; double step = 1000.0 / Math.Max(1, Math.Min(100, cps));
        Run(() => {
            if (!Wait(startMs, ref cg, me)) return;
            var sw = Stopwatch.StartNew(); double next = 0;
            while (System.Threading.Volatile.Read(ref cg) == me) {
                Button(b, false); Button(b, true); next += step;
                int w = (int)(next - sw.Elapsed.TotalMilliseconds); if (w > 0) System.Threading.Thread.Sleep(w); else if (w < -500) next = sw.Elapsed.TotalMilliseconds;
            }
        });
    }
    public static void StopClicker() { System.Threading.Interlocked.Increment(ref cg); clicking = false; }
    // anti-AFK: every so often a tiny mouse move, a jump, or a step forward and back
    static int ag; static volatile bool afk; public static bool Afk { get { return afk; } } public static volatile int AfkCount;
    public static void StartAfk(int mode, int sec) {
        int me = System.Threading.Interlocked.Increment(ref ag); afk = true; AfkCount = 0;
        Run(() => {
            while (Wait(sec * 1000, ref ag, me)) {
                if (mode == 0) { Move(10, 0); System.Threading.Thread.Sleep(80); Move(-10, 0); }
                else if (mode == 1) Tap(0x20, 80);
                else { Tap(0x57, 250); System.Threading.Thread.Sleep(100); Tap(0x53, 250); }
                AfkCount++;
            }
        });
    }
    public static void StopAfk() { System.Threading.Interlocked.Increment(ref ag); afk = false; }
    // macros: "k,vk,scan,ext,up,delayMs" and "m,button,up,delayMs" joined by ';'
    static int pg; static volatile bool playing; public static bool Playing { get { return playing; } }
    public static void Play(string data, int repeats, double speed, int startMs) {
        int me = System.Threading.Interlocked.Increment(ref pg); playing = true; var steps = data.Split(';');
        Run(() => {
            var held = new Dictionary<string, string[]>();
            try {
                if (!Wait(startMs, ref pg, me)) return;
                for (int r = 0; repeats <= 0 || r < repeats; r++) {
                    foreach (var e in steps) {
                        var f = e.Split(','); if (f.Length < 4) continue;
                        if (!Wait((int)(int.Parse(f[f.Length - 1]) / speed), ref pg, me)) return;
                        bool up = f[0] == "k" ? f[4] == "1" : f[2] == "1"; string id = f[0] + f[1];
                        if (f[0] == "k") Key(int.Parse(f[1]), int.Parse(f[2]), f[3] == "1", up); else Button(int.Parse(f[1]), up);
                        if (up) held.Remove(id); else held[id] = f;
                    }
                    if (!Wait(30, ref pg, me)) return;
                }
            } finally {   // never leave a key or button stuck down
                foreach (var f in held.Values) { if (f[0] == "k") Key(int.Parse(f[1]), int.Parse(f[2]), f[3] == "1", true); else Button(int.Parse(f[1]), true); }
                if (System.Threading.Volatile.Read(ref pg) == me) playing = false;
            }
        });
    }
    public static void StopPlay() { System.Threading.Interlocked.Increment(ref pg); playing = false; }
    // recording (runs on the window's thread, which has the message loop low-level hooks need)
    delegate IntPtr HookProc(int code, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] static extern IntPtr SetWindowsHookEx(int id, HookProc p, IntPtr mod, uint tid);
    [DllImport("user32.dll")] static extern bool UnhookWindowsHookEx(IntPtr h);
    [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr h, int code, IntPtr w, IntPtr l);
    [DllImport("kernel32.dll")] static extern IntPtr GetModuleHandle(string n);
    static HookProc kp = KeyHook, mp = MouseHook; static IntPtr kh, mh;
    static List<string> rec = new List<string>(); static Stopwatch rsw = new Stopwatch(); static HashSet<string> recDown = new HashSet<string>();
    public static bool Recording { get { return kh != IntPtr.Zero; } }
    public static int RecCount { get { return rec.Count; } }
    static void Add(string id, string ev, bool up) {
        if (up ? !recDown.Remove(id) : !recDown.Add(id)) return;   // skips key repeat, and releases of keys held before recording began
        long t = rsw.ElapsedMilliseconds; rsw.Restart(); rec.Add(ev + "," + (up ? "1" : "0") + "," + (rec.Count == 0 ? 0 : t));
    }
    static IntPtr KeyHook(int code, IntPtr w, IntPtr l) {
        if (code >= 0) {
            int vk = Marshal.ReadInt32(l, 0), scan = Marshal.ReadInt32(l, 4), fl = Marshal.ReadInt32(l, 8), m = w.ToInt32();
            if ((fl & 0x10) == 0 && (m == 0x100 || m == 0x104 || m == 0x101 || m == 0x105)) Add("k" + vk, "k," + vk + "," + scan + "," + (fl & 1), m == 0x101 || m == 0x105);
        }
        return CallNextHookEx(kh, code, w, l);
    }
    static IntPtr MouseHook(int code, IntPtr w, IntPtr l) {
        if (code >= 0 && (Marshal.ReadInt32(l, 12) & 1) == 0) {
            int m = w.ToInt32(), b = m == 0x201 || m == 0x202 ? 0 : m == 0x204 || m == 0x205 ? 1 : m == 0x207 || m == 0x208 ? 2 : -1;
            if (b >= 0) Add("m" + b, "m," + b, m == 0x202 || m == 0x205 || m == 0x208);
        }
        return CallNextHookEx(mh, code, w, l);
    }
    public static void StartRecord() {
        StopRecord(false); rec.Clear(); recDown.Clear(); rsw.Restart();
        kh = SetWindowsHookEx(13, kp, GetModuleHandle(null), 0); mh = SetWindowsHookEx(14, mp, GetModuleHandle(null), 0);
    }
    public static string StopRecord(bool fromClick) {   // drops the Stop click (fromClick) and the stop hotkey's keys still held at the end
        if (kh != IntPtr.Zero) { UnhookWindowsHookEx(kh); UnhookWindowsHookEx(mh); kh = mh = IntPtr.Zero; }
        if (fromClick && rec.Count > 0 && rec[rec.Count - 1].StartsWith("m,0,1,")) { rec.RemoveAt(rec.Count - 1); if (rec.Count > 0 && rec[rec.Count - 1].StartsWith("m,0,0,")) rec.RemoveAt(rec.Count - 1); }
        while (rec.Count > 0) { var f = rec[rec.Count - 1].Split(','); if ((f[0] == "k" ? f[4] : f[2]) == "0") rec.RemoveAt(rec.Count - 1); else break; }
        return string.Join(";", rec);
    }
    public static void Test(string ev, bool up) { if (rec.Count == 0) rsw.Restart(); Add(ev.Substring(0, 1) + ev.Split(',')[1], ev, up); }   // self-test: feed recorded events
    public static void Clear() { rec.Clear(); recDown.Clear(); }
}
public static class Hotkeys {
    [DllImport("user32.dll")] static extern bool RegisterHotKey(IntPtr h, int id, uint mods, uint vk);
    [DllImport("user32.dll")] static extern bool UnregisterHotKey(IntPtr h, int id);
    public static event Action<int> Pressed;
    static IntPtr hwnd; static System.Windows.Interop.HwndSource src;
    static IntPtr Hook(IntPtr h, int msg, IntPtr w, IntPtr l, ref bool handled) { if (msg == 0x0312 && Pressed != null) { Pressed(w.ToInt32()); handled = true; } return IntPtr.Zero; }
    public static bool Add(System.Windows.Window win, int id, uint mods, uint vk) {
        hwnd = new System.Windows.Interop.WindowInteropHelper(win).EnsureHandle();
        if (src == null) { src = System.Windows.Interop.HwndSource.FromHwnd(hwnd); src.AddHook(Hook); }
        return RegisterHotKey(hwnd, id, mods | 0x4000, vk);   // NOREPEAT
    }
    public static void Remove(int id) { UnregisterHotKey(hwnd, id); }
}
// Discord Rich Presence over Discord's local pipe: frames of [op int32][length int32][utf-8 json]
public static class Discord {
    static volatile System.IO.Pipes.NamedPipeClientStream pipe;
    public static bool Connected { get { return pipe != null && pipe.IsConnected; } }
    static void Frame(int op, string json) {
        byte[] b = System.Text.Encoding.UTF8.GetBytes(json), f = new byte[8 + b.Length];
        BitConverter.GetBytes(op).CopyTo(f, 0); BitConverter.GetBytes(b.Length).CopyTo(f, 4); b.CopyTo(f, 8);
        pipe.Write(f, 0, f.Length); pipe.Flush();
    }
    static void Drain() {   // Discord answers every frame; read and drop the answers so the pipe never fills up
        var buf = new byte[4096];
        System.Threading.Tasks.Task.Run(() => { try { while (pipe != null && pipe.Read(buf, 0, buf.Length) > 0) { } } catch { } });
    }
    static volatile bool busy;
    public static void Start(string appId) {   // connects in the background (Connected turns true), so a closed Discord never freezes the window
        if (busy) return; busy = true; Close();
        System.Threading.Tasks.Task.Run(() => {
            for (int i = 0; i < 10 && pipe == null; i++) {
                try {
                    var p = new System.IO.Pipes.NamedPipeClientStream(".", "discord-ipc-" + i, System.IO.Pipes.PipeDirection.InOut, System.IO.Pipes.PipeOptions.Asynchronous);
                    p.Connect(300); pipe = p;
                    Frame(0, "{\"v\":1,\"client_id\":\"" + appId + "\"}"); Drain();
                } catch { Close(); }
            }
            busy = false;
        });
    }
    public static bool Send(string json) { try { if (!Connected) return false; Frame(1, json); return true; } catch { Close(); return false; } }
    public static void Close() { try { if (pipe != null) pipe.Dispose(); } catch { } pipe = null; }
}
// Live frame rate from PresentMon's CSV on stdout: per process, the frames of the last second (from their frame times,
// so output buffering cannot skew it)
public class FpsStream {
    Process p; readonly object l = new object();
    readonly Dictionary<int, Queue<double>> q = new Dictionary<int, Queue<double>>();
    readonly Dictionary<int, double> sum = new Dictionary<int, double>();
    readonly Dictionary<int, int> seen = new Dictionary<int, int>();
    public volatile string Error; public volatile bool Running;
    public bool Start(string exe, string session) {
        try {
            var psi = new ProcessStartInfo(exe, "--output_stdout --no_console_stats --stop_existing_session --session_name " + session + " --exclude dwm.exe");
            psi.UseShellExecute = false; psi.CreateNoWindow = true; psi.RedirectStandardOutput = true; psi.RedirectStandardError = true;
            p = Process.Start(psi); Running = true;
            p.ErrorDataReceived += (s, e) => { if (!string.IsNullOrEmpty(e.Data)) Error = e.Data; }; p.BeginErrorReadLine();
            var t = new System.Threading.Thread(Read); t.IsBackground = true; t.Start();
            return true;
        } catch (Exception e) { Error = e.Message; Running = false; return false; }
    }
    public void Feed(string header, IEnumerable<string> lines) {   // also used by the self-test
        var cols = header.Split(','); int pid = -1, ms = -1, busy = -1, wait = -1;
        for (int i = 0; i < cols.Length; i++) { var c = cols[i].Trim().ToLowerInvariant(); if (c == "processid") pid = i; else if (c == "msbetweenpresents") ms = i; else if (c == "mscpubusy") busy = i; else if (c == "mscpuwait") wait = i; }
        if (pid < 0 || (ms < 0 && (busy < 0 || wait < 0))) { Error = "Unexpected PresentMon output"; return; }
        int need = Math.Max(pid, Math.Max(ms, Math.Max(busy, wait)));
        foreach (var line in lines) {
            var f = line.Split(','); int id; double v, a, b;
            if (f.Length <= need || !int.TryParse(f[pid], out id)) continue;
            if (ms >= 0) { if (!double.TryParse(f[ms], NumberStyles.Float, CultureInfo.InvariantCulture, out v)) continue; }
            else { if (!double.TryParse(f[busy], NumberStyles.Float, CultureInfo.InvariantCulture, out a) || !double.TryParse(f[wait], NumberStyles.Float, CultureInfo.InvariantCulture, out b)) continue; v = a + b; }
            if (v <= 0 || v > 5000) continue;
            lock (l) {
                Queue<double> qq; if (!q.TryGetValue(id, out qq)) { q[id] = qq = new Queue<double>(); sum[id] = 0; }
                qq.Enqueue(v); sum[id] += v; seen[id] = Environment.TickCount;
                while (qq.Count > 1 && sum[id] - qq.Peek() >= 1000) sum[id] -= qq.Dequeue();
            }
        }
    }
    IEnumerable<string> Lines() { string s; while ((s = p.StandardOutput.ReadLine()) != null) yield return s; }
    void Read() {
        try { string h = p.StandardOutput.ReadLine(); if (h != null) Feed(h, Lines()); }
        catch (Exception e) { Error = e.Message; }
        Running = false;
    }
    // the process drawing the most frames in the last 2 s (not exclude): the game, when its frames come from another process than its window
    public int Busiest(int exclude) {
        lock (l) { int best = -1, n = 0; foreach (var kv in q) { if (kv.Key == exclude || Environment.TickCount - seen[kv.Key] > 2000) continue; if (kv.Value.Count > n) { n = kv.Value.Count; best = kv.Key; } } return best; }
    }
    public double Fps(int id) {   // -1: no frames from this process in the last 2 s
        lock (l) { Queue<double> qq; if (!q.TryGetValue(id, out qq) || qq.Count < 2 || Environment.TickCount - seen[id] > 2000) return -1; return qq.Count * 1000.0 / sum[id]; }
    }
    public void Stop() { try { if (p != null && !p.HasExited) p.Kill(); } catch { } Running = false; }
}
// Internet speed test against Cloudflare (speed.cloudflare.com, as its own web test does): time-boxed parallel streams,
// live Mbps for the gauge, and latency measured while the line is busy (bufferbloat: the lag spikes you get when someone downloads).
public class SpeedTest {
    const string Base = "https://speed.cloudflare.com";
    public volatile int Phase = -1;          // 0 latency, 1 download, 2 upload, 3 done
    public volatile string Error;
    public double Live, Down, Up, Ping, Jitter, LoadedDown, LoadedUp;
    public long Used;                        // bytes moved in total
    long bytes; volatile bool stop;
    readonly System.Collections.Generic.List<System.Net.HttpWebRequest> open = new System.Collections.Generic.List<System.Net.HttpWebRequest>();
    static SpeedTest() {
        System.Net.ServicePointManager.SecurityProtocol |= System.Net.SecurityProtocolType.Tls12;
        System.Net.ServicePointManager.DefaultConnectionLimit = 32; System.Net.ServicePointManager.Expect100Continue = false;
    }
    System.Net.HttpWebRequest Req(string url, string method) {
        var r = (System.Net.HttpWebRequest)System.Net.WebRequest.Create(url); r.Method = method; r.Timeout = 15000; r.ReadWriteTimeout = 15000;
        r.Referer = Base + "/"; r.UserAgent = "HypeTweaks"; return r;
    }
    // one small request; minus the server's own processing time (server-timing header) so it is network time only
    double Probe() {
        var sw = System.Diagnostics.Stopwatch.StartNew();
        using (var resp = Req(Base + "/__down?bytes=0", "GET").GetResponse()) {
            double ms = sw.Elapsed.TotalMilliseconds;
            foreach (System.Text.RegularExpressions.Match m in System.Text.RegularExpressions.Regex.Matches(resp.Headers["Server-Timing"] ?? "", @"dur=([\d.]+)")) {   // edge + worker time
                double srv; if (double.TryParse(m.Groups[1].Value, System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out srv)) ms -= srv; }
            return Math.Max(0.1, ms);
        }
    }
    static double Median(System.Collections.Generic.List<double> v) { if (v.Count == 0) return 0; v.Sort(); return v[v.Count / 2]; }
    void Worker(bool upload, DateTime end, long cap) {
        var buf = new byte[1 << 16]; if (upload) new Random().NextBytes(buf);
        while (!stop && DateTime.UtcNow < end && System.Threading.Interlocked.Read(ref bytes) < cap) {
            System.Net.HttpWebRequest r = null;
            try {
                if (upload) {
                    const int size = 8 << 20;
                    r = Req(Base + "/__up", "POST"); r.ContentLength = size; r.AllowWriteStreamBuffering = false; r.ContentType = "application/octet-stream";
                    lock (open) open.Add(r);
                    using (var st = r.GetRequestStream()) {
                        for (int sent = 0; sent < size; sent += buf.Length) {
                            if (stop || DateTime.UtcNow >= end) { r.Abort(); return; }
                            st.Write(buf, 0, buf.Length); System.Threading.Interlocked.Add(ref bytes, buf.Length);
                        }
                    }
                    r.GetResponse().Close();
                } else {
                    r = Req(Base + "/__down?bytes=" + (100 << 20), "GET"); lock (open) open.Add(r);
                    using (var resp = r.GetResponse()) using (var st = resp.GetResponseStream()) {
                        int n; while ((n = st.Read(buf, 0, buf.Length)) > 0) {
                            System.Threading.Interlocked.Add(ref bytes, n);
                            if (stop || DateTime.UtcNow >= end) { r.Abort(); return; }
                        }
                    }
                }
            } catch { if (stop || DateTime.UtcNow >= end) return; System.Threading.Thread.Sleep(200); }
            finally { if (r != null) lock (open) open.Remove(r); }
        }
    }
    // runs one direction for Secs; the first 1.5 s (TCP ramp-up) is not counted in the result
    double Measure(bool upload, double secs, long cap, out double loaded) {
        System.Threading.Interlocked.Exchange(ref bytes, 0); Live = 0;
        var start = DateTime.UtcNow; var end = start.AddSeconds(secs);
        var th = new System.Collections.Generic.List<System.Threading.Thread>();
        for (int i = 0; i < 6; i++) { var t = new System.Threading.Thread(() => Worker(upload, end, cap)) { IsBackground = true }; t.Start(); th.Add(t); }
        var lat = new System.Collections.Generic.List<double>();
        var pinger = new System.Threading.Thread(() => {
            System.Threading.Thread.Sleep(1500);
            while (!stop && DateTime.UtcNow < end) { try { var v = Probe(); lock (lat) lat.Add(v); } catch { } System.Threading.Thread.Sleep(300); }
        }) { IsBackground = true };
        pinger.Start();
        long atRamp = -1; DateTime rampT = start; var hist = new System.Collections.Generic.Queue<KeyValuePair<DateTime, long>>();
        while (DateTime.UtcNow < end && !stop && System.Threading.Interlocked.Read(ref bytes) < cap) {
            System.Threading.Thread.Sleep(100);
            var now = DateTime.UtcNow; long b = System.Threading.Interlocked.Read(ref bytes);
            hist.Enqueue(new KeyValuePair<DateTime, long>(now, b)); while (hist.Count > 1 && (now - hist.Peek().Key).TotalSeconds > 1.0) hist.Dequeue();
            var first = hist.Peek(); double dt = (now - first.Key).TotalSeconds;
            if (dt > 0.2) Live = (b - first.Value) * 8 / dt / 1e6;
            if (atRamp < 0 && (now - start).TotalSeconds >= 1.5) { atRamp = b; rampT = now; }
        }
        var stopT = DateTime.UtcNow; long total = System.Threading.Interlocked.Read(ref bytes);
        lock (open) foreach (var r in open.ToArray()) try { r.Abort(); } catch { }
        foreach (var t in th) t.Join(3000); pinger.Join(3000);
        Used += total;
        lock (lat) loaded = Median(lat);
        if (atRamp < 0) { atRamp = 0; rampT = start; }   // finished (cap) before the ramp mark: count it all
        double span = (stopT - rampT).TotalSeconds;
        return span > 0.2 ? (total - atRamp) * 8 / span / 1e6 : 0;
    }
    public void Run(double secs) {
        try {
            Phase = 0; var lat = new System.Collections.Generic.List<double>();
            for (int i = 0; i < 12 && !stop; i++) { var v = Probe(); if (i > 0) lat.Add(v); }   // the first one includes the TLS handshake
            double j = 0; for (int i = 1; i < lat.Count; i++) j += Math.Abs(lat[i] - lat[i - 1]);
            Jitter = lat.Count > 1 ? j / (lat.Count - 1) : 0; Ping = Median(new System.Collections.Generic.List<double>(lat));
            Phase = 1; Down = Measure(false, secs, 1L << 30, out LoadedDown);
            Phase = 2; Up = Measure(true, secs, 512L << 20, out LoadedUp);
        } catch (Exception e) { Error = e.GetBaseException().Message; }
        Live = 0; Phase = 3;
    }
    public void Run_8() { Run(8); }
    public void Cancel() { stop = true; lock (open) foreach (var r in open.ToArray()) try { r.Abort(); } catch { } }
}

// Windows Core Audio: the default playback device's name, mute and volume (for the Fixer's sound repair)
[ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] class MMDeviceEnumeratorCom { }
[Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDeviceEnumerator { int EnumAudioEndpoints(int flow, int mask, out IMMDeviceCollection devices); int GetDefaultAudioEndpoint(int flow, int role, out IMMDevice dev); int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice dev); }
[Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDeviceCollection { int GetCount(out uint n); int Item(uint i, out IMMDevice dev); }
[Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDevice { int Activate(ref Guid iid, int ctx, IntPtr p, [MarshalAs(UnmanagedType.IUnknown)] out object o); int OpenPropertyStore(int access, out IPropertyStore store); int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id); }
[Guid("886d8eeb-8cf2-4446-8d02-cdba1dbdcf99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IPropertyStore { int GetCount(out int c); int GetAt(int i, out PropKey k); int GetValue(ref PropKey k, out PropVar v); }
[StructLayout(LayoutKind.Sequential)] struct PropKey { public Guid Fmt; public int Pid; }
[StructLayout(LayoutKind.Explicit)] struct PropVar { [FieldOffset(0)] public short Vt; [FieldOffset(8)] public IntPtr P; [FieldOffset(16)] public long Pad; }   // 24 bytes on 64-bit
[Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioEndpointVolume {
    int RegisterControlChangeNotify(IntPtr n); int UnregisterControlChangeNotify(IntPtr n); int GetChannelCount(out int c);
    int SetMasterVolumeLevel(float db, ref Guid ctx); int SetMasterVolumeLevelScalar(float v, ref Guid ctx);
    int GetMasterVolumeLevel(out float db); int GetMasterVolumeLevelScalar(out float v);
    int SetChannelVolumeLevel(uint ch, float db, ref Guid ctx); int SetChannelVolumeLevelScalar(uint ch, float v, ref Guid ctx);
    int GetChannelVolumeLevel(uint ch, out float db); int GetChannelVolumeLevelScalar(uint ch, out float v);
    int SetMute([MarshalAs(UnmanagedType.Bool)] bool mute, ref Guid ctx); int GetMute([MarshalAs(UnmanagedType.Bool)] out bool mute);
}
// per-app volume (the mixer): the sessions of the default playback device
[Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioSessionManager2 { int GetAudioSessionControl(IntPtr g, int f, out IntPtr c); int GetSimpleAudioVolume(IntPtr g, int f, out IntPtr v); int GetSessionEnumerator(out IAudioSessionEnumerator e); }
[Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioSessionEnumerator { int GetCount(out int n); int GetSession(int i, out IAudioSessionControl2 s); }
[Guid("bfb7ff88-7239-4fc9-8fa2-07c950be9c6d"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioSessionControl2 {
    int GetState(out int s); int GetDisplayName([MarshalAs(UnmanagedType.LPWStr)] out string n); int SetDisplayName([MarshalAs(UnmanagedType.LPWStr)] string n, ref Guid g);
    int GetIconPath(out IntPtr p); int SetIconPath([MarshalAs(UnmanagedType.LPWStr)] string p, ref Guid g); int GetGroupingParam(out Guid g); int SetGroupingParam(ref Guid g, ref Guid c);
    int RegisterAudioSessionNotification(IntPtr n); int UnregisterAudioSessionNotification(IntPtr n);
    int GetSessionIdentifier(out IntPtr s); int GetSessionInstanceIdentifier(out IntPtr s); int GetProcessId(out uint pid); [PreserveSig] int IsSystemSoundsSession(); int SetDuckingPreference(bool o);
}
[Guid("87CE5498-68D6-44E5-9215-6DA47EF883D8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface ISimpleAudioVolume { int SetMasterVolume(float v, ref Guid g); int GetMasterVolume(out float v); int SetMute([MarshalAs(UnmanagedType.Bool)] bool m, ref Guid g); int GetMute([MarshalAs(UnmanagedType.Bool)] out bool m); }
// the app's own EQ: capture from one device, EQ + boost + limiter, play on another (WASAPI shared mode; Windows converts rate and channels for us)
[Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioClient {
    int Initialize(int share, int flags, long buf, long period, IntPtr fmt, IntPtr session); int GetBufferSize(out uint n); int GetStreamLatency(out long l); int GetCurrentPadding(out uint p);
    int IsFormatSupported(int share, IntPtr fmt, out IntPtr closest); int GetMixFormat(out IntPtr fmt); int GetDevicePeriod(out long d, out long m);
    int Start(); int Stop(); int Reset(); int SetEventHandle(IntPtr h); int GetService(ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object o);
}
[Guid("C8ADBD64-E71E-48a0-A4DE-185C395CD317"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioCaptureClient { int GetBuffer(out IntPtr d, out uint n, out uint flags, out ulong pos, out ulong qpc); int ReleaseBuffer(uint n); int GetNextPacketSize(out uint n); }
[Guid("F294ACFC-3146-4483-A7BF-ADDCA7C260E2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioRenderClient { int GetBuffer(uint n, out IntPtr d); int ReleaseBuffer(uint n, int flags); }
public class EqEngine {
    const int Rate = 48000, Ch = 2, Bands = 10;
    static readonly double[] Freq = { 31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000 };
    volatile double[] coef = new double[Bands * 5];   // per band b0 b1 b2 a1 a2 (a0 = 1); gain 0 = band skipped
    volatile bool[] on = new bool[Bands];
    readonly double[] st = new double[Bands * Ch * 4];   // x1 x2 y1 y2 per band and channel
    volatile float gain = 1;
    public volatile string Error; public long In, Out; public volatile bool Running;
    System.Threading.Thread t; volatile bool stop;
    // "id<TAB>name" for every working playback (flow 0) or recording (flow 1) device
    public static string[] Devices(int flow) {
        var r = new List<string>(); var en = (IMMDeviceEnumerator)new MMDeviceEnumeratorCom(); IMMDeviceCollection c; uint n;
        if (en.EnumAudioEndpoints(flow, 1, out c) != 0 || c.GetCount(out n) != 0) return r.ToArray();
        for (uint i = 0; i < n; i++) {
            IMMDevice d; string id; if (c.Item(i, out d) != 0 || d.GetId(out id) != 0) continue;
            string name = id; IPropertyStore ps;
            if (d.OpenPropertyStore(0, out ps) == 0) { var k = new PropKey { Fmt = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0"), Pid = 14 }; PropVar v; if (ps.GetValue(ref k, out v) == 0 && v.Vt == 31) name = Marshal.PtrToStringUni(v.P); }
            r.Add(id + "\t" + name);
        }
        return r.ToArray();
    }
    public void Set(double[] gains, double boostDb) {   // RBJ peaking filters, Q 1.4
        var c = new double[Bands * 5]; var o = new bool[Bands];
        for (int b = 0; b < Bands && b < gains.Length; b++) {
            if (gains[b] == 0) continue; o[b] = true;
            double A = Math.Pow(10, gains[b] / 40), w = 2 * Math.PI * Freq[b] / Rate, al = Math.Sin(w) / (2 * 1.4), cs = Math.Cos(w), a0 = 1 + al / A;
            c[b * 5] = (1 + al * A) / a0; c[b * 5 + 1] = -2 * cs / a0; c[b * 5 + 2] = (1 - al * A) / a0; c[b * 5 + 3] = -2 * cs / a0; c[b * 5 + 4] = (1 - al / A) / a0;
        }
        coef = c; on = o; gain = (float)Math.Pow(10, boostDb / 20);
    }
    public void Process(float[] buf, int samples) {   // interleaved stereo; the limiter bends anything over 0.8 so boost never clips
        var c = coef; var o = on; float g = gain;
        for (int i = 0; i < samples; i++) {
            int ch = i % Ch; double x = buf[i];
            for (int b = 0; b < Bands; b++) {
                if (!o[b]) continue; int s = (b * Ch + ch) * 4, k = b * 5;
                double y = c[k] * x + c[k + 1] * st[s] + c[k + 2] * st[s + 1] - c[k + 3] * st[s + 2] - c[k + 4] * st[s + 3];
                st[s + 1] = st[s]; st[s] = x; st[s + 3] = st[s + 2]; st[s + 2] = y; x = y;
            }
            x *= g; double a = Math.Abs(x);
            if (a > 0.8) x = Math.Sign(x) * (0.8 + 0.2 * Math.Tanh((a - 0.8) / 0.2));
            buf[i] = (float)x;
        }
    }
    static IAudioClient Client(IMMDeviceEnumerator en, string id) {
        IMMDevice d; if (en.GetDevice(id, out d) != 0) throw new Exception("That device is gone (unplugged or turned off).");
        var iid = typeof(IAudioClient).GUID; object o; Check(d.Activate(ref iid, 23, IntPtr.Zero, out o), "open the device"); return (IAudioClient)o;
    }
    static void Check(int hr, string what) { if (hr != 0) throw new Exception("Windows could not " + what + " (0x" + hr.ToString("X8") + ")."); }
    // loopback: capture what plays on a playback device instead of a recording device
    public bool Start(string inId, bool loopback, string outId) {
        Stop(); Error = null; In = Out = 0; stop = false;
        var ready = new System.Threading.ManualResetEvent(false);
        t = new System.Threading.Thread(() => Run(inId, loopback, outId, ready)); t.IsBackground = true; t.Priority = System.Threading.ThreadPriority.Highest;
        t.SetApartmentState(System.Threading.ApartmentState.MTA); t.Start();
        ready.WaitOne(5000); return Running;
    }
    void Run(string inId, bool loopback, string outId, System.Threading.ManualResetEvent ready) {
        IntPtr fmt = Marshal.AllocHGlobal(18); IAudioClient ci = null, co = null;
        try {
            Marshal.WriteInt16(fmt, 0, 3); Marshal.WriteInt16(fmt, 2, Ch); Marshal.WriteInt32(fmt, 4, Rate); Marshal.WriteInt32(fmt, 8, Rate * Ch * 4);
            Marshal.WriteInt16(fmt, 12, Ch * 4); Marshal.WriteInt16(fmt, 14, 32); Marshal.WriteInt16(fmt, 16, 0);   // 32-bit float stereo 48 kHz
            int conv = unchecked((int)0x88000000);   // AUTOCONVERTPCM | SRC_DEFAULT_QUALITY
            var en = (IMMDeviceEnumerator)new MMDeviceEnumeratorCom();
            ci = Client(en, inId); Check(ci.Initialize(0, conv | (loopback ? 0x00020000 : 0), 1000000, 0, fmt, IntPtr.Zero), "start recording from the input");
            co = Client(en, outId); Check(co.Initialize(0, conv, 400000, 0, fmt, IntPtr.Zero), "start playing on the output");
            object o; var g1 = typeof(IAudioCaptureClient).GUID; Check(ci.GetService(ref g1, out o), "read the input"); var cap = (IAudioCaptureClient)o;
            var g2 = typeof(IAudioRenderClient).GUID; Check(co.GetService(ref g2, out o), "write to the output"); var ren = (IAudioRenderClient)o;
            uint outBuf; co.GetBufferSize(out outBuf);
            var ring = new float[Rate * Ch]; int head = 0, count = 0; var tmp = new float[Rate * Ch];
            Check(ci.Start(), "start the input"); Check(co.Start(), "start the output"); Running = true; ready.Set();
            int keep = Rate * 30 / 1000;   // frames: more than this waiting = drop the oldest, so the delay never builds up
            while (!stop) {
                uint pk; Check(cap.GetNextPacketSize(out pk), "read the input");
                while (pk > 0) {
                    IntPtr d; uint n, fl; ulong a, b; Check(cap.GetBuffer(out d, out n, out fl, out a, out b), "read the input");
                    int ns = (int)Math.Min(n * Ch, (uint)tmp.Length);
                    if ((fl & 2) != 0) Array.Clear(tmp, 0, ns); else Marshal.Copy(d, tmp, 0, ns);
                    cap.ReleaseBuffer(n); In += n; Process(tmp, ns);
                    for (int i = 0; i < ns; i++) { ring[(head + count) % ring.Length] = tmp[i]; if (count < ring.Length) count++; else head = (head + 1) % ring.Length; }
                    cap.GetNextPacketSize(out pk);
                }
                while (count / Ch > keep * 2) { head = (head + Ch) % ring.Length; count -= Ch; }
                uint pad; Check(co.GetCurrentPadding(out pad), "write to the output");
                int frames = Math.Min((int)(outBuf - pad), Math.Max(0, keep - (int)pad)); frames = Math.Min(frames, count / Ch);
                if (frames > 0) {
                    IntPtr p; Check(ren.GetBuffer((uint)frames, out p), "write to the output");
                    int ns = frames * Ch; for (int i = 0; i < ns; i++) { tmp[i] = ring[head]; head = (head + 1) % ring.Length; } count -= ns;
                    Marshal.Copy(tmp, 0, p, ns); ren.ReleaseBuffer((uint)frames, 0); Out += frames;
                }
                System.Threading.Thread.Sleep(2);
            }
        } catch (Exception e) { Error = e.Message; }
        finally {
            Running = false; ready.Set();
            try { if (ci != null) ci.Stop(); } catch { } try { if (co != null) co.Stop(); } catch { }
            Marshal.FreeHGlobal(fmt);
        }
    }
    public void Stop() { stop = true; if (t != null) { t.Join(2000); t = null; } Running = false; }
}
public static class Audio {
    static IMMDevice DefDev() { IMMDevice dev; var en = (IMMDeviceEnumerator)new MMDeviceEnumeratorCom(); return en.GetDefaultAudioEndpoint(0, 1, out dev) == 0 ? dev : null; }   // eRender, eMultimedia
    static List<IAudioSessionControl2> All() {
        var r = new List<IAudioSessionControl2>(); var dev = DefDev(); if (dev == null) return r;
        var iid = typeof(IAudioSessionManager2).GUID; object o; if (dev.Activate(ref iid, 23, IntPtr.Zero, out o) != 0) return r;
        IAudioSessionEnumerator e; int n; if (((IAudioSessionManager2)o).GetSessionEnumerator(out e) != 0 || e.GetCount(out n) != 0) return r;
        for (int i = 0; i < n; i++) { IAudioSessionControl2 c; int st; if (e.GetSession(i, out c) == 0 && c != null && c.GetState(out st) == 0 && st != 2) r.Add(c); }   // 2 = expired
        return r;
    }
    // one line per live session: pid, volume 0..100, "1" if muted, "1" if Windows system sounds, display name (tab separated)
    public static string[] Sessions() {
        var r = new List<string>();
        foreach (var c in All()) {
            uint pid; float v; bool m; string name; c.GetProcessId(out pid); var sv = (ISimpleAudioVolume)c; sv.GetMasterVolume(out v); sv.GetMute(out m);
            try { c.GetDisplayName(out name); } catch { name = ""; }
            r.Add(pid + "\t" + (int)Math.Round(v * 100) + "\t" + (m ? "1" : "0") + "\t" + (c.IsSystemSoundsSession() == 0 ? "1" : "0") + "\t" + (name ?? ""));
        }
        return r.ToArray();
    }
    public static int SetApp(uint pid, int pct, int mute) {   // pct or mute -1 = leave as is; returns how many sessions changed
        int k = 0; var g = Guid.Empty;
        foreach (var c in All()) { uint p; c.GetProcessId(out p); if (p != pid) continue; var sv = (ISimpleAudioVolume)c;
            if (pct >= 0) sv.SetMasterVolume(Math.Max(0, Math.Min(100, pct)) / 100f, ref g); if (mute >= 0) sv.SetMute(mute == 1, ref g); k++; }
        return k;
    }
    static IAudioEndpointVolume Vol(out string name) {
        name = null; IMMDevice dev = DefDev();
        if (dev == null) return null;
        IPropertyStore ps;
        if (dev.OpenPropertyStore(0, out ps) == 0) {
            var k = new PropKey { Fmt = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0"), Pid = 14 }; PropVar v;   // PKEY_Device_FriendlyName
            if (ps.GetValue(ref k, out v) == 0 && v.Vt == 31) name = Marshal.PtrToStringUni(v.P);
        }
        var iid = typeof(IAudioEndpointVolume).GUID; object o;
        if (dev.Activate(ref iid, 23, IntPtr.Zero, out o) != 0) return null;
        return (IAudioEndpointVolume)o;
    }
    // {name, "1" if muted, volume 0..100}; null when there is no playback device at all
    public static string[] Default() {
        string name; var v = Vol(out name); if (v == null) return null;
        bool m; float f; v.GetMute(out m); v.GetMasterVolumeLevelScalar(out f);
        return new[] { name ?? "Unknown device", m ? "1" : "0", ((int)Math.Round(f * 100)).ToString() };
    }
    public static bool SetMute(bool mute) { string n; var v = Vol(out n); var g = Guid.Empty; return v != null && v.SetMute(mute, ref g) == 0; }
    public static bool SetVolume(int pct) { string n; var v = Vol(out n); var g = Guid.Empty; return v != null && v.SetMasterVolumeLevelScalar(Math.Max(0, Math.Min(100, pct)) / 100f, ref g) == 0; }
}

public class ProcRow : INotifyPropertyChanged {
    public event PropertyChangedEventHandler PropertyChanged;
    void On(string n) { var h = PropertyChanged; if (h != null) h(this, new PropertyChangedEventArgs(n)); }
    public int Id { get; set; }
    public string Name { get; set; }
    double cpu; long mem;
    public double Cpu { get { return cpu; } set { if (cpu != value) { cpu = value; On("Cpu"); On("CpuText"); } } }
    public long Mem { get { return mem; } set { if (mem != value) { mem = value; On("Mem"); On("MemText"); On("MemPct"); } } }
    public static double TotalMem = 1;   // set from PowerShell: the bars show each process's share of all RAM
    public double MemPct { get { return mem * 100.0 / TotalMem; } }
    public string Initial { get { return string.IsNullOrEmpty(Name) ? "?" : Name.Substring(0, 1).ToUpperInvariant(); } }
    public string CpuText { get { return cpu.ToString("0.0") + " %"; } }
    public string MemText { get { return (mem / 1048576.0).ToString("N0") + " MB"; } }
    internal TimeSpan LastCpu; internal bool Seen;
}
public class TaskList {
    public ObservableCollection<ProcRow> Rows { get; private set; }
    public ICollectionView View { get; private set; }
    string filter = "";
    readonly Dictionary<int, ProcRow> byId = new Dictionary<int, ProcRow>();
    readonly Stopwatch sw = Stopwatch.StartNew();
    public TaskList() {
        Rows = new ObservableCollection<ProcRow>();
        View = CollectionViewSource.GetDefaultView(Rows);
        View.Filter = o => filter.Length == 0 || ((ProcRow)o).Name.IndexOf(filter, StringComparison.OrdinalIgnoreCase) >= 0 || ((ProcRow)o).Id.ToString() == filter;
        SortBy("Cpu");
    }
    public void SortBy(string prop) {
        View.SortDescriptions.Clear();
        View.SortDescriptions.Add(new SortDescription(prop, prop == "Name" ? ListSortDirection.Ascending : ListSortDirection.Descending));
        var live = View as ICollectionViewLiveShaping;
        if (live != null && live.CanChangeLiveSorting) { live.LiveSortingProperties.Clear(); live.LiveSortingProperties.Add(prop); live.IsLiveSorting = true; }
    }
    public void SetFilter(string f) { filter = (f ?? "").Trim(); View.Refresh(); }
    // CPU % = processor time used since the last refresh, as a share of all cores (like Task Manager)
    public void Refresh() {
        double ms = sw.Elapsed.TotalMilliseconds; sw.Restart(); int cores = Environment.ProcessorCount;
        foreach (var r in Rows) r.Seen = false;
        foreach (var p in Process.GetProcesses()) {
            using (p) {
                if (p.Id == 0) continue;
                ProcRow r; bool isNew = !byId.TryGetValue(p.Id, out r);
                if (!isNew && r.Name != p.ProcessName) { Rows.Remove(r); isNew = true; }   // PID reused by a new process
                if (isNew) r = new ProcRow { Id = p.Id, Name = p.ProcessName };
                TimeSpan t = TimeSpan.Zero; try { t = p.TotalProcessorTime; } catch { }
                if (!isNew && ms > 0 && t >= r.LastCpu) r.Cpu = Math.Round(Math.Min(100, (t - r.LastCpu).TotalMilliseconds / ms / cores * 100), 1);
                r.LastCpu = t; try { r.Mem = p.WorkingSet64; } catch { }
                r.Seen = true;
                if (isNew) { byId[p.Id] = r; Rows.Add(r); }
            }
        }
        for (int i = Rows.Count - 1; i >= 0; i--) if (!Rows[i].Seen) { byId.Remove(Rows[i].Id); Rows.RemoveAt(i); }
    }
}
}
'@

# Console tools run without a window: the .exe has no console, so each call would otherwise flash one.
function Invoke-Hidden([string]$Exe, [object[]]$ArgList) {
    $psi = New-Object Diagnostics.ProcessStartInfo $Exe
    $psi.Arguments = ($ArgList | ForEach-Object { if ("$_" -match '\s') { "`"$_`"" } else { "$_" } }) -join ' '
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    $err = $p.StandardError.ReadToEndAsync(); $out = $p.StandardOutput.ReadToEnd(); $p.WaitForExit(); [void]$err.Result
    $global:LASTEXITCODE = $p.ExitCode
    $out -split "`r?`n" | Where-Object { $_ }
}
function powercfg { Invoke-Hidden 'powercfg.exe' $args }
function netsh    { Invoke-Hidden 'netsh.exe' $args }
function ipconfig { Invoke-Hidden 'ipconfig.exe' $args }

# carry over backups made while the app was still called VoltTune
$OldBackup = Join-Path $env:ProgramData 'VoltTune\backup.json'
if (-not $SelfTest -and -not (Test-Path $BackupFile) -and (Test-Path $OldBackup)) {
    New-Item $DataDir -ItemType Directory -Force | Out-Null; Copy-Item $OldBackup $BackupFile
}

# ---------------------------------------------------------------- license key (made by HypeKeygen, which holds the private key)
$LicensePublicKey = 'RUNTMSAAAAArU7t4bcIZFGAgov37YNXrY/Of6KgXOiEpf2MkpUR7MpKqfMoPMayFNvbLCISUgDEFe11yjZ5ipmcXL/RP0shp'
$LicenseFile      = Join-Path $DataDir 'license.key'
$UserFile         = Join-Path $DataDir 'username.txt'   # the name typed at login (e.g. Discord); the key owner sees it in the keygen
$AppUser          = if (Test-Path $UserFile) { "$(Get-Content $UserFile -Raw)".Trim() } else { '' }
$LicenseEc        = New-Object Security.Cryptography.ECDsaCng ([Security.Cryptography.CngKey]::Import([Convert]::FromBase64String($LicensePublicKey), [Security.Cryptography.CngKeyBlobFormat]::EccPublicBlob))
# Key types, in key-byte order (1..4): color, icon, length shown to the user, exact length (expiry minus this = when the key was made)
$Tiers = [ordered]@{
    Day      = '#4FD1C5', 'E8BF', '24 hours', [TimeSpan]::FromDays(1)
    Week     = '#7C9CFF', 'E8C0', '7 days',   [TimeSpan]::FromDays(7)
    Month    = '#B388FF', 'E787', '30 days',  [TimeSpan]::FromDays(30)
    Lifetime = '#FFC94D', 'E735', 'Forever',  [TimeSpan]::Zero
    Year     = '#FF8A5C', 'E81C', '365 days', [TimeSpan]::FromDays(365)   # added last: the order is the old keys' type byte
}
$TierOrder = 'Day', 'Week', 'Month', 'Year', 'Lifetime'   # how the tiles are shown

# Changes made in the keygen after keys went out (time added/removed, revoked, paused) come as a signed file from a GitHub gist.
$PolicyGist = '9d04423a816eee4ab469128c51e06758'   # secret gist the keygen publishes to; empty = no online changes
$PolicyFile = Join-Path $DataDir 'policy.json'
function Read-Policy([string]$Text) {   # the policy's data, or $null if missing or not signed by the keygen
    try { $o = $Text | ConvertFrom-Json; if ($LicenseEc.VerifyData([Text.Encoding]::UTF8.GetBytes($o.data), [Convert]::FromBase64String($o.sig))) { $o.data | ConvertFrom-Json } } catch { $null }
}
# A key's real end (unix s) after the policy, or -1 if revoked. Changes count only while the key existed; pauses freeze its clock.
# Same function, same tests, in HypeKeygen.ps1: change both together.
function Get-KeyEnd([long]$Created, [long]$End, [string]$Id, $P, [long]$Now) {
    $k = $P.adj.$Id
    if ($k.revoked) { return -1 }
    $End += [long]$k.add
    $pause = $null
    foreach ($e in @($P.events)) {
        switch ($e.kind) {
            'all'    { if ($e.t -ge $Created -and $e.t -le $End) { $End += $e.secs } }
            'pause'  { if ($e.t -le $End) { $pause = [math]::Max($e.t, $Created) } }
            'resume' { if ($null -ne $pause) { $End += [math]::Max(0, $e.t - $pause); $pause = $null } }
        }
    }
    if ($null -ne $pause) { $End += [math]::Max(0, $Now - $pause) }
    $End
}
$Policy = if (Test-Path $PolicyFile) { Read-Policy (Get-Content $PolicyFile -Raw) }
# downloads the newest policy; the API can be rate-limited (60 an hour per IP), so the plain gist link is the backup
function Update-Policy {
    if (-not $PolicyGist) { return }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $txt = try { (Invoke-RestMethod "https://api.github.com/gists/$PolicyGist" -TimeoutSec 6 -Headers @{ 'User-Agent' = 'HypeTweaks' }).files.'hypetweaks-licenses.json'.content } catch { $null }
    if (-not $txt) { $txt = try { (New-Object Net.WebClient).DownloadString("https://gist.githubusercontent.com/stayhypedordie/$PolicyGist/raw/hypetweaks-licenses.json?t=$([DateTime]::UtcNow.Ticks)") } catch { $null } }
    $new = Read-Policy $txt
    if ($new -and $new.serial -ge [int]$Policy.serial) { $script:Policy = $new; try { New-Item $DataDir -ItemType Directory -Force | Out-Null; Set-Content $PolicyFile $txt } catch { } }
}
# with a saved copy the newest one is fetched right after the window opens (Update-LicenseOnline), so startup never waits on GitHub
if (-not $SelfTest -and -not $ScreenshotDir -and -not $Policy) { Update-Policy; $PolicyFresh = $true }   # offline: keep using the last policy we saw

function Get-Sha256Hex([string]$Text) { -join ([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)) | ForEach-Object { $_.ToString('x2') }) }
# The one spelling of a key that is saved, hashed and sent: "hypetweaks-" + 24 digits (dashes and spaces dropped), or an old "HT-..." key. $null if neither.
function ConvertTo-LicenseText([string]$Key) {
    $k = "$Key" -replace '\s'
    if ($k -match '^(?i)hypetweaks-?([\d-]+)$') { $d = $Matches[1] -replace '-'; if ($d.Length -eq 24) { return "hypetweaks-$d" }; return $null }
    if ($k -cmatch '^HT-[A-Za-z0-9_\-]{90,100}={0,2}$') { return $k }
    $null
}
function Format-LicenseKey([string]$Canon) { if ($Canon -match '^hypetweaks-(\d{6})(\d{6})(\d{6})(\d{6})$') { "hypetweaks-$($Matches[1])-$($Matches[2])-$($Matches[3])-$($Matches[4])" } else { $Canon } }

# New keys are 24 random digits: the keygen lists each one in the signed policy as {h: first 32 hex of its sha256, type, made, end}.
# Old keys: "HT-" + base64url(type [1] + expiry unix seconds [4] + nonce [4] + ECDSA P-256 signature [64]).
# Returns @{ Type; Expires (UTC, after policy; MaxValue lifetime, MinValue revoked); Revoked; Id; Canon; LockHash }, or $null if forged/garbled/unknown.
function Test-LicenseKey([string]$Key) {
    try {
        $canon = ConvertTo-LicenseText $Key; if (-not $canon) { return $null }
        $lockHash = Get-Sha256Hex $canon
        if ($canon.StartsWith('hypetweaks-')) {
            $id = $lockHash.Substring(0, 12); $e = $Policy.keys.$id
            if (-not $e -or $e.h -ne $lockHash.Substring(0, 32) -or -not $Tiers.Contains([string]$e.type)) { return $null }
            $type = [string]$e.type; $created = [long]$e.made; $base = [long]$e.end
        } else {
            [byte[]]$b = [Convert]::FromBase64String($canon.Substring(3).Replace('-', '+').Replace('_', '/'))
            if ($b.Length -ne 73 -or $b[0] -lt 1 -or $b[0] -gt $Tiers.Count) { return $null }
            if (-not $LicenseEc.VerifyData($b, 0, 9, [byte[]]$b[9..72])) { return $null }
            $type = @($Tiers.Keys)[$b[0] - 1]
            $id = -join ([Security.Cryptography.SHA256]::Create().ComputeHash($b)[0..5] | ForEach-Object { $_.ToString('x2') })
            $base = [long][BitConverter]::ToUInt32($b, 1); $created = $base - $Tiers[$type][3].TotalSeconds
        }
        $end = if ($type -eq 'Lifetime') { if ($Policy.adj.$id.revoked) { -1 } else { [long]::MaxValue } }
               else { Get-KeyEnd $created $base $id $Policy ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) }
        @{ Type = $type; Id = $id; Revoked = $end -lt 0; Canon = $canon; LockHash = $lockHash
           Expires = $(if ($end -lt 0) { [DateTime]::MinValue } elseif ($end -eq [long]::MaxValue) { [DateTime]::MaxValue } else { [DateTimeOffset]::FromUnixTimeSeconds($end).UtcDateTime }) }
    } catch { $null }
}
# ---------------------------------------------------------------- PC lock: a key works on the first PC that activates it, and nowhere else
# The lock server (HypeLockServer, a Cloudflare worker) remembers each key's PC and signs its replies; the app trusts only signed replies.
$LockUrl       = 'https://hypetweaks-license.ype-ock-erver.workers.dev'
$LockOn        = $LockUrl -notmatch 'REPLACE'   # the PC lock stays off until the lock server is live, so no one is locked out
$LockPublicKey = 'RUNTMSAAAABQKOyDSm7sU/hfZ/6xFf1XeXldVACgXV9yNKJZzg8Y8G81UNKtdEBwEZq+1cvRU35ZBW1b5/h+5MJvCDxHG74T'
$LockEc        = New-Object Security.Cryptography.ECDsaCng ([Security.Cryptography.CngKey]::Import([Convert]::FromBase64String($LockPublicKey), [Security.Cryptography.CngKeyBlobFormat]::EccPublicBlob))
$LockFile      = Join-Path $DataDir 'lock.json'   # last signed "ok" for this key and PC: lets the app start offline for 14 days
$LockMessages  = @{
    taken   = 'This key is already in use on another PC. Each key works on one PC only. If you changed PCs, ask the seller to move your key.'
    unknown = 'This key is not activated on the server yet. Ask the seller to check it.'
    offline = 'Could not reach the activation server. Connect to the internet and try again (needed once per PC, then every 2 weeks).'
}
# 16 hex chars from hardware that survives a Windows reinstall (board UUID and serial, CPU id); MachineGuid fills in for blank values.
function Get-PcId {
    if ($script:PcId) { return $script:PcId }
    $junk = '^(|0+|F+|None|Default string|To be filled by O\.E\.M\.|System Serial Number|Not Applicable|Not Specified|[0-]+|[F-]+)$'
    $parts = @((Get-CimInstance Win32_ComputerSystemProduct -ErrorAction SilentlyContinue).UUID, (Get-CimInstance Win32_BaseBoard -ErrorAction SilentlyContinue).SerialNumber,
               @(Get-CimInstance Win32_Processor -Property ProcessorId -ErrorAction SilentlyContinue)[0].ProcessorId) | ForEach-Object { "$_".Trim() } | Where-Object { $_ -notmatch $junk }
    if (@($parts).Count -lt 2) { $parts = @($parts) + (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Cryptography' -ErrorAction SilentlyContinue).MachineGuid }
    $script:PcId = (Get-Sha256Hex ('hypetweaks-pc|' + ($parts -join '|'))).Substring(0, 16).ToUpper()
    $script:PcId
}
function Format-PcId([string]$Id) { $Id -replace '(.{4})(?!$)', '$1-' }
# The server's reply, if it is signed by the lock server and about this key on this PC; otherwise $null.
function Read-LockReply([string]$Json, [string]$Hash) {
    try {
        $r = $Json | ConvertFrom-Json -ErrorAction Stop
        if ($r.h -ne $Hash -or $r.pc -ne (Get-PcId) -or $r.status -notin 'ok', 'taken', 'unknown') { return $null }
        if (-not $LockEc.VerifyData([Text.Encoding]::UTF8.GetBytes("$($r.h)|$($r.pc)|$($r.status)|$([long]$r.t)"), [Convert]::FromBase64String($r.sig))) { return $null }
        $r
    } catch { $null }
}
$LockWork = {   # runs anywhere (also off the UI thread): the raw reply, or '' when offline
    param($o)
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $w = New-Object Net.WebClient; $w.Headers['Content-Type'] = 'application/json'; $w.Encoding = [Text.Encoding]::UTF8
        $os = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
        $win = "$($os.ProductName) $($os.DisplayVersion)" -replace 'Windows 10', $(if ([int]$os.CurrentBuildNumber -ge 22000) { 'Windows 11' } else { 'Windows 10' })   # Windows 11 still says 10 here
        # who uses the key, for the key owner's keygen: computer name, Windows user, app and Windows version
        $w.UploadString("$($o.Url)/activate", (@{ key = $o.Key; pc = $o.Pc; name = $env:COMPUTERNAME; user = $env:USERNAME; discord = "$($o.Who)"; ver = "$($o.Ver)"; os = $win.Trim() } | ConvertTo-Json -Compress))
    } catch { '' }
}
# Keeps a verified reply ('ok' is saved as proof, anything else drops the proof). Returns 'ok', 'taken', 'unknown' or 'offline'.
function Save-LockReply([string]$Raw, $Lic) {
    $r = Read-LockReply $Raw $Lic.LockHash
    if (-not $r) { return 'offline' }
    if ($r.status -eq 'ok') { New-Item $DataDir -ItemType Directory -Force | Out-Null; Set-Content $LockFile $Raw } else { Remove-Item $LockFile -ErrorAction SilentlyContinue }
    $script:LockState = $r.status
    $r.status
}
function Invoke-LockCheck($Lic) { if (-not $LockOn) { $script:LockState = 'ok'; return 'ok' }; Save-LockReply (& $LockWork @{ Url = $LockUrl; Key = $Lic.Canon; Pc = Get-PcId; Ver = $AppVersion; Who = $AppUser }) $Lic }   # blocks up to ~10 s
function Test-LockProof($Lic) {   # a saved signed "ok" for this key on this PC, from the last 14 days
    if (-not $LockOn) { return [bool]$Lic }
    if (-not $Lic -or -not (Test-Path $LockFile)) { return $false }
    $r = Read-LockReply (Get-Content $LockFile -Raw) $Lic.LockHash
    [bool]($r -and $r.status -eq 'ok' -and ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [long]$r.t) -lt 14 * 86400)
}
# Why the app may not run right now ($null = it may)
function Get-LicenseProblem {
    if (-not $License) { return $(if (Test-Path $LicenseFile) { 'Your saved key is not valid. Enter a new key.' } else { "Enter your Discord username and license key to unlock $AppName." }) }
    if ($License.Revoked) { return 'Your key has been revoked. Enter a new key.' }
    if ($License.Expires -lt [DateTime]::UtcNow) { return "Your $($License.Type.ToLower()) key expired on $($License.Expires.ToLocalTime().ToString('f')). Enter a new key to keep using $AppName." }
    if ($script:LockState -in 'taken', 'unknown') { return $LockMessages[$script:LockState] }
    $null
}
function Format-TimeLeft([TimeSpan]$t) {
    if ($t.TotalDays -ge 1) { '{0}d {1}h {2}m' -f $t.Days, $t.Hours, $t.Minutes } elseif ($t.TotalHours -ge 1) { '{0}h {1}m' -f $t.Hours, $t.Minutes } else { '{0}m {1}s' -f $t.Minutes, $t.Seconds }
}

# ---------------------------------------------------------------- registry + backup engine
function Get-RegValue($Path, $Name) {
    $k = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if (-not $k) { return $null }
    $v = $k.GetValue($Name, $null, 'DoNotExpandEnvironmentNames')
    if ($null -eq $v) { return $null }
    [pscustomobject]@{ Value = $v; Kind = $k.GetValueKind($Name).ToString() }
}
function Set-RegValue($Path, $Name, $Value, $Kind) {
    if (-not (Test-Path -LiteralPath $Path)) { New-Item -Path $Path -Force -ErrorAction Stop | Out-Null }
    New-ItemProperty -LiteralPath $Path -Name $Name -Value $Value -PropertyType $Kind -Force -ErrorAction Stop | Out-Null
}
function Read-Backup {
    $h = @{}
    if (Test-Path $BackupFile) {
        $o = Get-Content $BackupFile -Raw | ConvertFrom-Json
        if ($o) { foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = @($p.Value) } }
    }
    $h
}
function Save-Backup($h) {
    if (-not (Test-Path $DataDir)) { New-Item $DataDir -ItemType Directory -Force | Out-Null }
    ConvertTo-Json $h -Depth 6 | Set-Content $BackupFile -Encoding UTF8
}
function Reg($Path, $Name, $Value, $Kind = 'DWord') { [pscustomobject]@{ Path = $Path; Name = $Name; Value = $Value; Kind = $Kind } }

function Test-Tweak($t) {
    try {
        if ($t.Check) { return [bool](& $t.Check $t) }
        if (-not $t.Regs) { return $false }
        foreach ($r in $t.Regs) {
            $c = Get-RegValue $r.Path $r.Name
            if (-not $c -or "$($c.Value)" -ne "$($r.Value)") { return $false }
        }
        $true
    } catch { $false }
}
function Invoke-Tweak($t) {
    $b = Read-Backup
    if ($t.Apply) {
        $saved = & $t.Apply $t
        if (-not $b.ContainsKey($t.Id)) { $b[$t.Id] = @([pscustomobject]@{ Custom = $saved }) }
    } else {
        if (-not @($t.Regs).Count) { throw "Nothing to change on this PC$(if ($t.Empty) { ": $($t.Empty)" })." }
        $entries = foreach ($r in $t.Regs) {
            $c = Get-RegValue $r.Path $r.Name
            [pscustomobject]@{ Path = $r.Path; Name = $r.Name; Existed = [bool]$c; Value = $(if ($c) { $c.Value }); Kind = $(if ($c) { $c.Kind }) }
        }
        # keep the first backup: it holds the true original values
        if (-not $b.ContainsKey($t.Id)) { $b[$t.Id] = @($entries) }
        foreach ($r in $t.Regs) { Set-RegValue $r.Path $r.Name $r.Value $r.Kind }
    }
    Save-Backup $b
    if ($t.After) { & $t.After $t }
    Add-History $t.Id $t.Title 'Applied'
}
function Undo-Tweak($t) {
    $b = Read-Backup
    if (-not $b.ContainsKey($t.Id)) { throw "No backup for '$($t.Title)' (it was changed outside $AppName)." }
    foreach ($e in $b[$t.Id]) {
        if ($t.Revert)     { & $t.Revert $e.Custom $t }
        elseif ($e.Existed) { Set-RegValue $e.Path $e.Name $e.Value $e.Kind }
        else               { Remove-ItemProperty -LiteralPath $e.Path -Name $e.Name -ErrorAction SilentlyContinue }
    }
    $b.Remove($t.Id); Save-Backup $b
    if ($t.After) { & $t.After $t }
    Add-History $t.Id $t.Title 'Undone'
}
function Sync-Service($Name) {
    $s = (Get-RegValue "HKLM:\SYSTEM\CurrentControlSet\Services\$Name" 'Start').Value
    if ($s -eq 4) { Stop-Service $Name -Force -ErrorAction SilentlyContinue }
    elseif ($s -eq 2) { Start-Service $Name -ErrorAction SilentlyContinue }
}
# power-plan settings (applied to the active plan, plugged-in value)
function Get-PowerSetting($Sub, $Setting) {
    $m = [regex]::Matches((powercfg /qh scheme_current $Sub $Setting | Out-String), '0x([0-9a-fA-F]{8})\s*$', 'Multiline')   # /qh: also lists hidden settings
    if ($m.Count -ge 2) { [Convert]::ToInt32($m[$m.Count - 2].Groups[1].Value, 16) }   # last two hex lines are AC, DC
}
function Set-PowerSetting($Sub, $Setting, $Value) {
    powercfg /setacvalueindex scheme_current $Sub $Setting $Value | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'This power setting is not available on this PC.' }
    powercfg /setactive scheme_current | Out-Null
}
function New-PowerTweak([hashtable]$T, $Sub, $Setting, $Value) {
    $T.Power  = @($Sub, $Setting, $Value)
    $T.Check  = { param($t) (Get-PowerSetting $t.Power[0] $t.Power[1]) -eq $t.Power[2] }
    $T.Apply  = { param($t)
        $prev = Get-PowerSetting $t.Power[0] $t.Power[1]
        if ($null -eq $prev) { throw 'This power setting is not available on this PC.' }
        Set-PowerSetting $t.Power[0] $t.Power[1] $t.Power[2]; $prev }
    $T.Revert = { param($prev, $t) Set-PowerSetting $t.Power[0] $t.Power[1] $prev }
    $T
}

# TCP settings read with the NetTCPIP cmdlets (same in every language) and set with netsh; the backup holds the old value
function New-TcpTweak([hashtable]$T, [scriptblock]$Get, [string]$Want, [string]$Netsh) {
    $T.Tcp = @($Get, $Want, $Netsh)
    $T.Check  = { param($t) "$(& $t.Tcp[0])" -eq $t.Tcp[1] }
    $T.Apply  = { param($t)
        $prev = "$(& $t.Tcp[0])"; if (-not $prev) { throw 'This setting is not available on this PC.' }
        $a = ($t.Tcp[2] -f $t.Tcp[1]) -split ' '; $o = netsh @a; if ($LASTEXITCODE) { throw "netsh refused it: $o" }
        $prev }
    $T.Revert = { param($prev, $t)   # values netsh does not take (Allowed, Custom...) are the Windows default
        if ($prev -notin 'Disabled', 'Enabled', 'Normal', 'HighlyRestricted', 'Restricted', 'Experimental') { $prev = 'default' }
        $a = ($t.Tcp[2] -f $prev) -split ' '; $o = netsh @a; if ($LASTEXITCODE) { throw "netsh refused it: $o" } }
    $T
}
function New-SvcTweak([string]$Id, [string[]]$Svc, [string]$Title, [string]$Desc, [bool]$Rec, [string]$Level) {   # services missing on this PC are left out
    $have = @($Svc | Where-Object { Test-Path "$SVC\$_" })
    $t = @{ Id = $Id; Cat = 'Svc'; Rec = $Rec; Title = $Title; Desc = $Desc; Svcs = $have; Empty = 'this service is not on this PC'
            Regs = @($have | ForEach-Object { Reg "$SVC\$_" 'Start' 4 }); After = { param($t) foreach ($x in $t.Svcs) { Sync-Service $x } } }
    if ($Level) { $t.Level = $Level }
    $t
}
$FkKey = 'HKCU:\Control Panel\Accessibility\Keyboard Response'
function Get-FkFlags { $v = "$((Get-RegValue $FkKey 'Flags').Value)"; if ($v -match '^\d+$') { [int]$v } else { 126 } }   # missing = Windows default (shortcut on)
function Get-TeleTaskOn {   # Enabled of each telemetry task that exists; same list as Get-TeleTasks, without loading the ScheduledTasks module
    $s = New-Object -ComObject Schedule.Service; $s.Connect()
    foreach ($x in $TeleTaskList) { try { $s.GetFolder($x[0].TrimEnd('\')).GetTask($x[1]).Enabled } catch { } }
}
function Get-TeleTasks {
    foreach ($x in $TeleTaskList) {
        Get-ScheduledTask -TaskPath $x[0] -TaskName $x[1] -ErrorAction SilentlyContinue
    }
}
$TeleTaskList = @(@('\Microsoft\Windows\Application Experience\', 'Microsoft Compatibility Appraiser'), @('\Microsoft\Windows\Application Experience\', 'ProgramDataUpdater'),
                    @('\Microsoft\Windows\Customer Experience Improvement Program\', 'Consolidator'), @('\Microsoft\Windows\Customer Experience Improvement Program\', 'UsbCeip'),
                    @('\Microsoft\Windows\Autochk\', 'Proxy'), @('\Microsoft\Windows\DiskDiagnostic\', 'Microsoft-Windows-DiskDiagnosticDataCollector'),
                    @('\Microsoft\Windows\Feedback\Siuf\', 'DmClient'), @('\Microsoft\Windows\Feedback\Siuf\', 'DmClientOnScenarioDownload'))

# ---------------------------------------------------------------- tweak catalogue
$IsLaptop = [bool](Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)
$MM   = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
$GCS  = 'HKCU:\System\GameConfigStore'
$CDM  = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
$SVC  = 'HKLM:\SYSTEM\CurrentControlSet\Services'
$HiPerfGuid = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
$GuidRx = '[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}'

$ifRoot = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces'
$NagleRegs = foreach ($k in (Get-ChildItem $ifRoot -ErrorAction SilentlyContinue)) {
    $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
    if (($p.DhcpIPAddress -and $p.DhcpIPAddress -ne '0.0.0.0') -or ($p.IPAddress -and $p.IPAddress[0])) {
        Reg "$ifRoot\$($k.PSChildName)" 'TcpAckFrequency' 1
        Reg "$ifRoot\$($k.PSChildName)" 'TCPNoDelay' 1
    }
}

$SyncMouse = {
    $m = 'HKCU:\Control Panel\Mouse'
    $v = [int[]]@([int](Get-RegValue $m 'MouseThreshold1').Value, [int](Get-RegValue $m 'MouseThreshold2').Value, [int](Get-RegValue $m 'MouseSpeed').Value)
    [void][HT.Native]::SystemParametersInfo(0x4, 0, $v, 3)   # SPI_SETMOUSE: applies live, no sign-out
}
$SyncKeyboard = {
    $k = 'HKCU:\Control Panel\Keyboard'
    [void][HT.Native]::SystemParametersInfo(0x17, [uint32](Get-RegValue $k 'KeyboardDelay').Value, $null, 3)
    [void][HT.Native]::SystemParametersInfo(0x0B, [uint32](Get-RegValue $k 'KeyboardSpeed').Value, $null, 3)
}

# Network adapter "Advanced" driver settings, matched by the label the driver shows (names differ per brand).
# Rules: @(label regex, wanted-option regex). Medium 14 = Ethernet, 9 = Wi-Fi. The backup holds each adapter's old option.
function Get-NicMatches($t) {
    $c = $script:NicCache   # set only while the cards are first built: one adapter read instead of one per tweak
    $nics = if ($c) { if (-not $c.ContainsKey('')) { $c[''] = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue) }; $c[''] } else { @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue) }
    foreach ($a in @($nics | Where-Object { $_.NdisPhysicalMedium -eq $t.Nic[0] -and $_.Status -ne 'Not Present' })) {
        $props = if ($c) { if (-not $c.ContainsKey($a.Name)) { $c[$a.Name] = @(Get-NetAdapterAdvancedProperty -Name $a.Name -ErrorAction SilentlyContinue) }; $c[$a.Name] } else { @(Get-NetAdapterAdvancedProperty -Name $a.Name -ErrorAction SilentlyContinue) }
        foreach ($p in $props) {
            foreach ($r in $t.Nic[1]) {
                if ($p.DisplayName -notmatch $r[0]) { continue }
                $want = @(@($p.ValidDisplayValues) -match $r[1])[0]
                if ($want) { [pscustomobject]@{ Nic = $a.Name; Name = $p.DisplayName; Cur = $p.DisplayValue; Want = $want } }
                break
            }
        }
    }
}
function New-NicTweak([hashtable]$T, [int]$Medium, [object[]]$Rules) {
    $T.Nic = @($Medium, $Rules)
    $T.Check  = { param($t) $m = @(Get-NicMatches $t); $m.Count -and -not @($m | Where-Object { $_.Cur -ne $_.Want }).Count }
    $T.Apply  = { param($t)
        $m = @(Get-NicMatches $t)
        if (-not $m.Count) { throw "Your $(if ($t.Nic[0] -eq 9) { 'Wi-Fi' } else { 'Ethernet' }) adapter's driver does not have this setting." }
        foreach ($x in $m) { if ($x.Cur -ne $x.Want) { Set-NetAdapterAdvancedProperty -Name $x.Nic -DisplayName $x.Name -DisplayValue $x.Want -ErrorAction Stop } }
        @($m | ForEach-Object { @{ Nic = $_.Nic; Name = $_.Name; Value = $_.Cur } }) }
    $T.Revert = { param($prev) foreach ($x in @($prev)) { Set-NetAdapterAdvancedProperty -Name $x.Nic -DisplayName $x.Name -DisplayValue $x.Value -ErrorAction Stop } }
    $T
}
# USB power management of a device (controller, Bluetooth adapter): lives on the USB device itself, a parent or two above it.
function Get-UsbPowerRegs($Devices) {
    @($Devices | ForEach-Object {
        $id = $_.InstanceId
        for ($i = 0; $i -lt 4 -and $id -and $id -notmatch '^USB\\VID_\w{4}&PID_\w{4}\\'; $i++) { $id = (Get-PnpDeviceProperty -InstanceId $id DEVPKEY_Device_Parent -ErrorAction SilentlyContinue).Data }
        if ($id -match '^USB\\VID_\w{4}&PID_\w{4}\\') { $id }
    } | Select-Object -Unique | ForEach-Object {
        $k = "HKLM:\SYSTEM\CurrentControlSet\Enum\$_\Device Parameters"
        Reg $k 'EnhancedPowerManagementEnabled' 0; Reg $k 'SelectiveSuspendEnabled' 0; Reg $k 'AllowIdleIrpInD3' 0
    })
}
$PnpDevs = @(Get-PnpDevice -PresentOnly -Class XnaComposite, HIDClass, Bluetooth, Display -ErrorAction SilentlyContinue)   # one query: each call costs ~0.2 s
$PadRegs = Get-UsbPowerRegs ($PnpDevs | Where-Object { $_.Class -eq 'XnaComposite' -or ($_.Class -eq 'HIDClass' -and $_.FriendlyName -match 'game controller|gamepad|DualSense|DualShock') })
$BtRegs  = Get-UsbPowerRegs ($PnpDevs | Where-Object { $_.Class -eq 'Bluetooth' -and $_.InstanceId -like 'USB\*' })   # the radio, not paired devices
$MsiRegs = @($PnpDevs | Where-Object { $_.Class -eq 'Display' -and $_.InstanceId -like 'PCI\*' } | ForEach-Object {
    Reg "HKLM:\SYSTEM\CurrentControlSet\Enum\$($_.InstanceId)\Device Parameters\Interrupt Management\MessageSignaledInterruptProperties" 'MSISupported' 1 })
$CPU = '54533251-82be-4824-96c1-47b60b740d00'
# NVIDIA global driver settings (Control Panel > Manage 3D settings > Global). The backup holds the old value, or "was default".
function New-NvTweak([hashtable]$T, [uint32]$Setting, [uint32]$Value) {
    $T.Nv = @($Setting, $Value)
    $T.Check  = { param($t) $r = [HT.Native]::NvGet($t.Nv[0]); $r[0] -eq 0 -and $r[1] -eq $t.Nv[1] }
    $T.Apply  = { param($t)
        $r = [HT.Native]::NvGet($t.Nv[0])
        if ($r[0] -eq -2) { throw 'This needs an NVIDIA graphics card with its driver installed.' }
        $e = [HT.Native]::NvSet($t.Nv[0], $t.Nv[1]); if ($e -ne 0) { throw "The NVIDIA driver refused the change (error $e)." }
        if ($r[2]) { [long]$r[1] } else { -1 } }   # -1 = it was on the driver default
    $T.Revert = { param($prev, $t)
        $e = if ($prev -lt 0) { [HT.Native]::NvReset($t.Nv[0]) } else { [HT.Native]::NvSet($t.Nv[0], [uint32]$prev) }
        if ($e -ne 0) { throw "The NVIDIA driver refused the change (error $e)." } }
    $T
}
$NvOk = [HT.Native]::NvGet(0x1057EB71)[0] -ne -2

$Tweaks = @(
    # ---- Performance
    @{ Id='powerplan'; Cat='Perf'; Rec=$true; Title='Ultimate Performance power plan'
       Desc='Keeps the CPU at full clocks with no core parking, so frame times stay steady. Uses more power.'
       Check={ (powercfg /getactivescheme) -match "$AppName Ultimate|$HiPerfGuid" }
       Apply={
           $prev = [regex]::Match((powercfg /getactivescheme | Out-String), $GuidRx).Value
           $line = powercfg /list | Where-Object { $_ -match "$AppName Ultimate" } | Select-Object -First 1
           $g = if ($line) { [regex]::Match($line, $GuidRx).Value } else { [regex]::Match((powercfg -duplicatescheme e9a42b02-d5df-448d-aa00-03f14749eb61 | Out-String), $GuidRx).Value }
           if ($g -and -not $line) { powercfg -changename $g "$AppName Ultimate" "Maximum performance plan created by $AppName" | Out-Null }
           if (-not $g) { $g = $HiPerfGuid }
           powercfg /setactive $g | Out-Null
           if ($LASTEXITCODE -ne 0) { throw 'This PC (Modern Standby) does not allow custom power plans. Use Settings > Power > Best performance.' }
           $prev
       }
       Revert={ param($prev) powercfg /setactive $prev | Out-Null } }
    @{ Id='gamemode'; Cat='Perf'; Rec=$true; Title='Game Mode'
       Desc='Windows gives the game priority and pauses Windows Update installs and notifications while you play.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\GameBar' 'AutoGameModeEnabled' 1), (Reg 'HKCU:\Software\Microsoft\GameBar' 'AllowAutoGameMode' 1)) }
    @{ Id='gamedvr'; Cat='Perf'; Rec=$true; Title='Disable Game DVR background recording'
       Desc='Stops Xbox Game Bar from recording gameplay in the background, which costs FPS. You lose Win+Alt+R clips.'
       Regs=@((Reg $GCS 'GameDVR_Enabled' 0), (Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR' 'AppCaptureEnabled' 0), (Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\GameDVR' 'AllowGameDVR' 0)) }
    @{ Id='hags'; Cat='Perf'; Rec=$true; Restart='Restart'; Title='Hardware-accelerated GPU scheduling'
       Desc='The GPU handles its own memory scheduling, which lowers latency and CPU load. Needs a GTX 1000 / RX 5000 or newer GPU.'
       Regs=@((Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' 'HwSchMode' 2)) }
    @{ Id='windowedopt'; Cat='Display'; Rec=$true; Title='Optimizations for windowed games'
       Desc='Uses the modern flip model for borderless/windowed DX10-11 games, for lower input lag and VRR support.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\DirectX\UserGpuPreferences' 'DirectXUserGlobalSettings' 'SwapEffectUpgradeEnable=1;' 'String')) }
    @{ Id='mmcss'; Cat='Perf'; Rec=$true; Title='Prioritize games in the CPU/GPU scheduler'
       Desc='Raises the "Games" multimedia task to high GPU and CPU priority, and holds back less CPU for background work.'
       Regs=@((Reg $MM 'SystemResponsiveness' 10), (Reg "$MM\Tasks\Games" 'GPU Priority' 8), (Reg "$MM\Tasks\Games" 'Priority' 6),
              (Reg "$MM\Tasks\Games" 'Scheduling Category' 'High' 'String'), (Reg "$MM\Tasks\Games" 'SFIO Priority' 'High' 'String')) }
    @{ Id='throttle'; Cat='Perf'; Rec=(-not $IsLaptop); Level='Advanced'; Restart='Restart'; Title='Disable power throttling'
       Desc='Stops Windows from moving background apps (Discord, OBS, overlays) to slow, power-saving cores. Not recommended on laptops running on battery.'
       Regs=@((Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\PowerThrottling' 'PowerThrottlingOff' 1)) }
    @{ Id='visualfx'; Cat='Perf'; Restart='Sign out'; Title='Disable transparency and animations'
       Desc='Turns off window animations and see-through effects. Helps most on low-end PCs and laptops.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' 'EnableTransparency' 0),
              (Reg 'HKCU:\Control Panel\Desktop\WindowMetrics' 'MinAnimate' '0' 'String'),
              (Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'TaskbarAnimations' 0)) }
    @{ Id='fso'; Cat='Perf'; Level='Advanced'; Title='Disable fullscreen optimizations (global)'
       Desc='Makes true exclusive fullscreen work again. Some older games get lower latency, but newer ones may lose alt-tab speed. Try it and compare.'
       Regs=@((Reg $GCS 'GameDVR_FSEBehaviorMode' 2), (Reg $GCS 'GameDVR_HonorUserFSEBehaviorMode' 1), (Reg $GCS 'GameDVR_FSEBehavior' 2), (Reg $GCS 'GameDVR_DXGIHonorFSEWindowsCompatible' 1)) }
    @{ Id='sysmain'; Cat='Svc'; Level='Advanced'; Title='Disable SysMain (Superfetch)'
       Desc='Stops background RAM preloading and disk activity. Good on SSD systems with 16 GB+ RAM; keep it on if you have an HDD.'
       Regs=@((Reg "$SVC\SysMain" 'Start' 4)); After={ Sync-Service 'SysMain' } }
    (New-PowerTweak @{ Id='pcielink'; Cat='Perf'; Rec=$true; Title='Disable PCIe link power saving'
       Desc='Keeps the GPU and NVMe SSD links at full power, which avoids wake-up latency spikes (applies when plugged in).' } `
       '501a4d13-42af-4429-9fd1-a8218c268e20' 'ee12f906-d277-404b-b6da-e5fa1a576df5' 0)
    (New-PowerTweak @{ Id='coreparking'; Cat='Perf'; Level='Advanced'; Title='Disable CPU core parking'
       Desc='Keeps every CPU core awake, so a game never waits for a parked core to wake up. Raises idle power use.' } `
       '54533251-82be-4824-96c1-47b60b740d00' '0cc5b647-c1df-4637-891a-dec35c318583' 100)
    (New-PowerTweak @{ Id='minstate'; Cat='Perf'; Level='Advanced'; Title='Processor minimum state 100%'
       Desc='The CPU never clocks down, even at idle. The most consistent frame times, but more heat and noise.' } `
       '54533251-82be-4824-96c1-47b60b740d00' '893dee8e-2bef-41e0-89c6-b55d0929964c' 100)
    @{ Id='memcomp'; Cat='Perf'; Level='Advanced'; Restart='Restart'; Title='Disable memory compression'
       Desc='Saves the CPU time spent compressing RAM. Only for PCs with 16 GB of RAM or more.'
       Check={ -not (Get-MMAgent -ErrorAction Stop).MemoryCompression }
       Apply={ Disable-MMAgent -MemoryCompression -ErrorAction Stop; 'on' }
       Revert={ Enable-MMAgent -MemoryCompression -ErrorAction Stop } }
    @{ Id='pagingexec'; Cat='Perf'; Level='Advanced'; Restart='Restart'; Title='Keep the Windows kernel in RAM'
       Desc='Stops Windows from paging drivers and kernel code to disk (DisablePagingExecutive). For 16 GB+ RAM.'
       Regs=@((Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management' 'DisablePagingExecutive' 1)) }
    @{ Id='mpo'; Cat='Display'; Level='Advanced'; Restart='Restart'; Title='Disable Multiplane Overlay (MPO)'
       Desc='Fixes flicker, black flashes and stutter in borderless games on some NVIDIA / multi-monitor setups. Only enable it if you have those problems. Newer Windows 11 builds may ignore it.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Microsoft\Windows\Dwm' 'OverlayTestMode' 5)) }
    @{ Id='maint'; Cat='Perf'; Level='Advanced'; Title='Disable automatic maintenance'
       Desc='Stops Windows maintenance (defrag, scans, updates) from starting when you go AFK in a game lobby. Run Windows Update yourself.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\Maintenance' 'MaintenanceDisabled' 1)) }
    @{ Id='wsearch'; Cat='Svc'; Level='Advanced'; Title='Disable search indexing'
       Desc='Stops the background disk indexer. Start menu file search gets slower; app search still works.'
       Regs=@((Reg "$SVC\WSearch" 'Start' 4)); After={ Sync-Service 'WSearch' } }
    @{ Id='spooler'; Cat='Svc'; Level='Advanced'; Title='Disable Print Spooler'
       Desc='Turns off the printing service. It frees resources and closes a common security hole. Only do this if you never print.'
       Regs=@((Reg "$SVC\Spooler" 'Start' 4)); After={ Sync-Service 'Spooler' } }
    @{ Id='xboxsvc'; Cat='Svc'; Level='Advanced'; Title='Disable Xbox Live services'
       Desc='Turns off Xbox sign-in and cloud-save services. Do NOT enable this if you play Game Pass / Xbox app games.'
       Regs=@((Reg "$SVC\XblAuthManager" 'Start' 4), (Reg "$SVC\XblGameSave" 'Start' 4), (Reg "$SVC\XboxNetApiSvc" 'Start' 4))
       After={ 'XblAuthManager', 'XblGameSave', 'XboxNetApiSvc' | ForEach-Object { Sync-Service $_ } } }

    # ---- Input
    @{ Id='mouseaccel'; Cat='Mouse'; Rec=$true; Title='Disable mouse acceleration'
       Desc='Turns off "Enhance pointer precision", so the same hand movement always moves the same distance. Essential for aim.'
       Regs=@((Reg 'HKCU:\Control Panel\Mouse' 'MouseSpeed' '0' 'String'), (Reg 'HKCU:\Control Panel\Mouse' 'MouseThreshold1' '0' 'String'), (Reg 'HKCU:\Control Panel\Mouse' 'MouseThreshold2' '0' 'String'))
       After=$SyncMouse }
    @{ Id='keyboard'; Cat='Keys'; Rec=$true; Title='Fastest keyboard response'
       Desc='Sets the shortest key repeat delay and the highest repeat rate.'
       Regs=@((Reg 'HKCU:\Control Panel\Keyboard' 'KeyboardDelay' '0' 'String'), (Reg 'HKCU:\Control Panel\Keyboard' 'KeyboardSpeed' '31' 'String'))
       After=$SyncKeyboard }
    @{ Id='stickykeys'; Cat='Keys'; Rec=$true; Restart='Sign out'; Title='Disable Sticky Keys and Toggle Keys shortcuts'
       Desc='Stops the "Sticky Keys" popup from stealing focus when you press Shift 5 times in-game, and the Toggle Keys one when you hold Num Lock.'
       Regs=@((Reg 'HKCU:\Control Panel\Accessibility\StickyKeys' 'Flags' '506' 'String'), (Reg 'HKCU:\Control Panel\Accessibility\ToggleKeys' 'Flags' '58' 'String')) }
    @{ Id='fkhotkey'; Cat='Keys'; Rec=$true; Restart='Sign out'; Title='Disable the Filter Keys shortcut'
       Desc='Holding Right Shift for 8 seconds (easy to do while crouching or sprinting) no longer pops up Filter Keys. Filter Keys itself keeps working from the tool above.'
       Check={ -not ((Get-FkFlags) -band 4) }
       Apply={ $f = Get-FkFlags; Set-RegValue $FkKey 'Flags' "$($f -band -bnot 4)" 'String'; "$f" }
       Revert={ param($prev) Set-RegValue $FkKey 'Flags' "$prev" 'String' } }
    @{ Id='prisep'; Cat='Input'; Rec=$true; Level='Advanced'; Title='Foreground app priority boost'
       Desc='Gives the window you are using (your game) short, boosted CPU time slices, for snappier input handling.'
       Regs=@((Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl' 'Win32PrioritySeparation' 38)) }
    @{ Id='mousespeed'; Cat='Mouse'; Rec=$true; Title='1:1 pointer speed (6/11)'
       Desc='Sets Windows pointer speed to the default 6/11, the only value that does not skip or repeat pixels. Change sensitivity in-game or with mouse DPI instead.'
       Regs=@((Reg 'HKCU:\Control Panel\Mouse' 'MouseSensitivity' '10' 'String'))
       After={ $v = [int](Get-RegValue 'HKCU:\Control Panel\Mouse' 'MouseSensitivity').Value; if (-not $v) { $v = 10 }
               [void][HT.Native]::SPIPtr(0x71, 0, [IntPtr]$v, 3) } }
    (New-PowerTweak @{ Id='usbsuspend'; Cat='Input'; Rec=$true; Title='Disable USB selective suspend'
       Desc='Stops Windows from putting USB devices to sleep, which prevents mouse and keyboard wake-up lag and random disconnects (applies when plugged in).' } `
       '2a737441-1930-4402-8d77-b2bebba308a3' '48e6b7a6-50f5-4782-a5d4-53bb8f07e226' 0)
    @{ Id='timerres'; Cat='Input'; Rec=$true; Level='Advanced'; Restart='Restart'; Title='Global timer resolution (Windows 11)'
       Desc='Lets the high-precision timer a game requests apply system-wide again, as it did before Windows 11. It gives more precise frame pacing and input polling. Has no effect on Windows 10.'
       Regs=@((Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\kernel' 'GlobalTimerResolutionRequests' 1)) }
    @{ Id='guidebutton'; Cat='Pad'; Rec=$true; Title='Stop the controller Xbox button opening Game Bar'
       Desc='Pressing the Xbox / Guide button on a controller no longer pops up Game Bar over your game.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\GameBar' 'UseNexusForGameBarEnabled' 0)) }

    # ---- Network
    @{ Id='nagle'; Cat='Net'; Rec=$true; Level='Advanced'; Restart='Restart'; Title="Disable Nagle's algorithm"
       Desc='Sends small packets right away instead of batching them. Helps TCP games (MMOs, some MOBAs). Most shooters use UDP and are unaffected.'
       Regs=@($NagleRegs) }
    @{ Id='netthrottle'; Cat='Net'; Rec=$true; Restart='Restart'; Title='Remove network throttling'
       Desc='Stops Windows from limiting network packet processing while audio or video is playing.'
       Regs=@((Reg $MM 'NetworkThrottlingIndex' -1)) }
    @{ Id='dosvc'; Cat='Net'; Rec=$true; Title='Stop Windows Update P2P uploading'
       Desc='Stops your PC from uploading Windows updates to other PCs on the internet, which can take bandwidth and cause ping spikes.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization' 'DODownloadMode' 0)) }
    @{ Id='qosreserve'; Cat='Net'; Title='Zero reserved QoS bandwidth'
       Desc='Sets the bandwidth Windows may reserve for QoS apps to 0%. Usually makes no difference, but it is harmless.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Psched' 'NonBestEffortLimit' 0)) }
    @{ Id='edgebg'; Cat='Net'; Rec=$true; Title='Stop Microsoft Edge running in the background'
       Desc='Turns off Edge Startup Boost and background mode, so Edge cannot use bandwidth, RAM or CPU while closed.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'StartupBoostEnabled' 0), (Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'BackgroundModeEnabled' 0)) }

    # ---- Privacy / bloat
    @{ Id='telemetry'; Cat='Priv'; Rec=$true; Title='Reduce telemetry'
       Desc='Sets diagnostic data to the minimum and turns off the Connected User Experiences (DiagTrack) service.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection' 'AllowTelemetry' 0), (Reg "$SVC\DiagTrack" 'Start' 4), (Reg "$SVC\dmwappushservice" 'Start' 4))
       After={ Sync-Service 'DiagTrack'; Sync-Service 'dmwappushservice' } }
    @{ Id='ads'; Cat='Priv'; Rec=$true; Title='Disable tips, ads and suggested apps'
       Desc='Stops Start menu ads, "suggestions" and silent installs of promoted apps.'
       Regs=@((Reg $CDM 'SubscribedContent-338388Enabled' 0), (Reg $CDM 'SubscribedContent-338389Enabled' 0), (Reg $CDM 'SystemPaneSuggestionsEnabled' 0),
              (Reg $CDM 'SilentInstalledAppsEnabled' 0), (Reg $CDM 'SoftLandingEnabled' 0)) }
    @{ Id='widgets'; Cat='Priv'; Rec=$true; Title='Disable Widgets (news feed)'
       Desc='Removes the Widgets board and its background processes, which use RAM and network.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Dsh' 'AllowNewsAndInterests' 0)) }
    @{ Id='bing'; Cat='Priv'; Rec=$true; Restart='Sign out'; Title='Disable web results in Start search'
       Desc='Start search shows only local results: faster, with no Bing traffic.'
       Regs=@((Reg 'HKCU:\Software\Policies\Microsoft\Windows\Explorer' 'DisableSearchBoxSuggestions' 1)) }
    @{ Id='bgapps'; Cat='Perf'; Level='Advanced'; Title='Block background Store apps'
       Desc='Stops Microsoft Store apps from running in the background. Store apps may then miss notifications.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications' 'GlobalUserDisabled' 1)) }
    @{ Id='activity'; Cat='Priv'; Rec=$true; Title='Disable activity history'
       Desc='Stops Windows from recording which apps, files and sites you open.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' 'EnableActivityFeed' 0), (Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' 'PublishUserActivities' 0),
              (Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' 'UploadUserActivities' 0)) }
    @{ Id='adid'; Cat='Priv'; Rec=$true; Title='Disable advertising ID'
       Desc='Apps can no longer use your ad ID to track you for personalized ads.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo' 'Enabled' 0)) }
    @{ Id='tailored'; Cat='Priv'; Rec=$true; Title='Disable tailored experiences and feedback prompts'
       Desc='Stops Microsoft using diagnostic data for "tips" and stops the "How likely are you to recommend..." popups.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Privacy' 'TailoredExperiencesWithDiagnosticDataEnabled' 0), (Reg 'HKCU:\Software\Microsoft\Siuf\Rules' 'NumberOfSIUFInPeriod' 0)) }
    @{ Id='lockads'; Cat='Priv'; Rec=$true; Title='Disable lock screen ads and fun facts'
       Desc='Removes the promotional tips and "fun facts" shown on the lock screen.'
       Regs=@((Reg $CDM 'RotatingLockScreenOverlayEnabled' 0), (Reg $CDM 'SubscribedContent-338387Enabled' 0)) }
    @{ Id='recall'; Cat='Priv'; Rec=$true; Title='Disable Recall and Copilot'
       Desc='Turns off Recall snapshots (Copilot+ PCs) and the Windows Copilot sidebar.'
       Regs=@((Reg 'HKCU:\Software\Policies\Microsoft\Windows\WindowsAI' 'DisableAIDataAnalysis' 1), (Reg 'HKCU:\Software\Policies\Microsoft\Windows\WindowsCopilot' 'TurnOffWindowsCopilot' 1)) }
    @{ Id='wer'; Cat='Priv'; Rec=$true; Title='Disable Windows Error Reporting'
       Desc='Crash reports are no longer collected and uploaded in the background after a crash.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Microsoft\Windows\Windows Error Reporting' 'Disabled' 1)) }
    @{ Id='llmnr'; Cat='Priv'; Rec=$true; Title='Disable LLMNR'
       Desc='Turns off an old local network name protocol that attackers abuse on public Wi-Fi.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\DNSClient' 'EnableMulticast' 0)) }
    @{ Id='location'; Cat='Priv'; Level='Advanced'; Title='Disable location access'
       Desc='Blocks all apps from using your location. Weather, Maps and Find my device stop working.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\location' 'Value' 'Deny' 'String')) }

    # ---- Windows & quality of life
    @{ Id='faststartup'; Cat='Win'; Rec=$true; Title='Disable Fast Startup'
       Desc='Makes Shut down a real shutdown. This fixes drivers that act up after a "shutdown", and reboots clear memory properly.'
       Regs=@((Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' 'HiberbootEnabled' 0)) }
    @{ Id='noautoreboot'; Cat='Win'; Rec=$true; Title='No forced restarts while signed in'
       Desc='Windows Update will not restart your PC on its own while you are signed in, even mid-game.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' 'NoAutoRebootWithLoggedOnUsers' 1)) }
    @{ Id='endtask'; Cat='Win'; Rec=$true; Title='Add "End task" to taskbar right-click'
       Desc='Kill a frozen game straight from the taskbar without opening Task Manager (Windows 11 23H2+).'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced\TaskbarDeveloperSettings' 'TaskbarEndTask' 1)) }
    @{ Id='fileext'; Cat='Win'; Rec=$true; Title='Show file extensions'
       Desc='Shows .exe, .zip and so on in File Explorer, so you can spot fake files like "game.png.exe".'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'HideFileExt' 0)) }
    @{ Id='classicmenu'; Cat='Win'; Restart='Sign out'; Title='Classic right-click menu (Windows 11)'
       Desc='Brings back the full right-click menu, with no "Show more options" step.'
       Check={ Test-Path 'HKCU:\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\InprocServer32' }
       Apply={ New-Item 'HKCU:\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\InprocServer32' -Value '' -Force -ErrorAction Stop | Out-Null; 'absent' }
       Revert={ Remove-Item 'HKCU:\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}' -Recurse -Force -ErrorAction SilentlyContinue } }
    @{ Id='darkmode'; Cat='Win'; Title='Dark mode everywhere'
       Desc='Switches Windows and apps to the dark theme.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' 'AppsUseLightTheme' 0), (Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' 'SystemUsesLightTheme' 0)) }
    @{ Id='seconds'; Cat='Win'; Title='Show seconds on the taskbar clock'
       Desc='Handy for timing respawns, buffs and queue pops.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'ShowSecondsInSystemClock' 1)) }
    @{ Id='thispc'; Cat='Win'; Rec=$true; Title='Open File Explorer to "This PC"'
       Desc='File Explorer starts on your drives instead of Home / Quick access, so game folders are one click away.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'LaunchTo' 1)) }
    @{ Id='hiddenfiles'; Cat='Win'; Title='Show hidden files and folders'
       Desc='Shows AppData and other hidden folders where games keep configs, saves and logs.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'Hidden' 1)) }
    @{ Id='taskbarleft'; Cat='Win'; Title='Taskbar icons on the left (Windows 11)'
       Desc='Puts the Start button and taskbar icons back on the left, like Windows 10.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'TaskbarAl' 0)) }
    @{ Id='snapflyout'; Cat='Win'; Rec=$true; Title='No Snap layouts pop-up on the maximize button'
       Desc='Stops the layout grid from popping up when the mouse rests on a window''s maximize button. Win+Z still opens it.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'EnableSnapAssistFlyout' 0)) }
    @{ Id='shake'; Cat='Win'; Rec=$true; Title='Turn off "shake to minimize"'
       Desc='Stops every other window from minimizing when you drag a window quickly, which can happen during fast mouse flicks.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'DisallowShaking' 1)) }
    @{ Id='startrecs'; Cat='Win'; Title='Hide recent files and suggestions in Start'
       Desc='Cleans up the Start menu: no recently opened files or app suggestions under "Recommended".'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'Start_TrackDocs' 0), (Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'Start_IrisRecommendations' 0)) }
    @{ Id='autoplay'; Cat='Win'; Rec=$true; Title='Turn off AutoPlay for USB drives and discs'
       Desc='No pop-up (or auto-run) every time you plug in a USB stick, phone or controller dongle. Safer, too.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\AutoplayHandlers' 'DisableAutoplay' 1)) }
    @{ Id='menudelay'; Cat='Win'; Restart='Sign out'; Title='Faster menus'
       Desc='Sub-menus open instantly instead of after 0.4 s.'
       Regs=@((Reg 'HKCU:\Control Panel\Desktop' 'MenuShowDelay' '0' 'String')) }
    @{ Id='taskview'; Cat='Win'; Title='Hide the Task View button'
       Desc='Removes the Task View button from the taskbar. Win+Tab still works.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'ShowTaskViewButton' 0)) }
    @{ Id='searchbox'; Cat='Win'; Title='Hide the search box on the taskbar'
       Desc='Frees taskbar space. Press the Windows key and type to search, as before.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Search' 'SearchboxTaskbarMode' 0)) }
    @{ Id='nodrivers'; Cat='Win'; Level='Advanced'; Title='Block driver updates through Windows Update'
       Desc='Stops Windows Update from replacing your GPU driver with an older one. You then update drivers yourself (NVIDIA app / AMD Adrenalin).'
       Regs=@((Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'ExcludeWUDriversInQualityUpdate' 1)) }

    # ---- more performance / latency
    (New-PowerTweak @{ Id='boostmode'; Cat='Perf'; Rec=(-not $IsLaptop); Title='Aggressive CPU boost'
       Desc='The CPU jumps to its boost clock as soon as a game asks for it, instead of ramping up slowly (applies when plugged in).' } `
       $CPU 'be337238-0d82-4146-a960-4f3749d470c7' 2)
    @{ Id='msimode'; Cat='Input'; Level='Advanced'; Restart='Restart'; Title='GPU message-signaled interrupts (MSI mode)'
       Desc='Makes the graphics card signal the CPU with MSI instead of shared line interrupts, for lower and steadier DPC latency. Most new GPUs already use it; this makes sure.'
       Empty='no PCIe graphics card found'; Regs=@($MsiRegs) }
    (New-PowerTweak @{ Id='cpuidle'; Cat='Input'; Level='Advanced'; Title='Disable CPU idle states (C-states)'
       Desc='Cores never sleep, so there is no wake-up delay at all. Lowest latency, but the CPU runs hot and uses much more power even at idle. Desktop only.' } `
       $CPU '5d76a2ca-e8c0-402f-a133-2158492d58ad' 1)

    # ---- Display
    @{ Id='maxhz'; Cat='Display'; Rec=$true; Title='Use your monitor''s highest refresh rate'
       Desc='Windows often leaves 144/165/240 Hz monitors running at 60 Hz. Sets your main monitor to the highest refresh rate it supports at its current resolution.'
       Check={ $h = [HT.Native]::DisplayHz(); $h[1] -gt 0 -and $h[0] -ge $h[1] }
       Apply={ $h = [HT.Native]::DisplayHz(); if (-not $h[1]) { throw 'Could not read your monitor''s modes.' }
               if ($h[0] -lt $h[1] -and [HT.Native]::SetHz($h[1]) -ne 0) { throw "Windows refused $($h[1]) Hz. Try a different cable (DisplayPort / HDMI 2.1)." }
               $h[0] }
       Revert={ param($prev) if ([HT.Native]::SetHz([int]$prev) -ne 0) { throw "Windows refused $prev Hz." } } }
    (New-PowerTweak @{ Id='adaptivebright'; Cat='Display'; Rec=$IsLaptop; Title='Disable adaptive brightness'
       Desc='Stops the screen dimming and brightening by itself during dark and bright scenes (laptops; applies when plugged in).' } `
       '7516b95f-f776-4464-8c53-06167f40cc99' 'fbd9aa66-9553-4097-ba44-ed6e9d65eab8' 0)

    # ---- Ethernet / Wi-Fi adapters (each change briefly reconnects the adapter)
    (New-NicTweak @{ Id='ethpower'; Cat='Net'; Rec=$true; Title='Ethernet: disable power saving (Green / EEE)'
       Desc='Turns off Energy-Efficient Ethernet and the other link power-saving modes, which add latency spikes when the link wakes up. Your connection drops for a few seconds.' } 14 `
       @(, @('Energy.?Efficient|Green Ethernet|\bEEE\b|Gigabit Lite|Power Saving Mode|Ultra Low Power|Auto Disable Gigabit|Selective Suspend', '^(Disabled|Off)$')))
    (New-NicTweak @{ Id='ethintmod'; Cat='Net'; Level='Advanced'; Title='Ethernet: disable interrupt moderation'
       Desc='The adapter tells the CPU about each packet right away instead of batching them. Lower ping jitter, slightly more CPU use. Your connection drops for a few seconds.' } 14 `
       @(, @('^Interrupt Moderation$', '^(Disabled|Off)$')))
    (New-NicTweak @{ Id='ethflow'; Cat='Net'; Level='Advanced'; Title='Ethernet: disable flow control'
       Desc='Stops the adapter pausing traffic when the router asks it to, which can cause short lag bursts. Your connection drops for a few seconds.' } 14 `
       @(, @('^Flow Control$', '^(Disabled|Off)$')))
    (New-NicTweak @{ Id='ethlso'; Cat='Net'; Level='Advanced'; Title='Ethernet: disable Large Send Offload'
       Desc='Stops the adapter bundling outgoing data into big chunks, so small game packets leave right away. Uploads of big files can get a little slower. Your connection drops for a few seconds.' } 14 `
       @(, @('^Large Send Offload', '^(Disabled|Off)$')))
    (New-NicTweak @{ Id='wifithrough'; Cat='Net'; Level='Advanced'; Title='Wi-Fi: disable Throughput Booster'
       Desc='Intel Wi-Fi option that hogs airtime for big downloads at the cost of steady ping. Off is better for gaming. Wi-Fi reconnects for a few seconds.' } 9 `
       @(, @('^Throughput Booster$', '^(Disabled|Off)$')))
    (New-PowerTweak @{ Id='wifiplan'; Cat='Net'; Rec=$true; Title='Wi-Fi: maximum performance power mode'
       Desc='Stops Windows putting the Wi-Fi adapter into power-save between packets, a common cause of ping spikes (applies when plugged in).' } `
       '19cbb8fa-5279-450e-9fac-8a3d5fedd0c1' '12bbebe6-58d6-4636-95bb-3217ef867c1a' 0)
    (New-NicTweak @{ Id='wifipsave'; Cat='Net'; Rec=$true; Title='Wi-Fi: disable adapter power saving'
       Desc='Turns off the Wi-Fi driver''s own power saving (MIMO power save, packet coalescing), for steadier ping. Wi-Fi reconnects for a few seconds.' } 9 `
       @(@('^(Power Saving|Power Save Mode|MIMO Power Save Mode)$', '^(Disabled|Off|No SMPS|Maximum Performance)$'), @('^Packet Coalescing$', '^(Disabled|Off)$')))
    (New-NicTweak @{ Id='wifiroam'; Cat='Net'; Rec=(-not $IsLaptop); Title='Wi-Fi: lowest roaming aggressiveness'
       Desc='Stops the adapter scanning for other access points mid-game, which causes lag spikes. Leave it off on a laptop you carry around. Wi-Fi reconnects for a few seconds.' } 9 `
       @(, @('Roam(ing)? Aggressiveness|Roaming Sensitivity', 'Lowest')))
    (New-NicTweak @{ Id='wifiband'; Cat='Net'; Title='Wi-Fi: prefer the 5 GHz band'
       Desc='Connects on 5 GHz instead of crowded 2.4 GHz when your router offers both: less interference, lower ping. Wi-Fi reconnects for a few seconds.' } 9 `
       @(, @('Preferred Band|Band Preference', 'Prefer 5')))

    # ---- NVIDIA graphics driver
    (New-NvTweak @{ Id='nvpower'; Cat='Perf'; Rec=$NvOk; Title='NVIDIA: prefer maximum performance'
       Desc='Keeps your NVIDIA GPU at full clocks in games instead of stepping down between frames, for steadier FPS. Same as Power management mode in NVIDIA Control Panel.' } 0x1057EB71 1)
    (New-NvTweak @{ Id='nvlatency'; Cat='Perf'; Rec=$NvOk; Title='NVIDIA: low latency mode'
       Desc='The CPU prepares at most one frame ahead of the GPU, which cuts input delay. Same as Low Latency Mode = On in NVIDIA Control Panel. Games with NVIDIA Reflex use Reflex instead.' } 0x007BA09E 1)
    (New-NvTweak @{ Id='nvtexture'; Cat='Perf'; Title='NVIDIA: texture filtering high performance'
       Desc='Trades a tiny bit of texture sharpness for a few more FPS. Same as Texture filtering - Quality = High performance in NVIDIA Control Panel.' } 0x00CE2691 0x14)

    # ---- Fans & cooling
    (New-PowerTweak @{ Id='coolactive'; Cat='Fan'; Rec=$true; Title='Active cooling: fans first'
       Desc='Tells Windows to speed up the fans before it slows the CPU down when it gets hot, so games keep full speed. Laptops get louder under load (applies when plugged in).' } `
       $CPU '94d3a615-a899-4ac5-ae2b-e4d8f634367f' 1)

    # ---- Controller
    @{ Id='padpower'; Cat='Pad'; Rec=$true; Restart='Replug'; Title='Never let USB controllers sleep'
       Desc='Turns off USB power saving on the wired controllers plugged in now, which prevents input dropouts and reconnects. Replug the controller afterwards. New controllers: plug in, reopen Hype Tweaks.'
       Empty='plug in a USB controller and reopen Hype Tweaks'; Regs=@($PadRegs) }
    (New-PowerTweak @{ Id='padusb3'; Cat='Pad'; Rec=$true; Title='Disable USB 3 link power saving'
       Desc='Stops USB 3 ports from dropping the link into low-power states between inputs, which adds wake-up delay for wired controllers and wireless dongles. A hidden Windows setting (applies when plugged in).' } `
       '2a737441-1930-4402-8d77-b2bebba308a3' 'd4e98f31-5ffe-4ce1-be31-1b38b384c009' 0)
    @{ Id='padbt'; Cat='Pad'; Rec=$true; Restart='Restart'; Title='Never let the Bluetooth adapter sleep'
       Desc='Turns off USB power saving on your Bluetooth adapter, which prevents input lag spikes and disconnects on wireless (Bluetooth) controllers.'
       Empty='no USB Bluetooth adapter found'; Regs=@($BtRegs) }
    @{ Id='swiftpair'; Cat='Pad'; Title='Turn off Swift Pair popups'
       Desc='Stops the "New device found, connect?" notification popping up over your game when a controller or headset nearby is in pairing mode. Pair from Settings > Bluetooth instead.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Bluetooth' 'QuickPair' 0)) }

    # ---- Mouse
    @{ Id='markc'; Cat='Mouse'; Restart='Sign out'; Title='Flat acceleration curve (MarkC fix)'
       Desc='Replaces the Windows acceleration curve with a straight line, so even games and apps that switch "Enhance pointer precision" back on get exact 1:1 movement. For 100% display scaling.'
       Regs=@((Reg 'HKCU:\Control Panel\Mouse' 'SmoothMouseXCurve' ([byte[]](0,0,0,0,0,0,0,0, 0xC0,0xCC,0x0C,0,0,0,0,0, 0x80,0x99,0x19,0,0,0,0,0, 0x40,0x66,0x26,0,0,0,0,0, 0,0x33,0x33,0,0,0,0,0)) 'Binary'),
              (Reg 'HKCU:\Control Panel\Mouse' 'SmoothMouseYCurve' ([byte[]](0,0,0,0,0,0,0,0, 0,0,0x38,0,0,0,0,0, 0,0,0x70,0,0,0,0,0, 0,0,0xA8,0,0,0,0,0, 0,0,0xE0,0,0,0,0,0)) 'Binary')) }
    @{ Id='mousekeys'; Cat='Mouse'; Rec=$true; Title='Disable the Mouse Keys shortcut'
       Desc='Stops Left Alt + Left Shift + Num Lock from switching on Mouse Keys (the number pad moves the pointer) and popping up a window mid-game.'
       Regs=@((Reg 'HKCU:\Control Panel\Accessibility\MouseKeys' 'Flags' '0' 'String')) }
    @{ Id='mousequeue'; Cat='Mouse'; Level='Advanced'; Restart='Restart'; Title='Smaller mouse input buffer'
       Desc='Sets the mouse driver queue from 100 to 30 events. A popular latency tweak with a very small effect. Skip it with 4000-8000 Hz mice: they can fill a small queue.'
       Regs=@((Reg "$SVC\mouclass\Parameters" 'MouseDataQueueSize' 30)) }
    @{ Id='mousehover'; Cat='Mouse'; Title='Instant hover'
       Desc='Tooltips and hover effects react after 10 ms instead of 400 ms. Feels snappier on the desktop; does not change aim.'
       Regs=@((Reg 'HKCU:\Control Panel\Mouse' 'MouseHoverTime' '10' 'String')) }

    # ---- Keyboard
    @{ Id='langhotkey'; Cat='Keys'; Rec=$true; Restart='Sign out'; Title='Stop Alt+Shift / Ctrl+Shift switching keyboard language'
       Desc='Pressing Alt+Shift or Ctrl+Shift (common in games) no longer switches your keyboard layout. Use Win+Space to switch on purpose.'
       Regs=@((Reg 'HKCU:\Keyboard Layout\Toggle' 'Hotkey' '3' 'String'), (Reg 'HKCU:\Keyboard Layout\Toggle' 'Language Hotkey' '3' 'String'), (Reg 'HKCU:\Keyboard Layout\Toggle' 'Layout Hotkey' '3' 'String')) }
    @{ Id='kbqueue'; Cat='Keys'; Level='Advanced'; Restart='Restart'; Title='Smaller keyboard input buffer'
       Desc='Sets the keyboard driver queue from 100 to 30 events. Popular latency tweak with a very small effect.'
       Regs=@((Reg "$SVC\kbdclass\Parameters" 'KeyboardDataQueueSize' 30)) }
    @{ Id='winkey'; Cat='Keys'; Level='Advanced'; Restart='Restart'; Title='Disable the Windows key'
       Desc='Both Windows keys stop working everywhere, so they can never minimize your game. Undo to get them back. Replaces any key remap you made with a Scancode Map.'
       Regs=@((Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\Keyboard Layout' 'Scancode Map' ([byte[]](0,0,0,0,0,0,0,0, 3,0,0,0, 0,0,0x5B,0xE0, 0,0,0x5C,0xE0, 0,0,0,0)) 'Binary')) }

    # ---- TCP optimizer (netsh global TCP settings; each one keeps its old value for Undo)
    (New-TcpTweak @{ Id='tcpautotune'; Cat='Tcp'; Rec=$true; Title='Receive window auto-tuning: Normal'
       Desc='Lets Windows grow the TCP receive window for full download speed. Old tweak guides set it to disabled, which caps downloads; this puts it right.' } `
       { (Get-NetTCPSetting -SettingName Internet -ErrorAction Stop).AutoTuningLevelLocal } 'Normal' 'int tcp set global autotuninglevel={0}')
    (New-TcpTweak @{ Id='tcprss'; Cat='Tcp'; Rec=$true; Title='Receive-side scaling: on'
       Desc='Spreads network work over several CPU cores instead of one, so a busy core cannot delay your packets.' } `
       { (Get-NetOffloadGlobalSetting -ErrorAction Stop).ReceiveSideScaling } 'Enabled' 'int tcp set global rss={0}')
    (New-TcpTweak @{ Id='tcpheur'; Cat='Tcp'; Rec=$true; Title='Window scaling heuristics: off'
       Desc='Stops Windows from shrinking the TCP window by itself after a bad connection, which can leave downloads slow for good.' } `
       { (Get-NetTCPSetting -SettingName Internet -ErrorAction Stop).ScalingHeuristics } 'Disabled' 'int tcp set heuristics {0}')
    (New-TcpTweak @{ Id='tcpts'; Cat='Tcp'; Rec=$true; Title='TCP timestamps: off'
       Desc='Saves 12 bytes in every packet. TCP Optimizer''s "optimal" setting for gaming.' } `
       { (Get-NetTCPSetting -SettingName Internet -ErrorAction Stop).Timestamps } 'Disabled' 'int tcp set global timestamps={0}')
    (New-TcpTweak @{ Id='tcpecn'; Cat='Tcp'; Title='ECN: off'
       Desc='Turns off Explicit Congestion Notification. Some old routers drop or slow ECN traffic; off is the safe choice for games.' } `
       { (Get-NetTCPSetting -SettingName Internet -ErrorAction Stop).EcnCapability } 'Disabled' 'int tcp set global ecncapability={0}')
    (New-TcpTweak @{ Id='tcprsc'; Cat='Tcp'; Level='Advanced'; Title='Receive segment coalescing: off'
       Desc='The adapter hands each packet to Windows right away instead of merging them. Lower latency, a little more CPU use on big downloads.' } `
       { (Get-NetOffloadGlobalSetting -ErrorAction Stop).ReceiveSegmentCoalescing } 'Disabled' 'int tcp set global rsc={0}')
    @{ Id='tcpregs'; Cat='Tcp'; Level='Advanced'; Restart='Restart'; Title='TCP ports, TTL and time-outs'
       Desc='TCP Optimizer''s registry values: TTL 64, all 65534 ports usable, closed connections freed after 30 s instead of 120 s.'
       Regs=@((Reg 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters' 'DefaultTTL' 64), (Reg 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters' 'MaxUserPort' 65534),
              (Reg 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters' 'TcpTimedWaitDelay' 30)) }
    @{ Id='tcpprio'; Cat='Tcp'; Level='Advanced'; Restart='Restart'; Title='Faster name resolution order'
       Desc='Raises the priority of the local, hosts-file, DNS and NetBIOS lookups so server names resolve faster (TCP Optimizer setting).'
       Regs=@((Reg 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\ServiceProvider' 'LocalPriority' 4), (Reg 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\ServiceProvider' 'HostsPriority' 5),
              (Reg 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\ServiceProvider' 'DnsPriority' 6), (Reg 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\ServiceProvider' 'NetbtPriority' 7)) }
    @{ Id='tcpdnsneg'; Cat='Tcp'; Title='Do not cache failed DNS lookups'
       Desc='If a server name fails to resolve once (for example while Wi-Fi reconnects), Windows tries again right away instead of remembering the failure for 15 minutes.'
       Regs=@((Reg 'HKLM:\SYSTEM\CurrentControlSet\Services\Dnscache\Parameters' 'NegativeCacheTime' 0), (Reg 'HKLM:\SYSTEM\CurrentControlSet\Services\Dnscache\Parameters' 'NetFailureCacheTime' 0),
              (Reg 'HKLM:\SYSTEM\CurrentControlSet\Services\Dnscache\Parameters' 'NegativeSOACacheTime' 0)) }

    # ---- more privacy / bloat
    @{ Id='consumer'; Cat='Priv'; Rec=$true; Title='Stop Windows installing promoted apps'
       Desc='Turns off "Microsoft consumer experiences": no more Candy Crush, TikTok and other sponsored apps appearing in Start after updates.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent' 'DisableWindowsConsumerFeatures' 1)) }
    @{ Id='spotlight'; Cat='Priv'; Title='Disable Windows Spotlight'
       Desc='No rotating Bing pictures, tips or "Like what you see?" on the lock screen and desktop.'
       Regs=@((Reg 'HKCU:\Software\Policies\Microsoft\Windows\CloudContent' 'DisableWindowsSpotlightFeatures' 1)) }
    @{ Id='settingsads'; Cat='Priv'; Rec=$true; Title='Disable suggestions in Settings and nag screens'
       Desc='Removes suggested content in the Settings app and the "Let''s finish setting up your device" screen after updates.'
       Regs=@((Reg $CDM 'SubscribedContent-338393Enabled' 0), (Reg $CDM 'SubscribedContent-353694Enabled' 0), (Reg $CDM 'SubscribedContent-353696Enabled' 0),
              (Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\UserProfileEngagement' 'ScoobeSystemSettingEnabled' 0)) }
    @{ Id='accountnag'; Cat='Priv'; Rec=$true; Title='Disable Microsoft account nags in Start'
       Desc='Stops Start showing "Sign in with a Microsoft account" and backup reminders.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'Start_AccountNotifications' 0)) }
    @{ Id='apptrack'; Cat='Priv'; Title='Disable app launch tracking'
       Desc='Windows stops recording which apps you open (used to rank Start and search results).'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'Start_TrackProgs' 0)) }
    @{ Id='inking'; Cat='Priv'; Rec=$true; Title='Disable typing and inking data collection'
       Desc='Stops Windows collecting what you type and write to "improve" suggestions and send it to Microsoft.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\InputPersonalization' 'RestrictImplicitTextCollection' 1), (Reg 'HKCU:\Software\Microsoft\InputPersonalization' 'RestrictImplicitInkCollection' 1),
              (Reg 'HKCU:\Software\Microsoft\InputPersonalization\TrainedDataStore' 'HarvestContacts' 0), (Reg 'HKCU:\Software\Microsoft\Input\TIPC' 'Enabled' 0)) }
    @{ Id='speech'; Cat='Priv'; Rec=$true; Title='Disable online speech recognition'
       Desc='Your voice is no longer sent to Microsoft for dictation. Discord and game voice chat are not affected.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Speech_OneCore\Settings\OnlineSpeechPrivacy' 'HasAccepted' 0)) }
    @{ Id='ceip'; Cat='Priv'; Rec=$true; Title='Disable Customer Experience Program and app telemetry'
       Desc='Turns off the old CEIP, the application compatibility telemetry and the inventory collector that scan your programs in the background.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Policies\Microsoft\SQMClient\Windows' 'CEIPEnable' 0), (Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\AppCompat' 'AITEnable' 0),
              (Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\AppCompat' 'DisableInventory' 1)) }
    @{ Id='teletasks'; Cat='Priv'; Rec=$true; Title='Disable telemetry scheduled tasks'
       Desc='Turns off the background tasks that scan your PC and upload compatibility and usage data (Compatibility Appraiser, CEIP, disk diagnostics, feedback).'
       Check={ $x = @(Get-TeleTaskOn); $x.Count -and $x -notcontains $true }
       Apply={ $x = @(Get-TeleTasks); if (-not $x) { throw 'None of these tasks exist on this PC.' }
               $on = @($x | Where-Object State -ne 'Disabled' | ForEach-Object { "$($_.TaskPath)|$($_.TaskName)" })
               $x | Disable-ScheduledTask -ErrorAction SilentlyContinue | Out-Null; $on }
       Revert={ param($prev) foreach ($p in @($prev)) { $a = "$p" -split '\|'; Enable-ScheduledTask -TaskPath $a[0] -TaskName $a[1] -ErrorAction SilentlyContinue | Out-Null } } }
    @{ Id='cortana'; Cat='Priv'; Rec=$true; Title='Disable Cortana and cloud search'
       Desc='Turns off Cortana and stops Windows Search using your Microsoft account and the cloud.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Search' 'AllowCortana' 0), (Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Search' 'AllowCloudSearch' 0)) }
    @{ Id='copilotbtn'; Cat='Priv'; Title='Hide the Copilot button'
       Desc='Removes the Copilot button from the taskbar.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'ShowCopilotButton' 0)) }
    @{ Id='clipcloud'; Cat='Priv'; Title='Disable clipboard sync across devices'
       Desc='What you copy is no longer uploaded to sync with your other devices. Local clipboard history (Win+V) still works.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' 'AllowCrossDeviceClipboard' 0)) }
    @{ Id='edgetrack'; Cat='Priv'; Rec=$true; Title='Microsoft Edge: less tracking and clutter'
       Desc='Turns off Edge''s diagnostic data, personalization reporting, shopping assistant and "recommended" pop-ups.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'DiagnosticData' 0), (Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'PersonalizationReportingEnabled' 0),
              (Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'EdgeShoppingAssistantEnabled' 0), (Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'ShowRecommendationsEnabled' 0)) }
    @{ Id='appaccess'; Cat='Priv'; Level='Advanced'; Title='Block apps from your contacts, calendar, email and call history'
       Desc='Store apps can no longer read these. Mail, People and Phone Link stop syncing them. Camera and microphone are left alone so Discord keeps working.'
       Regs=@(foreach ($c in 'contacts', 'appointments', 'email', 'phoneCallHistory', 'chat', 'userAccountInformation') { Reg "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\$c" 'Value' 'Deny' 'String' }) }
    @{ Id='mapsupd'; Cat='Priv'; Title='Disable automatic map downloads'
       Desc='Stops Windows downloading and updating offline maps in the background.'
       Regs=@((Reg 'HKLM:\SYSTEM\Maps' 'AutoUpdateEnabled' 0)) }
    @{ Id='findmydev'; Cat='Priv'; Level='Advanced'; Title='Disable Find my device'
       Desc='Your PC no longer reports its location to your Microsoft account. You cannot find it if it is stolen.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Policies\Microsoft\FindMyDevice' 'AllowFindMyDevice' 0)) }
    # audio
    @{ Id='duckoff'; Cat='Audio'; Rec=$true; Title='No volume drop during voice calls'
       Desc='Windows lowers other sounds by 80% when it detects a call (Discord, Teams, Xbox app). Your game stays at full volume.'
       Regs=@((Reg 'HKCU:\Software\Microsoft\Multimedia\Audio' 'UserDuckingPreference' 3)) }
    @{ Id='audiomm'; Cat='Audio'; Rec=$true; Title='Audio scheduled at high priority'
       Desc='Gives the Windows audio engine high priority in the multimedia scheduler, so sound does not crackle when a game loads the CPU.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Audio' 'Scheduling Category' 'High' 'String'), (Reg 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Audio' 'SFIO Priority' 'High' 'String')) }
    @{ Id='startsound'; Cat='Audio'; Title='Silent Windows startup'
       Desc='No startup sound when Windows starts.'
       Regs=@((Reg 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Authentication\LogonUI\BootAnimation' 'DisableStartupSound' 1)) }
    @{ Id='btabsvol'; Cat='Audio'; Level='Advanced'; Restart='Restart'; Title='Separate Bluetooth headphone volume'
       Desc='Turns off Bluetooth absolute volume, so Windows and your headphones each keep their own volume. Fixes headsets that are too quiet or jump to full volume.'
       Regs=@((Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\Bluetooth\Audio\AVRCP\CT' 'DisableAbsoluteVolume' 1)) }
    # storage
    @{ Id='trimon'; Cat='Disk'; Rec=$true; Title='TRIM on for SSDs'
       Desc='Windows tells your SSDs which blocks are free, so they stay fast and last longer. On by default; some old tweak tools turn it off.'
       Regs=@((Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' 'DisableDeleteNotification' 0)) }
    @{ Id='lastaccess'; Cat='Disk'; Rec=$true; Restart='Restart'; Title='No last-access time stamps'
       Desc='Stops NTFS writing the time to every file you open: less disk writing, a little faster on hard disks.'
       Regs=@((Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' 'NtfsDisableLastAccessUpdate' 0x80000001)) }
    @{ Id='8dot3'; Cat='Disk'; Level='Advanced'; Restart='Restart'; Title='No short 8.3 file names'
       Desc='Windows also makes an old DOS-style short name (like PROGRA~1) for every new file. Without it, creating files in big folders is faster. Existing names stay.'
       Regs=@((Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' 'NtfsDisable8dot3NameCreation' 1)) }
    @{ Id='hibernate'; Cat='Disk'; Title='Turn off hibernation (frees disk space)'
       Desc='Deletes hiberfil.sys, which takes several GB. Also turns off Fast startup. Skip this on a laptop you hibernate.'
       Check={ (Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' 'HibernateEnabled').Value -eq 0 }
       Apply={ $prev = "$((Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' 'HibernateEnabled').Value)"; $o = powercfg /hibernate off; if ($LASTEXITCODE) { throw "powercfg refused: $o" }; $prev }
       Revert={ param($prev) if ($prev -ne '0') { $o = powercfg /hibernate on; if ($LASTEXITCODE) { throw "powercfg refused: $o" } } } }
    # services (Start = 4: disabled; Undo restores the original start type)
    (New-SvcTweak 'svcfax' 'Fax' 'Disable Fax' 'Fax machine support. Nobody games with a fax.' $true)
    (New-SvcTweak 'svcmaps' 'MapsBroker' 'Disable Downloaded Maps Manager' 'Keeps offline maps for the Windows Maps app up to date in the background.' $true)
    (New-SvcTweak 'svcdemo' 'RetailDemo' 'Disable Retail Demo' 'The store-display demo mode. Never used at home.' $true)
    (New-SvcTweak 'svcremreg' 'RemoteRegistry' 'Disable Remote Registry' 'Lets other computers on the network edit this PC''s registry. Off is safer.' $true)
    (New-SvcTweak 'svcparental' 'WpcMonSvc' 'Disable Parental Controls' 'Only needed if a Microsoft Family account limits this PC.' $true)
    (New-SvcTweak 'svcpay' 'SEMgrSvc' 'Disable Payments and NFC' 'Tap-to-pay and NFC payments. Desktops have no NFC.' $true)
    (New-SvcTweak 'svcwallet' 'WalletService' 'Disable Wallet service' 'Microsoft Wallet, used by nothing on a gaming PC.' $true)
    (New-SvcTweak 'svclinks' 'TrkWks' 'Disable Distributed Link Tracking' 'Keeps shortcuts to files on other network PCs working when files move. Not needed at home.' $true)
    (New-SvcTweak 'svcinsider' 'wisvc' 'Disable Windows Insider service' 'Only needed for Windows Insider preview builds. Leave it on if you are an Insider.' $false)
    (New-SvcTweak 'svcphone' 'PhoneSvc' 'Disable Phone service' 'Phone calls through Phone Link. Leave it on if you take calls on the PC.' $false)
    (New-SvcTweak 'svchotspot' 'icssvc' 'Disable Mobile Hotspot' 'Sharing this PC''s internet as a Wi-Fi hotspot.' $false)
    (New-SvcTweak 'svcsmartcard' @('SCardSvr', 'ScDeviceEnum', 'SCPolicySvc') 'Disable Smart Card services' 'Smart card readers, mostly for work and government logins.' $false 'Advanced')
)

# ---------------------------------------------------------------- debloat (preinstalled Store apps)
# package name -> shown name. Groups decide the order on the page; names in $BloatCareful are never pre-selected.
$BloatGroups = [ordered]@{
    'Microsoft extras' = [ordered]@{
        'Microsoft.BingNews' = 'Microsoft News'; 'Microsoft.BingWeather' = 'Weather'; 'Microsoft.BingSearch' = 'Bing Search'; 'Microsoft.BingFinance' = 'Money'
        'Microsoft.BingSports' = 'Sports'; 'Microsoft.GetHelp' = 'Get Help'; 'Microsoft.Getstarted' = 'Tips'; 'Microsoft.MicrosoftSolitaireCollection' = 'Solitaire Collection'
        'Microsoft.People' = 'People'; 'Microsoft.ZuneVideo' = 'Movies & TV'; 'Microsoft.WindowsFeedbackHub' = 'Feedback Hub'; 'Microsoft.WindowsMaps' = 'Maps'
        'Microsoft.MicrosoftOfficeHub' = 'Microsoft 365 (Office) hub'; 'Microsoft.Todos' = 'Microsoft To Do'; 'Clipchamp.Clipchamp' = 'Clipchamp video editor'
        'Microsoft.PowerAutomateDesktop' = 'Power Automate'; 'Microsoft.549981C3F5F10' = 'Cortana'; 'Microsoft.MixedReality.Portal' = 'Mixed Reality Portal'
        'Microsoft.SkypeApp' = 'Skype'; 'Microsoft.Windows.DevHome' = 'Dev Home'; 'Microsoft.OutlookForWindows' = 'Outlook (new)'; 'Microsoft.Copilot' = 'Copilot app'
        'Microsoft.YourPhone' = 'Phone Link'; 'MicrosoftWindows.CrossDevice' = 'Cross Device (phone features)'; 'Microsoft.WindowsSoundRecorder' = 'Sound Recorder'
        'MicrosoftCorporationII.QuickAssist' = 'Quick Assist'; 'Microsoft.ZuneMusic' = 'Media Player'; 'Microsoft.Microsoft3DViewer' = '3D Viewer'; 'Microsoft.Print3D' = 'Print 3D'
        'Microsoft.MSPaint' = 'Paint 3D'; 'Microsoft.Office.OneNote' = 'OneNote for Windows 10'; 'Microsoft.Wallet' = 'Wallet'; 'Microsoft.Messaging' = 'Messaging'
        'Microsoft.OneConnect' = 'Mobile Plans'; 'Microsoft.WindowsAlarms' = 'Clock & Alarms'; 'Microsoft.MicrosoftStickyNotes' = 'Sticky Notes'; 'Microsoft.MicrosoftJournal' = 'Journal'
        'MicrosoftCorporationII.MicrosoftFamily' = 'Family Safety'; 'Microsoft.MicrosoftPCManager' = 'PC Manager'; 'Microsoft.WindowsCamera' = 'Camera'; 'Microsoft.Windows.Photos' = 'Photos'
        'Microsoft.BingTranslator' = 'Translator'; 'Microsoft.BingTravel' = 'Travel'; 'Microsoft.BingFoodAndDrink' = 'Food & Drink'; 'Microsoft.BingHealthAndFitness' = 'Health & Fitness'
        'Microsoft.News' = 'News'; 'microsoft.windowscommunicationsapps' = 'Mail and Calendar (old)'; 'Microsoft.Whiteboard' = 'Whiteboard'; 'Microsoft.NetworkSpeedTest' = 'Network Speed Test'
        'Microsoft.Office.Sway' = 'Sway'; 'Microsoft.StartExperiencesApp' = 'Start menu phone panel'; 'Microsoft.Edge.GameAssist' = 'Edge Game Assist'
        'MicrosoftWindows.Client.WebExperience' = 'Widgets board'; 'Microsoft.Windows.Ai.Copilot.Provider' = 'Copilot provider'; 'Microsoft.WindowsMaps.Offline' = 'Offline maps'
    }
    'Teams' = [ordered]@{ 'MicrosoftTeams' = 'Teams (personal)'; 'MSTeams' = 'Microsoft Teams' }
    'Xbox (needed for Game Pass, Xbox sign-in and Game Bar clips)' = [ordered]@{
        'Microsoft.GamingApp' = 'Xbox app'; 'Microsoft.XboxGamingOverlay' = 'Game Bar'; 'Microsoft.XboxGameOverlay' = 'Xbox Game Overlay'
        'Microsoft.XboxSpeechToTextOverlay' = 'Xbox speech-to-text'; 'Microsoft.XboxIdentityProvider' = 'Xbox Identity Provider'; 'Microsoft.Xbox.TCUI' = 'Xbox TCUI'
    }
    'Preinstalled third-party apps' = [ordered]@{
        'SpotifyAB.SpotifyMusic' = 'Spotify (Store)'; 'Disney.37853FC22B2CE' = 'Disney+'; '4DF9E0F8.Netflix' = 'Netflix'; 'AmazonVideo.PrimeVideo' = 'Prime Video'
        'BytedancePte.Ltd.TikTok' = 'TikTok'; 'Facebook.Facebook' = 'Facebook'; 'Facebook.InstagramBeta' = 'Instagram'; '9E2F88E3.Twitter' = 'X (Twitter)'
        '7EE7776C.LinkedInforWindows' = 'LinkedIn'; 'king.com.CandyCrushSaga' = 'Candy Crush Saga'; 'king.com.CandyCrushSodaSaga' = 'Candy Crush Soda Saga'
        'king.com.BubbleWitch3Saga' = 'Bubble Witch 3'; '5A894077.McAfeeSecurity' = 'McAfee Security'; 'AdobeSystemsIncorporated.AdobePhotoshopExpress' = 'Photoshop Express'
        'D5EA27B7.Duolingo-LearnLanguagesforFree' = 'Duolingo'; 'A278AB0D.MarchofEmpires' = 'March of Empires'; 'GAMELOFTSA.Asphalt8Airborne' = 'Asphalt 8'
        'Amazon.com.Amazon' = 'Amazon'; 'PandoraMediaInc.29680B314EFC2' = 'Pandora'
        'king.com.FarmHeroesSaga' = 'Farm Heroes Saga'; 'ShazamEntertainmentLtd.Shazam' = 'Shazam'; 'Flipboard.Flipboard' = 'Flipboard'; 'Fitbit.FitbitCoach' = 'Fitbit Coach'
        'Playtika.CaesarsSlotsFreeCasino' = 'Caesars Slots'; 'PricelinePartnerNetwork.Booking.comBigsavingsonhot' = 'Booking.com'; 'DolbyLaboratories.DolbyAccess' = 'Dolby Access'
        'Microsoft.MinecraftEducationEdition' = 'Minecraft Education'; 'WinZipComputing.WinZipUniversal' = 'WinZip'; 'ActiproSoftwareLLC.562882FEEB491' = 'Code Writer'
    }
    'PC maker apps (some control fans, battery or keyboard lights)' = [ordered]@{
        'DellInc.DellSupportAssistforPCs' = 'Dell SupportAssist'; 'DellInc.DellDigitalDelivery' = 'Dell Digital Delivery'; 'DellInc.PartnerPromo' = 'Dell offers'
        'AD2F1837.HPSupportAssistant' = 'HP Support Assistant'; 'AD2F1837.HPJumpStarts' = 'HP JumpStarts'; 'AD2F1837.myHP' = 'myHP'; 'AD2F1837.HPPrivacySettings' = 'HP Privacy Settings'
        'E046963F.LenovoCompanion' = 'Lenovo Vantage'; 'E0469640.LenovoUtility' = 'Lenovo Utility'; 'B9ECED6F.ArmouryCrate' = 'Armoury Crate'; 'B9ECED6F.MyASUS' = 'MyASUS'
        'AcerIncorporated.AcerCareCenterS' = 'Acer Care Center'; 'AcerIncorporated.QuickAccess' = 'Acer Quick Access'
    }
}
$BloatApps = [ordered]@{}; foreach ($g in $BloatGroups.Values) { foreach ($k in $g.Keys) { $BloatApps[$k] = $g[$k] } }
$BloatCareful = @{ 'Microsoft.WindowsCamera' = 'Needed for the webcam in most apps'; 'Microsoft.Windows.Photos' = 'Opens your pictures'; 'Microsoft.MicrosoftStickyNotes' = 'Your notes sync back if you reinstall'
    'Microsoft.WindowsAlarms' = 'Timers and alarms'; 'Microsoft.ZuneMusic' = 'Plays music and video files'; 'MicrosoftCorporationII.QuickAssist' = 'Used for remote help'
    'Microsoft.GamingApp' = 'Game Pass PC games'; 'Microsoft.XboxGamingOverlay' = 'Win+G clips, FPS overlay'; 'Microsoft.XboxGameOverlay' = 'Some games need it'
    'Microsoft.XboxIdentityProvider' = 'Xbox / Microsoft account sign-in in games'; 'Microsoft.Xbox.TCUI' = 'Xbox friends and invites in games'; 'Microsoft.XboxSpeechToTextOverlay' = 'Party chat captions'
    'MicrosoftWindows.Client.WebExperience' = 'Also the taskbar weather'; 'DolbyLaboratories.DolbyAccess' = 'Dolby Atmos for headphones'
    'E046963F.LenovoCompanion' = 'Battery and fan modes on Lenovo laptops'; 'B9ECED6F.ArmouryCrate' = 'Fan, RGB and performance modes on ASUS'; 'B9ECED6F.MyASUS' = 'Battery care and drivers on ASUS'
    'AD2F1837.myHP' = 'Performance and fan modes on HP'; 'AcerIncorporated.AcerCareCenterS' = 'Acer drivers and updates'; 'AD2F1837.HPSupportAssistant' = 'HP driver updates'
    'DellInc.DellSupportAssistforPCs' = 'Dell driver updates' }

# ---------------------------------------------------------------- startup apps + game boost
function Get-StartupItems {
    # the same sources Task Manager lists; shortcut: Store-app startup tasks (Teams, Spotify Store) are not listed, add if users ask
    $cv = 'Software\Microsoft\Windows\CurrentVersion'; $ap = "$cv\Explorer\StartupApproved"
    $sources = @(
        @{ Key = "HKCU:\$cv\Run";                         Approved = "HKCU:\$ap\Run";   Label = 'This user' }
        @{ Key = "HKLM:\$cv\Run";                         Approved = "HKLM:\$ap\Run";   Label = 'All users' }
        @{ Key = "HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run"; Approved = "HKLM:\$ap\Run32"; Label = 'All users' }
        @{ Folder = [Environment]::GetFolderPath('Startup');       Approved = "HKCU:\$ap\StartupFolder"; Label = 'Startup folder' }
        @{ Folder = [Environment]::GetFolderPath('CommonStartup'); Approved = "HKLM:\$ap\StartupFolder"; Label = 'Startup folder (all users)' }
    )
    foreach ($s in $sources) {
        $a = Get-Item -LiteralPath $s.Approved -ErrorAction SilentlyContinue
        $entries = if ($s.Key) {
            $k = Get-Item -LiteralPath $s.Key -ErrorAction SilentlyContinue
            if ($k) { foreach ($n in $k.GetValueNames()) { if ($n) { @{ Name = $n; Command = "$($k.GetValue($n))" } } } }
        } else {
            Get-ChildItem -LiteralPath $s.Folder -File -ErrorAction SilentlyContinue | Where-Object Name -ne 'desktop.ini' | ForEach-Object { @{ Name = $_.Name; Command = $_.FullName } }
        }
        foreach ($e in $entries) {
            $flag = $null; if ($a) { $flag = $a.GetValue($e.Name) }   # assigned directly: an if-block output would unroll the byte array
            [pscustomobject]@{ Name = $e.Name; Command = $e.Command; Label = $s.Label; Approved = $s.Approved
                               Enabled = -not ($flag -and ($flag[0] -band 1)) }   # odd first byte (3, 1, 7) = disabled, as Task Manager writes it
        }
    }
}
function Set-StartupItem($Item, [bool]$On) {
    $bytes = New-Object byte[] 12
    $bytes[0] = if ($On) { 2 } else { 3 }   # the same flag Task Manager writes
    Set-RegValue $Item.Approved $Item.Name $bytes 'Binary'
}

$Ifeo = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options'
$PrioNames = @{ 3 = 'High'; 6 = 'Above normal' }
function Get-Boosted {
    foreach ($k in (Get-ChildItem $Ifeo -ErrorAction SilentlyContinue)) {
        $v = Get-RegValue "$Ifeo\$($k.PSChildName)\PerfOptions" 'CpuPriorityClass'
        if ($v) { [pscustomobject]@{ Exe = $k.PSChildName; Prio = [int]$v.Value } }
    }
}
function Add-Boost([string]$Exe, [int]$Prio) {
    if ($Exe -notmatch '^[A-Za-z0-9_\-\. ]+\.exe$') { throw 'Enter a program file name such as game.exe (no folders).' }
    Set-RegValue "$Ifeo\$Exe\PerfOptions" 'CpuPriorityClass' $Prio 'DWord'
}

# ---------------------------------------------------------------- background work (runs off the UI thread)
# returns "OK|<time>" (new point), "RECENT|<time>" (one from the last 24 h exists) or "ERR: ..."
$RestoreWork = {
    param($o)
    try {
        if ($o -and $o.SkipIfRecent) {
            $last = Get-ComputerRestorePoint -ErrorAction SilentlyContinue | Where-Object Description -like 'Hype Tweaks*' | Sort-Object SequenceNumber | Select-Object -Last 1
            if ($last) {
                $d = [Management.ManagementDateTimeConverter]::ToDateTime($last.CreationTime)
                if (((Get-Date) - $d).TotalHours -lt 24) { return "RECENT|$($d.ToString('g'))" }
            }
        }
        Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction Stop
        New-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore' -Name SystemRestorePointCreationFrequency -Value 0 -PropertyType DWord -Force | Out-Null
        Checkpoint-Computer -Description 'Hype Tweaks backup' -RestorePointType MODIFY_SETTINGS -ErrorAction Stop
        "OK|$((Get-Date).ToString('g'))"
    } catch { "ERR: $($_.Exception.Message)" }
}

# hardware sampler: runs on its own thread, publishes into a synchronized hashtable every 2 s
$Sensors = [hashtable]::Synchronized(@{ Run = $true })
$SensorWork = {
    param($S)
    $luidRx = 'luid_0x[0-9A-Fa-f]+_0x[0-9A-Fa-f]+'
    $counters = @{}
    $smi = @("$env:windir\System32\nvidia-smi.exe", "$env:ProgramFiles\NVIDIA Corporation\NVSMI\nvidia-smi.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
    $i = 0
    do {
        try {
            $names = @((New-Object Diagnostics.PerformanceCounterCategory('GPU Engine')).GetInstanceNames() | Where-Object { $_ -like '*engtype_3D' })
            $perLuid = @{}
            foreach ($n in $names) {
                if (-not $counters[$n]) { $counters[$n] = New-Object Diagnostics.PerformanceCounter('GPU Engine', 'Utilization Percentage', $n, $true) }
                $l = [regex]::Match($n, $luidRx).Value
                $perLuid[$l] = $perLuid[$l] + $counters[$n].NextValue()
            }
            foreach ($k in @($counters.Keys)) { if ($names -notcontains $k) { $counters[$k].Dispose(); $counters.Remove($k) } }
            $S.Gpu = [math]::Min(100, ($perLuid.Values | Measure-Object -Maximum).Maximum)
        } catch { $S.Gpu = $null }
        try {
            $mnames = @((New-Object Diagnostics.PerformanceCounterCategory('GPU Adapter Memory')).GetInstanceNames())
            $S.Vram = ($mnames | ForEach-Object {
                if (-not $counters["mem:$_"]) { $counters["mem:$_"] = New-Object Diagnostics.PerformanceCounter('GPU Adapter Memory', 'Dedicated Usage', $_, $true) }
                $counters["mem:$_"].RawValue } | Measure-Object -Maximum).Maximum
        } catch { $S.Vram = $null }
        if ($smi) {
            try {   # no console window: this runs every 2 s
                $psi = New-Object Diagnostics.ProcessStartInfo($smi, '--query-gpu=temperature.gpu,fan.speed --format=csv,noheader,nounits')
                $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
                $p = [Diagnostics.Process]::Start($psi); $o = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
                $f = ($o -split "`n")[0] -split ','
                $S.GpuTemp = [double]$f[0].Trim()
                $S.GpuFan = if ($f.Count -gt 1 -and $f[1].Trim() -match '^\d+$') { [int]$f[1].Trim() } else { $null }   # [N/A] on some cards
            } catch { $S.GpuTemp = $null; $S.GpuFan = $null }
        }
        if ($i % 5 -eq 0) {   # ACPI thermal zone: the only CPU-area sensor Windows exposes without a vendor driver
            try {
                $z = Get-CimInstance -Namespace root/wmi -ClassName MSAcpi_ThermalZoneTemperature -ErrorAction Stop | Measure-Object CurrentTemperature -Maximum
                $S.CpuTemp = [math]::Round($z.Maximum / 10 - 273.15, 1)
            } catch { $S.CpuTemp = $null }
        }
        $S.Tick = $i++
        if (-not $S.Once) { Start-Sleep -Seconds 2 }
    } while ($S.Run -and -not $S.Once)
}

# drivers & updates check (Windows Update search takes 10-60 s, so it runs off the UI thread)
$UpdateWork = {
    $r = [ordered]@{}
    $r.Gpus = @(Get-CimInstance Win32_VideoController | Where-Object { $_.Name -notmatch 'Virtual|Basic Display|Remote|Parsec|Mirage|Citrix' } | ForEach-Object {
        [ordered]@{ Name = $_.Name; Version = $_.DriverVersion; Age = $(if ($_.DriverDate) { [int]((Get-Date) - $_.DriverDate).TotalDays } else { $null }) } })
    $r.BadDevices = @(Get-CimInstance Win32_PnPEntity | Where-Object { $_.ConfigManagerErrorCode -and $_.ConfigManagerErrorCode -ne 22 } | ForEach-Object { "$($_.Name)" })
    $hf = Get-HotFix -ErrorAction SilentlyContinue | Where-Object InstalledOn | Sort-Object InstalledOn -Descending | Select-Object -First 1
    $r.LastUpdateDays = $(if ($hf) { [int]((Get-Date) - $hf.InstalledOn).TotalDays } else { $null })
    $r.RebootPending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') -or
                       (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending')
    try {
        $res = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher().Search("IsInstalled=0 and IsHidden=0 and Type='Software'")
        $r.Pending = @(for ($i = 0; $i -lt $res.Updates.Count; $i++) { $res.Updates.Item($i).Title })
    } catch { $r.PendingError = $_.Exception.Message }
    $r | ConvertTo-Json -Depth 4 -Compress
}
$PingWork = {
    param($o)
    $p = New-Object Net.NetworkInformation.Ping
    foreach ($h in $o.Hosts) {
        $times = @(); $lost = 0
        for ($i = 0; $i -lt $o.Count; $i++) {
            try { $r = $p.Send($h, 1000); if ($r.Status -eq 'Success') { $times += [int]$r.RoundtripTime } else { $lost++ } } catch { $lost++ }
            Start-Sleep -Milliseconds 120
        }
        if ($times) {
            $j = 0; for ($i = 1; $i -lt $times.Count; $i++) { $j += [math]::Abs($times[$i] - $times[$i - 1]) }
            if ($times.Count -gt 1) { $j = $j / ($times.Count - 1) }
            $m = $times | Measure-Object -Average -Minimum -Maximum
            '{0,-20} avg {1,4:N0} ms  min {2,4} ms  max {3,4} ms  jitter {4,5:N1} ms  loss {5,3:N0}%' -f $h, $m.Average, $m.Minimum, $m.Maximum, $j, (100 * $lost / $o.Count)
        } else { '{0,-20} unreachable (100% loss)' -f $h }
    }
}
$DnsBenchWork = {
    param($o)
    $domains = 'google.com', 'youtube.com', 'discord.com', 'steampowered.com', 'microsoft.com', 'amazon.com', 'riotgames.com', 'epicgames.com'
    $res = foreach ($s in $o.GetEnumerator()) {
        $t = foreach ($d in $domains) {
            $sw = [Diagnostics.Stopwatch]::StartNew()
            try { Resolve-DnsName $d -Server $s.Value -DnsOnly -NoHostsFile -QuickTimeout -Type A -ErrorAction Stop | Out-Null; $sw.ElapsedMilliseconds } catch { 2000 }
        }
        [pscustomobject]@{ Name = $s.Key; Server = $s.Value; Ms = ($t | Measure-Object -Average).Average }
    }
    $res = $res | Sort-Object Ms
    $res | ForEach-Object { '{0,-12} {1,-16} {2,6:N0} ms' -f $_.Name, $_.Server, $_.Ms }
    ''
    "Fastest: $($res[0].Name)"
}
# full system details for the System page: JSON of sections, each an ordered list of label -> value
$SysWork = {
    $sec = [ordered]@{}
    $bad = 'Virtual|Basic Display|Remote|Parsec|Mirage|Citrix'
    try {
        $os = Get-CimInstance Win32_OperatingSystem; $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
        $up = (Get-Date) - $os.LastBootUpTime
        $sec.Windows = [ordered]@{ Edition = $os.Caption -replace 'Microsoft ', ''; Version = "$($cv.DisplayVersion) (build $($os.BuildNumber).$($cv.UBR))"
            Installed = $os.InstallDate.ToString('d'); 'Last start' = "$($os.LastBootUpTime.ToString('g'))  ($($up.Days)d $($up.Hours)h $($up.Minutes)m ago)"
            'Computer name' = $env:COMPUTERNAME; 'Signed in as' = $env:USERNAME; Architecture = $os.OSArchitecture }
    } catch { }
    try {
        $c = Get-CimInstance Win32_Processor -Property Name, NumberOfCores, NumberOfLogicalProcessors, MaxClockSpeed, CurrentClockSpeed, L2CacheSize, L3CacheSize, SocketDesignation, VirtualizationFirmwareEnabled | Select-Object -First 1
        $sec.Processor = [ordered]@{ Model = $c.Name.Trim(); Cores = "$($c.NumberOfCores) cores / $($c.NumberOfLogicalProcessors) threads"
            'Clock' = "$($c.MaxClockSpeed) MHz base, $($c.CurrentClockSpeed) MHz now"; 'L2 cache' = '{0:N0} KB' -f $c.L2CacheSize; 'L3 cache' = '{0:N0} MB' -f ($c.L3CacheSize / 1024)
            Socket = $c.SocketDesignation; Virtualization = $(if ($c.VirtualizationFirmwareEnabled) { 'On in BIOS' } else { 'Off in BIOS, or in use by Hyper-V' }) }
    } catch { }
    try {
        $bb = Get-CimInstance Win32_BaseBoard; $bios = Get-CimInstance Win32_BIOS
        $sb = try { if (Confirm-SecureBootUEFI -ErrorAction Stop) { 'On' } else { 'Off' } } catch { if ($_.Exception -is [UnauthorizedAccessException]) { 'Unknown (needs admin)' } else { 'Not supported (legacy BIOS mode)' } }
        $tpm = try { $t = Get-CimInstance -Namespace root/cimv2/Security/MicrosoftTpm -ClassName Win32_Tpm -ErrorAction Stop; if ($t) { "Yes, version $(("$($t.SpecVersion)" -split ',')[0])" } else { 'Not found' } } catch { 'Unknown (needs admin)' }
        $sec.Motherboard = [ordered]@{ Model = "$($bb.Manufacturer) $($bb.Product)".Trim(); BIOS = "$($bios.Manufacturer) $($bios.SMBIOSBIOSVersion) ($($bios.ReleaseDate.ToString('d')))"
            'Secure Boot' = $sb; TPM = $tpm }
    } catch { }
    try {
        $m = @(Get-CimInstance Win32_PhysicalMemory); $slots = (Get-CimInstance Win32_PhysicalMemoryArray | Measure-Object MemoryDevices -Sum).Sum
        $types = @{ 20 = 'DDR'; 21 = 'DDR2'; 24 = 'DDR3'; 26 = 'DDR4'; 34 = 'DDR5' }
        $mem = [ordered]@{ Total = '{0:N0} GB in {1} of {2} slots' -f (($m | Measure-Object Capacity -Sum).Sum / 1GB), $m.Count, $slots }
        if ($m) { $mem.Type = "$($types[[int]$m[0].SMBIOSMemoryType]) running at $(($m | Measure-Object ConfiguredClockSpeed -Minimum).Minimum) MT/s (rated $(($m | Measure-Object Speed -Maximum).Maximum))" }
        foreach ($x in $m) { $mem["$($x.DeviceLocator)"] = '{0:N0} GB  {1}  {2}' -f ($x.Capacity / 1GB), "$($x.Manufacturer)".Trim(), "$($x.PartNumber)".Trim() }
        $sec.Memory = $mem
    } catch { }
    try {
        $g = [ordered]@{}; $cls = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
        foreach ($v in Get-CimInstance Win32_VideoController | Where-Object { $_.Name -notmatch $bad }) {
            $vram = (Get-ChildItem $cls -ErrorAction SilentlyContinue | Get-ItemProperty -ErrorAction SilentlyContinue | Where-Object DriverDesc -eq $v.Name | Select-Object -First 1).'HardwareInformation.qwMemorySize'
            $g[$v.Name] = "Driver $($v.DriverVersion) from $($v.DriverDate.ToString('d'))" + $(if ($vram) { ', {0:N0} GB VRAM' -f ([double]$vram / 1GB) }) +
                $(if ($v.CurrentHorizontalResolution) { ", $($v.CurrentHorizontalResolution) x $($v.CurrentVerticalResolution) @ $($v.CurrentRefreshRate) Hz" })
        }
        $sec.Graphics = $g
    } catch { }
    try {
        $d = [ordered]@{}; $i = 0
        foreach ($mon in Get-CimInstance -Namespace root/wmi -ClassName WmiMonitorID -ErrorAction Stop) {
            $n = -join [char[]]@($mon.UserFriendlyName | Where-Object { $_ }); $mf = -join [char[]]@($mon.ManufacturerName | Where-Object { $_ })
            $d["Screen $((++$i))"] = "$(if ($n) { $n } else { 'Unknown model' }) by $mf, made $($mon.YearOfManufacture)"
        }
        if ($d.Count) { $sec.Displays = $d }
    } catch { }
    try {
        $st = [ordered]@{}
        foreach ($p in Get-PhysicalDisk) { $st[$p.FriendlyName] = '{0:N0} GB {1} {2}, health: {3}' -f ($p.Size / 1GB), $p.BusType, $p.MediaType, $p.HealthStatus }
        foreach ($v in Get-Volume | Where-Object { $_.DriveLetter -and $_.Size }) { $st["Drive $($v.DriveLetter):"] = '{0:N0} GB free of {1:N0} GB ({2})' -f ($v.SizeRemaining / 1GB), ($v.Size / 1GB), $v.FileSystem }
        $sec.Storage = $st
    } catch { }
    try {
        $n = [ordered]@{}
        foreach ($a in Get-NetAdapter -Physical -ErrorAction Stop | Where-Object Status -eq 'Up') {
            $ip = Get-NetIPConfiguration -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue
            $n[$a.Name] = "$($a.InterfaceDescription), $($a.LinkSpeed)"
            $n["$($a.Name) address"] = "IP $(@($ip.IPv4Address.IPAddress) -join ', '), gateway $($ip.IPv4DefaultGateway.NextHop), DNS $(@($ip.DNSServer | Where-Object AddressFamily -eq 2 | ForEach-Object ServerAddresses) -join ', ')"
            $n["$($a.Name) MAC"] = $a.MacAddress
        }
        $sec.Network = $n
    } catch { }
    try { $au = [ordered]@{}; $i = 0; foreach ($s in Get-CimInstance Win32_SoundDevice) { $au["Device $((++$i))"] = $s.Name }; if ($au.Count) { $sec.Audio = $au } } catch { }
    try { $b = Get-CimInstance Win32_Battery | Select-Object -First 1; if ($b) { $sec.Battery = [ordered]@{ Charge = "$($b.EstimatedChargeRemaining)%"; Status = $(if ($b.BatteryStatus -eq 2) { 'Plugged in' } else { 'On battery' }) } } } catch { }
    $sec | ConvertTo-Json -Depth 4 -Compress
}
# internet speed test against Cloudflare's public speed endpoints; returns JSON or "ERR: ..."
# who and where: your ISP and the Cloudflare server the test runs against
$SpeedMetaWork = {
    try {
        $w = New-Object Net.WebClient; $w.Headers['Referer'] = 'https://speed.cloudflare.com/'; $w.Headers['User-Agent'] = 'HypeTweaks'
        $m = $w.DownloadString('https://speed.cloudflare.com/meta') | ConvertFrom-Json
        @{ Isp = $m.asOrganization; Server = "$($m.colo.city) ($($m.colo.iata))"; Where = "$($m.city), $($m.country)" } | ConvertTo-Json -Compress
    } catch { '' }
}
$SpeedFile = Join-Path $DataDir 'speed.json'
function Get-LagGrade([double]$Idle, [double]$Loaded) {   # bufferbloat grade: how much ping rises while the line is busy
    $d = [math]::Max(0, $Loaded - $Idle)
    if ($d -lt 5) { 'A+', 'No lag spikes when the line is busy. Perfect for gaming.' } elseif ($d -lt 30) { 'A', 'Barely any extra lag when the line is busy.' }
    elseif ($d -lt 60) { 'B', 'Some extra lag when someone downloads or streams.' } elseif ($d -lt 200) { 'C', 'Noticeable lag spikes when the line is busy. Turn on SQM / QoS in your router if it has it.' }
    else { 'D', 'Big lag spikes when the line is busy (bufferbloat). Turn on SQM / QoS in your router, or avoid downloads while gaming.' }
}

# Fixer page: one-click repairs. Title, description, tag. Runs elevated off the UI thread.
$Fixes = [ordered]@{
    sfc      = 'Repair system files (SFC)', 'Scans every protected Windows file and replaces damaged ones. Fixes crashes, missing DLL errors and broken Windows features.', 'Takes 5-15 min'
    dism     = 'Repair the Windows image (DISM)', 'Downloads clean copies of damaged Windows components. Run this, then SFC again, if SFC says it could not fix everything.', 'Takes 5-20 min'
    chkdsk   = 'Check the system drive for errors', 'Scans the C: drive for file system errors while Windows runs. It only reports; nothing is changed.', 'Takes a few min'
    wu       = 'Reset Windows Update', 'Fixes updates that fail, hang or keep reinstalling. Stops the update services, moves their cache aside and starts them again.', ''
    explorer = 'Restart File Explorer', 'Fixes a frozen taskbar, Start menu or desktop without restarting the PC.', ''
    icons    = 'Rebuild icon and thumbnail cache', 'Fixes blank, wrong or broken icons. The taskbar disappears for a moment while Explorer restarts.', ''
    audio    = 'Fix no sound', 'Restarts the Windows audio services, reloads sound drivers that crashed, and unmutes your speakers or headset if they were muted or at 0 volume.', ''
    net      = 'Renew IP address', 'Releases and renews your IP address and flushes DNS. Fixes "no internet" after sleep or a router restart. You disconnect for a few seconds.', ''
    time     = 'Sync the clock', 'Resyncs the Windows clock with the internet. A wrong clock breaks logins, game launchers and secure websites.', ''
    store    = 'Reset Microsoft Store', 'Clears the Store cache. Fixes Store apps and downloads that will not start. The Store opens when it is done.', ''
    print    = 'Clear stuck print jobs', 'Empties the print queue and restarts the printer service.', ''
    netstack = 'Reset the network stack', 'Resets Winsock and TCP/IP to Windows defaults. Fixes "no internet" that Renew IP does not fix, often after a VPN or proxy app. Restart the PC after.', 'Needs a restart'
    search   = 'Fix Start menu search', 'Restarts Windows Search and the Start menu search box. Fixes typing in Start showing nothing or not finding apps.', ''
    bt       = 'Fix Bluetooth', 'Restarts the Bluetooth services. Fixes controllers and headsets that will not connect or keep dropping.', ''
}
$FixWork = {
    param($o)
    ${function:Invoke-Hidden} = [scriptblock]::Create($o.Hidden)   # the runspace does not see the app's functions
    # console tools print progress with \r and sfc writes UTF-16: keep only the readable result lines
    $tidy = { param($l) @($l -split '[\r\n]+' | ForEach-Object { ($_ -replace "`0", '').Trim() } | Where-Object { $_ -and $_ -notmatch '\d+(\.\d+)?\s*%' }) }
    $restartExplorer = { Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue; Start-Sleep 3; if (-not (Get-Process explorer -ErrorAction SilentlyContinue)) { Start-Process explorer.exe } }
    try {
        switch ($o.Id) {
            'sfc'    { & $tidy (Invoke-Hidden 'sfc.exe' @('/scannow')) | Select-Object -Last 4 }
            'dism'   { & $tidy (Invoke-Hidden 'dism.exe' @('/Online', '/Cleanup-Image', '/RestoreHealth')) | Select-Object -Last 4 }
            'chkdsk' { & $tidy (Invoke-Hidden 'chkdsk.exe' @("$env:SystemDrive", '/scan')) | Select-Object -Last 6 }
            'wu' {
                $svc = 'wuauserv', 'bits', 'cryptsvc', 'msiserver'
                Stop-Service $svc -Force -ErrorAction SilentlyContinue
                $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
                foreach ($p in "$env:windir\SoftwareDistribution", "$env:windir\System32\catroot2") {
                    try { if (Test-Path $p) { Rename-Item $p "$(Split-Path $p -Leaf).old-$stamp" -ErrorAction Stop; "Moved aside: $p" } } catch { "Could not move $p ($($_.Exception.Message))" }
                }
                Start-Service $svc -ErrorAction SilentlyContinue
                'Update services restarted. Open Windows Update and check for updates again.'
            }
            'explorer' { & $restartExplorer; 'File Explorer restarted.' }
            'icons' {
                Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue; Start-Sleep 1
                Get-ChildItem "$env:LOCALAPPDATA\IconCache.db", "$env:LOCALAPPDATA\Microsoft\Windows\Explorer\iconcache_*.db", "$env:LOCALAPPDATA\Microsoft\Windows\Explorer\thumbcache_*.db" -Force -ErrorAction SilentlyContinue |
                    Remove-Item -Force -ErrorAction SilentlyContinue
                Start-Sleep 2; if (-not (Get-Process explorer -ErrorAction SilentlyContinue)) { Start-Process explorer.exe }
                'Icon cache rebuilt. If some icons still look wrong, sign out and back in.'
            }
            'audio' {
                # 1. the two audio services must be set to start and be running (restarting the builder restarts Windows Audio with it)
                $before = try { [HT.Audio]::Default() } catch { $null }
                foreach ($n in 'AudioEndpointBuilder', 'Audiosrv') { Set-Service $n -StartupType Automatic -ErrorAction SilentlyContinue }
                Restart-Service AudioEndpointBuilder -Force -ErrorAction SilentlyContinue
                Start-Service Audiosrv -ErrorAction SilentlyContinue
                $deadline = (Get-Date).AddSeconds(15)
                while ((Get-Date) -lt $deadline -and @(Get-Service AudioEndpointBuilder, Audiosrv | Where-Object Status -ne 'Running').Count) { Start-Sleep -Milliseconds 300 }
                $down = @(Get-Service AudioEndpointBuilder, Audiosrv | Where-Object Status -ne 'Running' | ForEach-Object DisplayName)
                if ($down) { "Could not start: $($down -join ', '). Restart your PC; if it keeps happening, run Repair system files (SFC)." } else { 'Audio services restarted and set to start with Windows.' }
                # 2. sound devices whose driver crashed get turned off and on again (reloads the driver)
                $bad = @(Get-PnpDevice -Class AudioEndpoint, MEDIA -PresentOnly -ErrorAction SilentlyContinue | Where-Object Status -eq 'Error')
                foreach ($d in $bad) { $d | Disable-PnpDevice -Confirm:$false -ErrorAction SilentlyContinue; Start-Sleep 1; $d | Enable-PnpDevice -Confirm:$false -ErrorAction SilentlyContinue }
                if ($bad) { "Restarted $($bad.Count) sound device(s) with a driver problem: $(($bad.FriendlyName | Select-Object -Unique) -join ', ')." }
                # 3. the default playback device: must exist, not be muted, not be at 0 volume
                Start-Sleep 2
                $d = try { [HT.Audio]::Default() } catch { $null }
                if (-not $d) { 'No playback device found. Plug in your speakers or headset (or turn on Bluetooth), then pick it in the taskbar sound menu.' }
                else {
                    "Playing through: $($d[0])$(if ($before -and $before[0] -ne $d[0]) { " (was $($before[0]))" })."
                    if ($d[1] -eq '1') { [void][HT.Audio]::SetMute($false); 'It was muted: unmuted.' }
                    if ([int]$d[2] -lt 5) { [void][HT.Audio]::SetVolume(30); "Its volume was $($d[2])%: set to 30%." } else { "Volume: $($d[2])%." }
                    'If the sound comes out of the wrong device, pick the right one in the taskbar sound menu (speaker icon > arrow).'
                }
            }
            'net' {
                [void](Invoke-Hidden 'ipconfig.exe' @('/release')); [void](Invoke-Hidden 'ipconfig.exe' @('/renew')); [void](Invoke-Hidden 'ipconfig.exe' @('/flushdns'))
                $ip = (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.PrefixOrigin -eq 'Dhcp' } | Select-Object -First 1).IPAddress
                "IP address renewed$(if ($ip) { ": $ip" }). DNS cache flushed."
            }
            'time' {
                Set-Service w32time -StartupType Manual -ErrorAction SilentlyContinue; Start-Service w32time -ErrorAction SilentlyContinue
                & $tidy (Invoke-Hidden 'w32tm.exe' @('/resync', '/force'))
            }
            'store' { Start-Process wsreset.exe -WindowStyle Hidden -Wait; 'Microsoft Store cache cleared.' }
            'print' {
                Stop-Service Spooler -Force -ErrorAction Stop
                Remove-Item "$env:windir\System32\spool\PRINTERS\*" -Force -ErrorAction SilentlyContinue
                Start-Service Spooler -ErrorAction Stop; 'Print queue cleared.'
            }
            'netstack' {
                [void](Invoke-Hidden 'netsh.exe' @('winsock', 'reset')); [void](Invoke-Hidden 'netsh.exe' @('int', 'ip', 'reset'))
                'Winsock and TCP/IP reset. Restart your PC to finish.'
            }
            'search' {
                Restart-Service WSearch -Force -ErrorAction SilentlyContinue
                Stop-Process -Name SearchHost, SearchApp, StartMenuExperienceHost -Force -ErrorAction SilentlyContinue   # Windows starts them again on the next click
                "Windows Search restarted ($((Get-Service WSearch -ErrorAction SilentlyContinue).Status)). Click Start and search again."
            }
            'bt' {
                $svc = @(Get-Service bthserv, BthAvctpSvc, BTAGService -ErrorAction SilentlyContinue)
                if (-not $svc) { 'This PC has no Bluetooth services.' } else {
                    $svc | Restart-Service -Force -ErrorAction SilentlyContinue
                    "Restarted: $(($svc | ForEach-Object { "$($_.DisplayName) ($((Get-Service $_.Name).Status))" }) -join ', '). Turn the device off and on to reconnect."
                }
            }
            default { throw "unknown fix '$($o.Id)'" }
        }
    } catch { "ERROR: $($_.Exception.Message)" }
}
$CleanWork = {
    param($o)
    function Get-Size($items) { [double](($items | Where-Object { -not $_.PSIsContainer } | Measure-Object Length -Sum).Sum) }
    $L = $env:LOCALAPPDATA; $W = $env:windir
    $targets = [ordered]@{
        Temp    = @{ Label = 'User temp files';            Paths = @($env:TEMP) }
        WinTemp = @{ Label = 'Windows temp files';         Paths = @("$W\Temp") }
        Update  = @{ Label = 'Windows Update cache';       Paths = @("$W\SoftwareDistribution\Download") }
        Shader  = @{ Label = 'GPU shader caches';          Paths = @("$L\D3DSCache", "$L\NVIDIA\DXCache", "$L\NVIDIA\GLCache", "$L\AMD\DxCache", "$L\AMD\DxcCache", "$L\AMD\GLCache", "$L\Intel\ShaderCache") }
        Thumb   = @{ Label = 'Thumbnail cache';            Paths = @("$L\Microsoft\Windows\Explorer"); Filter = 'thumbcache_*.db' }
        Browser = @{ Label = 'Browser caches';             Paths = @(foreach ($b in 'Google\Chrome', 'Microsoft\Edge', 'BraveSoftware\Brave-Browser') { foreach ($c in 'Cache', 'Code Cache', 'GPUCache') { "$L\$b\User Data\*\$c" } }) + "$L\Mozilla\Firefox\Profiles\*\cache2" }
        DelivOpt = @{ Label = 'Delivery Optimization cache'; Paths = @("$W\ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization\Cache") }
        Dumps   = @{ Label = 'Crash dumps / error reports'; Paths = @("$L\CrashDumps", "$W\Minidump", "$W\LiveKernelReports", "$env:ProgramData\Microsoft\Windows\WER\ReportArchive", "$env:ProgramData\Microsoft\Windows\WER\ReportQueue") }
        Apps    = @{ Label = 'App & launcher caches';      Paths = @(foreach ($c in 'Cache', 'Code Cache', 'GPUCache') { "$env:APPDATA\discord\$c" }) + @("$L\Steam\htmlcache", "${env:ProgramFiles(x86)}\Steam\appcache\httpcache", "$L\EpicGamesLauncher\Saved\webcache*", "$L\Spotify\Data", "$L\Battle.net\BrowserCache") }
        DrvLeft = @{ Label = 'Driver installer leftovers'; Paths = @("$env:SystemDrive\NVIDIA", "$env:SystemDrive\AMD", "$env:ProgramData\NVIDIA Corporation\Downloader", "$env:SystemDrive\Intel") }
        Logs    = @{ Label = 'Windows log files';          Paths = @("$W\Logs\CBS", "$W\Logs\DISM", "$W\SoftwareDistribution\DataStore\Logs") }
    }
    $total = 0; $sizes = @{}
    foreach ($k in $targets.Keys) {
        if (-not $o[$k]) { continue }
        $t = $targets[$k]
        if ($k -eq 'Update' -and -not $o.DryRun) { Stop-Service wuauserv, bits -Force -ErrorAction SilentlyContinue }
        $freed = 0
        foreach ($p in @($t.Paths | ForEach-Object { if ($_ -match '\*') { (Resolve-Path $_ -ErrorAction SilentlyContinue).ProviderPath } else { $_ } })) {   # * = every browser profile
            if (-not $p -or -not (Test-Path -LiteralPath $p -ErrorAction SilentlyContinue)) { continue }   # null = browser not installed; also skips folders we may not read
            $g = @{ LiteralPath = $p; Force = $true; ErrorAction = 'SilentlyContinue' }
            if ($t.Filter) { $g.Filter = $t.Filter }
            $before = Get-Size (Get-ChildItem @g -Recurse)
            if ($o.DryRun) { $freed += $before; continue }
            Get-ChildItem @g | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue   # files in use are skipped
            $freed += $before - (Get-Size (Get-ChildItem @g -Recurse))
        }
        if ($k -eq 'Update' -and -not $o.DryRun) { Start-Service wuauserv, bits -ErrorAction SilentlyContinue }
        if ($k -eq 'DelivOpt' -and -not $o.DryRun) { Delete-DeliveryOptimizationCache -Force -ErrorAction SilentlyContinue }
        $total += $freed; $sizes[$k] = $freed
        '{0,-30} {1,10:N1} MB' -f $t.Label, ($freed / 1MB)
    }
    if ($o.Recycle) {   # this user's bin on every drive
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $rb = Get-Size @(foreach ($d in (Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) { Get-ChildItem -LiteralPath "$($d.Root)`$Recycle.Bin\$sid" -Force -Recurse -ErrorAction SilentlyContinue })
        if (-not $o.DryRun) { Clear-RecycleBin -Force -ErrorAction SilentlyContinue }
        $total += $rb; $sizes['Recycle'] = $rb
        '{0,-30} {1,10:N1} MB' -f 'Recycle Bin', ($rb / 1MB)
    }
    '-' * 44
    '{0,-30} {1,10:N1} MB' -f $(if ($o.DryRun) { 'TOTAL that can be freed' } else { 'TOTAL FREED' }), ($total / 1MB)
    '#JSON ' + (@{ Sizes = $sizes; Total = $total } | ConvertTo-Json -Compress)
}

# ---------------------------------------------------------------- UI
$Xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Hype Tweaks" Width="1180" Height="780" MinWidth="980" MinHeight="720"
        WindowStartupLocation="CenterScreen" Background="#000000" Foreground="#EDEDEF"
        FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="13.5" UseLayoutRounding="True">
  <WindowChrome.WindowChrome>
    <WindowChrome CaptionHeight="48" ResizeBorderThickness="6" GlassFrameThickness="0" CornerRadius="0" UseAeroCaptionButtons="False"/>
  </WindowChrome.WindowChrome>
  <Window.Resources>
    <!-- Hype Tweaks look: flat black surfaces, one red accent, no blur effects (they are slow on weak GPUs).
         Only the 11 accent hex values in $AccentKeys are recolored by the accent setting. -->
    <SolidColorBrush x:Key="AccentBrush" Color="#FF2E4A"/>
    <FontFamily x:Key="Icons">Segoe Fluent Icons, Segoe MDL2 Assets</FontFamily>
    <CubicEase x:Key="Out" EasingMode="EaseOut"/>

    <Style x:Key="H1" TargetType="TextBlock"><Setter Property="FontSize" Value="26"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Foreground" Value="#F5F5F7"/></Style>
    <Style x:Key="Sub" TargetType="TextBlock"><Setter Property="FontSize" Value="13.5"/><Setter Property="Foreground" Value="#8E8E96"/><Setter Property="Margin" Value="0,4,0,0"/><Setter Property="TextWrapping" Value="Wrap"/></Style>
    <Style x:Key="H2" TargetType="TextBlock"><Setter Property="FontSize" Value="11"/><Setter Property="FontWeight" Value="Bold"/><Setter Property="Foreground" Value="#FF4A62"/><Setter Property="Margin" Value="2,22,0,10"/></Style>
    <Style x:Key="Label" TargetType="TextBlock"><Setter Property="FontSize" Value="11"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Foreground" Value="#6E6E76"/></Style>
    <Style x:Key="Small" TargetType="TextBlock"><Setter Property="FontSize" Value="12.5"/><Setter Property="Foreground" Value="#8E8E96"/><Setter Property="TextWrapping" Value="Wrap"/></Style>

    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="#111113"/><Setter Property="CornerRadius" Value="12"/><Setter Property="Padding" Value="20,16"/>
      <Setter Property="BorderBrush" Value="#1F1F23"/><Setter Property="BorderThickness" Value="1"/><Setter Property="Margin" Value="0,0,0,10"/>
      <Style.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter Property="BorderBrush" Value="#2E2E34"/></Trigger></Style.Triggers>
    </Style>

    <Style x:Key="Bar" TargetType="ProgressBar">
      <Setter Property="Height" Value="6"/><Setter Property="Maximum" Value="100"/><Setter Property="Foreground" Value="{StaticResource AccentBrush}"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ProgressBar">
        <Grid><Border x:Name="PART_Track" CornerRadius="3" Background="#222226"/>
              <Border x:Name="PART_Indicator" CornerRadius="3" HorizontalAlignment="Left" Background="{TemplateBinding Foreground}"/></Grid>
      </ControlTemplate></Setter.Value></Setter>
    </Style>

    <Style x:Key="Switch" TargetType="ToggleButton">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ToggleButton">
        <Grid Width="44" Height="24" Background="Transparent">
          <Border x:Name="Track" CornerRadius="12" Background="#1E1E22" BorderBrush="#34343A" BorderThickness="1"/>
          <Border x:Name="On" CornerRadius="12" Background="{StaticResource AccentBrush}" Opacity="0"/>
          <Ellipse x:Name="Knob" Width="16" Height="16" Fill="#8E8E96" HorizontalAlignment="Left" Margin="4,0,0,0"/>
        </Grid>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Track" Property="BorderBrush" Value="#4A4A52"/><Setter TargetName="Knob" Property="Fill" Value="#C9C9CF"/></Trigger>
          <Trigger Property="IsChecked" Value="True">
            <Setter TargetName="Knob" Property="Fill" Value="White"/>
            <Trigger.EnterActions><BeginStoryboard><Storyboard>
              <ThicknessAnimation Storyboard.TargetName="Knob" Storyboard.TargetProperty="Margin" To="24,0,0,0" Duration="0:0:0.18" EasingFunction="{StaticResource Out}"/>
              <DoubleAnimation Storyboard.TargetName="On" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.18"/>
            </Storyboard></BeginStoryboard></Trigger.EnterActions>
            <Trigger.ExitActions><BeginStoryboard><Storyboard>
              <ThicknessAnimation Storyboard.TargetName="Knob" Storyboard.TargetProperty="Margin" To="4,0,0,0" Duration="0:0:0.18" EasingFunction="{StaticResource Out}"/>
              <DoubleAnimation Storyboard.TargetName="On" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.18"/>
            </Storyboard></BeginStoryboard></Trigger.ExitActions>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.4"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>

    <!-- sidebar: the red marker grows in on the page you open -->
    <Style x:Key="Nav" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#9A9AA2"/><Setter Property="Margin" Value="10,1"/><Setter Property="Cursor" Value="Hand"/><Setter Property="GroupName" Value="Nav"/><Setter Property="FontSize" Value="13.5"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RadioButton">
        <Border x:Name="Bd" CornerRadius="8" Padding="14,7" Background="Transparent">
          <Grid>
            <Border x:Name="Bar" Width="3" CornerRadius="2" HorizontalAlignment="Left" Margin="-14,3,0,3" Background="{StaticResource AccentBrush}" RenderTransformOrigin="0.5,0.5">
              <Border.RenderTransform><ScaleTransform ScaleY="0"/></Border.RenderTransform></Border>
            <StackPanel Orientation="Horizontal">
              <TextBlock x:Name="Ico" Text="{Binding Tag, RelativeSource={RelativeSource TemplatedParent}}" FontFamily="{StaticResource Icons}" FontSize="15" VerticalAlignment="Center" Margin="0,0,12,0" Foreground="#6E6E76"/>
              <ContentPresenter VerticalAlignment="Center"/>
            </StackPanel>
          </Grid>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#141417"/><Setter Property="Foreground" Value="#E8E8EC"/><Setter TargetName="Ico" Property="Foreground" Value="#C9C9CF"/></Trigger>
          <Trigger Property="IsChecked" Value="True">
            <Setter TargetName="Bd" Property="Background" Value="#1A1A1E"/><Setter Property="Foreground" Value="White"/><Setter TargetName="Ico" Property="Foreground" Value="#FF2E4A"/>
            <Trigger.EnterActions><BeginStoryboard><Storyboard>
              <DoubleAnimation Storyboard.TargetName="Bar" Storyboard.TargetProperty="(UIElement.RenderTransform).(ScaleTransform.ScaleY)" To="1" Duration="0:0:0.22" EasingFunction="{StaticResource Out}"/></Storyboard></BeginStoryboard></Trigger.EnterActions>
            <Trigger.ExitActions><BeginStoryboard><Storyboard>
              <DoubleAnimation Storyboard.TargetName="Bar" Storyboard.TargetProperty="(UIElement.RenderTransform).(ScaleTransform.ScaleY)" To="0" Duration="0:0:0.12"/></Storyboard></BeginStoryboard></Trigger.ExitActions>
          </Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>

    <!-- buttons: hover fades a light layer in, press gives a little -->
    <Style x:Key="Btn" TargetType="Button">
      <Setter Property="Foreground" Value="White"/><Setter Property="Background" Value="{StaticResource AccentBrush}"/><Setter Property="BorderBrush" Value="Transparent"/>
      <Setter Property="BorderThickness" Value="1"/><Setter Property="Padding" Value="16,9"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Cursor" Value="Hand"/><Setter Property="Margin" Value="0,0,8,0"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Grid x:Name="Root" RenderTransformOrigin="0.5,0.5"><Grid.RenderTransform><ScaleTransform/></Grid.RenderTransform>
          <Border x:Name="Bd" Background="{TemplateBinding Background}" CornerRadius="8" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}"/>
          <Border x:Name="Hi" CornerRadius="8" Background="White" Opacity="0" IsHitTestVisible="False"/>
          <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Grid>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True">
            <Trigger.EnterActions><BeginStoryboard><Storyboard><DoubleAnimation Storyboard.TargetName="Hi" Storyboard.TargetProperty="Opacity" To="0.12" Duration="0:0:0.12"/></Storyboard></BeginStoryboard></Trigger.EnterActions>
            <Trigger.ExitActions><BeginStoryboard><Storyboard><DoubleAnimation Storyboard.TargetName="Hi" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.18"/></Storyboard></BeginStoryboard></Trigger.ExitActions>
          </Trigger>
          <Trigger Property="IsPressed" Value="True">
            <Trigger.EnterActions><BeginStoryboard><Storyboard>
              <DoubleAnimation Storyboard.TargetName="Root" Storyboard.TargetProperty="(UIElement.RenderTransform).(ScaleTransform.ScaleX)" To="0.97" Duration="0:0:0.06"/>
              <DoubleAnimation Storyboard.TargetName="Root" Storyboard.TargetProperty="(UIElement.RenderTransform).(ScaleTransform.ScaleY)" To="0.97" Duration="0:0:0.06"/></Storyboard></BeginStoryboard></Trigger.EnterActions>
            <Trigger.ExitActions><BeginStoryboard><Storyboard>
              <DoubleAnimation Storyboard.TargetName="Root" Storyboard.TargetProperty="(UIElement.RenderTransform).(ScaleTransform.ScaleX)" To="1" Duration="0:0:0.14" EasingFunction="{StaticResource Out}"/>
              <DoubleAnimation Storyboard.TargetName="Root" Storyboard.TargetProperty="(UIElement.RenderTransform).(ScaleTransform.ScaleY)" To="1" Duration="0:0:0.14" EasingFunction="{StaticResource Out}"/></Storyboard></BeginStoryboard></Trigger.ExitActions>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="Root" Property="Opacity" Value="0.4"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Ghost" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="#17171A"/><Setter Property="BorderBrush" Value="#2A2A2F"/><Setter Property="Foreground" Value="#E2E2E6"/>
      <Style.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter Property="BorderBrush" Value="#44444B"/><Setter Property="Foreground" Value="White"/></Trigger></Style.Triggers>
    </Style>
    <Style x:Key="Danger" TargetType="Button" BasedOn="{StaticResource Ghost}">
      <Setter Property="Foreground" Value="#FF7A8C"/><Setter Property="BorderBrush" Value="#3A0D14"/>
      <Style.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="#2A1015"/><Setter Property="BorderBrush" Value="#FF2E4A"/><Setter Property="Foreground" Value="White"/></Trigger></Style.Triggers>
    </Style>
    <Style x:Key="BtnBig" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="FontWeight" Value="Bold"/><Setter Property="FontSize" Value="15"/><Setter Property="Padding" Value="22,13"/><Setter Property="Margin" Value="0"/>
    </Style>
    <!-- right-click menus: no shadow (a popup with an effect is drawn in software) -->
    <Style x:Key="MenuRow" TargetType="MenuItem">
      <Setter Property="Foreground" Value="#E2E2E6"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="MenuItem">
        <Border x:Name="Bd" CornerRadius="6" Padding="12,7" Background="Transparent"><ContentPresenter ContentSource="Header" RecognizesAccessKey="False"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="Bd" Property="Background" Value="#2A1015"/><Setter Property="Foreground" Value="White"/></Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="Bd" Property="Opacity" Value="0.4"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="MenuItem" BasedOn="{StaticResource MenuRow}"/>
    <Style x:Key="Menu" TargetType="ContextMenu">
      <Setter Property="OverridesDefaultStyle" Value="True"/><Setter Property="FontSize" Value="13"/><Setter Property="HasDropShadow" Value="False"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ContextMenu">
        <Border Background="#141416" BorderBrush="#2E2E34" BorderThickness="1" CornerRadius="10" Padding="4" MinWidth="210"><StackPanel IsItemsHost="True"/></Border>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ContextMenu" BasedOn="{StaticResource Menu}"/>
    <Style TargetType="Separator"><Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Separator"><Border Height="1" Background="#26262B" Margin="8,4"/></ControlTemplate></Setter.Value></Setter></Style>
    <Style TargetType="ToolTip">
      <Setter Property="OverridesDefaultStyle" Value="True"/><Setter Property="HasDropShadow" Value="False"/><Setter Property="Foreground" Value="#E2E2E6"/><Setter Property="FontSize" Value="12.5"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ToolTip">
        <Border Background="#1A1A1E" BorderBrush="#2E2E34" BorderThickness="1" CornerRadius="7" Padding="10,6" MaxWidth="360"><ContentPresenter><ContentPresenter.Resources><Style TargetType="TextBlock"><Setter Property="TextWrapping" Value="Wrap"/></Style></ContentPresenter.Resources></ContentPresenter></Border>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Tile" TargetType="CheckBox">
      <Setter Property="Cursor" Value="Hand"/><Setter Property="Margin" Value="5"/><Setter Property="Foreground" Value="#EDEDEF"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="CheckBox">
        <Border x:Name="Bd" CornerRadius="12" Padding="16,14" Background="#111113" BorderBrush="#1F1F23" BorderThickness="1.5">
          <Grid><ContentPresenter/>
            <Border x:Name="Tick" Width="22" Height="22" CornerRadius="11" HorizontalAlignment="Right" VerticalAlignment="Top" Background="#1A1A1E" BorderBrush="#34343A" BorderThickness="1">
              <TextBlock x:Name="Mark" Text="&#xE73E;" FontFamily="{StaticResource Icons}" FontSize="11" Foreground="White" HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed"/></Border></Grid></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#3A3A40"/></Trigger>
          <Trigger Property="IsChecked" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#FF2E4A"/><Setter TargetName="Bd" Property="Background" Value="#170F11"/>
            <Setter TargetName="Tick" Property="Background" Value="{StaticResource AccentBrush}"/><Setter TargetName="Tick" Property="BorderBrush" Value="Transparent"/><Setter TargetName="Mark" Property="Visibility" Value="Visible"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>

    <Style x:Key="Cap" TargetType="Button">
      <Setter Property="WindowChrome.IsHitTestVisibleInChrome" Value="True"/><Setter Property="Width" Value="46"/><Setter Property="Height" Value="48"/>
      <Setter Property="Foreground" Value="#9A9AA2"/><Setter Property="FontFamily" Value="{StaticResource Icons}"/><Setter Property="FontSize" Value="10"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="Bd" Background="Transparent"><ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#1C1C20"/><Setter Property="Foreground" Value="White"/></Trigger></ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="CapClose" TargetType="Button" BasedOn="{StaticResource Cap}">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="Bd" Background="Transparent"><ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#C42B1C"/><Setter Property="Foreground" Value="White"/></Trigger></ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>

    <Style TargetType="TextBox">
      <Setter Property="Background" Value="#0E0E10"/><Setter Property="Foreground" Value="#E8E8EC"/><Setter Property="BorderBrush" Value="#26262B"/>
      <Setter Property="Padding" Value="10,8"/><Setter Property="CaretBrush" Value="White"/><Setter Property="VerticalContentAlignment" Value="Center"/><Setter Property="SelectionBrush" Value="#FF2E4A"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="TextBox">
        <Border x:Name="Bd" Background="{TemplateBinding Background}" CornerRadius="8" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1">
          <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#3A3A40"/></Trigger>
          <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#FF2E4A"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Log" TargetType="TextBox" BasedOn="{StaticResource {x:Type TextBox}}">
      <Setter Property="IsReadOnly" Value="True"/><Setter Property="FontFamily" Value="Cascadia Mono, Consolas"/><Setter Property="FontSize" Value="12"/>
      <Setter Property="Background" Value="#0A0A0B"/><Setter Property="Foreground" Value="#C9C9CF"/><Setter Property="VerticalContentAlignment" Value="Top"/>
      <Setter Property="VerticalScrollBarVisibility" Value="Auto"/><Setter Property="HorizontalScrollBarVisibility" Value="Auto"/>
    </Style>

    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="#DDDDE2"/><Setter Property="Margin" Value="0,7"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="CheckBox">
        <StackPanel Orientation="Horizontal" Background="Transparent">
          <Border x:Name="Box" Width="18" Height="18" CornerRadius="5" BorderThickness="1.5" BorderBrush="#3A3A40" Background="#0E0E10" VerticalAlignment="Top" Margin="0,2,0,0">
            <TextBlock x:Name="Mark" Text="&#xE73E;" FontFamily="{StaticResource Icons}" FontSize="11" Foreground="White" HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed"/>
          </Border>
          <ContentPresenter Margin="12,0,0,0"/>
        </StackPanel>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Box" Property="BorderBrush" Value="#5A5A62"/></Trigger>
          <Trigger Property="IsChecked" Value="True">
            <Setter TargetName="Box" Property="Background" Value="{StaticResource AccentBrush}"/><Setter TargetName="Box" Property="BorderBrush" Value="Transparent"/>
            <Setter TargetName="Mark" Property="Visibility" Value="Visible"/>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.4"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>

    <Style TargetType="Slider">
      <Setter Property="Cursor" Value="Hand"/><Setter Property="IsMoveToPointEnabled" Value="True"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Slider">
        <Grid Height="22" Background="Transparent">
          <Border Height="4" CornerRadius="2" Background="#26262B" VerticalAlignment="Center"/>
          <Track x:Name="PART_Track">
            <Track.DecreaseRepeatButton><RepeatButton Command="Slider.DecreaseLarge" Focusable="False"><RepeatButton.Template><ControlTemplate><Border Height="4" CornerRadius="2" VerticalAlignment="Center" Background="{StaticResource AccentBrush}"/></ControlTemplate></RepeatButton.Template></RepeatButton></Track.DecreaseRepeatButton>
            <Track.IncreaseRepeatButton><RepeatButton Command="Slider.IncreaseLarge" Focusable="False"><RepeatButton.Template><ControlTemplate><Border Background="Transparent"/></ControlTemplate></RepeatButton.Template></RepeatButton></Track.IncreaseRepeatButton>
            <Track.Thumb><Thumb><Thumb.Template><ControlTemplate TargetType="Thumb"><Ellipse x:Name="Th" Width="16" Height="16" Fill="White" Stroke="#FF2E4A" StrokeThickness="3"/>
              <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Th" Property="StrokeThickness" Value="4"/></Trigger></ControlTemplate.Triggers></ControlTemplate></Thumb.Template></Thumb></Track.Thumb>
          </Track>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Rows" TargetType="ListBox">
      <Setter Property="Background" Value="#0E0E10"/><Setter Property="BorderBrush" Value="#1F1F23"/><Setter Property="BorderThickness" Value="1"/><Setter Property="Foreground" Value="#EDEDEF"/>
      <Setter Property="ScrollViewer.HorizontalScrollBarVisibility" Value="Disabled"/><Setter Property="VirtualizingPanel.IsVirtualizing" Value="True"/><Setter Property="VirtualizingPanel.VirtualizationMode" Value="Recycling"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ListBox">
        <Border CornerRadius="12" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" Padding="4">
          <ScrollViewer Focusable="False" CanContentScroll="True" HorizontalScrollBarVisibility="Disabled"><ItemsPresenter/></ScrollViewer></Border>
      </ControlTemplate></Setter.Value></Setter>
      <Setter Property="ItemContainerStyle"><Setter.Value><Style TargetType="ListBoxItem">
        <Setter Property="HorizontalContentAlignment" Value="Stretch"/><Setter Property="Foreground" Value="#EDEDEF"/>
        <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ListBoxItem">
          <Border x:Name="Bd" CornerRadius="7" Padding="10,5" Background="Transparent"><ContentPresenter/></Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#18181B"/></Trigger>
            <Trigger Property="IsSelected" Value="True"><Setter TargetName="Bd" Property="Background" Value="#2A1015"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate></Setter.Value></Setter>
      </Style></Setter.Value></Setter>
    </Style>
    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="8"/><Setter Property="MinWidth" Value="8"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ScrollBar">
        <Track x:Name="PART_Track" IsDirectionReversed="True"><Track.Thumb><Thumb><Thumb.Template><ControlTemplate TargetType="Thumb">
          <Border x:Name="T" CornerRadius="4" Background="#2A2A2F" Margin="1"/><ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="T" Property="Background" Value="#46464E"/></Trigger><Trigger Property="IsDragging" Value="True"><Setter TargetName="T" Property="Background" Value="#FF2E4A"/></Trigger></ControlTemplate.Triggers></ControlTemplate></Thumb.Template></Thumb></Track.Thumb></Track>
      </ControlTemplate></Setter.Value></Setter>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Width" Value="Auto"/><Setter Property="MinWidth" Value="0"/><Setter Property="Height" Value="8"/><Setter Property="MinHeight" Value="8"/>
          <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ScrollBar">
            <Track x:Name="PART_Track"><Track.Thumb><Thumb><Thumb.Template><ControlTemplate TargetType="Thumb">
              <Border x:Name="T" CornerRadius="4" Background="#2A2A2F" Margin="1"/><ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="T" Property="Background" Value="#46464E"/></Trigger></ControlTemplate.Triggers></ControlTemplate></Thumb.Template></Thumb></Track.Thumb></Track>
          </ControlTemplate></Setter.Value></Setter>
        </Trigger>
      </Style.Triggers>
    </Style>
  </Window.Resources>

  <Grid x:Name="Root" Background="#080809">
    <Grid.ColumnDefinitions><ColumnDefinition Width="236"/><ColumnDefinition/></Grid.ColumnDefinitions>
    <Grid.RowDefinitions><RowDefinition Height="48"/><RowDefinition/><RowDefinition Height="34"/></Grid.RowDefinitions>

    <Border x:Name="FxGlow1" Grid.ColumnSpan="2" Grid.RowSpan="3" IsHitTestVisible="False"><Border.Background><RadialGradientBrush Center="1,0" GradientOrigin="1,0" RadiusX="0.8" RadiusY="1"><GradientStop Color="#12FF1F3D" Offset="0"/><GradientStop Color="#04FF1F3D" Offset="0.45"/><GradientStop Color="#00FF1F3D" Offset="1"/></RadialGradientBrush></Border.Background></Border>
    <Border x:Name="FxGlow2" Grid.ColumnSpan="2" Grid.RowSpan="3" IsHitTestVisible="False"><Border.Background><RadialGradientBrush Center="0.15,1" GradientOrigin="0.15,1" RadiusX="0.7" RadiusY="0.8"><GradientStop Color="#10B0001C" Offset="0"/><GradientStop Color="#00B0001C" Offset="1"/></RadialGradientBrush></Border.Background></Border>
    <Border x:Name="FxGrid" Grid.ColumnSpan="2" Grid.RowSpan="3" IsHitTestVisible="False"/>
    <Border x:Name="SideBg" Grid.RowSpan="3" Background="#0C0C0E" BorderThickness="0,0,1,0" BorderBrush="#18181B"/>
    <StackPanel Orientation="Horizontal" Margin="22,0,0,0" VerticalAlignment="Center">
      <Border Width="30" Height="30" CornerRadius="8" Background="#0E0E10" BorderBrush="#3A0D14" BorderThickness="1">
        <Viewbox Margin='5.5'><Canvas Width='24' Height='24'><Rectangle Canvas.Left='1' Canvas.Top='8.6' Width='4.4' Height='11.4' RadiusX='1.2' RadiusY='1.2' Fill='White'/><Rectangle Canvas.Left='5' Canvas.Top='12.4' Width='5' Height='3.6' Fill='White'/><Rectangle Canvas.Left='9.6' Canvas.Top='8.6' Width='4.4' Height='11.4' RadiusX='1.2' RadiusY='1.2' Fill='White'/><Rectangle Canvas.Left='8.4' Canvas.Top='4' Width='14.6' Height='3.6' RadiusX='1.2' RadiusY='1.2' Fill='#FF2E4A'/><Rectangle Canvas.Left='15.6' Canvas.Top='4' Width='4.4' Height='16' RadiusX='1.2' RadiusY='1.2' Fill='#FF2E4A'/></Canvas></Viewbox><!-- HT logo: white H, red T (same shapes as assets\make-icon.ps1) -->
      </Border>
      <TextBlock FontSize="15.5" FontWeight="Bold" Margin="10,0,0,0" VerticalAlignment="Center"><Run Text="HYPE"/><Run Text=" TWEAKS" Foreground="#FF2E4A"/></TextBlock>
    </StackPanel>
    <Grid Grid.Column="1" Width="320" HorizontalAlignment="Left" VerticalAlignment="Center" Margin="32,0,0,0" WindowChrome.IsHitTestVisibleInChrome="True">
      <TextBox x:Name="TxtSearch" Height="34" Padding="34,0,10,0"/>
      <TextBlock Text="&#xE721;" FontFamily="{StaticResource Icons}" Foreground="#77777F" Margin="12,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
      <TextBlock x:Name="TxtSearchHint" Text="Search all tweaks..." Foreground="#5E5E66" Margin="35,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
    </Grid>
    <StackPanel Grid.Column="1" Orientation="Horizontal" HorizontalAlignment="Right">
      <Button x:Name="BtnMin" Style="{StaticResource Cap}" Content="&#xE921;"/>
      <Button x:Name="BtnClose" Style="{StaticResource CapClose}" Content="&#xE8BB;"/>
    </StackPanel>

    <ScrollViewer x:Name="NavScroll" Grid.Row="1" Margin="0,10,0,34" VerticalScrollBarVisibility="Auto"><StackPanel>
      <TextBlock Tag="OVERVIEW" Style="{StaticResource Label}" Margin="22,0,0,6" Cursor="Hand" Background="Transparent" ToolTip="Click to fold or unfold this group"/>
      <RadioButton x:Name="NavDash" Style="{StaticResource Nav}" Tag="&#xE80F;" Content="Dashboard" IsChecked="True"/>
      <RadioButton x:Name="NavRec" Style="{StaticResource Nav}" Tag="&#xE734;" Content="Recommended"/>
      <RadioButton x:Name="NavProfiles" Style="{StaticResource Nav}" Tag="&#xE8FD;" Content="Game Profiles"/>
      <RadioButton x:Name="NavMon" Style="{StaticResource Nav}" Tag="&#xE7F4;" Content="Monitor"/>
      <RadioButton x:Name="NavBench" Style="{StaticResource Nav}" Tag="&#xE9D9;" Content="Benchmark"/>
      <TextBlock Tag="PERFORMANCE" Style="{StaticResource Label}" Margin="22,14,0,6" Cursor="Hand" Background="Transparent" ToolTip="Click to fold or unfold this group"/>
      <RadioButton x:Name="NavPerf" Style="{StaticResource Nav}" Tag="&#xEC4A;" Content="FPS &amp; Performance"/>
      <RadioButton x:Name="NavGpu" Style="{StaticResource Nav}" Tag="&#xE964;" Content="Graphics Card"/>
      <RadioButton x:Name="NavOc" Style="{StaticResource Nav}" Tag="&#xE945;" Content="Overclocking"/>
      <RadioButton x:Name="NavFans" Style="{StaticResource Nav}" Tag="&#xE9CA;" Content="Fans &amp; Cooling"/>
      <RadioButton x:Name="NavBoost" Style="{StaticResource Nav}" Tag="&#xE945;" Content="Game Boost"/>
      <RadioButton x:Name="NavSvc" Style="{StaticResource Nav}" Tag="&#xE71D;" Content="Services"/>
      <TextBlock Tag="DISPLAY &amp; INPUT" Style="{StaticResource Label}" Margin="22,14,0,6" Cursor="Hand" Background="Transparent" ToolTip="Click to fold or unfold this group"/>
      <RadioButton x:Name="NavDisplay" Style="{StaticResource Nav}" Tag="&#xE7F8;" Content="Display"/>
      <RadioButton x:Name="NavStretch" Style="{StaticResource Nav}" Tag="&#xE740;" Content="Stretched Res"/>
      <RadioButton x:Name="NavColor" Style="{StaticResource Nav}" Tag="&#xE790;" Content="Color &amp; Quality"/>
      <RadioButton x:Name="NavInput" Style="{StaticResource Nav}" Tag="&#xE916;" Content="Input &amp; Latency"/>
      <RadioButton x:Name="NavMouse" Style="{StaticResource Nav}" Tag="&#xE962;" Content="Mouse"/>
      <RadioButton x:Name="NavKeys" Style="{StaticResource Nav}" Tag="&#xE765;" Content="Keyboard"/>
      <RadioButton x:Name="NavPad" Style="{StaticResource Nav}" Tag="&#xE7FC;" Content="Controller"/>
      <RadioButton x:Name="NavMacro" Style="{StaticResource Nav}" Tag="&#xE8B0;" Content="Macros"/>
      <RadioButton x:Name="NavAudio" Style="{StaticResource Nav}" Tag="&#xE767;" Content="Audio"/>
      <TextBlock Tag="SYSTEM" Style="{StaticResource Label}" Margin="22,14,0,6" Cursor="Hand" Background="Transparent" ToolTip="Click to fold or unfold this group"/>
      <RadioButton x:Name="NavNet" Style="{StaticResource Nav}" Tag="&#xE968;" Content="Network &amp; Wi-Fi"/>
      <RadioButton x:Name="NavPriv" Style="{StaticResource Nav}" Tag="&#xE72E;" Content="Privacy &amp; Bloat"/>
      <RadioButton x:Name="NavWin" Style="{StaticResource Nav}" Tag="&#xE770;" Content="Windows &amp; QoL"/>
      <RadioButton x:Name="NavDebloat" Style="{StaticResource Nav}" Tag="&#xE7B8;" Content="Debloat Apps"/>
      <RadioButton x:Name="NavStart" Style="{StaticResource Nav}" Tag="&#xE7E8;" Content="Startup Apps"/>
      <RadioButton x:Name="NavClean" Style="{StaticResource Nav}" Tag="&#xE74D;" Content="Cleaner"/>
      <RadioButton x:Name="NavStorage" Style="{StaticResource Nav}" Tag="&#xEDA2;" Content="Storage"/>
      <RadioButton x:Name="NavFixer" Style="{StaticResource Nav}" Tag="&#xE90F;" Content="Fixer"/>
      <RadioButton x:Name="NavTasks" Style="{StaticResource Nav}" Tag="&#xE950;" Content="Task Manager"/>
      <RadioButton x:Name="NavSec" Style="{StaticResource Nav}" Tag="&#xEA18;" Content="Security"/>
      <TextBlock Tag="GAMING" Style="{StaticResource Label}" Margin="22,14,0,6" Cursor="Hand" Background="Transparent" ToolTip="Click to fold or unfold this group"/>
      <RadioButton x:Name="NavLib" Style="{StaticResource Nav}" Tag="&#xE7FC;" Content="Game Hub"/>
      <RadioButton x:Name="NavFpsTool" Style="{StaticResource Nav}" Tag="&#xE9D2;" Content="FPS Overlay &amp; Test"/>
      <RadioButton x:Name="NavSpotify" Style="{StaticResource Nav}" Tag="&#xE8D6;" Content="Spotify"/>
      <RadioButton x:Name="NavSpecs" Style="{StaticResource Nav}" Tag="&#xE8AC;" Content="LARP Specs"/>
      <TextBlock Tag="APPS" Style="{StaticResource Label}" Margin="22,14,0,6" Cursor="Hand" Background="Transparent" ToolTip="Click to fold or unfold this group"/>
      <RadioButton x:Name="NavApps" Style="{StaticResource Nav}" Tag="&#xE895;" Content="Apps &amp; Updates"/>
      <RadioButton x:Name="NavUninst" Style="{StaticResource Nav}" Tag="&#xE74D;" Content="Uninstaller"/>
      <RadioButton x:Name="NavRecApps" Style="{StaticResource Nav}" Tag="&#xE734;" Content="Recommended Apps"/>
      <RadioButton x:Name="NavTools" Style="{StaticResource Nav}" Tag="&#xE896;" Content="Tools &amp; Downloads"/>
      <TextBlock Tag="INFO" Style="{StaticResource Label}" Margin="22,14,0,6" Cursor="Hand" Background="Transparent" ToolTip="Click to fold or unfold this group"/>
      <RadioButton x:Name="NavHist" Style="{StaticResource Nav}" Tag="&#xE81C;" Content="History"/>
      <RadioButton x:Name="NavHwid" Style="{StaticResource Nav}" Tag="&#xE8EC;" Content="Hardware IDs"/>
      <RadioButton x:Name="NavAbout" Style="{StaticResource Nav}" Tag="&#xE946;" Content="About"/>
      <RadioButton x:Name="NavSettings" Style="{StaticResource Nav}" Tag="&#xE713;" Content="Settings"/>
    </StackPanel></ScrollViewer>
    <Button x:Name="BtnUpdPill" Grid.Row="1" Grid.RowSpan="2" VerticalAlignment="Bottom" Margin="16,0,16,42" Style="{StaticResource BtnBig}" FontSize="13" Padding="12,9" Visibility="Collapsed">
      <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE896;" FontFamily="{StaticResource Icons}" VerticalAlignment="Center" Margin="0,0,8,0"/><TextBlock x:Name="TxtUpdPill" Text="Update available"/></StackPanel></Button>
    <TextBlock Grid.Row="1" Grid.RowSpan="2" VerticalAlignment="Bottom" Margin="26,0,0,16" Style="{StaticResource Small}" FontSize="11.5" x:Name="TxtVersion"/>
    <Border x:Name="SideGrip" WindowChrome.IsHitTestVisibleInChrome="True" Width="30" Height="26" CornerRadius="7" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,10,0" Background="#161619" Cursor="SizeAll" ToolTip="Drag to move the sidebar to the left, right, top or bottom">
      <TextBlock Text="&#xE7C2;" FontFamily="{StaticResource Icons}" FontSize="13" Foreground="#8A8A92" HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False"/></Border>
    <Border x:Name="DockPreview" Grid.ColumnSpan="2" Grid.RowSpan="3" Panel.ZIndex="900" IsHitTestVisible="False" Visibility="Collapsed" Background="#33FF2E4A" BorderBrush="#FF2E4A" BorderThickness="2" CornerRadius="10" Margin="4"/>

    <Grid Grid.Row="1" Grid.Column="1">
      <!-- DASHBOARD -->
      <ScrollViewer x:Name="PageDash" VerticalScrollBarVisibility="Auto">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,18"><StackPanel Margin="0,0,160,0"><TextBlock Text="Dashboard" Style="{StaticResource H1}"/>
            <TextBlock Text="Live system status, one-click optimization and health checks." Style="{StaticResource Sub}" Margin="0,4,0,0"/></StackPanel>
            <Button x:Name="BtnDashCustom" Style="{StaticResource Ghost}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0">
              <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE771;" FontFamily="{StaticResource Icons}" VerticalAlignment="Center" Margin="0,0,8,0"/><TextBlock Text="Customize"/></StackPanel></Button></Grid>
          <Border x:Name="DashCustom" Style="{StaticResource Card}" Visibility="Collapsed" Margin="0,0,0,12"><StackPanel>
            <TextBlock Text="SHOW ON THE DASHBOARD" Style="{StaticResource Label}" Margin="0,0,0,8"/>
            <WrapPanel x:Name="DashChecks"/>
            <TextBlock Style="{StaticResource Small}" Margin="0,8,0,0" Text="Your choice is saved. Hidden tiles keep updating in the background, so they are ready when you show them again."/>
          </StackPanel></Border>
          <Grid Margin="0,0,0,8"><TextBlock Text="MY WIDGETS" Style="{StaticResource H2}" Margin="2,0,0,0" VerticalAlignment="Center"/>
            <Button x:Name="BtnAddWidget" Content="+ Add widget" Style="{StaticResource Ghost}" HorizontalAlignment="Right" Padding="12,5" Margin="0"/></Grid>
          <TextBlock x:Name="TxtWidgetHint" Style="{StaticResource Small}" Margin="2,0,0,12" TextWrapping="Wrap" Text="Add live widgets like a clock, CPU, ping, Spotify or notes, then drag them anywhere here. Right-click a widget to remove it."/>
          <Canvas x:Name="WidgetBoard" Height="0" Margin="0,0,0,12"/>
          <Border x:Name="AnnBar" Visibility="Collapsed" CornerRadius="14" Padding="18,12" Margin="0,0,0,12" Background="#2A1015" BorderBrush="#55FF2E4A" BorderThickness="1"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <TextBlock Text="&#xE789;" FontFamily="{StaticResource Icons}" FontSize="16" Foreground="#FF4A62" VerticalAlignment="Center" Margin="0,0,12,0"/>
            <TextBlock x:Name="TxtAnn" Grid.Column="1" TextWrapping="Wrap" VerticalAlignment="Center" Foreground="White"/>
            <Button x:Name="BtnAnnClose" Grid.Column="2" Content="Dismiss" Style="{StaticResource Ghost}" Padding="10,4" Margin="12,0,0,0"/></Grid></Border>
          <Border x:Name="DashHero" CornerRadius="14" Padding="28,24" Margin="0,0,0,12" BorderBrush="#1F1F23" BorderThickness="1">
            <Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="1,0"><GradientStop Color="#1A0B0E" Offset="0"/><GradientStop Color="#111113" Offset="0.45"/></LinearGradientBrush></Border.Background>
            
            <Grid>
              <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <Grid Width="136" Height="136" VerticalAlignment="Center">
                <Ellipse Stroke="#232327" StrokeThickness="11" Margin="5.5"/>
                <Path x:Name="RingArc" Stroke="{StaticResource AccentBrush}" StrokeThickness="11" StrokeStartLineCap="Round" StrokeEndLineCap="Round">
                  
                </Path>
                <StackPanel VerticalAlignment="Center" HorizontalAlignment="Center">
                  <TextBlock x:Name="TxtScore" Text="0%" FontSize="34" FontWeight="Bold" Foreground="White" HorizontalAlignment="Center"/>
                  <TextBlock Text="OPTIMIZED" FontSize="10" FontWeight="SemiBold" Foreground="#FFB3BC" HorizontalAlignment="Center"/>
                </StackPanel>
              </Grid>
              <StackPanel Grid.Column="1" Margin="26,0,16,0" VerticalAlignment="Center">
                <TextBlock Text="OPTIMIZATION SCORE" Foreground="#FFB3BC" FontSize="11.5" FontWeight="SemiBold"/>
                <TextBlock x:Name="TxtScoreSub" Foreground="White" FontSize="18" FontWeight="SemiBold" Margin="0,4,0,10" TextWrapping="Wrap"/>
                <Grid>
                  <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/></Grid.ColumnDefinitions>
                  <TextBlock x:Name="IcoSafety" Text="&#xEA18;" FontFamily="{StaticResource Icons}" Foreground="#3DDC97" Margin="0,2,8,0"/>
                  <TextBlock x:Name="TxtSafety" Grid.Column="1" Text="Safety: checking restore points..." Foreground="#D0D0D6" FontSize="12.5" TextWrapping="Wrap"/>
                </Grid>
                <TextBlock Text="Every tweak has its own Undo button and is backed up before it changes." Foreground="#8E8E96" FontSize="12" Margin="0,4,0,0" TextWrapping="Wrap"/>
              </StackPanel>
              <StackPanel Grid.Column="2" VerticalAlignment="Center">
                <Button x:Name="BtnOptimize" Style="{StaticResource Btn}" Padding="28,15" FontSize="15" Margin="0,0,0,10">
                  <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE945;" FontFamily="{StaticResource Icons}" Margin="0,0,10,0" VerticalAlignment="Center"/><TextBlock Text="Optimize Now"/></StackPanel>
                </Button>
                <StackPanel Orientation="Horizontal">
                  <Button x:Name="BtnRestore" Content="Create restore point" Style="{StaticResource Ghost}"/>
                  <Button x:Name="BtnRevertAll" Content="Revert everything" Style="{StaticResource Danger}" Margin="0"/>
                </StackPanel>
                <StackPanel Orientation="Horizontal" Margin="0,8,0,0">
                  <Button x:Name="BtnExport" Content="Export setup" Style="{StaticResource Ghost}"/>
                  <Button x:Name="BtnImport" Content="Import setup" Style="{StaticResource Ghost}" Margin="0"/>
                </StackPanel>
              </StackPanel>
            </Grid>
          </Border>

          <UniformGrid Rows="1" Margin="-6,0">
            <Border x:Name="DashCpu" Style="{StaticResource Card}" Margin="6,0,6,10"><StackPanel>
              <TextBlock Text="CPU" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtCpu" Text="--" FontSize="28" FontWeight="Bold" Margin="0,4,0,0"/>
              <ProgressBar x:Name="BarCpu" Style="{StaticResource Bar}" Margin="0,8"/>
              <TextBlock x:Name="TxtCpuName" Style="{StaticResource Small}" TextWrapping="NoWrap" TextTrimming="CharacterEllipsis"/>
            </StackPanel></Border>
            <Border x:Name="DashGpu" Style="{StaticResource Card}" Margin="6,0,6,10"><StackPanel>
              <TextBlock Text="GPU" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtGpu" Text="--" FontSize="28" FontWeight="Bold" Margin="0,4,0,0"/>
              <ProgressBar x:Name="BarGpu" Style="{StaticResource Bar}" Margin="0,8"/>
              <TextBlock x:Name="TxtGpuSub" Style="{StaticResource Small}" TextWrapping="NoWrap" TextTrimming="CharacterEllipsis"/>
            </StackPanel></Border>
            <Border x:Name="DashRam" Style="{StaticResource Card}" Margin="6,0,6,10"><StackPanel>
              <TextBlock Text="MEMORY" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtRam" Text="--" FontSize="28" FontWeight="Bold" Margin="0,4,0,0"/>
              <ProgressBar x:Name="BarRam" Style="{StaticResource Bar}" Margin="0,8"/>
              <TextBlock x:Name="TxtRamSub" Style="{StaticResource Small}" TextWrapping="NoWrap"/>
            </StackPanel></Border>
            <Border x:Name="DashPing" Style="{StaticResource Card}" Margin="6,0,6,10"><StackPanel>
              <TextBlock Text="PING (1.1.1.1)" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtPing" Text="--" FontSize="28" FontWeight="Bold" Margin="0,4,0,0"/>
              <ProgressBar x:Name="BarPing" Style="{StaticResource Bar}" Maximum="150" Margin="0,8"/>
              <TextBlock x:Name="TxtPingSub" Style="{StaticResource Small}" TextWrapping="NoWrap"/>
            </StackPanel></Border>
          </UniformGrid>

          <UniformGrid Rows="1" Margin="-6,0">
            <Border x:Name="CardSys" Style="{StaticResource Card}" Margin="6,0,6,10" Cursor="Hand" ToolTip="Click for full system details"><StackPanel>
              <Grid Margin="0,0,0,10"><TextBlock Text="SYSTEM" Style="{StaticResource Label}"/>
                <TextBlock Text="View all details &#x203A;" Foreground="#FF4A62" FontSize="12" FontWeight="SemiBold" HorizontalAlignment="Right"/></Grid>
              <StackPanel x:Name="SysInfo"/>
            </StackPanel></Border>
            <Border x:Name="DashHealth" Style="{StaticResource Card}" Margin="6,0,6,10"><StackPanel>
              <Grid Margin="0,0,0,6"><TextBlock Text="HEALTH CHECK" Style="{StaticResource Label}"/><TextBlock x:Name="TxtHealthSum" Style="{StaticResource Small}" HorizontalAlignment="Right"/></Grid>
              <StackPanel x:Name="HealthList"><TextBlock Text="Checking..." Style="{StaticResource Small}"/></StackPanel>
              <WrapPanel Margin="0,10,0,0">
                <Button x:Name="BtnOpenDisplay" Content="Display settings" Style="{StaticResource Ghost}" Padding="12,6" Margin="0,4,8,0"/>
                <Button x:Name="BtnOpenGraphics" Content="Graphics settings" Style="{StaticResource Ghost}" Padding="12,6" Margin="0,4,8,0"/>
                <Button x:Name="BtnOpenUpdates" Content="Driver updates" Style="{StaticResource Ghost}" Padding="12,6" Margin="0,4,8,0"/>
                <Button x:Name="BtnHealthRecheck" Content="Check again" Style="{StaticResource Ghost}" Padding="12,6" Margin="0,4,0,0"/>
              </WrapPanel>
            </StackPanel></Border>
          </UniformGrid>
        </StackPanel>
      </ScrollViewer>

      <!-- RECOMMENDED SETTINGS -->
      <ScrollViewer x:Name="PageRec" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,14"><StackPanel Margin="0,0,230,0"><TextBlock Text="Recommended settings" Style="{StaticResource H1}"/>
            <TextBlock Text="Picked for your hardware. Windows settings Hype Tweaks can change for you, and the in-game settings that suit your PC." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnRecAll" Style="{StaticResource BtnBig}" Width="210" HorizontalAlignment="Right" VerticalAlignment="Center"><TextBlock x:Name="TxtRecAll" Text="Apply all"/></Button></Grid>
          <Border Style="{StaticResource Card}"><StackPanel><TextBlock Text="YOUR PC" Style="{StaticResource Label}" Margin="0,0,0,8"/><StackPanel x:Name="RecHw"/></StackPanel></Border>
          <Grid><TextBlock Text="WINDOWS SETTINGS NOT ON YET" Style="{StaticResource H2}"/><TextBlock x:Name="TxtRecCount" Style="{StaticResource Small}" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,0,10"/></Grid>
          <StackPanel x:Name="RecList"/>
          <TextBlock Text="IN-GAME SETTINGS FOR YOUR PC" Style="{StaticResource H2}"/>
          <StackPanel x:Name="RecGame"/>
        </StackPanel>
      </ScrollViewer>

      <!-- PERFORMANCE -->
      <ScrollViewer x:Name="PagePerf" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,200,0"><TextBlock Text="FPS &amp; Performance" Style="{StaticResource H1}"/>
            <TextBlock Text="CPU, GPU and scheduler settings for higher, steadier frame rates." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnRecPerf" Tag="Perf" Content="Apply recommended" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <TextBlock Text="PREDICTED FPS" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="22,18"><StackPanel>
            <Grid><StackPanel Margin="0,0,10,0"><TextBlock x:Name="TxtFpsGpu" FontSize="16" FontWeight="SemiBold" Foreground="White" TextTrimming="CharacterEllipsis"/>
                <TextBlock x:Name="TxtFpsHw" Style="{StaticResource Small}" TextWrapping="Wrap"/></StackPanel></Grid>
            <WrapPanel Margin="0,12,0,4">
              <TextBlock Text="RESOLUTION" Style="{StaticResource Label}" VerticalAlignment="Center" Margin="0,0,10,0"/>
              <WrapPanel x:Name="FpsRes" Margin="0,0,18,6"/>
              <TextBlock Text="QUALITY" Style="{StaticResource Label}" VerticalAlignment="Center" Margin="0,0,10,0"/>
              <WrapPanel x:Name="FpsQual" Margin="0,0,18,6"/>
              <TextBlock Text="UPSCALING (DLSS / FSR)" Style="{StaticResource Label}" VerticalAlignment="Center" Margin="0,0,10,0"/>
              <ToggleButton x:Name="SwFpsUp" Style="{StaticResource Switch}" VerticalAlignment="Center" Margin="0,0,0,6"/>
            </WrapPanel>
            <StackPanel x:Name="FpsList" Margin="0,6,0,0"/>
            <TextBlock Style="{StaticResource Small}" TextWrapping="Wrap" Margin="0,10,0,0" Foreground="#8E8E96"
              Text="Estimates from your graphics card's class and your CPU's benchmark score, for average FPS in normal play with the latest patches and drivers. Real FPS varies by map, settings and background apps, often by 20-30%. Run the Benchmark once so the CPU part uses your real score."/>
          </StackPanel></Border>
          <TextBlock Text="SETTINGS" Style="{StaticResource H2}"/>
          <StackPanel x:Name="ListPerf"/>
        </StackPanel>
      </ScrollViewer>

      <!-- INPUT -->
      <ScrollViewer x:Name="PageInput" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,200,0"><TextBlock Text="Input &amp; Latency" Style="{StaticResource H1}"/>
            <TextBlock Text="Mouse, keyboard and system latency settings for raw, consistent and responsive input." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnRecInput" Tag="Input" Content="Apply recommended" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <Border Style="{StaticResource Card}" Margin="0,12,0,10" Padding="22,18"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <Border Width="56" Height="56" CornerRadius="14" Background="#1E1E22" Margin="0,0,18,0"><TextBlock Text="&#xE916;" FontFamily="{StaticResource Icons}" FontSize="24" Foreground="#FF4A62" HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
            <StackPanel Grid.Column="1" VerticalAlignment="Center" Margin="0,0,16,0">
              <TextBlock Text="TIMER RESOLUTION" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtTimerRes" FontSize="26" FontWeight="SemiBold" Foreground="White"/>
              <TextBlock x:Name="TxtTimerSub" Style="{StaticResource Small}" Margin="0,2,0,0"/>
            </StackPanel>
            <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
              <Button x:Name="BtnTimer05" Tag="5000" Content="0.5 ms" Style="{StaticResource Btn}"/>
              <Button x:Name="BtnTimer1" Tag="10000" Content="1 ms" Style="{StaticResource Ghost}"/>
              <Button x:Name="BtnTimerOff" Tag="0" Content="Default" Style="{StaticResource Ghost}" Margin="0"/>
            </StackPanel>
          </Grid></Border>
          <UniformGrid Columns="2" Margin="-5,0,-5,4">
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <StackPanel Margin="0,0,12,0"><TextBlock Text="Mouse &amp; raw input" FontWeight="SemiBold"/><TextBlock Style="{StaticResource Small}" TextWrapping="Wrap" Text="Acceleration off, 1:1 pointer speed, flat curve and input buffer."/></StackPanel>
              <Button x:Name="BtnGoMouse" Grid.Column="1" Content="Open" Style="{StaticResource Ghost}" VerticalAlignment="Center" Margin="0"/></Grid></Border>
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <StackPanel Margin="0,0,12,0"><TextBlock Text="Keyboard &amp; Filter Keys" FontWeight="SemiBold"/><TextBlock Style="{StaticResource Small}" TextWrapping="Wrap" Text="Instant key repeat with Filter Keys, no language or Windows key surprises."/></StackPanel>
              <Button x:Name="BtnGoKeys" Grid.Column="1" Content="Open" Style="{StaticResource Ghost}" VerticalAlignment="Center" Margin="0"/></Grid></Border>
          </UniformGrid>
          <StackPanel x:Name="ListInput"/>
          <Border Style="{StaticResource Card}" Background="#121214" BorderBrush="#2A2A2F"><TextBlock Style="{StaticResource Small}" Foreground="#C9C9CF"
            Text="Biggest real wins for input delay: run your monitor at its highest refresh rate, cap FPS a few frames below it (or use NVIDIA Reflex / AMD Anti-Lag in game), and set your mouse polling rate to 1000 Hz or higher in its own software."/></Border>
        </StackPanel>
      </ScrollViewer>

      <!-- MOUSE -->
      <ScrollViewer x:Name="PageMouse" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,200,0"><TextBlock Text="Mouse" Style="{StaticResource H1}"/>
            <TextBlock Text="Raw, 1:1 aim: no acceleration, no skipped pixels, nothing between your hand and the crosshair." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnRecMouse" Tag="Mouse" Content="Apply recommended" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <Border Style="{StaticResource Card}" Margin="0,12,0,10" Padding="22,18"><Grid>
            <StackPanel Margin="0,0,180,0"><TextBlock Text="POLLING RATE TEST" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtMPoll" FontSize="34" FontWeight="Bold" Foreground="White" Text="-- Hz"/>
              <TextBlock x:Name="TxtMPollNote" Style="{StaticResource Small}" Text="Press Start, then move your mouse fast in circles for 5 seconds. Shows the real report rate your mouse sends (125 to 8000 Hz)."/>
              <ProgressBar x:Name="BarMPoll" Style="{StaticResource Bar}" Maximum="6" Margin="0,10,0,0"/></StackPanel>
            <Button x:Name="BtnMPoll" Content="Start (5 s)" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid></Border>
          <Border Style="{StaticResource Card}" Margin="0,0,0,10" Padding="22,18"><StackPanel>
            <TextBlock Text="SENSITIVITY CONVERTER" Style="{StaticResource Label}"/>
            <TextBlock Style="{StaticResource Small}" Margin="0,4,0,10" Text="Keep the same aim in every game: the same mouse movement turns you the same amount (cm/360)."/>
            <TextBlock Text="FROM" Style="{StaticResource Label}" Margin="0,0,0,6"/><WrapPanel x:Name="SensFrom"/>
            <StackPanel Orientation="Horizontal" Margin="0,4,0,10">
              <TextBlock Text="Sensitivity" VerticalAlignment="Center" Margin="0,0,8,0"/><TextBox x:Name="TxtSens" Width="90" Text="0.4" Margin="0,0,18,0"/>
              <TextBlock Text="Mouse DPI" VerticalAlignment="Center" Margin="0,0,8,0"/><TextBox x:Name="TxtDpi" Width="90" Text="800"/></StackPanel>
            <TextBlock Text="TO" Style="{StaticResource Label}" Margin="0,0,0,6"/><WrapPanel x:Name="SensTo"/>
            <TextBlock x:Name="TxtSensOut" FontSize="22" FontWeight="SemiBold" Foreground="White" Margin="0,6,0,0" TextWrapping="Wrap"/>
            <TextBlock x:Name="TxtSensSub" Style="{StaticResource Small}"/>
          </StackPanel></Border>
          <Border Style="{StaticResource Card}" Margin="0,12,0,10" Padding="22,18"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <Border Width="56" Height="56" CornerRadius="14" Background="#1E1E22" Margin="0,0,18,0" VerticalAlignment="Top"><TextBlock Text="&#xE962;" FontFamily="{StaticResource Icons}" FontSize="24" Foreground="#FF4A62" HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
            <StackPanel Grid.Column="1" Margin="0,0,16,0">
              <TextBlock Text="ACCELERATION" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtAccel" FontSize="22" FontWeight="SemiBold" Foreground="White"/>
              <Grid Margin="0,12,0,0"><TextBlock Text="Pointer speed" FontWeight="SemiBold"/><TextBlock x:Name="ValPtr" HorizontalAlignment="Right" Foreground="#FF4A62" FontWeight="SemiBold"/></Grid>
              <Slider x:Name="SlPtr" Minimum="1" Maximum="20" Value="10" SmallChange="1" LargeChange="2" IsSnapToTickEnabled="True" TickFrequency="1" Margin="0,4,0,0"/>
              <TextBlock x:Name="TxtPtr" Style="{StaticResource Small}" TextWrapping="Wrap"/>
            </StackPanel>
            <StackPanel Grid.Column="2" VerticalAlignment="Top">
              <Button x:Name="BtnPtr11" Content="Set 1:1 (6/11)" Style="{StaticResource Btn}" Margin="0,0,0,8"/>
              <Button x:Name="BtnMouseCpl" Content="Windows mouse settings" Style="{StaticResource Ghost}" Margin="0"/>
            </StackPanel>
          </Grid></Border>
          <StackPanel x:Name="ListMouse"/>
          <Border Style="{StaticResource Card}" Background="#121214" BorderBrush="#2A2A2F"><TextBlock Style="{StaticResource Small}" Foreground="#C9C9CF" TextWrapping="Wrap"
            Text="Raw input: most shooters read the mouse directly (raw input), so Windows speed and acceleration only matter on the desktop and in games without it. Turn on &quot;Raw input&quot; in game when you see it. Set DPI and polling rate (1000 Hz or more) in your mouse's own app, and change sensitivity in game, never with Windows pointer speed."/></Border>
        </StackPanel>
      </ScrollViewer>

      <!-- KEYBOARD -->
      <ScrollViewer x:Name="PageMacro" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Macros" Style="{StaticResource H1}"/>
          <TextBlock Text="Auto clicker, anti-AFK and macros you record and play back. Each one has a hotkey, so you can use it inside a game." Style="{StaticResource Sub}"/>
          <Border Style="{StaticResource Card}" Margin="0,12,0,0" Padding="16,12" Background="#2A1015"><TextBlock Style="{StaticResource Small}" TextWrapping="Wrap" Foreground="#FFB3BC" Text="Some online games ban auto clickers, macros or anti-AFK tools. Only use them where the game allows it."/></Border>
          <TextBlock Text="AUTO CLICKER" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="22,18"><StackPanel>
            <Grid><StackPanel Margin="0,0,70,0"><TextBlock x:Name="TxtClicker" FontWeight="SemiBold"/><TextBlock x:Name="TxtClickerSub" Style="{StaticResource Small}" TextWrapping="Wrap"/></StackPanel>
              <ToggleButton x:Name="SwClicker" Style="{StaticResource Switch}" HorizontalAlignment="Right" VerticalAlignment="Center"/></Grid>
            <TextBlock Text="Button" Style="{StaticResource Small}" Margin="0,14,0,6"/><WrapPanel x:Name="ClickBtnRow"/>
            <TextBlock x:Name="TxtCps" Style="{StaticResource Small}" Margin="0,8,0,6"/><Slider x:Name="SlCps" Minimum="1" Maximum="50" IsSnapToTickEnabled="True" TickFrequency="1"/>
          </StackPanel></Border>
          <TextBlock Text="ANTI-AFK" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="22,18"><StackPanel>
            <Grid><StackPanel Margin="0,0,70,0"><TextBlock x:Name="TxtAfk" FontWeight="SemiBold"/><TextBlock x:Name="TxtAfkSub" Style="{StaticResource Small}" TextWrapping="Wrap"/></StackPanel>
              <ToggleButton x:Name="SwAfk" Style="{StaticResource Switch}" HorizontalAlignment="Right" VerticalAlignment="Center"/></Grid>
            <TextBlock Text="What it does" Style="{StaticResource Small}" Margin="0,14,0,6"/><WrapPanel x:Name="AfkModeRow"/>
            <TextBlock Text="How often" Style="{StaticResource Small}" Margin="0,8,0,6"/><WrapPanel x:Name="AfkEveryRow"/>
          </StackPanel></Border>
          <TextBlock Text="MACROS" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="22,18"><StackPanel>
            <Grid><StackPanel Margin="0,0,150,0"><TextBlock x:Name="TxtMacro" FontWeight="SemiBold"/><TextBlock x:Name="TxtMacroSub" Style="{StaticResource Small}" TextWrapping="Wrap"/></StackPanel>
              <Button x:Name="BtnMacroRec" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
            <TextBlock Text="Play it" Style="{StaticResource Small}" Margin="0,14,0,6"/><WrapPanel x:Name="MacroRepRow"/>
            <TextBlock Text="Speed" Style="{StaticResource Small}" Margin="0,8,0,6"/><WrapPanel x:Name="MacroSpeedRow"/>
          </StackPanel></Border>
          <StackPanel x:Name="MacroList" Margin="0,10,0,0"/>
        </StackPanel>
      </ScrollViewer>
      <ScrollViewer x:Name="PageKeys" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,200,0"><TextBlock Text="Keyboard" Style="{StaticResource H1}"/>
            <TextBlock Text="Faster key repeat with Filter Keys, and no popups or shortcuts that pull you out of a game." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnRecKeys" Tag="Keys" Content="Apply recommended" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <TextBlock Text="KEY TESTER" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="22,18"><StackPanel>
            <Grid><TextBlock x:Name="TxtKeyTest" Style="{StaticResource Small}" Margin="0,0,180,0" VerticalAlignment="Center" Text="Checks every key works and catches chatter: a worn switch that types twice from one press. Press Start, then press each key once, slowly."/>
              <Button x:Name="BtnKeyTest" Content="Start" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
            <WrapPanel x:Name="KeyChips" Margin="0,10,0,0"/>
          </StackPanel></Border>
          <TextBlock Text="FILTER KEYS" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="22,18"><StackPanel>
            <TextBlock x:Name="TxtFk" FontSize="18" FontWeight="SemiBold" Foreground="White"/>
            <TextBlock Style="{StaticResource Small}" TextWrapping="Wrap" Margin="0,4,0,12" Text="Windows' Filter Keys can make held keys repeat much faster than the normal keyboard settings allow (as fast as every 5 ms). Great for fast menus, building, chat and typing. Key presses themselves are never delayed: acceptance delay and bounce stay at 0."/>
            <WrapPanel x:Name="FkPresets" Margin="0,0,0,10"/>
            <UniformGrid Columns="2" Margin="-8,0">
              <StackPanel Margin="8,0"><Grid><TextBlock Text="Delay before repeat"/><TextBlock x:Name="ValFkDelay" HorizontalAlignment="Right" Foreground="#FF4A62" FontWeight="SemiBold"/></Grid>
                <Slider x:Name="SlFkDelay" Minimum="100" Maximum="1000" Value="200" SmallChange="10" LargeChange="50" IsSnapToTickEnabled="True" TickFrequency="10" Margin="0,4,0,0"/></StackPanel>
              <StackPanel Margin="8,0"><Grid><TextBlock Text="Repeat every"/><TextBlock x:Name="ValFkRate" HorizontalAlignment="Right" Foreground="#FF4A62" FontWeight="SemiBold"/></Grid>
                <Slider x:Name="SlFkRate" Minimum="5" Maximum="100" Value="15" SmallChange="1" LargeChange="5" IsSnapToTickEnabled="True" TickFrequency="1" Margin="0,4,0,0"/></StackPanel>
            </UniformGrid>
            <Grid Margin="0,12,0,0"><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <TextBox x:Name="TxtFkTest" Height="34" Padding="10,0" ToolTip="Hold a key here to feel the repeat speed"/>
              <TextBlock x:Name="TxtFkHint" Text="Hold a key here to test..." Foreground="#5E5E66" Margin="12,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
              <Button x:Name="BtnFkApply" Grid.Column="1" Content="Apply custom" Style="{StaticResource Btn}" Margin="8,0,0,0"/></Grid>
          </StackPanel></Border>
          <TextBlock Text="SETTINGS" Style="{StaticResource H2}"/>
          <StackPanel x:Name="ListKeys"/>
        </StackPanel>
      </ScrollViewer>

      <!-- NETWORK -->
      <ScrollViewer x:Name="PageNet" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,200,0"><TextBlock Text="Network &amp; Wi-Fi" Style="{StaticResource H1}"/>
            <TextBlock Text="Lower ping on Ethernet and Wi-Fi, test your connection, pick the fastest DNS and repair networking." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnRecNet" Tag="Net" Content="Apply recommended" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <StackPanel x:Name="ListNet" Margin="0,12,0,0"/>

          <TextBlock Text="MAC ADDRESS CHANGER" Style="{StaticResource H2}"/>
          <TextBlock Style="{StaticResource Small}" Margin="2,0,0,10" Text="Give a network adapter a new MAC address (the hardware ID routers and networks see). Random makes a valid one; Original puts back the one the adapter came with. The adapter disconnects for a few seconds. Right-click an adapter for more."/>
          <StackPanel x:Name="MacList"/>

          <Grid Margin="0,0,0,0"><TextBlock Text="TCP OPTIMIZER" Style="{StaticResource H2}"/>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,0,8">
              <Button x:Name="BtnTcpUndo" Content="Windows defaults" Style="{StaticResource Ghost}" Padding="12,6"/>
              <Button x:Name="BtnRecTcp" Tag="Tcp" Content="Apply optimal" Style="{StaticResource Btn}" Padding="12,6" Margin="0"/></StackPanel></Grid>
          <TextBlock Style="{StaticResource Small}" TextWrapping="Wrap" Margin="2,0,0,10" Text="The same global TCP/IP settings TCP Optimizer changes, read live from Windows. &quot;Apply optimal&quot; turns on the recommended ones; &quot;Windows defaults&quot; puts back every TCP value Hype Tweaks changed."/>
          <StackPanel x:Name="ListTcp"/>
          <TextBlock Text="GAME SERVER PING" Style="{StaticResource H2}" Margin="0,18,0,10"/>
          <Border Style="{StaticResource Card}" Padding="22,18"><StackPanel>
            <Grid><TextBlock x:Name="TxtGamePing" Style="{StaticResource Small}" Margin="0,0,170,0" VerticalAlignment="Center" Text="Valorant, Fortnite and many other games run their servers in these Amazon regions, so this is close to the ping you get in game. Pick the lowest region the game offers."/>
              <Button x:Name="BtnGamePing" Content="Test game regions" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
            <StackPanel x:Name="GamePingList" Margin="0,10,0,0"/>
          </StackPanel></Border>
          <TextBlock Text="FIND WHERE LAG STARTS" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="22,18"><StackPanel>
            <Grid><TextBlock x:Name="TxtTrace" Style="{StaticResource Small}" Margin="0,0,330,0" VerticalAlignment="Center" Text="Traces every hop between you and a server and shows which one adds the delay: your own network, your internet provider, or the far end."/>
              <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center"><TextBox x:Name="TxtTraceHost" Width="210" Text="1.1.1.1" Margin="0,0,8,0" ToolTip="A server address or name, e.g. 1.1.1.1 or a game server IP"/>
                <Button x:Name="BtnTrace" Content="Trace" Style="{StaticResource Btn}" Margin="0"/></StackPanel></Grid>
            <ProgressBar x:Name="TraceBusy" Style="{StaticResource Bar}" IsIndeterminate="True" Height="4" Margin="0,10,0,0" Visibility="Collapsed"/>
            <StackPanel x:Name="TraceList" Margin="0,10,0,0"/>
          </StackPanel></Border>

          <TextBlock Text="INTERNET SPEED TEST" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="24,20"><StackPanel>
            <Grid>
              <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/></Grid.ColumnDefinitions>
              <Grid Width="230" Height="150">
                <Path Data="M 15,125 A 100,100 0 1 1 215,125" Stroke="#232327" StrokeThickness="14" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
                <Path x:Name="SpdArc" Stroke="{StaticResource AccentBrush}" StrokeThickness="14" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
                <StackPanel VerticalAlignment="Center" HorizontalAlignment="Center" Margin="0,10,0,0">
                  <TextBlock x:Name="TxtSpdLive" Text="--" FontSize="38" FontWeight="Bold" Foreground="White" HorizontalAlignment="Center"/>
                  <TextBlock x:Name="TxtSpdPhase" Text="Mbps" Style="{StaticResource Small}" HorizontalAlignment="Center"/></StackPanel>
                <TextBlock Text="0" Style="{StaticResource Small}" FontSize="10" VerticalAlignment="Bottom" Margin="10,0,0,0"/>
                <TextBlock Text="1 Gbps" Style="{StaticResource Small}" FontSize="10" VerticalAlignment="Bottom" HorizontalAlignment="Right"/>
              </Grid>
              <StackPanel Grid.Column="1" Margin="26,0,0,0" VerticalAlignment="Center">
                <UniformGrid Columns="4">
                  <StackPanel><TextBlock Text="DOWNLOAD" Style="{StaticResource Label}"/><TextBlock x:Name="TxtSpdDown" Text="--" FontSize="26" FontWeight="Bold"/><TextBlock Text="Mbps" Style="{StaticResource Small}"/></StackPanel>
                  <StackPanel><TextBlock Text="UPLOAD" Style="{StaticResource Label}"/><TextBlock x:Name="TxtSpdUp" Text="--" FontSize="26" FontWeight="Bold"/><TextBlock Text="Mbps" Style="{StaticResource Small}"/></StackPanel>
                  <StackPanel><TextBlock Text="PING" Style="{StaticResource Label}"/><TextBlock x:Name="TxtSpdPing" Text="--" FontSize="26" FontWeight="Bold"/><TextBlock x:Name="TxtSpdJit" Text="ms" Style="{StaticResource Small}"/></StackPanel>
                  <StackPanel><TextBlock Text="LAG UNDER LOAD" Style="{StaticResource Label}"/><TextBlock x:Name="TxtSpdGrade" Text="--" FontSize="26" FontWeight="Bold"/><TextBlock x:Name="TxtSpdLoaded" Text="bufferbloat" Style="{StaticResource Small}"/></StackPanel>
                </UniformGrid>
                <TextBlock x:Name="TxtSpdSub" Style="{StaticResource Small}" TextWrapping="Wrap" Margin="0,12,0,12" Text="Tests against Cloudflare's nearest server for about 20 seconds. Close downloads and streams first for a true result."/>
                <StackPanel Orientation="Horizontal">
                  <Button x:Name="BtnSpeed" Style="{StaticResource BtnBig}" Width="180"><StackPanel Orientation="Horizontal"><TextBlock Text="&#xE768;" FontFamily="{StaticResource Icons}" VerticalAlignment="Center" Margin="0,0,10,0"/><TextBlock x:Name="TxtSpeedBtn" Text="Start test"/></StackPanel></Button>
                  <TextBlock x:Name="TxtSpdServer" Style="{StaticResource Small}" VerticalAlignment="Center" Margin="16,0,0,0" TextWrapping="Wrap" MaxWidth="320"/></StackPanel>
              </StackPanel>
            </Grid>
            <Expander x:Name="SpdHistBox" Header="Previous results" Foreground="#9A9AA2" Margin="0,16,0,0"><StackPanel x:Name="SpdHist" Margin="0,8,0,0"/></Expander>
          </StackPanel></Border>

          <TextBlock Text="PING &amp; JITTER TEST" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}"><StackPanel>
            <TextBlock Style="{StaticResource Small}" Text="Ping any servers (comma separated). For games, steady jitter and 0% loss matter more than the lowest ping."/>
            <Grid Margin="0,10"><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <TextBox x:Name="TxtHosts" Text="1.1.1.1, 8.8.8.8, google.com"/>
              <Button x:Name="BtnPing" Grid.Column="1" Content="Run test" Style="{StaticResource Btn}" Margin="8,0,0,0"/></Grid>
            <TextBox x:Name="TxtPingOut" Style="{StaticResource Log}" Height="110"/>
          </StackPanel></Border>

          <TextBlock Text="DNS" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}"><StackPanel>
            <TextBlock x:Name="TxtDnsCurrent" Text="Current DNS: ..." FontWeight="SemiBold"/>
            <TextBlock Style="{StaticResource Small}" Margin="0,4,0,10" Text="A faster DNS speeds up connecting to servers and loading web pages. It does not change in-game ping."/>
            <WrapPanel>
              <Button x:Name="BtnDnsBench" Content="Benchmark DNS" Style="{StaticResource Btn}" Margin="0,0,8,8"/>
              <Button Tag="Cloudflare" Content="Use Cloudflare" Style="{StaticResource Ghost}" Margin="0,0,8,8" x:Name="BtnDns1"/>
              <Button Tag="Google" Content="Use Google" Style="{StaticResource Ghost}" Margin="0,0,8,8" x:Name="BtnDns2"/>
              <Button Tag="Quad9" Content="Use Quad9" Style="{StaticResource Ghost}" Margin="0,0,8,8" x:Name="BtnDns3"/>
              <Button Tag="AdGuard" Content="Use AdGuard (blocks ads)" Style="{StaticResource Ghost}" Margin="0,0,8,8" x:Name="BtnDns5"/>
              <Button Tag="OpenDNS" Content="Use OpenDNS" Style="{StaticResource Ghost}" Margin="0,0,8,8" x:Name="BtnDns6"/>
              <Button Tag="Auto" Content="Automatic (ISP)" Style="{StaticResource Ghost}" Margin="0,0,8,8" x:Name="BtnDns4"/>
            </WrapPanel>
            <Grid Margin="0,0,0,10"><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <TextBox x:Name="TxtDnsCustom" Height="34" Padding="10,0" ToolTip="Custom DNS servers, comma separated (IPv4 or IPv6), e.g. 1.1.1.1, 8.8.8.8"/>
              <Button x:Name="BtnDnsCustom" Grid.Column="1" Content="Use custom DNS" Style="{StaticResource Ghost}" Margin="8,0,0,0"/></Grid>
            <TextBox x:Name="TxtDnsOut" Style="{StaticResource Log}" Height="110"/>
          </StackPanel></Border>

          <TextBlock Text="REPAIR" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}"><Grid>
            <TextBlock Style="{StaticResource Small}" Margin="0,0,330,0" VerticalAlignment="Center" Text="Fixes most &quot;connected but no internet&quot;, slow lookup and odd lag problems. A network reset needs a restart."/>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
              <Button x:Name="BtnFlushDns" Content="Flush DNS cache" Style="{StaticResource Ghost}"/>
              <Button x:Name="BtnResetNet" Content="Reset network stack" Style="{StaticResource Danger}" Margin="0"/>
            </StackPanel></Grid></Border>
        </StackPanel>
      </ScrollViewer>

      <!-- PRIVACY -->
      <ScrollViewer x:Name="PagePriv" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,200,0"><TextBlock Text="Privacy &amp; Bloat" Style="{StaticResource H1}"/>
            <TextBlock Text="Turn off tracking, ads and background services that take CPU, RAM and bandwidth." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnRecPriv" Tag="Priv" Content="Apply recommended" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <StackPanel x:Name="ListPriv" Margin="0,12,0,0"/>
        </StackPanel>
      </ScrollViewer>

      <!-- MONITOR -->
      <ScrollViewer x:Name="PageMon" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Monitor" Style="{StaticResource H1}"/>
          <TextBlock Text="Live CPU, GPU, memory, disk, network, clocks and temperatures over the last 2 minutes, plus driver and Windows Update checks and driver installs." Style="{StaticResource Sub}" Margin="0,4,0,18"/>
          <UniformGrid x:Name="MonGrid" Columns="3" Margin="0,0,-10,0"/>
          <TextBlock Text="DRIVERS &amp; UPDATES" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}"><StackPanel>
            <Grid>
              <TextBlock x:Name="TxtUpdState" Text="Not checked yet." Style="{StaticResource Small}" VerticalAlignment="Center" Margin="0,0,160,0"/>
              <Button x:Name="BtnCheckUpd" Content="Run checks" Style="{StaticResource Btn}" HorizontalAlignment="Right" Margin="0"/>
            </Grid>
            <StackPanel x:Name="UpdList" Margin="0,6,0,0"/>
            <Border Background="#0C0C0E" BorderBrush="#232327" BorderThickness="1" CornerRadius="12" Padding="16,14" Margin="0,14,0,0"><StackPanel>
              <Grid><StackPanel Margin="0,0,330,0"><TextBlock Text="DRIVER UPDATES FROM WINDOWS UPDATE" Style="{StaticResource Label}"/>
                  <TextBlock x:Name="TxtDrv" Style="{StaticResource Small}" TextWrapping="Wrap" Text="Finds newer drivers Microsoft has for your devices (chipset, audio, network, Bluetooth, touchpad...) and installs the ones you tick."/></StackPanel>
                <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
                  <Button x:Name="BtnDrvFind" Content="Find driver updates" Style="{StaticResource Btn}"/>
                  <Button x:Name="BtnDrvInstall" Content="Install selected" Style="{StaticResource Ghost}" Margin="0" IsEnabled="False"/></StackPanel></Grid>
              <ProgressBar x:Name="DrvBusy" Style="{StaticResource Bar}" IsIndeterminate="True" Height="4" Margin="0,10,0,0" Visibility="Collapsed"/>
              <StackPanel x:Name="DrvList" Margin="0,8,0,0"/>
            </StackPanel></Border>
            <WrapPanel Margin="0,14,0,0">
              <Button x:Name="BtnOpenWU" Content="Open Windows Update" Style="{StaticResource Ghost}" Margin="0,0,8,0"/>
              <Button x:Name="BtnGpuDriver" Content="Get latest GPU driver" Style="{StaticResource Ghost}" Margin="0,0,8,0"/>
              <Button x:Name="BtnDevMgr" Content="Device Manager" Style="{StaticResource Ghost}" Margin="0"/>
            </WrapPanel>
          </StackPanel></Border>
        </StackPanel>
      </ScrollViewer>

      <!-- FIXER -->
      <ScrollViewer x:Name="PageFixer" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Fixer" Style="{StaticResource H1}"/>
          <TextBlock Text="One-click repairs for common Windows problems. Run one fix at a time; the result shows in the log." Style="{StaticResource Sub}" Margin="0,4,0,14"/>
          <TextBox x:Name="TxtFixOut" Style="{StaticResource Log}" Height="120" Margin="0,0,0,14" Text="Pick a fix below."/>
          <StackPanel x:Name="FixList"/>
        </StackPanel>
      </ScrollViewer>

      <!-- GAME PROFILES -->
      <ScrollViewer x:Name="PageProfiles" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Game Profiles" Style="{StaticResource H1}"/>
          <TextBlock Text="One click sets your Ethernet and Wi-Fi drivers, NVIDIA graphics driver and Windows game settings for how you play. Switching undoes what the last profile changed, and every change is backed up." Style="{StaticResource Sub}" Margin="0,4,0,8"/>
          <TextBlock x:Name="TxtProfHw" Style="{StaticResource Small}" Margin="0,0,0,14"/>
          <StackPanel x:Name="ProfileList"/>
          <Border Style="{StaticResource Card}" Background="#121214" BorderBrush="#2A2A2F"><TextBlock Style="{StaticResource Small}" Foreground="#C9C9CF"
            Text="Each setting a profile uses also has its own switch on the Network, FPS &amp; Performance and Display pages, so you can fine-tune after picking a profile. Settings your PC has no hardware for (for example Wi-Fi on a desktop) are skipped."/></Border>
        </StackPanel>
      </ScrollViewer>

      <!-- COLOR & QUALITY -->
      <ScrollViewer x:Name="PageColor" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Color &amp; Quality" Style="{StaticResource H1}"/>
          <TextBlock Text="Change your screen's colors and resolution and see it live. Every change goes back by itself after 15 seconds unless you click Keep, so you can never get stuck with a bad picture." Style="{StaticResource Sub}" Margin="0,4,0,14"/>
          <Border x:Name="KeepBar" Visibility="Collapsed" CornerRadius="12" Padding="18,12" Margin="0,0,0,12" Background="#24161A" BorderBrush="#FF2E4A" BorderThickness="1"><Grid>
            <TextBlock x:Name="TxtKeep" VerticalAlignment="Center" FontWeight="SemiBold" Foreground="White" Margin="0,0,200,0" TextWrapping="Wrap"/>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right"><Button x:Name="BtnKeep" Content="Keep" Style="{StaticResource Btn}"/><Button x:Name="BtnRevert" Content="Revert" Style="{StaticResource Ghost}" Margin="0"/></StackPanel>
          </Grid></Border>
          <Border Style="{StaticResource Card}" Padding="22,18" Margin="0,0,0,12"><Grid>
            <StackPanel Margin="0,0,250,0"><TextBlock Text="OLED LOOK" Style="{StaticResource Label}"/>
              <TextBlock Text="Deep blacks, punchy colors" FontSize="20" FontWeight="SemiBold" Foreground="White" Margin="0,4,0,2"/>
              <TextBlock x:Name="TxtOled" Style="{StaticResource Small}" TextWrapping="Wrap" Text="Darkens near-black to true black, adds contrast and color (vibrance on NVIDIA), and can switch Windows and apps to dark mode. It can't turn off pixels like a real OLED, but it gets close. Goes back by itself unless you click Keep."/></StackPanel>
            <StackPanel HorizontalAlignment="Right" VerticalAlignment="Center">
              <Button x:Name="BtnOled" Content="Try OLED look" Style="{StaticResource Btn}" Margin="0,0,0,8"/>
              <Grid><TextBlock Text="Dark mode everywhere" VerticalAlignment="Center" Foreground="#C9C9CF" Margin="0,0,56,0"/><ToggleButton x:Name="SwDarkMode" Style="{StaticResource Switch}" HorizontalAlignment="Right"/></Grid></StackPanel></Grid></Border>
          <TextBlock Text="PRESETS" Style="{StaticResource H2}" Margin="2,0,0,10"/>
          <WrapPanel x:Name="PresetPanel" Margin="0,0,0,8"/>
          <Grid>
            <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition/></Grid.ColumnDefinitions>
            <Border Style="{StaticResource Card}" Margin="0,0,6,10"><StackPanel>
              <TextBlock Text="COLOR" Style="{StaticResource Label}" Margin="0,0,0,4"/>
              <Grid Margin="0,8,0,0"><TextBlock Text="Digital vibrance (saturation)"/><TextBlock x:Name="ValVib" HorizontalAlignment="Right" Foreground="#FF4A62" FontWeight="SemiBold"/></Grid>
              <Slider x:Name="SlVib" Minimum="50" Maximum="100" Value="50" SmallChange="1" LargeChange="5" IsSnapToTickEnabled="True" TickFrequency="1"/>
              <Grid Margin="0,8,0,0"><TextBlock Text="Brightness"/><TextBlock x:Name="ValBright" HorizontalAlignment="Right" Foreground="#FF4A62" FontWeight="SemiBold"/></Grid>
              <Slider x:Name="SlBright" Minimum="-30" Maximum="30" Value="0" SmallChange="1" LargeChange="5" IsSnapToTickEnabled="True" TickFrequency="1"/>
              <Grid Margin="0,8,0,0"><TextBlock Text="Contrast"/><TextBlock x:Name="ValContrast" HorizontalAlignment="Right" Foreground="#FF4A62" FontWeight="SemiBold"/></Grid>
              <Slider x:Name="SlContrast" Minimum="-30" Maximum="30" Value="0" SmallChange="1" LargeChange="5" IsSnapToTickEnabled="True" TickFrequency="1"/>
              <Grid Margin="0,8,0,0"><TextBlock Text="Gamma (shadow detail)"/><TextBlock x:Name="ValGamma" HorizontalAlignment="Right" Foreground="#FF4A62" FontWeight="SemiBold"/></Grid>
              <Slider x:Name="SlGamma" Minimum="60" Maximum="180" Value="100" SmallChange="1" LargeChange="10" IsSnapToTickEnabled="True" TickFrequency="1"/>
              <Grid Margin="0,8,0,0"><TextBlock Text="Color temperature (warm - cool)"/><TextBlock x:Name="ValTemp" HorizontalAlignment="Right" Foreground="#FF4A62" FontWeight="SemiBold"/></Grid>
              <Slider x:Name="SlTemp" Minimum="-50" Maximum="50" Value="0" SmallChange="1" LargeChange="5" IsSnapToTickEnabled="True" TickFrequency="1"/>
              <TextBlock x:Name="TxtColorNote" Style="{StaticResource Small}" Margin="0,10,0,0"/>
            </StackPanel></Border>
            <Border Grid.Column="1" Style="{StaticResource Card}" Margin="6,0,0,10"><StackPanel>
              <TextBlock Text="PREVIEW" Style="{StaticResource Label}" Margin="0,0,0,10"/>
              <Border Height="46" CornerRadius="8"><Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
                <GradientStop Color="#FF0000" Offset="0"/><GradientStop Color="#FFFF00" Offset="0.17"/><GradientStop Color="#00FF00" Offset="0.33"/><GradientStop Color="#00FFFF" Offset="0.5"/>
                <GradientStop Color="#0000FF" Offset="0.67"/><GradientStop Color="#FF00FF" Offset="0.83"/><GradientStop Color="#FF0000" Offset="1"/></LinearGradientBrush></Border.Background></Border>
              <UniformGrid Columns="5" Height="58" Margin="0,8,0,0">
                <Border Background="#E0AC69" CornerRadius="8" Margin="0,0,4,0"><TextBlock Text="Skin" Foreground="#3A2412" FontSize="11" FontWeight="SemiBold" VerticalAlignment="Bottom" Margin="6,0,0,4"/></Border>
                <Border Background="#4A90E2" CornerRadius="8" Margin="2,0"><TextBlock Text="Sky" Foreground="White" FontSize="11" FontWeight="SemiBold" VerticalAlignment="Bottom" Margin="6,0,0,4"/></Border>
                <Border Background="#3FA34D" CornerRadius="8" Margin="2,0"><TextBlock Text="Grass" Foreground="White" FontSize="11" FontWeight="SemiBold" VerticalAlignment="Bottom" Margin="6,0,0,4"/></Border>
                <Border Background="#FF6B35" CornerRadius="8" Margin="2,0"><TextBlock Text="Sunset" Foreground="White" FontSize="11" FontWeight="SemiBold" VerticalAlignment="Bottom" Margin="6,0,0,4"/></Border>
                <Border Background="#C81E3A" CornerRadius="8" Margin="4,0,0,0"><TextBlock Text="Enemy" Foreground="White" FontSize="11" FontWeight="SemiBold" VerticalAlignment="Bottom" Margin="6,0,0,4"/></Border>
              </UniformGrid>
              <TextBlock Text="Grayscale" Style="{StaticResource Small}" Margin="0,10,0,4"/>
              <UniformGrid Columns="11" Height="26">
                <Rectangle Fill="#000000"/><Rectangle Fill="#1A1A1A"/><Rectangle Fill="#333333"/><Rectangle Fill="#4D4D4D"/><Rectangle Fill="#666666"/><Rectangle Fill="#808080"/>
                <Rectangle Fill="#999999"/><Rectangle Fill="#B3B3B3"/><Rectangle Fill="#CCCCCC"/><Rectangle Fill="#E6E6E6"/><Rectangle Fill="#FFFFFF"/>
              </UniformGrid>
              <TextBlock Text="Shadow detail: you should just see all 6 steps (enemies hiding in dark corners)" Style="{StaticResource Small}" Margin="0,10,0,4"/>
              <UniformGrid Columns="6" Height="30">
                <Rectangle Fill="#000000"/><Rectangle Fill="#060606"/><Rectangle Fill="#0C0C0C"/><Rectangle Fill="#131313"/><Rectangle Fill="#1A1A1A"/><Rectangle Fill="#222222"/>
              </UniformGrid>
            </StackPanel></Border>
          </Grid>
          <TextBlock Text="RESOLUTION &amp; REFRESH RATE" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="260"/><ColumnDefinition/></Grid.ColumnDefinitions>
            <ListBox x:Name="ModeList" Style="{StaticResource Rows}" Height="200"/>
            <StackPanel Grid.Column="1" Margin="20,0,0,0">
              <TextBlock Text="CURRENT" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtModeCur" FontSize="22" FontWeight="SemiBold"/>
              <TextBlock Style="{StaticResource Small}" Margin="0,6,0,12" Text="Pick a mode on the left and click Apply. Lower resolution = more FPS but a softer picture; the highest refresh rate is smoothest. If the screen goes black, just wait: it comes back in 15 seconds."/>
              <WrapPanel>
                <Button x:Name="BtnModeApply" Content="Apply mode" Style="{StaticResource Btn}" Margin="0,0,8,8"/>
                <Button x:Name="BtnHdr" Content="HDR settings" Style="{StaticResource Ghost}" Margin="0,0,8,8"/>
                <Button x:Name="BtnScaling" Content="Scaling (text size)" Style="{StaticResource Ghost}" Margin="0,0,8,8"/>
                <Button x:Name="BtnNight" Content="Night light" Style="{StaticResource Ghost}" Margin="0,0,0,8"/>
              </WrapPanel>
            </StackPanel>
          </Grid></Border>
        </StackPanel>
      </ScrollViewer>

      <!-- TASK MANAGER -->
      <Grid x:Name="PageTasks" Visibility="Collapsed" Margin="32,6,32,14">
        <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition/></Grid.RowDefinitions>
        <StackPanel><TextBlock Text="Task Manager" Style="{StaticResource H1}"/>
          <TextBlock x:Name="TxtTaskSub" Style="{StaticResource Sub}" Text="Everything running on your PC, updated every 2 seconds. End what you don't need before gaming."/></StackPanel>
        <UniformGrid Grid.Row="1" Columns="4" Margin="-5,14,-5,4">
          <Border Style="{StaticResource Card}" Margin="5,0,5,8" Padding="16,12"><StackPanel><TextBlock Text="CPU" Style="{StaticResource Label}"/>
            <TextBlock x:Name="TkCpu" Text="--" FontSize="22" FontWeight="Bold"/><ProgressBar x:Name="TkCpuBar" Style="{StaticResource Bar}" Margin="0,6,0,0"/></StackPanel></Border>
          <Border Style="{StaticResource Card}" Margin="5,0,5,8" Padding="16,12"><StackPanel><TextBlock Text="MEMORY" Style="{StaticResource Label}"/>
            <TextBlock x:Name="TkRam" Text="--" FontSize="22" FontWeight="Bold"/><ProgressBar x:Name="TkRamBar" Style="{StaticResource Bar}" Margin="0,6,0,0"/></StackPanel></Border>
          <Border Style="{StaticResource Card}" Margin="5,0,5,8" Padding="16,12"><StackPanel><TextBlock Text="PROCESSES" Style="{StaticResource Label}"/>
            <TextBlock x:Name="TkCount" Text="--" FontSize="22" FontWeight="Bold"/><TextBlock x:Name="TkThreads" Style="{StaticResource Small}" Margin="0,4,0,0"/></StackPanel></Border>
          <Border Style="{StaticResource Card}" Margin="5,0,5,8" Padding="16,12"><StackPanel><TextBlock Text="HEAVIEST" Style="{StaticResource Label}"/>
            <TextBlock x:Name="TkTop" Text="--" FontSize="22" FontWeight="Bold" TextTrimming="CharacterEllipsis"/><TextBlock x:Name="TkTopSub" Style="{StaticResource Small}" Margin="0,4,0,0"/></StackPanel></Border>
        </UniformGrid>
        <Grid Grid.Row="2" Margin="0,4,0,10">
          <Grid Width="280" HorizontalAlignment="Left">
            <TextBox x:Name="TxtTaskSearch" Height="34" Padding="34,0,10,0"/>
            <TextBlock Text="&#xE721;" FontFamily="{StaticResource Icons}" Foreground="#77777F" Margin="12,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
            <TextBlock x:Name="TxtTaskHint" Text="Search name or PID..." Foreground="#5E5E66" Margin="35,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
          </Grid>
          <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
            <TextBlock Text="SORT" Style="{StaticResource Label}" VerticalAlignment="Center" Margin="0,0,10,0"/>
            <Button x:Name="BtnSortCpu" Tag="Cpu" Content="CPU" Style="{StaticResource Btn}" Padding="14,7"/>
            <Button x:Name="BtnSortMem" Tag="Mem" Content="Memory" Style="{StaticResource Ghost}" Padding="14,7"/>
            <Button x:Name="BtnSortName" Tag="Name" Content="Name" Style="{StaticResource Ghost}" Padding="14,7" Margin="0"/>
          </StackPanel>
        </Grid>
        <Grid Grid.Row="3" Margin="19,0,23,6">
          <Grid.ColumnDefinitions><ColumnDefinition Width="44"/><ColumnDefinition/><ColumnDefinition Width="150"/><ColumnDefinition Width="170"/><ColumnDefinition Width="150"/></Grid.ColumnDefinitions>
          <TextBlock Grid.Column="1" Text="NAME" Style="{StaticResource Label}"/>
          <TextBlock Grid.Column="2" Text="CPU" Style="{StaticResource Label}"/><TextBlock Grid.Column="3" Text="MEMORY" Style="{StaticResource Label}"/>
        </Grid>
        <ListBox x:Name="TaskList" Grid.Row="4" Style="{StaticResource Rows}">
          <ListBox.ContextMenu><ContextMenu x:Name="TaskMenu">
            <MenuItem x:Name="TmOpen" Header="Open file location"/>
            <MenuItem x:Name="TmSearch" Header="Search the web for this process"/>
            <Separator/>
            <MenuItem x:Name="TmHigh" Header="Priority: High" Tag="High"/>
            <MenuItem x:Name="TmAbove" Header="Priority: Above normal" Tag="AboveNormal"/>
            <MenuItem x:Name="TmNormal" Header="Priority: Normal" Tag="Normal"/>
            <MenuItem x:Name="TmBelow" Header="Priority: Below normal" Tag="BelowNormal"/>
            <Separator/>
            <MenuItem x:Name="TmEnd" Header="End process"/>
            <MenuItem x:Name="TmEndAll" Header="End all with this name"/>
          </ContextMenu></ListBox.ContextMenu>
          <ListBox.ItemTemplate><DataTemplate><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="44"/><ColumnDefinition/><ColumnDefinition Width="150"/><ColumnDefinition Width="170"/><ColumnDefinition Width="150"/></Grid.ColumnDefinitions>
            <Border Width="30" Height="30" CornerRadius="9" Background="#1E1E22" HorizontalAlignment="Left"><TextBlock Text="{Binding Initial}" Foreground="#FF4A62" FontWeight="Bold" HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
            <StackPanel Grid.Column="1" VerticalAlignment="Center" Margin="0,0,10,0">
              <TextBlock Text="{Binding Name}" TextTrimming="CharacterEllipsis" FontWeight="SemiBold"/>
              <TextBlock Foreground="#77777F" FontSize="11"><Run Text="PID "/><Run Text="{Binding Id, Mode=OneWay}"/></TextBlock></StackPanel>
            <StackPanel Grid.Column="2" VerticalAlignment="Center" Margin="0,0,16,0">
              <TextBlock Text="{Binding CpuText}"/><ProgressBar Style="{StaticResource Bar}" Height="4" Margin="0,4,0,0" Maximum="100" Value="{Binding Cpu, Mode=OneWay}"/></StackPanel>
            <StackPanel Grid.Column="3" VerticalAlignment="Center" Margin="0,0,16,0">
              <TextBlock Text="{Binding MemText}"/><ProgressBar Style="{StaticResource Bar}" Height="4" Margin="0,4,0,0" Maximum="25" Value="{Binding MemPct, Mode=OneWay}"/></StackPanel>
            <StackPanel Grid.Column="4" Orientation="Horizontal" HorizontalAlignment="Right">
              <Button Content="End" Tag="{Binding}" Style="{StaticResource Ghost}" Padding="12,4" Margin="0,0,6,0" ToolTip="End this process"/>
              <Button Content="End all" Tag="{Binding Name}" Style="{StaticResource Danger}" Padding="10,4" Margin="0" ToolTip="End every process with this name"/>
            </StackPanel>
          </Grid></DataTemplate></ListBox.ItemTemplate>
        </ListBox>
      </Grid>

      <!-- SYSTEM DETAILS (opened from the dashboard's System card) -->
      <ScrollViewer x:Name="PageSys" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid><StackPanel Margin="0,0,220,0"><TextBlock Text="System details" Style="{StaticResource H1}"/>
            <TextBlock Text="Everything about your PC's hardware, drivers and Windows." Style="{StaticResource Sub}"/></StackPanel>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
              <Button x:Name="BtnSysCopy" Content="Copy all" Style="{StaticResource Ghost}"/>
              <Button x:Name="BtnSysBack" Content="Back" Style="{StaticResource Btn}" Margin="0"/></StackPanel></Grid>
          <StackPanel x:Name="SysDetail" Margin="0,16,0,0"/>
        </StackPanel>
      </ScrollViewer>

      <!-- SEARCH RESULTS -->
      <!-- GRAPHICS CARD -->
      <ScrollViewer x:Name="PageGpu" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Graphics Card" Style="{StaticResource H1}"/>
          <TextBlock Text="Live clocks, power, temperature and PCIe link of your graphics card, and the tools to tune it." Style="{StaticResource Sub}" Margin="0,4,0,18"/>
          <Border Style="{StaticResource Card}" Padding="22,18" Margin="0,0,0,10"><StackPanel>
            <TextBlock x:Name="TxtGpuName" FontSize="20" FontWeight="SemiBold" Foreground="White"/>
            <TextBlock x:Name="TxtGpuDrv" Style="{StaticResource Small}" Margin="0,2,0,0"/>
            <UniformGrid x:Name="GpuGrid" Columns="4" Margin="-5,14,-5,0"/>
            <TextBlock x:Name="TxtGpuNote" Style="{StaticResource Small}" Margin="0,6,0,0"/>
          </StackPanel></Border>
          <TextBlock Text="TUNING TOOLS" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="22,18"><StackPanel>
            <TextBlock Style="{StaticResource Small}" Margin="0,0,0,12" Text="Overclocking and undervolting change clocks and voltages. Hype Tweaks only reads them, so nothing here can harm your card. To tune, use one of these and change a little at a time, testing a game after each step."/>
            <WrapPanel x:Name="GpuTools"/>
          </StackPanel></Border>
        </StackPanel>
      </ScrollViewer>

      <!-- AUDIO -->
      <ScrollViewer x:Name="PageAudio" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,200,0"><TextBlock Text="Audio" Style="{StaticResource H1}"/>
            <TextBlock Text="Clear, steady game sound: no volume ducking or surprises, and quick links to every sound setting." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnRecAudio" Tag="Audio" Content="Apply recommended" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <Border Style="{StaticResource Card}" Margin="0,12,0,10" Padding="22,18"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/></Grid.ColumnDefinitions>
            <Border Width="56" Height="56" CornerRadius="14" Background="#1E1E22" Margin="0,0,18,0" VerticalAlignment="Top"><TextBlock Text="&#xE767;" FontFamily="{StaticResource Icons}" FontSize="24" Foreground="#FF4A62" HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
            <StackPanel Grid.Column="1">
              <TextBlock Text="OUTPUT DEVICE" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtAudioDev" FontSize="20" FontWeight="SemiBold" Foreground="White" TextTrimming="CharacterEllipsis"/>
              <TextBlock x:Name="TxtAudioSub" Style="{StaticResource Small}" Margin="0,2,0,12"/>
              <WrapPanel>
                <Button x:Name="BtnSndSettings" Content="Sound settings" Style="{StaticResource Ghost}" Margin="0,0,8,8"/>
                <Button x:Name="BtnSndMixer" Content="Volume mixer (per app)" Style="{StaticResource Ghost}" Margin="0,0,8,8"/>
                <Button x:Name="BtnSndCpl" Content="Sound control panel" Style="{StaticResource Ghost}" Margin="0,0,8,8"/></WrapPanel>
              <TextBlock Style="{StaticResource Small}" Margin="0,6,0,0" Text="Best quality without delay: in Sound control panel open your device, then Advanced, and pick 24 bit, 48000 Hz. On the Enhancements tab (or Audio enhancements in Settings) turn off Loudness, Bass Boost and Virtual Surround: they add delay and change footstep sounds."/>
            </StackPanel></Grid></Border>
          <Grid><TextBlock Text="VOLUME MIXER" Style="{StaticResource H2}"/>
            <Button x:Name="BtnMixRefresh" Content="Refresh" Style="{StaticResource Ghost}" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,0,8" Padding="12,6"/></Grid>
          <Border Style="{StaticResource Card}" Padding="22,12"><StackPanel x:Name="MixList"/></Border>
          <TextBlock Text="BOOSTER &amp; EQUALIZER" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="22,18"><StackPanel>
            <Grid><StackPanel Margin="0,0,80,0"><TextBlock x:Name="TxtEqState" FontSize="18" FontWeight="SemiBold" Foreground="White"/>
                <TextBlock x:Name="TxtEq" Style="{StaticResource Small}" TextWrapping="Wrap" Margin="0,2,0,0"/></StackPanel>
              <ToggleButton x:Name="SwEq" Style="{StaticResource Switch}" HorizontalAlignment="Right" VerticalAlignment="Center"/></Grid>
            <TextBlock Text="SOUND FROM (INPUT)" Style="{StaticResource Label}" Margin="0,14,0,6"/><WrapPanel x:Name="EqInRow"/>
            <TextBlock Text="PLAY TO (OUTPUT)" Style="{StaticResource Label}" Margin="0,8,0,6"/><WrapPanel x:Name="EqOutRow"/>
            <WrapPanel Margin="0,4,0,0"><Button x:Name="BtnAppOut" Content="Pick which device each app plays on" Style="{StaticResource Ghost}"/><Button x:Name="BtnEqDevRefresh" Content="Refresh devices" Style="{StaticResource Ghost}"/></WrapPanel>
            <StackPanel x:Name="EqBox" Margin="0,14,0,0">
              <TextBlock Text="PRESETS" Style="{StaticResource Label}" Margin="0,0,0,6"/><WrapPanel x:Name="EqPresets"/>
              <Grid Margin="0,10,0,0"><TextBlock Text="Volume booster" FontWeight="SemiBold" VerticalAlignment="Center"/><TextBlock x:Name="TxtBoost" HorizontalAlignment="Right" Foreground="#FF4A62" FontWeight="SemiBold"/></Grid>
              <Slider x:Name="SlBoost" Minimum="0" Maximum="15" SmallChange="1" LargeChange="3" IsSnapToTickEnabled="True" TickFrequency="1" Margin="0,6,0,6"/>
              <TextBlock Text="EQUALIZER" Style="{StaticResource Label}" Margin="0,8,0,6"/>
              <UniformGrid x:Name="EqBands" Columns="2"/>
            </StackPanel>
          </StackPanel></Border>
          <TextBlock Text="SETTINGS" Style="{StaticResource H2}"/>
          <StackPanel x:Name="ListAudio"/>
        </StackPanel>
      </ScrollViewer>

      <!-- SERVICES -->
      <ScrollViewer x:Name="PageSvc" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,200,0"><TextBlock Text="Services" Style="{StaticResource H1}"/>
            <TextBlock Text="Windows background services you can safely switch off if you do not use them. Each one starts again with Undo." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnRecSvc" Tag="Svc" Content="Apply recommended" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <StackPanel x:Name="ListSvc" Margin="0,12,0,0"/>
        </StackPanel>
      </ScrollViewer>

      <!-- STORAGE -->
      <ScrollViewer x:Name="PageStorage" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,200,0"><TextBlock Text="Storage" Style="{StaticResource H1}"/>
            <TextBlock Text="Drive health, SSD wear and TRIM, what fills your disk, and the page file." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnRecDisk" Tag="Disk" Content="Apply recommended" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <TextBlock Text="DRIVES" Style="{StaticResource H2}" Margin="0,12,0,10"/>
          <Border Style="{StaticResource Card}" Padding="22,18" Margin="0,0,0,10"><StackPanel>
            <Grid><TextBlock x:Name="TxtTrim" Style="{StaticResource Small}" VerticalAlignment="Center" Margin="0,0,280,0"/>
              <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
                <Button x:Name="BtnTrim" Content="Run TRIM now" Style="{StaticResource Ghost}" Margin="0,0,8,0"/>
                <Button x:Name="BtnDiskRefresh" Content="Check again" Style="{StaticResource Ghost}" Margin="0"/></StackPanel></Grid>
            <ProgressBar x:Name="DiskBusy" Style="{StaticResource Bar}" IsIndeterminate="True" Height="4" Margin="0,10,0,0" Visibility="Collapsed"/>
            <StackPanel x:Name="DiskList" Margin="0,12,0,0"/>
          </StackPanel></Border>
          <TextBlock Text="WHAT IS TAKING SPACE" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="22,18" Margin="0,0,0,10"><StackPanel>
            <Grid><TextBlock x:Name="TxtBig" Style="{StaticResource Small}" VerticalAlignment="Center" Margin="0,0,160,0" Text="Finds the biggest folders in your user folder and app data."/>
              <Button x:Name="BtnBigScan" Content="Scan my folders" Style="{StaticResource Btn}" HorizontalAlignment="Right" Margin="0"/></Grid>
            <ProgressBar x:Name="BigBusy" Style="{StaticResource Bar}" IsIndeterminate="True" Height="4" Margin="0,10,0,0" Visibility="Collapsed"/>
            <StackPanel x:Name="BigList" Margin="0,8,0,0"/>
          </StackPanel></Border>
          <TextBlock Text="PAGE FILE" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="22,18" Margin="0,0,0,10"><Grid>
            <TextBlock x:Name="TxtPage" Style="{StaticResource Small}" VerticalAlignment="Center" Margin="0,0,190,0"/>
            <Button x:Name="BtnPageCfg" Content="Page file settings" Style="{StaticResource Ghost}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid></Border>
          <TextBlock Text="SETTINGS" Style="{StaticResource H2}"/>
          <StackPanel x:Name="ListDisk"/>
        </StackPanel>
      </ScrollViewer>

      <!-- SECURITY -->
      <ScrollViewer x:Name="PageSec" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Security" Style="{StaticResource H1}"/>
          <TextBlock Text="A quick check of what keeps your PC safe, and what games with anti-cheat (Valorant, Battlefield, Call of Duty) need." Style="{StaticResource Sub}" Margin="0,4,0,18"/>
          <Border Style="{StaticResource Card}" Padding="22,18" Margin="0,0,0,10"><StackPanel>
            <Grid><TextBlock x:Name="TxtSecSum" FontWeight="SemiBold" VerticalAlignment="Center"/>
              <Button x:Name="BtnSecCheck" Content="Check again" Style="{StaticResource Ghost}" HorizontalAlignment="Right" Margin="0"/></Grid>
            <ProgressBar x:Name="SecBusy" Style="{StaticResource Bar}" IsIndeterminate="True" Height="4" Margin="0,10,0,0" Visibility="Collapsed"/>
            <StackPanel x:Name="SecList" Margin="0,10,0,0"/>
          </StackPanel></Border>
          <TextBlock Text="DEFENDER: GAME FOLDER EXCLUSIONS" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="22,18"><StackPanel>
            <Grid><TextBlock Style="{StaticResource Small}" Margin="0,0,200,0" Text="Defender scans every file a game loads, which can slow loading and cause stutter when shaders stream in. Excluding your game folder stops that. Only exclude folders from stores you trust (Steam, Epic, Riot, Battle.net)."/>
              <Button x:Name="BtnExclAdd" Content="Exclude a folder..." Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Top" Margin="0"/></Grid>
            <WrapPanel x:Name="ExclSuggest" Margin="0,10,0,0"/>
            <StackPanel x:Name="ExclList" Margin="0,6,0,0"/>
          </StackPanel></Border>
        </StackPanel>
      </ScrollViewer>

      <!-- GAME LIBRARY -->
      <ScrollViewer x:Name="PageSpotify" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Spotify" Style="{StaticResource H1}"/>
          <TextBlock Text="Control Spotify without leaving Hype Tweaks or your game: see what is playing, play, skip, shuffle, repeat, seek and set its volume." Style="{StaticResource Sub}" TextWrapping="Wrap" Margin="0,4,0,14"/>
          <Border Style="{StaticResource Card}" Padding="22"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/></Grid.ColumnDefinitions>
            <Border Width="190" Height="190" CornerRadius="14" Background="#1C1C1F" Margin="0,0,26,0" VerticalAlignment="Top"><Grid>
              <TextBlock Text="&#xE8D6;" FontFamily="{StaticResource Icons}" FontSize="56" Foreground="#3A3A40" HorizontalAlignment="Center" VerticalAlignment="Center"/>
              <Border x:Name="SpArt" CornerRadius="14"/></Grid></Border>
            <StackPanel Grid.Column="1" VerticalAlignment="Center">
              <TextBlock x:Name="TxtSpState" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtSpTitle" FontSize="26" FontWeight="Bold" Foreground="White" TextTrimming="CharacterEllipsis" Margin="0,4,0,0"/>
              <TextBlock x:Name="TxtSpArtist" FontSize="15" Foreground="#C9C9CF" TextTrimming="CharacterEllipsis"/>
              <TextBlock x:Name="TxtSpAlbum" Style="{StaticResource Small}" TextTrimming="CharacterEllipsis"/>
              <Grid x:Name="SpTimeRow" Margin="0,14,0,0"><Grid.ColumnDefinitions><ColumnDefinition Width="46"/><ColumnDefinition/><ColumnDefinition Width="46"/></Grid.ColumnDefinitions>
                <TextBlock x:Name="TxtSpPos" Style="{StaticResource Small}" VerticalAlignment="Center"/>
                <Slider x:Name="SlSpPos" Grid.Column="1" Minimum="0" Maximum="1" IsMoveToPointEnabled="True" VerticalAlignment="Center"/>
                <TextBlock x:Name="TxtSpLen" Grid.Column="2" Style="{StaticResource Small}" HorizontalAlignment="Right" VerticalAlignment="Center"/></Grid>
              <StackPanel x:Name="SpControls" Orientation="Horizontal" Margin="0,12,0,0">
                <Button x:Name="BtnSpShuffle" Style="{StaticResource Ghost}" FontFamily="{StaticResource Icons}" Content="&#xE8B1;" ToolTip="Shuffle" Padding="12,9"/>
                <Button x:Name="BtnSpPrev" Style="{StaticResource Ghost}" FontFamily="{StaticResource Icons}" Content="&#xE892;" ToolTip="Previous" Padding="12,9"/>
                <Button x:Name="BtnSpPlay" Style="{StaticResource Btn}" FontFamily="{StaticResource Icons}" Content="&#xE768;" ToolTip="Play / pause" Padding="20,11" FontSize="16"/>
                <Button x:Name="BtnSpNext" Style="{StaticResource Ghost}" FontFamily="{StaticResource Icons}" Content="&#xE893;" ToolTip="Next" Padding="12,9"/>
                <Button x:Name="BtnSpRepeat" Style="{StaticResource Ghost}" FontFamily="{StaticResource Icons}" Content="&#xE8EE;" ToolTip="Repeat" Padding="12,9"/></StackPanel>
              <Grid x:Name="SpVolRow" Margin="0,14,0,0"><Grid.ColumnDefinitions><ColumnDefinition Width="30"/><ColumnDefinition/><ColumnDefinition Width="50"/></Grid.ColumnDefinitions>
                <TextBlock Text="&#xE767;" FontFamily="{StaticResource Icons}" Foreground="#9A9AA2" VerticalAlignment="Center"/>
                <Slider x:Name="SlSpVol" Grid.Column="1" Minimum="0" Maximum="100" IsSnapToTickEnabled="True" TickFrequency="1" VerticalAlignment="Center"/>
                <TextBlock x:Name="TxtSpVol" Grid.Column="2" Foreground="#FF4A62" FontWeight="SemiBold" HorizontalAlignment="Right" VerticalAlignment="Center"/></Grid>
              <Button x:Name="BtnSpOpen" Content="Open Spotify" Style="{StaticResource Btn}" HorizontalAlignment="Left" Margin="0,14,0,0" Visibility="Collapsed"/>
              <WrapPanel x:Name="SpExtra" Margin="0,14,0,0">
                <Button x:Name="BtnSpBack" Content="-10 s" Style="{StaticResource Ghost}" Padding="12,6"/><Button x:Name="BtnSpFwd" Content="+10 s" Style="{StaticResource Ghost}" Padding="12,6"/>
                <Button x:Name="BtnSpFind" Content="Find in Spotify" Style="{StaticResource Ghost}" Padding="12,6"/><Button x:Name="BtnSpLyrics" Content="Lyrics" Style="{StaticResource Ghost}" Padding="12,6"/>
                <Button x:Name="BtnSpCopy" Content="Copy song" Style="{StaticResource Ghost}" Padding="12,6"/></WrapPanel>
            </StackPanel></Grid></Border>
          <UniformGrid Columns="2" Margin="-5,6,-5,0">
            <Border Style="{StaticResource Card}" Margin="5"><StackPanel>
              <TextBlock Text="Sleep timer" FontWeight="SemiBold"/><TextBlock x:Name="TxtSpSleep" Style="{StaticResource Small}" TextWrapping="Wrap" Text="Pauses Spotify after a while."/>
              <WrapPanel x:Name="SpSleepRow" Margin="0,10,0,0"/></StackPanel></Border>
            <Border Style="{StaticResource Card}" Margin="5"><StackPanel>
              <TextBlock Text="Quieter music while gaming" FontWeight="SemiBold"/><TextBlock Style="{StaticResource Small}" TextWrapping="Wrap" Text="Turns Spotify down when a game starts and back up when it closes, so you hear footsteps over the music."/>
              <WrapPanel x:Name="SpDuckRow" Margin="0,10,0,0"/></StackPanel></Border>
          </UniformGrid>
          <TextBlock Style="{StaticResource Small}" TextWrapping="Wrap" Margin="2,4,0,0" Text="Works with the Spotify desktop app, no login needed. The volume here is Spotify's own, separate from your other apps. Hotkeys for play / pause, next and previous are in Settings, and the FPS overlay can show the song."/>
        </StackPanel>
      </ScrollViewer>

      <ScrollViewer x:Name="PageAbout" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Border CornerRadius="14" Padding="28,24" Margin="0,0,0,12" BorderBrush="#1F1F23" BorderThickness="1">
            <Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="1,0"><GradientStop Color="#1A0B0E" Offset="0"/><GradientStop Color="#111113" Offset="0.5"/></LinearGradientBrush></Border.Background>
            <Grid><Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <Border Width="76" Height="76" CornerRadius="18" Background="#0E0E10" BorderBrush="#FF2E4A" BorderThickness="1.5" VerticalAlignment="Center"><Viewbox Margin="14"><Canvas Width='24' Height='24'><Rectangle Canvas.Left='1' Canvas.Top='8.6' Width='4.4' Height='11.4' RadiusX='1.2' RadiusY='1.2' Fill='White'/><Rectangle Canvas.Left='5' Canvas.Top='12.4' Width='5' Height='3.6' Fill='White'/><Rectangle Canvas.Left='9.6' Canvas.Top='8.6' Width='4.4' Height='11.4' RadiusX='1.2' RadiusY='1.2' Fill='White'/><Rectangle Canvas.Left='8.4' Canvas.Top='4' Width='14.6' Height='3.6' RadiusX='1.2' RadiusY='1.2' Fill='#FF2E4A'/><Rectangle Canvas.Left='15.6' Canvas.Top='4' Width='4.4' Height='16' RadiusX='1.2' RadiusY='1.2' Fill='#FF2E4A'/></Canvas></Viewbox></Border>
              <StackPanel Grid.Column="1" Margin="22,0,16,0" VerticalAlignment="Center">
                <TextBlock FontSize="28" FontWeight="Bold"><Run Text="HYPE" Foreground="White"/><Run Text=" TWEAKS" Foreground="#FF2E4A"/></TextBlock>
                <TextBlock x:Name="TxtAboutSub" Style="{StaticResource Sub}" Margin="0,2,0,0"/>
                <StackPanel Orientation="Horizontal" Margin="0,10,0,0"><TextBlock x:Name="IcoAboutUpd" Text="&#xE73E;" FontFamily="{StaticResource Icons}" Foreground="#3DDC97" VerticalAlignment="Center" Margin="0,0,8,0"/><TextBlock x:Name="TxtAboutUpd" Foreground="#C9C9CF" FontSize="12.5" VerticalAlignment="Center"/></StackPanel>
              </StackPanel>
              <StackPanel Grid.Column="2" VerticalAlignment="Center">
                <Button x:Name="BtnAboutUpd" Style="{StaticResource Btn}" Margin="0,0,0,8"><StackPanel Orientation="Horizontal"><TextBlock Text="&#xE895;" FontFamily="{StaticResource Icons}" VerticalAlignment="Center" Margin="0,0,8,0"/><TextBlock Text="Check for updates"/></StackPanel></Button>
                <StackPanel Orientation="Horizontal">
                  <Button x:Name="BtnAboutNews" Content="What's new" Style="{StaticResource Ghost}"/>
                  <Button x:Name="BtnAboutBug" Content="Report a problem" Style="{StaticResource Ghost}" Margin="0"/></StackPanel>
              </StackPanel>
            </Grid>
          </Border>
          <UniformGrid x:Name="AboutStats" Columns="4" Margin="-5,0,-5,2"/>
          <UniformGrid Columns="2" Margin="-5,0,-5,0">
            <Border Style="{StaticResource Card}" Margin="5"><StackPanel>
              <TextBlock Text="START HERE" Style="{StaticResource Label}"/>
              <TextBlock Style="{StaticResource Small}" Margin="0,8,0,0" FontSize="13" Foreground="#D6D6DC" LineHeight="21" Text="1.  Dashboard: press Optimize Now for the safe, recommended tweaks.&#10;2.  Game Profiles and the Performance pages: fine-tune for how you play.&#10;3.  Benchmark before and after to see what changed.&#10;4.  Every change is backed up: undo anything from its own Undo button or from History."/>
            </StackPanel></Border>
            <Border Style="{StaticResource Card}" Margin="5"><StackPanel>
              <TextBlock Text="SHORTCUTS" Style="{StaticResource Label}"/>
              <Grid Margin="0,8,0,0" TextElement.FontSize="13"><Grid.ColumnDefinitions><ColumnDefinition Width="140"/><ColumnDefinition/></Grid.ColumnDefinitions>
                <Grid.RowDefinitions><RowDefinition Height="21"/><RowDefinition Height="21"/><RowDefinition Height="21"/><RowDefinition Height="21"/><RowDefinition Height="21"/></Grid.RowDefinitions>
                <TextBlock Text="Ctrl + F" Foreground="#FF7A8C" FontFamily="Cascadia Mono, Consolas"/><TextBlock Grid.Column="1" Text="Search every tweak and page" Foreground="#D6D6DC"/>
                <TextBlock Grid.Row="1" Text="Ctrl + Tab" Foreground="#FF7A8C" FontFamily="Cascadia Mono, Consolas"/><TextBlock Grid.Row="1" Grid.Column="1" Text="Next page (Shift: previous)" Foreground="#D6D6DC"/>
                <TextBlock Grid.Row="2" Text="Ctrl + 1 to 9" Foreground="#FF7A8C" FontFamily="Cascadia Mono, Consolas"/><TextBlock Grid.Row="2" Grid.Column="1" Text="Jump to a page in the sidebar" Foreground="#D6D6DC"/>
                <TextBlock Grid.Row="3" Text="Right-click" Foreground="#FF7A8C" FontFamily="Cascadia Mono, Consolas"/><TextBlock Grid.Row="3" Grid.Column="1" Text="More on any page, card, game or tab" Foreground="#D6D6DC"/>
                <TextBlock Grid.Row="4" Text="Group name" Foreground="#FF7A8C" FontFamily="Cascadia Mono, Consolas"/><TextBlock Grid.Row="4" Grid.Column="1" Text="Click to fold a sidebar group" Foreground="#D6D6DC"/>
              </Grid>
            </StackPanel></Border>
          </UniformGrid>
          <StackPanel x:Name="AboutList"/>
          <TextBlock Style="{StaticResource Small}" HorizontalAlignment="Center" Margin="0,22,0,0" Foreground="#5E5E66" Text="Made by Hype. Everything Hype Tweaks changes is backed up first and can be put back."/>
        </StackPanel>
      </ScrollViewer>

      <ScrollViewer x:Name="PageLib" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,160,0"><TextBlock Text="Game Hub" Style="{StaticResource H1}"/>
            <TextBlock Text="All your installed games from Steam, Epic, Riot, Battle.net, EA and Ubisoft in one place. Click Play to launch; right-click a game for more." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnLibScan" Content="Scan again" Style="{StaticResource Ghost}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <TextBlock x:Name="TxtLib" Style="{StaticResource Small}" Margin="0,8,0,4"/>
          <ProgressBar x:Name="LibBusy" Style="{StaticResource Bar}" IsIndeterminate="True" Height="4" Margin="0,4,0,8" Visibility="Collapsed"/>
          <Grid Margin="0,6,0,10"><TextBox x:Name="TxtLibFind" Padding="36,8,10,8"/>
            <TextBlock Text="&#xE721;" FontFamily="{StaticResource Icons}" Foreground="#7E7E86" VerticalAlignment="Center" Margin="13,0,0,0" IsHitTestVisible="False"/>
            <TextBlock x:Name="TxtLibFindHint" Text="Search your games" Foreground="#5A5A62" VerticalAlignment="Center" Margin="37,0,0,0" IsHitTestVisible="False"/></Grid>
          <UniformGrid x:Name="GotdRow" Columns="2" Margin="-5,4,-5,0" Visibility="Collapsed">
            <Border Style="{StaticResource Card}" Margin="5"><StackPanel>
              <TextBlock Text="GAME OF THE DAY" Style="{StaticResource H2}" Margin="0,0,0,4"/>
              <TextBlock x:Name="TxtGotd" Style="{StaticResource Small}" TextWrapping="Wrap"/>
              <ContentControl x:Name="GotdTile" Margin="-6,10,0,0" HorizontalAlignment="Left"/></StackPanel></Border>
            <Border x:Name="RecoCard" Style="{StaticResource Card}" Margin="5"><StackPanel>
              <Grid><TextBlock Text="WE RECOMMEND" Style="{StaticResource H2}" Margin="0,0,0,4"/>
                <Button x:Name="BtnRecoNext" Content="Another one" Style="{StaticResource Ghost}" HorizontalAlignment="Right" VerticalAlignment="Top" Margin="0" Padding="10,4"/></Grid>
              <TextBlock x:Name="TxtReco" Style="{StaticResource Small}" TextWrapping="Wrap"/>
              <ContentControl x:Name="RecoTile" Margin="-6,10,0,0" HorizontalAlignment="Left"/></StackPanel></Border>
          </UniformGrid>
          <TextBlock Text="LAUNCHERS" Style="{StaticResource H2}" Margin="2,4,0,8"/>
          <WrapPanel x:Name="LauncherRow" Margin="-4,0"/>
          <Grid Margin="0,0,0,0"><TextBlock Text="YOUR GAMES" Style="{StaticResource H2}"/>
            <Button x:Name="BtnAddGame" Content="+ Add a game" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,0,8" Padding="12,6" ToolTip="Add any game or program that the scan did not find: an .exe or a shortcut"/></Grid>
          <WrapPanel x:Name="LibHub" Margin="-6,0"/>
          <Grid><TextBlock Text="RECENT SCREENSHOTS &amp; CLIPS" Style="{StaticResource H2}" Margin="0,18,0,10"/>
            <Button x:Name="BtnCapRefresh" Content="Refresh" Style="{StaticResource Ghost}" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,0,8" Padding="12,6"/></Grid>
          <TextBlock x:Name="TxtCaps" Style="{StaticResource Small}" Margin="2,0,0,8"/>
          <WrapPanel x:Name="CapList" Margin="-4,0"/>
          <TextBlock Text="AUTO GAME MODE" Style="{StaticResource H2}" Margin="0,18,0,10"/>
          <Border Style="{StaticResource Card}" Padding="22,18"><StackPanel>
            <Grid><StackPanel Margin="0,0,70,0"><TextBlock Text="Turn on Game Mode when a game starts" FontWeight="SemiBold"/>
              <TextBlock x:Name="TxtGm" Style="{StaticResource Small}" Text="Hype Tweaks watches for your games. When one starts it does what is ticked below, and puts it back when the game closes. Keep Hype Tweaks open (closing it with X keeps it in the tray)."/></StackPanel>
              <ToggleButton x:Name="SwGm" Style="{StaticResource Switch}" HorizontalAlignment="Right" VerticalAlignment="Center"/></Grid>
            <CheckBox x:Name="CbGmPower" Content="Switch to the High performance power plan" Margin="0,12,0,4"/>
            <CheckBox x:Name="CbGmUpd" Content="Pause Windows Update downloads"/>
            <CheckBox x:Name="CbGmClose" Content="Close these apps (they are not reopened afterwards):"/>
            <TextBox x:Name="TxtGmClose" Margin="30,2,0,6" ToolTip="App names separated by commas, as in Task Manager, e.g. OneDrive, Teams, Spotify"/>
            <CheckBox x:Name="CbGmSum" Content="Show a summary when the game closes (time played, highest temperatures)"/>
            <TextBlock Style="{StaticResource Small}" Margin="0,8,0,0" Text="Stretched resolution per game: right-click a game above > Stretched res when playing. Playtime is tracked for every game, Game Mode on or off."/>
          </StackPanel></Border>
          <TextBlock Text="PER-GAME SETTINGS" Style="{StaticResource H2}" Margin="0,18,0,10"/>
          <StackPanel x:Name="LibList"/>
          <TextBlock Text="GAME CONFIG TWEAKS" Style="{StaticResource H2}" Margin="0,18,0,10"/>
          <TextBlock Style="{StaticResource Small}" Margin="0,0,0,10" Text="Sets the in-game settings files to competitive values (V-Sync off, motion blur and other FPS-heavy effects off). Close the game first: it rewrites the file when it exits. The original file is backed up and Restore puts it back."/>
          <StackPanel x:Name="GameCfgList"/>
        </StackPanel>
      </ScrollViewer>

      <!-- FPS OVERLAY & TEST -->
      <ScrollViewer x:Name="PageFpsTool" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="FPS Overlay &amp; Test" Style="{StaticResource H1}"/>
          <TextBlock Text="See your real frame rate in game and measure average FPS and 1% lows, to prove what your tweaks changed." Style="{StaticResource Sub}" Margin="0,4,0,18"/>
          <Border Style="{StaticResource Card}" Padding="22,18" Margin="0,0,0,10"><Grid>
            <StackPanel Margin="0,0,250,0"><TextBlock Text="FRAME COUNTER" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtPm" FontWeight="SemiBold" Margin="0,4,0,0" TextWrapping="Wrap"/>
              <TextBlock Style="{StaticResource Small}" Margin="0,4,0,0" Text="FPS is read with Intel PresentMon, the free tool reviewers use. It watches frames from outside the game (no injection), so it is safe with anti-cheat."/></StackPanel>
            <Button x:Name="BtnPmGet" Content="Download PresentMon (1 MB)" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid></Border>
          <TextBlock Text="OVERLAY" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="22,18" Margin="0,0,0,10"><StackPanel>
            <Grid><StackPanel Margin="0,0,70,0"><TextBlock Text="Show the overlay" FontWeight="SemiBold"/>
              <TextBlock Style="{StaticResource Small}" Text="A small box in a corner of the screen, on top of games in borderless or windowed mode (Windows does not let any app draw over exclusive fullscreen). Clicks go through it."/></StackPanel>
              <ToggleButton x:Name="SwOverlay" Style="{StaticResource Switch}" HorizontalAlignment="Right" VerticalAlignment="Center"/></Grid>
            <TextBlock Text="CORNER" Style="{StaticResource Label}" Margin="0,14,0,6"/>
            <WrapPanel x:Name="OvPos"/>
            <TextBlock Text="SHOW" Style="{StaticResource Label}" Margin="0,8,0,6"/>
            <WrapPanel x:Name="OvItems"/>
          </StackPanel></Border>
          <TextBlock Text="FRAME TEST" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="22,18" Margin="0,0,0,10"><StackPanel>
            <TextBlock Style="{StaticResource Small}" Text="Start the game, then pick it here and play normally during the test. Run it again after tweaking (same map, same settings) to compare."/>
            <Grid Margin="0,12,0,6"><TextBlock Text="GAME" Style="{StaticResource Label}" VerticalAlignment="Center"/>
              <Button x:Name="BtnFpsProcs" Content="Refresh list" Style="{StaticResource Ghost}" HorizontalAlignment="Right" Margin="0" Padding="10,4"/></Grid>
            <WrapPanel x:Name="FpsProcs"/>
            <TextBlock Text="LENGTH" Style="{StaticResource Label}" Margin="0,8,0,6"/>
            <Grid><WrapPanel x:Name="FpsDur"/>
              <Button x:Name="BtnFpsRun" Content="Start test" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Top" Margin="0"/></Grid>
            <ProgressBar x:Name="FpsRunBar" Style="{StaticResource Bar}" Height="4" Margin="0,10,0,0" Visibility="Collapsed"/>
            <TextBlock x:Name="TxtFpsRun" Style="{StaticResource Small}" Margin="0,8,0,0"/>
          </StackPanel></Border>
          <TextBlock Text="RESULTS" Style="{StaticResource H2}"/>
          <StackPanel x:Name="FpsRuns"/>
        </StackPanel>
      </ScrollViewer>

      <!-- HISTORY -->
      <ScrollViewer x:Name="PageHist" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,160,0"><TextBlock Text="History" Style="{StaticResource H1}"/>
            <TextBlock Text="Every change Hype Tweaks made on this PC, newest first. Undo any of them right here." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnHistClear" Content="Clear list" Style="{StaticResource Ghost}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <StackPanel x:Name="HistList" Margin="0,12,0,0"/>
        </StackPanel>
      </ScrollViewer>

      <ScrollViewer x:Name="PageHwid" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,300,0"><TextBlock Text="Hardware IDs" Style="{StaticResource H1}"/>
            <TextBlock Text="The serial numbers and IDs of every part, the ones games, anti-cheat and Windows activation use to recognize this PC. Read-only: nothing here is changed." Style="{StaticResource Sub}" TextWrapping="Wrap"/></StackPanel>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
              <Button x:Name="BtnHwidShow" Content="Show serials" Style="{StaticResource Ghost}"/>
              <Button x:Name="BtnHwidCopy" Content="Copy all" Style="{StaticResource Ghost}"/>
              <Button x:Name="BtnHwidRefresh" Content="Refresh" Style="{StaticResource Ghost}" Margin="0"/></StackPanel></Grid>
          <ProgressBar x:Name="HwidBusy" IsIndeterminate="True" Style="{StaticResource Bar}" Margin="0,6,0,6" Visibility="Collapsed"/>
          <TextBlock x:Name="TxtHwid" Style="{StaticResource Small}" Margin="0,0,0,10" Text="Serials are hidden so you can share screenshots safely. Copy buttons always copy the full value."/>
          <StackPanel x:Name="HwidList"/>
        </StackPanel>
      </ScrollViewer>

      <ScrollViewer x:Name="PageSpecs" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,430,0"><TextBlock Text="LARP Specs" Style="{StaticResource H1}"/>
            <TextBlock Text="Change the names Task Manager, Device Manager and Settings show for your processor, graphics cards and drives, and the PC maker and model in Settings > System > About. Only the name changes: the parts, their speed and your games stay exactly the same." Style="{StaticResource Sub}" TextWrapping="Wrap"/></StackPanel>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
              <Button x:Name="BtnSpecsTm" Content="Open Task Manager" Style="{StaticResource Ghost}"/>
              <Button x:Name="BtnSpecsReset" Content="Restore real names" Style="{StaticResource Ghost}"/>
              <Button x:Name="BtnSpecsApply" Content="Apply" Style="{StaticResource BtnBig}" Margin="0"/></StackPanel></Grid>
          <WrapPanel x:Name="SpecBuilds" Margin="0,0,0,10"><TextBlock Text="Whole PC presets:" Style="{StaticResource Small}" VerticalAlignment="Center" Margin="0,0,10,8"/></WrapPanel>
          <StackPanel x:Name="SpecsList"/>
          <Border Style="{StaticResource Card}" Margin="0,2,0,0" Padding="16,12"><TextBlock Style="{StaticResource Small}" TextWrapping="Wrap" Text="Processor, graphics card and drive names show the next time Task Manager opens, and maker and model in Settings > System > About right away. Any name works. The processor presets above the line have the same cores and threads as yours, so they match the rest of Task Manager. Cores, threads, speeds, cache, VRAM, RAM speed and slots, and sizes are read live from the hardware itself, so no setting can change them."/></Border>
        </StackPanel>
      </ScrollViewer>

      <ScrollViewer x:Name="PageStretch" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Stretched Resolution" Style="{StaticResource H1}"/>
          <TextBlock Text="Play at 4:3 or another lower resolution stretched to fill your screen: wider-looking players and higher FPS, like the pros in Valorant, Fortnite and CS2." Style="{StaticResource Sub}" TextWrapping="Wrap" Margin="0,4,0,14"/>
          <Border x:Name="StretchKeepBar" Visibility="Collapsed" CornerRadius="12" Padding="18,12" Margin="0,0,0,12" Background="#24161A" BorderBrush="#FF2E4A" BorderThickness="1"><Grid>
            <TextBlock x:Name="TxtStretchKeep" VerticalAlignment="Center" FontWeight="SemiBold" Foreground="White"/>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right"><Button x:Name="BtnStretchKeep" Content="Keep" Style="{StaticResource Btn}"/><Button x:Name="BtnStretchRevert" Content="Go back" Style="{StaticResource Ghost}" Margin="0"/></StackPanel></Grid></Border>
          <Border Style="{StaticResource Card}" Padding="22,18"><StackPanel>
            <Grid><StackPanel Margin="0,0,320,0"><TextBlock Text="YOUR SCREEN" FontSize="11" FontWeight="SemiBold" Foreground="#7E7E86"/>
                <TextBlock x:Name="TxtStretchCur" FontSize="20" FontWeight="Bold" Foreground="White" Margin="0,4,0,0"/>
                <TextBlock x:Name="TxtStretchNative" Style="{StaticResource Small}"/></StackPanel>
              <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center"><Button x:Name="BtnStretchNative" Content="Back to normal" Style="{StaticResource Ghost}"/><Button x:Name="BtnStretchGpu" Content="GPU scaling settings" Style="{StaticResource Ghost}" Margin="0"/></StackPanel></Grid>
            <TextBlock Text="PICK A RESOLUTION" FontSize="11" FontWeight="SemiBold" Foreground="#7E7E86" Margin="0,16,0,8"/>
            <WrapPanel x:Name="StretchPresets"/>
            <StackPanel Orientation="Horizontal" Margin="0,4,0,0"><TextBlock Text="Custom" VerticalAlignment="Center" Foreground="#C9C9CF" Margin="0,0,10,0"/>
              <TextBox x:Name="TxtStretchW" Width="70" Height="32" Padding="8,0" VerticalContentAlignment="Center"/><TextBlock Text="x" VerticalAlignment="Center" Margin="8,0" Foreground="#9A9AA2"/>
              <TextBox x:Name="TxtStretchH" Width="70" Height="32" Padding="8,0" VerticalContentAlignment="Center"/>
              <Button x:Name="BtnStretchCustom" Content="Use" Style="{StaticResource Ghost}" Margin="10,0,0,0"/></StackPanel>
            <TextBlock Text="SCALING" FontSize="11" FontWeight="SemiBold" Foreground="#7E7E86" Margin="0,16,0,8"/>
            <WrapPanel x:Name="StretchFitRow"/>
            <TextBlock Text="REFRESH RATE" FontSize="11" FontWeight="SemiBold" Foreground="#7E7E86" Margin="0,12,0,8"/>
            <WrapPanel x:Name="StretchHzRow"/>
            <Grid Margin="0,14,0,0"><StackPanel Margin="0,0,70,0"><TextBlock Text="Keep it after a restart" FontWeight="SemiBold"/>
                <TextBlock Text="Off: Windows goes back to your normal resolution when the PC restarts, so you can never get stuck." Style="{StaticResource Small}" TextWrapping="Wrap"/></StackPanel>
              <ToggleButton x:Name="SwStretchKeep" Style="{StaticResource Switch}" HorizontalAlignment="Right" VerticalAlignment="Center"/></Grid>
            <Button x:Name="BtnStretchApply" Content="Apply stretched" Style="{StaticResource BtnBig}" HorizontalAlignment="Left" Margin="0,16,0,0"/>
            <TextBlock x:Name="TxtStretchNote" Style="{StaticResource Small}" TextWrapping="Wrap" Margin="0,12,0,0"/>
          </StackPanel></Border>
          <TextBlock Text="GAME SETTINGS" Style="{StaticResource H2}" Margin="0,18,0,10"/>
          <TextBlock Text="Valorant and Fortnite only stretch when their settings file has the same resolution and black bars off. Close the game first. The original file is backed up and Restore puts it back." Style="{StaticResource Small}" TextWrapping="Wrap" Margin="0,0,0,10"/>
          <StackPanel x:Name="StretchGames"/>
        </StackPanel>
      </ScrollViewer>

      <ScrollViewer x:Name="PageOc" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,140,0"><TextBlock Text="Overclocking" Style="{StaticResource H1}"/>
            <TextBlock Text="Where your CPU, memory and graphics card stand, the safe one-click limits, and a step-by-step plan for the rest." Style="{StaticResource Sub}" TextWrapping="Wrap"/></StackPanel>
            <Button x:Name="BtnOcRefresh" Content="Refresh" Style="{StaticResource Ghost}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <ProgressBar x:Name="OcBusy" IsIndeterminate="True" Style="{StaticResource Bar}" Margin="0,6,0,6" Visibility="Collapsed"/>
          <StackPanel x:Name="OcList" Margin="0,8,0,0"/>
          <Border x:Name="OcPlCard" Style="{StaticResource Card}" Padding="22,18" Margin="0,0,0,10" Visibility="Collapsed"><StackPanel>
            <TextBlock Text="GRAPHICS CARD POWER LIMIT" FontSize="11" FontWeight="SemiBold" Foreground="#7E7E86"/>
            <TextBlock x:Name="TxtOcPl" FontSize="20" FontWeight="Bold" Foreground="White" Margin="0,4,0,0"/>
            <TextBlock Text="More power lets the card hold higher boost clocks under load (more heat and fan noise). Less power runs it cooler and quieter. Only the range NVIDIA allows for your card is offered. Goes back to default when the PC restarts." Style="{StaticResource Small}" TextWrapping="Wrap" Margin="0,4,0,10"/>
            <Slider x:Name="SlOcPl" SmallChange="1" LargeChange="10" IsSnapToTickEnabled="True" TickFrequency="1"/>
            <StackPanel Orientation="Horizontal" Margin="0,12,0,0"><Button x:Name="BtnOcPlApply" Content="Apply" Style="{StaticResource Btn}"/><Button x:Name="BtnOcPlMax" Content="Max" Style="{StaticResource Ghost}"/><Button x:Name="BtnOcPlDef" Content="Default" Style="{StaticResource Ghost}" Margin="0"/></StackPanel>
          </StackPanel></Border>
          <TextBlock Text="YOUR OVERCLOCKING PLAN" Style="{StaticResource H2}" Margin="0,8,0,10"/>
          <StackPanel x:Name="OcSteps"/>
          <TextBlock Text="TOOLS" Style="{StaticResource H2}" Margin="0,8,0,10"/>
          <Border Style="{StaticResource Card}" Padding="22,18"><StackPanel>
            <TextBlock Text="Test every step: run a stress test for 15+ minutes and play a game for an hour. A crash, freeze or error means go back one step. Overclocking is at your own risk and can void warranties." Style="{StaticResource Small}" TextWrapping="Wrap" Margin="0,0,0,10"/>
            <WrapPanel x:Name="OcTools"/></StackPanel></Border>
        </StackPanel>
      </ScrollViewer>

      <ScrollViewer x:Name="PageSearch" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Search results" Style="{StaticResource H1}"/>
          <TextBlock x:Name="TxtSearchCount" Style="{StaticResource Sub}" Margin="0,4,0,18"/>
          <StackPanel x:Name="SearchList"/>
        </StackPanel>
      </ScrollViewer>

      <!-- BENCHMARK: a cartoon race; each stage is one test -->
      <ScrollViewer x:Name="PageBench" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Benchmark" Style="{StaticResource H1}"/>
          <TextBlock Text="Run it once before you tweak (that run is your baseline), then again after tweaking and restarting, to see what really changed. Close games and heavy apps first." Style="{StaticResource Sub}" Margin="0,4,0,18"/>
          <Grid Margin="0,0,8,26">
            <Border CornerRadius="24" Background="#FF2E4A" Margin="8,8,-8,-8"/>
            <Border CornerRadius="24" Background="#151517" BorderBrush="#F2F2F4" BorderThickness="3" Padding="24,20"><StackPanel>
              <Grid>
                <StackPanel><TextBlock Text="BENCH RACE" FontFamily="Segoe UI Black" FontSize="28" Foreground="White"/>
                  <TextBlock x:Name="TxtBenchStage" Text="Press Start. Takes about 15 seconds; keep the PC idle." Style="{StaticResource Small}" FontSize="13"/></StackPanel>
                <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
                  <Button x:Name="BtnShareCard" Content="Share report card" Style="{StaticResource Ghost}" Margin="0,0,10,0" ToolTip="Makes a picture of your results (score, FPS, boot time, ping) to post on Discord"/><Button x:Name="BtnBenchReset" Content="Reset baseline" Style="{StaticResource Ghost}" Margin="0,0,10,0"/>
                  <Button x:Name="BtnBench" Style="{StaticResource BtnBig}" Width="170"><StackPanel Orientation="Horizontal"><TextBlock Text="&#xE768;" FontFamily="{StaticResource Icons}" VerticalAlignment="Center" Margin="0,0,10,0"/><TextBlock Text="Start"/></StackPanel></Button>
                </StackPanel>
              </Grid>
              <Grid x:Name="BenchTrack" Height="112" Margin="0,14,0,6" ClipToBounds="True">
                <Border Height="42" VerticalAlignment="Bottom" CornerRadius="21" Background="#232327" BorderBrush="#3A3A40" BorderThickness="3" ClipToBounds="True">
                  <Line X1="14" X2="3000" Y1="18" Y2="18" Stroke="#55555C" StrokeThickness="3" StrokeDashArray="4 4"/></Border>
                <TextBlock Text="&#xE7C1;" FontFamily="{StaticResource Icons}" FontSize="34" Foreground="White" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,16,40"/>
                <Canvas x:Name="BenchCar" Width="134" Height="58" HorizontalAlignment="Left" VerticalAlignment="Bottom" Margin="8,0,0,12" ToolTip="Hellcat SRT-style muscle car">
                  <Canvas.RenderTransform><TransformGroup><TranslateTransform x:Name="BenchCarX"/><TranslateTransform x:Name="BenchCarY"/></TransformGroup></Canvas.RenderTransform>
                  <StackPanel x:Name="BenchSpeed" Canvas.Left="-34" Canvas.Top="16" Opacity="0">
                    <Rectangle Width="24" Height="4" RadiusX="2" RadiusY="2" Fill="White" Margin="0,0,0,5"/><Rectangle Width="16" Height="4" RadiusX="2" RadiusY="2" Fill="White" Margin="8,0,0,5"/><Rectangle Width="24" Height="4" RadiusX="2" RadiusY="2" Fill="White"/></StackPanel>
                  <Ellipse Canvas.Left="8" Canvas.Top="50" Width="120" Height="8" Fill="#50000000"/>
                  <Rectangle Canvas.Left="0" Canvas.Top="37" Width="8" Height="3.5" RadiusX="1.5" RadiusY="1.5" Fill="#B8B8C0" Stroke="Black" StrokeThickness="1"/>
                  <Path Data="M7,41 L6,28 Q6,24 10,23 L36,21 Q46,9 56,8 L74,8 Q80,8 86,13 L94,20 L122,22 Q130,23 131,29 L131,37 Q131,42 126,42 L11,42 Q7,42 7,41 Z" Fill="#C8102E" Stroke="Black" StrokeThickness="3" StrokeLineJoin="Round"/>
                  <Path Data="M3,23 L15,20.5 L15,24 L6,25 Z" Fill="#151517" Stroke="Black" StrokeThickness="2" StrokeLineJoin="Round"/>
                  <Path Data="M42,19 L54,10.5 L72,10.5 L83,19 Z" Fill="#DDE7F2" Stroke="Black" StrokeThickness="2.5" StrokeLineJoin="Round"/>
                  <Line X1="64" Y1="10.5" X2="64" Y2="19" Stroke="Black" StrokeThickness="2.5"/>
                  <Path Data="M100,21 L104,16.5 L115,17.5 L117,22 Z" Fill="#151517" Stroke="Black" StrokeThickness="2" StrokeLineJoin="Round"/>
                  <Rectangle Canvas.Left="12" Canvas.Top="28" Width="112" Height="2.5" Fill="#151517"/>
                  <Rectangle Canvas.Left="12" Canvas.Top="32" Width="112" Height="1.5" Fill="#151517" Opacity="0.85"/>
                  <Rectangle Canvas.Left="122" Canvas.Top="25" Width="7" Height="4.5" RadiusX="2" RadiusY="2" Fill="#FFF4C2" Stroke="Black" StrokeThickness="1.2"/>
                  <Rectangle Canvas.Left="7" Canvas.Top="26" Width="4" Height="5" RadiusX="1" RadiusY="1" Fill="#FF5A5A" Stroke="Black" StrokeThickness="1"/>
                  <Rectangle Canvas.Left="124" Canvas.Top="33" Width="6" Height="4" Fill="#151517"/>
                  <Grid Canvas.Left="16" Canvas.Top="30" Width="27" Height="27" RenderTransformOrigin="0.5,0.5"><Grid.RenderTransform><RotateTransform x:Name="WheelA"/></Grid.RenderTransform>
                    <Ellipse Fill="#1A1A1C" Stroke="Black" StrokeThickness="3"/><Ellipse Width="15" Height="15" Fill="#3A3A40"/><Rectangle Width="5" Height="4" Fill="#FF2E4A" Margin="0,0,9,0"/>
                    <Rectangle Width="2.5" Height="15" Fill="#1A1A1C"/><Rectangle Width="15" Height="2.5" Fill="#1A1A1C"/><Ellipse Width="5" Height="5" Fill="#C9C9CF"/></Grid>
                  <Grid Canvas.Left="94" Canvas.Top="30" Width="27" Height="27" RenderTransformOrigin="0.5,0.5"><Grid.RenderTransform><RotateTransform x:Name="WheelB"/></Grid.RenderTransform>
                    <Ellipse Fill="#1A1A1C" Stroke="Black" StrokeThickness="3"/><Ellipse Width="15" Height="15" Fill="#3A3A40"/><Rectangle Width="5" Height="4" Fill="#FF2E4A" Margin="0,0,9,0"/>
                    <Rectangle Width="2.5" Height="15" Fill="#1A1A1C"/><Rectangle Width="15" Height="2.5" Fill="#1A1A1C"/><Ellipse Width="5" Height="5" Fill="#C9C9CF"/></Grid>
                </Canvas>
              </Grid>
              <UniformGrid Columns="6" Margin="-4,0">
              <Border x:Name="BStage0" CornerRadius="12" BorderThickness="2.5" Margin="4" Padding="6,7" Background="#151517" BorderBrush="#3A3A40"><TextBlock Text="LATENCY" HorizontalAlignment="Center" FontWeight="Bold" FontSize="12" Foreground="#7A7A82"/></Border>
              <Border x:Name="BStage1" CornerRadius="12" BorderThickness="2.5" Margin="4" Padding="6,7" Background="#151517" BorderBrush="#3A3A40"><TextBlock Text="CPU" HorizontalAlignment="Center" FontWeight="Bold" FontSize="12" Foreground="#7A7A82"/></Border>
              <Border x:Name="BStage2" CornerRadius="12" BorderThickness="2.5" Margin="4" Padding="6,7" Background="#151517" BorderBrush="#3A3A40"><TextBlock Text="ALL CORES" HorizontalAlignment="Center" FontWeight="Bold" FontSize="12" Foreground="#7A7A82"/></Border>
              <Border x:Name="BStage3" CornerRadius="12" BorderThickness="2.5" Margin="4" Padding="6,7" Background="#151517" BorderBrush="#3A3A40"><TextBlock Text="MEMORY" HorizontalAlignment="Center" FontWeight="Bold" FontSize="12" Foreground="#7A7A82"/></Border>
              <Border x:Name="BStage4" CornerRadius="12" BorderThickness="2.5" Margin="4" Padding="6,7" Background="#151517" BorderBrush="#3A3A40"><TextBlock Text="DISK" HorizontalAlignment="Center" FontWeight="Bold" FontSize="12" Foreground="#7A7A82"/></Border>
              <Border x:Name="BStage5" CornerRadius="12" BorderThickness="2.5" Margin="4" Padding="6,7" Background="#151517" BorderBrush="#3A3A40"><TextBlock Text="NETWORK" HorizontalAlignment="Center" FontWeight="Bold" FontSize="12" Foreground="#7A7A82"/></Border>
              </UniformGrid>
            </StackPanel></Border>
          </Grid>
          <StackPanel x:Name="BenchResult" Visibility="Collapsed">
            <Grid Margin="0,0,8,26">
              <Border CornerRadius="24" Background="#2A2A2F" Margin="8,8,-8,-8"/>
              <Border CornerRadius="24" Background="#151517" BorderBrush="#F2F2F4" BorderThickness="3" Padding="24,20"><Grid>
                <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/></Grid.ColumnDefinitions>
                <Grid Width="128" Height="128" RenderTransformOrigin="0.5,0.5"><Grid.RenderTransform><ScaleTransform x:Name="GradeSc"/></Grid.RenderTransform>
                  <Ellipse Fill="Black" Margin="7,7,-7,-7"/>
                  <Ellipse Fill="#FF2E4A" Stroke="White" StrokeThickness="4"/>
                  <TextBlock x:Name="TxtGrade" FontFamily="Segoe UI Black" FontSize="66" Foreground="White" HorizontalAlignment="Center" VerticalAlignment="Center" Margin="0,-6,0,0"/></Grid>
                <StackPanel Grid.Column="1" Margin="28,0,0,0" VerticalAlignment="Center">
                  <TextBlock Text="YOUR SCORE" Style="{StaticResource Label}"/>
                  <TextBlock x:Name="TxtBenchScore" FontFamily="Segoe UI Black" FontSize="48" Foreground="White"/>
                  <TextBlock x:Name="TxtBenchCmp" Style="{StaticResource Small}" FontSize="13" TextWrapping="Wrap"/>
                  <TextBlock x:Name="TxtBenchTip" Style="{StaticResource Small}" Foreground="#C9C9CF" TextWrapping="Wrap" Margin="0,6,0,0"/>
                </StackPanel>
              </Grid></Border>
            </Grid>
            <UniformGrid x:Name="BenchTiles" Columns="4" Margin="-6,0,2,12"/>
          </StackPanel>
          <Expander Header="Full results table" Foreground="#9A9AA2" Margin="2,0,0,12"><TextBox x:Name="TxtBenchOut" Style="{StaticResource Log}" Height="230" Margin="0,8,0,0"/></Expander>
          <Border Style="{StaticResource Card}" Background="#121214" BorderBrush="#2A2A2F"><TextBlock Style="{StaticResource Small}" Foreground="#C9C9CF" TextWrapping="Wrap"
            Text="What is measured: wake-up latency (how late Windows wakes a thread that asked for 1 ms; games rely on it for frame pacing), single-core and all-core CPU speed, memory copy speed, disk read and write speed (Windows' file cache is bypassed, so it is the real drive), and ping and jitter to 1.1.1.1. 1000 points per test means a fast 2025-2026 gaming PC. This is not an FPS counter: for FPS, compare the same scene in your game's own benchmark."/></Border>
        </StackPanel>
      </ScrollViewer>

      <!-- WINDOWS -->
      <ScrollViewer x:Name="PageWin" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,200,0"><TextBlock Text="Windows &amp; QoL" Style="{StaticResource H1}"/>
            <TextBlock Text="Stop surprise restarts and annoyances, and make Windows nicer to use." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnRecWin" Tag="Win" Content="Apply recommended" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <StackPanel x:Name="ListWin" Margin="0,12,0,0"/>
        </StackPanel>
      </ScrollViewer>

      <!-- DEBLOAT -->
      <ScrollViewer x:Name="PageDebloat" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,200,0"><TextBlock Text="Debloat Apps" Style="{StaticResource H1}"/>
            <TextBlock Text="Pick the preinstalled apps you never use and remove them in one go. Only apps on this PC are listed; any of them can be reinstalled from the Microsoft Store." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnDebloatAll" Style="{StaticResource BtnBig}" Width="200" HorizontalAlignment="Right" VerticalAlignment="Center"><TextBlock x:Name="TxtDebloatBtn" Text="Remove selected"/></Button></Grid>
          <Border Style="{StaticResource Card}" Padding="16,12" Margin="0,12,0,10"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="260"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <Grid><TextBox x:Name="TxtBloatFind" Height="34" Padding="34,0,10,0"/>
              <TextBlock Text="&#xE721;" FontFamily="{StaticResource Icons}" Foreground="#7A7A82" VerticalAlignment="Center" Margin="12,0,0,0" IsHitTestVisible="False"/></Grid>
            <StackPanel Grid.Column="1" Orientation="Horizontal" Margin="12,0,0,0">
              <Button x:Name="BtnBloatRec" Content="Select recommended" Style="{StaticResource Ghost}" Padding="12,7"/>
              <Button x:Name="BtnBloatNone" Content="Select none" Style="{StaticResource Ghost}" Padding="12,7"/></StackPanel>
            <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
              <TextBlock Text="Stop Windows reinstalling them" Style="{StaticResource Small}" VerticalAlignment="Center" Margin="0,0,10,0" ToolTip="Also removes the copy Windows keeps to install these apps for new user accounts and after big updates."/>
              <ToggleButton x:Name="SwDeprov" Style="{StaticResource Switch}" IsChecked="True"/></StackPanel>
          </Grid></Border>
          <ProgressBar x:Name="BloatBusy" Style="{StaticResource Bar}" IsIndeterminate="True" Height="4" Margin="0,0,0,8" Visibility="Collapsed"/>
          <StackPanel x:Name="DebloatList"/>
          <TextBlock Text="ONEDRIVE" Style="{StaticResource H2}"/>
          <StackPanel x:Name="OneDriveBox"/>
        </StackPanel>
      </ScrollViewer>

      <!-- CLEANER -->
      <ScrollViewer x:Name="PageClean" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Cleaner" Style="{StaticResource H1}"/>
          <TextBlock Text="Free disk space safely. Every item shows how much space it takes as soon as you open this page; files in use are skipped." Style="{StaticResource Sub}" Margin="0,4,0,16"/>
          <Border Style="{StaticResource Card}" Padding="26,22"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <Grid Width="130" Height="130">
              <Ellipse Stroke="#232327" StrokeThickness="12" Margin="6"/>
              <Path x:Name="DiskArc" Stroke="{StaticResource AccentBrush}" StrokeThickness="12" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
              <StackPanel VerticalAlignment="Center" HorizontalAlignment="Center">
                <TextBlock x:Name="TxtDiskPct" FontSize="24" FontWeight="Bold" HorizontalAlignment="Center"/>
                <TextBlock Text="USED" Style="{StaticResource Label}" HorizontalAlignment="Center"/></StackPanel>
            </Grid>
            <StackPanel Grid.Column="1" Margin="26,0,20,0" VerticalAlignment="Center">
              <TextBlock x:Name="TxtDiskInfo" Style="{StaticResource Small}" FontSize="13"/>
              <TextBlock x:Name="TxtCleanHead" Text="READY TO FREE" Style="{StaticResource Label}" Margin="0,14,0,0"/>
              <TextBlock x:Name="TxtCleanTotal" Text="Click Analyze" FontSize="34" FontWeight="Bold" Foreground="White"/>
              <TextBlock x:Name="TxtCleanSub" Style="{StaticResource Small}" Text="Pick what to clean below. Nothing is deleted until you click Clean."/>
            </StackPanel>
            <StackPanel Grid.Column="2" VerticalAlignment="Center" Width="170">
              <Button x:Name="BtnClean" Style="{StaticResource BtnBig}"><StackPanel Orientation="Horizontal"><TextBlock Text="&#xE74D;" FontFamily="{StaticResource Icons}" VerticalAlignment="Center" Margin="0,0,10,0"/><TextBlock Text="Clean now"/></StackPanel></Button>
              <Button x:Name="BtnScan" Content="Analyze" Style="{StaticResource Ghost}" Margin="0,10,0,0" Padding="16,10"/>
              <ProgressBar x:Name="CleanBusy" Style="{StaticResource Bar}" IsIndeterminate="True" Height="4" Margin="0,12,0,0" Visibility="Hidden"/>
            </StackPanel>
          </Grid></Border>
          <Grid Margin="0,6,0,6"><TextBlock Text="WHAT TO CLEAN" Style="{StaticResource H2}" Margin="2,8,0,0"/>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right"><Button x:Name="BtnCleanAll" Content="Select all" Style="{StaticResource Ghost}" Padding="10,5" FontSize="12"/><Button x:Name="BtnCleanSafe" Content="Recommended only" Style="{StaticResource Ghost}" Padding="10,5" FontSize="12" Margin="0"/></StackPanel></Grid>
          <UniformGrid x:Name="CleanGrid" Columns="3" Margin="-5,0,-5,6"/>
          <Expander x:Name="CleanDetails" Header="Details" Foreground="#9A9AA2" Margin="2,4,0,10"><TextBox x:Name="TxtCleanOut" Style="{StaticResource Log}" Height="150" Margin="0,8,0,0"/></Expander>
          <Border Style="{StaticResource Card}"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <StackPanel Margin="0,0,20,0">
              <TextBlock Text="Weekly auto-clean" FontSize="14.5" FontWeight="SemiBold"/>
              <TextBlock x:Name="TxtAutoClean" Style="{StaticResource Small}" Margin="0,5,0,0"
                Text="Cleans the items ticked above every Sunday at 15:00, or at your next sign-in if the PC was off. The Recycle Bin is never emptied automatically."/>
            </StackPanel>
            <ToggleButton x:Name="SwAutoClean" Grid.Column="1" Style="{StaticResource Switch}" VerticalAlignment="Center"/>
          </Grid></Border>
        </StackPanel>
      </ScrollViewer>

      <!-- STARTUP -->
      <ScrollViewer x:Name="PageStart" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,140,0"><TextBlock Text="Startup Apps" Style="{StaticResource H1}"/>
            <TextBlock Text="Apps that launch with Windows. Fewer means faster boot and more free RAM and CPU in games. Uses the same switch as Task Manager." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnStartRefresh" Content="Refresh" Style="{StaticResource Ghost}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <TextBlock Text="BOOT TIME" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="22,18"><StackPanel>
            <TextBlock x:Name="TxtBoot" Style="{StaticResource Small}" Text="Reading..."/>
            <StackPanel x:Name="BootBars" Orientation="Horizontal" Height="130" Margin="0,12,0,0"/>
          </StackPanel></Border>
          <TextBlock Text="APPS THAT START WITH WINDOWS" Style="{StaticResource H2}"/>
          <StackPanel x:Name="StartupList"/>
        </StackPanel>
      </ScrollViewer>

      <!-- BOOST -->
      <!-- DISPLAY -->
      <ScrollViewer x:Name="PageDisplay" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,200,0"><TextBlock Text="Display" Style="{StaticResource H1}"/>
            <TextBlock Text="Monitor and frame presentation settings for smoother motion and lower display latency." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnRecDisplay" Tag="Display" Content="Apply recommended" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <Border Style="{StaticResource Card}" Margin="0,12,0,0" Padding="22,18"><Grid>
            <StackPanel Margin="0,0,330,0"><TextBlock Text="SCREEN TESTS" Style="{StaticResource Label}"/>
              <TextBlock Style="{StaticResource Small}" Margin="0,4,0,0" Text="Dead pixel test: full-screen colors; click or press a key for the next color, Esc to stop. Look for dots that stay one color. Motion test: blur and ghosting at your real refresh rate (opens TestUFO in your browser)."/></StackPanel>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
              <Button x:Name="BtnDeadPx" Content="Dead pixel test" Style="{StaticResource Btn}"/><Button x:Name="BtnUfo" Content="Motion test" Style="{StaticResource Ghost}" Margin="0"/></StackPanel></Grid></Border>
          <Border Style="{StaticResource Card}" Margin="0,12,0,10" Padding="22,18"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <Border Width="56" Height="56" CornerRadius="14" Background="#1E1E22" Margin="0,0,18,0"><TextBlock Text="&#xE7F8;" FontFamily="{StaticResource Icons}" FontSize="24" Foreground="#FF4A62" HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
            <StackPanel Grid.Column="1" VerticalAlignment="Center">
              <TextBlock x:Name="TxtMonHz" FontSize="26" FontWeight="SemiBold" Foreground="White"/>
              <TextBlock x:Name="TxtMonSub" Style="{StaticResource Small}" Margin="0,2,0,0"/>
            </StackPanel>
            <Button x:Name="BtnDispAdv" Grid.Column="2" Content="Advanced display settings" Style="{StaticResource Ghost}" VerticalAlignment="Center" Margin="0"/>
          </Grid></Border>
          <TextBlock Text="YOUR MONITORS" Style="{StaticResource H2}" Margin="0,8,0,10"/>
          <StackPanel x:Name="MonList"/>
          <TextBlock Text="SETTINGS" Style="{StaticResource H2}" Margin="0,8,0,10"/>
          <StackPanel x:Name="ListDisplay"/>
          <Border Style="{StaticResource Card}" Background="#121214" BorderBrush="#2A2A2F"><TextBlock Style="{StaticResource Small}" Foreground="#C9C9CF"
            Text="Also worth doing in your GPU's own app: turn on G-SYNC / FreeSync, cap FPS 3 below your refresh rate, and use NVIDIA Reflex or AMD Anti-Lag in games that have it."/></Border>
        </StackPanel>
      </ScrollViewer>

      <!-- CONTROLLER -->
      <ScrollViewer x:Name="PagePad" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,200,0"><TextBlock Text="Controller" Style="{StaticResource H1}"/>
            <TextBlock Text="Test your controller live, check stick drift and polling rate, and stop Windows interrupting it." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnRecPad" Tag="Pad" Content="Apply recommended" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <Border Style="{StaticResource Card}" Margin="0,12,0,10" Padding="22,18"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/><ColumnDefinition/></Grid.ColumnDefinitions>
            <StackPanel Margin="0,0,22,0">
              <TextBlock Text="LEFT STICK" Style="{StaticResource Label}" HorizontalAlignment="Center" Margin="0,0,0,8"/>
              <Border Width="132" Height="132" CornerRadius="66" Background="#0C0C0E" BorderBrush="#2E2E33" BorderThickness="1"><Canvas Width="130" Height="130">
                <Line X1="65" Y1="8" X2="65" Y2="122" Stroke="#1E1E22"/><Line X1="8" Y1="65" X2="122" Y2="65" Stroke="#1E1E22"/>
                <Ellipse x:Name="DzL" Stroke="#FF4A62" StrokeThickness="1.5" StrokeDashArray="3 2" Fill="#22FF2E4A"/>
                <Ellipse x:Name="DotL" Width="8" Height="8" Canvas.Left="61" Canvas.Top="61" Fill="#FF2E4A"></Ellipse>
              </Canvas></Border>
              <TextBlock x:Name="TxtDriftL" Style="{StaticResource Small}" HorizontalAlignment="Center" Margin="0,8,0,0"/>
            </StackPanel>
            <StackPanel Grid.Column="1" Margin="0,0,26,0">
              <TextBlock Text="RIGHT STICK" Style="{StaticResource Label}" HorizontalAlignment="Center" Margin="0,0,0,8"/>
              <Border Width="132" Height="132" CornerRadius="66" Background="#0C0C0E" BorderBrush="#2E2E33" BorderThickness="1"><Canvas Width="130" Height="130">
                <Line X1="65" Y1="8" X2="65" Y2="122" Stroke="#1E1E22"/><Line X1="8" Y1="65" X2="122" Y2="65" Stroke="#1E1E22"/>
                <Ellipse x:Name="DzR" Stroke="#FF4A62" StrokeThickness="1.5" StrokeDashArray="3 2" Fill="#22FF2E4A"/>
                <Ellipse x:Name="DotR" Width="8" Height="8" Canvas.Left="61" Canvas.Top="61" Fill="#FF2E4A"></Ellipse>
              </Canvas></Border>
              <TextBlock x:Name="TxtDriftR" Style="{StaticResource Small}" HorizontalAlignment="Center" Margin="0,8,0,0"/>
            </StackPanel>
            <StackPanel Grid.Column="2">
              <TextBlock x:Name="TxtPadName" FontSize="15" FontWeight="SemiBold" Foreground="White"/>
              <Grid Margin="0,12,0,0"><Grid.ColumnDefinitions><ColumnDefinition Width="28"/><ColumnDefinition/></Grid.ColumnDefinitions>
                <TextBlock Text="LT" Style="{StaticResource Label}" Margin="0"/><ProgressBar x:Name="BarLT" Grid.Column="1" Style="{StaticResource Bar}" Maximum="255" VerticalAlignment="Center"/></Grid>
              <Grid Margin="0,8,0,0"><Grid.ColumnDefinitions><ColumnDefinition Width="28"/><ColumnDefinition/></Grid.ColumnDefinitions>
                <TextBlock Text="RT" Style="{StaticResource Label}" Margin="0"/><ProgressBar x:Name="BarRT" Grid.Column="1" Style="{StaticResource Bar}" Maximum="255" VerticalAlignment="Center"/></Grid>
              <WrapPanel x:Name="PadButtons" Margin="0,12,0,0"/>
              <Button x:Name="BtnRumble" Content="Test vibration" Style="{StaticResource Ghost}" HorizontalAlignment="Left" Margin="0,10,0,0"/>
            </StackPanel>
          </Grid></Border>
          <Border Style="{StaticResource Card}" Padding="22,18"><StackPanel>
            <Grid><TextBlock Text="POLLING RATE" Style="{StaticResource Label}" VerticalAlignment="Center"/>
              <TextBlock x:Name="TxtPollLink" Style="{StaticResource Small}" HorizontalAlignment="Right"/></Grid>
            <Grid Margin="0,6,0,0"><Grid.ColumnDefinitions><ColumnDefinition Width="170"/><ColumnDefinition/></Grid.ColumnDefinitions>
              <StackPanel><TextBlock x:Name="TxtPollHz" Text="-- Hz" FontSize="34" FontWeight="Bold" Foreground="White"/>
                <TextBlock x:Name="TxtPollMs" Style="{StaticResource Small}" Text="move the sticks to measure"/></StackPanel>
              <StackPanel Grid.Column="1" VerticalAlignment="Center">
                <ProgressBar x:Name="BarPoll" Style="{StaticResource Bar}" Maximum="3" Height="10"/>
                <Grid Margin="0,4,0,0"><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                  <TextBlock Text="125" Style="{StaticResource Small}" FontSize="10.5"/><TextBlock Grid.Column="1" Text="250" Style="{StaticResource Small}" FontSize="10.5"/>
                  <TextBlock Grid.Column="2" Text="500" Style="{StaticResource Small}" FontSize="10.5"/><TextBlock Grid.Column="3" Text="1000 Hz" Style="{StaticResource Small}" FontSize="10.5"/></Grid>
              </StackPanel></Grid>
            <TextBlock x:Name="TxtPoll" Style="{StaticResource Small}" TextWrapping="Wrap" Margin="0,10,0,10" Text="How many times per second your controller reports to games. Higher means less input delay (1000 Hz = 1 ms, 125 Hz = 8 ms). Press Measure and move both sticks in circles."/>
            <WrapPanel>
              <Button x:Name="BtnPoll" Content="Measure (5 s)" Style="{StaticResource Btn}" Margin="0,0,8,0"/>
              <Button x:Name="BtnPollOc" Content="Raise polling rate..." Style="{StaticResource Ghost}" Margin="0"/></WrapPanel>
          </StackPanel></Border>
          <Border Style="{StaticResource Card}" Padding="22,18"><StackPanel>
            <Grid><TextBlock Text="CONTROLLER" Style="{StaticResource Label}" VerticalAlignment="Center"/>
              <StackPanel x:Name="PadSlots" Orientation="Horizontal" HorizontalAlignment="Right"/></Grid>
            <TextBlock x:Name="TxtPadBattery" Style="{StaticResource Small}" Margin="0,6,0,0"/>
            <Grid Margin="0,14,0,0"><TextBlock Text="Deadzone check" FontWeight="SemiBold"/><TextBlock x:Name="ValDz" HorizontalAlignment="Right" Foreground="#FF4A62" FontWeight="SemiBold"/></Grid>
            <Slider x:Name="SlDz" Minimum="0" Maximum="30" Value="8" SmallChange="1" LargeChange="5" IsSnapToTickEnabled="True" TickFrequency="1" Margin="0,4,0,0"/>
            <TextBlock x:Name="TxtDz" Style="{StaticResource Small}" Text="Set this to your game's stick deadzone. The red circle on each stick shows it: let go of the sticks, and the dot must rest inside the circle or the game will see drift."/>
            <Grid Margin="0,14,0,0"><TextBlock Text="Vibration strength" FontWeight="SemiBold"/><TextBlock x:Name="ValRumble" HorizontalAlignment="Right" Foreground="#FF4A62" FontWeight="SemiBold"/></Grid>
            <Slider x:Name="SlRumble" Minimum="10" Maximum="100" Value="70" SmallChange="5" LargeChange="10" Margin="0,4,0,8"/>
            <WrapPanel>
              <Button x:Name="BtnRumbleL" Content="Test left motor (heavy)" Style="{StaticResource Ghost}" Margin="0,0,8,0"/>
              <Button x:Name="BtnRumbleR" Content="Test right motor (light)" Style="{StaticResource Ghost}" Margin="0,0,8,0"/>
              <Button x:Name="BtnRumbleWave" Content="Test both (pulse)" Style="{StaticResource Ghost}" Margin="0"/>
            </WrapPanel>
            <WrapPanel Margin="0,12,0,0">
              <Button x:Name="BtnJoyCpl" Content="Windows game controller settings" Style="{StaticResource Ghost}" Margin="0,0,8,0"/>
              <Button x:Name="BtnBtSettings" Content="Bluetooth devices" Style="{StaticResource Ghost}" Margin="0,0,8,0"/>
              <Button x:Name="BtnSteamInput" Content="PlayStation / Switch pads: get DS4Windows" Style="{StaticResource Ghost}" Margin="0"/>
            </WrapPanel>
          </StackPanel></Border>
          <TextBlock Text="STICK &amp; TRIGGER CURVES" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="22,18"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/></Grid.ColumnDefinitions>
            <StackPanel Margin="0,0,24,0">
              <TextBlock Text="RESPONSE (input &#x2192; output)" Style="{StaticResource Label}" Margin="0,0,0,8"/>
              <Border Width="174" Height="174" Background="#0C0C0E" BorderBrush="#2E2E33" BorderThickness="1" CornerRadius="10">
                <Canvas Width="160" Height="160">
                  <Line X1="0" Y1="160" X2="160" Y2="0" Stroke="#232327" StrokeDashArray="3 3"/>
                  <Line X1="80" Y1="0" X2="80" Y2="160" Stroke="#1A1A1E"/><Line X1="0" Y1="80" X2="160" Y2="80" Stroke="#1A1A1E"/>
                  <Polyline x:Name="CurveTrig" Stroke="#8A8A92" StrokeThickness="1.6" StrokeDashArray="4 2"/>
                  <Polyline x:Name="CurveLine" Stroke="#FF2E4A" StrokeThickness="2.6" StrokeLineJoin="Round"/>
                  <Ellipse x:Name="CurveDot" Width="10" Height="10" Fill="White" Canvas.Left="-5" Canvas.Top="155"/>
                </Canvas></Border>
              <TextBlock x:Name="TxtCurveOut" Style="{StaticResource Small}" HorizontalAlignment="Center" Margin="0,8,0,0"/>
              <StackPanel Orientation="Horizontal" HorizontalAlignment="Center" Margin="0,4,0,0">
                <Rectangle Width="14" Height="3" Fill="#FF2E4A" Margin="0,0,6,0"/><TextBlock Text="stick" Style="{StaticResource Small}" FontSize="11" Margin="0,0,12,0"/>
                <Rectangle Width="14" Height="2" Fill="#8A8A92" Margin="0,0,6,0"/><TextBlock Text="trigger" Style="{StaticResource Small}" FontSize="11"/></StackPanel>
            </StackPanel>
            <StackPanel Grid.Column="1">
              <TextBlock Text="STICK CURVE" Style="{StaticResource Label}"/>
              <WrapPanel x:Name="CurvePresets" Margin="0,6,0,6"/>
              <Grid><TextBlock Text="Curve (1.0 = linear)"/><TextBlock x:Name="ValCurve" HorizontalAlignment="Right" Foreground="#FF4A62" FontWeight="SemiBold"/></Grid>
              <Slider x:Name="SlCurve" Minimum="0.5" Maximum="3" Value="1" SmallChange="0.1" LargeChange="0.25" IsSnapToTickEnabled="True" TickFrequency="0.05" Margin="0,2,0,6"/>
              <UniformGrid Columns="2" Margin="-8,0">
                <StackPanel Margin="8,0"><Grid><TextBlock Text="Anti-deadzone"/><TextBlock x:Name="ValAntiDz" HorizontalAlignment="Right" Foreground="#FF4A62" FontWeight="SemiBold"/></Grid>
                  <Slider x:Name="SlAntiDz" Minimum="0" Maximum="30" Value="0" SmallChange="1" LargeChange="5" IsSnapToTickEnabled="True" TickFrequency="1" Margin="0,2,0,6"/></StackPanel>
                <StackPanel Margin="8,0"><Grid><TextBlock Text="Outer deadzone"/><TextBlock x:Name="ValOuterDz" HorizontalAlignment="Right" Foreground="#FF4A62" FontWeight="SemiBold"/></Grid>
                  <Slider x:Name="SlOuterDz" Minimum="0" Maximum="20" Value="2" SmallChange="1" LargeChange="5" IsSnapToTickEnabled="True" TickFrequency="1" Margin="0,2,0,6"/></StackPanel>
                <StackPanel Margin="8,0"><Grid><TextBlock Text="Trigger deadzone"/><TextBlock x:Name="ValTrigDz" HorizontalAlignment="Right" Foreground="#FF4A62" FontWeight="SemiBold"/></Grid>
                  <Slider x:Name="SlTrigDz" Minimum="0" Maximum="40" Value="5" SmallChange="1" LargeChange="5" IsSnapToTickEnabled="True" TickFrequency="1" Margin="0,2,0,6"/></StackPanel>
                <StackPanel Margin="8,0"><Grid><TextBlock Text="Trigger curve"/><TextBlock x:Name="ValTrigCurve" HorizontalAlignment="Right" Foreground="#FF4A62" FontWeight="SemiBold"/></Grid>
                  <Slider x:Name="SlTrigCurve" Minimum="0.3" Maximum="3" Value="1" SmallChange="0.1" LargeChange="0.25" IsSnapToTickEnabled="True" TickFrequency="0.05" Margin="0,2,0,6"/></StackPanel>
              </UniformGrid>
              <TextBlock x:Name="TxtCurveHow" Style="{StaticResource Small}" TextWrapping="Wrap" Margin="0,4,0,10"/>
              <WrapPanel><Button x:Name="BtnCurveCopy" Content="Copy settings" Style="{StaticResource Btn}" Margin="0,0,8,0"/>
                <Button x:Name="BtnCurveReset" Content="Reset" Style="{StaticResource Ghost}" Margin="0"/></WrapPanel>
            </StackPanel>
          </Grid></Border>
          <StackPanel x:Name="ListPad"/>
          <Border Style="{StaticResource Card}" Background="#121214" BorderBrush="#2A2A2F"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <TextBlock Style="{StaticResource Small}" Foreground="#C9C9CF" Margin="0,0,16,0" VerticalAlignment="Center"
              Text="Wired beats Bluetooth for latency. If a stick shows more than about 5% while you are not touching it, that is drift: raise that stick's deadzone in the game. Remapping and firmware updates for Xbox controllers are in the Xbox Accessories app."/>
            <Button x:Name="BtnXboxApp" Grid.Column="1" Content="Xbox Accessories" Style="{StaticResource Ghost}" VerticalAlignment="Center" Margin="0"/>
          </Grid></Border>
        </StackPanel>
      </ScrollViewer>

      <!-- APPS & UPDATES -->
      <ScrollViewer x:Name="PageApps" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,300,0"><TextBlock Text="Apps &amp; Updates" Style="{StaticResource H1}"/>
            <TextBlock Text="Update your installed programs and uninstall the ones you don't need. Updates come from winget, Windows' own package manager." Style="{StaticResource Sub}"/></StackPanel>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
              <Button x:Name="BtnAppsCheck" Content="Check for updates" Style="{StaticResource Ghost}"/>
              <Button x:Name="BtnUpdateAll" Content="Update all" Style="{StaticResource Btn}" Margin="0" IsEnabled="False"/>
            </StackPanel></Grid>
          <TextBlock x:Name="TxtUpdHead" Text="UPDATES" Style="{StaticResource H2}"/>
          <StackPanel x:Name="AppUpdList"/>
          <TextBlock Text="UNINSTALL PROGRAMS" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}"><Grid><StackPanel Margin="0,0,180,0"><TextBlock Text="Uninstaller" FontWeight="SemiBold"/>
            <TextBlock Style="{StaticResource Small}" TextWrapping="Wrap" Text="Removes programs and then cleans up the files and registry entries they leave behind."/></StackPanel>
            <Button x:Name="BtnGoUninst" Content="Open Uninstaller" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid></Border>
        </StackPanel>
      </ScrollViewer>
      <ScrollViewer x:Name="PageUninst" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,140,0"><TextBlock Text="Uninstaller" Style="{StaticResource H1}"/>
            <TextBlock Text="Remove programs completely: their own uninstaller runs first, then Hype Tweaks finds the files and registry entries they leave behind. Right-click a program for Force remove and more." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnUnRefresh" Content="Refresh" Style="{StaticResource Ghost}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <Border x:Name="LeftCard" Style="{StaticResource Card}" BorderBrush="#FF2E4A" Margin="0,6,0,6" Visibility="Collapsed"><StackPanel>
            <TextBlock x:Name="TxtLeftHead" FontSize="16" FontWeight="SemiBold" Foreground="White"/>
            <TextBlock x:Name="TxtLeftSub" Style="{StaticResource Small}" TextWrapping="Wrap" Margin="0,4,0,0"/>
            <ProgressBar x:Name="LeftBusy" Style="{StaticResource Bar}" IsIndeterminate="True" Height="4" Margin="0,10,0,0" Visibility="Collapsed"/>
            <StackPanel x:Name="LeftList" Margin="0,10,0,0"/>
            <WrapPanel Margin="0,10,0,0">
              <Button x:Name="BtnLeftScan" Content="Scan for leftovers" Style="{StaticResource Btn}" Margin="0,0,8,0"/>
              <Button x:Name="BtnLeftDelete" Content="Delete selected" Style="{StaticResource Danger}" Margin="0,0,8,0"/>
              <Button x:Name="BtnLeftClose" Content="Close" Style="{StaticResource Ghost}" Margin="0"/></WrapPanel>
          </StackPanel></Border>
          <Grid Margin="0,10,0,8"><WrapPanel x:Name="UnSortRow" VerticalAlignment="Center"/>
            <Grid Width="260" HorizontalAlignment="Right">
              <TextBox x:Name="TxtUnSearch" Height="34" Padding="34,0,6,0"/>
              <TextBlock Text="&#xE721;" FontFamily="{StaticResource Icons}" Foreground="#77777F" Margin="12,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
              <TextBlock x:Name="TxtUnSearchHint" Text="Search programs..." Foreground="#5E5E66" Margin="35,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
            </Grid></Grid>
          <TextBlock x:Name="TxtUnCount" Style="{StaticResource H2}" Margin="2,6,0,10"/>
          <StackPanel x:Name="UnList"/>
        </StackPanel>
      </ScrollViewer>

      <!-- TOOL DOWNLOADS -->
      <!-- FANS -->
      <ScrollViewer x:Name="PageFans" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Fans &amp; Cooling" Style="{StaticResource H1}"/>
          <TextBlock x:Name="TxtFanPc" Style="{StaticResource Sub}" Margin="0,4,0,16"/>
          <UniformGrid Columns="3" Margin="-5,0,-5,6">
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><StackPanel><TextBlock Text="CPU TEMPERATURE" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtFanCpuT" Text="--" FontSize="30" FontWeight="Bold"/><TextBlock Text="ACPI thermal zone (approximate)" Style="{StaticResource Small}"/></StackPanel></Border>
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><StackPanel><TextBlock Text="GPU TEMPERATURE" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtFanGpuT" Text="--" FontSize="30" FontWeight="Bold"/><TextBlock Text="NVIDIA sensor" Style="{StaticResource Small}"/></StackPanel></Border>
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><StackPanel><TextBlock Text="GPU FAN" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtFanGpu" Text="--" FontSize="30" FontWeight="Bold"/><TextBlock x:Name="TxtFanGpuSub" Text="speed set by the GPU driver" Style="{StaticResource Small}"/></StackPanel></Border>
          </UniformGrid>
          <TextBlock Text="COOLING PROFILE" Style="{StaticResource H2}" Margin="0,4,0,10"/>
          <TextBlock Style="{StaticResource Small}" TextWrapping="Wrap" Margin="2,0,0,10" Text="Works on every PC: changes how hard Windows lets the CPU boost, which decides most of the heat and fan noise. Applies to your current power plan, plugged in and on battery."/>
          <UniformGrid Columns="3" Margin="-5,0,-5,6">
            <CheckBox x:Name="FanSilent" Style="{StaticResource Tile}"><StackPanel Margin="0,0,24,0">
              <TextBlock Text="&#xE708;" FontFamily="{StaticResource Icons}" FontSize="20" Foreground="#FF4A62"/>
              <TextBlock Text="Silent" FontSize="16" FontWeight="SemiBold" Margin="0,8,0,0"/>
              <TextBlock Style="{StaticResource Small}" TextWrapping="Wrap" Text="CPU capped at 80% and slows down before fans speed up. Quietest and coolest; for browsing and videos."/></StackPanel></CheckBox>
            <CheckBox x:Name="FanCool" Style="{StaticResource Tile}"><StackPanel Margin="0,0,24,0">
              <TextBlock Text="&#xE9CA;" FontFamily="{StaticResource Icons}" FontSize="20" Foreground="#FF4A62"/>
              <TextBlock Text="Cool &amp; quiet" FontSize="16" FontWeight="SemiBold" Margin="0,8,0,0"/>
              <TextBlock Style="{StaticResource Small}" TextWrapping="Wrap" Text="Turbo boost off. Often 10-20 degrees cooler and much quieter for a small FPS loss. Great for hot laptops."/></StackPanel></CheckBox>
            <CheckBox x:Name="FanPerf" Style="{StaticResource Tile}"><StackPanel Margin="0,0,24,0">
              <TextBlock Text="&#xE945;" FontFamily="{StaticResource Icons}" FontSize="20" Foreground="#FF4A62"/>
              <TextBlock Text="Performance" FontSize="16" FontWeight="SemiBold" Margin="0,8,0,0"/>
              <TextBlock Style="{StaticResource Small}" TextWrapping="Wrap" Text="Full boost, fans speed up first. Best for gaming. This is the Windows default."/></StackPanel></CheckBox>
          </UniformGrid>
          <TextBlock Text="FAN SPEED CONTROL" Style="{StaticResource H2}" Margin="0,8,0,10"/>
          <Border Style="{StaticResource Card}" Padding="22,18"><StackPanel>
            <TextBlock x:Name="TxtFanHow" TextWrapping="Wrap" Foreground="#C9C9CF"/>
            <WrapPanel x:Name="FanApps" Margin="0,14,0,0"/>
          </StackPanel></Border>
          <StackPanel x:Name="ListFan"/>
        </StackPanel>
      </ScrollViewer>

      <ScrollViewer x:Name="PageRecApps" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Recommended Apps" Style="{StaticResource H1}"/>
          <TextBlock Text="Our picks for each job, and why. BEST PICK is the one we would install first. Installs come from the official source through winget; nothing installs until you click." Style="{StaticResource Sub}"/>
          <StackPanel x:Name="AppsList"/>
        </StackPanel>
      </ScrollViewer>
      <ScrollViewer x:Name="PageTools" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Tools &amp; Downloads" Style="{StaticResource H1}"/>
          <TextBlock Text="Trusted tools and everyday apps, installed in one click from their official sources with winget (Windows' own package manager). Nothing installs until you click." Style="{StaticResource Sub}" Margin="0,4,0,16"/>
          <Border Style="{StaticResource Card}" Padding="24,20" BorderBrush="#FF2E4A"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <Border Width="64" Height="64" CornerRadius="16" Background="#1E1E22" Margin="0,0,20,0"><TextBlock Text="&#xE756;" FontFamily="{StaticResource Icons}" FontSize="28" Foreground="#FF4A62" HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
            <StackPanel Grid.Column="1" VerticalAlignment="Center">
              <TextBlock Text="FEATURED" Style="{StaticResource Label}"/>
              <TextBlock Text="Chris Titus Tech WinUtil" FontSize="20" FontWeight="SemiBold" Foreground="White"/>
              <TextBlock Style="{StaticResource Small}" TextWrapping="Wrap" Text="The popular all-in-one Windows utility: install many apps at once, more tweaks, Windows Update settings and fixes. Opens in its own window; it is made by Chris Titus Tech, not Hype Tweaks."/></StackPanel>
            <StackPanel Grid.Column="2" Margin="20,0,0,0" VerticalAlignment="Center" Width="170">
              <Button x:Name="BtnWinUtil" Style="{StaticResource BtnBig}"><StackPanel Orientation="Horizontal"><TextBlock Text="&#xE768;" FontFamily="{StaticResource Icons}" VerticalAlignment="Center" Margin="0,0,10,0"/><TextBlock Text="Launch"/></StackPanel></Button>
              <Button x:Name="BtnWinUtilWeb" Content="About it" Style="{StaticResource Ghost}" Margin="0,8,0,0"/></StackPanel>
          </Grid></Border>
          <TextBlock Text="LINK TO MP3 / MP4" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="24,20"><StackPanel>
            <TextBlock Style="{StaticResource Small}" Text="Paste a link from YouTube, TikTok, X, SoundCloud or most other sites and save it as an MP3 song or MP4 video in your Downloads folder. Uses yt-dlp, the free open-source downloader, with FFmpeg and Deno, fetched once from their official GitHub pages. Only download what you have the right to."/>
            <Grid Margin="0,12,0,0"><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <TextBox x:Name="TxtMediaUrl" Height="34" Padding="10,0" VerticalContentAlignment="Center" ToolTip="Paste a video or song link, e.g. https://www.youtube.com/watch?v=..."/>
              <StackPanel Grid.Column="1" Orientation="Horizontal" Margin="8,0,0,0">
                <Button x:Name="BtnMp3" Content="MP3" Style="{StaticResource Btn}" MinWidth="80" Margin="0,0,8,0"/>
                <Button x:Name="BtnMp4" Content="MP4" Style="{StaticResource Btn}" MinWidth="80" Margin="0,0,8,0"/>
                <Button x:Name="BtnMediaCancel" Content="Cancel" Style="{StaticResource Ghost}" Margin="0,0,8,0" Visibility="Collapsed"/>
                <Button x:Name="BtnMediaFolder" Content="Open folder" Style="{StaticResource Ghost}" Margin="0"/></StackPanel></Grid>
            <ProgressBar x:Name="MediaBar" Style="{StaticResource Bar}" Margin="0,12,0,0" Maximum="100" Visibility="Collapsed"/>
            <TextBlock x:Name="TxtMedia" Style="{StaticResource Small}" Margin="0,8,0,0"/>
          </StackPanel></Border>
          <TextBlock Text="PC TOOLS" Style="{StaticResource H2}"/>
          <UniformGrid x:Name="ToolGrid" Columns="2" Margin="-5,0,-5,0"/>
          <Grid Margin="0,10,0,4"><TextBlock Text="DOWNLOADS" Style="{StaticResource H2}" Margin="0"/>
            <TextBlock x:Name="TxtDlState" Style="{StaticResource Small}" HorizontalAlignment="Right" VerticalAlignment="Center"/></Grid>
          <StackPanel x:Name="DlList"/>
        </StackPanel>
      </ScrollViewer>

      <!-- SETTINGS -->
      <ScrollViewer x:Name="PageSettings" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Settings" Style="{StaticResource H1}"/>
          <TextBlock Text="Your account, updates, how the app behaves, saved configs and backups." Style="{StaticResource Sub}" Margin="0,4,0,0"/>

          <TextBlock Text="ACCOUNT &amp; LICENSE" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="24,20"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <Border x:Name="LicIconBox" Width="64" Height="64" CornerRadius="16" VerticalAlignment="Top" Margin="0,0,20,0">
              <TextBlock x:Name="LicIcon" FontFamily="{StaticResource Icons}" FontSize="28" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <StackPanel Grid.Column="1">
              <Border x:Name="LicBadge" CornerRadius="6" Padding="9,2" HorizontalAlignment="Left"><TextBlock x:Name="LicType" FontSize="11" FontWeight="Bold"/></Border>
              <TextBlock x:Name="LicLeft" FontSize="32" FontWeight="SemiBold" Foreground="White" Margin="0,6,0,0"/>
              <TextBlock x:Name="LicUntil" Style="{StaticResource Small}" Margin="0,2,0,4"/>
              <TextBlock x:Name="TxtAcct" Style="{StaticResource Small}" Margin="0,0,0,2" FontSize="12.5" Foreground="#D0D0D6"/>
              <TextBlock x:Name="LicPc" Style="{StaticResource Small}" Margin="0,0,0,14" FontFamily="Cascadia Mono, Consolas" FontSize="11.5"/>
              <ProgressBar x:Name="LicBar" Style="{StaticResource Bar}"/>
            </StackPanel>
            <StackPanel Grid.Column="2" Margin="20,0,0,0" VerticalAlignment="Top"><Button x:Name="BtnChangeKey" Content="Change key" Style="{StaticResource Ghost}" Margin="0,0,0,8"/><Button x:Name="BtnLogout" Content="Log out" Style="{StaticResource Danger}" Margin="0"/></StackPanel>
          </Grid></Border>
          <TextBlock Text="UPDATES" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="24,20"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <Border Width="64" Height="64" CornerRadius="16" Background="#1E1E22" VerticalAlignment="Top" Margin="0,0,20,0">
              <TextBlock x:Name="UpdStateIcon" Text="&#xE895;" FontFamily="{StaticResource Icons}" FontSize="28" Foreground="#FF4A62" HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
            <StackPanel Grid.Column="1">
              <TextBlock x:Name="TxtUpdVer" FontSize="22" FontWeight="SemiBold" Foreground="White"/>
              <TextBlock x:Name="TxtAppUpd" Style="{StaticResource Small}" Margin="0,4,0,12"/>
              <Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                <TextBlock Text="Install updates automatically when Hype Tweaks opens (it restarts by itself)" VerticalAlignment="Center" TextWrapping="Wrap" Margin="0,0,12,0"/>
                <ToggleButton x:Name="SwAutoUpd" Grid.Column="1" Style="{StaticResource Switch}"/></Grid>
            </StackPanel>
            <StackPanel Grid.Column="2" Margin="20,0,0,0">
              <Button x:Name="BtnAppUpdCheck" Content="Check for updates" Style="{StaticResource Btn}" Margin="0,0,0,8"/>
              <Button x:Name="BtnChangelog" Content="All releases" Style="{StaticResource Ghost}" Margin="0"/>
            </StackPanel>
          </Grid></Border>

          <TextBlock Text="GENERAL" Style="{StaticResource H2}"/>
          <UniformGrid Columns="2" Margin="-5,0">
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <StackPanel Margin="0,0,12,0"><TextBlock Text="Start with Windows" FontWeight="SemiBold"/><TextBlock x:Name="TxtStartWin" Text="Opens Hype Tweaks minimized when you sign in, so timer resolution, colors and game boosts are active right away." Style="{StaticResource Small}" TextWrapping="Wrap"/></StackPanel>
              <ToggleButton x:Name="SwStartWin" Grid.Column="1" Style="{StaticResource Switch}" VerticalAlignment="Center"/></Grid></Border>
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <StackPanel Margin="0,0,12,0"><TextBlock Text="Daily restore point" FontWeight="SemiBold"/><TextBlock Text="Makes a Windows restore point once a day when the app opens (takes a few seconds in the background)." Style="{StaticResource Small}" TextWrapping="Wrap"/></StackPanel>
              <ToggleButton x:Name="SwRestore" Grid.Column="1" Style="{StaticResource Switch}" VerticalAlignment="Center"/></Grid></Border>
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <StackPanel Margin="0,0,12,0"><TextBlock Text="Ask before applying a whole section" FontWeight="SemiBold"/><TextBlock Text="Shows what will change before Apply recommended and Optimize Now run." Style="{StaticResource Small}" TextWrapping="Wrap"/></StackPanel>
              <ToggleButton x:Name="SwConfirm" Grid.Column="1" Style="{StaticResource Switch}" VerticalAlignment="Center"/></Grid></Border>
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <StackPanel Margin="0,0,12,0"><TextBlock Text="Dashboard layout" FontWeight="SemiBold"/><TextBlock Text="Pick which tiles the dashboard shows." Style="{StaticResource Small}" TextWrapping="Wrap"/></StackPanel>
              <Button x:Name="BtnSetDash" Grid.Column="1" Content="Customize" Style="{StaticResource Ghost}" VerticalAlignment="Center" Margin="0"/></Grid></Border>
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <StackPanel Margin="0,0,12,0"><TextBlock Text="Alerts" FontWeight="SemiBold"/><TextBlock Text="An icon by the clock warns you when the graphics card or CPU gets very hot, the Windows drive is almost full, or your key runs out." Style="{StaticResource Small}" TextWrapping="Wrap"/></StackPanel>
              <ToggleButton x:Name="SwAlerts" Grid.Column="1" Style="{StaticResource Switch}" VerticalAlignment="Center"/></Grid></Border>
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><StackPanel>
              <TextBlock Text="Accent color" FontWeight="SemiBold"/><TextBlock Text="Used after a restart of the app." Style="{StaticResource Small}"/>
              <WrapPanel x:Name="ThemeRow" Margin="0,10,0,0"/></StackPanel></Border>
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><StackPanel>
              <TextBlock Text="Share your setup" FontWeight="SemiBold"/><TextBlock Text="Copy a short code with every tweak you have on, and send it to a friend. Paste theirs to get the same setup." Style="{StaticResource Small}" TextWrapping="Wrap"/>
              <StackPanel Orientation="Horizontal" Margin="0,10,0,0"><Button x:Name="BtnCodeCopy" Content="Copy my code" Style="{StaticResource Btn}"/><Button x:Name="BtnCodePaste" Content="Paste a code" Style="{StaticResource Ghost}" Margin="0"/></StackPanel></StackPanel></Border>
          </UniformGrid>

          <TextBlock Text="HOTKEYS, DISCORD &amp; BACKUP" Style="{StaticResource H2}"/>
          <UniformGrid Columns="2" Margin="-5,0">
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <StackPanel Margin="0,0,12,0"><TextBlock Text="Hotkeys (work in games)" FontWeight="SemiBold"/>
                <TextBlock x:Name="TxtHotkeys" Style="{StaticResource Small}" TextWrapping="Wrap" Text="Click a shortcut, then press the new keys (Esc cancels). Right-click one to reset it."/>
                <StackPanel x:Name="HotkeyRows" Margin="0,8,0,0"/></StackPanel>
              <ToggleButton x:Name="SwHotkeys" Grid.Column="1" Style="{StaticResource Switch}" VerticalAlignment="Center"/></Grid></Border>
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <StackPanel Margin="0,0,12,0"><TextBlock Text="Discord status" FontWeight="SemiBold"/>
                <TextBlock x:Name="TxtDiscord" Style="{StaticResource Small}" TextWrapping="Wrap" Text="Shows what you play and your optimization score on your Discord profile. Discord must be open on this PC."/></StackPanel>
              <ToggleButton x:Name="SwDiscord" Grid.Column="1" Style="{StaticResource Switch}" VerticalAlignment="Center"/></Grid></Border>
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><StackPanel>
              <TextBlock Text="Cloud backup" FontWeight="SemiBold"/>
              <TextBlock x:Name="TxtCloud" Style="{StaticResource Small}" TextWrapping="Wrap" Text="Saves your tweaks and Hype Tweaks settings online with your key, so a Windows reinstall gets everything back."/>
              <StackPanel Orientation="Horizontal" Margin="0,10,0,0"><Button x:Name="BtnCloudPut" Content="Back up now" Style="{StaticResource Btn}"/><Button x:Name="BtnCloudGet" Content="Restore" Style="{StaticResource Ghost}" Margin="0"/></StackPanel></StackPanel></Border>
          </UniformGrid>
          <TextBlock Text="CUSTOMIZE" Style="{StaticResource H2}"/>
          <UniformGrid Columns="2" Margin="-5,0">
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><StackPanel>
              <TextBlock Text="App size" FontWeight="SemiBold"/><TextBlock Text="Makes everything bigger or smaller. Applies right away." Style="{StaticResource Small}"/>
              <WrapPanel x:Name="ScaleRow" Margin="0,10,0,0"/></StackPanel></Border>
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <StackPanel Margin="0,0,12,0"><TextBlock Text="Effects and animations" FontWeight="SemiBold"/><TextBlock x:Name="TxtFx" Text="Page transitions and the red light behind the pages. Turn off for the fastest, plainest look." Style="{StaticResource Small}" TextWrapping="Wrap"/></StackPanel>
              <ToggleButton x:Name="SwFx" Grid.Column="1" Style="{StaticResource Switch}" VerticalAlignment="Center"/></Grid></Border>
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <StackPanel Margin="0,0,12,0"><TextBlock Text="Intro animation" FontWeight="SemiBold"/><TextBlock Text="The logo animation when Hype Tweaks opens. Click it to skip." Style="{StaticResource Small}" TextWrapping="Wrap"/></StackPanel>
              <ToggleButton x:Name="SwIntro" Grid.Column="1" Style="{StaticResource Switch}" VerticalAlignment="Center"/></Grid></Border>
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><StackPanel>
              <TextBlock Text="Sidebar position" FontWeight="SemiBold"/><TextBlock Text="Or drag the grip in the sidebar's corner to any edge." Style="{StaticResource Small}" TextWrapping="Wrap"/>
              <WrapPanel x:Name="DockRow" Margin="0,10,0,0"/></StackPanel></Border>
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><StackPanel>
              <TextBlock Text="Your own color" FontWeight="SemiBold"/><TextBlock Text="Any color as a hex code, like #00E5FF. Used after a restart of the app." Style="{StaticResource Small}"/>
              <StackPanel Orientation="Horizontal" Margin="0,10,0,0"><Border x:Name="HexPreview" Width="34" Height="34" CornerRadius="17" Background="#FF2E4A" Margin="0,0,10,0"/>
                <TextBox x:Name="TxtHex" Width="120" Margin="0,0,8,0" Text="#FF2E4A"/><Button x:Name="BtnHex" Content="Use color" Style="{StaticResource Btn}" Margin="0"/></StackPanel></StackPanel></Border>
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><StackPanel>
              <TextBlock Text="Game Hub tiles" FontWeight="SemiBold"/><TextBlock Text="How big your games show in the Game Hub." Style="{StaticResource Small}"/>
              <WrapPanel x:Name="TileRow" Margin="0,10,0,0"/></StackPanel></Border>
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <StackPanel Margin="0,0,12,0"><TextBlock Text="Start page" FontWeight="SemiBold"/><TextBlock x:Name="TxtStartPage" Style="{StaticResource Small}" TextWrapping="Wrap"/></StackPanel>
              <Button x:Name="BtnStartPageReset" Grid.Column="1" Content="Dashboard" Style="{StaticResource Ghost}" VerticalAlignment="Center" Margin="0"/></Grid></Border>
            <Border Style="{StaticResource Card}" Margin="5,0,5,10"><Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <StackPanel Margin="0,0,12,0"><TextBlock Text="Hidden pages" FontWeight="SemiBold"/><TextBlock x:Name="TxtHiddenPages" Style="{StaticResource Small}" TextWrapping="Wrap"/></StackPanel>
              <Button x:Name="BtnShowPages" Grid.Column="1" Content="Show all" Style="{StaticResource Ghost}" VerticalAlignment="Center" Margin="0"/></Grid></Border>
          </UniformGrid>

          <Grid><TextBlock Text="CONFIGS" Style="{StaticResource H2}"/>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,0,8">
              <Button x:Name="BtnCfgImport" Content="Import file" Style="{StaticResource Ghost}" Padding="12,6"/>
              <Button x:Name="BtnCfgSave" Content="Save current setup" Style="{StaticResource Btn}" Padding="12,6" Margin="0"/></StackPanel></Grid>
          <TextBlock Text="A config is a snapshot of which tweaks are on. Save one before experimenting, keep one per game, or share the file with a friend." Style="{StaticResource Small}" Margin="2,0,0,10"/>
          <StackPanel x:Name="CfgList"/>

          <TextBlock Text="DATA &amp; BACKUPS" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}"><StackPanel>
            <TextBlock x:Name="TxtDataInfo" Style="{StaticResource Small}" Margin="0,0,0,12"/>
            <WrapPanel>
              <Button x:Name="BtnOpenData" Content="Open data folder" Style="{StaticResource Ghost}" Margin="0,0,8,8"/>
              <Button x:Name="BtnUndoAll" Content="Undo every tweak" Style="{StaticResource Danger}" Margin="0,0,8,8"/>
              <Button x:Name="BtnResetApp" Content="Reset app settings" Style="{StaticResource Danger}" Margin="0,0,8,8"/>
            </WrapPanel>
          </StackPanel></Border>

          <TextBlock Text="ABOUT" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}"><Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <StackPanel><TextBlock x:Name="TxtAbout" FontWeight="SemiBold"/><TextBlock Text="Every change is backed up and can be undone. Made for gamers who want a faster, quieter Windows." Style="{StaticResource Small}"/></StackPanel>
            <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
              <Button x:Name="BtnGitHub" Content="GitHub" Style="{StaticResource Ghost}"/>
              <Button x:Name="BtnReport" Content="Report a problem" Style="{StaticResource Ghost}" Margin="0"/></StackPanel>
          </Grid></Border>
        </StackPanel>
      </ScrollViewer>

      <ScrollViewer x:Name="PageBoost" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Game Boost" Style="{StaticResource H1}"/>
          <TextBlock Text="Windows will always start these games with higher CPU priority, so background apps cannot steal their CPU time." Style="{StaticResource Sub}" Margin="0,4,0,18"/>
          <Border Style="{StaticResource Card}"><StackPanel>
            <TextBlock Text="Add a game" FontWeight="SemiBold"/>
            <TextBlock Style="{StaticResource Small}" Margin="0,4,0,10" Text="Pick the game's .exe (for example FortniteClient-Win64-Shipping.exe, cs2.exe, VALORANT-Win64-Shipping.exe). Some anti-cheat systems ignore priority changes; that is harmless."/>
            <Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <TextBox x:Name="TxtExe"/>
              <StackPanel Grid.Column="1" Orientation="Horizontal" Margin="8,0,0,0">
                <Button x:Name="BtnBrowse" Content="Browse..." Style="{StaticResource Ghost}"/>
                <Button x:Name="BtnBoostHigh" Content="Add: High" Style="{StaticResource Btn}"/>
                <Button x:Name="BtnBoostAbove" Content="Add: Above normal" Style="{StaticResource Ghost}" Margin="0"/>
              </StackPanel></Grid>
          </StackPanel></Border>
          <Grid><TextBlock Text="PRESETS" Style="{StaticResource H2}"/>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,0,8">
              <TextBlock Text="PRIORITY" Style="{StaticResource Label}" VerticalAlignment="Center" Margin="0,0,10,0"/>
              <Button x:Name="BtnPreHigh" Tag="3" Content="High" Style="{StaticResource Btn}" Padding="12,6"/>
              <Button x:Name="BtnPreAbove" Tag="6" Content="Above normal" Style="{StaticResource Ghost}" Padding="12,6"/>
              <Button x:Name="BtnPreAll" Content="Boost all" Style="{StaticResource Ghost}" Padding="12,6" Margin="0"/></StackPanel></Grid>
          <Border Style="{StaticResource Card}"><StackPanel>
            <TextBlock Style="{StaticResource Small}" TextWrapping="Wrap" Margin="0,0,0,10" Text="Click a game to boost it with the priority picked above; click again to remove it. Red = boosted. The game does not need to be installed yet."/>
            <WrapPanel x:Name="BoostPresets"/>
          </StackPanel></Border>
          <TextBlock Text="BOOSTED GAMES" Style="{StaticResource H2}"/>
          <StackPanel x:Name="BoostList"/>
        </StackPanel>
      </ScrollViewer>
    </Grid>

    <Border Grid.Row="2" Grid.Column="1" BorderBrush="#232327" BorderThickness="0,1,0,0">
      <TextBlock x:Name="TxtStatus" Margin="32,0" VerticalAlignment="Center" Foreground="#85858D" FontSize="12" Text="Ready." TextTrimming="CharacterEllipsis"/>
    </Border>

    <Grid x:Name="UpdOverlay" Grid.ColumnSpan="2" Grid.RowSpan="3" Visibility="Collapsed" Background="#C0000000">
      <Border x:Name="UpdCard" Width="470" HorizontalAlignment="Center" VerticalAlignment="Center" CornerRadius="22" BorderBrush="#FF2E4A" BorderThickness="1" Padding="32,28" RenderTransformOrigin="0.5,0.5" Opacity="0">
        <Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#1C0C10" Offset="0"/><GradientStop Color="#101012" Offset="0.55"/></LinearGradientBrush></Border.Background>
        <Border.RenderTransform><TransformGroup><ScaleTransform x:Name="UpdScale" ScaleX="0.8" ScaleY="0.8"/><TranslateTransform x:Name="UpdShift" Y="30"/></TransformGroup></Border.RenderTransform>
        
        <StackPanel>
          <Grid Width="104" Height="104" HorizontalAlignment="Center">
            <Ellipse Stroke="#FF2E4A" StrokeThickness="2.5" StrokeDashArray="3 4" RenderTransformOrigin="0.5,0.5" Opacity="0.8"><Ellipse.RenderTransform><RotateTransform x:Name="UpdRot"/></Ellipse.RenderTransform></Ellipse>
            <Border x:Name="UpdIcon" Width="74" Height="74" CornerRadius="37" Background="{StaticResource AccentBrush}" RenderTransformOrigin="0.5,0.5">
              <Border.RenderTransform><ScaleTransform x:Name="UpdIconSc" ScaleX="0" ScaleY="0"/></Border.RenderTransform>
              <TextBlock Text="&#xE896;" FontFamily="{StaticResource Icons}" FontSize="32" Foreground="White" HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
          </Grid>
          <TextBlock Text="UPDATE AVAILABLE" HorizontalAlignment="Center" Margin="0,18,0,0" FontSize="11.5" FontWeight="Bold" Foreground="#FF4A62"/>
          <TextBlock x:Name="UpdTitle" HorizontalAlignment="Center" FontSize="28" FontWeight="Bold" Foreground="White" Margin="0,4,0,0"/>
          <TextBlock x:Name="UpdFrom" HorizontalAlignment="Center" Style="{StaticResource Small}" Margin="0,2,0,0"/>
          <Border Background="#0A0A0B" BorderBrush="#232327" BorderThickness="1" CornerRadius="12" Padding="16,12" Margin="0,18,0,0">
            <StackPanel><TextBlock Text="WHAT'S NEW" Style="{StaticResource Label}" Margin="0,0,0,6"/>
              <ScrollViewer MaxHeight="150" VerticalScrollBarVisibility="Auto"><TextBlock x:Name="UpdNotes" Style="{StaticResource Small}" Foreground="#C9C9CF" LineHeight="19"/></ScrollViewer></StackPanel>
          </Border>
          <StackPanel x:Name="UpdProgBox" Visibility="Collapsed" Margin="0,18,0,0">
            <ProgressBar x:Name="UpdProg" Style="{StaticResource Bar}" Height="8"/>
            <TextBlock x:Name="UpdProgTxt" Style="{StaticResource Small}" HorizontalAlignment="Center" Margin="0,8,0,0"/>
          </StackPanel>
          <Button x:Name="BtnUpdNow" Style="{StaticResource BtnBig}" Margin="0,22,0,0">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE896;" FontFamily="{StaticResource Icons}" VerticalAlignment="Center" Margin="0,0,10,0"/><TextBlock x:Name="TxtUpdNow" Text="Update now"/></StackPanel></Button>
          <Button x:Name="BtnUpdLater" Content="Later" Style="{StaticResource Ghost}" Margin="0,10,0,0" Padding="16,10"/>
          <Button x:Name="BtnUpdManual" Content="Download it from GitHub instead" Style="{StaticResource Ghost}" Margin="0,10,0,0" Padding="16,10" Visibility="Collapsed"/>
        </StackPanel>
      </Border>
    </Grid>
    <Grid x:Name="Intro" Grid.ColumnSpan="2" Grid.RowSpan="3" Panel.ZIndex="1000" Background="#000000" Cursor="Hand">

      <Border x:Name="IntroGlow" Opacity="0" IsHitTestVisible="False"><Border.Background><RadialGradientBrush RadiusX="0.55" RadiusY="0.7"><GradientStop Color="#55FF1F3D" Offset="0"/><GradientStop Color="#18A3001B" Offset="0.45"/><GradientStop Color="#00000000" Offset="1"/></RadialGradientBrush></Border.Background></Border>

      <StackPanel x:Name="IntroBody" VerticalAlignment="Center" HorizontalAlignment="Center" RenderTransformOrigin="0.5,0.5">
        <StackPanel.RenderTransform><ScaleTransform/></StackPanel.RenderTransform>

        <Border x:Name="IntroLogo" Width="104" Height="104" CornerRadius="26" Background="#0E0E10" BorderBrush="#FF2E4A" BorderThickness="1.5" RenderTransformOrigin="0.5,0.5" Opacity="0" HorizontalAlignment="Center">

          <Border.RenderTransform><TransformGroup><ScaleTransform ScaleX="0.3" ScaleY="0.3"/><RotateTransform Angle="-25"/></TransformGroup></Border.RenderTransform>

          <Border.Effect><DropShadowEffect x:Name="IntroShadow" Color="#FF1F3D" BlurRadius="40" ShadowDepth="0" Opacity="0.95"/></Border.Effect>

          <Viewbox Margin='20'><Canvas Width='24' Height='24'><Rectangle Canvas.Left='1' Canvas.Top='8.6' Width='4.4' Height='11.4' RadiusX='1.2' RadiusY='1.2' Fill='White'/><Rectangle Canvas.Left='5' Canvas.Top='12.4' Width='5' Height='3.6' Fill='White'/><Rectangle Canvas.Left='9.6' Canvas.Top='8.6' Width='4.4' Height='11.4' RadiusX='1.2' RadiusY='1.2' Fill='White'/><Rectangle Canvas.Left='8.4' Canvas.Top='4' Width='14.6' Height='3.6' RadiusX='1.2' RadiusY='1.2' Fill='#FF2E4A'/><Rectangle Canvas.Left='15.6' Canvas.Top='4' Width='4.4' Height='16' RadiusX='1.2' RadiusY='1.2' Fill='#FF2E4A'/></Canvas></Viewbox></Border>

        <TextBlock x:Name="IntroName" FontSize="46" FontWeight="Black" Foreground="White" Margin="0,30,0,0" HorizontalAlignment="Center" Opacity="0">

          <TextBlock.RenderTransform><TranslateTransform Y="24"/></TextBlock.RenderTransform>

          <Run Text="HYPE"/><Run Text=" TWEAKS" Foreground="#FF2E4A"/>

          </TextBlock>

        <Border x:Name="IntroLine" Height="3" Width="300" Margin="0,18,0,0" CornerRadius="2" RenderTransformOrigin="0.5,0.5">

          <Border.RenderTransform><ScaleTransform ScaleX="0"/></Border.RenderTransform>

          <Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="1,0"><GradientStop Color="#00FF2E4A" Offset="0"/><GradientStop Color="#FF2E4A" Offset="0.5"/><GradientStop Color="#00FF2E4A" Offset="1"/></LinearGradientBrush></Border.Background></Border>

        <TextBlock x:Name="IntroTag" Text="OPTIMIZE  ·  PLAY  ·  WIN" Foreground="#9A9AA2" FontSize="13" FontWeight="SemiBold" HorizontalAlignment="Center" Margin="0,16,0,0" Opacity="0"/>

      </StackPanel>

      <TextBlock x:Name="IntroVer" Foreground="#55FFFFFF" FontSize="11" HorizontalAlignment="Center" VerticalAlignment="Bottom" Margin="0,0,0,22" Opacity="0"/>

    </Grid>
  </Grid>
</Window>
'@

# accent color, read before the window is built (settings load later)
$Accents = [ordered]@{ Red = $null
    Blue   = '2E7BFF', '4A8EFF', '1F6BFF', '0D1A3A', '10182A', '7AAEFF', '0040A3', '0036B0', '1E5AC8', '0A142A', 'C7DBFF'
    Purple = '9B4DFF', 'AC6BFF', '8A33FF', '220D3A', '1C1028', 'C29AFF', '4B00A3', '4A00B0', '7A2EC8', '170A2A', 'E2CCFF'
    Green  = '1FCB7A', '3DDC97', '12B86A', '0D3A22', '10261A', '7AE8B5', '00803E', '008A44', '18A060', '0A2A16', 'B5F2D4'
    Orange = 'FF7A1F', 'FF8F3D', 'FF6A0A', '3A200D', '2A1A10', 'FFB07A', 'A34100', 'B04600', 'C85E1E', '2A160A', 'FFD5B3'
    Pink   = 'FF3EA5', 'FF5CB5', 'FF1F95', '3A0D26', '2A101E', 'FF8ACB', 'A3005A', 'B00062', 'C81E80', '2A0A1C', 'FFC2E3'
    Cyan   = '1FC8E0', '4AD6EA', '0AB8D4', '0D303A', '10242A', '8AE6F2', '007A8C', '008494', '1EA0B4', '0A222A', 'B8F1F9' }
$AccentKeys = 'FF2E4A', 'FF4A62', 'FF1F3D', '3A0D14', '2A1015', 'FF7A8C', 'A3001B', 'B0001C', 'C81E3A', '2A0A10', 'FFB3BC'   # the red family (errors keep their own red)
$acc = try { "$((Get-Content (Join-Path $DataDir 'settings.json') -Raw -ErrorAction Stop | ConvertFrom-Json).Accent)" } catch { '' }
[HT.Theme]::Map.Clear()
# a custom color: the 11 shades of the red family, made from one hex color by mixing toward white (+) or black (-)
function Get-AccentFamily([string]$Hex) {
    if ($Hex -notmatch '^#?([0-9A-Fa-f]{6})$') { return $null }
    $c = [Convert]::ToInt32($Matches[1], 16); $rgb = @((($c -shr 16) -band 255), (($c -shr 8) -band 255), ($c -band 255))
    foreach ($t in 0, 0.15, -0.05, -0.77, -0.83, 0.35, -0.36, -0.31, -0.2, -0.84, 0.65) {
        -join ($rgb | ForEach-Object { $v = if ($t -ge 0) { $_ + (255 - $_) * $t } else { $_ * (1 + $t) }; ([int][math]::Round($v)).ToString('X2') })
    }
}
$fam = if ($acc -and $Accents[$acc]) { $Accents[$acc] } else { Get-AccentFamily $acc }
if ($fam) { for ($i = 0; $i -lt $AccentKeys.Count; $i++) { [HT.Theme]::Map[$AccentKeys[$i]] = $fam[$i] } }
$Xaml = [HT.Theme]::Apply($Xaml)
[xml]$xml = $Xaml
$Window = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xml))
$Window.Dispatcher.Add_UnhandledException({
    param($s, $e)
    $e.Handled = $true   # one failing button or timer must not close the app
    try { Set-Status "Something went wrong: $($e.Exception.Message)" $true } catch { }
})
# ---------------------------------------------------------------- popups: dark card that pops in (replaces the plain Windows boxes)
# Show-Dialog 'Title' 'Text' @('Revoke', 'Cancel') 'danger'  -> the button clicked ($null for Esc / X). First button is the main one.
# -InputText 'default' adds a text box; its text is in $DialogInput afterwards. Kinds: info, question, warn, danger, success.
function Show-Dialog([string]$Title, [string]$Text, [string[]]$Buttons = @('OK'), [string]$Kind = 'info', $InputText = $null, [switch]$Secret) {   # $InputText untyped: [string] would turn $null into '' and always show the input box
    $k = @{ info = 'E946', '#9A9AA2'; question = 'E9CE', '#7C9CFF'; warn = 'E7BA', '#FFB648'; danger = 'E74D', '#FF2E4A'; success = 'E73E', '#3DDC97' }[$Kind]
    if (-not $k) { $k = 'E946', '#9A9AA2' }
    $esc = { param($t) [Security.SecurityElement]::Escape(("$t" -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]')) }
    $btnXaml = for ($i = $Buttons.Count - 1; $i -ge 0; $i--) {
        $main = $i -eq 0; $bg = if ($main) { if ($Kind -eq 'danger') { '#E0223D' } else { '#FF2E4A' } } else { '#1C1C20' }
        "<Button x:Name='B$i' Content='$(& $esc $Buttons[$i])' Margin='8,0,0,0' Padding='18,9' Foreground='$(if ($main) { 'White' } else { '#DDE1EA' })' Cursor='Hand' FontWeight='SemiBold' Tag='$bg'>
          <Button.Template><ControlTemplate TargetType='Button'><Border x:Name='Bd' Background='$bg' CornerRadius='9' Padding='{TemplateBinding Padding}' BorderBrush='$(if ($main) { 'Transparent' } else { '#2E2E33' })' BorderThickness='1'><ContentPresenter HorizontalAlignment='Center'/></Border>
          <ControlTemplate.Triggers><Trigger Property='IsMouseOver' Value='True'><Setter TargetName='Bd' Property='Opacity' Value='0.88'/></Trigger>
          <Trigger Property='IsPressed' Value='True'><Setter TargetName='Bd' Property='Opacity' Value='0.8'/></Trigger></ControlTemplate.Triggers></ControlTemplate></Button.Template></Button>" }
    $box = if ($null -ne $InputText) { "<Border Background='#0B0B0D' BorderBrush='#2E2E33' BorderThickness='1' CornerRadius='9' Margin='0,16,0,0' Padding='10,0'>$(if ($Secret) { "<PasswordBox x:Name='Inp' Height='38' Background='Transparent' BorderThickness='0' Foreground='White' CaretBrush='White' VerticalContentAlignment='Center'/>" } else { "<TextBox x:Name='Inp' Height='38' Background='Transparent' BorderThickness='0' Foreground='White' CaretBrush='White' VerticalContentAlignment='Center' Text='$(& $esc $InputText)'/>" })</Border>" } else { '' }
    $x = @"
<Window xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml'
  WindowStyle='None' AllowsTransparency='True' Background='#99000000' ShowInTaskbar='False' ResizeMode='NoResize' FontFamily='Segoe UI Variable Text, Segoe UI' FontSize='13.5'>
 <Border x:Name='Card' Width='470' HorizontalAlignment='Center' VerticalAlignment='Center' Background='#121214' CornerRadius='16' BorderBrush='$($k[1])' BorderThickness='1' Padding='26,24' Opacity='0' RenderTransformOrigin='0.5,0.5'>
  <Border.RenderTransform><ScaleTransform x:Name='Sc' ScaleX='0.86' ScaleY='0.86'/></Border.RenderTransform>
  
  <StackPanel>
   <StackPanel Orientation='Horizontal'>
    <Border x:Name='Ico' Width='40' Height='40' CornerRadius='20' Background='#22$($k[1].Substring(1))' RenderTransformOrigin='0.5,0.5'><Border.RenderTransform><ScaleTransform x:Name='IcoSc' ScaleX='0' ScaleY='0'/></Border.RenderTransform>
     <TextBlock Text='&#x$($k[0]);' FontFamily='Segoe Fluent Icons, Segoe MDL2 Assets' FontSize='18' Foreground='$($k[1])' HorizontalAlignment='Center' VerticalAlignment='Center'/></Border>
    <TextBlock Text='$(& $esc $Title)' FontSize='18' FontWeight='SemiBold' Foreground='White' VerticalAlignment='Center' Margin='14,0,0,0' TextWrapping='Wrap' MaxWidth='360'/>
   </StackPanel>
   <TextBlock Text='$(& $esc $Text)' Foreground='#B4B4BC' TextWrapping='Wrap' Margin='0,14,0,0' LineHeight='20'/>
   $box
   <StackPanel Orientation='Horizontal' HorizontalAlignment='Right' Margin='0,22,0,0'>$($btnXaml -join '')</StackPanel>
  </StackPanel>
 </Border>
</Window>
"@
    $d = [HT.Theme]::Parse($x)
    $own = if ($Window -and $Window.IsVisible) { $Window }
    if ($own) { $d.Owner = $own; $d.WindowStartupLocation = 'Manual'; $d.Left = $own.Left; $d.Top = $own.Top; $d.Width = $own.ActualWidth; $d.Height = $own.ActualHeight }
    else { $d.WindowStartupLocation = 'CenterScreen'; $d.Width = 560; $d.SizeToContent = 'Height'; $d.Background = 'Transparent' }
    $script:DialogResultText = $null
    for ($i = 0; $i -lt $Buttons.Count; $i++) {
        $b = $d.FindName("B$i"); $b.Tag = $Buttons[$i]
        $b.Add_Click({ $script:DialogResultText = $this.Tag; $inp = $this.Tag; $w = [Windows.Window]::GetWindow($this); $box = $w.FindName('Inp')
            if ($box) { $script:DialogInput = if ($box -is [Windows.Controls.PasswordBox]) { $box.Password } else { $box.Text } }
            $w.Close() })
    }
    $d.Add_KeyDown({ if ($_.Key -eq 'Escape') { $this.Close() } elseif ($_.Key -eq 'Return') { $this.FindName('B0').RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Button]::ClickEvent))) } })
    $d.Add_MouseLeftButtonDown({ if ($_.OriginalSource -eq $this) { $this.Close() } })   # click outside the card = cancel
    $d.Add_Loaded({
        $card = $this.FindName('Card'); $ease = New-Object Windows.Media.Animation.BackEase -Property @{ EasingMode = 'EaseOut'; Amplitude = 0.45 }
        $grow = New-Object Windows.Media.Animation.DoubleAnimation 1, ([TimeSpan]::FromMilliseconds(320)); $grow.EasingFunction = $ease
        $this.FindName('Sc').BeginAnimation([Windows.Media.ScaleTransform]::ScaleXProperty, $grow); $this.FindName('Sc').BeginAnimation([Windows.Media.ScaleTransform]::ScaleYProperty, $grow)
        $card.BeginAnimation([Windows.UIElement]::OpacityProperty, (New-Object Windows.Media.Animation.DoubleAnimation 1, ([TimeSpan]::FromMilliseconds(180))))
        $pop = New-Object Windows.Media.Animation.DoubleAnimation 1, ([TimeSpan]::FromMilliseconds(520)); $pop.BeginTime = [TimeSpan]::FromMilliseconds(120)
        $pop.EasingFunction = New-Object Windows.Media.Animation.ElasticEase -Property @{ EasingMode = 'EaseOut'; Oscillations = 1; Springiness = 4 }
        $this.FindName('IcoSc').BeginAnimation([Windows.Media.ScaleTransform]::ScaleXProperty, $pop); $this.FindName('IcoSc').BeginAnimation([Windows.Media.ScaleTransform]::ScaleYProperty, $pop)
        $box = $this.FindName('Inp'); if ($box) { [void]$box.Focus() } else { [void]$this.FindName('B0').Focus() }
    })
    [void]$d.ShowDialog()
    $script:DialogResultText
}


# ---------------------------------------------------------------- app settings (Settings page switches)
$SettingsFile = Join-Path $DataDir 'settings.json'
$AppSettings = @{ AutoUpdate = $true; Restore = $true; Confirm = $false }
if (Test-Path $SettingsFile) { try { (Get-Content $SettingsFile -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $AppSettings[$_.Name] = $_.Value } } catch { } }
function Set-AppSetting([string]$Name, $Value) {
    $AppSettings[$Name] = $Value
    New-Item $DataDir -ItemType Directory -Force | Out-Null; $AppSettings | ConvertTo-Json | Set-Content $SettingsFile
}
function Get-RealCpu([string]$Name) {   # LARP Specs renames leak into Win32_Processor.Name; tips and estimates must use the real chip
    $o = if ($AppSettings.SpecOrig) { $AppSettings.SpecOrig.'Registry::HKEY_LOCAL_MACHINE\HARDWARE\DESCRIPTION\System\CentralProcessor|ProcessorNameString' }
    if ($o) { "$o".Trim() } else { $Name }
}

$ui = @{}
foreach ($node in $xml.SelectNodes('//*[@*[local-name()="Name"]]')) {
    $n = ($node.Attributes | Where-Object LocalName -eq 'Name' | Select-Object -First 1).Value
    $el = $Window.FindName($n)
    if ($el) { $ui[$n] = $el }
}

$TagColors = @{ Recommended = '#3A0D14', '#FF7A8C'; Active = '#FF2E4A', '#FFFFFF'; Advanced = '#3A2A12', '#FFB648'; Restart = '#232327', '#D6D6DC'; 'Sign out' = '#232327', '#D6D6DC'; 'Best for this PC' = '#123326', '#3DDC97'; Default = '#1E1E22', '#A0A0A8' }
# drops control characters XML forbids: some installers leave a hidden NUL at the end of their name (Roblox does)
function ConvertTo-XmlText($s) { [Security.SecurityElement]::Escape(("$s" -replace '[\x00-\x08\x0B\x0C\x0E-\x1F\uFFFE\uFFFF]').Trim()) }

function New-Card([string]$Title, [string]$Desc, [string[]]$Tags, $Control) {
    $tagXml = ($Tags | Where-Object { $_ } | ForEach-Object {
        $c = $TagColors[$_]; if (-not $c) { $c = $TagColors.Default }
        "<Border Background='$($c[0])' CornerRadius='6' Padding='7,1' Margin='8,0,0,0' VerticalAlignment='Center'><TextBlock Text='$(ConvertTo-XmlText $_)' FontSize='10.5' FontWeight='SemiBold' Foreground='$($c[1])'/></Border>"
    }) -join ''
    $x = @"
<Border xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml' CornerRadius='12' Padding='20,15' Margin='0,0,0,10' BorderThickness='1'>
 <Border.Style><Style TargetType='Border'><Setter Property='Background' Value='#111113'/><Setter Property='BorderBrush' Value='#1F1F23'/><Style.Triggers><Trigger Property='IsMouseOver' Value='True'><Setter Property='BorderBrush' Value='#34343A'/><Setter Property='Background' Value='#141416'/></Trigger></Style.Triggers></Style></Border.Style>
 <Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width='Auto'/></Grid.ColumnDefinitions>
  <Border x:Name='Strip' Grid.ColumnSpan='2' Width='3' CornerRadius='2' HorizontalAlignment='Left' Margin='-20,0,0,0' Background='#FF2E4A' Visibility='Hidden'/>
  <StackPanel Margin='0,0,20,0' VerticalAlignment='Center'>
   <WrapPanel><TextBlock Text='$(ConvertTo-XmlText $Title)' FontSize='14.5' FontWeight='SemiBold' Foreground='#F2F4F8'/>$tagXml</WrapPanel>
   <TextBlock Text='$(ConvertTo-XmlText $Desc)' TextWrapping='Wrap' Foreground='#9A9AA2' FontSize='12.5' Margin='0,5,0,0'/>
  </StackPanel>
  <ContentControl x:Name='Slot' Grid.Column='1' VerticalAlignment='Center' Focusable='False'/>
 </Grid></Border>
"@
    $card = [HT.Theme]::Parse($x)
    $card.FindName('Slot').Content = $Control
    $card.ContextMenu = New-Menu "$Title`r`n$Desc" ([ordered]@{ 'Copy text' = { Set-Clipboard $this.Tag; Set-Status 'Copied.' } })
    $card
}
# right-click menu: [ordered]@{ 'Header' = { click; $this.Tag is $Tag } }; a header starting with '-' adds a divider line
function New-Menu($Tag, $Items) {
    $m = New-Object Windows.Controls.ContextMenu; $m.Style = $Window.FindResource('Menu')
    foreach ($h in $Items.Keys) {
        if ($h -like '-*') { $sep = New-Object Windows.Controls.Separator; $sep.Style = $Window.FindResource([Windows.Controls.Separator]); [void]$m.Items.Add($sep); continue }
        $mi = New-Object Windows.Controls.MenuItem; $mi.Style = $Window.FindResource('MenuRow'); $mi.Header = $h; $mi.Tag = $Tag; $mi.Add_Click($Items[$h]); [void]$m.Items.Add($mi)
    }
    $m
}
function New-Switch($Tag, [bool]$On, [scriptblock]$OnClick) {
    $sw = New-Object Windows.Controls.Primitives.ToggleButton
    $sw.Style = $Window.FindResource('Switch'); $sw.IsChecked = $On; $sw.Tag = $Tag
    $sw.Add_Click($OnClick)
    $sw
}
function Set-Status([string]$Msg, [bool]$IsError = $false) {
    $ui.TxtStatus.Text = "$(Get-Date -Format 'HH:mm:ss')   $Msg"
    $ui.TxtStatus.Foreground = if ($IsError) { '#FF7A8F' } else { '#9A9AA2' }
}
function Set-Busy([bool]$On, [string]$Msg) {
    foreach ($b in 'BtnOptimize', 'BtnRestore', 'BtnPing', 'BtnDnsBench') { $ui[$b].IsEnabled = -not $On }
    if ($Msg) { Set-Status $Msg }
    $Window.Cursor = if ($On) { [Windows.Input.Cursors]::AppStarting } else { $null }
}
function Invoke-Bg([scriptblock]$Work, $Arg, [scriptblock]$Done) {
    $ps = [powershell]::Create().AddScript($Work.ToString())
    if ($null -ne $Arg) { [void]$ps.AddArgument($Arg) }
    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(150)
    $timer.Tag = @{ PS = $ps; H = $ps.BeginInvoke(); Done = $Done }
    $timer.Add_Tick({
        $s = $this.Tag
        if (-not $s.H.IsCompleted) { return }
        $this.Stop()
        $out = try { ($s.PS.EndInvoke($s.H) | Out-String).TrimEnd() } catch { "ERROR: $($_.Exception.Message)" }
        $s.PS.Dispose()
        & $s.Done $out
    })
    $timer.Start()
}

# ---------------------------------------------------------------- tweak cards
$Cards = New-Object System.Collections.ArrayList
# switch = state, Undo button = restore the backed-up original (shown only when a backup exists), red strip = active
function Update-Card($C, $Backup) {
    $on = Test-Tweak $C.T
    $C.Sw.IsChecked = $on
    $C.Strip.Visibility = if ($on) { 'Visible' } else { 'Hidden' }
    $C.Undo.Visibility = if ($Backup.ContainsKey($C.T.Id)) { 'Visible' } else { 'Collapsed' }
}
function Invoke-CardAction($C, [bool]$Apply) {
    $t = $C.T
    try {
        if ($Apply) { Invoke-Tweak $t; $msg = "Enabled: $($t.Title)" } else { Undo-Tweak $t; $msg = "Restored original setting: $($t.Title)" }
        if ($t.Restart) { $msg += "   ($($t.Restart) to take full effect)" }
        Set-Status $msg
    } catch { Set-Status "Failed: $($t.Title) - $($_.Exception.Message)" $true }
    Update-Card $C (Read-Backup)
    Update-Score
}
$OnTweakClick = { Invoke-CardAction $this.Tag ([bool]$this.IsChecked) }
$OnUndoClick  = { Invoke-CardAction $this.Tag $false }
$CardBackup = Read-Backup; $script:NicCache = @{}
foreach ($t in $Tweaks) {
    $tags = @($(if ($t.Rec) { 'Recommended' }), $(if ($t.Level -eq 'Advanced') { 'Advanced' }), $t.Restart)
    $entry = @{ T = $t }
    $entry.Sw = New-Switch $entry $false $OnTweakClick
    $undo = New-Object Windows.Controls.Button
    $undo.Style = $Window.FindResource('Ghost'); $undo.Padding = '10,5'; $undo.Margin = '0,0,14,0'; $undo.Tag = $entry
    $undo.ToolTip = 'Undo: put back the setting you had before Hype Tweaks changed it'
    $undo.Content = [HT.Theme]::Parse("<StackPanel xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Orientation='Horizontal'><TextBlock Text='&#xE7A7;' FontFamily='Segoe Fluent Icons, Segoe MDL2 Assets' FontSize='11' VerticalAlignment='Center' Margin='0,0,6,0'/><TextBlock Text='Undo' FontSize='12'/></StackPanel>")
    $undo.Add_Click($OnUndoClick)
    $entry.Undo = $undo
    $slot = New-Object Windows.Controls.StackPanel; $slot.Orientation = 'Horizontal'
    [void]$slot.Children.Add($undo); [void]$slot.Children.Add($entry.Sw)
    $entry.Card = New-Card $t.Title $t.Desc $tags $slot
    $entry.Strip = $entry.Card.FindName('Strip')
    $entry.Card.ContextMenu = New-Menu $entry ([ordered]@{ 'Turn on' = { Invoke-CardAction $this.Tag $true }; 'Undo (put my old setting back)' = { Invoke-CardAction $this.Tag $false }
        '-1' = $null; 'Copy name' = { Set-Clipboard $this.Tag.T.Title; Set-Status 'Copied.' } })
    Update-Card $entry $CardBackup
    [void]$ui["List$($t.Cat)"].Children.Add($entry.Card)
    [void]$Cards.Add($entry)
}
$script:NicCache = $null

# search: matching cards are moved into the results page, and put back in catalogue order when the box is cleared
function Update-Search([string]$Q) {
    $Q = $Q.Trim()
    $ui.TxtSearchHint.Visibility = if ($ui.TxtSearch.Text) { 'Collapsed' } else { 'Visible' }
    foreach ($cat in 'Perf', 'Display', 'Input', 'Mouse', 'Keys', 'Net', 'Tcp', 'Pad', 'Audio', 'Disk', 'Svc', 'Priv', 'Win', 'Fan') { $ui["List$cat"].Children.Clear() }
    $ui.SearchList.Children.Clear()
    foreach ($p in @($Pages.Values) + 'PageSys') { $ui[$p].Visibility = 'Collapsed' }
    if (-not $Q) {
        foreach ($c in $Cards) { [void]$ui["List$($c.T.Cat)"].Children.Add($c.Card) }
        $ui.PageSearch.Visibility = 'Collapsed'
        $nav = $Pages.Keys | Where-Object { $ui[$_].IsChecked } | Select-Object -First 1
        $ui[$Pages[$nav]].Visibility = 'Visible'
        return
    }
    $hits = 0
    foreach ($c in $Cards) {
        if ($c.T.Title -like "*$Q*" -or $c.T.Desc -like "*$Q*") { [void]$ui.SearchList.Children.Add($c.Card); $hits++ }
        else { [void]$ui["List$($c.T.Cat)"].Children.Add($c.Card) }
    }
    $pg = @($Pages.Keys | Where-Object { "$($ui[$_].Content)" -like "*$Q*" -or "$($PageWords[$_])" -like "*$Q*" } | Sort-Object { "$($ui[$_].Content)" })
    if ($pg) {
        $wp = New-Object Windows.Controls.WrapPanel; $wp.Margin = '0,0,0,10'
        foreach ($n in $pg) {
            $b = New-Object Windows.Controls.Button; $b.Content = "Open $($ui[$n].Content)"; $b.Tag = $n; $b.Style = $Window.FindResource('Ghost'); $b.Margin = '0,0,8,8'
            $b.Add_Click({ $n = $this.Tag; $ui.TxtSearch.Text = ''; $ui[$n].IsChecked = $true }); [void]$wp.Children.Add($b)
        }
        $ui.SearchList.Children.Insert(0, $wp)
    }
    $ui.TxtSearchCount.Text = "$hits tweak(s)$(if ($pg) { " and $($pg.Count) page(s)" }) match `"$Q`""
    $ui.PageSearch.Visibility = 'Visible'
}

# export / import: a list of tweak ids, so the same setup can be applied on another PC
function Export-Setup([string]$Path) {
    $ids = @($Cards | Where-Object { $_.Sw.IsChecked } | ForEach-Object { $_.T.Id })
    [ordered]@{ app = $AppName; format = 1; created = (Get-Date).ToString('s'); tweaks = $ids } | ConvertTo-Json | Set-Content $Path -Encoding UTF8
    $ids.Count
}
function Read-SetupFile([string]$Path) {
    $o = Get-Content $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    if ($o.app -ne $AppName -or -not $o.tweaks) { throw 'This is not a Hype Tweaks setup file.' }
    $known = @{}; foreach ($t in $Tweaks) { $known[$t.Id] = $t }
    @($o.tweaks | Where-Object { $_ -is [string] -and $known.ContainsKey($_) } | ForEach-Object { $known[$_] })   # unknown ids are ignored
}

# weekly auto-clean as a scheduled task; the script is embedded (EncodedCommand) so no writable file is ever run elevated
$AutoTask = 'Hype Tweaks Auto Clean'
function Get-AutoCleanScript($Opts) {
    $o = ($Opts.GetEnumerator() | ForEach-Object { "$($_.Key) = `$$([bool]$_.Value)" }) -join '; '
    "& { $($CleanWork.ToString()) } @{ $o } | Out-Null"
}
function Enable-AutoClean {
    $opts = Get-CleanOptions $false; $opts.Recycle = $false
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes((Get-AutoCleanScript $opts)))
    $a  = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -EncodedCommand $enc"
    $tr = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At '15:00'
    $pr = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Highest
    $st = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 1)
    Register-ScheduledTask -TaskName $AutoTask -Action $a -Trigger $tr -Principal $pr -Settings $st -Description 'Weekly cleanup set up by Hype Tweaks' -Force -ErrorAction Stop | Out-Null
}
function Show-AutoClean {
    $task = Get-ScheduledTask -TaskName $AutoTask -ErrorAction SilentlyContinue
    $ui.SwAutoClean.IsChecked = [bool]$task
    $base = 'Cleans the items ticked above every Sunday at 15:00, or at your next sign-in if the PC was off. The Recycle Bin is never emptied automatically.'
    if ($task) {
        $last = (Get-ScheduledTaskInfo -TaskName $AutoTask -ErrorAction SilentlyContinue).LastRunTime
        if ($last -and $last.Year -gt 2000) { $base += "  Last run: $($last.ToString('g'))." } else { $base += '  Not run yet.' }
    }
    $ui.TxtAutoClean.Text = $base
}

# benchmark: results are kept so the first run stays the "before" baseline
$BenchFile = Join-Path $DataDir 'bench.json'
$BenchWork = {
    param($Prog)   # synchronized hashtable; .Stage tells the UI which test is running
    $step = { param($n) if ($Prog) { $Prog.Stage = $n } }
    & $step 0; $lat = [HT.Native]::SleepLatency(300) | Sort-Object
    & $step 1; $cpu = (1..5 | ForEach-Object { [HT.Native]::CpuScore(300) } | Sort-Object)[2]   # median of 5
    & $step 2; $cpuN = [HT.Native]::CpuMulti(1500)
    & $step 3; $mem = [HT.Native]::MemBandwidth(1000); [GC]::Collect()
    & $step 4; $disk = [HT.Native]::DiskSpeed((Join-Path $env:TEMP "hypetweaks-disk-$PID.bin"), 256)
    & $step 5; $p = New-Object Net.NetworkInformation.Ping; $pings = @()
    for ($i = 0; $i -lt 20; $i++) { try { $r = $p.Send('1.1.1.1', 1000); if ($r.Status -eq 'Success') { $pings += [int]$r.RoundtripTime } } catch { }; Start-Sleep -Milliseconds 100 }
    $j = 0; for ($i = 1; $i -lt $pings.Count; $i++) { $j += [math]::Abs($pings[$i] - $pings[$i - 1]) }
    [pscustomobject]@{
        Date = (Get-Date).ToString('g')
        LatAvg = [math]::Round(($lat | Measure-Object -Average).Average, 3)
        LatP99 = [math]::Round($lat[[int]($lat.Count * 0.99) - 1], 3)
        Cpu = [math]::Round($cpu, 1)
        Ping = $(if ($pings) { [math]::Round(($pings | Measure-Object -Average).Average, 1) } else { $null })
        Jitter = $(if ($pings.Count -gt 1) { [math]::Round($j / ($pings.Count - 1), 1) } else { $null })
        CpuN = [math]::Round($cpuN)
        Mem = [math]::Round($mem, 1)
        DiskR = $(if ($disk[1] -gt 0) { [math]::Round($disk[1]) } else { $null })
        DiskW = $(if ($disk[0] -gt 0) { [math]::Round($disk[0]) } else { $null })
    } | ConvertTo-Json -Compress
    & $step 6
}
function Read-Bench { if (Test-Path $BenchFile) { @(Get-Content $BenchFile -Raw | ConvertFrom-Json | ForEach-Object { $_ }) } else { @() } }   # ForEach unrolls: PS 5.1 returns a JSON array as one object
function Format-Bench($Runs) {
    if (-not $Runs) { return 'No results yet. Click "Run benchmark" to record your baseline.' }
    $b = $Runs[0]; $l = $Runs[-1]
    $rows = @(
        @('Wake-up latency (avg)', 'LatAvg', 'ms', $false), @('Wake-up latency (worst 1%)', 'LatP99', 'ms', $false),
        @('CPU score (single core)', 'Cpu', '', $true), @('CPU score (all cores)', 'CpuN', '', $true), @('Memory speed', 'Mem', 'GB/s', $true),
        @('Disk read', 'DiskR', 'MB/s', $true), @('Disk write', 'DiskW', 'MB/s', $true),
        @('Ping to 1.1.1.1', 'Ping', 'ms', $false), @('Network jitter', 'Jitter', 'ms', $false))
    $out = @('{0,-28}{1,14}{2,14}{3,12}' -f '', 'Baseline', 'Latest', 'Change')
    $out += '{0,-28}{1,14}{2,14}' -f '', $b.Date.Split(' ')[0], $l.Date.Split(' ')[0]
    $out += '-' * 68
    foreach ($r in $rows) {
        $bv = $b.($r[1]); $lv = $l.($r[1]); $chg = ''
        if ($Runs.Count -gt 1 -and $bv -and $null -ne $lv) {
            $pct = 100 * ($lv - $bv) / $bv
            $better = if ($r[3]) { $pct -gt 0 } else { $pct -lt 0 }
            $chg = '{0:+0;-0;0}% {1}' -f $pct, $(if ([math]::Abs($pct) -lt 3) { '~' } elseif ($better) { 'better' } else { 'worse' })
        }
        $out += '{0,-28}{1,14}{2,14}{3,12}' -f $r[0], $(if ($null -ne $bv) { "$bv $($r[2])" } else { '-' }), $(if ($null -ne $lv) { "$lv $($r[2])" } else { '-' }), $chg
    }
    $out += ''
    $out += "$($Runs.Count) run(s) recorded. Changes under 3% are within normal run-to-run noise."
    $out -join "`r`n"
}

# Points per test: 1000 = a fast 2025-2026 gaming PC (Ref); capped at 1500. Sqrt softens the huge spread of disks and pings.
$BenchParts = @(
    @{ K = 'LatAvg'; L = 'Wake-up latency'; U = 'ms'; Up = $false; Ref = 1.1; D = 2; Tip = 'Turn on Timer resolution (Performance page) and the Hype Tweaks power plan.' }
    @{ K = 'Cpu'; L = 'Single core'; U = 'pts'; Up = $true; Ref = 80; D = 1; Tip = 'Use the Hype Tweaks power plan and check the CPU is not running hot (Fans page).' }
    @{ K = 'CpuN'; L = 'All cores'; U = 'pts'; Up = $true; Ref = 500; D = 0; Tip = 'Close background apps (Task Manager) and use the Hype Tweaks power plan.' }
    @{ K = 'Mem'; L = 'Memory'; U = 'GB/s'; Up = $true; Ref = 60; D = 1; Tip = 'Turn on XMP / EXPO in the BIOS so your RAM runs at its rated speed.' }
    @{ K = 'DiskR'; L = 'Disk read'; U = 'MB/s'; Up = $true; Ref = 5000; D = 0; Sqrt = $true; Tip = 'Keep games on an NVMe SSD and leave 15% of it free (Cleaner).' }
    @{ K = 'DiskW'; L = 'Disk write'; U = 'MB/s'; Up = $true; Ref = 4000; D = 0; Sqrt = $true; Tip = 'Keep games on an NVMe SSD and leave 15% of it free (Cleaner).' }
    @{ K = 'Ping'; L = 'Ping'; U = 'ms'; Up = $false; Ref = 15; D = 0; Sqrt = $true; Tip = 'Use a cable instead of Wi-Fi and try the Network tweaks.' }
    @{ K = 'Jitter'; L = 'Jitter'; U = 'ms'; Up = $false; Ref = 2; D = 1; Sqrt = $true; Tip = 'Use a cable instead of Wi-Fi and stop downloads while playing.' })
function Get-BenchPoints($Run, $P) {
    $v = $Run.($P.K); if ($null -eq $v -or ($P.Up -and $v -le 0)) { return $null }
    $x = if ($P.Up) { $v / $P.Ref } else { $P.Ref / [math]::Max([double]$v, $P.Ref / 2.25) }
    if ($P.Sqrt) { $x = [math]::Sqrt($x) }
    [int][math]::Min(1500, 1000 * $x)
}
function Get-BenchTotal($Run, $Keys) {   # average over the tests both runs have, so old runs (fewer tests) still compare fairly
    $pts = @($BenchParts | Where-Object { -not $Keys -or $_.K -in $Keys } | ForEach-Object { Get-BenchPoints $Run $_ } | Where-Object { $null -ne $_ })
    if ($pts) { [int]($pts | Measure-Object -Average).Average }
}
function Get-BenchGrade([int]$S) { if ($S -ge 950) { 'S' } elseif ($S -ge 800) { 'A' } elseif ($S -ge 600) { 'B' } elseif ($S -ge 400) { 'C' } else { 'D' } }
function Show-Bench($Runs, [switch]$Animate) {
    $ui.TxtBenchOut.Text = Format-Bench $Runs
    $ui.BenchTiles.Children.Clear()
    if (-not $Runs) { $ui.BenchResult.Visibility = 'Collapsed'; return }
    $b = $Runs[0]; $l = $Runs[-1]; $total = Get-BenchTotal $l
    $ui.BenchResult.Visibility = 'Visible'; $ui.TxtBenchScore.Text = "$total"; $ui.TxtGrade.Text = Get-BenchGrade $total
    $common = @($BenchParts | Where-Object { $null -ne (Get-BenchPoints $b $_) -and $null -ne (Get-BenchPoints $l $_) } | ForEach-Object { $_.K })
    $ui.TxtBenchCmp.Text = if ($Runs.Count -lt 2) { "Baseline saved ($($l.Date)). Tweak, restart, then race again to compare." } else {
        $bt = Get-BenchTotal $b $common; $lt = Get-BenchTotal $l $common; $d = $lt - $bt
        "$(if ($d -gt 0) { "+$d points" } elseif ($d -lt 0) { "$d points" } else { 'Same score' }) compared with your baseline ($($b.Date)). Ran $($Runs.Count) times." }
    $weak = $BenchParts | Where-Object { $null -ne (Get-BenchPoints $l $_) } | Sort-Object { Get-BenchPoints $l $_ } | Select-Object -First 1
    $ui.TxtBenchTip.Text = if ($weak -and (Get-BenchPoints $l $weak) -lt 800) { "Weakest spot: $($weak.L.ToLower()). $($weak.Tip)" } else { 'No weak spots. Nice machine.' }
    foreach ($p in $BenchParts) {
        $pts = Get-BenchPoints $l $p; if ($null -eq $pts) { continue }
        $v = [math]::Round([double]$l.($p.K), $p.D); $chg = ''; $chgColor = '#9A9AA2'
        $bp = Get-BenchPoints $b $p
        if ($Runs.Count -gt 1 -and $null -ne $bp -and $bp -gt 0) {
            $pct = 100 * ($pts - $bp) / $bp
            $chg = if ([math]::Abs($pct) -lt 3) { 'about the same' } else { '{0:+0;-0}% vs baseline' -f $pct }
            $chgColor = if ([math]::Abs($pct) -lt 3) { '#9A9AA2' } elseif ($pct -gt 0) { '#3DDC97' } else { '#FF4A62' }
        }
        $w = [math]::Round(100 * [math]::Min($pts, 1500) / 1500)
        $ui.BenchTiles.Children.Add([HT.Theme]::Parse(@"
<Grid Margin="6" xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation">
  <Border CornerRadius="16" Background="#2A2A2F" Margin="5,5,-5,-5"/>
  <Border CornerRadius="16" Background="#151517" BorderBrush="#3A3A40" BorderThickness="2.5" Padding="14,12"><StackPanel>
    <TextBlock Text="$(ConvertTo-XmlText $p.L.ToUpper())" Foreground="#9A9AA2" FontSize="11" FontWeight="Bold"/>
    <TextBlock FontFamily="Segoe UI Black" FontSize="22" Foreground="White"><Run Text="$v"/><Run Text=" $($p.U)" FontSize="12" Foreground="#9A9AA2"/></TextBlock>
    <Grid Height="10" Margin="0,8,0,4"><Grid.ColumnDefinitions><ColumnDefinition Width="$w*"/><ColumnDefinition Width="$(100 - $w)*"/></Grid.ColumnDefinitions>
      <Border Grid.ColumnSpan="2" CornerRadius="5" Background="#232327"/><Border CornerRadius="5" Background="#FF2E4A"/></Grid>
    <TextBlock Foreground="#C9C9CF" FontSize="11.5"><Run Text="$pts pts" FontWeight="Bold"/><Run Text="$(if ($chg) { "  $([char]0xB7)  " })"/><Run Text="$chg" Foreground="$chgColor"/></TextBlock>
  </StackPanel></Border>
</Grid>
"@)) | Out-Null
    }
    if ($Animate) {
        $e = New-Object Windows.Media.Animation.ElasticEase -Property @{ Oscillations = 2; Springiness = 3 }
        $a = New-Object Windows.Media.Animation.DoubleAnimation 0, 1, ([TimeSpan]::FromMilliseconds(900)); $a.EasingFunction = $e
        $ui.GradeSc.BeginAnimation([Windows.Media.ScaleTransform]::ScaleXProperty, $a); $ui.GradeSc.BeginAnimation([Windows.Media.ScaleTransform]::ScaleYProperty, $a)
    }
}
$BenchStages = 'latency', 'single-core speed', 'all cores', 'memory', 'disk', 'network'
$script:BenchProg = [hashtable]::Synchronized(@{ Stage = -1 }); $script:BenchShown = -1
function Set-BenchStage([int]$N) {
    if ($N -eq $script:BenchShown) { return }; $script:BenchShown = $N
    for ($i = 0; $i -lt 6; $i++) {
        $c = $ui["BStage$i"]
        $look = if ($N -lt 0) { '#151517', '#3A3A40', '#7A7A82' } elseif ($i -lt $N) { '#FF2E4A', '#FFFFFF', '#FFFFFF' } elseif ($i -eq $N) { '#26262A', '#FF2E4A', '#FF4A62' } else { '#151517', '#3A3A40', '#7A7A82' }
        $c.Background = $look[0]; $c.BorderBrush = $look[1]; $c.Child.Foreground = $look[2]
    }
    $x = if ($N -lt 0) { 0 } else { [math]::Max(0, $ui.BenchTrack.ActualWidth - 200) * $N / 6 }
    $a = New-Object Windows.Media.Animation.DoubleAnimation $x, ([TimeSpan]::FromMilliseconds($(if ($N -lt 0) { 1 } else { 800 })))
    $a.EasingFunction = New-Object Windows.Media.Animation.BackEase -Property @{ Amplitude = 0.4; EasingMode = 'EaseOut' }
    $ui.BenchCarX.BeginAnimation([Windows.Media.TranslateTransform]::XProperty, $a)
    if ($N -ge 0 -and $N -lt 6) { $ui.TxtBenchStage.Text = "Stage $($N + 1) of 6: testing $($BenchStages[$N])..." }
}
function Set-CarDriving([bool]$On) {
    $props = @(@($ui.WheelA, [Windows.Media.RotateTransform]::AngleProperty, 0, 360, 450, $false), @($ui.WheelB, [Windows.Media.RotateTransform]::AngleProperty, 0, 360, 450, $false),
               @($ui.BenchCarY, [Windows.Media.TranslateTransform]::YProperty, 0, -3, 140, $true), @($ui.BenchSpeed, [Windows.UIElement]::OpacityProperty, 0.2, 0.9, 200, $true))
    foreach ($p in $props) {
        if (-not $On) { $p[0].BeginAnimation($p[1], $null); continue }
        $a = New-Object Windows.Media.Animation.DoubleAnimation $p[2], $p[3], ([TimeSpan]::FromMilliseconds($p[4]))
        $a.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever; $a.AutoReverse = $p[5]
        $p[0].BeginAnimation($p[1], $a)
    }
}
$BenchTimer = New-Object Windows.Threading.DispatcherTimer; $BenchTimer.Interval = [TimeSpan]::FromMilliseconds(120)
$BenchTimer.Add_Tick({ Set-BenchStage $script:BenchProg.Stage })

function Get-PlanName { $m = [regex]::Match((powercfg /getactivescheme | Out-String), '\((.+)\)'); if ($m.Success) { $m.Groups[1].Value } else { 'Unknown' } }
function Update-Score {
    $on = @($Cards | Where-Object { $_.Sw.IsChecked }).Count
    $pct = [math]::Round(100 * $on / [math]::Max(1, $Cards.Count))
    $ui.TxtScore.Text = "$pct%"
    $ui.TxtScoreSub.Text = "$on of $($Cards.Count) optimizations active"
    Set-Ring $pct
}
# score ring: an arc from 12 o'clock, clockwise, on a 136 px circle (radius 62.5 to the stroke centre)
function Set-Ring([double]$Pct) {
    $p = [math]::Max(0, [math]::Min(99.99, $Pct))
    if ($p -le 0) { $ui.RingArc.Data = $null; return }
    $r = 62.5; $cx = 68; $cy = 68; $a = 2 * [math]::PI * $p / 100
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $x = ($cx + $r * [math]::Sin($a)).ToString($inv); $y = ($cy - $r * [math]::Cos($a)).ToString($inv)
    $large = if ($p -gt 50) { 1 } else { 0 }
    $ui.RingArc.Data = [Windows.Media.Geometry]::Parse("M $cx,$($cy - $r) A $r,$r 0 $large 1 $x,$y")   # string expansion is culture-invariant
}
function Update-AllSwitches {
    $b = Read-Backup
    foreach ($c in $Cards) { Update-Card $c $b }
    Update-Score
}
function Invoke-TweakSet($Set) {
    $ok = 0; $fail = @(); $restart = $false
    foreach ($t in $Set) {
        if (Test-Tweak $t) { continue }
        try { Invoke-Tweak $t; $ok++; if ($t.Restart) { $restart = $true } } catch { $fail += "$($t.Title): $($_.Exception.Message)" }
    }
    Update-AllSwitches
    $msg = "Applied $ok optimization(s)."
    if ($restart) { $msg += ' Restart your PC to finish applying them.' }
    if ($fail) {
        Set-Status "$msg $($fail.Count) failed." $true
        [void](Show-Dialog $AppName ($fail -join "`n`n") @('OK') 'warn')
    } else { Set-Status $msg }
}

# ---------------------------------------------------------------- game profiles: sets of catalogue tweaks (so each keeps its backup and Undo)
$TcpBase = 'tcpautotune', 'tcprss', 'tcpheur'
$DeskOnly = if ($IsLaptop) { @() } else { @('boostmode', 'throttle') }   # laptops: these only add heat, the CPU throttles anyway
$Profiles = [ordered]@{
    Competitive = @{ Title = 'Competitive FPS (lowest latency)'; Tag = 'Valorant, CS2, Fortnite, Apex, Overwatch, R6'
        Desc = 'Everything for the lowest, steadiest ping and input delay: Ethernet and Wi-Fi power saving, interrupt moderation, flow control and offloads off, Wi-Fi roaming off, TCP tuned, NVIDIA max performance + low latency + fast textures, Ultimate power plan, Game Mode, GPU scheduling and game priority on.'
        On = @('ethpower', 'ethintmod', 'ethflow', 'ethlso', 'wifiplan', 'wifipsave', 'wifiroam', 'wifiband', 'wifithrough', 'nagle', 'netthrottle', 'dosvc', 'nvpower', 'nvlatency', 'nvtexture',
               'gamemode', 'gamedvr', 'hags', 'mmcss', 'pcielink', 'powerplan', 'tcpts', 'tcpecn', 'tcprsc', 'tcpdnsneg') + $TcpBase + $DeskOnly }
    BattleRoyale = @{ Title = 'Battle royale & big maps'; Tag = 'Warzone, PUBG, Fortnite, Apex, The Finals'
        Desc = 'Steady FPS in big, busy maps plus low ping: CPU and GPU at full speed, games first in the scheduler, network power saving off and TCP tuned, but adapter offloads kept on so patches download at full speed.'
        On = @('ethpower', 'wifiplan', 'wifipsave', 'wifiband', 'netthrottle', 'dosvc', 'nvpower', 'nvlatency', 'gamemode', 'gamedvr', 'hags', 'mmcss', 'pcielink', 'powerplan', 'tcpts') + $TcpBase + $DeskOnly }
    Mmo = @{ Title = 'MMO & MOBA'; Tag = 'League, Dota 2, WoW, Lost Ark, Path of Exile'
        Desc = 'These games talk to the server over TCP, so this turns off Nagle batching and tunes TCP for instant small packets, removes network throttling, and keeps the GPU at full clocks.'
        On = @('nagle', 'netthrottle', 'dosvc', 'ethpower', 'wifiplan', 'wifipsave', 'wifiband', 'nvpower', 'gamemode', 'gamedvr', 'mmcss', 'tcpts', 'tcpecn', 'tcpdnsneg') + $TcpBase }
    Aaa = @{ Title = 'AAA single-player (max FPS)'; Tag = 'Cyberpunk, RDR2, Elden Ring, Wukong'
        Desc = 'Highest, smoothest frame rate for heavy games: Ultimate power plan, GPU scheduling, Game Mode, games first in the scheduler, NVIDIA max performance and fast textures, PCIe power saving off. Network left alone.'
        On = @('powerplan', 'gamemode', 'gamedvr', 'hags', 'mmcss', 'pcielink', 'nvpower', 'nvtexture') + $DeskOnly }
    Balanced = @{ Title = 'Balanced'; Tag = 'Most games'
        Desc = 'The safe wins with no downsides: network power saving off, 5 GHz Wi-Fi, no update uploads, TCP auto-tuning fixed, NVIDIA max performance + low latency, Game Mode on. Big downloads stay full speed.'
        On = @('ethpower', 'wifiplan', 'wifipsave', 'wifiband', 'netthrottle', 'dosvc', 'nvpower', 'nvlatency', 'gamemode', 'gamedvr') + $TcpBase }
    Laptop = @{ Title = 'Laptop gaming'; Tag = 'Plugged-in laptops'
        Desc = 'Good FPS without cooking the laptop: Game Mode, GPU scheduling, NVIDIA low latency, Wi-Fi power saving and roaming tuned. Skips the Ultimate power plan and boost tweaks that only add heat and fan noise.'
        On = @('gamemode', 'gamedvr', 'hags', 'mmcss', 'nvlatency', 'wifiplan', 'wifipsave', 'wifiband', 'netthrottle', 'dosvc') + $TcpBase }
    Streaming = @{ Title = 'Streaming & downloads'; Tag = 'OBS, Discord, big downloads'
        Desc = 'Steady connection with full upload and download speed: power saving off but offloads and interrupt moderation kept on (they help throughput), TCP auto-tuning fixed, NVIDIA max performance, Game DVR left alone so recording works.'
        On = @('ethpower', 'wifiplan', 'wifipsave', 'wifiband', 'dosvc', 'nvpower', 'gamemode') + $TcpBase }
}
$ProfileIds = @($Profiles.Values | ForEach-Object { $_.On } | Select-Object -Unique)
$ProfileFile = Join-Path $DataDir 'profile.txt'
function Test-Applicable($t) {   # skip what this PC has no hardware for, instead of reporting it as a failure
    if ($t.Nic) { return [bool]@(Get-NicMatches $t).Count }
    if ($t.Nv) { return $NvOk }
    $true
}
function Invoke-Profile([string]$Name) {
    $on = if ($Name -eq 'Default') { @() } else { $Profiles[$Name].On }
    $b = Read-Backup
    $off = @($Tweaks | Where-Object { $ProfileIds -contains $_.Id -and $on -notcontains $_.Id -and $b.ContainsKey($_.Id) })
    $set = @($Tweaks | Where-Object { $on -contains $_.Id } | Where-Object { Test-Applicable $_ })
    $label = if ($Name -eq 'Default') { 'Windows default' } else { $Profiles[$Name].Title }
    $q = "Switch to the $label profile?`n`n$($set.Count) setting(s) will be turned on and $($off.Count) put back to how they were." +
         "`n`nYour network connection drops for a few seconds while adapter settings change."
    if ((Show-Dialog $AppName $q @('Yes', 'No') 'question') -ne 'Yes') { return }
    $fail = @(); foreach ($t in $off) { try { Undo-Tweak $t } catch { $fail += "$($t.Title): $($_.Exception.Message)" } }
    Invoke-TweakSet $set
    if ($fail) { [void](Show-Dialog $AppName ($fail -join "`n`n") @('OK') 'warn') }
    New-Item $DataDir -ItemType Directory -Force | Out-Null; Set-Content $ProfileFile $Name
    Show-Profiles
}
function Show-Profiles {
    $cur = if (Test-Path $ProfileFile) { (Get-Content $ProfileFile -Raw).Trim() } else { 'Default' }
    $nics = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object Status -ne 'Not Present')
    $eth = @($nics | Where-Object NdisPhysicalMedium -eq 14 | ForEach-Object InterfaceDescription); $wifi = @($nics | Where-Object NdisPhysicalMedium -eq 9 | ForEach-Object InterfaceDescription)
    $ui.TxtProfHw.Text = "Ethernet: $(if ($eth) { $eth -join ', ' } else { 'none' })   |   Wi-Fi: $(if ($wifi) { $wifi -join ', ' } else { 'none' })   |   Graphics driver: $(if ($NvOk) { 'NVIDIA (driver settings available)' } else { 'not NVIDIA (driver settings skipped)' })"
    $ui.ProfileList.Children.Clear()
    foreach ($k in @($Profiles.Keys) + 'Default') {
        $p = if ($k -eq 'Default') { @{ Title = 'Windows default'; Tag = 'Undo profiles'; Desc = 'Puts back every setting a profile changed, exactly as it was before Hype Tweaks touched it.' } } else { $Profiles[$k] }
        $btn = New-Object Windows.Controls.Button
        $btn.Style = $Window.FindResource($(if ($k -eq $cur) { 'Ghost' } else { 'Btn' })); $btn.Margin = '0'; $btn.Tag = $k
        $btn.Content = if ($k -eq $cur) { 'Active' } else { 'Use this profile' }
        $btn.Add_Click({ Invoke-Profile $this.Tag })
        $tags = @($p.Tag); if ($k -eq $cur) { $tags += 'Active' }
        if ($k -eq $(if ($IsLaptop) { 'Laptop' } else { 'Competitive' })) { $tags += 'Best for this PC' }
        $card = New-Card $p.Title $p.Desc $tags $btn
        if ($k -eq $cur) { $card.FindName('Strip').Visibility = 'Visible' }
        [void]$ui.ProfileList.Children.Add($card)
    }
}

# ---------------------------------------------------------------- dashboard
function Add-InfoRow($Panel, $Label, $Value, [int]$LabelWidth = 92) {
    $x = "<Grid xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Margin='0,0,0,7'><Grid.ColumnDefinitions><ColumnDefinition Width='$LabelWidth'/><ColumnDefinition/></Grid.ColumnDefinitions>" +
         "<TextBlock Text='$(ConvertTo-XmlText $Label)' Foreground='#77777F' FontSize='12.5'/><TextBlock Grid.Column='1' Text='$(ConvertTo-XmlText $Value)' TextWrapping='Wrap' FontSize='12.5'/></Grid>"
    [void]$Panel.Children.Add([HT.Theme]::Parse($x))
}
function Add-HealthRow([bool]$Ok, $Title, $Detail, $Panel = $ui.HealthList) {
    $icon = if ($Ok) { '&#xE73E;' } else { '&#xE7BA;' }; $col = if ($Ok) { '#3DDC97' } else { '#FFB648' }
    $x = "<Grid xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Margin='0,6,0,0'><Grid.ColumnDefinitions><ColumnDefinition Width='26'/><ColumnDefinition/></Grid.ColumnDefinitions>" +
         "<TextBlock Text='$icon' FontFamily='Segoe Fluent Icons, Segoe MDL2 Assets' Foreground='$col' FontSize='13' Margin='0,2,0,0'/>" +
         "<StackPanel Grid.Column='1'><TextBlock Text='$(ConvertTo-XmlText $Title)' FontSize='12.5' FontWeight='SemiBold'/><TextBlock Text='$(ConvertTo-XmlText $Detail)' Foreground='#9A9AA2' FontSize='12' TextWrapping='Wrap'/></StackPanel></Grid>"
    [void]$Panel.Children.Add([HT.Theme]::Parse($x))
}
$CompInfo = New-Object Microsoft.VisualBasic.Devices.ComputerInfo
function Show-SystemInfo {
    $os  = Get-CimInstance Win32_OperatingSystem
    $cpu = Get-CimInstance Win32_Processor -Property Name, NumberOfCores, NumberOfLogicalProcessors | Select-Object -First 1
    $gpu = (Get-CimInstance Win32_VideoController | Where-Object { $_.Name -notmatch 'Virtual|Basic Display|Remote|Parsec|Mirage|Citrix' } | ForEach-Object Name) -join ', '
    $up  = (Get-Date) - $os.LastBootUpTime
    $ui.TxtCpuName.Text = Get-RealCpu $cpu.Name.Trim()
    $ui.SysInfo.Children.Clear()
    Add-InfoRow $ui.SysInfo 'Windows' "$($os.Caption -replace 'Microsoft ', '') (build $($os.BuildNumber))"
    Add-InfoRow $ui.SysInfo 'Processor' "$($cpu.Name.Trim())  |  $($cpu.NumberOfCores) cores / $($cpu.NumberOfLogicalProcessors) threads"
    Add-InfoRow $ui.SysInfo 'Graphics' $gpu
    Add-InfoRow $ui.SysInfo 'Memory' ('{0:N0} GB' -f ($CompInfo.TotalPhysicalMemory / 1GB))
    Add-InfoRow $ui.SysInfo 'Power plan' (Get-PlanName)
    Add-InfoRow $ui.SysInfo 'Uptime' ('{0}d {1}h {2}m' -f $up.Days, $up.Hours, $up.Minutes)
    if ($up.TotalDays -ge 7) { Set-Status "Your PC has been running for $($up.Days) days. A restart often clears up stutter and memory leaks." }

    $ui.HealthList.Children.Clear()
    $vc = Get-CimInstance Win32_VideoController | Where-Object CurrentRefreshRate | Select-Object -First 1
    if ($vc) {
        $hz = [int]$vc.CurrentRefreshRate
        Add-HealthRow ($hz -gt 60) "Display refresh rate: $hz Hz" $(if ($hz -gt 60) { 'Good.' } else { 'If your monitor supports 120/144/240 Hz, raise it in Display settings > Advanced display. This is the biggest smoothness upgrade.' })
    }
    $mem = @(Get-CimInstance Win32_PhysicalMemory)
    if ($mem) {
        $spd = ($mem | Measure-Object ConfiguredClockSpeed -Minimum).Minimum; $type = $mem[0].SMBIOSMemoryType
        $slow = ($type -eq 26 -and $spd -le 2666) -or ($type -eq 34 -and $spd -le 4800)
        Add-HealthRow (-not $slow) "RAM speed: $spd MT/s ($($mem.Count) stick(s))" $(if ($slow) { 'On a desktop, XMP/EXPO is probably off. Turn it on in the BIOS for free FPS.' } else { 'Good.' })
    }
    $up1 = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object Status -eq 'Up')
    if ($up1) {
        $wifi = -not ($up1 | Where-Object { $_.PhysicalMediaType -eq '802.3' })
        Add-HealthRow (-not $wifi) $(if ($wifi) { 'Connection: Wi-Fi' } else { 'Connection: Ethernet' }) $(if ($wifi) { 'A wired Ethernet cable gives lower ping and much less jitter than Wi-Fi.' } else { 'Good.' })
    }
    $d = Get-PSDrive ($env:SystemDrive.TrimEnd(':')) -ErrorAction SilentlyContinue
    if ($d) {
        $pctFree = [math]::Round(100 * $d.Free / ($d.Used + $d.Free))
        Add-HealthRow ($pctFree -ge 15) "System drive: $pctFree% free ($([math]::Round($d.Free / 1GB)) GB)" $(if ($pctFree -ge 15) { 'Good.' } else { 'Low free space slows Windows down. Use the Cleaner tab.' })
    }
    $plan = Get-PlanName; $fast = $plan -match 'Ultimate|High|Hype|Bitsum|Performance'
    Add-HealthRow ($fast -or $IsLaptop) "Power plan: $plan" $(if ($fast) { 'Good.' } elseif ($IsLaptop) { 'Fine for a laptop. Plug in while gaming.' } else { 'A desktop games best on High or Ultimate Performance (FPS & Performance page).' })
    $gm = Get-RegValue 'HKCU:\Software\Microsoft\GameBar' 'AutoGameModeEnabled'
    Add-HealthRow (-not $gm -or $gm.Value -ne 0) 'Game Mode' $(if ($gm -and $gm.Value -eq 0) { 'Off. Turn it on (FPS & Performance page): it stops Windows Update and background work during games.' } else { 'On.' })
    $dvr = Get-RegValue 'HKCU:\System\GameConfigStore' 'GameDVR_Enabled'
    Add-HealthRow (-not $dvr -or $dvr.Value -eq 0) 'Background recording (Game DVR)' $(if ($dvr -and $dvr.Value -ne 0) { 'On. It records your games in the background and costs FPS. Turn it off on the FPS & Performance page.' } else { 'Off.' })
    $hags = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' 'HwSchMode'
    Add-HealthRow ($hags -and $hags.Value -eq 2) 'Hardware-accelerated GPU scheduling' $(if ($hags -and $hags.Value -eq 2) { 'On.' } else { 'Off. Turning it on lowers latency on modern GPUs (FPS & Performance page, then restart).' })
    $hvci = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity' 'Enabled'
    if ($hvci -and $hvci.Value -eq 1) { Add-HealthRow $false 'Memory integrity: on' 'Safer, but can cost a few % FPS in some games. Your choice: Windows Security > Device security > Core isolation.' }
    if ([Environment]::OSVersion.Version.Build -lt 22000) { Add-HealthRow $false 'Windows 10' 'Windows 10 no longer gets free security updates. Windows 11 also schedules games better on new CPUs.' }
    $reboot = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
    if ($reboot) { Add-HealthRow $false 'Restart pending' 'Updates are waiting for a restart. Restart before gaming so they do not install mid-game.' }
    Add-HealthRow ($up.TotalDays -lt 7) "Uptime: $([int]$up.TotalDays) day(s)" $(if ($up.TotalDays -lt 7) { 'Good.' } else { 'Restart once a week: it clears memory leaks and stutter.' })
    $starts = @(Get-StartupItems | Where-Object Enabled).Count
    Add-HealthRow ($starts -le 8) "Startup apps: $starts" $(if ($starts -le 8) { 'Good.' } else { 'Many apps start with Windows and run in the background. Turn off the ones you do not need (Startup Apps).' })
    if ($IsLaptop) {
        $bat = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($bat) { Add-HealthRow ($bat.BatteryStatus -ne 1) "Battery: $($bat.EstimatedChargeRemaining)%" $(if ($bat.BatteryStatus -eq 1) { 'On battery: the CPU and GPU slow down. Plug in for full performance.' } else { 'Plugged in.' }) }
    }
    Update-HealthSum
    Invoke-Bg {   # disk health is slow to read, so it comes in a moment later
        $sys = (Get-Partition -DriveLetter $env:SystemDrive[0] -ErrorAction SilentlyContinue | Get-Disk -ErrorAction SilentlyContinue).Number
        @(Get-PhysicalDisk -ErrorAction SilentlyContinue | ForEach-Object { [pscustomobject]@{ Name = $_.FriendlyName; Health = "$($_.HealthStatus)"; Media = "$($_.MediaType)"; Sys = ("$($_.DeviceId)" -eq "$sys") } }) | ConvertTo-Json -Compress
    } $null {
        param($out)
        $disks = @(try { $out | ConvertFrom-Json } catch { }) | Where-Object { $_ }
        foreach ($d in $disks) { if ($d.Health -and $d.Health -ne 'Healthy') { Add-HealthRow $false "Drive problem: $($d.Name)" "Windows reports this drive as $($d.Health). Back up your files." } }
        $sd = $disks | Where-Object Sys | Select-Object -First 1
        if ($sd) { Add-HealthRow ($sd.Media -ne 'HDD') "Windows drive: $(if ($sd.Media -eq 'HDD') { 'hard disk' } elseif ($sd.Media -eq 'SSD') { 'SSD' } else { $sd.Name })" $(if ($sd.Media -eq 'HDD') { 'Windows on a spinning hard disk makes everything slow. An SSD is the best upgrade you can buy.' } else { 'Good.' }) }
        Update-HealthSum
    }
}
function Update-HealthSum($Panel = $ui.HealthList, $Out = $ui.TxtHealthSum) {
    $rows = @($Panel.Children); $ok = @($rows | Where-Object { $_.Children[0].Text -eq [string][char]0xE73E }).Count
    $Out.Text = "$ok of $($rows.Count) good"
}

$CpuCounter = $null
foreach ($c in @(@('Processor Information', '% Processor Utility'), @('Processor', '% Processor Time'))) {
    try { $CpuCounter = New-Object Diagnostics.PerformanceCounter($c[0], $c[1], '_Total'); [void]$CpuCounter.NextValue(); break } catch { $CpuCounter = $null }
}
# ---------------------------------------------------------------- monitor tiles (2-minute graphs)
$Deg = "$([char]0xB0)C"
$CpuInfo = Get-CimInstance Win32_Processor -Property Name, MaxClockSpeed | Select-Object -First 1   # named fields: the full object takes ~1 s
$CpuName = Get-RealCpu "$($CpuInfo.Name)".Trim()
$GpuName = (Get-CimInstance Win32_VideoController | Where-Object { $_.Name -notmatch 'Virtual|Basic Display|Remote|Parsec|Mirage|Citrix' } | Sort-Object AdapterRAM -Descending | Select-Object -First 1).Name
$VramTotal = (Get-ItemProperty 'HKLM:\SYSTEM\ControlSet001\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\0*' -Name 'HardwareInformation.qwMemorySize' -ErrorAction SilentlyContinue |
              ForEach-Object { [double]$_.'HardwareInformation.qwMemorySize' } | Measure-Object -Maximum).Maximum
$Mon = [ordered]@{}
function New-MonTile($Key, $Label) {
    $x = @"
<Border xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml' Background='#111113' CornerRadius='12' Padding='18,14,18,12' Margin='0,0,10,10' BorderBrush='#232327' BorderThickness='1'>
 <StackPanel>
  <Grid><Grid.ColumnDefinitions><ColumnDefinition Width='Auto'/><ColumnDefinition/></Grid.ColumnDefinitions>
        <TextBlock Text='$Label' FontSize='11.5' FontWeight='SemiBold' Foreground='#77777F'/>
        <TextBlock x:Name='Sub' Grid.Column='1' Margin='12,0,0,0' TextAlignment='Right' FontSize='11.5' Foreground='#5E5E66' TextTrimming='CharacterEllipsis'/></Grid>
  <TextBlock x:Name='Val' Text='--' FontSize='26' FontWeight='Bold' Foreground='White' Margin='0,2,0,6'/>
  <Grid x:Name='Chart' Height='64' ClipToBounds='True'>
   <Border BorderBrush='#1E1E22' BorderThickness='0,0,0,1' VerticalAlignment='Center'/>
   <Polygon x:Name='Area'><Polygon.Fill><LinearGradientBrush StartPoint='0,0' EndPoint='0,1'><GradientStop Color='#70FF2E4A' Offset='0'/><GradientStop Color='#00FF2E4A' Offset='1'/></LinearGradientBrush></Polygon.Fill></Polygon>
   <Polyline x:Name='Line' Stroke='#FF2E4A' StrokeThickness='1.8' StrokeLineJoin='Round'/>
  </Grid>
 </StackPanel></Border>
"@
    $b = [HT.Theme]::Parse($x)
    $Mon[$Key] = @{ Val = $b.FindName('Val'); Sub = $b.FindName('Sub'); Line = $b.FindName('Line'); Area = $b.FindName('Area'); Chart = $b.FindName('Chart')
                    Hist = New-Object System.Collections.Generic.List[double] }
    [void]$ui.MonGrid.Children.Add($b)
}
New-MonTile 'Cpu' 'CPU USAGE'; New-MonTile 'Gpu' 'GPU USAGE'; New-MonTile 'Ram' 'MEMORY'
New-MonTile 'CpuTemp' 'CPU TEMPERATURE'; New-MonTile 'GpuTemp' 'GPU TEMPERATURE'; New-MonTile 'Vram' 'VIDEO MEMORY'
New-MonTile 'Clock' 'CPU CLOCK'; New-MonTile 'Disk' 'DISK ACTIVITY'; New-MonTile 'Net' 'NETWORK'
New-MonTile 'PingG' 'PING (1.1.1.1)'; New-MonTile 'Commit' 'COMMITTED MEMORY'; New-MonTile 'Procs' 'PROCESSES'
function New-Counter($Cat, $Name, $Inst) { try { $c = New-Object Diagnostics.PerformanceCounter($Cat, $Name, $Inst); [void]$c.NextValue(); $c } catch { $null } }   # null on PCs without it
$PcPerf = New-Counter 'Processor Information' '% Processor Performance' '_Total'
$PcIdle = New-Counter 'PhysicalDisk' '% Idle Time' '_Total'; $PcRd = New-Counter 'PhysicalDisk' 'Disk Read Bytes/sec' '_Total'; $PcWr = New-Counter 'PhysicalDisk' 'Disk Write Bytes/sec' '_Total'
$PcCommit = New-Counter 'Memory' '% Committed Bytes In Use' ''
$BaseMhz = [double]$CpuInfo.MaxClockSpeed
$script:NetLast = $null; $script:NetPeak = 1e6
function Update-MonExtra {
    if ($PcPerf) { $p = $PcPerf.NextValue(); Push-Mon 'Clock' ($p / 1.5) ('{0:N2} GHz' -f ($BaseMhz * $p / 100000)) "$([math]::Round($p))% of base $('{0:N1}' -f ($BaseMhz / 1000)) GHz" } else { Push-Mon 'Clock' $null 'n/a' '' }
    if ($PcIdle) {
        $busy = [math]::Max(0.0, 100 - $PcIdle.NextValue())
        Push-Mon 'Disk' $busy ('{0:N0}%' -f $busy) ('read {0:N1}  write {1:N1} MB/s' -f ($PcRd.NextValue() / 1MB), ($PcWr.NextValue() / 1MB))
    } else { Push-Mon 'Disk' $null 'n/a' '' }
    $rx = 0; $tx = 0
    foreach ($n in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($n.OperationalStatus -ne 'Up' -or $n.NetworkInterfaceType -in 'Loopback', 'Tunnel') { continue }
        try { $st = $n.GetIPStatistics(); $rx += $st.BytesReceived; $tx += $st.BytesSent } catch { }
    }
    $now = [Diagnostics.Stopwatch]::GetTimestamp()
    if ($script:NetLast) {
        $sec = ($now - $script:NetLast[0]) / [Diagnostics.Stopwatch]::Frequency
        $down = [math]::Max(0.0, ($rx - $script:NetLast[1]) * 8 / $sec); $upl = [math]::Max(0.0, ($tx - $script:NetLast[2]) * 8 / $sec)
        $script:NetPeak = [math]::Max($script:NetPeak * 0.995, [math]::Max($down, $upl))   # graph scales to the recent peak
        Push-Mon 'Net' (100 * $down / $script:NetPeak) ('{0:N1} Mbps' -f ($down / 1e6)) ("down  $([char]0xB7)  up {0:N1} Mbps" -f ($upl / 1e6))
    }
    $script:NetLast = @($now, $rx, $tx)
    if ($PingHist.Count) { $last = $PingHist[$PingHist.Count - 1]; Push-Mon 'PingG' ([math]::Min(100, $last / 1.5)) "$last ms" ('avg {0:N0} ms over the last {1} pings' -f ($PingHist | Measure-Object -Average).Average, $PingHist.Count) }
    if ($PcCommit) { $c = $PcCommit.NextValue(); Push-Mon 'Commit' $c ('{0:N0}%' -f $c) 'RAM + page file promised to apps' } else { Push-Mon 'Commit' $null 'n/a' '' }
    if ($ui.PageMon.Visibility -eq 'Visible') {
        $ps = [Diagnostics.Process]::GetProcesses(); $th = 0; foreach ($x in $ps) { $th += $x.Threads.Count; $x.Dispose() }
        Push-Mon 'Procs' ([math]::Min(100, $ps.Count / 4)) "$($ps.Count)" "$th threads"
    }
}
# $Value is 0-100 for the graph (null = no reading); graphs only redraw while the Monitor page is visible
function Push-Mon($Key, $Value, [string]$Text, [string]$Sub) {
    $m = $Mon[$Key]; $m.Val.Text = $Text; $m.Sub.Text = $Sub
    if ($null -eq $Value) { return }
    $m.Hist.Add([math]::Min(100, [math]::Max(0, [double]$Value))); if ($m.Hist.Count -gt 80) { $m.Hist.RemoveAt(0) }   # 80 x 1.5 s = 2 min
    if ($ui.PageMon.Visibility -ne 'Visible') { return }
    $w = $m.Chart.ActualWidth; $h = $m.Chart.ActualHeight
    if ($w -le 0) { return }
    $step = $w / 79; $n = $m.Hist.Count; $x0 = $w - ($n - 1) * $step
    $pts = New-Object Windows.Media.PointCollection
    for ($i = 0; $i -lt $n; $i++) { $pts.Add((New-Object Windows.Point(($x0 + $i * $step), ($h - 2 - ($h - 4) * $m.Hist[$i] / 100)))) }
    $m.Line.Points = $pts
    $area = $pts.Clone()
    $area.Add((New-Object Windows.Point($w, $h))); $area.Add((New-Object Windows.Point($x0, $h)))
    $m.Area.Points = $area
}
function Update-Sensors([double]$Cpu, [double]$RamPct, [string]$RamText) {
    $g = $Sensors.Gpu; $gt = $Sensors.GpuTemp; $ct = $Sensors.CpuTemp; $vr = $Sensors.Vram
    $ui.TxtGpu.Text = if ($null -ne $g) { '{0:N0}%' -f $g } else { 'n/a' }
    $ui.BarGpu.Value = if ($null -ne $g) { $g } else { 0 }
    $ui.TxtGpuSub.Text = "$GpuName" + $(if ($null -ne $gt) { "  |  {0:N0}$Deg" -f $gt } else { '' })
    Push-Mon 'Cpu' $Cpu ('{0:N0}%' -f $Cpu) $ui.TxtCpuName.Text
    Push-Mon 'Gpu' $g $(if ($null -ne $g) { '{0:N0}%' -f $g } else { 'n/a' }) "$GpuName"
    Push-Mon 'Ram' $RamPct ('{0:N0}%' -f $RamPct) $RamText
    if ($null -ne $ct) { Push-Mon 'CpuTemp' $ct ("{0:N0}$Deg" -f $ct) 'ACPI thermal zone' }
    else { Push-Mon 'CpuTemp' $null 'n/a' 'Windows exposes no CPU sensor here' }
    if ($null -ne $gt) { Push-Mon 'GpuTemp' $gt ("{0:N0}$Deg" -f $gt) 'NVIDIA sensor' }
    else { Push-Mon 'GpuTemp' $null 'n/a' 'Available on NVIDIA GPUs' }
    if ($vr) {
        $pct = if ($VramTotal) { 100 * $vr / $VramTotal } else { $null }
        Push-Mon 'Vram' $pct ('{0:N1} GB' -f ($vr / 1GB)) $(if ($VramTotal) { 'of {0:N0} GB dedicated' -f ($VramTotal / 1GB) } else { 'dedicated in use' })
    } else { Push-Mon 'Vram' $null 'n/a' '' }
    $ui.TxtFanCpuT.Text = if ($null -ne $ct) { "{0:N0}$Deg" -f $ct } else { 'n/a' }; $ui.TxtFanGpuT.Text = if ($null -ne $gt) { "{0:N0}$Deg" -f $gt } else { 'n/a' }
    $ui.TxtFanGpu.Text = if ($null -ne $Sensors.GpuFan) { "$($Sensors.GpuFan)%" } else { 'n/a' }
    $ui.TxtFanGpuSub.Text = if ($null -eq $Sensors.GpuFan) { 'shown for NVIDIA GPUs' } elseif ($Sensors.GpuFan -eq 0) { 'stopped: the GPU is cool enough' } else { 'speed set by the GPU driver' }
}

# ---------------------------------------------------------------- drivers & updates
function Start-UpdateCheck {
    $ui.BtnCheckUpd.IsEnabled = $false; $ui.UpdList.Children.Clear()
    $ui.TxtUpdState.Text = 'Checking drivers and Windows Update... this can take up to a minute.'
    Invoke-Bg $UpdateWork $null {
        param($out)
        $ui.BtnCheckUpd.IsEnabled = $true
        try { $r = $out | ConvertFrom-Json -ErrorAction Stop } catch { $ui.TxtUpdState.Text = "Check failed: $out"; return }
        $ui.TxtUpdState.Text = "Last checked at $(Get-Date -Format t)."
        $L = $ui.UpdList
        foreach ($g in @($r.Gpus)) {
            $ok = $null -ne $g.Age -and $g.Age -lt 180
            Add-HealthRow $ok "$($g.Name): driver $($g.Version)" $(if ($null -eq $g.Age) { 'Driver date unknown.' } elseif ($ok) { "Released $($g.Age) days ago. Fine." } else { "Released $($g.Age) days ago. Update it for game fixes and performance (button below)." }) $L
        }
        if ($r.PendingError) { Add-HealthRow $false 'Windows Update: could not check' $r.PendingError $L }
        elseif (@($r.Pending).Count) { Add-HealthRow $false "Windows Update: $(@($r.Pending).Count) update(s) available" ((@($r.Pending) | Select-Object -First 4) -join ';  ') $L }
        else { Add-HealthRow $true 'Windows Update: up to date' 'No updates waiting.' $L }
        if ($r.RebootPending) { Add-HealthRow $false 'Restart pending' 'Updates are waiting for a restart to finish installing.' $L }
        if ($null -ne $r.LastUpdateDays) {
            Add-HealthRow ($r.LastUpdateDays -le 60) "Last update installed $($r.LastUpdateDays) day(s) ago" $(if ($r.LastUpdateDays -le 60) { 'Good.' } else { 'Windows has not installed updates in a while.' }) $L
        }
        $bad = @($r.BadDevices | Where-Object { $_ })
        Add-HealthRow (-not $bad) $(if ($bad) { "$($bad.Count) device(s) have driver problems" } else { 'All devices are working' }) $(if ($bad) { ($bad | Select-Object -First 5) -join ';  ' } else { 'No missing or broken drivers in Device Manager.' }) $L
    }
}
function Show-RestoreResult([string]$Out) {
    if ($Out -like 'OK|*') {
        $script:LastRestore = Get-Date
        $ui.TxtSafety.Text = "Safety: restore point created $($Out.Substring(3))"; $ui.TxtSafety.Foreground = '#D0D0D6'
    } elseif ($Out -like 'RECENT|*') {
        $ui.TxtSafety.Text = "Safety: restore point from $($Out.Substring(7)) is ready"; $ui.TxtSafety.Foreground = '#D0D0D6'
    } else {
        $ui.TxtSafety.Text = 'Safety: could not create a restore point (System Protection may be off). Tweak backups and Undo still work.'
        $ui.TxtSafety.Foreground = '#FFB648'; $ui.IcoSafety.Foreground = '#FFB648'
    }
}

$Pinger = New-Object Net.NetworkInformation.Ping
$PingTask = $null
$PingHist = New-Object System.Collections.Generic.List[int]
$LiveTimer = New-Object Windows.Threading.DispatcherTimer
$LiveTimer.Interval = [TimeSpan]::FromMilliseconds(1500)
$LiveTimer.Add_Tick({
    $why = Get-LicenseProblem   # ran out, revoked or moved to another PC while the app was open
    if ($why) {
        $LiveTimer.Stop()
        if (Request-License $why) { $LiveTimer.Start() } else { $Window.Close() }
        return
    }
    if ($ui.PageSettings.IsVisible) { Show-License }
    try {
        $cpu = if ($CpuCounter) { [math]::Min(100, $CpuCounter.NextValue()) } else { (Get-CimInstance Win32_Processor | Measure-Object LoadPercentage -Average).Average }
        $ui.TxtCpu.Text = '{0:N0}%' -f $cpu; $ui.BarCpu.Value = $cpu
        $tot = $CompInfo.TotalPhysicalMemory; $used = $tot - $CompInfo.AvailablePhysicalMemory
        $ui.TxtRam.Text = '{0:N0}%' -f (100 * $used / $tot); $ui.BarRam.Value = 100 * $used / $tot
        $ui.TxtRamSub.Text = '{0:N1} GB of {1:N0} GB in use' -f ($used / 1GB), ($tot / 1GB)
        Update-Sensors $cpu (100 * $used / $tot) $ui.TxtRamSub.Text
        Update-MonExtra
        Test-Alerts

        if ($script:PingTask -and $script:PingTask.IsCompleted) {
            if (-not $script:PingTask.IsFaulted -and $script:PingTask.Result.Status -eq 'Success') {
                $ms = [int]$script:PingTask.Result.RoundtripTime
                $PingHist.Add($ms); if ($PingHist.Count -gt 20) { $PingHist.RemoveAt(0) }
                if ($script:GameNow -and -not $script:GameNow.Pending) { $script:GameNow.Pings.Add($ms) }
                $j = 0; for ($i = 1; $i -lt $PingHist.Count; $i++) { $j += [math]::Abs($PingHist[$i] - $PingHist[$i - 1]) }
                if ($PingHist.Count -gt 1) { $j /= ($PingHist.Count - 1) }
                $ui.TxtPing.Text = "$ms ms"; $ui.BarPing.Value = [math]::Min(150, $ms)
                $ui.TxtPingSub.Text = 'jitter {0:N1} ms  |  avg {1:N0} ms' -f $j, ($PingHist | Measure-Object -Average).Average
            } else { $ui.TxtPing.Text = 'Timeout'; $ui.TxtPingSub.Text = 'No reply - check your connection'; if ($script:GameNow -and -not $script:GameNow.Pending) { $script:GameNow.Lost++ } }
            $script:PingTask = $null
        }
        if (-not $script:PingTask) { $script:PingTask = $Pinger.SendPingAsync('1.1.1.1', 1000) }
    } catch { }
})

# ---------------------------------------------------------------- startup + boost pages
function Show-Startup {
    $ui.StartupList.Children.Clear()
    $items = @(Get-StartupItems)
    if (-not $items) { [void]$ui.StartupList.Children.Add((New-Card 'No startup apps found' '' @() $null)); return }
    foreach ($it in $items) {
        $sw = New-Switch $it $it.Enabled {
            try {
                Set-StartupItem $this.Tag ([bool]$this.IsChecked)
                Set-Status ('{0} will {1}start with Windows.' -f $this.Tag.Name, $(if ($this.IsChecked) { '' } else { 'no longer ' }))
            } catch { Set-Status "Failed: $($_.Exception.Message)" $true; $this.IsChecked = -not $this.IsChecked }
        }
        [void]$ui.StartupList.Children.Add((New-Card $it.Name $it.Command @($it.Label) $sw))
    }
}
function Show-Boost {
    Show-BoostPresets
    $ui.BoostList.Children.Clear()
    $items = @(Get-Boosted)
    if (-not $items) { [void]$ui.BoostList.Children.Add((New-Card 'No games boosted yet' 'Add a game above.' @() $null)); return }
    foreach ($b in $items) {
        $btn = New-Object Windows.Controls.Button
        $btn.Content = 'Remove'; $btn.Style = $Window.FindResource('Danger'); $btn.Margin = 0; $btn.Tag = $b.Exe
        $btn.Add_Click({
            Remove-Item "$Ifeo\$($this.Tag)\PerfOptions" -Recurse -Force -ErrorAction SilentlyContinue
            Set-Status "Removed boost for $($this.Tag)."; Show-Boost
        })
        $name = $PrioNames[$b.Prio]; if (-not $name) { $name = "class $($b.Prio)" }
        [void]$ui.BoostList.Children.Add((New-Card $b.Exe "Starts with $name CPU priority." @($name) $btn))
    }
}
function Get-BloatInstalled {
    $pk = @(Get-AppxPackage -ErrorAction SilentlyContinue)
    foreach ($n in $BloatApps.Keys) {
        $p = $pk | Where-Object Name -eq $n | Select-Object -First 1
        if ($p) { [pscustomobject]@{ Name = $n; Friendly = $BloatApps[$n]; Full = $p.PackageFullName } }
    }
}
# removes in the background (each app can take seconds); returns the names that failed
$BloatWork = {
    param($o)
    $fail = @()
    $prov = if ($o.Deprov) { @(Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue) }
    foreach ($i in $o.Items) {
        try { Remove-AppxPackage -Package $i.Full -ErrorAction Stop } catch { $fail += $i.Friendly }
        foreach ($p in @($prov | Where-Object DisplayName -eq $i.Name)) { try { Remove-AppxProvisionedPackage -Online -PackageName $p.PackageName -ErrorAction Stop | Out-Null } catch { } }
    }
    $fail -join ', '
}
function Remove-Bloat($Items) {
    $Items = @($Items); if (-not $Items) { return }
    $ui.BloatBusy.Visibility = 'Visible'; $ui.BtnDebloatAll.IsEnabled = $false; Set-Status "Removing $($Items.Count) app(s)..."
    $script:BloatCount = $Items.Count
    Invoke-Bg $BloatWork @{ Items = @($Items | ForEach-Object { @{ Name = $_.Name; Full = $_.Full; Friendly = $_.Friendly } }); Deprov = [bool]$ui.SwDeprov.IsChecked } {
        param($out)
        $ui.BloatBusy.Visibility = 'Collapsed'
        if ($out) { Set-Status "Could not remove: $out" $true } else { Set-Status "Removed $($script:BloatCount) app(s)." }
        Show-Debloat
    }
}
function Update-BloatButton {
    $n = @($script:BloatBoxes | Where-Object IsChecked).Count
    $ui.TxtDebloatBtn.Text = if ($n) { "Remove selected ($n)" } else { 'Remove selected' }; $ui.BtnDebloatAll.IsEnabled = $n -gt 0
}
function Show-Debloat {
    $ui.DebloatList.Children.Clear(); $script:BloatBoxes = @()
    $script:BloatFound = @(Get-BloatInstalled)
    if (-not $script:BloatFound) { [void]$ui.DebloatList.Children.Add((New-Card 'All clean' 'None of the known bloat apps are installed.' @() $null)) }
    foreach ($g in $BloatGroups.Keys) {
        $apps = @($script:BloatFound | Where-Object { $BloatGroups[$g].Contains($_.Name) }); if (-not $apps) { continue }
        $h = New-Object Windows.Controls.TextBlock; $h.Text = "$($g.ToUpper())  $([char]0xB7)  $($apps.Count)"; $h.Style = $Window.FindResource('Label'); $h.Margin = '2,10,0,4'
        [void]$ui.DebloatList.Children.Add($h)
        $grid = New-Object Windows.Controls.Primitives.UniformGrid; $grid.Columns = 3; $grid.Margin = '-5,0,-5,4'
        foreach ($a in $apps) {
            $why = $BloatCareful[$a.Name]
            $cb = [HT.Theme]::Parse(@"
<CheckBox xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"><StackPanel Margin="0,0,24,0">
  <TextBlock Text="$(ConvertTo-XmlText $a.Friendly)" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
  <TextBlock Text="$(ConvertTo-XmlText $(if ($why) { "Careful: $why" } else { $a.Name }))" FontSize="11" Foreground="$(if ($why) { '#FFB648' } else { '#7A7A82' })" TextTrimming="CharacterEllipsis" Margin="0,2,0,0"/>
</StackPanel></CheckBox>
"@)
            $cb.Style = $Window.FindResource('Tile'); $cb.Padding = 0; $cb.Tag = $a; $cb.ToolTip = $a.Name
            $cb.Add_Checked({ Update-BloatButton }); $cb.Add_Unchecked({ Update-BloatButton })
            $script:BloatBoxes += $cb; [void]$grid.Children.Add($cb)
        }
        [void]$ui.DebloatList.Children.Add($grid)
    }
    Update-BloatButton; Find-Bloat; Show-OneDrive
}
function Find-Bloat {   # search: hide tiles that do not match
    $q = $ui.TxtBloatFind.Text.Trim()
    foreach ($cb in $script:BloatBoxes) { $cb.Visibility = if (-not $q -or $cb.Tag.Friendly -like "*$q*" -or $cb.Tag.Name -like "*$q*") { 'Visible' } else { 'Collapsed' } }
}
function Get-OneDrivePath { foreach ($p in "$env:LOCALAPPDATA\Microsoft\OneDrive\OneDrive.exe", "$env:ProgramFiles\Microsoft OneDrive\OneDrive.exe", "${env:ProgramFiles(x86)}\Microsoft OneDrive\OneDrive.exe") { if (Test-Path $p) { return $p } } }
function Show-OneDrive {
    $ui.OneDriveBox.Children.Clear()
    if (-not (Get-OneDrivePath)) { [void]$ui.OneDriveBox.Children.Add((New-Card 'OneDrive is not installed' 'Nothing to remove.' @() $null)); return }
    $btn = New-Object Windows.Controls.Button; $btn.Content = 'Uninstall OneDrive'; $btn.Style = $Window.FindResource('Danger'); $btn.Margin = 0
    $btn.Add_Click({
        if ((Show-Dialog 'Uninstall OneDrive?' "OneDrive stops syncing and is removed. Files already on this PC stay in your OneDrive folder; files that were only in the cloud stay online at onedrive.com.`n`nYou can reinstall it any time from microsoft.com/onedrive." @('Uninstall', 'Cancel') 'warn') -ne 'Uninstall') { return }
        $this.IsEnabled = $false; Set-Status 'Uninstalling OneDrive...'
        Invoke-Bg {
            Get-Process OneDrive -ErrorAction SilentlyContinue | Stop-Process -Force
            $setup = @("$env:SystemRoot\System32\OneDriveSetup.exe", "$env:SystemRoot\SysWOW64\OneDriveSetup.exe") + @(Get-ChildItem "$env:LOCALAPPDATA\Microsoft\OneDrive\*\OneDriveSetup.exe", "$env:ProgramFiles\Microsoft OneDrive\*\OneDriveSetup.exe" -ErrorAction SilentlyContinue | ForEach-Object FullName)
            $s = $setup | Where-Object { Test-Path $_ } | Select-Object -First 1
            if ($s) { Start-Process $s '/uninstall' -Wait } else { & winget.exe uninstall --id Microsoft.OneDrive -e --silent --accept-source-agreements --disable-interactivity | Out-Null }
            Start-Sleep 2
            $left = @("$env:LOCALAPPDATA\Microsoft\OneDrive\OneDrive.exe", "$env:ProgramFiles\Microsoft OneDrive\OneDrive.exe") | Where-Object { Test-Path $_ }
            if ($left) { 'still there' } else { 'ok' }
        } $null { param($out) if ($out -eq 'ok') { Set-Status 'OneDrive uninstalled. Your files are still in your OneDrive folder.' } else { Set-Status 'OneDrive could not be fully removed. Try again after a restart.' $true }; Show-OneDrive }
    })
    [void]$ui.OneDriveBox.Children.Add((New-Card 'Remove OneDrive' 'Stops OneDrive syncing and starting with Windows, and uninstalls it. Your files stay on this PC.' @() $btn))
}
function Add-BoostFromUi([int]$Prio) {
    try { Add-Boost $ui.TxtExe.Text.Trim() $Prio; Set-Status "$($ui.TxtExe.Text.Trim()) will now start with $($PrioNames[$Prio]) priority. Restart the game if it is running."; $ui.TxtExe.Text = ''; Show-Boost }
    catch { Set-Status $_.Exception.Message $true }
}

# ---------------------------------------------------------------- DNS
$DnsSets = [ordered]@{
    Cloudflare = '1.1.1.1', '1.0.0.1', '2606:4700:4700::1111', '2606:4700:4700::1001'
    Google     = '8.8.8.8', '8.8.4.4', '2001:4860:4860::8888', '2001:4860:4860::8844'
    Quad9      = '9.9.9.9', '149.112.112.112', '2620:fe::fe', '2620:fe::9'
    AdGuard    = '94.140.14.14', '94.140.15.15', '2a10:50c0::ad1:ff', '2a10:50c0::ad2:ff'
    OpenDNS    = '208.67.222.222', '208.67.220.220', '2620:119:35::35', '2620:119:53::53'
}
# custom DNS box: only real IPv4 (four numbers) or IPv6 addresses; TryParse alone accepts "1" as 0.0.0.1
function Get-DnsList([string]$Text) {
    @($Text -split '[,;\s]+' | Where-Object { $ip = $null; $_ -and ($_ -match ':' -or $_ -match '^\d{1,3}(\.\d{1,3}){3}$') -and [Net.IPAddress]::TryParse($_, [ref]$ip) })
}
function Set-Dns([string]$Name, [string[]]$Servers) {   # $Servers empty = automatic (ISP)
    try {
        $idx = Get-ActiveIfIndex
        if (-not $idx) { throw 'No connected network adapter found.' }
        foreach ($i in $idx) {
            if (-not $Servers) { Set-DnsClientServerAddress -InterfaceIndex $i -ResetServerAddresses -ErrorAction Stop }
            else { Set-DnsClientServerAddress -InterfaceIndex $i -ServerAddresses $Servers -ErrorAction Stop }
        }
        Clear-DnsClientCache
        Show-Dns; Set-Status "DNS set to $Name."
    } catch { Set-Status "DNS change failed: $($_.Exception.Message)" $true }
}

# ---------------------------------------------------------------- timer resolution (held by this app while it is open)
$script:TimerHeld = 0
function Show-Timer {
    $r = [HT.Native]::TimerRes()   # coarsest, finest, current (100 ns units)
    $ui.TxtTimerRes.Text = '{0:0.###} ms' -f ($r[2] / 10000)
    $ui.TxtTimerSub.Text = if ($script:TimerHeld) { "Held at $($script:TimerHeld / 10000) ms while $AppName is open (minimized is fine). Finest your PC supports: $($r[1] / 10000) ms." }
        else { "Lower = Windows wakes games and input threads more precisely, for smoother frame pacing and less input delay. Finest your PC supports: $($r[1] / 10000) ms." }
}
function Get-ActiveIfIndex { @(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object { $_.IPv4DefaultGateway -and $_.NetAdapter.Status -eq 'Up' }).InterfaceIndex }
function Get-CurrentDns { @((Get-DnsClientServerAddress -AddressFamily IPv4 -InterfaceIndex (Get-ActiveIfIndex) -ErrorAction SilentlyContinue).ServerAddresses | Select-Object -Unique) }
function Show-Dns { $d = Get-CurrentDns; $ui.TxtDnsCurrent.Text = 'Current DNS: ' + $(if ($d) { $d -join ', ' } else { 'not connected' }) }

# ---------------------------------------------------------------- display page
# EDID: the data block every monitor sends, with its real model, maker, serial, size and native mode
function Read-Edid([byte[]]$E) {
    if (-not $E -or $E.Length -lt 128 -or $E[0] -ne 0 -or $E[1] -ne 255) { return $null }
    $id = ([int]$E[8] -shl 8) -bor $E[9]
    $maker = -join (10, 5, 0 | ForEach-Object { [char](64 + (($id -shr $_) -band 31)) })
    $r = @{ Maker = $maker; Year = 1990 + $E[17]; Week = $E[16]; Name = $null; Serial = $null }
    foreach ($o in 54, 72, 90, 108) {   # four 18-byte descriptors: a timing, or a text block (0xFC name, 0xFF serial)
        if ($E[$o] -eq 0 -and $E[$o + 1] -eq 0) {
            $txt = ([Text.Encoding]::ASCII.GetString($E, $o + 5, 13) -replace '[\x00-\x1F]', ' ').Trim()
            if ($E[$o + 3] -eq 0xFC) { $r.Name = $txt } elseif ($E[$o + 3] -eq 0xFF) { $r.Serial = $txt }
        } elseif ($o -eq 54) {
            $r.W = $E[56] + (($E[58] -band 0xF0) -shl 4); $r.H = $E[59] + (($E[61] -band 0xF0) -shl 4)
            $mmW = $E[66] + (($E[68] -band 0xF0) -shl 4); $mmH = $E[67] + (($E[68] -band 0x0F) -shl 8)
            if (-not $mmW) { $mmW = 10 * $E[21]; $mmH = 10 * $E[22] }
            if ($mmW) { $r.Inch = [math]::Round([math]::Sqrt($mmW * $mmW + $mmH * $mmH) / 25.4, 1); $r.Cm = "$([math]::Round($mmW / 10)) x $([math]::Round($mmH / 10)) cm" }
        }
    }
    $r
}
$PnpMakers = @{ GSM = 'LG'; LGD = 'LG Display'; SAM = 'Samsung'; SEC = 'Samsung'; SDC = 'Samsung Display'; DEL = 'Dell'; AUS = 'ASUS'; ACR = 'Acer'; ACI = 'ASUS'; BNQ = 'BenQ'; AOC = 'AOC'; MSI = 'MSI'
    GBT = 'Gigabyte'; HPN = 'HP'; HWP = 'HP'; LEN = 'Lenovo'; VSC = 'ViewSonic'; PHL = 'Philips'; SNY = 'Sony'; AUO = 'AU Optronics'; BOE = 'BOE'; CMN = 'Innolux'; SHP = 'Sharp'; IVM = 'iiyama'
    NEC = 'NEC'; HKC = 'HKC'; KTC = 'KTC'; XMI = 'Xiaomi'; MEI = 'Panasonic'; TCL = 'TCL'; HSI = 'Hisense'; APP = 'Apple'; ALI = 'Alienware'; AMR = 'Samsung'; PNX = 'Pixio'; CRO = 'Corsair'; ZOW = 'BenQ ZOWIE' }
$DcTech = @{ '-1' = 'Other'; '0' = 'VGA'; '4' = 'DVI'; '5' = 'HDMI'; '6' = 'Built-in (LVDS)'; '10' = 'DisplayPort'; '11' = 'Built-in (eDP)'; '15' = 'Wireless (Miracast)'; '16' = 'USB / dock'; '17' = 'Virtual'; '-2147483648' = 'Built-in' }
function Get-MonitorInfo {
    foreach ($m in [HT.Native]::Monitors()) {
        $inst = if ($m[1] -match '^\\\\\?\\(.+?)#\{') { $Matches[1] -replace '#', '\' }
        $edid = if ($inst) { Read-Edid (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Enum\$inst\Device Parameters" -Name EDID -ErrorAction SilentlyContinue).EDID }
        [pscustomobject]@{
            Gdi = $m[0]; Name = $(if ($edid.Name) { $edid.Name } elseif ($m[2]) { $m[2] } else { 'Generic monitor' })
            Maker = $(if ($edid) { $(if ($PnpMakers[$edid.Maker]) { $PnpMakers[$edid.Maker] } else { $edid.Maker }) })
            Link = $(if ($DcTech[$m[3]]) { $DcTech[$m[3]] } else { 'Other' }); Hz = [double]$m[4]; MaxHz = [int]$m[10]
            Hdr = $(if ($m[5] -ne '1') { 'not supported' } elseif ($m[6] -eq '1') { 'on' } else { 'off' }); Bits = [int]$m[7]
            W = [int]$m[8]; H = [int]$m[9]; Main = $m[11] -eq '0' -and $m[12] -eq '0'
            NativeW = $edid.W; NativeH = $edid.H; Inch = $edid.Inch; Cm = $edid.Cm; Serial = $edid.Serial
            Year = $(if ($edid -and $edid.Year -gt 1995) { $edid.Year }); Week = $(if ($edid.Week -ge 1 -and $edid.Week -le 53) { $edid.Week })
        }
    }
}
function Show-Monitors {
    $ui.MonList.Children.Clear()
    $mons = @(Get-MonitorInfo | Sort-Object { -not $_.Main })
    if (-not $mons) { $t = New-Object Windows.Controls.TextBlock; $t.Text = 'No monitor information available.'; $t.Style = $Window.FindResource('Small'); [void]$ui.MonList.Children.Add($t); return }
    foreach ($m in $mons) {
        $cells = @(
            ,@('RESOLUTION', "$($m.W) x $($m.H)", $(if ($m.NativeW -and ($m.NativeW -ne $m.W -or $m.NativeH -ne $m.H)) { "Native is $($m.NativeW) x $($m.NativeH)" } else { 'Native resolution' }), [bool]($m.NativeW -and $m.NativeW -ne $m.W))
            ,@('REFRESH RATE', "$([math]::Round($m.Hz)) Hz", $(if ($m.MaxHz -gt [math]::Round($m.Hz)) { "Can do $($m.MaxHz) Hz" } else { 'Highest available' }), ($m.MaxHz -gt [math]::Round($m.Hz)))
            ,@('SIZE', $(if ($m.Inch) { "$($m.Inch)`"" } else { '-' }), $(if ($m.Cm) { $m.Cm } else { 'Not reported' }), $false)
            ,@('CONNECTION', $m.Link, $(if ($m.Link -eq 'HDMI' -and $m.MaxHz -ge 144) { 'DisplayPort is often better for high Hz' } else { ' ' }), $false)
            ,@('COLOR', $(if ($m.Bits) { "$($m.Bits)-bit" } else { '-' }), "HDR $($m.Hdr)", $false)
            ,@('MADE', $(if ($m.Year) { "$($m.Year)" } else { '-' }), "$(if ($m.Week) { "week $($m.Week)  " })$(if ($m.Serial) { "S/N $($m.Serial)" })".Trim() + ' ', $false))
        $cx = ($cells | ForEach-Object { @"
<Border Margin="5" CornerRadius="12" Background="#151517" Padding="12,10"><StackPanel>
  <TextBlock Text="$($_[0])" Foreground="#7A7A82" FontSize="10.5" FontWeight="Bold"/>
  <TextBlock Text="$(ConvertTo-XmlText $_[1])" Foreground="White" FontSize="17" FontWeight="SemiBold" Margin="0,2,0,0" TextTrimming="CharacterEllipsis"/>
  <TextBlock Text="$(ConvertTo-XmlText $_[2])" Foreground="$(if ($_[3]) { '#FFB648' } else { '#9A9AA2' })" FontSize="11.5" TextTrimming="CharacterEllipsis"/></StackPanel></Border>
"@ }) -join ''
        [void]$ui.MonList.Children.Add([HT.Theme]::Parse(@"
<Border Margin="0,0,0,10" CornerRadius="16" Background="#111113" BorderBrush="$(if ($m.Main) { '#FF2E4A' } else { '#232327' })" BorderThickness="1.5" Padding="18,16" xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation">
  <StackPanel>
    <StackPanel Orientation="Horizontal" Margin="0,0,0,8">
      <TextBlock Text="&#xE7F4;" FontFamily="Segoe MDL2 Assets" FontSize="20" Foreground="#FF4A62" VerticalAlignment="Center" Margin="0,0,12,0"/>
      <TextBlock Text="$(ConvertTo-XmlText $m.Name)" FontSize="18" FontWeight="SemiBold" Foreground="White" VerticalAlignment="Center"/>
      <TextBlock Text="$(ConvertTo-XmlText $(if ($m.Maker) { "  $([char]0xB7)  $($m.Maker)" }))" Foreground="#9A9AA2" VerticalAlignment="Center"/>
      $(if ($m.Main) { '<Border CornerRadius="8" Background="#2A1015" Padding="8,2" Margin="12,0,0,0" VerticalAlignment="Center"><TextBlock Text="MAIN" Foreground="#FF4A62" FontSize="11" FontWeight="Bold"/></Border>' })
    </StackPanel>
    <UniformGrid Columns="6" Margin="-5,0">$cx</UniformGrid>
  </StackPanel>
</Border>
"@))
    }
}
function Show-Display {
    Show-Monitors
    $h = [HT.Native]::DisplayHz()
    $ui.TxtMonHz.Text = if ($h[0]) { "$($h[0]) Hz" } else { 'Unknown refresh rate' }
    $ui.TxtMonSub.Text = if (-not $h[1]) { 'Could not read your main monitor.' }
        elseif ($h[0] -lt $h[1]) { "Your main monitor can run at $($h[1]) Hz at this resolution. Turn on ""Use your monitor's highest refresh rate"" below." }
        else { 'Your main monitor is already at its highest refresh rate.' }
    $ui.TxtMonSub.Foreground = if ($h[0] -lt $h[1]) { '#FFB648' } else { '#9A9AA2' }
}
$ui.BtnDispAdv.Add_Click({ Start-Process 'ms-settings:display-advanced' })

# ---------------------------------------------------------------- controller tester (XInput: Xbox and compatible controllers)
$PadBits = [ordered]@{ A = 0x1000; B = 0x2000; X = 0x4000; Y = 0x8000; LB = 0x100; RB = 0x200; LS = 0x40; RS = 0x80; View = 0x20; Menu = 0x10; Up = 0x1; Down = 0x2; Left = 0x4; Right = 0x8 }
$PadChips = @{}
foreach ($n in $PadBits.Keys) {
    $PadChips[$n] = [HT.Theme]::Parse("<Border xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' CornerRadius='7' Padding='9,4' Margin='0,0,6,6' Background='#18181B' BorderBrush='#2E2E33' BorderThickness='1'><TextBlock Text='$n' FontSize='11.5' FontWeight='SemiBold' Foreground='#8A8A92'/></Border>")
    [void]$ui.PadButtons.Children.Add($PadChips[$n])
}
$PadIdx = -1
$PadTimer = New-Object Windows.Threading.DispatcherTimer; $PadTimer.Interval = [TimeSpan]::FromMilliseconds(16)
$PadTimer.Add_Tick({
    if (-not $ui.PagePad.IsVisible) { $this.Stop(); return }   # only polls while the page is open
    $p = New-Object HT.Native+Pad
    $script:PadIdx = if ($script:PadSlot -ge 0) { if ([HT.Native]::PadState($script:PadSlot, [ref]$p)) { $script:PadSlot } else { -1 } } else { [HT.Native]::FirstPad([ref]$p) }
    if ((++$script:PadTick) % 30 -eq 1) { Show-PadBattery }
    $ui.TxtPadName.Text = if ($PadIdx -ge 0) { "Controller $($PadIdx + 1) connected" } else { 'No controller found. Plug in or pair an Xbox-compatible controller (PlayStation pads need Steam Input or DS4Windows).' }
    foreach ($s in @(@('L', $p.LX, $p.LY), @('R', $p.RX, $p.RY))) {
        [Windows.Controls.Canvas]::SetLeft($ui["Dot$($s[0])"], 61 + 57 * $s[1] / 32768)
        [Windows.Controls.Canvas]::SetTop($ui["Dot$($s[0])"], 61 - 57 * $s[2] / 32768)
        $off = [math]::Min(100, [math]::Sqrt([double]$s[1] * $s[1] + [double]$s[2] * $s[2]) / 327.67)
        $ui["TxtDrift$($s[0])"].Text = if ($PadIdx -ge 0) { 'Off-center: {0:N1}%{1}' -f $off, $(if ($off -gt $ui.SlDz.Value) { '  (outside deadzone)' }) } else { '' }
    }
    $ui.BarLT.Value = $p.LT; $ui.BarRT.Value = $p.RT
    if ($PadIdx -ge 0) {   # live point on the curve preview: left stick in, curved value out
        $in = [math]::Min(1.0, [math]::Sqrt([double]$p.LX * $p.LX + [double]$p.LY * $p.LY) / 32767)
        $out = Get-CurveOut $in ($ui.SlDz.Value / 100) ($ui.SlAntiDz.Value / 100) ($ui.SlOuterDz.Value / 100) $ui.SlCurve.Value
        [Windows.Controls.Canvas]::SetLeft($ui.CurveDot, 160 * $in - 5); [Windows.Controls.Canvas]::SetTop($ui.CurveDot, 155 - 160 * $out)
        $ui.TxtCurveOut.Text = 'Left stick: {0:N0}% in, {1:N0}% out' -f (100 * $in), (100 * $out)
    } else { $ui.TxtCurveOut.Text = 'Move the left stick to see it on the curve' }
    foreach ($n in $PadBits.Keys) {
        $on = [bool]($p.Buttons -band $PadBits[$n])
        if ($PadChips[$n].Tag -ne $on) { $PadChips[$n].Tag = $on; $PadChips[$n].Background = if ($on) { [HT.Theme]::Apply('#FF2E4A') } else { '#18181B' }; $PadChips[$n].Child.Foreground = if ($on) { 'White' } else { '#8A8A92' } }
    }
})
# vibration: L = heavy (low-frequency) motor, R = light motor; Pulses > 1 toggles on/off every 150 ms
function Start-Rumble([bool]$L, [bool]$R, [int]$Ms = 700, [int]$Pulses = 1) {
    if ($PadIdx -lt 0) { Set-Status 'No controller connected.' $true; return }
    $v = [uint16](65535 * $ui.SlRumble.Value / 100)
    [HT.Native]::Rumble($PadIdx, $(if ($L) { $v } else { 0 }), $(if ($R) { $v } else { 0 }))
    $t = New-Object Windows.Threading.DispatcherTimer; $t.Interval = [TimeSpan]::FromMilliseconds($(if ($Pulses -gt 1) { 150 } else { $Ms }))
    $t.Tag = @{ I = $PadIdx; Left = 2 * $Pulses - 1; L = $(if ($L) { $v } else { 0 }); R = $(if ($R) { $v } else { 0 }) }
    $t.Add_Tick({
        $g = $this.Tag; $g.Left--
        if ($g.Left -le 0) { [HT.Native]::Rumble($g.I, 0, 0); $this.Stop(); return }
        if ($g.Left % 2) { [HT.Native]::Rumble($g.I, 0, 0) } else { [HT.Native]::Rumble($g.I, $g.L, $g.R) }
    }); $t.Start()
}
$ui.BtnRumble.Add_Click({ Start-Rumble $true $true })
$ui.BtnRumbleL.Add_Click({ Start-Rumble $true $false })
$ui.BtnRumbleR.Add_Click({ Start-Rumble $false $true })
$ui.BtnRumbleWave.Add_Click({ Start-Rumble $true $true 0 4 })
$ui.SlRumble.Add_ValueChanged({ $ui.ValRumble.Text = '{0:N0}%' -f $ui.SlRumble.Value })
$ui.ValRumble.Text = '{0:N0}%' -f $ui.SlRumble.Value
function Set-Deadzone {
    $r = [math]::Max(1, 57 * $ui.SlDz.Value / 100)   # same scale as the dot: 57 px = full stick travel
    foreach ($e in $ui.DzL, $ui.DzR) { $e.Width = 2 * $r; $e.Height = 2 * $r; [Windows.Controls.Canvas]::SetLeft($e, 65 - $r); [Windows.Controls.Canvas]::SetTop($e, 65 - $r) }
    $ui.ValDz.Text = '{0:N0}%' -f $ui.SlDz.Value
}
$ui.SlDz.Add_ValueChanged({ Set-Deadzone }); Set-Deadzone
$script:PadSlot = -1; $script:PadTick = 0
function Show-PadSlots {
    foreach ($b in $ui.PadSlots.Children) { $b.Style = $Window.FindResource($(if ([int]$b.Tag -eq $script:PadSlot) { 'Btn' } else { 'Ghost' })) }
}
foreach ($i in -1..3) {
    $b = New-Object Windows.Controls.Button; $b.Tag = $i; $b.Padding = '12,5'; $b.Margin = '6,0,0,0'
    $b.Content = if ($i -lt 0) { 'Auto' } else { "$($i + 1)" }
    $b.ToolTip = if ($i -lt 0) { 'Use the first controller found' } else { "Use controller $($i + 1) (the light on Xbox controllers shows its number)" }
    $b.Add_Click({ $script:PadSlot = [int]$this.Tag; Show-PadSlots })
    [void]$ui.PadSlots.Children.Add($b)
}
Show-PadSlots
function Show-PadBattery {
    if ($PadIdx -lt 0) { $ui.TxtPadBattery.Text = 'Battery: no controller connected.'; $ui.TxtPollLink.Text = 'no controller'; return }
    $b = [HT.Native]::PadBattery($PadIdx)
    $ui.TxtPollLink.Text = switch ($b[0]) { 1 { 'USB cable' } { $_ -in 2, 3 } { 'wireless' } default { '' } }
    $ui.TxtPadBattery.Text = switch ($b[0]) {
        1 { 'Battery: wired, no battery needed.' }
        { $_ -in 2, 3 } { "Battery: $(@('empty - charge now', 'low', 'medium', 'full')[$b[1]]) ($(if ($b[0] -eq 2) { 'AA batteries' } else { 'rechargeable' }))" }
        default { 'Battery: unknown (this controller does not report it).' }
    }
}
$ui.BtnJoyCpl.Add_Click({ Start-Process 'joy.cpl' })
$ui.BtnBtSettings.Add_Click({ Start-Process 'ms-settings:bluetooth' })
$ui.BtnSteamInput.Add_Click({ Start-Process 'https://ryochan7.github.io/ds4windows-site/' })
# polling: 10 half-second rounds; the UI shows each round live and keeps the best (rounds where the sticks rested read low)
function Show-PollHz([int]$Hz) {
    $ui.TxtPollHz.Text = "$Hz Hz"; $ui.TxtPollMs.Text = if ($Hz -gt 0) { '{0:0.#} ms between reports' -f (1000 / $Hz) } else { 'no movement seen' }
    $ui.BarPoll.Value = if ($Hz -gt 0) { [math]::Max(0, [math]::Log($Hz / 125, 2)) } else { 0 }   # 125 / 250 / 500 / 1000 evenly spaced
}
$PollTimer = New-Object Windows.Threading.DispatcherTimer; $PollTimer.Interval = [TimeSpan]::FromMilliseconds(100)
$PollTimer.Add_Tick({ if ($script:PollLive.Now -gt 0) { Show-PollHz $script:PollLive.Now } })
$ui.BtnPoll.Add_Click({
    if ($PadIdx -lt 0) { Set-Status 'No controller connected.' $true; return }
    $ui.BtnPoll.IsEnabled = $false; $ui.BtnPoll.Content = 'Move the sticks!'
    $script:PollLive = [hashtable]::Synchronized(@{ I = $PadIdx; Now = 0; Best = 0 }); $PollTimer.Start()
    Invoke-Bg { param($o) for ($k = 0; $k -lt 10; $k++) { $r = [HT.Native]::PollRate($o.I, 500); $o.Now = $r; if ($r -gt $o.Best) { $o.Best = $r } }; $o.Best } $script:PollLive { param($out)
        $PollTimer.Stop(); $ui.BtnPoll.IsEnabled = $true; $ui.BtnPoll.Content = 'Measure (5 s)'
        $hz = [int]"0$out"; Show-PollHz $hz
        $wired = ([HT.Native]::PadBattery($PadIdx))[0] -eq 1
        $ui.TxtPoll.Text = if ($hz -le 0) { 'No movement seen. Press Measure again and keep moving both sticks in circles the whole time.' }
            elseif ($hz -ge 900) { 'Excellent: about 1 ms between reports. Nothing to gain here.' }
            elseif ($hz -ge 450) { 'Very good. Going higher only matters for competitive play.' }
            elseif ($wired) { 'This is typical for a wired Xbox-style controller (usually 125-250 Hz). "Raise polling rate" explains how to push it to 500-1000 Hz.' }
            else { 'Typical for a wireless controller. Plugging it in with a USB cable usually lowers delay; wireless rates cannot be changed.' }
    }
})
$ui.BtnPollOc.Add_Click({
    $wired = $PadIdx -ge 0 -and ([HT.Native]::PadBattery($PadIdx))[0] -eq 1
    $msg = "Windows has no setting for this: the controller's USB connection asks for a fixed rate. The free tool hidusbf (by LordOfMice) adds a small filter driver that overrides it, so a wired controller can run at 500 or 1000 Hz.`n`n" +
           "1. Plug the controller in with a USB cable (wireless cannot be changed).`n2. Download hidusbf and run Setup.exe as administrator.`n3. Tick 'Show only HID', select your controller, pick 1000 Hz, click 'Install service' then 'Restart'.`n4. Come back here and press Measure to check.`n`n" +
           "It is safe to undo (pick 'Uninstall service'), but some anti-cheat systems dislike unsigned drivers: if a game complains, remove it.$(if ($PadIdx -ge 0 -and -not $wired) { "`n`nYour controller seems to be wireless right now." })"
    if ((Show-Dialog 'Raise the polling rate' $msg @('Open hidusbf page', 'Close') 'info') -eq 'Open hidusbf page') { Start-Process explorer.exe 'https://github.com/LordOfMice/hidusbf' }
})
$ui.BtnXboxApp.Add_Click({ Start-Process 'ms-windows-store://pdp/?productid=9NBLGGH30XJ3' })

# ---------------------------------------------------------------- apps & updates (winget) + uninstaller
$WingetWork = { param($a)
    $psi = New-Object Diagnostics.ProcessStartInfo 'winget.exe', $a
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $p = [Diagnostics.Process]::Start($psi); $o = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
    "EXIT $($p.ExitCode)`n$o"
}
# winget's upgrade table -> Name, Id, Version, Available. shortcut: needs English column headers; switch to the WinGet PowerShell module if non-English users report it.
function Read-WingetTable([string]$Text) {
    $lines = @($Text -split "`n" | ForEach-Object { ($_.TrimEnd("`r") -split "`r")[-1].TrimEnd() })   # CRLF ends; drop spinner frames before each \r
    $h = 0; while ($h -lt $lines.Count -and $lines[$h] -notmatch 'Name\s+Id\s+Version\s+Available') { $h++ }
    if ($h -ge $lines.Count) { return }
    $hl = $lines[$h].Substring($lines[$h].IndexOf('Name')); $ci = 'Id', 'Version', 'Available', 'Source' | ForEach-Object { $hl.IndexOf($_) }
    foreach ($l in $lines[($h + 2)..($lines.Count - 1)]) {
        if ($l.Length -le $ci[2] -or $l -match 'upgrades? available|package\(s\)') { break }
        $end = if ($ci[3] -gt 0 -and $l.Length -gt $ci[3]) { $ci[3] } else { $l.Length }
        [pscustomobject]@{ Name = $l.Substring(0, $ci[0]).Trim(); Id = $l.Substring($ci[0], $ci[1] - $ci[0]).Trim()
                           Version = $l.Substring($ci[1], $ci[2] - $ci[1]).Trim(); Available = $l.Substring($ci[2], $end - $ci[2]).Trim() }
    }
}
function Get-InstalledApps {
    Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -and $_.UninstallString -and $_.SystemComponent -ne 1 -and -not $_.ParentKeyName -and $_.ReleaseType -notmatch 'Update|Hotfix' } |
        Sort-Object DisplayName -Unique | ForEach-Object {
            [pscustomobject]@{ Name = $_.DisplayName; Version = $_.DisplayVersion; Publisher = $_.Publisher; Uninstall = $_.UninstallString
                               SizeMB = $(if ($_.EstimatedSize -as [int]) { [math]::Round(($_.EstimatedSize -as [int]) / 1024) })
                               Key = $_.PSPath; KeyName = $_.PSChildName; Location = $_.InstallLocation; Icon = $_.DisplayIcon
                               Date = $(try { [datetime]::ParseExact("$($_.InstallDate)", 'yyyyMMdd', $null) } catch { $null }) } }
}
function Start-AppUpdateCheck {
    if (-not (Get-Command winget.exe -ErrorAction SilentlyContinue)) { $ui.TxtUpdHead.Text = 'UPDATES: WINGET IS MISSING. INSTALL "APP INSTALLER" FROM THE MICROSOFT STORE.'; return }
    $ui.BtnAppsCheck.IsEnabled = $false; $ui.BtnUpdateAll.IsEnabled = $false
    $ui.TxtUpdHead.Text = 'UPDATES: CHECKING...'; $ui.AppUpdList.Children.Clear()
    Invoke-Bg $WingetWork 'upgrade --accept-source-agreements --disable-interactivity' { param($out)
        $ui.BtnAppsCheck.IsEnabled = $true
        $script:AppUpdates = @(Read-WingetTable $out)
        foreach ($u in $AppUpdates) {
            $btn = New-Object Windows.Controls.Button; $btn.Content = 'Update'; $btn.Style = $Window.FindResource('Btn'); $btn.Margin = 0; $btn.Tag = $u
            if ($u.Id.Contains([char]0x2026)) { $btn.IsEnabled = $false; $btn.ToolTip = 'winget cut this ID short: use "Update all"' }   # ID truncated with an ellipsis
            $btn.Add_Click({ Start-AppUpgrade "upgrade --id $($this.Tag.Id) --exact" $this.Tag.Name })
            [void]$ui.AppUpdList.Children.Add((New-Card $u.Name "$($u.Version)  ->  $($u.Available)      $($u.Id)" @() $btn))
        }
        $ui.BtnUpdateAll.IsEnabled = $AppUpdates.Count -gt 0
        $ui.TxtUpdHead.Text = if ($AppUpdates.Count) { "UPDATES AVAILABLE ($($AppUpdates.Count))" }
            elseif ($out -match 'Name\s+Id\s+Version|No installed package|No available upgrade') { 'UPDATES: EVERYTHING IS UP TO DATE' }
            else { Set-Status "winget: $(@($out -split "`n" | Where-Object { $_ -match '\w' })[-1])" $true; 'UPDATES: COULD NOT READ WINGET' }
    }
}
function Start-AppUpgrade([string]$WingetArgs, [string]$What) {
    $ui.BtnUpdateAll.IsEnabled = $false; $ui.BtnAppsCheck.IsEnabled = $false
    foreach ($c in $ui.AppUpdList.Children) { $c.IsEnabled = $false }
    Set-Status "Updating $What... some installers open their own window."
    Invoke-Bg $WingetWork "$WingetArgs --silent --accept-source-agreements --accept-package-agreements --disable-interactivity" { param($out)
        $ok = $out -match '^EXIT 0'
        Set-Status $(if ($ok) { 'Update finished.' } else { "Update had a problem: $(@($out -split "`n" | Where-Object { $_ -match '\w' })[-1])" }) (-not $ok)
        if ($script:UnLoaded) { Update-UnList }; Start-AppUpdateCheck
    }
}
function Show-Apps { if (-not $script:AppsLoaded) { $script:AppsLoaded = $true; Start-AppUpdateCheck } }
$ui.BtnGoUninst.Add_Click({ $ui.NavUninst.Visibility = 'Visible'; $ui.NavUninst.IsChecked = $true })
$ui.BtnAppsCheck.Add_Click({ Start-AppUpdateCheck })
$ui.BtnUpdateAll.Add_Click({
    if ((Show-Dialog $AppName "Update all $($AppUpdates.Count) apps now? Close them first; some installers open their own window." @('Yes', 'No') 'question') -eq 'Yes') { Start-AppUpgrade 'upgrade --all' 'all apps' }
})

# ---------------------------------------------------------------- Uninstaller: the program's own uninstaller, then its leftovers
# leftovers: folders named like the program (or Publisher\Program) in the usual places, its shortcuts and registry keys.
# Never a root folder, a folder holding one, or a folder another installed program lives in.
$LeftoverWork = {
    param($j) $o = $j | ConvertFrom-Json
    function N([string]$t) { ($t -replace '[^\p{L}\p{N}]', '').ToLower() }
    $gen = 'microsoft', 'windows', 'commonfiles', 'programfiles', 'system32', 'temp', 'cache', 'packages', 'common', 'shared', 'data', 'apps', 'programs', 'users', 'default', 'public',
           'update', 'updater', 'installer', 'setup', 'uninstall', 'tools', 'games', 'software', 'drivers', 'documents', 'downloads', 'desktop', 'classes', 'policies', 'wow6432node', 'clients'
    $cands = @{}
    $plain = $o.Name -replace '\s*[\(\[][^\)\]]*[\)\]]', ''
    foreach ($r in @($o.Name, $plain, ($plain -replace '\s+v?\d+(\.\d+)+.*$', ''), ($plain -replace '\s+(x64|x86|64-bit|32-bit)$', ''), $o.KeyName, $(if ($o.Location) { Split-Path $o.Location -Leaf }))) {
        if ($r -and $r -notmatch '^\{?[0-9A-Fa-f]{8}-[0-9A-Fa-f-]{27}\}?$' -and $r -notmatch '_is1$') { $k = N $r; if ($k.Length -ge 4 -and $k -notin $gen) { $cands[$k] = 1 } }
        if ($r -match '^(.+)_is1$') { $k = N $Matches[1]; if ($k.Length -ge 4 -and $k -notin $gen) { $cands[$k] = 1 } }   # Inno Setup keys: "Name_is1"
    }
    foreach ($k in @($cands.Keys)) { $cands[$k] = -not @($o.OtherNames | Where-Object { "$_".StartsWith($k) }).Count }   # "Python" also fits "Python Launcher": listed, but not ticked
    $pubs = @{}
    if ($o.Publisher) { foreach ($p in @($o.Publisher, (($o.Publisher -split '[\s,]')[0]), ($o.Publisher -replace ',?\s+(inc|llc|ltd|corp|corporation|gmbh|co|limited|s\.?a\.?)\.?$', ''))) { $k = N $p; if ($k.Length -ge 3) { $pubs[$k] = 1 } } }
    $others = @($o.Others | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') + '\' })
    $prot = @($o.Protect | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') + '\' })
    $out = New-Object Collections.ArrayList
    function Add-Dir([string]$d, [bool]$Sure = $true) {
        $full = $d.TrimEnd('\') + '\'
        if (@($prot | Where-Object { $_.StartsWith($full, 'OrdinalIgnoreCase') }).Count) { return }   # a root, or holds one
        if (@($others | Where-Object { $_.StartsWith($full, 'OrdinalIgnoreCase') }).Count) { return }   # another program lives in it
        if (@($out | Where-Object { $_.Kind -eq 'Folder' -and $full.StartsWith($_.Path + '\', 'OrdinalIgnoreCase') }).Count) { return }   # already inside a listed folder
        foreach ($x in @($out | Where-Object { $_.Kind -eq 'Folder' -and ($_.Path + '\').StartsWith($full, 'OrdinalIgnoreCase') })) { $out.Remove($x) }
        $size = (Get-ChildItem -LiteralPath $d -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
        [void]$out.Add([pscustomobject]@{ Kind = 'Folder'; Path = $d.TrimEnd('\'); Size = [int64]$size; Sure = $Sure })
    }
    if ($o.Location -and $o.Location.Length -gt 3 -and (Test-Path -LiteralPath $o.Location -PathType Container)) { Add-Dir $o.Location }
    foreach ($root in @($o.Roots)) {
        if (-not $root -or -not (Test-Path -LiteralPath $root)) { continue }
        foreach ($d in Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue) {
            $k = N $d.Name
            if ($cands.ContainsKey($k)) { Add-Dir $d.FullName $cands[$k] }
            elseif ($pubs.ContainsKey($k)) { foreach ($c in Get-ChildItem -LiteralPath $d.FullName -Directory -Force -ErrorAction SilentlyContinue) { $ck = N $c.Name; if ($cands.ContainsKey($ck)) { Add-Dir $c.FullName $cands[$ck] } } }
        }
    }
    foreach ($root in @($o.Desktops)) { foreach ($f in Get-ChildItem -LiteralPath $root -Filter *.lnk -File -Force -ErrorAction SilentlyContinue) { $fk = N $f.BaseName; if ($cands.ContainsKey($fk)) { [void]$out.Add([pscustomobject]@{ Kind = 'File'; Path = $f.FullName; Size = [int64]$f.Length; Sure = $cands[$fk] }) } } }
    foreach ($root in @($o.KeyRoots)) {
        foreach ($k in Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue) {
            $n = N $k.PSChildName
            if ($n -in $gen) { continue }
            if ($cands.ContainsKey($n)) { [void]$out.Add([pscustomobject]@{ Kind = 'Key'; Path = $k.Name; Size = [int64]0; Sure = $cands[$n] }) }
            elseif ($pubs.ContainsKey($n)) { foreach ($c in Get-ChildItem -LiteralPath $k.PSPath -ErrorAction SilentlyContinue) { $ck = N $c.PSChildName; if ($cands.ContainsKey($ck)) { [void]$out.Add([pscustomobject]@{ Kind = 'Key'; Path = $c.Name; Size = [int64]0; Sure = $cands[$ck] }) } } }
        }
    }
    if ($o.Key -and (Test-Path -LiteralPath $o.Key)) { [void]$out.Add([pscustomobject]@{ Kind = 'Key'; Path = (Get-Item -LiteralPath $o.Key).Name; Size = [int64]0; Sure = $true }) }   # its entry in the programs list
    ConvertTo-Json @($out) -Compress
}
# delete: folders and shortcuts to the Recycle Bin, registry keys exported to a .reg backup first
$LeftDelWork = {
    param($j) $o = $j | ConvertFrom-Json; Add-Type -AssemblyName Microsoft.VisualBasic; $done = 0; $fail = @()
    if ($o.Backup) { New-Item $o.Backup -ItemType Directory -Force | Out-Null }
    $n = 0
    foreach ($i in @($o.Items)) {
        try {
            if ($i.Kind -eq 'Key') {
                if ($o.Backup) { $n++; & reg.exe export $i.Path (Join-Path $o.Backup "$n.reg") /y 2>&1 | Out-Null; if ($LASTEXITCODE -ne 0) { throw 'backup failed' } }   # no backup, no delete
                Remove-Item -LiteralPath "Registry::$($i.Path)" -Recurse -Force -ErrorAction Stop
            } elseif ($i.Kind -eq 'Folder') {
                if ($o.Recycle) { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($i.Path, 'OnlyErrorDialogs', 'SendToRecycleBin') } else { Remove-Item -LiteralPath $i.Path -Recurse -Force -ErrorAction Stop }
            } else {
                if ($o.Recycle) { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($i.Path, 'OnlyErrorDialogs', 'SendToRecycleBin') } else { Remove-Item -LiteralPath $i.Path -Force -ErrorAction Stop }
            }
            $done++
        } catch { $fail += $i.Path }
    }
    "$done|$($fail -join ';')"
}
function Get-LeftoverArgs($A, [object[]]$All) {
    $ll = Join-Path $env:USERPROFILE 'AppData\LocalLow'
    $sm = [Environment]::GetFolderPath('StartMenu') + '\Programs'; $csm = [Environment]::GetFolderPath('CommonStartMenu') + '\Programs'
    $roots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:APPDATA, $env:LOCALAPPDATA, $ll, $sm, $csm, (Join-Path $env:LOCALAPPDATA 'Programs')) | Where-Object { $_ } | Select-Object -Unique
    $desk = @([Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('CommonDesktopDirectory'))
    $prot = @($roots + $desk + @("$env:SystemDrive\", $env:windir, $env:USERPROFILE, $DataDir, $PSScriptRoot, (Split-Path ([Diagnostics.Process]::GetCurrentProcess().MainModule.FileName))) | Where-Object { $_ })
    @{ Name = $A.Name; Publisher = $A.Publisher; KeyName = $A.KeyName; Location = $A.Location; Key = $A.Key; Roots = $roots; Desktops = $desk
       KeyRoots = @('HKCU:\Software', 'HKLM:\SOFTWARE', 'HKLM:\SOFTWARE\WOW6432Node'); Protect = $prot
       Others = @($All | Where-Object { $_.Name -ne $A.Name -and $_.Location -and $_.Location.Length -gt 3 } | ForEach-Object { $_.Location })
       OtherNames = @($All | Where-Object { $_.Name -ne $A.Name } | ForEach-Object { ("$($_.Name)" -replace '[^\p{L}\p{N}]', '').ToLower() }) }
}
$UnSorts = [ordered]@{ 'Name' = { $_.Name }; 'Size' = { -[double]$_.SizeMB }; 'Newest' = { if ($_.Date) { -$_.Date.Ticks } else { 0 } } }
function Get-AppIcon($A) {
    $p = ("$($A.Icon)" -replace ',\s*-?\d+\s*$', '').Trim().Trim('"')
    if (-not $p -or -not (Test-Path -LiteralPath $p -PathType Leaf)) { return }
    if (-not $script:UnIcons) { $script:UnIcons = @{} }
    if (-not $script:UnIcons.ContainsKey($p)) { $script:UnIcons[$p] = Get-ExeIcon $p }
    $script:UnIcons[$p]
}
function New-UnRow($A) {
    $b = New-Object Windows.Controls.Border; $b.Style = $Window.FindResource('Card'); $b.Margin = '0,0,0,8'; $b.Padding = '14,10'; $b.Tag = $A
    $g = New-Object Windows.Controls.Grid; foreach ($w in 'Auto', '*', 'Auto') { $cd = New-Object Windows.Controls.ColumnDefinition; $cd.Width = $(if ($w -eq '*') { New-Object Windows.GridLength 1, 'Star' } else { [Windows.GridLength]::Auto }); $g.ColumnDefinitions.Add($cd) }
    $ib = New-Object Windows.Controls.Border; $ib.Width = 38; $ib.Height = 38; $ib.CornerRadius = 9; $ib.Background = '#1A1A1E'; $ib.Margin = '0,0,14,0'
    $ic = Get-AppIcon $A
    if ($ic) { $im = New-Object Windows.Controls.Image; $im.Source = $ic; $im.Width = 26; $im.Height = 26; $ib.Child = $im }
    else { $ib.Child = New-Object Windows.Controls.TextBlock -Property @{ Text = "$($A.Name)".Substring(0, 1).ToUpper(); Foreground = '#C9C9CF'; FontWeight = 'Bold'; HorizontalAlignment = 'Center'; VerticalAlignment = 'Center' } }
    [void]$g.Children.Add($ib)
    $sp = New-Object Windows.Controls.StackPanel; $sp.VerticalAlignment = 'Center'; [Windows.Controls.Grid]::SetColumn($sp, 1)
    [void]$sp.Children.Add((New-Object Windows.Controls.TextBlock -Property @{ Text = $A.Name; FontSize = 14; FontWeight = 'SemiBold'; Foreground = '#EDEDEF'; TextTrimming = 'CharacterEllipsis' }))
    $desc = @($A.Publisher, $(if ($A.Version) { "v$($A.Version)" }), $(if ($A.SizeMB) { Format-Size ($A.SizeMB * 1MB) }), $(if ($A.Date) { "installed $($A.Date.ToString('MMM d, yyyy'))" })) | Where-Object { $_ }
    [void]$sp.Children.Add((New-Object Windows.Controls.TextBlock -Property @{ Text = ($desc -join "   $([char]0xB7)   "); FontSize = 12; Foreground = '#85858D'; TextTrimming = 'CharacterEllipsis'; Margin = '0,2,0,0' }))
    [void]$g.Children.Add($sp)
    $btn = New-Object Windows.Controls.Button; $btn.Content = 'Uninstall'; $btn.Style = $Window.FindResource('Danger'); $btn.Margin = '12,0,0,0'; $btn.VerticalAlignment = 'Center'; $btn.Tag = $A
    $btn.Add_Click({ Start-Uninstall $this.Tag }); [Windows.Controls.Grid]::SetColumn($btn, 2); [void]$g.Children.Add($btn)
    $b.Child = $g
    $menu = [ordered]@{ 'Uninstall' = { Start-Uninstall $this.Tag }; 'Force remove (skip its uninstaller)' = { Start-Uninstall $this.Tag -Force } }
    if ($A.Location -and (Test-Path -LiteralPath $A.Location)) { $menu['Open install folder'] = { Start-Process explorer.exe "`"$($this.Tag.Location)`"" } }
    $menu['Search online'] = { Start-Process "https://www.google.com/search?q=$([uri]::EscapeDataString("$($this.Tag.Name) $($this.Tag.Publisher)"))" }
    $menu['Copy name'] = { [Windows.Clipboard]::SetText($this.Tag.Name); Set-Status "Copied: $($this.Tag.Name)" }
    $b.ContextMenu = New-Menu $A $menu
    $b
}
function Update-UnList {
    $script:UnApps = @(Get-InstalledApps); $script:UnLoaded = $true
    if (-not $script:UnSort) { $script:UnSort = 'Name' }
    $ui.UnList.Children.Clear()
    foreach ($a in @($script:UnApps | Sort-Object $UnSorts[$script:UnSort], Name)) { [void]$ui.UnList.Children.Add((New-UnRow $a)) }
    Show-PillRow $ui.UnSortRow $UnSorts.Keys $script:UnSort { $script:UnSort = $this.Tag; Update-UnList }
    foreach ($b in $ui.UnSortRow.Children) { $b.Margin = '0,0,6,0' }
    Update-UnFilter
}
function Update-UnFilter {
    $q = $ui.TxtUnSearch.Text.Trim(); $ui.TxtUnSearchHint.Visibility = if ($q) { 'Collapsed' } else { 'Visible' }; $n = 0; $mb = 0
    foreach ($c in $ui.UnList.Children) { $on = -not $q -or "$($c.Tag.Name) $($c.Tag.Publisher)" -like "*$q*"; $c.Visibility = if ($on) { 'Visible' } else { 'Collapsed' }; if ($on) { $n++; $mb += [double]$c.Tag.SizeMB } }
    $ui.TxtUnCount.Text = "$n PROGRAM(S)$(if ($mb) { "   $([char]0xB7)   $((Format-Size ($mb * 1MB)).ToUpper())" })"
}
function Show-Uninst { if (-not $script:UnLoaded) { Update-UnList } }
function Set-LeftState([string]$Head, [string]$Sub, [bool]$Busy, [bool]$CanScan) {
    $ui.LeftCard.Visibility = 'Visible'; $ui.TxtLeftHead.Text = $Head; $ui.TxtLeftSub.Text = $Sub
    $ui.LeftBusy.Visibility = if ($Busy) { 'Visible' } else { 'Collapsed' }; $ui.BtnLeftScan.IsEnabled = $CanScan -and -not $Busy
    $ui.BtnLeftDelete.IsEnabled = -not $Busy -and @($ui.LeftList.Children | Where-Object { $_.IsChecked }).Count -gt 0; $ui.BtnLeftClose.IsEnabled = -not $Busy
    $ui.LeftCard.BringIntoView()
}
function Start-Uninstall($A, [switch]$Force) {
    if ($script:UnBusy) { Set-Status 'Finish the uninstall that is already running first.' $true; return }
    $q = if ($Force) { "Force remove $($A.Name)?`n`nIts uninstaller is skipped. Next you pick which of its files and registry entries to delete. Use this when the normal uninstall fails." }
         else { "Uninstall $($A.Name)?`n`nIts own uninstaller opens next. When it is done, Hype Tweaks looks for the files and registry entries it left behind." }
    if ((Show-Dialog $AppName $q @('Yes', 'No') $(if ($Force) { 'warn' } else { 'question' })) -ne 'Yes') { return }
    $script:UnCur = $A; $ui.LeftList.Children.Clear()
    if ($Force) { Start-LeftScan; return }
    $script:UnBusy = $true; Set-LeftState "Uninstalling $($A.Name)" 'Finish the steps in its uninstaller window.' $true $false
    Invoke-Bg { param($c) (Start-Process cmd.exe -ArgumentList "/c ""$c""" -WindowStyle Hidden -PassThru -Wait).ExitCode } ($A.Uninstall -replace '(?i)(msiexec(\.exe)?"?\s+)/I', '$1/X') {
        param($out) $script:UnBusy = $false
        if (Test-Path -LiteralPath $script:UnCur.Key) {   # some uninstallers hand off to another window and return at once
            Set-LeftState "$($script:UnCur.Name): uninstaller closed" 'If its window is still open, finish it first. Then scan for leftovers. If you cancelled, just close this.' $false $true
        } else { Start-LeftScan }
    }
}
function Start-LeftScan {
    $a = $script:UnCur; if (-not $a) { return }
    $script:UnBusy = $true; $ui.LeftList.Children.Clear(); Set-LeftState "Looking for leftovers of $($a.Name)" 'Checking Program Files, AppData, ProgramData, shortcuts and the registry...' $true $false
    Invoke-Bg $LeftoverWork (ConvertTo-Json (Get-LeftoverArgs $a @(Get-InstalledApps)) -Depth 4 -Compress) { param($out)
        $script:UnBusy = $false; $items = @(try { ($out | ConvertFrom-Json) | ForEach-Object { $_ } } catch { }) | Where-Object { $_ -and $_.Path }   # ForEach-Object: PowerShell 5 returns a JSON list as one item
        Show-Leftovers $items; Update-UnList
    }
}
function Show-Leftovers($Items) {
    $ui.LeftList.Children.Clear(); $Items = @($Items | ForEach-Object { $_ } | Where-Object { $_ -and $_.Path })
    foreach ($i in $Items) {
        $cb = New-Object Windows.Controls.CheckBox; $cb.IsChecked = $i.Sure -ne $false; $cb.Tag = $i; $cb.Margin = '0,0,0,6'; $cb.Foreground = '#D0D0D6'
        $cb.Content = "$(@{ Folder = 'Folder'; File = 'Shortcut'; Key = 'Registry' }[$i.Kind]):   $($i.Path)$(if ($i.Size) { "   ($(Format-Size $i.Size))" })$(if ($i.Sure -eq $false) { '   (shared name: check before deleting)' })"
        $cb.Add_Click({ $ui.BtnLeftDelete.IsEnabled = @($ui.LeftList.Children | Where-Object { $_.IsChecked }).Count -gt 0 })
        [void]$ui.LeftList.Children.Add($cb)
    }
    $n = $Items.Count; $name = $script:UnCur.Name
    if ($n) { Set-LeftState "$n leftover(s) from $name" 'Untick anything you want to keep. Folders go to the Recycle Bin; registry keys are backed up first.' $false $true }
    else { Set-LeftState "$name is fully removed" 'No leftover files or registry entries were found.' $false $true }
}
$ui.BtnLeftScan.Add_Click({ Start-LeftScan })
$ui.BtnLeftClose.Add_Click({ $ui.LeftCard.Visibility = 'Collapsed'; $ui.LeftList.Children.Clear(); $script:UnCur = $null })
$ui.BtnLeftDelete.Add_Click({
    $sel = @($ui.LeftList.Children | Where-Object { $_.IsChecked } | ForEach-Object { $_.Tag }); if (-not $sel) { return }
    if ((Show-Dialog $AppName "Delete $($sel.Count) leftover(s) of $($script:UnCur.Name)?`n`nFolders and shortcuts go to the Recycle Bin. Registry keys are saved to a .reg backup first, in Hype Tweaks' data folder." @('Delete', 'Cancel') 'warn') -ne 'Delete') { return }
    $bk = Join-Path $DataDir "Uninstall backups\$(("$($script:UnCur.Name)" -replace '[\\/:*?"<>|]', '_').Trim()) $(Get-Date -Format 'yyyy-MM-dd HHmm')"
    $script:UnBusy = $true; Set-LeftState "Deleting leftovers of $($script:UnCur.Name)" '' $true $false
    Invoke-Bg $LeftDelWork (ConvertTo-Json @{ Items = $sel; Recycle = $true; Backup = $bk } -Depth 4 -Compress) { param($out)
        $script:UnBusy = $false; $d, $f = "$out" -split '\|', 2; $fails = @("$f" -split ';' | Where-Object { $_ })
        $ui.LeftList.Children.Clear()
        foreach ($x in $fails) { [void]$ui.LeftList.Children.Add((New-Object Windows.Controls.TextBlock -Property @{ Text = "Could not delete (in use or protected): $x"; Foreground = '#FFB3BC'; TextWrapping = 'Wrap'; Margin = '0,0,0,4' })) }
        Set-LeftState "Removed $d leftover(s) of $($script:UnCur.Name)" $(if ($fails) { "$($fails.Count) could not be deleted. Close the program if it is still running, or restart and scan again." } else { 'All done. Deleted folders can be restored from the Recycle Bin.' }) $false $true
        Update-UnList; Set-Status "Uninstaller: removed $d leftover(s)."
    }
})
$ui.BtnUnRefresh.Add_Click({ Update-UnList; Set-Status 'Program list refreshed.' })
$ui.TxtUnSearch.Add_TextChanged({ Update-UnFilter })

# ---------------------------------------------------------------- tool downloads (links only: the browser opens the official page)
$ToolLinks = @(   # name, what it is for, official page, winget id
    ,@('HWiNFO64', 'Every temperature, clock, voltage and fan sensor in your PC. The best way to spot thermal throttling.', 'https://www.hwinfo.com/download/', 'REALiX.HWiNFO')
    ,@('CPU-Z', 'Shows your exact CPU, motherboard and RAM, including whether XMP / EXPO memory speed is on.', 'https://www.cpuid.com/softwares/cpu-z.html', 'CPUID.CPU-Z')
    ,@('GPU-Z', 'Graphics card details, clocks and sensors. Confirms PCIe link speed and Resizable BAR.', 'https://www.techpowerup.com/gpuz/', 'TechPowerUp.GPU-Z')
    ,@('OCCT', 'Stability and stress tests for CPU, GPU, RAM and power supply. Use it after overclocking or to hunt crashes.', 'https://www.ocbase.com/download', 'OCBase.OCCT.Personal')
    ,@('MSI Afterburner', 'GPU overclocking, fan curves and the in-game FPS / frame-time overlay. Works with any brand of GPU.', 'https://www.msi.com/Landing/afterburner/graphics-cards', 'Guru3D.Afterburner')
    ,@('FanControl', 'Custom fan curves for case and CPU fans on most motherboards, tied to any temperature (CPU, GPU, ...). Free and open source.', 'https://getfancontrol.com/', 'Rem0o.FanControl')
    ,@('CrystalDiskInfo', 'Health (S.M.A.R.T.) and temperature of your SSDs and hard drives. Warns you before a drive fails.', 'https://crystalmark.info/en/software/crystaldiskinfo/', 'CrystalDewWorld.CrystalDiskInfo')
    ,@('CrystalDiskMark', 'Measures how fast your drives really are. Check that your NVMe runs at its rated speed.', 'https://crystalmark.info/en/software/crystaldiskmark/', 'CrystalDewWorld.CrystalDiskMark')
    ,@('DDU', 'Display Driver Uninstaller: completely removes GPU drivers before a clean reinstall. Fixes most driver problems. Run it in Safe Mode.', 'https://www.wagnardsoft.com/display-driver-uninstaller-DDU-', 'Wagnardsoft.DisplayDriverUninstaller')
    ,@('NVCleanstall', 'Installs NVIDIA drivers without the extras (telemetry, unused parts). Lighter driver, same performance.', 'https://www.techpowerup.com/nvcleanstall/', 'TechPowerUp.NVCleanstall')
    ,@('Autoruns', 'Microsoft Sysinternals tool showing everything that starts with Windows, far beyond Task Manager.', 'https://learn.microsoft.com/en-us/sysinternals/downloads/autoruns', 'Microsoft.Sysinternals.Autoruns')
    ,@('Process Explorer', 'Microsoft''s much more detailed Task Manager: see exactly what each process loads and uses.', 'https://learn.microsoft.com/en-us/sysinternals/downloads/process-explorer', 'Microsoft.Sysinternals.ProcessExplorer')
    ,@('Bulk Crap Uninstaller', 'Removes many programs at once, including their leftover files and registry entries.', 'https://www.bcuninstaller.com/', 'Klocman.BulkCrapUninstaller')
    ,@('Everything', 'Finds any file on your PC instantly as you type. Far faster than Windows search.', 'https://www.voidtools.com/', 'voidtools.Everything')
    ,@('PowerToys', 'Microsoft''s power-user extras: window layouts, color picker, keyboard remapping, quick launcher and more.', 'https://learn.microsoft.com/en-us/windows/powertoys/', 'Microsoft.PowerToys')
    ,@('ShareX', 'Screenshots and screen recording with instant upload, annotations and GIFs.', 'https://getsharex.com/', 'ShareX.ShareX')
)
# winget install queue: one install at a time (winget cannot run two at once), each button shows its own progress
$script:DlQueue = New-Object Collections.Queue; $script:DlBusy = $false; $script:DlHave = @{}
function Set-DlButton($Btn, [string]$State) {
    $Btn.Content = @{ Install = 'Install'; Queued = 'Queued'; Installing = 'Installing...'; Installed = "$([char]0x2713) Installed"; Retry = 'Retry' }[$State]
    $Btn.IsEnabled = $State -in 'Install', 'Retry'; $Btn.Opacity = if ($State -eq 'Installed') { 0.7 } else { 1 }
}
function Start-AppInstall($Btn) {
    if (-not (Get-Command winget.exe -ErrorAction SilentlyContinue)) { Set-Status 'winget is missing: install "App Installer" from the Microsoft Store first.' $true; return }
    Set-DlButton $Btn 'Queued'; $script:DlQueue.Enqueue($Btn); Step-AppInstall
}
function Step-AppInstall {
    if ($script:DlBusy -or -not $script:DlQueue.Count) { return }
    $b = $script:DlQueue.Dequeue(); $script:DlBusy = $true; $script:DlJob = $b; Set-DlButton $b 'Installing'
    $id = $b.Tag.Id; Set-Status "Installing $($b.Tag.Name)... ($($script:DlQueue.Count) more in the queue)"
    Invoke-Bg $WingetWork "install --id $id -e --source $($b.Tag.Src) --accept-package-agreements --accept-source-agreements --disable-interactivity --silent" {
        param($out)
        $b = $script:DlJob; $script:DlBusy = $false
        $ok = $out -match '^EXIT (0|-1978335189|-1978335135)' -or $out -match 'Successfully installed|already installed'   # 0x8A15002B / 0x8A150061: nothing newer, already there
        if ($ok) { Set-DlButton $b 'Installed'; $script:DlHave[$b.Tag.Id] = $true; Set-Status "$($b.Tag.Name) installed." }
        else { Set-DlButton $b 'Retry'; Set-Status "Could not install $($b.Tag.Name): $(@($out -split "`n" | Where-Object { $_ -match '\w' -and $_ -notmatch '^EXIT' })[-1])" $true }
        Step-AppInstall
    }
}
function New-DlButton($Name, $Id, $Src = 'winget') {
    $b = New-Object Windows.Controls.Button; $b.Style = $Window.FindResource('Btn'); $b.Margin = 0; $b.MinWidth = 100
    $b.Tag = @{ Name = $Name; Id = $Id; Src = $Src }; Set-DlButton $b $(if ($script:DlHave[$Id]) { 'Installed' } else { 'Install' })
    $b.Add_Click({ Start-AppInstall $this }); $script:DlButtons += $b; $b
}
$script:DlButtons = @()
foreach ($t in $ToolLinks) {
    $web = New-Object Windows.Controls.Button; $web.Content = 'Website'; $web.Style = $Window.FindResource('Ghost'); $web.Margin = New-Object Windows.Thickness 0, 0, 8, 0; $web.Tag = $t[2]; $web.ToolTip = $t[2]
    $web.Add_Click({ Start-Process explorer.exe $this.Tag })   # via Explorer so the browser opens as you, not as administrator
    $row = New-Object Windows.Controls.StackPanel; $row.Orientation = 'Horizontal'; [void]$row.Children.Add($web); [void]$row.Children.Add((New-DlButton $t[0] $t[3]))
    $card = New-Card $t[0] $t[1] @() $row; $card.Margin = New-Object Windows.Thickness 5, 0, 5, 10
    [void]$ui.ToolGrid.Children.Add($card)
}
$Downloads = [ordered]@{   # category -> name, winget id, logo color, logo letters[, source]
    'Gaming' = @(@('Steam', 'Valve.Steam', '#1B2838', 'S'), @('Epic Games', 'EpicGames.EpicGamesLauncher', '#2A2A2A', 'E'), @('Battle.net', 'Blizzard.BattleNet', '#148EFF', 'B'),
                 @('EA app', 'ElectronicArts.EADesktop', '#FF4747', 'EA'), @('Ubisoft Connect', 'Ubisoft.Connect', '#0070FF', 'U'), @('GOG Galaxy', 'GOG.Galaxy', '#86328A', 'G'),
                 @('Xbox app', '9MV0B5HZVK9Z', '#107C10', 'X', 'msstore'), @('Playnite', 'Playnite.Playnite', '#5A3FD6', 'P'))
    'Chat & social' = @(@('Discord', 'Discord.Discord', '#5865F2', 'D'), @('Telegram', 'Telegram.TelegramDesktop', '#2AABEE', 'T'), @('WhatsApp', '9NKSQGP7F2NH', '#25D366', 'W', 'msstore'), @('Zoom', 'Zoom.Zoom', '#2D8CFF', 'Z'))
    'Browsers' = @(@('Google Chrome', 'Google.Chrome', '#4285F4', 'C'), @('Firefox', 'Mozilla.Firefox', '#FF7139', 'F'), @('Brave', 'Brave.Brave', '#FB542B', 'B'), @('Opera GX', 'Opera.OperaGX', '#FA1E4E', 'GX'))
    'Media & recording' = @(@('Spotify', '9NCBCSZSJRSB', '#1DB954', 'S', 'msstore'), @('VLC', 'VideoLAN.VLC', '#FF8800', 'V'), @('OBS Studio', 'OBSProject.OBSStudio', '#302E31', 'O'), @('Medal', 'MedalB.V.Medal', '#FFB800', 'M'))
    'Drivers & runtimes' = @(@('NVIDIA App', 'XP8CLZL93F5Z4P', '#76B900', 'N', 'msstore'), @('AMD Software', 'AMD.AMDSoftwareCloudEdition', '#ED1C24', 'A'), @('Visual C++ runtimes', 'Microsoft.VCRedist.2015+.x64', '#68217A', 'C++'),
                             @('DirectX runtime', 'Microsoft.DirectX', '#2F2F2F', 'DX'), @('.NET 8 Desktop', 'Microsoft.DotNet.DesktopRuntime.8', '#512BD4', '.N'))
    'Mice, keyboards & RGB' = @(@('Logitech G HUB', 'Logitech.GHUB', '#00B8FC', 'G'), @('Razer Synapse', 'RazerInc.RazerInstaller.Synapse4', '#44D62C', 'R'), @('SteelSeries GG', 'SteelSeries.GG', '#FF5200', 'SS'), @('Corsair iCUE', 'Corsair.iCUE.5', '#ECE81A', 'iC'))
    'Utilities' = @(@('7-Zip', '7zip.7zip', '#3A3A3A', '7z'), @('Notepad++', 'Notepad++.Notepad++', '#90E59A', 'N+'), @('VS Code', 'Microsoft.VisualStudioCode', '#007ACC', '<>'), @('Parsec', 'Parsec.Parsec', '#7A5CFF', 'P'))
}
function Show-Downloads {
    $ui.DlList.Children.Clear()
    foreach ($cat in $Downloads.Keys) {
        $h = New-Object Windows.Controls.TextBlock; $h.Text = $cat.ToUpper(); $h.Style = $Window.FindResource('Label'); $h.Margin = New-Object Windows.Thickness 2, 12, 0, 6
        [void]$ui.DlList.Children.Add($h)
        $g = New-Object Windows.Controls.Primitives.UniformGrid; $g.Columns = 4; $g.Margin = New-Object Windows.Thickness -5, 0, -5, 0
        foreach ($a in $Downloads[$cat]) {
            $tile = [HT.Theme]::Parse(@"
<Border Margin="5" CornerRadius="14" Background="#111113" BorderBrush="#232327" BorderThickness="1.5" Padding="14,12" xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation">
  <StackPanel><StackPanel Orientation="Horizontal">
    <Border Width="38" Height="38" CornerRadius="10" Background="$($a[2])"><TextBlock Text="$(ConvertTo-XmlText $a[3])" Foreground="White" FontWeight="Bold" FontSize="14" HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
    <TextBlock Text="$(ConvertTo-XmlText $a[0])" FontWeight="SemiBold" Foreground="#EDEDEF" VerticalAlignment="Center" Margin="10,0,0,0" TextTrimming="CharacterEllipsis" MaxWidth="120"/></StackPanel>
    <ContentControl Margin="0,10,0,0"/></StackPanel>
</Border>
"@)
            $tile.Child.Children[1].Content = New-DlButton $a[0] $a[1] $(if ($a.Count -gt 4) { $a[4] } else { 'winget' })
            [void]$g.Children.Add($tile)
        }
        [void]$ui.DlList.Children.Add($g)
    }
}
# Recommended Apps: name, why, winget id ('' = website only), website, logo color, letters, best pick[, source]
$RecApps = [ordered]@{
    'Browsers' = @(
        @('Brave', 'Fast Chromium browser with a strong built-in ad and tracker blocker. Chrome extensions work. Uses less RAM in the background than Chrome.', 'Brave.Brave', 'https://brave.com', '#FB542B', 'B', $true),
        @('Firefox', 'Not built on Chrome, with the best privacy controls and full uBlock Origin support. A good pick if you want to avoid Google.', 'Mozilla.Firefox', 'https://www.mozilla.org/firefox', '#FF7139', 'F', $false),
        @('Opera GX', 'Made for gamers: caps how much CPU, RAM and network the browser may use while you play, plus Twitch and Discord in the sidebar.', 'Opera.OperaGX', 'https://www.opera.com/gx', '#FA1E4E', 'GX', $false),
        @('Google Chrome', 'The most common browser, with the best site support and syncing with your Google account. Heavier on RAM.', 'Google.Chrome', 'https://www.google.com/chrome', '#4285F4', 'C', $false))
    'Game launchers' = @(
        @('Steam', 'The biggest PC game store: sales, Workshop mods, Remote Play, controller support and the Steam overlay.', 'Valve.Steam', 'https://store.steampowered.com', '#1B2838', 'S', $true),
        @('Epic Games', 'Free games every week, plus Fortnite, Rocket League and Epic exclusives.', 'EpicGames.EpicGamesLauncher', 'https://store.epicgames.com', '#2A2A2A', 'E', $false),
        @('Playnite', 'One library for all your launchers (Steam, Epic, GOG, Xbox, EA and more), with no ads. Free and open source.', 'Playnite.Playnite', 'https://playnite.link', '#5A3FD6', 'P', $false),
        @('GOG Galaxy', 'Games with no DRM that you keep forever, and Galaxy can show your other launchers too.', 'GOG.Galaxy', 'https://www.gog.com/galaxy', '#86328A', 'G', $false),
        @('Heroic', 'A lighter, open source launcher for your Epic, GOG and Amazon games.', 'HeroicGamesLauncher.HeroicGamesLauncher', 'https://heroicgameslauncher.com', '#0F1C2E', 'H', $false))
    'Discord' = @(
        @('Discord', 'Voice and text chat for gaming. Hype Tweaks can show what you are playing on your profile (Settings > Discord status).', 'Discord.Discord', 'https://discord.com', '#5865F2', 'D', $true),
        @('Vencord', 'Adds plugins and themes to Discord. Note: Discord''s rules do not allow modified clients, so use it at your own risk.', 'Vendicated.Vencord', 'https://vencord.dev', '#EC9FC4', 'V', $false))
    'Recording & streaming' = @(
        @('OBS Studio', 'The standard for streaming and recording. Free, no watermark, works with every streaming site.', 'OBSProject.OBSStudio', 'https://obsproject.com', '#302E31', 'O', $true),
        @('Medal', 'Saves your best moments with one key and makes clips easy to share. Very light on FPS.', 'MedalB.V.Medal', 'https://medal.tv', '#FFB800', 'M', $false),
        @('ShareX', 'Screenshots, screen recordings and GIFs with a hotkey, plus editing and uploading. Free and open source.', 'ShareX.ShareX', 'https://getsharex.com', '#2E86DE', 'SX', $false))
    'Performance & monitoring' = @(
        @('MSI Afterburner', 'GPU overclocking, fan curves and the well-known in-game stats overlay. Works with any brand of graphics card.', 'Guru3D.Afterburner', 'https://www.msi.com/Landing/afterburner', '#C8102E', 'AB', $true),
        @('HWiNFO', 'Every sensor in your PC: temps, clocks, voltages and power. The best tool to find what is overheating.', 'REALiX.HWiNFO', 'https://www.hwinfo.com', '#1E5AA8', 'HW', $false),
        @('Process Lasso', 'Keeps background apps from stealing CPU time from your game, and sets priorities that stay.', 'BitSum.ProcessLasso', 'https://bitsum.com', '#3B6EA8', 'PL', $false),
        @('CrystalDiskInfo', 'Checks your drives'' health so you get a warning before one fails.', 'CrystalDewWorld.CrystalDiskInfo', 'https://crystalmark.info', '#4AA3DF', 'CD', $false),
        @('DDU', 'Display Driver Uninstaller: removes graphics drivers completely before a clean install. Fixes many crashes and stutters.', 'Wagnardsoft.DisplayDriverUninstaller', 'https://www.wagnardsoft.com', '#5A5A5A', 'DDU', $false))
    'Audio' = @(
        @('EarTrumpet', 'A much better volume mixer in the taskbar: set each app''s volume and output device in two clicks.', 'File-New-Project.EarTrumpet', 'https://eartrumpet.app', '#3A7BD5', 'ET', $true),
        @('Voicemeeter', 'Mix your mic, game and music, and send them to different outputs. Good for streaming.', 'VB-Audio.Voicemeeter', 'https://vb-audio.com/Voicemeeter', '#2A2A2A', 'VM', $false),
        @('Spotify', 'Music while you play. Control it from the Spotify page in Hype Tweaks or with its hotkeys.', 'Spotify.Spotify', 'https://www.spotify.com', '#1DB954', 'S', $false))
    'Everyday tools' = @(
        @('PowerToys', 'Free tools from Microsoft: window layouts, a color picker, a quick launcher, image resizing and more.', 'Microsoft.PowerToys', 'https://learn.microsoft.com/windows/powertoys', '#2B2B2B', 'PT', $true),
        @('Everything', 'Finds any file on your PC instantly as you type. Far faster than Windows search.', 'voidtools.Everything', 'https://www.voidtools.com', '#F28C28', 'E', $false),
        @('7-Zip', 'Opens zip, rar, 7z and almost every other archive. Free, light and no ads.', '7zip.7zip', 'https://www.7-zip.org', '#3A3A3A', '7z', $false),
        @('Bitwarden', 'A free password manager that works in every browser and on your phone.', 'Bitwarden.Bitwarden', 'https://bitwarden.com', '#175DDC', 'BW', $false),
        @('VLC', 'Plays any video or audio file without extra codecs.', 'VideoLAN.VLC', 'https://www.videolan.org', '#FF8800', 'V', $false),
        @('Parsec', 'Play your PC games remotely or with friends over the internet, with very low lag.', 'Parsec.Parsec', 'https://parsec.app', '#7A5CFF', 'P', $false))
}
function Show-RecApps {
    if ($ui.AppsList.Children.Count) { return }
    foreach ($cat in $RecApps.Keys) {
        [void]$ui.AppsList.Children.Add((New-Object Windows.Controls.TextBlock -Property @{ Text = $cat.ToUpper(); Style = $Window.FindResource('H2') }))
        $g = New-Object Windows.Controls.Primitives.UniformGrid -Property @{ Columns = 2; Margin = '-5,0' }
        foreach ($a in $RecApps[$cat]) {
            $card = [HT.Theme]::Parse(@"
<Border Margin="5" CornerRadius="14" Background="#111113" BorderBrush="$(if ($a[6]) { '#FF2E4A' } else { '#232327' })" BorderThickness="1.5" Padding="16,14" xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation">
  <Grid><Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
    <StackPanel Orientation="Horizontal">
      <Border Width="40" Height="40" CornerRadius="10" Background="$($a[4])"><TextBlock Text="$(ConvertTo-XmlText $a[5])" Foreground="White" FontWeight="Bold" FontSize="13" HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
      <StackPanel Margin="12,0,0,0" VerticalAlignment="Center"><TextBlock Text="$(ConvertTo-XmlText $a[0])" FontWeight="SemiBold" FontSize="14.5" Foreground="#EDEDEF"/>
        $(if ($a[6]) { '<Border Background="#3A0D14" CornerRadius="5" Padding="6,1" HorizontalAlignment="Left" Margin="0,3,0,0"><TextBlock Text="BEST PICK" FontSize="10" FontWeight="Bold" Foreground="#FF4A62"/></Border>' })</StackPanel></StackPanel>
    <TextBlock Grid.Row="1" Text="$(ConvertTo-XmlText $a[1])" TextWrapping="Wrap" FontSize="12.5" Foreground="#9A9AA2" Margin="0,10,0,12"/>
    <StackPanel Grid.Row="2" Orientation="Horizontal"><ContentControl/><Button Content="Website" Margin="8,0,0,0"/></StackPanel>
  </Grid>
</Border>
"@)
            $row = $card.Child.Children[2]
            if ($a[2]) { $row.Children[0].Content = New-DlButton $a[0] $a[2] $(if ($a.Count -gt 7) { $a[7] } else { 'winget' }) }
            $web = $row.Children[1]; $web.Style = $Window.FindResource('Ghost'); $web.Tag = $a[3]; $web.Add_Click({ Start-Process $this.Tag })
            [void]$g.Children.Add($card)
        }
        [void]$ui.AppsList.Children.Add($g)
    }
}
# which ones are installed: winget export lists every installed app winget knows (takes ~15 s, so once per session, in the background)
function Update-DlInstalled {
    if ($script:DlChecked -or -not (Get-Command winget.exe -ErrorAction SilentlyContinue)) { return }
    $script:DlChecked = $true; $ui.TxtDlState.Text = 'Checking what is already installed...'
    $script:DlExport = Join-Path $env:TEMP "hypetweaks-apps-$PID.json"
    Invoke-Bg $WingetWork "export -o `"$script:DlExport`" --accept-source-agreements --disable-interactivity" {
        param($out)
        try { foreach ($src in (Get-Content $script:DlExport -Raw -ErrorAction Stop | ConvertFrom-Json).Sources) { foreach ($pk in $src.Packages) { $script:DlHave[$pk.PackageIdentifier] = $true } } } catch { }
        Remove-Item $script:DlExport -ErrorAction SilentlyContinue
        foreach ($b in $script:DlButtons) { if ($script:DlHave[$b.Tag.Id] -and $b.IsEnabled) { Set-DlButton $b 'Installed' } }
        $ui.TxtDlState.Text = "$(@($script:DlButtons | Where-Object { $script:DlHave[$_.Tag.Id] }).Count) of $($script:DlButtons.Count) already installed"
    }
}
Show-Downloads
$ui.BtnWinUtil.Add_Click({
    if ((Show-Dialog 'Launch Chris Titus Tech WinUtil?' "This downloads and runs the latest WinUtil script from christitus.com in a new PowerShell window, as administrator. It is a separate, third-party tool: changes you make there are not tracked by Hype Tweaks' undo." @('Launch', 'Cancel') 'info') -ne 'Launch') { return }
    Start-Process powershell.exe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', 'irm https://christitus.com/win | iex'
    Set-Status 'WinUtil is starting in its own window (it can take a few seconds to appear).'
})
$ui.BtnWinUtilWeb.Add_Click({ Start-Process explorer.exe 'https://github.com/ChrisTitusTech/winutil' })

# ---------------------------------------------------------------- link to MP3 / MP4: yt-dlp, with FFmpeg and Deno (YouTube needs a JS runtime)
# Kept in the app's own folder, downloaded from each project's GitHub releases and checked against their published SHA-256:
# no winget, so it works the same in the admin app as anywhere else.
$MediaDir = Join-Path $DataDir 'yt-dlp'
$MediaParts = @(   # Test: the file that marks it done (written last); Keep: which zip entries to keep
    @{ Test = 'yt-dlp.exe'; MB = 22; Url = 'https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp.exe'; Sums = 'https://github.com/yt-dlp/yt-dlp/releases/latest/download/SHA2-256SUMS' }
    @{ Test = 'deno.exe'; MB = 42; Keep = '^deno\.exe$'; Url = 'https://github.com/denoland/deno/releases/latest/download/deno-x86_64-pc-windows-msvc.zip'; Sums = 'https://github.com/denoland/deno/releases/latest/download/deno-x86_64-pc-windows-msvc.zip.sha256sum' }
    @{ Test = 'ffmpeg.exe'; MB = 88; Keep = '/bin/[^/]+$'; Url = 'https://github.com/yt-dlp/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl-shared.zip'; Sums = 'https://github.com/yt-dlp/FFmpeg-Builds/releases/download/latest/checksums.sha256' }
)
function Test-MediaReady([string]$Dir = $MediaDir) { -not @($MediaParts | Where-Object { -not (Test-Path (Join-Path $Dir $_.Test)) }).Count }
function Get-DownloadsDir {
    $d = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' -ErrorAction SilentlyContinue).'{374DE290-123F-4565-9164-39C4925E467B}'
    if ($d) { [Environment]::ExpandEnvironmentVariables($d).TrimEnd('\') } else { Join-Path $env:USERPROFILE 'Downloads' }
}
function Get-MediaArgs([string]$Url, [string]$Kind, [string]$Dir) {   # $null for anything that is not a plain web link: it goes into a command line
    if ($Url -notmatch '^https?://[^\s"\\]+$' -or $Dir -match '["]') { return }
    $fmt = if ($Kind -eq 'mp3') { '-x --audio-format mp3 --audio-quality 0' } else { '-S "vcodec:h264,res,acodec:aac" --merge-output-format mp4 --remux-video mp4' }   # H.264 + AAC plays everywhere
    # --encoding utf-8: else non-English titles come back garbled and the saved file is not found
    "$fmt --encoding utf-8 --embed-metadata --no-playlist --newline --no-colors --progress --print after_move:filepath -P ""$Dir"" -o ""%(title).150B.%(ext)s"" -- $Url"
}
function Get-SumFor([string]$Sums, [string]$Name) {   # the SHA-256 listed for $Name; a one-file list (Deno's) has just the one
    $m = [regex]::Match($Sums, "(?im)^([0-9a-f]{64})\s+\*?$([regex]::Escape($Name))\s*$")
    if ($m.Success) { $m.Groups[1].Value } elseif (@([regex]::Matches($Sums, '\b[0-9a-fA-F]{64}\b')).Count -eq 1) { [regex]::Match($Sums, '\b[0-9a-fA-F]{64}\b').Value }
}
$MediaWork = { param($h)
    $ErrorActionPreference = 'Stop'
    if ($h.Setup) {
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            . ([scriptblock]::Create($h.SumFn))
            [void](New-Item -ItemType Directory -Force $h.Dir)
            $need = @($h.Parts | Where-Object { -not (Test-Path (Join-Path $h.Dir $_.Test)) }); $total = ($need | ForEach-Object { $_.MB } | Measure-Object -Sum).Sum; $done = 0
            foreach ($pt in $need) {
                $name = $pt.Url.Split('/')[-1]; $tmp = Join-Path $h.Dir "$name.download"; $h.Stage = 'Setting up (one time, about 150 MB)'
                try {
                    $rq = [Net.WebRequest]::Create($pt.Url); $rq.UserAgent = 'HypeTweaks'; $rs = $rq.GetResponse(); $len = $rs.ContentLength
                    $in = $rs.GetResponseStream(); $out = [IO.File]::Create($tmp); $buf = New-Object byte[] 262144; $n = 0L
                    try { while (($r = $in.Read($buf, 0, $buf.Length)) -gt 0) { if ($h.Cancel) { throw 'cancelled' }; $out.Write($buf, 0, $r); $n += $r; if ($len -gt 0) { $h.Pct = 100 * ($done + $pt.MB * $n / $len) / $total } } }
                    finally { $out.Close(); $in.Close(); $rs.Close() }
                    $wc = New-Object Net.WebClient; $wc.Headers['User-Agent'] = 'HypeTweaks'; $want = Get-SumFor $wc.DownloadString($pt.Sums) $name
                    if (-not $want -or (Get-FileHash $tmp -Algorithm SHA256).Hash -ne $want) { throw "$name did not match its published checksum" }
                    if ($pt.Keep) {
                        $z = [IO.Compression.ZipFile]::OpenRead($tmp)
                        try { foreach ($e in @($z.Entries | Where-Object { $_.Name -and $_.FullName -match $pt.Keep } | Sort-Object { $_.Name -eq $pt.Test })) { [IO.Compression.ZipFileExtensions]::ExtractToFile($e, (Join-Path $h.Dir $e.Name), $true) } }
                        finally { $z.Dispose() }
                        if (-not (Test-Path (Join-Path $h.Dir $pt.Test))) { throw "$name did not contain $($pt.Test)" }
                    } else { Move-Item $tmp (Join-Path $h.Dir $pt.Test) -Force }
                } finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
                $done += $pt.MB
            }
        } catch { if ($h.Cancel) { return "EXIT 1`nERROR: cancelled" }; return "EXIT 1`nERROR: setup failed: $($_.Exception.Message)" }
        $h.Pct = 0
    }
    $run = { param($a)
        $psi = New-Object Diagnostics.ProcessStartInfo (Join-Path $h.Dir 'yt-dlp.exe'), $a
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
        $psi.EnvironmentVariables['PATH'] = "$($h.Dir);$($psi.EnvironmentVariables['PATH'])"   # yt-dlp finds FFmpeg and Deno next to it
        $p = [Diagnostics.Process]::Start($psi); $h.Proc = $p; $err = $p.StandardError.ReadToEndAsync()
        while ($null -ne ($l = $p.StandardOutput.ReadLine())) {
            if ($l -match '^\[download\]\s+([\d.]+)%') { $h.Pct = [double]$Matches[1]; $h.Stage = if ($h.Pct -ge 100) { 'Saving' } else { 'Downloading' } }
            elseif ($l -match '^([A-Za-z]:|\\\\).+\.(mp3|mp4)$') { $h.File = $l }   # the --print after_move path; \\server shares too
        }
        $p.WaitForExit(); @{ Code = $p.ExitCode; Err = $err.Result }
    }
    $h.Stage = 'Starting'; $r = & $run $h.Args
    if ($r.Code -ne 0 -and -not $h.Cancel -and $r.Err -notmatch 'Unsupported URL|Private video|unavailable|not available|404|Sign in') {   # sites change often: a newer yt-dlp usually fixes it
        $h.Stage = 'Updating yt-dlp'; [void](& $run '-U'); $h.Pct = 0; $r = & $run $h.Args
    }
    "EXIT $($r.Code)`n$(@($r.Err -split "`n" | Where-Object { $_ -match '^ERROR' })[-1])"
}
function Start-MediaDownload([string]$Kind) {
    if ($script:MediaJob) { return }
    $dir = Get-DownloadsDir; $a = Get-MediaArgs $ui.TxtMediaUrl.Text.Trim() $Kind $dir
    if (-not $a) { Set-Status 'Paste a full link that starts with https://' $true; return }
    $script:MediaJob = [hashtable]::Synchronized(@{ Dir = $MediaDir; Parts = $MediaParts; Setup = -not (Test-MediaReady); SumFn = "function Get-SumFor {$((Get-Command Get-SumFor).Definition)}"
        Args = $a; Pct = 0; Stage = 'Starting'; Kind = $Kind.ToUpper(); Out = $dir; T0 = Get-Date })
    $ui.BtnMp3.IsEnabled = $ui.BtnMp4.IsEnabled = $false; $ui.BtnMediaCancel.Visibility = 'Visible'; $ui.MediaBar.Value = 0; $ui.MediaBar.Visibility = 'Visible'
    $script:MediaTimer.Start()
    Invoke-Bg $MediaWork $script:MediaJob {
        param($out)
        $h = $script:MediaJob; $script:MediaJob = $null; $script:MediaTimer.Stop()
        $ui.BtnMp3.IsEnabled = $ui.BtnMp4.IsEnabled = $true; $ui.BtnMediaCancel.Visibility = 'Collapsed'; $ui.MediaBar.Visibility = 'Collapsed'
        if ($h.Cancel) {   # yt-dlp's leftovers: .part / .ytdl and the separate video and audio pieces (title.f137.mp4)
            Get-ChildItem -LiteralPath $h.Out -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $h.T0 -and $_.Name -match '\.(part|ytdl)$|\.f\d+\.\w+(\.part)?$' } | Remove-Item -ErrorAction SilentlyContinue
            $ui.TxtMedia.Text = 'Cancelled.'; Set-Status 'Download cancelled.'
        }
        elseif ($out -match '^EXIT 0' -and $h.File -and (Test-Path -LiteralPath $h.File)) {
            $script:MediaLast = $h.File; $ui.TxtMedia.Text = "Saved: $($h.File)"; $ui.TxtMediaUrl.Text = ''; Set-Status "$($h.Kind) saved to $(Split-Path $h.File)."
        } else {
            $why = "$(@($out -split "`n" | Where-Object { $_ -match '^ERROR' })[-1])" -replace '^ERROR:\s*(\[[^\]]+\]\s*)?'; if (-not $why) { $why = 'yt-dlp could not get this link.' }
            $ui.TxtMedia.Text = "Could not download: $why"; Set-Status "$($h.Kind) failed: $why" $true
        }
    }
}
$ui.TxtMedia.Text = "Files save to $(Get-DownloadsDir)$(if (-not (Test-MediaReady)) { '. The first download sets up yt-dlp, FFmpeg and Deno (about 150 MB, one time).' })"
$script:MediaTimer = New-Object Windows.Threading.DispatcherTimer -Property @{ Interval = [TimeSpan]::FromMilliseconds(250) }
$script:MediaTimer.Add_Tick({ $h = $script:MediaJob; if (-not $h) { return }; $ui.MediaBar.Value = $h.Pct; $ui.TxtMedia.Text = "$($h.Stage)... $(if ($h.Stage -match '^(Downloading|Setting)') { "$([int]$h.Pct)%" })" })
$ui.BtnMp3.Add_Click({ Start-MediaDownload 'mp3' })
$ui.BtnMp4.Add_Click({ Start-MediaDownload 'mp4' })
$ui.TxtMediaUrl.Add_KeyDown({ if ($_.Key -eq 'Return') { Start-MediaDownload 'mp4' } })
$ui.BtnMediaCancel.Add_Click({ $h = $script:MediaJob; if ($h) { $h.Cancel = $true; if ($h.Proc) { & taskkill.exe /PID $h.Proc.Id /T /F 2>&1 | Out-Null } } })
$ui.BtnMediaFolder.Add_Click({ if ($script:MediaLast -and (Test-Path -LiteralPath $script:MediaLast)) { Start-Process explorer.exe "/select,""$script:MediaLast""" } else { Start-Process explorer.exe (Get-DownloadsDir) } })

# ---------------------------------------------------------------- license window + settings page
# Separate window, shown before the app opens; borrows the app's styles, hence DynamicResource.
$KeyXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Hype Tweaks" Width="580" SizeToContent="Height" WindowStartupLocation="CenterScreen" WindowStyle="None" AllowsTransparency="True"
        Background="Transparent" ResizeMode="NoResize" FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="13.5" Foreground="#E8EAF0" UseLayoutRounding="True">
 <Border x:Name="Frame" Margin="28" CornerRadius="20" BorderBrush="#2A2A2F" BorderThickness="1" Padding="32,26,32,28">
  <Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="1,1"><GradientStop Color="#1C1C1F" Offset="0"/><GradientStop Color="#111113" Offset="0.5"/><GradientStop Color="#0B0B0C" Offset="1"/></LinearGradientBrush></Border.Background>
  
  <StackPanel>
   <StackPanel Orientation="Horizontal">
    <Border Width="30" Height="30" CornerRadius="8" Background="#0E0E10" BorderBrush="#3A0D14" BorderThickness="1">
     <Viewbox Margin='5.5'><Canvas Width='24' Height='24'><Rectangle Canvas.Left='1' Canvas.Top='8.6' Width='4.4' Height='11.4' RadiusX='1.2' RadiusY='1.2' Fill='White'/><Rectangle Canvas.Left='5' Canvas.Top='12.4' Width='5' Height='3.6' Fill='White'/><Rectangle Canvas.Left='9.6' Canvas.Top='8.6' Width='4.4' Height='11.4' RadiusX='1.2' RadiusY='1.2' Fill='White'/><Rectangle Canvas.Left='8.4' Canvas.Top='4' Width='14.6' Height='3.6' RadiusX='1.2' RadiusY='1.2' Fill='#FF2E4A'/><Rectangle Canvas.Left='15.6' Canvas.Top='4' Width='4.4' Height='16' RadiusX='1.2' RadiusY='1.2' Fill='#FF2E4A'/></Canvas></Viewbox>
    </Border>
    <TextBlock FontSize="17" FontWeight="Black" Margin="10,0,0,0" VerticalAlignment="Center"><Run Text="HYPE"/><Run Text=" TWEAKS" Foreground="#FF2E4A"/></TextBlock>
   </StackPanel>
   <TextBlock Text="Log in" FontSize="28" FontWeight="SemiBold" Foreground="White" Margin="0,26,0,0"/>
   <TextBlock x:Name="TxtNote" FontSize="13.5" Foreground="#9A9AA2" TextWrapping="Wrap" Margin="0,4,0,0"/>
   <Grid Margin="0,20,0,0">
    <TextBox x:Name="TxtUser" Height="46" Padding="20,0,6,0" MaxLength="32"/>
    <TextBlock Text="&#xE77B;" FontFamily="{DynamicResource Icons}" Foreground="#77777F" FontSize="15" Margin="15,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
    <TextBlock x:Name="TxtUserHint" Text="Discord username" Foreground="#4A4A52" Margin="42,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
   </Grid>
   <Grid Margin="0,10,0,0">
    <TextBox x:Name="TxtKey" Height="46" Padding="20,0,6,0" FontFamily="Cascadia Mono, Consolas" FontSize="12.5"/>
    <TextBlock Text="&#xE8D7;" FontFamily="{DynamicResource Icons}" Foreground="#77777F" FontSize="15" Margin="15,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
    <TextBlock x:Name="TxtKeyHint" Text="hypetweaks-000000-000000-000000-000000" FontFamily="Cascadia Mono, Consolas" FontSize="12.5" Foreground="#4A4A52" Margin="42,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
   </Grid>
   <UniformGrid Columns="5" Margin="-5,16,-5,0">{TIERS}</UniformGrid>
   <Border CornerRadius="10" Padding="14,11" Margin="0,16,0,0" Background="#0E0E10" BorderBrush="#1F1F23" BorderThickness="1">
    <DockPanel><TextBlock x:Name="StateIcon" FontFamily="{DynamicResource Icons}" FontSize="14" VerticalAlignment="Center" Margin="0,0,10,0"/>
     <TextBlock x:Name="TxtState" VerticalAlignment="Center" TextWrapping="Wrap"/></DockPanel>
   </Border>
   <Grid Margin="0,22,0,0">
    <Button x:Name="BtnCancel" Content="{CANCEL}" Style="{DynamicResource Ghost}" IsCancel="True" HorizontalAlignment="Left" Margin="0"/>
    <CheckBox x:Name="ChkKeep" Content="Keep me logged in" IsChecked="True" HorizontalAlignment="Center" VerticalAlignment="Center"/>
    <Button x:Name="BtnActivate" Content="Log in" Style="{DynamicResource Btn}" IsDefault="True" HorizontalAlignment="Right" Padding="30,10" Margin="0"/>
   </Grid>
  </StackPanel>
 </Border>
</Window>
'@
function New-KeyWindow([string]$Note, [string]$CancelText) {
    $tiles = ($TierOrder | ForEach-Object { $t = $Tiers[$_]
        "<Border x:Name='Tier$_' CornerRadius='12' BorderThickness='1.5' Padding='6,14' Margin='5,0'><StackPanel HorizontalAlignment='Center'>
          <TextBlock Text='&#x$($t[1]);' FontFamily='Segoe Fluent Icons, Segoe MDL2 Assets' FontSize='20' Foreground='$($t[0])' HorizontalAlignment='Center'/>
          <TextBlock Text='$($_.ToUpper())' FontSize='12' FontWeight='Bold' Foreground='White' HorizontalAlignment='Center' Margin='0,9,0,0'/>
          <TextBlock Text='$($t[2])' FontSize='11' Foreground='#8A8A92' HorizontalAlignment='Center' Margin='0,2,0,0'/></StackPanel></Border>" }) -join "`n"
    [xml]$kx = $KeyXaml.Replace('{TIERS}', $tiles).Replace('{CANCEL}', $CancelText)
    $script:KeyWin = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $kx))
    $KeyWin.Resources.MergedDictionaries.Add($Window.Resources)
    $script:KeyUi = @{}
    foreach ($n in $kx.SelectNodes('//*[@*[local-name()="Name"]]')) { $KeyUi[$n.Attributes['x:Name'].Value] = $KeyWin.FindName($n.Attributes['x:Name'].Value) }
    $KeyUi.TxtNote.Text = $Note
    $KeyUi.TxtKey.Add_TextChanged({ Update-KeyWindow })
    $KeyUi.TxtUser.Add_TextChanged({ Update-KeyWindow })
    $KeyUi.TxtUser.Text = $AppUser
    if (Test-Path $LicenseFile) { $KeyUi.TxtKey.Text = Format-LicenseKey "$(Get-Content $LicenseFile -Raw)".Trim() }   # logging in again: only the name may be missing
    $KeyUi.BtnActivate.Add_Click({
        $l = Test-LicenseKey $KeyUi.TxtKey.Text
        if (-not $l) {   # made after the app opened: fetch the latest key list and look again
            $KeyUi.TxtState.Text = 'Checking the key online...'; $KeyWin.Dispatcher.Invoke([Action] {}, 'Render')
            Update-Policy; Update-KeyWindow; $l = Test-LicenseKey $KeyUi.TxtKey.Text
            if (-not $l) { $KeyUi.StateIcon.Text = [char]0xE783; $KeyUi.StateIcon.Foreground = '#FF7A8F'; $KeyUi.TxtState.Text = 'This key was not found. Check every digit and that you are online. If it was just made, check that the keygen says it is live.'; return }
            if ($l.Expires -le [DateTime]::UtcNow) { return }   # revoked or expired: Update-KeyWindow already says so
        }
        $KeyUi.TxtState.Text = 'Activating on this PC...'; $KeyUi.StateIcon.Text = [char]0xE895; $KeyUi.StateIcon.Foreground = '#9A9AA2'
        $KeyWin.Dispatcher.Invoke([Action] {}, 'Render')   # show "Activating" before the network call
        $script:AppUser = $KeyUi.TxtUser.Text.Trim()   # sent with the activation, so the keygen shows it
        $st = Invoke-LockCheck $l
        if ($st -eq 'ok') { $KeyWin.DialogResult = $true; return }
        $KeyUi.StateIcon.Text = [char]0xE783; $KeyUi.StateIcon.Foreground = '#FF7A8F'; $KeyUi.TxtState.Text = $LockMessages[$st]
    })
    $KeyUi.Frame.Add_MouseLeftButtonDown({ $KeyWin.DragMove() })
    $KeyWin.Add_ContentRendered({ [void]$(if ($KeyUi.TxtUser.Text) { $KeyUi.TxtKey } else { $KeyUi.TxtUser }).Focus() })
    Update-KeyWindow
    $KeyWin
}
# Live feedback while typing: lights up the key's type, says whether it works, and only then enables Activate.
function Update-KeyWindow {
    $txt = $KeyUi.TxtKey.Text; $l = Test-LicenseKey $txt
    $KeyUi.TxtKeyHint.Visibility = if ($txt) { 'Collapsed' } else { 'Visible' }
    $name = $KeyUi.TxtUser.Text.Trim(); $KeyUi.TxtUserHint.Visibility = if ($KeyUi.TxtUser.Text) { 'Collapsed' } else { 'Visible' }
    foreach ($t in $Tiers.Keys) {
        $tile = $KeyUi["Tier$t"]; $on = $l -and $l.Type -eq $t; $c = $Tiers[$t][0]
        $tile.Opacity     = if ($l -and -not $on) { 0.35 } else { 1 }
        $tile.BorderBrush = if ($on) { $c } else { '#26262A' }
        $tile.Background  = if ($on) { '#2E' + $c.Substring(1) } else { '#121214' }
    }
    $ok = $l -and $l.Expires -gt [DateTime]::UtcNow
    $s = if ($name.Length -lt 2) { 'E77B', '#8A8A92', 'Enter your Discord username, then paste your key.' }
         elseif (-not $txt.Trim()) { 'E946', '#8A8A92', "Paste the key you received. Keys start with hypetweaks-  $([char]0xB7)  This PC: $(Format-PcId (Get-PcId))" }
         elseif (-not $l -and "$(ConvertTo-LicenseText $txt)".StartsWith('hypetweaks-')) { 'E946', '#9A9AA2', 'New key: press Log in to check it online.' }
         elseif (-not $l)  { 'E783', '#FF7A8F', 'This key is not valid. Check that you copied all of it.' }
         elseif ($l.Revoked) { 'E711', '#FF7A8F', 'This key has been revoked.' }
         elseif (-not $ok) { 'E916', '#FFB648', "This $($l.Type.ToLower()) key expired on $($l.Expires.ToLocalTime().ToString('f'))." }
         elseif ($l.Type -eq 'Lifetime') { 'E73E', $Tiers.Lifetime[0], 'Lifetime key. It never expires.' }
         else { 'E73E', $Tiers[$l.Type][0], "$($l.Type) key: $(Format-TimeLeft ($l.Expires - [DateTime]::UtcNow)) left." }
    $KeyUi.StateIcon.Text = [char][Convert]::ToInt32($s[0], 16); $KeyUi.StateIcon.Foreground = $s[1]; $KeyUi.TxtState.Text = $s[2]
    $KeyUi.BtnActivate.IsEnabled = $name.Length -ge 2 -and ([bool]$ok -or (-not $l -and "$(ConvertTo-LicenseText $txt)".StartsWith('hypetweaks-')))   # not found yet: Activate checks online again
}
# Shows the key window; on Activate saves the key and makes it the current license. Returns $false if the user backed out.
function Request-License([string]$Note, [string]$CancelText = 'Quit') {
    $w = New-KeyWindow $Note $CancelText
    if ($Window.IsVisible) { $w.Owner = $Window; $w.WindowStartupLocation = 'CenterOwner' }
    if (-not $w.ShowDialog()) { return $false }
    $key = ConvertTo-LicenseText $KeyUi.TxtKey.Text
    New-Item $DataDir -ItemType Directory -Force | Out-Null; Set-Content $UserFile $AppUser
    if ($KeyUi.ChkKeep.IsChecked) { Set-Content $LicenseFile $key } else { Remove-Item $LicenseFile -ErrorAction SilentlyContinue }   # not kept: asked again next start
    $script:License = Test-LicenseKey $key
    Show-License
    $true
}
function Show-License {
    $t = $Tiers[$License.Type]; $c = $t[0]
    $kt = Format-LicenseKey $License.Canon; if ($kt.Length -gt 24) { $kt = $kt.Substring(0, 17) + '...' + $kt.Substring($kt.Length - 6) }
    $ui.LicPc.Text = "Key $kt  $([char]0xB7)  locked to this PC ($(Format-PcId (Get-PcId)))"
    $ui.LicIcon.Text = [char][Convert]::ToInt32($t[1], 16); $ui.LicIcon.Foreground = $c
    $ui.LicIconBox.Background = '#26' + $c.Substring(1); $ui.LicBadge.Background = '#26' + $c.Substring(1)
    $ui.LicType.Text = "$($License.Type.ToUpper()) KEY"; $ui.LicType.Foreground = $c; $ui.LicBar.Foreground = $c
    if ($License.Type -eq 'Lifetime') { $ui.LicLeft.Text = 'Never expires'; $ui.LicUntil.Text = 'Lifetime license.'; $ui.LicBar.Value = 100; return }
    $left = $License.Expires - [DateTime]::UtcNow; if ($left -lt [TimeSpan]::Zero) { $left = [TimeSpan]::Zero }
    $ui.LicLeft.Text  = "$(Format-TimeLeft $left) left"
    $ui.LicUntil.Text = if (@($Policy.events)[-1].kind -eq 'pause') { 'Time is paused: your key is not counting down right now.' } else { "Expires $($License.Expires.ToLocalTime().ToString('f'))" }
    $ui.LicBar.Value  = [math]::Min(100, 100 * $left.TotalSeconds / $t[3].TotalSeconds)
}

# ---------------------------------------------------------------- license re-check while open: new policy (revokes, time changes) and the PC lock
$OnlineWork = {
    param($o)
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $p = try { (Invoke-RestMethod "https://api.github.com/gists/$($o.Gist)" -TimeoutSec 10 -Headers @{ 'User-Agent' = 'HypeTweaks' }).files.'hypetweaks-licenses.json'.content } catch { '' }
    $l = if ($o.Key) { & ([scriptblock]::Create($o.LockWork)) $o } else { '' }
    @{ P = "$p"; L = "$l" } | ConvertTo-Json -Compress
}
function Update-LicenseOnline {
    if (-not $License -or $SelfTest -or $ScreenshotDir) { return }
    Invoke-Bg $OnlineWork @{ Gist = $PolicyGist; Url = $LockUrl; Key = $(if ($LockOn) { $License.Canon }); Ver = $AppVersion; Pc = Get-PcId; Who = $AppUser; LockWork = $LockWork.ToString() } {
        param($out)
        $r = try { $out | ConvertFrom-Json -ErrorAction Stop } catch { return }
        $new = if ($r.P) { Read-Policy $r.P }
        if ($new -and $new.serial -ge [int]$Policy.serial) { $script:Policy = $new; Set-Content $PolicyFile $r.P }
        $script:License = Test-LicenseKey $License.Canon   # picks up revokes and time changes
        if ($License -and $r.L) { [void](Save-LockReply $r.L $License) }   # offline: the saved proof keeps working
    }
}
$LicenseTimer = New-Object Windows.Threading.DispatcherTimer; $LicenseTimer.Interval = [TimeSpan]::FromMinutes(15)
$LicenseTimer.Add_Tick({ Update-LicenseOnline })

# ---------------------------------------------------------------- task manager
$Tasks = New-Object HT.TaskList
[HT.ProcRow]::TotalMem = [double]$CompInfo.TotalPhysicalMemory
$ui.TaskList.ItemsSource = $Tasks.View
function Update-TaskStats {
    $rows = @($Tasks.Rows)
    $ui.TkCpu.Text = $ui.TxtCpu.Text; $ui.TkCpuBar.Value = $ui.BarCpu.Value
    $ui.TkRam.Text = $ui.TxtRam.Text; $ui.TkRamBar.Value = $ui.BarRam.Value
    $ui.TkCount.Text = "$($rows.Count)"; $ui.TkThreads.Text = "$(@($rows | ForEach-Object Name | Select-Object -Unique).Count) different programs"
    $top = $rows | Sort-Object Mem -Descending | Select-Object -First 1
    if ($top) { $ui.TkTop.Text = $top.Name; $ui.TkTopSub.Text = "$($top.MemText) of memory" }
}
$TaskTimer = New-Object Windows.Threading.DispatcherTimer; $TaskTimer.Interval = [TimeSpan]::FromSeconds(2)
$TaskTimer.Add_Tick({
    if (-not $ui.PageTasks.IsVisible) { $this.Stop(); return }   # only refreshes while the page is open
    $Tasks.Refresh(); Update-TaskStats
    $ui.TxtTaskSub.Text = "Everything running on your PC, updated every 2 seconds. Right-click a process for more options."
})
$ui.TxtTaskSearch.Add_TextChanged({ $ui.TxtTaskHint.Visibility = if ($ui.TxtTaskSearch.Text) { 'Collapsed' } else { 'Visible' }; $Tasks.SetFilter($ui.TxtTaskSearch.Text) })
foreach ($b in 'BtnSortCpu', 'BtnSortMem', 'BtnSortName') {
    $ui[$b].Add_Click({
        $Tasks.SortBy($this.Tag)
        foreach ($x in 'BtnSortCpu', 'BtnSortMem', 'BtnSortName') { $ui[$x].Style = $Window.FindResource($(if ($ui[$x] -eq $this) { 'Btn' } else { 'Ghost' })) }
    })
}
# ending these crashes or restarts Windows, so they are refused
$CriticalProcs = 'System', 'Registry', 'smss', 'csrss', 'wininit', 'winlogon', 'services', 'lsass', 'LsaIso', 'svchost', 'dwm', 'fontdrvhost', 'MemCompression', 'Secure System', 'sihost'
function Stop-Tasks([string]$Name, $Id) {   # $Id = one process, $null = every process with this name
    if ($CriticalProcs -contains $Name) { Set-Status "$Name is a core part of Windows. Ending it would crash or restart your PC, so Hype Tweaks will not." $true; return }
    $ids = @(if ($null -ne $Id) { $Id } else { Get-Process -Name $Name -ErrorAction SilentlyContinue | ForEach-Object Id }) | Where-Object { $_ -ne $PID }
    if (-not $ids) { Set-Status $(if ($Id -eq $PID) { 'That is Hype Tweaks itself. Close it with the X instead.' } else { "$Name has already closed." }); $Tasks.Refresh(); return }
    $q = if ($null -ne $Id) { "End $Name (PID $($ids[0]))?" } else { "End all $($ids.Count) processes named ${Name}?" }
    if ((Show-Dialog $AppName "$q`n`nAnything unsaved in it is lost." @('Yes', 'No') 'warn') -ne 'Yes') { return }
    $fail = 0; foreach ($i in $ids) { try { Stop-Process -Id $i -Force -ErrorAction Stop } catch { $fail++ } }
    Start-Sleep -Milliseconds 300; $Tasks.Refresh(); Update-TaskStats
    if ($fail) { Set-Status "Ended $($ids.Count - $fail) of $($ids.Count). Windows protects the rest (often antivirus or anti-cheat)." $true }
    else { Set-Status "Ended $Name$(if ($null -eq $Id) { " ($($ids.Count) processes)" })." }
}
$ui.TaskList.AddHandler([Windows.Controls.Primitives.ButtonBase]::ClickEvent, [Windows.RoutedEventHandler]{
    param($s, $e)
    $b = $e.OriginalSource; if ($b -isnot [Windows.Controls.Button]) { return }
    if ($b.Tag -is [HT.ProcRow]) { Stop-Tasks $b.Tag.Name $b.Tag.Id } else { Stop-Tasks "$($b.Tag)" $null }
})
$ui.TmEnd.Add_Click({ $r = $ui.TaskList.SelectedItem; if ($r) { Stop-Tasks $r.Name $r.Id } })
$ui.TmEndAll.Add_Click({ $r = $ui.TaskList.SelectedItem; if ($r) { Stop-Tasks $r.Name $null } })
$ui.TmOpen.Add_Click({
    $r = $ui.TaskList.SelectedItem; if (-not $r) { return }
    $path = try { (Get-Process -Id $r.Id -ErrorAction Stop).Path } catch { $null }
    if ($path) { Start-Process explorer.exe "/select,`"$path`"" } else { Set-Status "Windows does not show where $($r.Name) is (it is protected or already closed)." $true }
})
$ui.TmSearch.Add_Click({ $r = $ui.TaskList.SelectedItem; if ($r) { Start-Process "https://duckduckgo.com/?q=$([uri]::EscapeDataString("$($r.Name).exe process"))" } })
foreach ($m in 'TmHigh', 'TmAbove', 'TmNormal', 'TmBelow') {
    $ui[$m].Add_Click({
        $r = $ui.TaskList.SelectedItem; if (-not $r) { return }
        if ($CriticalProcs -contains $r.Name) { Set-Status "$($r.Name) is a core part of Windows; its priority is left alone." $true; return }
        try { (Get-Process -Id $r.Id -ErrorAction Stop).PriorityClass = $this.Tag; Set-Status "$($r.Name) now runs at $($this.Header -replace 'Priority: ') priority until it closes. Use Game Boost to make it stick." }
        catch { Set-Status "Windows refused to change $($r.Name)'s priority (often anti-cheat)." $true }
    })
}

# ---------------------------------------------------------------- color & quality
$ColorFile = Join-Path $DataDir 'color.json'
$ColorDefault = @{ Vib = 50; Bright = 0; Contrast = 0; Gamma = 100; Temp = 0 }
$ColorPresets = [ordered]@{
    'Default'      = $ColorDefault
    'Vivid'        = @{ Vib = 75; Bright = 0; Contrast = 6; Gamma = 100; Temp = 0 }
    'Competitive'  = @{ Vib = 70; Bright = 4; Contrast = 4; Gamma = 125; Temp = 5 }
    'Cinematic'    = @{ Vib = 58; Bright = -2; Contrast = 10; Gamma = 92; Temp = -8 }
    'Night (warm)' = @{ Vib = 50; Bright = -4; Contrast = 0; Gamma = 100; Temp = -40 }
    'OLED look'    = @{ Vib = 70; Bright = -2; Contrast = 6; Gamma = 94; Temp = 3 }   # the bottom ~5% of greys go to true black, whites barely clip
}
$ColorSliders = [ordered]@{ Vib = 'SlVib'; Bright = 'SlBright'; Contrast = 'SlContrast'; Gamma = 'SlGamma'; Temp = 'SlTemp' }
function Read-ColorFile {
    $c = $ColorDefault.Clone()
    if (Test-Path $ColorFile) { try { $j = Get-Content $ColorFile -Raw | ConvertFrom-Json; foreach ($k in $ColorSliders.Keys) { if ($null -ne $j.$k) { $c[$k] = [int]$j.$k } } } catch { } }
    $c
}
$script:ColorKept = Read-ColorFile
function Get-ColorUi { $c = @{}; foreach ($k in $ColorSliders.Keys) { $c[$k] = [int]$ui[$ColorSliders[$k]].Value }; $c }
function Set-ColorUi($c) {
    $script:ColorLoading = $true
    foreach ($k in $ColorSliders.Keys) { $ui[$ColorSliders[$k]].Value = $c[$k] }
    $script:ColorLoading = $false
    Update-ColorLabels
}
function Update-ColorLabels {
    $c = Get-ColorUi
    $ui.ValVib.Text = "$($c.Vib)%"; $ui.ValBright.Text = '{0:+0;-0;0}' -f $c.Bright; $ui.ValContrast.Text = '{0:+0;-0;0}' -f $c.Contrast
    $ui.ValGamma.Text = '{0:0.00}' -f ($c.Gamma / 100)
    $ui.ValTemp.Text = if ($c.Temp -lt 0) { "warmer $(-$c.Temp)" } elseif ($c.Temp -gt 0) { "cooler $($c.Temp)" } else { 'neutral' }
}
function Test-ColorDefault($c) { -not @($ColorSliders.Keys | Where-Object { $c[$_] -ne $ColorDefault[$_] }).Count }
function Set-ScreenColor($c) {
    $ok = [HT.Native]::SetGamma($c.Bright / 100, $c.Contrast / 100, $c.Gamma / 100, $c.Temp / 100)
    if ($NvOk) { [void][HT.Native]::SetVibrance($c.Vib) }
    if (-not $ok) {   # Windows refuses strong gamma curves until GdiIcmGammaRange is raised, which needs one restart
        try { Set-RegValue 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ICM' 'GdiIcmGammaRange' 256 'DWord' } catch { }
        Set-Status 'Windows refused this color change. With HDR on, Windows ignores these sliders (turn HDR off to use them). Otherwise the range limit is now lifted: restart your PC once.' $true
    }
}
# Kept colors stay on until changed: a small helper starts at sign-in (no admin) and puts them back whenever Windows,
# a game or a driver reset resets them. It stops by itself when color.json is gone (colors back to default).
$ColorTask = 'Hype Tweaks Color'
$ColorPause = Join-Path $DataDir 'color.pause'   # touched while the app previews a change, so the helper does not fight it
$ColorKeeperFile = Join-Path $DataDir 'color-keeper.ps1'
function Get-ColorKeeperScript {
    $q = { param($p) "'" + $p.Replace("'", "''") + "'" }
    "Add-Type -Namespace HT -Name Native -MemberDefinition @'`n$NativeSrc`n'@`n" + @"
`$f = $(& $q $ColorFile); `$pause = $(& $q $ColorPause); `$i = 0
while (Test-Path `$f) {
    `$p = Get-Item `$pause -ErrorAction SilentlyContinue
    if (-not `$p -or `$p.LastWriteTime -lt (Get-Date).AddSeconds(-30)) {
        try {
            `$c = Get-Content `$f -Raw | ConvertFrom-Json
            `$g = `$c.Bright / 100, `$c.Contrast / 100, `$c.Gamma / 100, `$c.Temp / 100
            if (-not [HT.Native]::GammaIs(`$g[0], `$g[1], `$g[2], `$g[3])) { [void][HT.Native]::SetGamma(`$g[0], `$g[1], `$g[2], `$g[3]) }
            if (`$i % 6 -eq 0) { `$v = [HT.Native]::GetVibrance(); if (`$v -ge 0 -and `$v -ne [int]`$c.Vib) { [void][HT.Native]::SetVibrance([int]`$c.Vib) } }
        } catch { }
    }
    `$i++; Start-Sleep -Seconds 5
}
"@
}
function Update-ColorKeeper {
    if (Test-ColorDefault $script:ColorKept) { Unregister-ScheduledTask -TaskName $ColorTask -Confirm:$false -ErrorAction SilentlyContinue; return }
    try {
        Set-Content $ColorKeeperFile (Get-ColorKeeperScript) -Encoding UTF8
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $a  = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ColorKeeperFile`""
        $pr = New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Limited   # screen colors need no admin rights
        $st = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -Hidden
        Register-ScheduledTask -TaskName $ColorTask -Action $a -Trigger (New-ScheduledTaskTrigger -AtLogOn -User $me) -Principal $pr -Settings $st -Description 'Keeps the screen colors set in Hype Tweaks' -Force -ErrorAction Stop | Out-Null
        Start-ScheduledTask -TaskName $ColorTask -ErrorAction SilentlyContinue
    } catch { Set-Status "Colors are kept while $AppName is open, but they could not be made permanent: $($_.Exception.Message)" $true }
}
function Reset-ScreenColor {
    $script:ColorKept = $ColorDefault.Clone(); Remove-Item $ColorFile -ErrorAction SilentlyContinue
    Set-ScreenColor $ColorDefault; Update-ColorKeeper
}

# the Keep / Revert bar: one pending change at a time; nothing confirmed in 15 s goes back by itself
$KeepTimer = New-Object Windows.Threading.DispatcherTimer; $KeepTimer.Interval = [TimeSpan]::FromSeconds(1)
function Update-KeepBar { $ui.TxtKeep.Text = "Keep this $(if ($script:Keep.Kind -eq 'mode') { 'resolution' } else { 'color setting' })? Going back in $($script:KeepLeft) s." }
function Start-Keep([string]$Kind, [scriptblock]$Revert, [scriptblock]$Save) {
    if ($script:Keep -and $script:Keep.Kind -ne $Kind) { & $script:Keep.Save; $script:Keep = $null }   # a different change still waiting is kept
    if (-not $script:Keep) { $script:Keep = @{ Kind = $Kind; Revert = $Revert; Save = $Save } }
    if ($Kind -eq 'color') { try { New-Item $DataDir -ItemType Directory -Force | Out-Null; Set-Content $ColorPause '' } catch { } }
    $script:KeepLeft = 15; Update-KeepBar; $ui.KeepBar.Visibility = 'Visible'; $KeepTimer.Start()
}
function Stop-Keep([bool]$Keep) {
    if (-not $script:Keep) { return }
    $k = $script:Keep; $script:Keep = $null; $KeepTimer.Stop(); $ui.KeepBar.Visibility = 'Collapsed'; Remove-Item $ColorPause -ErrorAction SilentlyContinue
    if ($Keep) { Set-Status 'Kept.'; & $k.Save } else { & $k.Revert; Set-Status 'Changed back.' }
}
$KeepTimer.Add_Tick({ $script:KeepLeft--; if ($script:KeepLeft -le 0) { Stop-Keep $false } else { Update-KeepBar; if ($script:Keep.Kind -eq 'color') { try { Set-Content $ColorPause '' } catch { } } } })
$ui.BtnKeep.Add_Click({ Stop-Keep $true })
$ui.BtnRevert.Add_Click({ Stop-Keep $false })
$ColorRevert = { Set-ColorUi $script:ColorKept; Set-ScreenColor $script:ColorKept }
$ColorSave = {
    $script:ColorKept = Get-ColorUi
    New-Item $DataDir -ItemType Directory -Force | Out-Null
    if (Test-ColorDefault $script:ColorKept) { Remove-Item $ColorFile -ErrorAction SilentlyContinue } else { $script:ColorKept | ConvertTo-Json | Set-Content $ColorFile }
    Update-ColorKeeper
    Set-Status $(if (Test-ColorDefault $script:ColorKept) { 'Colors back to default.' } else { 'Kept. These colors now stay on, even after a restart or a game, until you change them here.' })
}
foreach ($n in $ColorSliders.Values) {
    $ui[$n].Add_ValueChanged({ if ($script:ColorLoading) { return }; Update-ColorLabels; Set-ScreenColor (Get-ColorUi); Start-Keep 'color' $ColorRevert $ColorSave })
}
foreach ($k in $ColorPresets.Keys) {
    $b = New-Object Windows.Controls.Button; $b.Style = $Window.FindResource('Ghost'); $b.Content = $k; $b.Tag = $k; $b.Margin = '0,0,8,8'
    $b.Add_Click({ $c = $ColorPresets[$this.Tag]; Set-ColorUi $c; Set-ScreenColor $c; Start-Keep 'color' $ColorRevert $ColorSave; Set-Status "Previewing $($this.Tag). Click Keep to keep it." })
    [void]$ui.PresetPanel.Children.Add($b)
}
$ui.BtnOled.Add_Click({ $c = $ColorPresets['OLED look']; Set-ColorUi $c; Set-ScreenColor $c; Start-Keep 'color' $ColorRevert $ColorSave; Set-Status 'Previewing the OLED look. Click Keep to keep it.' })
$DarkKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
$ui.SwDarkMode.IsChecked = (Get-ItemProperty $DarkKey -ErrorAction SilentlyContinue).AppsUseLightTheme -eq 0
$ui.SwDarkMode.Add_Click({
    $v = [int](-not $ui.SwDarkMode.IsChecked)
    Set-ItemProperty $DarkKey 'AppsUseLightTheme' $v -Type DWord; Set-ItemProperty $DarkKey 'SystemUsesLightTheme' $v -Type DWord
    Set-Status $(if ($v) { 'Light mode back on.' } else { 'Dark mode on for Windows and apps.' })
})
function Show-Color {
    if (-not $script:Keep) { Set-ColorUi $script:ColorKept }
    $ui.SlVib.IsEnabled = $NvOk
    $ui.TxtColorNote.Text = if ($NvOk) { 'Vibrance uses your NVIDIA driver (same as NVIDIA Control Panel). The other sliders work on any GPU. Colors you keep stay on until you change them here, even after a restart.' }
        else { 'Digital vibrance needs an NVIDIA GPU (AMD: use Saturation in AMD Software). The other sliders work on any GPU. Colors you keep stay on until you change them here, even after a restart.' }
    $cur = [HT.Native]::CurrentMode(); $ui.TxtModeCur.Text = "$($cur[0]) x $($cur[1]) @ $($cur[2]) Hz"
    $modes = @([HT.Native]::ListModes()); $ui.ModeList.ItemsSource = $modes
    $ui.ModeList.SelectedItem = "$($cur[0]) x $($cur[1]) @ $($cur[2]) Hz"; if ($ui.ModeList.SelectedItem) { $ui.ModeList.ScrollIntoView($ui.ModeList.SelectedItem) }
}
$ui.BtnModeApply.Add_Click({
    $m = [regex]::Match("$($ui.ModeList.SelectedItem)", '^(\d+) x (\d+) @ (\d+) Hz$')
    if (-not $m.Success) { Set-Status 'Pick a mode in the list first.' $true; return }
    $script:ModeOld = [HT.Native]::CurrentMode()
    $r = [HT.Native]::SetMode([int]$m.Groups[1].Value, [int]$m.Groups[2].Value, [int]$m.Groups[3].Value)
    if ($r -ne 0) { Set-Status "Your screen or driver does not accept that mode (code $r)." $true; return }
    Show-Color
    Start-Keep 'mode' { $o = $script:ModeOld; [void][HT.Native]::SetMode($o[0], $o[1], $o[2]); Show-Color } { }
})
$ui.BtnHdr.Add_Click({ Start-Process 'ms-settings:display-hdr' })
$ui.BtnScaling.Add_Click({ Start-Process 'ms-settings:display' })
$ui.BtnNight.Add_Click({ Start-Process 'ms-settings:nightlight' })

# ---------------------------------------------------------------- system details page
function Show-SysDetail {
    foreach ($p in $Pages.Values) { $ui[$p].Visibility = 'Collapsed' }
    $ui.PageSys.Visibility = 'Visible'; $ui.PageSys.ScrollToTop()
    $ui.SysDetail.Children.Clear()
    $t = New-Object Windows.Controls.TextBlock; $t.Text = 'Reading your hardware (about 10 seconds)...'; $t.Style = $Window.FindResource('Small')
    [void]$ui.SysDetail.Children.Add($t)
    Invoke-Bg $SysWork $null {
        param($out)
        $ui.SysDetail.Children.Clear(); $script:SysText = ''
        $j = try { $out | ConvertFrom-Json } catch { $null }
        if (-not $j) { Set-Status "Could not read system details: $out" $true; return }
        foreach ($sec in $j.PSObject.Properties) {
            $panel = New-Object Windows.Controls.StackPanel
            $h = New-Object Windows.Controls.TextBlock; $h.Text = $sec.Name.ToUpper(); $h.Style = $Window.FindResource('Label'); $h.Margin = '0,0,0,10'
            [void]$panel.Children.Add($h)
            $script:SysText += "$($sec.Name)`r`n"
            foreach ($row in $sec.Value.PSObject.Properties) { Add-InfoRow $panel $row.Name "$($row.Value)" 170; $script:SysText += "  $($row.Name): $($row.Value)`r`n" }
            $card = New-Object Windows.Controls.Border; $card.Style = $Window.FindResource('Card'); $card.Child = $panel
            [void]$ui.SysDetail.Children.Add($card)
        }
        Set-Status 'System details loaded.'
    }
}
$ui.CardSys.Add_MouseLeftButtonUp({ Show-SysDetail })
$ui.BtnSysBack.Add_Click({ $ui.PageSys.Visibility = 'Collapsed'; $ui.PageDash.Visibility = 'Visible' })
$ui.NavDash.Add_Click({ if ($ui.PageSys.IsVisible) { $ui.PageSys.Visibility = 'Collapsed'; $ui.PageDash.Visibility = 'Visible' } })
$ui.BtnSysCopy.Add_Click({ if ($script:SysText) { [Windows.Clipboard]::SetText($script:SysText); Set-Status 'System details copied. Paste them anywhere (Discord, a support ticket...).' } })

# ---------------------------------------------------------------- fans
# ---------------------------------------------------------------- fans page
# profiles: processor max state (100 = full boost, 99 = no turbo) and system cooling policy (1 = fans first, 0 = slow the CPU first)
$FanProfiles = [ordered]@{ FanSilent = @(80, 0); FanCool = @(99, 1); FanPerf = @(100, 1) }
function Get-PowerIndex($Sub, $Setting) {   # the AC value of a setting in the active plan; the last two 8-digit hex values are AC then DC
    $h = [regex]::Matches((powercfg /q SCHEME_CURRENT $Sub $Setting | Out-String), '0x[0-9a-fA-F]{8}')
    if ($h.Count -ge 2) { [Convert]::ToInt32($h[$h.Count - 2].Value, 16) }
}
function Set-FanProfile($Name) {
    $v = $FanProfiles[$Name]
    foreach ($m in '/setacvalueindex', '/setdcvalueindex') { powercfg $m SCHEME_CURRENT SUB_PROCESSOR PROCTHROTTLEMAX $v[0]; powercfg $m SCHEME_CURRENT SUB_PROCESSOR SYSCOOLPOL $v[1] }
    powercfg /setactive SCHEME_CURRENT
    Show-FanProfile; Set-Status "Cooling profile: $(@{ FanSilent = 'Silent'; FanCool = 'Cool & quiet'; FanPerf = 'Performance' }[$Name])."
}
function Show-FanProfile {
    $max = Get-PowerIndex SUB_PROCESSOR PROCTHROTTLEMAX; $pol = Get-PowerIndex SUB_PROCESSOR SYSCOOLPOL
    $script:FanSetting = $true
    foreach ($k in $FanProfiles.Keys) { $ui[$k].IsChecked = $FanProfiles[$k][0] -eq $max -and ($null -eq $pol -or $FanProfiles[$k][1] -eq $pol) }   # desktops often hide the cooling policy
    $script:FanSetting = $false
}
foreach ($k in $FanProfiles.Keys) {
    $ui[$k].Tag = $k
    $ui[$k].Add_Click({ if ($script:FanSetting) { return }; Set-FanProfile $this.Tag })
}
$FanVendors = [ordered]@{   # maker pattern -> fan app, and where to get it (msstore id, winget id or official page)
    'ASUS'               = 'Armoury Crate', 'url', 'https://rog.asus.com/armoury-crate/'
    'MSI|Micro-Star'     = 'MSI Center', 'msstore', '9NVMNJCR03XV'
    'Gigabyte|AORUS'     = 'Gigabyte Control Center', 'url', 'https://www.gigabyte.com/Support'
    'Lenovo'             = 'Lenovo Vantage / Legion Space', 'msstore', '9WZDNCRFJ4MV'
    'HP|Hewlett'         = 'OMEN Gaming Hub', 'msstore', '9NQDW009T0T5'
    'Alienware|Dell'     = 'Alienware Command Center / Dell Power Manager', 'url', 'https://www.dell.com/support/home'
    'Acer'               = 'NitroSense / PredatorSense', 'url', 'https://www.acer.com/support'
    'Razer'              = 'Razer Synapse', 'winget', 'Razer.Synapse4'
}
function Show-Fans {
    if (-not $script:FanPc) {
        $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue; $bb = Get-CimInstance Win32_BaseBoard -ErrorAction SilentlyContinue
        $laptop = $cs.PCSystemType -eq 2 -or [bool](Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)
        $who = "$($cs.Manufacturer) $($bb.Manufacturer)"
        $script:FanPc = @{ Laptop = $laptop; Maker = $(if ($laptop) { $cs.Manufacturer } else { $bb.Manufacturer }); Model = $(if ($laptop) { $cs.Model } else { $bb.Product })
                           Vendor = $FanVendors.Keys | Where-Object { $who -match $_ } | Select-Object -First 1 }
    }
    $pc = $script:FanPc
    $ui.TxtFanPc.Text = "$(if ($pc.Laptop) { 'Laptop' } else { 'Desktop' }): $($pc.Maker) $($pc.Model)".Trim()
    $ui.TxtFanHow.Text = if ($pc.Laptop) {
        "Laptop fans are run by the laptop's own controller chip, so only the maker's app can change them (fan modes like Silent / Performance / Turbo). $(if ($pc.Vendor) { "For your $($pc.Maker), that is $($FanVendors[$pc.Vendor][0])." } else { 'Look for the fan or performance app from your laptop maker.' }) Tools like FanControl usually cannot reach laptop fans; the cooling profiles above work on any laptop." }
    else {
        "Your CPU and case fans are run by your motherboard$(if ($pc.Maker) { " ($($pc.Maker))" }). Windows itself has no fan speed setting. Two ways to set fan curves: FanControl (free, works with most desktop boards, curves tied to CPU or GPU temperature), or the fan settings in your BIOS (often called Q-Fan or Smart Fan). GPU fans: MSI Afterburner." }
    $ui.FanApps.Children.Clear()
    $add = { param($el) $el.Margin = New-Object Windows.Thickness 0, 0, 8, 8; [void]$ui.FanApps.Children.Add($el) }
    if ($pc.Vendor) {
        $v = $FanVendors[$pc.Vendor]
        if ($v[1] -eq 'url') { $b = New-Object Windows.Controls.Button; $b.Content = "Get $($v[0])"; $b.Style = $Window.FindResource('Btn'); $b.Tag = $v[2]; $b.Add_Click({ Start-Process explorer.exe $this.Tag }); & $add $b }
        else { $b = New-DlButton $v[0] $v[2] $v[1]; $b.Content = "Install $($v[0])"; & $add $b }
    }
    if (-not $pc.Laptop) { $b = New-DlButton 'FanControl' 'Rem0o.FanControl'; if ($b.IsEnabled) { $b.Content = 'Install FanControl' }; & $add $b }
    $b = New-DlButton 'MSI Afterburner' 'Guru3D.Afterburner'; if ($b.IsEnabled) { $b.Content = 'Install MSI Afterburner (GPU fan)' }; $b.Style = $Window.FindResource('Ghost'); & $add $b
    $b = New-Object Windows.Controls.Button; $b.Content = 'Restart into BIOS'; $b.Style = $Window.FindResource('Ghost')
    $b.Add_Click({
        if ((Show-Dialog 'Restart into BIOS?' 'Your PC restarts right away and opens the BIOS / UEFI settings, where the fan curves live (look for Q-Fan, Smart Fan or Hardware Monitor). Save your work first.' @('Restart now', 'Cancel') 'warn') -ne 'Restart now') { return }
        $o = shutdown.exe /r /fw /t 0 2>&1 | Out-String
        if ($LASTEXITCODE) { Set-Status "This PC cannot restart straight into the BIOS (older BIOS mode). Restart and press Del or F2 while it starts. $o".Trim() $true }
    })
    & $add $b
    Show-FanProfile
}

# ---------------------------------------------------------------- mouse page
$MouseKey = 'HKCU:\Control Panel\Mouse'
$PtrMult = 0.03125, 0.0625, 0.125, 0.25, 0.375, 0.5, 0.625, 0.75, 0.875, 1, 1.25, 1.5, 1.75, 2, 2.25, 2.5, 2.75, 3, 3.25, 3.5   # Windows pointer speed 1-20 (acceleration off)
function Update-PtrText {
    $v = [int]$ui.SlPtr.Value; $m = $PtrMult[$v - 1]
    $ui.ValPtr.Text = "$v / 20"
    $ui.TxtPtr.Text = if ($v -eq 10) { 'x1.0: exact 1:1, every count from the mouse moves the pointer one pixel (the 6th notch of 11).' } else { "x$m`: the pointer $(if ($m -lt 1) { 'drops' } else { 'skips' }) pixels. Change speed with mouse DPI or in-game sensitivity instead, and keep this at 10." }
}
function Show-Mouse {
    $acc = "$((Get-RegValue $MouseKey 'MouseSpeed').Value)" -ne '0'
    $ui.TxtAccel.Text = if ($acc) { 'On  (Enhance pointer precision)' } else { 'Off  -  raw 1:1 movement' }
    $ui.TxtAccel.Foreground = if ($acc) { '#FFB648' } else { '#3DDC97' }
    $v = [int]"$((Get-RegValue $MouseKey 'MouseSensitivity').Value)"; if ($v -lt 1 -or $v -gt 20) { $v = 10 }
    $script:PtrLoading = $true; $ui.SlPtr.Value = $v; $script:PtrLoading = $false
    Update-PtrText
}
$ui.SlPtr.Add_ValueChanged({
    Update-PtrText
    if ($script:PtrLoading) { return }
    [void][HT.Native]::SPIPtr(0x71, 0, [IntPtr][int]$ui.SlPtr.Value, 3)   # SPI_SETMOUSESPEED, saved to the profile and live
    $c = $Cards | Where-Object { $_.T.Id -eq 'mousespeed' } | Select-Object -First 1; if ($c) { Update-Card $c (Read-Backup) }
})
$ui.BtnPtr11.Add_Click({ $ui.SlPtr.Value = 10; Set-Status 'Pointer speed set to 10 (6/11): exact 1:1.' })
$ui.BtnMouseCpl.Add_Click({ Start-Process 'main.cpl' })
$ui.BtnGoMouse.Add_Click({ $ui.NavMouse.IsChecked = $true })
$ui.BtnGoKeys.Add_Click({ $ui.NavKeys.IsChecked = $true })

# ---------------------------------------------------------------- keyboard: Filter Keys
$FkPresets = [ordered]@{ 'Off' = $null; 'Fast' = @(250, 20); 'Faster' = @(180, 12); 'Fastest' = @(120, 6) }   # delay before repeat, repeat every (ms)
function Show-FilterKeys {
    $f = Get-FkFlags; $on = [bool]($f -band 1)
    $d = [int]"$((Get-RegValue $FkKey 'AutoRepeatDelay').Value)"; $r = [int]"$((Get-RegValue $FkKey 'AutoRepeatRate').Value)"
    $ui.TxtFk.Text = if ($on -and $r -gt 0) { "On  -  repeats after $d ms, then every $r ms ($([math]::Round(1000 / $r)) per second)" } else { 'Off  -  normal Windows key repeat' }
    $ui.TxtFk.Foreground = if ($on) { '#3DDC97' } else { 'White' }
    if ($on -and $d -ge 100) { $ui.SlFkDelay.Value = $d; $ui.SlFkRate.Value = [math]::Max(5, [math]::Min(100, $r)) }
    $ui.FkPresets.Children.Clear()
    foreach ($k in $FkPresets.Keys) {
        $p = $FkPresets[$k]
        $cur = if ($p) { $on -and $d -eq $p[0] -and $r -eq $p[1] } else { -not $on }
        $b = New-Object Windows.Controls.Button; $b.Style = $Window.FindResource($(if ($cur) { 'Btn' } else { 'Ghost' })); $b.Margin = '0,0,8,0'; $b.Tag = $k
        $b.Content = if ($p) { "$k  ($($p[0]) / $($p[1]) ms)" } else { 'Off (Windows default)' }
        $b.Add_Click({ $p = $FkPresets[$this.Tag]; if ($p) { Set-FilterKeys $p[0] $p[1] } else { Set-FilterKeys 0 0 } })
        [void]$ui.FkPresets.Children.Add($b)
    }
}
function Set-FilterKeys([int]$Delay, [int]$Rate) {   # Delay 0 = off. Both states keep the Right-Shift shortcut off
    $ok = if ($Delay) { [HT.Native]::SetFilterKeys(3, 0, $Delay, $Rate, 0) } else { [HT.Native]::SetFilterKeys(122, 1000, 1000, 500, 0) }
    if (-not $ok) { Set-Status 'Windows refused the Filter Keys change.' $true }
    else { Set-Status $(if ($Delay) { "Filter Keys on: repeat after $Delay ms, then every $Rate ms. Hold a key in the test box to feel it." } else { 'Filter Keys off: normal Windows key repeat.' }) }
    Show-FilterKeys
    $c = $Cards | Where-Object { $_.T.Id -eq 'fkhotkey' } | Select-Object -First 1; if ($c) { Update-Card $c (Read-Backup) }
}
$ui.SlFkDelay.Add_ValueChanged({ $ui.ValFkDelay.Text = "$([int]$ui.SlFkDelay.Value) ms" })
$ui.SlFkRate.Add_ValueChanged({ $ui.ValFkRate.Text = "$([int]$ui.SlFkRate.Value) ms  ($([math]::Round(1000 / $ui.SlFkRate.Value))/s)" })
$ui.ValFkDelay.Text = "$([int]$ui.SlFkDelay.Value) ms"; $ui.ValFkRate.Text = "$([int]$ui.SlFkRate.Value) ms  ($([math]::Round(1000 / $ui.SlFkRate.Value))/s)"
$ui.BtnFkApply.Add_Click({ Set-FilterKeys ([int]$ui.SlFkDelay.Value) ([int]$ui.SlFkRate.Value) })
$ui.TxtFkTest.Add_TextChanged({ $ui.TxtFkHint.Visibility = if ($ui.TxtFkTest.Text) { 'Collapsed' } else { 'Visible' }; if ($ui.TxtFkTest.Text.Length -gt 300) { $ui.TxtFkTest.Text = '' } })

# ---------------------------------------------------------------- TCP optimizer: put back everything it changed
$ui.BtnTcpUndo.Add_Click({
    $b = Read-Backup; $set = @($Tweaks | Where-Object { $_.Cat -eq 'Tcp' -and $b.ContainsKey($_.Id) })
    if (-not $set) { Set-Status 'Your TCP settings are already the ones you had before Hype Tweaks.'; return }
    if ((Show-Dialog 'Restore TCP settings?' "Puts back $($set.Count) TCP setting(s) exactly as they were before Hype Tweaks changed them." @('Restore', 'Cancel') 'question') -ne 'Restore') { return }
    $fail = @(); foreach ($t in $set) { try { Undo-Tweak $t } catch { $fail += "$($t.Title): $($_.Exception.Message)" } }
    Update-AllSwitches
    if ($fail) { [void](Show-Dialog $AppName ($fail -join "`n`n") @('OK') 'warn') } else { Set-Status "Restored $($set.Count) TCP setting(s)." }
})

# ---------------------------------------------------------------- predicted FPS
# Relative raster speed, RTX 4090 = 100 (more specific names first). shortcut: hand-made table, add new cards as they launch
$GpuTiers = @(
    @('RTX 5090', 130), @('RTX 5080', 88), @('RTX 5070 Ti', 74), @('RTX 5070', 60), @('RTX 5060 Ti', 44), @('RTX 5060', 37), @('RTX 5050', 27),
    @('RTX 4090', 100), @('RTX 4080 SUPER', 82), @('RTX 4080', 80), @('RTX 4070 Ti SUPER', 68), @('RTX 4070 Ti', 63), @('RTX 4070 SUPER', 58), @('RTX 4070', 50), @('RTX 4060 Ti', 39), @('RTX 4060', 32), @('RTX 4050', 24),
    @('RTX 3090 Ti', 58), @('RTX 3090', 52), @('RTX 3080 Ti', 50), @('RTX 3080', 46), @('RTX 3070 Ti', 39), @('RTX 3070', 37), @('RTX 3060 Ti', 32), @('RTX 3060', 25), @('RTX 3050', 16),
    @('RTX 2080 Ti', 35), @('RTX 2080 SUPER', 30), @('RTX 2080', 28), @('RTX 2070 SUPER', 27), @('RTX 2070', 24), @('RTX 2060 SUPER', 22), @('RTX 2060', 19),
    @('GTX 1660 (Ti|SUPER)', 16), @('GTX 1660', 14), @('GTX 1650 SUPER', 12), @('GTX 1650', 9), @('GTX 1080 Ti', 25), @('GTX 1080', 19), @('GTX 1070 Ti', 17), @('GTX 1070', 15),
    @('GTX 1060', 11), @('GTX 1050 Ti', 6), @('GTX 1050', 5),
    @('RX 9070 XT', 76), @('RX 9070', 68), @('RX 9060 XT', 42), @('RX 7900 XTX', 82), @('RX 7900 XT', 70), @('RX 7900 GRE', 60), @('RX 7800 XT', 55), @('RX 7700 XT', 47), @('RX 7600 XT', 32), @('RX 7600', 30),
    @('RX 6950 XT', 60), @('RX 6900 XT', 56), @('RX 6800 XT', 52), @('RX 6800', 45), @('RX 6750 XT', 38), @('RX 6700 XT', 36), @('RX 6700', 33), @('RX 6650 XT', 30), @('RX 6600 XT', 28), @('RX 6600', 25),
    @('RX 6500 XT', 11), @('RX 5700 XT', 23), @('RX 5700', 21), @('RX 5600 XT', 19), @('RX 590', 11), @('RX 580', 10), @('RX 570', 8),
    @('Arc.*B580', 33), @('Arc.*B570', 29), @('Arc.*A770', 29), @('Arc.*A750', 26), @('Arc.*A580', 23), @('Arc.*A380', 8),
    @('Radeon.*890M', 11), @('Radeon.*880M', 10), @('Radeon.*780M', 9), @('Radeon.*760M', 7), @('Arc.*140V', 9), @('Intel.*Arc', 7), @('Radeon.*Graphics|Vega', 4), @('Iris', 3), @('UHD|HD Graphics', 1.5))
# name, kind, FPS on an RTX 4090-class card at 1080p High (GPU-bound), most FPS a fast CPU reaches, has DLSS/FSR, engine FPS cap (0 = none)
$FpsGames = @(
    @('Fortnite', 'Battle royale', 240, 330, 1, 0), @('Valorant', 'Tactical shooter', 650, 600, 0, 0), @('Counter-Strike 2', 'Tactical shooter', 450, 500, 1, 0),
    @('Apex Legends', 'Battle royale', 280, 300, 0, 300), @('Call of Duty: Warzone', 'Battle royale', 190, 260, 1, 0), @('Call of Duty: Black Ops 6', 'Shooter', 210, 280, 1, 0),
    @('Overwatch 2', 'Hero shooter', 480, 550, 1, 600), @('Rainbow Six Siege X', 'Tactical shooter', 460, 500, 1, 0), @('Marvel Rivals', 'Hero shooter', 160, 220, 1, 0),
    @('The Finals', 'Shooter', 210, 260, 1, 0), @('PUBG: Battlegrounds', 'Battle royale', 240, 260, 1, 0), @('Battlefield 6', 'Shooter', 180, 220, 1, 0),
    @('Escape from Tarkov', 'Extraction shooter', 150, 140, 1, 0), @('Deadlock', 'Hero shooter', 220, 230, 1, 0), @('Delta Force', 'Shooter', 220, 260, 1, 0),
    @('League of Legends', 'MOBA', 500, 450, 0, 0), @('Dota 2', 'MOBA', 330, 350, 0, 0), @('Rocket League', 'Sports', 500, 550, 0, 0), @('EA Sports FC 25', 'Sports', 280, 350, 0, 0),
    @('Minecraft (Java, vanilla)', 'Sandbox', 600, 700, 0, 0), @('Roblox', 'Sandbox', 450, 500, 0, 240), @('Rust', 'Survival', 150, 140, 1, 0),
    @('GTA V Enhanced', 'Open world', 220, 200, 1, 0), @('Red Dead Redemption 2', 'Open world', 140, 170, 1, 0), @('Cyberpunk 2077', 'Open-world RPG', 125, 170, 1, 0),
    @('Elden Ring', 'Action RPG', 160, 160, 0, 60), @("Baldur's Gate 3", 'RPG', 160, 140, 1, 0), @('Hogwarts Legacy', 'Open-world RPG', 130, 140, 1, 0),
    @('Black Myth: Wukong', 'Action', 100, 160, 1, 0), @('Alan Wake 2', 'Action horror', 95, 160, 1, 0), @('Monster Hunter Wilds', 'Action RPG', 90, 110, 1, 0),
    @('Helldivers 2', 'Co-op shooter', 130, 130, 0, 0), @('Starfield', 'Space RPG', 110, 120, 1, 0), @('Forza Horizon 5', 'Racing', 180, 220, 1, 0), @('Path of Exile 2', 'Action RPG', 160, 170, 1, 0))
function Get-GpuScore([string]$Name) {
    foreach ($g in $GpuTiers) {
        if ($Name -match $g[0]) { return [double]$g[1] * $(if ($Name -match 'Laptop|Mobile|Max-Q' -and $g[1] -gt 12) { 0.72 } else { 1 }) }   # laptop chips run at lower power
    }
    $null
}
function Get-CpuFactor {   # single-core benchmark score / a fast 2025 CPU; without a benchmark run, assume an upper-mid CPU
    $b = @(Read-Bench); if ($b -and $b[-1].Cpu) { [math]::Max(0.35, [math]::Min(1.25, [double]$b[-1].Cpu / 80)) } else { 0.85 }
}
function Get-FpsEstimate($Game, [double]$Gpu, [double]$CpuF, [int]$Res, [string]$Qual, [bool]$Up) {
    $rf = @{ 1080 = 1.0; 1440 = 0.7; 2160 = 0.4 }[$Res]; $qf = @{ Low = 1.75; Medium = 1.35; High = 1.0; Ultra = 0.78 }[$Qual]
    $uf = if ($Up -and $Game[4]) { @{ 1080 = 1.25; 1440 = 1.4; 2160 = 1.6 }[$Res] } else { 1 }
    $g = $Game[2] * $Gpu / 100 * $rf * $qf * $uf
    $c = $Game[3] * $CpuF * $(if ($Qual -eq 'Low') { 1.1 } else { 1 })
    $fps = [math]::Min($g, $c); $why = if ($g -le $c) { 'GPU' } else { 'CPU' }
    if ($Game[5] -and $fps -gt $Game[5]) { $fps = $Game[5]; $why = 'cap' }
    [pscustomobject]@{ Fps = [int][math]::Round($fps); By = $why }
}
$script:FpsRes = 1080; $script:FpsQ = 'High'
$sh = [Windows.SystemParameters]::PrimaryScreenHeight * $(try { $d = [double]"$((Get-RegValue 'HKCU:\Control Panel\Desktop\WindowMetrics' 'AppliedDPI').Value)"; if ($d) { $d / 96 } else { 1 } } catch { 1 })
if ($sh -ge 2000) { $script:FpsRes = 2160 } elseif ($sh -ge 1400) { $script:FpsRes = 1440 }
function Show-Fps {
    $gpu = Get-GpuScore "$GpuName"; $cpuF = Get-CpuFactor; $hz = ([HT.Native]::DisplayHz())[0]
    $ui.TxtFpsGpu.Text = "$GpuName"
    $ui.TxtFpsHw.Text = "$(if ($gpu) { "Graphics class: $([math]::Round($gpu)) (RTX 4090 = 100)" } else { 'Graphics card not in the list: estimates use a mid-range card' })  $([char]0xB7)  CPU: $(if (@(Read-Bench).Count) { "benchmark score x$([math]::Round($cpuF, 2))" } else { 'not benchmarked yet (assumed upper-mid)' })$(if ($hz) { "  $([char]0xB7)  monitor $hz Hz" })"
    if (-not $gpu) { $gpu = 25 }
    foreach ($grp in @(@('FpsRes', @(1080, 1440, 2160), 'FpsRes'), @('FpsQual', @('Low', 'Medium', 'High', 'Ultra'), 'FpsQ'))) {
        $ui[$grp[0]].Children.Clear()
        foreach ($v in $grp[1]) {
            $b = New-Object Windows.Controls.Button; $b.Margin = '0,0,6,0'; $b.Padding = '12,6'; $b.Tag = @($grp[2], $v)
            $b.Content = if ($v -is [int]) { @{ 1080 = '1080p'; 1440 = '1440p'; 2160 = '4K' }[$v] } else { $v }
            $b.Style = $Window.FindResource($(if ("$((Get-Variable $grp[2] -Scope Script).Value)" -eq "$v") { 'Btn' } else { 'Ghost' }))
            $b.Add_Click({ Set-Variable $this.Tag[0] $this.Tag[1] -Scope Script; Show-Fps })
            [void]$ui[$grp[0]].Children.Add($b)
        }
    }
    $ui.FpsList.Children.Clear()
    foreach ($g in $FpsGames) {
        $e = Get-FpsEstimate $g $gpu $cpuF $script:FpsRes $script:FpsQ ([bool]$ui.SwFpsUp.IsChecked)
        $verdict = if ($e.Fps -ge 240) { 'Smooth at 240 Hz' } elseif ($e.Fps -ge 144) { 'Great for 144 Hz' } elseif ($e.Fps -ge 90) { 'Very smooth' } elseif ($e.Fps -ge 60) { 'Smooth' } elseif ($e.Fps -ge 40) { 'Playable' } else { 'Lower the settings' }
        $col = if ($e.Fps -ge 90) { '#3DDC97' } elseif ($e.Fps -ge 50) { '#FFB648' } else { '#FF4A62' }
        $note = switch ($e.By) { 'cap' { "game caps at $($g[5])" } 'CPU' { 'limited by CPU' } default { 'limited by GPU' } }
        $w = ([math]::Min(1.0, $e.Fps / 360.0)).ToString('0.###', [Globalization.CultureInfo]::InvariantCulture)   # XAML wants a dot decimal
        $x = @"
<Grid xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Margin='0,0,0,9'><Grid.ColumnDefinitions><ColumnDefinition Width='230'/><ColumnDefinition/><ColumnDefinition Width='80'/><ColumnDefinition Width='150'/></Grid.ColumnDefinitions>
 <StackPanel><TextBlock Text='$(ConvertTo-XmlText $g[0])' FontWeight='SemiBold' FontSize='13' Foreground='#F2F4F8'/><TextBlock Text='$(ConvertTo-XmlText $g[1])' FontSize='11' Foreground='#77777F'/></StackPanel>
 <Grid Grid.Column='1' Height='8' VerticalAlignment='Center' Margin='0,0,14,0'>
  <Border CornerRadius='4' Background='#232327'/><Border CornerRadius='4' Background='$col' RenderTransformOrigin='0,0.5'><Border.RenderTransform><ScaleTransform ScaleX='$w'/></Border.RenderTransform></Border></Grid>
 <TextBlock Grid.Column='2' VerticalAlignment='Center' FontSize='18' FontWeight='Bold' Foreground='White'><Run Text='$($e.Fps)'/><Run Text=' fps' FontSize='11' Foreground='#9A9AA2'/></TextBlock>
 <StackPanel Grid.Column='3' VerticalAlignment='Center'><TextBlock Text='$verdict' FontSize='12' Foreground='$col' FontWeight='SemiBold'/><TextBlock Text='$note' FontSize='11' Foreground='#77777F'/></StackPanel>
</Grid>
"@
        [void]$ui.FpsList.Children.Add([HT.Theme]::Parse($x))
    }
}
$ui.SwFpsUp.Add_Click({ Show-Fps })

# ---------------------------------------------------------------- recommended settings
$CatNames = @{ Perf = 'FPS & Performance'; Display = 'Display'; Input = 'Input & Latency'; Mouse = 'Mouse'; Keys = 'Keyboard'; Net = 'Network'; Tcp = 'TCP optimizer'; Pad = 'Controller'; Audio = 'Audio'; Disk = 'Storage'; Svc = 'Services'; Priv = 'Privacy'; Win = 'Windows & QoL'; Fan = 'Fans' }
function Show-Rec {
    $ui.RecHw.Children.Clear()
    $gpu = Get-GpuScore "$GpuName"; $hz = ([HT.Native]::DisplayHz())[0]; $vram = if ($VramTotal) { [math]::Round($VramTotal / 1GB) } else { $null }
    $nics = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object Status -eq 'Up'); $wired = [bool]($nics | Where-Object { $_.PhysicalMediaType -eq '802.3' })
    Add-InfoRow $ui.RecHw 'Type' $(if ($IsLaptop) { 'Laptop: tweaks that only add heat are left out' } else { 'Desktop' }) 110
    Add-InfoRow $ui.RecHw 'Processor' $ui.TxtCpuName.Text 110
    Add-InfoRow $ui.RecHw 'Graphics' "$GpuName$(if ($vram) { "  ($vram GB)" })$(if ($gpu) { "  $([char]0xB7)  class $([math]::Round($gpu))" })" 110
    Add-InfoRow $ui.RecHw 'Memory' ('{0:N0} GB' -f ($CompInfo.TotalPhysicalMemory / 1GB)) 110
    if ($hz) { Add-InfoRow $ui.RecHw 'Monitor' "$hz Hz" 110 }
    Add-InfoRow $ui.RecHw 'Connection' $(if (-not $nics) { 'offline' } elseif ($wired) { 'Ethernet' } else { 'Wi-Fi' }) 110

    $ui.RecList.Children.Clear()
    $todo = @($Cards | Where-Object { $_.T.Rec -and -not $_.Sw.IsChecked -and (Test-Applicable $_.T) })
    $ui.TxtRecCount.Text = if ($todo) { "$($todo.Count) to go" } else { '' }
    $ui.TxtRecAll.Text = if ($todo) { "Apply all $($todo.Count)" } else { 'All applied' }; $ui.BtnRecAll.IsEnabled = [bool]$todo
    if (-not $todo) { [void]$ui.RecList.Children.Add((New-Card 'Everything recommended is on' 'Your PC already has every recommended Windows setting. Nice.' @() $null)) }
    foreach ($c in ($todo | Sort-Object { $_.T.Cat })) {
        $b = New-Object Windows.Controls.Button; $b.Content = 'Apply'; $b.Style = $Window.FindResource('Btn'); $b.Margin = 0; $b.Tag = $c.T
        $b.Add_Click({ Invoke-TweakSet @($this.Tag); Show-Rec })
        [void]$ui.RecList.Children.Add((New-Card $c.T.Title $c.T.Desc @($CatNames[$c.T.Cat], $c.T.Restart) $b))
    }

    $ui.RecGame.Children.Clear()
    $s = if ($gpu) { $gpu } else { 25 }
    $preset = if ($s -ge 70) { 'High to Ultra, at 1440p or 4K' } elseif ($s -ge 40) { 'High, at 1440p (Ultra at 1080p)' } elseif ($s -ge 22) { 'Medium to High, at 1080p' } elseif ($s -ge 12) { 'Low to Medium, at 1080p' } else { 'Low, at 1080p or lower with upscaling' }
    $rtx = "$GpuName" -match 'RTX'; $nv = "$GpuName" -match 'NVIDIA'; $amd = "$GpuName" -match 'AMD|Radeon'
    $tips = @(
        @('Graphics preset', "$preset. Shadows, volumetric fog and reflections cost the most FPS; turn those down first.")
        @('Upscaling', $(if ($rtx) { 'DLSS Quality (Balanced at 4K). It looks close to native and adds 30-60% FPS.' } else { 'FSR or XeSS on Quality where the game has it, for 30-50% more FPS.' }))
        @('Frame cap', $(if ($hz -gt 60) { "Cap FPS at $($hz - 3) (3 below your $hz Hz) with G-SYNC / FreeSync on: smooth, tear-free and low latency." } else { 'Raise your monitor to its highest refresh rate first (Display page), then cap FPS 3 below it.' }))
        @('Latency', $(if ($nv) { 'NVIDIA Reflex: On + Boost in every game that has it.' } elseif ($amd) { 'AMD Anti-Lag 2 in games that have it, or Anti-Lag in Adrenalin.' } else { 'Use the game''s low-latency or "reduced buffering" option if it has one.' }))
        @('V-Sync', 'Off in game. With G-SYNC, turn V-Sync on in the NVIDIA Control Panel instead and keep the frame cap above.')
        @('Textures', $(if (-not $vram) { 'Match texture quality to your video memory: 6 GB = Medium, 8 GB = High, 12 GB+ = Ultra.' } elseif ($vram -le 6) { "$vram GB of video memory: Medium textures. Higher ones cause stutter." } elseif ($vram -le 8) { "$vram GB of video memory: High textures; skip Ultra in the newest games." } else { "$vram GB of video memory: Ultra textures are fine." }))
        @('Display mode', 'Fullscreen (exclusive) or borderless with Windows'' "Optimizations for windowed games" on (Display page) for the lowest latency.'))
    if ("$GpuName" -match 'RTX (40|50)|RX (7|9)\d{3}') { $tips += , @('Frame generation', 'Great in single-player games once you already have 60+ FPS. Leave it off in shooters: it adds input delay.') }
    foreach ($t in $tips) { Add-HealthRow $true $t[0] $t[1] $ui.RecGame }
}
$ui.BtnRecAll.Add_Click({ $ui.BtnOptimize.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent))); Show-Rec })

# ---------------------------------------------------------------- dashboard layout (tiles the user hid are saved in settings)
$DashTiles = [ordered]@{ DashHero = 'Score & quick actions'; DashCpu = 'CPU'; DashGpu = 'GPU'; DashRam = 'Memory'; DashPing = 'Ping'; CardSys = 'System'; DashHealth = 'Health check' }
function Set-DashLayout {
    $hide = @($AppSettings.DashHidden)
    foreach ($k in $DashTiles.Keys) { $ui[$k].Visibility = if ($hide -contains $k) { 'Collapsed' } else { 'Visible' } }
}
foreach ($k in $DashTiles.Keys) {
    $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'; $sp.Margin = '0,0,22,8'
    $sw = New-Switch $k (@($AppSettings.DashHidden) -notcontains $k) {
        Set-AppSetting DashHidden @($ui.DashChecks.Children | ForEach-Object { $_.Children[0] } | Where-Object { -not $_.IsChecked } | ForEach-Object { "$($_.Tag)" })
        Set-DashLayout
    }
    $tb = New-Object Windows.Controls.TextBlock; $tb.Text = $DashTiles[$k]; $tb.VerticalAlignment = 'Center'; $tb.Margin = '10,0,0,0'
    [void]$sp.Children.Add($sw); [void]$sp.Children.Add($tb); [void]$ui.DashChecks.Children.Add($sp)
}
Set-DashLayout
$ui.BtnDashCustom.Add_Click({ $ui.DashCustom.Visibility = if ($ui.DashCustom.Visibility -eq 'Visible') { 'Collapsed' } else { 'Visible' } })
$ui.BtnSetDash.Add_Click({ $ui.NavDash.IsChecked = $true; $ui.DashCustom.Visibility = 'Visible' })
$ui.BtnHealthRecheck.Add_Click({ try { Show-SystemInfo; Set-Status 'Health check updated.' } catch { Set-Status "Health check failed: $($_.Exception.Message)" $true } })

# ---------------------------------------------------------------- driver updates from Windows Update
$DrvWork = {
    param($o)
    try {
        $s = New-Object -ComObject Microsoft.Update.Session; $s.ClientApplicationID = 'Hype Tweaks'
        $r = $s.CreateUpdateSearcher().Search("IsInstalled=0 and Type='Driver' and IsHidden=0")
        if (-not $o.Install) {
            $list = @(foreach ($u in $r.Updates) {
                [pscustomobject]@{ Id = $u.Identity.UpdateID; Title = $u.Title; Class = "$($u.DriverClass)"; Date = $(try { ([datetime]$u.DriverVerDate).ToString('yyyy-MM-dd') } catch { '' }); MB = [math]::Round($u.MaxDownloadSize / 1MB, 1) } })
            return (ConvertTo-Json @{ List = $list } -Depth 3 -Compress)
        }
        $col = New-Object -ComObject Microsoft.Update.UpdateColl
        foreach ($u in $r.Updates) { if ($o.Ids -contains $u.Identity.UpdateID) { if (-not $u.EulaAccepted) { $u.AcceptEula() }; [void]$col.Add($u) } }
        if (-not $col.Count) { return '{"Done":0,"Of":0}' }
        $d = $s.CreateUpdateDownloader(); $d.Updates = $col; [void]$d.Download()
        $i = $s.CreateUpdateInstaller(); $i.Updates = $col; $res = $i.Install()
        $ok = 0; for ($k = 0; $k -lt $col.Count; $k++) { if ($res.GetUpdateResult($k).ResultCode -eq 2) { $ok++ } }
        ConvertTo-Json @{ Done = $ok; Of = $col.Count; Reboot = [bool]$res.RebootRequired } -Compress
    } catch { "ERROR: $($_.Exception.Message)" }
}
$script:DrvSwitches = @()
$ui.BtnDrvFind.Add_Click({
    $ui.BtnDrvFind.IsEnabled = $false; $ui.BtnDrvInstall.IsEnabled = $false; $ui.DrvBusy.Visibility = 'Visible'; $ui.DrvList.Children.Clear()
    $ui.TxtDrv.Text = 'Asking Windows Update for newer drivers... this can take a minute.'
    Invoke-Bg $DrvWork @{ Install = $false } {
        param($out)
        $ui.BtnDrvFind.IsEnabled = $true; $ui.DrvBusy.Visibility = 'Collapsed'; $script:DrvSwitches = @()
        if ($out -like 'ERROR*') { $ui.TxtDrv.Text = "Could not check: $($out.Substring(7))"; return }
        $list = @((ConvertFrom-Json $out).List | Where-Object { $_ })
        $ui.TxtDrv.Text = if ($list) { "$($list.Count) newer driver(s) found. Tick the ones to install." } else { 'All your drivers are up to date with Windows Update. For the newest graphics driver use the button below.' }
        foreach ($d in $list) {
            $sw = New-Object Windows.Controls.Primitives.ToggleButton; $sw.Style = $Window.FindResource('Switch'); $sw.IsChecked = $true; $sw.Tag = $d.Id
            $script:DrvSwitches += $sw
            [void]$ui.DrvList.Children.Add((New-Card $d.Title "$(if ($d.Class) { "$($d.Class)  $([char]0xB7)  " })$(if ($d.Date) { "driver from $($d.Date)  $([char]0xB7)  " })$($d.MB) MB" @() $sw))
        }
        $ui.BtnDrvInstall.IsEnabled = [bool]$list
    }
})
$ui.BtnDrvInstall.Add_Click({
    $ids = @($script:DrvSwitches | Where-Object IsChecked | ForEach-Object Tag); if (-not $ids) { Set-Status 'Tick at least one driver.' $true; return }
    if ((Show-Dialog "Install $($ids.Count) driver(s)?" "They are downloaded from Windows Update and installed now. Devices may blink off for a moment, and some drivers need a restart.`n`nTip: create a restore point first (Dashboard)." @('Install', 'Cancel') 'question') -ne 'Install') { return }
    $ui.BtnDrvFind.IsEnabled = $false; $ui.BtnDrvInstall.IsEnabled = $false; $ui.DrvBusy.Visibility = 'Visible'; $ui.TxtDrv.Text = 'Downloading and installing... keep the app open.'
    Invoke-Bg $DrvWork @{ Install = $true; Ids = $ids } {
        param($out)
        $ui.BtnDrvFind.IsEnabled = $true; $ui.DrvBusy.Visibility = 'Collapsed'
        if ($out -like 'ERROR*') { $ui.TxtDrv.Text = "Install failed: $($out.Substring(7))"; Set-Status 'Driver install failed.' $true; return }
        $r = ConvertFrom-Json $out
        $ui.TxtDrv.Text = "Installed $($r.Done) of $($r.Of) driver(s).$(if ($r.Reboot) { ' Restart your PC to finish.' })"; $ui.DrvList.Children.Clear()
        Set-Status $ui.TxtDrv.Text ($r.Done -lt $r.Of)
    }
})

# ---------------------------------------------------------------- game boost presets
$BoostGames = [ordered]@{
    'Fortnite' = @('FortniteClient-Win64-Shipping.exe'); 'Valorant' = @('VALORANT-Win64-Shipping.exe'); 'Counter-Strike 2' = @('cs2.exe'); 'Apex Legends' = @('r5apex.exe', 'r5apex_dx12.exe')
    'Call of Duty' = @('cod.exe'); 'Overwatch 2' = @('Overwatch.exe'); 'Rainbow Six Siege' = @('RainbowSix.exe'); 'Marvel Rivals' = @('Marvel-Win64-Shipping.exe'); 'The Finals' = @('Discovery.exe')
    'PUBG' = @('TslGame.exe'); 'Escape from Tarkov' = @('EscapeFromTarkov.exe'); 'Deadlock' = @('deadlock.exe'); 'League of Legends' = @('League of Legends.exe'); 'Dota 2' = @('dota2.exe')
    'Rocket League' = @('RocketLeague.exe'); 'Roblox' = @('RobloxPlayerBeta.exe'); 'Minecraft' = @('Minecraft.Windows.exe', 'javaw.exe'); 'GTA V' = @('GTA5.exe', 'GTA5_Enhanced.exe')
    'Red Dead Redemption 2' = @('RDR2.exe'); 'Cyberpunk 2077' = @('Cyberpunk2077.exe'); 'Elden Ring' = @('eldenring.exe'); 'Rust' = @('RustClient.exe'); 'Helldivers 2' = @('helldivers2.exe')
}
$script:PrePrio = 3
function Show-BoostPresets {
    $have = @{}; foreach ($b in @(Get-Boosted)) { $have[$b.Exe.ToLower()] = $b.Prio }
    $ui.BoostPresets.Children.Clear()
    foreach ($k in $BoostGames.Keys) {
        $on = -not @($BoostGames[$k] | Where-Object { -not $have.ContainsKey($_.ToLower()) }).Count
        $b = New-Object Windows.Controls.Button; $b.Content = $k; $b.Tag = @($k, $on); $b.Margin = '0,0,8,8'; $b.Padding = '12,6'
        $b.Style = $Window.FindResource($(if ($on) { 'Btn' } else { 'Ghost' })); $b.ToolTip = ($BoostGames[$k] -join ', ')
        $b.Add_Click({
            $name = $this.Tag[0]; $exes = $BoostGames[$name]
            try {
                if ($this.Tag[1]) { foreach ($e in $exes) { Remove-Item "$Ifeo\$e\PerfOptions" -Recurse -Force -ErrorAction SilentlyContinue }; Set-Status "Removed boost for $name." }
                else { foreach ($e in $exes) { Add-Boost $e $script:PrePrio }; Set-Status "$name will start with $($PrioNames[$script:PrePrio]) priority. Restart it if it is running." }
            } catch { Set-Status $_.Exception.Message $true }
            Show-Boost
        })
        [void]$ui.BoostPresets.Children.Add($b)
    }
}
foreach ($n in 'BtnPreHigh', 'BtnPreAbove') {
    $ui[$n].Add_Click({ $script:PrePrio = [int]$this.Tag; foreach ($x in 'BtnPreHigh', 'BtnPreAbove') { $ui[$x].Style = $Window.FindResource($(if ($ui[$x] -eq $this) { 'Btn' } else { 'Ghost' })) } })
}
$ui.BtnPreAll.Add_Click({
    $n = 0; $have = @(Get-Boosted | ForEach-Object { $_.Exe.ToLower() })
    foreach ($exes in $BoostGames.Values) { foreach ($e in $exes) { if ($have -notcontains $e.ToLower()) { Add-Boost $e $script:PrePrio; $n++ } } }
    Set-Status "Boosted $n more game file(s) with $($PrioNames[$script:PrePrio]) priority."; Show-Boost
})

# ---------------------------------------------------------------- controller stick / trigger curves (preview; games and Steam Input apply them)
$CurvePresets = [ordered]@{ 'Aggressive' = 0.7; 'Linear' = 1.0; 'Relaxed' = 1.4; 'Precise' = 2.0; 'Extra precise' = 2.6 }
function Get-CurveOut([double]$X, [double]$Dz, [double]$Anti, [double]$Outer, [double]$Exp) {
    if ($X -le $Dz) { return 0.0 }
    $t = [math]::Min(1.0, ($X - $Dz) / [math]::Max(0.01, 1 - $Dz - $Outer))   # 1.0, not 1: an int first argument picks the int overload and rounds
    $Anti + (1 - $Anti) * [math]::Pow($t, $Exp)
}
function Get-SteamCurve([double]$Exp) { if ($Exp -lt 0.85) { 'Aggressive' } elseif ($Exp -le 1.15) { 'Linear' } elseif ($Exp -le 1.6) { 'Relaxed' } elseif ($Exp -le 2.2) { 'Wide' } else { 'Extra Wide' } }
function Update-Curve {
    $dz = $ui.SlDz.Value / 100; $anti = $ui.SlAntiDz.Value / 100; $outer = $ui.SlOuterDz.Value / 100; $e = $ui.SlCurve.Value
    $ui.ValCurve.Text = '{0:N2}' -f $e; $ui.ValAntiDz.Text = "$([int]$ui.SlAntiDz.Value)%"; $ui.ValOuterDz.Text = "$([int]$ui.SlOuterDz.Value)%"
    $ui.ValTrigDz.Text = "$([int]$ui.SlTrigDz.Value)%"; $ui.ValTrigCurve.Text = '{0:N2}' -f $ui.SlTrigCurve.Value
    $a = New-Object Windows.Media.PointCollection; $b = New-Object Windows.Media.PointCollection
    for ($i = 0; $i -le 40; $i++) {
        $x = $i / 40
        $a.Add((New-Object Windows.Point (160 * $x), (160 - 160 * (Get-CurveOut $x $dz $anti $outer $e))))
        $b.Add((New-Object Windows.Point (160 * $x), (160 - 160 * (Get-CurveOut $x ($ui.SlTrigDz.Value / 100) 0 0 $ui.SlTrigCurve.Value))))
    }
    $ui.CurveLine.Points = $a; $ui.CurveTrig.Points = $b
    foreach ($c in $ui.CurvePresets.Children) { $c.Style = $Window.FindResource($(if ([math]::Abs($CurvePresets[$c.Tag] - $e) -lt 0.03) { 'Btn' } else { 'Ghost' })) }
    $ui.TxtCurveHow.Text = "Windows has no system-wide stick curve, so set these where you play. Steam Input: response curve ""$(Get-SteamCurve $e)"", deadzone $([int]$ui.SlDz.Value)%, outer deadzone $([int]$ui.SlOuterDz.Value)%. In game: stick deadzone $([int]$ui.SlDz.Value)%, trigger deadzone $([int]$ui.SlTrigDz.Value)%$(if ($anti -gt 0) { ", anti-deadzone $([int]$ui.SlAntiDz.Value)% (only if the game has its own deadzone you cannot lower)" }). Lower curve = faster aim near the center; higher = finer aim, faster at the edge."
}
foreach ($k in $CurvePresets.Keys) {
    $b = New-Object Windows.Controls.Button; $b.Content = $k; $b.Tag = $k; $b.Margin = '0,0,6,6'; $b.Padding = '12,6'; $b.Style = $Window.FindResource('Ghost')
    $b.Add_Click({ $ui.SlCurve.Value = $CurvePresets[$this.Tag] }); [void]$ui.CurvePresets.Children.Add($b)
}
foreach ($n in 'SlDz', 'SlAntiDz', 'SlOuterDz', 'SlCurve', 'SlTrigDz', 'SlTrigCurve') { $ui[$n].Add_ValueChanged({ Update-Curve }) }
$ui.BtnCurveReset.Add_Click({ $ui.SlCurve.Value = 1; $ui.SlAntiDz.Value = 0; $ui.SlOuterDz.Value = 2; $ui.SlTrigDz.Value = 5; $ui.SlTrigCurve.Value = 1 })
$ui.BtnCurveCopy.Add_Click({ $t = $ui.TxtCurveHow.Text; [Windows.Clipboard]::SetText($t.Substring([math]::Max(0, $t.IndexOf('Steam')))); Set-Status 'Curve settings copied.' })
Update-Curve

# ---------------------------------------------------------------- account
$ui.BtnLogout.Add_Click({
    if ((Show-Dialog 'Log out?' 'Your key and username are removed from this PC. You need your key to log in again. Your tweaks stay as they are.' @('Log out', 'Cancel') 'warn') -ne 'Log out') { return }
    Remove-Item $LicenseFile, $UserFile -ErrorAction SilentlyContinue; $script:AppUser = ''
    if (-not (Request-License 'You are logged out. Log in with your username and key.')) { $Window.Close() } else { Show-Settings }
})

# ================================================================ 1.13: history, audio, storage, security, graphics card, game library, FPS tools, alerts
# ---------------------------------------------------------------- tweak history (applied / undone), shown newest first
function Read-History {
    $f = Join-Path $DataDir 'history.json'
    if (-not (Test-Path $f)) { return @() }
    try { @((Get-Content $f -Raw | ConvertFrom-Json) | ForEach-Object { $_ }) } catch { @() }   # piping flattens the array PS 5.1 returns as one object
}
function Add-History([string]$Id, [string]$Title, [string]$Action) {
    try {
        $h = @(Read-History) + [pscustomobject]@{ Time = (Get-Date).ToString('s'); Id = $Id; Title = $Title; Action = $Action }
        if ($h.Count -gt 400) { $h = $h[($h.Count - 400)..($h.Count - 1)] }
        New-Item $DataDir -ItemType Directory -Force | Out-Null
        ConvertTo-Json @($h) -Depth 3 | Set-Content (Join-Path $DataDir 'history.json') -Encoding UTF8
    } catch { }   # the log must never block a tweak
}
function Show-History {
    $ui.HistList.Children.Clear()
    $h = @(Read-History); [array]::Reverse($h)
    if (-not $h.Count) { [void]$ui.HistList.Children.Add((New-Card 'Nothing here yet' 'Every tweak you apply or undo from now on is listed here.' @() $null)); return }
    $b = Read-Backup; $seen = @{}; $byId = @{}; foreach ($t in $Tweaks) { $byId[$t.Id] = $t }
    foreach ($e in ($h | Select-Object -First 150)) {
        $t = $byId["$($e.Id)"]; $ctl = $null
        if ($t -and -not $seen.ContainsKey($e.Id) -and $e.Action -eq 'Applied' -and $b.ContainsKey($e.Id)) {   # only the latest entry of a tweak that is still on
            $ctl = New-Object Windows.Controls.Button; $ctl.Content = 'Undo'; $ctl.Style = $Window.FindResource('Ghost'); $ctl.Tag = $t; $ctl.Margin = '0'
            $ctl.Add_Click({ try { Undo-Tweak $this.Tag; Set-Status "Undone: $($this.Tag.Title)" } catch { Set-Status $_.Exception.Message $true }; Update-AllSwitches; Show-History })
        }
        $seen["$($e.Id)"] = 1
        $when = try { ([datetime]$e.Time).ToString('g') } catch { "$($e.Time)" }
        [void]$ui.HistList.Children.Add((New-Card "$($e.Title)" $when @("$($e.Action)") $ctl))
    }
}
$ui.BtnHistClear.Add_Click({
    if ((Show-Dialog 'Clear the history list?' 'Only the list is cleared. Your tweaks and their backups stay, and Undo on each tweak still works.' @('Clear', 'Cancel') 'question') -ne 'Clear') { return }
    Remove-Item (Join-Path $DataDir 'history.json') -ErrorAction SilentlyContinue; Show-History
})

# ---------------------------------------------------------------- audio page
function Show-Audio {
    $d = [HT.Audio]::Default()
    if ($d) { $ui.TxtAudioDev.Text = $d[0]; $ui.TxtAudioSub.Text = "Volume $($d[2])%$(if ($d[1] -eq '1') { '  ·  muted' })" }
    else { $ui.TxtAudioDev.Text = 'No playback device'; $ui.TxtAudioSub.Text = 'Plug in headphones or speakers.' }
}
$ui.BtnSndSettings.Add_Click({ Start-Process 'ms-settings:sound' })
$ui.BtnSndMixer.Add_Click({ Start-Process 'ms-settings:apps-volume' })
$ui.BtnSndCpl.Add_Click({ Start-Process 'control.exe' 'mmsys.cpl' })

# ---------------------------------------------------------------- storage page
$DiskWork = {
    $disks = foreach ($d in @(Get-PhysicalDisk -ErrorAction SilentlyContinue)) {
        $r = try { $d | Get-StorageReliabilityCounter -ErrorAction Stop } catch { $null }
        $letters = try { @(Get-Partition -DiskNumber $d.DeviceId -ErrorAction Stop | Where-Object DriveLetter | ForEach-Object { "$($_.DriveLetter):" }) } catch { @() }
        [pscustomobject]@{ Name = "$($d.FriendlyName)"; Media = "$($d.MediaType)"; Bus = "$($d.BusType)"; Size = [double]$d.Size; Health = "$($d.HealthStatus)"
            Wear = $(if ($r -and "$($r.Wear)" -match '^\d+$') { [int]$r.Wear } else { -1 }); Temp = $(if ($r -and "$($r.Temperature)" -match '^\d+$') { [int]$r.Temperature } else { -1 })
            Hours = $(if ($r -and "$($r.PowerOnHours)" -match '^\d+$') { [long]$r.PowerOnHours } else { -1 }); Letters = ($letters -join ' ') }   # -1: the drive does not report it
    }
    $vols = foreach ($v in @(Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter -and "$($_.DriveType)" -eq 'Fixed' -and $_.Size })) {
        [pscustomobject]@{ L = "$($v.DriveLetter)"; Label = "$($v.FileSystemLabel)"; Free = [double]$v.SizeRemaining; Size = [double]$v.Size }
    }
    $trim = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' -ErrorAction SilentlyContinue).DisableDeleteNotification
    $pf = @(Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue | ForEach-Object { [pscustomobject]@{ Name = "$($_.Name)"; Size = [int]$_.AllocatedBaseSize; Used = [int]$_.CurrentUsage; Peak = [int]$_.PeakUsage } })
    $auto = [bool](Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).AutomaticManagedPagefile
    ConvertTo-Json @{ Disks = @($disks); Vols = @($vols); Trim = $trim; Page = $pf; PageAuto = $auto } -Depth 4 -Compress
}
function Show-StorageResult([string]$Out) {
    $ui.DiskBusy.Visibility = 'Collapsed'; $ui.DiskList.Children.Clear()
    $r = try { $Out | ConvertFrom-Json } catch { $null }
    if (-not $r) { $ui.TxtTrim.Text = "Could not read the drives. $Out"; return }
    $ui.TxtTrim.Text = if ("$($r.Trim)" -eq '1') { 'TRIM is OFF: SSDs slowly get slower. Turn it on below (Settings).' } else { 'TRIM is on: Windows tells your SSDs which blocks are free, so they stay fast.' }
    foreach ($d in @($r.Disks | Where-Object { $_ })) {
        $bits = @($d.Media, $d.Bus, (Format-Size $d.Size)) | Where-Object { $_ -and $_ -ne 'Unspecified' }
        if ($d.Temp -gt 0) { $bits += "$($d.Temp)°C" }
        if ($d.Wear -ge 0) { $bits += "$($d.Wear)% worn" }
        if ($d.Hours -gt 0) { $bits += '{0:N0} hours on' -f $d.Hours }
        if ($d.Letters) { $bits += $d.Letters }
        $ok = [bool]($d.Health -eq 'Healthy' -and $d.Wear -lt 80)
        $why = if ($d.Health -ne 'Healthy') { "Windows reports this drive as $($d.Health). Back up your files now." } elseif (-not $ok) { 'This SSD is near the end of its rated life. Back up and plan a replacement.' } elseif ($d.Media -eq 'HDD') { 'A hard disk: fine for storage, but install games on an SSD for faster loading.' } else { 'Healthy.' }
        Add-HealthRow $ok "$($d.Name)" "$($bits -join '  ·  ')`n$why" $ui.DiskList
    }
    foreach ($v in @($r.Vols | Where-Object { $_ })) {
        $pct = [math]::Round(100 * $v.Free / $v.Size)
        Add-HealthRow ($pct -ge 10) "Drive $($v.L):$(if ($v.Label) { " ($($v.Label))" })  $(Format-Size $v.Free) free of $(Format-Size $v.Size)" $(if ($pct -ge 10) { "$pct% free." } else { "Only $pct% free. Windows and games slow down on a full drive: use the Cleaner." }) $ui.DiskList
    }
    $pf = @($r.Page | Where-Object { $_ })
    $ui.TxtPage.Text = if ($pf) { (($pf | ForEach-Object { '{0}: {1:N0} MB, {2:N0} MB in use now (peak {3:N0} MB)' -f $_.Name, $_.Size, $_.Used, $_.Peak }) -join "`n") + "`n" + $(if ($r.PageAuto) { 'Windows sizes it automatically, which is the right choice for gaming.' } else { 'Set to a fixed size. "Automatically manage" is the safe choice for gaming.' }) + ' Never turn the page file off: games crash instead of slowing down when memory runs out.' }
                       else { 'No page file. Games crash when memory runs out without one: set it back to automatic.' }
}
function Show-Storage { $ui.DiskBusy.Visibility = 'Visible'; Invoke-Bg $DiskWork $null { param($out) Show-StorageResult $out } }
$ui.BtnDiskRefresh.Add_Click({ Show-Storage })
$ui.BtnPageCfg.Add_Click({ Start-Process 'SystemPropertiesPerformance.exe' })
$ui.BtnTrim.Add_Click({
    $ui.BtnTrim.IsEnabled = $false; $ui.DiskBusy.Visibility = 'Visible'; Set-Status 'Running TRIM on your SSDs...'
    Invoke-Bg {
        $ssd = @(Get-PhysicalDisk -ErrorAction SilentlyContinue | Where-Object { "$($_.MediaType)" -eq 'SSD' } | ForEach-Object { $_.DeviceId })
        $l = @(foreach ($n in $ssd) { Get-Partition -DiskNumber $n -ErrorAction SilentlyContinue | Where-Object DriveLetter | ForEach-Object DriveLetter })
        if (-not $l) { return 'No SSD drive letters found.' }
        @(foreach ($x in $l) { try { Optimize-Volume -DriveLetter $x -ReTrim -ErrorAction Stop; "${x}: trimmed" } catch { "${x}: $($_.Exception.Message)" } }) -join ', '
    } $null { param($out) $ui.BtnTrim.IsEnabled = $true; $ui.DiskBusy.Visibility = 'Collapsed'; Set-Status "TRIM: $out" }
})
$BigWork = {
    $roots = @(Get-ChildItem $env:USERPROFILE -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'AppData' }) +
             @(Get-ChildItem $env:LOCALAPPDATA, $env:APPDATA -Directory -Force -ErrorAction SilentlyContinue)
    $res = foreach ($d in ($roots | Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) })) {
        [pscustomobject]@{ Path = $d.FullName; Size = [double](Get-ChildItem -LiteralPath $d.FullName -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum }
    }
    ConvertTo-Json @($res | Where-Object Size | Sort-Object Size -Descending | Select-Object -First 15) -Compress
}
function Show-BigResult([string]$Out) {
    $ui.BigBusy.Visibility = 'Collapsed'; $ui.BtnBigScan.IsEnabled = $true; $ui.BigList.Children.Clear()
    $list = @(try { ($Out | ConvertFrom-Json) | ForEach-Object { $_ } } catch { }) | Where-Object { $_ }
    if (-not $list) { $ui.TxtBig.Text = 'Nothing big found.'; return }
    $max = [math]::Max(1.0, [double]$list[0].Size)
    $ui.TxtBig.Text = "The $($list.Count) biggest folders. Open one to see what is inside; delete only what you know."
    foreach ($f in $list) {
        $w = ([double]$f.Size / $max).ToString('0.###', [Globalization.CultureInfo]::InvariantCulture)
        [void]$ui.BigList.Children.Add([HT.Theme]::Parse(@"
<Grid xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Margin='0,4,0,4'><Grid.ColumnDefinitions><ColumnDefinition Width='2*'/><ColumnDefinition Width='3*'/><ColumnDefinition Width='90'/><ColumnDefinition Width='Auto'/></Grid.ColumnDefinitions>
 <TextBlock Text='$(ConvertTo-XmlText $f.Path)' FontSize='12.5' TextTrimming='CharacterEllipsis' VerticalAlignment='Center' Margin='0,0,12,0' ToolTip='$(ConvertTo-XmlText $f.Path)'/>
 <Grid Grid.Column='1' Height='6' VerticalAlignment='Center'><Border CornerRadius='3' Background='#232327'/><Border CornerRadius='3' Background='#FF2E4A' RenderTransformOrigin='0,0.5'><Border.RenderTransform><ScaleTransform ScaleX='$w'/></Border.RenderTransform></Border></Grid>
 <TextBlock Grid.Column='2' Text='$(Format-Size $f.Size)' FontWeight='SemiBold' HorizontalAlignment='Right' VerticalAlignment='Center' Margin='0,0,12,0'/>
 <Button Grid.Column='3' Content='Open' Tag='$(ConvertTo-XmlText $f.Path)' Padding='10,3' Margin='0'/>
</Grid>
"@))
    }
    foreach ($g in $ui.BigList.Children) { $g.Children[3].Style = $Window.FindResource('Ghost') }
}
$ui.BigList.AddHandler([Windows.Controls.Primitives.ButtonBase]::ClickEvent, [Windows.RoutedEventHandler]{
    param($s, $e); $p = "$($e.OriginalSource.Tag)"; if ($p -and (Test-Path -LiteralPath $p)) { Start-Process explorer.exe "`"$p`"" }
})
$ui.BtnBigScan.Add_Click({
    $ui.BtnBigScan.IsEnabled = $false; $ui.BigBusy.Visibility = 'Visible'; $ui.TxtBig.Text = 'Measuring your folders... this can take a minute.'
    Invoke-Bg $BigWork $null { param($out) Show-BigResult $out }
})

# ---------------------------------------------------------------- security page
$SecWork = {
    $r = [ordered]@{}
    try { $m = Get-MpComputerStatus -ErrorAction Stop; $r.DefRt = [bool]$m.RealTimeProtectionEnabled; $r.DefAge = [int]$m.AntivirusSignatureAge } catch { $r.DefRt = $null }
    $r.Av = @(try { Get-CimInstance -Namespace root/SecurityCenter2 -ClassName AntiVirusProduct -ErrorAction Stop | ForEach-Object { "$($_.displayName)" } } catch { })
    $r.Fw = @(try { Get-NetFirewallProfile -ErrorAction Stop | ForEach-Object { [pscustomobject]@{ N = "$($_.Name)"; On = [bool]$_.Enabled } } } catch { })
    $r.SecureBoot = try { [bool](Confirm-SecureBootUEFI -ErrorAction Stop) } catch { $null }   # null: legacy BIOS (CSM) or not readable
    try { $t = Get-CimInstance -Namespace root/cimv2/Security/MicrosoftTpm -ClassName Win32_Tpm -ErrorAction Stop; $r.Tpm = [bool]$t; if ($t) { $r.TpmVer = ("$($t.SpecVersion)" -split ',')[0].Trim(); $r.TpmOn = [bool]$t.IsEnabled_InitialValue } } catch { $r.Tpm = $false }
    try { $g = Get-CimInstance -Namespace root/Microsoft/Windows/DeviceGuard -ClassName Win32_DeviceGuard -ErrorAction Stop; $r.Hvci = @($g.SecurityServicesRunning) -contains 2 } catch { $r.Hvci = $null }
    $r.Uac = "$((Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -ErrorAction SilentlyContinue).EnableLUA)"
    $r.Excl = @(try { (Get-MpPreference -ErrorAction Stop).ExclusionPath | Where-Object { $_ } } catch { })
    ConvertTo-Json $r -Depth 3 -Compress
}
function Show-SecResult([string]$Out) {
    $ui.SecBusy.Visibility = 'Collapsed'; $ui.SecList.Children.Clear()
    $r = try { $Out | ConvertFrom-Json } catch { $null }
    if (-not $r) { $ui.TxtSecSum.Text = 'Could not check.'; return }
    $other = @($r.Av | Where-Object { $_ -and $_ -notmatch 'Defender' })
    if ($r.DefRt) { Add-HealthRow ($r.DefAge -le 7) 'Microsoft Defender is protecting this PC' $(if ($r.DefAge -le 7) { "Real-time protection on, virus definitions $($r.DefAge) day(s) old." } else { "Virus definitions are $($r.DefAge) days old: run Windows Update." }) $ui.SecList }
    elseif ($other) { Add-HealthRow $true "Protected by $($other -join ', ')" 'Another antivirus is in charge, so Defender steps aside. That is normal.' $ui.SecList }
    else { Add-HealthRow $false 'No real-time virus protection' 'Turn on real-time protection in Windows Security > Virus & threat protection.' $ui.SecList }
    $off = @($r.Fw | Where-Object { -not $_.On } | ForEach-Object N)
    Add-HealthRow (-not $off) 'Firewall' $(if ($off) { "Off for the $($off -join ', ') network type. Turn it on in Windows Security > Firewall." } else { 'On for every network type.' }) $ui.SecList
    Add-HealthRow ($r.SecureBoot -eq $true) "Secure Boot: $(if ($r.SecureBoot -eq $true) { 'on' } elseif ($r.SecureBoot -eq $false) { 'off' } else { 'not available' })" $(if ($r.SecureBoot -eq $true) { 'Good. Valorant, Battlefield 6 and Call of Duty require it.' } elseif ($r.SecureBoot -eq $false) { 'Valorant, Battlefield 6 and Call of Duty will not start without it. Turn on Secure Boot in your BIOS/UEFI (Boot or Security tab).' } else { 'The PC starts in legacy (CSM) mode. Games with kernel anti-cheat need UEFI mode with Secure Boot.' }) $ui.SecList
    $tpm2 = $r.Tpm -and "$($r.TpmVer)" -like '2*'
    Add-HealthRow $tpm2 "TPM: $(if ($r.Tpm) { "version $($r.TpmVer)" } else { 'not found' })" $(if ($tpm2) { 'Good. Windows 11 and Valorant need TPM 2.0.' } else { 'Turn on fTPM (AMD) or PTT (Intel) in your BIOS/UEFI. Windows 11 and Valorant need TPM 2.0.' }) $ui.SecList
    if ($null -ne $r.Hvci) { Add-HealthRow $true "Memory integrity: $(if ($r.Hvci) { 'on' } else { 'off' })" 'Your choice: on is safer, off can give a few % more FPS in some games. Windows Security > Device security > Core isolation.' $ui.SecList }
    Add-HealthRow ($r.Uac -ne '0') "User Account Control: $(if ($r.Uac -eq '0') { 'off' } else { 'on' })" $(if ($r.Uac -eq '0') { 'Any program can change your system without asking. Turn UAC back on.' } else { 'Programs must ask before changing your system.' }) $ui.SecList
    Update-HealthSum $ui.SecList $ui.TxtSecSum
    $script:MpExcl = @($r.Excl); Show-Exclusions
}
function Show-Security { $ui.SecBusy.Visibility = 'Visible'; $ui.TxtSecSum.Text = 'Checking...'; Invoke-Bg $SecWork $null { param($out) Show-SecResult $out } }
$ui.BtnSecCheck.Add_Click({ Show-Security })
function Get-GameRoots {   # store library folders that exist on this PC
    $r = @()
    $sp = (Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath
    if ($sp) {
        $libs = @($sp -replace '/', '\'); $vdf = Join-Path $libs[0] 'steamapps\libraryfolders.vdf'
        if (Test-Path $vdf) { $libs += [regex]::Matches((Get-Content $vdf -Raw), '"path"\s+"([^"]+)"') | ForEach-Object { $_.Groups[1].Value -replace '\\\\', '\' } }
        $r += $libs | ForEach-Object { Join-Path $_ 'steamapps\common' }
    }
    $r += "$env:ProgramFiles\Epic Games", "$env:SystemDrive\Riot Games", "${env:ProgramFiles(x86)}\Battle.net", "$env:ProgramFiles\EA Games", "${env:ProgramFiles(x86)}\Ubisoft\Ubisoft Game Launcher\games"
    @($r | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -Unique)
}
function Test-ExclusionPath([string]$P) {   # never a drive root or a system folder: that would hide real malware from Defender
    $full = try { [IO.Path]::GetFullPath($P).TrimEnd('\') } catch { return $false }
    if (-not (Test-Path -LiteralPath $full -PathType Container) -or $full.Length -le 3) { return $false }
    foreach ($bad in $env:windir, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:USERPROFILE, $env:APPDATA, $env:LOCALAPPDATA, $env:TEMP, (Split-Path $env:USERPROFILE)) {
        if ($bad -and $full -eq $bad.TrimEnd('\')) { return $false }
    }
    $full -notlike "$($env:windir.TrimEnd('\'))\*"
}
function Add-GameExclusion([string]$P) {
    if (-not (Test-ExclusionPath $P)) { Set-Status 'Pick a game or game library folder, not a drive or a Windows folder.' $true; return }
    if ((Show-Dialog 'Exclude this folder from Defender scans?' "$P`n`nDefender will no longer scan files in it. Only do this for folders from stores you trust." @('Exclude', 'Cancel') 'warn') -ne 'Exclude') { return }
    try { Add-MpPreference -ExclusionPath $P -ErrorAction Stop } catch { Set-Status "Defender refused: $($_.Exception.Message) (another antivirus, or Tamper Protection / a company policy)" $true; return }
    Set-AppSetting 'DefExcl' @(@($AppSettings.DefExcl) + $P | Where-Object { $_ } | Select-Object -Unique)
    $script:MpExcl = @($script:MpExcl) + $P; Show-Exclusions; Set-Status "Defender skips $P now."
}
function Show-Exclusions {
    $ui.ExclList.Children.Clear(); $ui.ExclSuggest.Children.Clear()
    $mine = @($AppSettings.DefExcl | Where-Object { $_ })
    foreach ($p in $mine) {
        $b = New-Object Windows.Controls.Button; $b.Content = 'Remove'; $b.Tag = $p; $b.Style = $Window.FindResource('Ghost'); $b.Margin = '0'
        $b.Add_Click({
            try { Remove-MpPreference -ExclusionPath $this.Tag -ErrorAction Stop } catch { }
            Set-AppSetting 'DefExcl' @($AppSettings.DefExcl | Where-Object { $_ -and $_ -ne $this.Tag }); $script:MpExcl = @($script:MpExcl | Where-Object { $_ -ne $this.Tag })
            Show-Exclusions; Set-Status "Defender scans $($this.Tag) again."
        })
        [void]$ui.ExclList.Children.Add((New-Card $p 'Excluded by Hype Tweaks' @() $b))
    }
    foreach ($p in (Get-GameRoots | Where-Object { $mine -notcontains $_ -and @($script:MpExcl) -notcontains $_ })) {
        $b = New-Object Windows.Controls.Button; $b.Content = "+ $p"; $b.Tag = $p; $b.Style = $Window.FindResource('Ghost'); $b.Margin = '0,0,8,8'; $b.Padding = '10,5'
        $b.Add_Click({ Add-GameExclusion $this.Tag }); [void]$ui.ExclSuggest.Children.Add($b)
    }
}
$ui.BtnExclAdd.Add_Click({
    Add-Type -AssemblyName System.Windows.Forms
    $d = New-Object System.Windows.Forms.FolderBrowserDialog; $d.Description = 'Pick a game folder or a game library folder'
    if ($d.ShowDialog() -eq 'OK') { Add-GameExclusion $d.SelectedPath }
})

# ---------------------------------------------------------------- graphics card page
$NvSmi = @("$env:windir\System32\nvidia-smi.exe", "$env:ProgramFiles\NVIDIA Corporation\NVSMI\nvidia-smi.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
$GpuWork = {
    param($smi)
    $q = 'name,driver_version,temperature.gpu,fan.speed,power.draw,power.limit,clocks.gr,clocks.max.gr,clocks.mem,clocks.max.mem,utilization.gpu,memory.used,memory.total,pstate,pcie.link.gen.current,pcie.link.gen.max,pcie.link.width.current,pcie.link.width.max'
    $psi = New-Object Diagnostics.ProcessStartInfo($smi, "--query-gpu=$q --format=csv,noheader,nounits")
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
    $p = [Diagnostics.Process]::Start($psi); $o = $p.StandardOutput.ReadToEnd(); $p.WaitForExit(); ($o -split "`n")[0].Trim()
}
$GpuTiles = [ordered]@{ Temp = 'TEMPERATURE'; Load = 'LOAD'; Power = 'POWER'; Core = 'CORE CLOCK'; Mem = 'MEMORY CLOCK'; Vram = 'VIDEO MEMORY'; Fan = 'FAN'; Pcie = 'PCIE LINK' }
$GpuT = @{}
foreach ($k in $GpuTiles.Keys) {
    $t = [HT.Theme]::Parse("<Border xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml' Margin='5,0,5,10' Padding='14,12' CornerRadius='12' Background='#151517' BorderBrush='#232327' BorderThickness='1'><StackPanel><TextBlock Text='$($GpuTiles[$k])' FontSize='11' FontWeight='SemiBold' Foreground='#7E7E86'/><TextBlock x:Name='V' Text='--' FontSize='20' FontWeight='Bold' Foreground='White' Margin='0,4,0,0'/><TextBlock x:Name='S' FontSize='11.5' Foreground='#77777F' TextTrimming='CharacterEllipsis'/></StackPanel></Border>")
    $GpuT[$k] = @($t.FindName('V'), $t.FindName('S')); [void]$ui.GpuGrid.Children.Add($t)
}
function Set-GpuTile($K, $V, $S) { $GpuT[$K][0].Text = "$V"; $GpuT[$K][1].Text = "$S" }
function Show-GpuResult([string]$Line) {
    $f = @($Line -split ',' | ForEach-Object { $_.Trim() })
    $n = { param($i) $x = 0.0; if ($i -lt $f.Count -and [double]::TryParse($f[$i], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$x)) { $x } else { $null } }
    if ($f.Count -ge 18) {
        $ui.TxtGpuName.Text = $f[0]; $ui.TxtGpuDrv.Text = "NVIDIA driver $($f[1])  ·  power state $($f[13]) (P0 = full speed, P8 = idle)"
        $u = { param($i, $fmt, $na = 'n/a') $x = & $n $i; if ($null -eq $x) { $na } else { $fmt -f $x } }   # nvidia-smi says [N/A] for what a card does not report
        Set-GpuTile Temp (& $u 2 '{0:N0}°C') $(if ((& $n 2) -ge 85) { 'hot: check the fans and dust' } elseif ($null -ne (& $n 2)) { 'fine' })
        Set-GpuTile Fan (& $u 3 '{0:N0}%') $(if ((& $n 3) -eq 0) { 'fans stop when cool (normal)' })
        Set-GpuTile Power (& $u 4 '{0:N0} W') (& $u 5 'limit {0:N0} W' '')
        Set-GpuTile Core (& $u 6 '{0:0} MHz') (& $u 7 'max {0:0} MHz' '')
        Set-GpuTile Mem (& $u 8 '{0:0} MHz') (& $u 9 'max {0:0} MHz' '')
        Set-GpuTile Load (& $u 10 '{0:N0}%') 'of the 3D engine'
        Set-GpuTile Vram $(if ($null -ne (& $n 11)) { '{0:N1} GB' -f ((& $n 11) / 1024) } else { 'n/a' }) $(if ($null -ne (& $n 12)) { 'of {0:N0} GB' -f ((& $n 12) / 1024) })
        $gc = & $n 14; $gm = & $n 15; $wc = & $n 16; $wm = & $n 17
        Set-GpuTile Pcie $(if ($null -ne $gc -and $null -ne $wc) { "Gen $gc x$wc" } else { 'n/a' }) $(if ($null -ne $gm -and $null -ne $wm) { "max Gen $gm x$wm" })
        $ui.TxtGpuNote.Text = if ($wc -and $wm -and $wc -lt $wm -and $wm -ge 8) { "The card runs at x$wc instead of x$($wm): check that it sits in the top full-length slot and is pushed in all the way." }
                              elseif ($gc -and $gm -and $gc -lt $gm) { 'PCIe drops to a lower generation when the card is idle to save power. Normal: it goes back up in games.' } else { '' }
    } else {
        $vc = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq "$GpuName" -or -not $GpuName } | Select-Object -First 1
        $ui.TxtGpuName.Text = "$GpuName"; $ui.TxtGpuDrv.Text = "Driver $($vc.DriverVersion)"
        Set-GpuTile Load $(if ($null -ne $Sensors.Gpu) { '{0:N0}%' -f $Sensors.Gpu } else { 'n/a' }) 'of the 3D engine'
        Set-GpuTile Vram $(if ($Sensors.Vram) { '{0:N1} GB' -f ($Sensors.Vram / 1GB) } else { 'n/a' }) $(if ($VramTotal) { 'of {0:N0} GB' -f ($VramTotal / 1GB) })
        Set-GpuTile Temp $(if ($Sensors.GpuTemp) { "$([int]$Sensors.GpuTemp)°C" } else { 'n/a' }) ''
        foreach ($k in 'Power', 'Core', 'Mem', 'Fan', 'Pcie') { Set-GpuTile $k 'n/a' '' }
        $ui.TxtGpuNote.Text = 'Clocks, power and fan speed can only be read on NVIDIA cards without extra software. On AMD, press Alt+R in Adrenalin and open Performance; on Intel, use Intel Graphics Software.'
    }
}
$GpuTimer = New-Object Windows.Threading.DispatcherTimer; $GpuTimer.Interval = [TimeSpan]::FromSeconds(2)
$GpuTimer.Add_Tick({
    if ($ui.PageGpu.Visibility -ne 'Visible') { $this.Stop(); return }
    if ($script:GpuBusy) { return }
    if (-not $NvSmi) { Show-GpuResult ''; return }
    $script:GpuBusy = $true; Invoke-Bg $GpuWork $NvSmi { param($out) $script:GpuBusy = $false; Show-GpuResult $out }
})
function Show-Gpu {
    if (-not $ui.GpuTools.Children.Count) {
        $links = [ordered]@{ 'MSI Afterburner (all brands)' = 'https://www.msi.com/Landing/afterburner/graphics-cards'; 'GPU-Z (detailed info)' = 'https://www.techpowerup.com/gpuz/' }
        if ("$GpuName" -match 'NVIDIA') { $links['NVIDIA App'] = 'https://www.nvidia.com/en-us/software/nvidia-app/' }
        if ("$GpuName" -match 'AMD|Radeon') { $links['AMD Software: Adrenalin'] = 'https://www.amd.com/en/products/software/adrenalin.html' }
        if ("$GpuName" -match 'Intel') { $links['Intel Graphics Software'] = 'https://www.intel.com/content/www/us/en/download/785597/intel-arc-iris-xe-graphics-windows.html' }
        $links['Display Driver Uninstaller (clean driver reinstall)'] = 'https://www.guru3d.com/download/display-driver-uninstaller-download/'
        foreach ($k in $links.Keys) { $b = New-Object Windows.Controls.Button; $b.Content = $k; $b.Tag = $links[$k]; $b.Style = $Window.FindResource('Ghost'); $b.Margin = '0,0,8,8'; $b.Add_Click({ Start-Process $this.Tag }); [void]$ui.GpuTools.Children.Add($b) }
    }
    $script:GpuBusy = $false; $GpuTimer.Start(); $GpuTimer.Interval = [TimeSpan]::FromSeconds(2)
    if ($NvSmi) { $script:GpuBusy = $true; Invoke-Bg $GpuWork $NvSmi { param($out) $script:GpuBusy = $false; Show-GpuResult $out } } else { Show-GpuResult '' }
}

# ---------------------------------------------------------------- game server ping (Amazon regions host Valorant, Fortnite and many more)
$GameRegions = [ordered]@{
    'US East (Virginia)' = 'us-east-1'; 'US East (Ohio)' = 'us-east-2'; 'US West (California)' = 'us-west-1'; 'US West (Oregon)' = 'us-west-2'; 'Canada (Montreal)' = 'ca-central-1'
    'Brazil (Sao Paulo)' = 'sa-east-1'; 'Europe (Ireland)' = 'eu-west-1'; 'Europe (London)' = 'eu-west-2'; 'Europe (Frankfurt)' = 'eu-central-1'; 'Europe (Stockholm)' = 'eu-north-1'
    'Middle East (Bahrain)' = 'me-south-1'; 'India (Mumbai)' = 'ap-south-1'; 'Asia (Tokyo)' = 'ap-northeast-1'; 'Asia (Seoul)' = 'ap-northeast-2'; 'Asia (Singapore)' = 'ap-southeast-1'; 'Australia (Sydney)' = 'ap-southeast-2'
}
$GamePingWork = {   # TCP connect time to the region's address = one round trip; best of 3
    param($regions)
    $res = foreach ($k in $regions.Keys) {
        $best = $null
        $ip = try { [Net.Dns]::GetHostAddresses("dynamodb.$($regions[$k]).amazonaws.com") | Sort-Object { [int]($_.AddressFamily -ne 'InterNetwork') } | Select-Object -First 1 } catch { $null }   # IPv4 first; the name-based connect can hang
        if ($ip) { foreach ($i in 1..3) {
            $c = New-Object Net.Sockets.TcpClient($ip.AddressFamily); $sw = [Diagnostics.Stopwatch]::StartNew()
            try { if ($c.ConnectAsync($ip, 443).Wait(1500)) { $ms = $sw.Elapsed.TotalMilliseconds; if ($null -eq $best -or $ms -lt $best) { $best = $ms } } } catch { } finally { $c.Close() }
        } }
        [pscustomobject]@{ Name = $k; Ms = $(if ($null -ne $best) { [int][math]::Round($best) } else { -1 }) }
    }
    ConvertTo-Json @($res) -Compress
}
function Show-GamePing([string]$Out) {
    $ui.BtnGamePing.IsEnabled = $true; $ui.GamePingList.Children.Clear()
    $list = @(try { ($Out | ConvertFrom-Json) | ForEach-Object { $_ } } catch { }) | Where-Object { $_ } | Sort-Object { if ($_.Ms -lt 0) { 99999 } else { $_.Ms } }
    if (-not $list) { $ui.TxtGamePing.Text = 'Could not reach any region. Check your connection.'; return }
    $ui.TxtGamePing.Text = "Closest: $($list[0].Name), $($list[0].Ms) ms. Pick that region (or the nearest one the game offers) in game."
    foreach ($r in $list) {
        $col = if ($r.Ms -lt 0) { '#5E5E66' } elseif ($r.Ms -le 50) { '#3DDC97' } elseif ($r.Ms -le 100) { '#FFB648' } else { '#FF7A8F' }
        $w = $(if ($r.Ms -lt 0) { 0 } else { [math]::Min(1.0, $r.Ms / 300.0) }).ToString('0.###', [Globalization.CultureInfo]::InvariantCulture)
        [void]$ui.GamePingList.Children.Add([HT.Theme]::Parse(@"
<Grid xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Margin='0,3'><Grid.ColumnDefinitions><ColumnDefinition Width='190'/><ColumnDefinition/><ColumnDefinition Width='80'/></Grid.ColumnDefinitions>
 <TextBlock Text='$($r.Name)' FontSize='12.5' VerticalAlignment='Center'/>
 <Grid Grid.Column='1' Height='6' VerticalAlignment='Center' Margin='0,0,12,0'><Border CornerRadius='3' Background='#232327'/><Border CornerRadius='3' Background='$col' RenderTransformOrigin='0,0.5'><Border.RenderTransform><ScaleTransform ScaleX='$w'/></Border.RenderTransform></Border></Grid>
 <TextBlock Grid.Column='2' Text='$(if ($r.Ms -lt 0) { 'no reply' } else { "$($r.Ms) ms" })' FontWeight='SemiBold' Foreground='$col' HorizontalAlignment='Right' VerticalAlignment='Center'/>
</Grid>
"@))
    }
}
$ui.BtnGamePing.Add_Click({ $ui.BtnGamePing.IsEnabled = $false; $ui.TxtGamePing.Text = 'Pinging 16 regions...'; Invoke-Bg $GamePingWork $GameRegions { param($out) Show-GamePing $out } })

# ---------------------------------------------------------------- game library
$LibWork = {
    param($known)
    $games = New-Object System.Collections.Generic.List[object]
    function Add-G($Name, $Dir, $Store, $Launch, $Img) { if ($Name -and $Dir -and (Test-Path -LiteralPath $Dir)) { $games.Add([pscustomobject]@{ Name = "$Name".Trim(); Dir = ("$Dir" -replace '/', '\').TrimEnd('\'); Store = $Store; Launch = $Launch; Img = $Img }) } }
    $sp = (Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath
    if ($sp) {
        $libs = @($sp -replace '/', '\'); $vdf = Join-Path $libs[0] 'steamapps\libraryfolders.vdf'
        if (Test-Path $vdf) { $libs += [regex]::Matches((Get-Content $vdf -Raw), '"path"\s+"([^"]+)"') | ForEach-Object { $_.Groups[1].Value -replace '\\\\', '\' } }
        foreach ($l in ($libs | Select-Object -Unique)) {
            foreach ($m in (Get-ChildItem (Join-Path $l 'steamapps') -Filter 'appmanifest_*.acf' -ErrorAction SilentlyContinue)) {
                $t = Get-Content $m.FullName -Raw
                $n = [regex]::Match($t, '"name"\s+"([^"]+)"').Groups[1].Value; $d = [regex]::Match($t, '"installdir"\s+"([^"]+)"').Groups[1].Value
                $id = $m.BaseName -replace '^appmanifest_'
                $lc = Join-Path ($sp -replace '/', '\') 'appcache\librarycache'   # cover art Steam already downloaded (old and new folder layouts)
                $img = @((Join-Path $lc "${id}_header.jpg"), (Join-Path $lc "$id\header.jpg")) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
                if (-not $img) { $img = (Get-ChildItem -LiteralPath (Join-Path $lc $id) -Filter 'header.jpg' -Recurse -Depth 1 -File -ErrorAction SilentlyContinue | Select-Object -First 1).FullName }
                if ($d -and $n -notmatch '^appid_\d+$|Redistributable|Steamworks|Proton|Steam Linux Runtime|SteamVR|Soundtrack|Dedicated Server|Wallpaper Engine|Steam Audio') { Add-G $n (Join-Path $l "steamapps\common\$d") 'Steam' "steam://rungameid/$id" $img }
            }
        }
    }
    foreach ($f in (Get-ChildItem "$env:ProgramData\Epic\EpicGamesLauncher\Data\Manifests" -Filter *.item -ErrorAction SilentlyContinue)) {
        try { $j = Get-Content $f.FullName -Raw | ConvertFrom-Json; if ($j.DisplayName -notmatch 'Unreal Engine|Launcher') { Add-G $j.DisplayName $j.InstallLocation 'Epic' $(if ($j.AppName -and $j.CatalogNamespace) { "com.epicgames.launcher://apps/$($j.CatalogNamespace)%3A$($j.CatalogItemId)%3A$($j.AppName)?action=launch&silent=true" }) } } catch { }
    }
    $rj = "$env:ProgramData\Riot Games\RiotClientInstalls.json"
    if (Test-Path $rj) { try { foreach ($p in (Get-Content $rj -Raw | ConvertFrom-Json).associated_client.PSObject.Properties.Name) { $d = ($p -replace '/', '\').TrimEnd('\'); Add-G (Split-Path ($d -replace '\\(live|PBE)$') -Leaf) $d 'Riot' } } catch { } }
    foreach ($k in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*') {
        foreach ($e in (Get-ItemProperty $k -ErrorAction SilentlyContinue)) {
            $st = switch -Regex ("$($e.Publisher)") { '^Blizzard' { 'Battle.net' } '^Electronic Arts' { 'EA' } '^Ubisoft' { 'Ubisoft' } '^Rockstar Games' { 'Rockstar' } default { $null } }
            if ($st -and $e.InstallLocation -and "$($e.DisplayName)" -notmatch 'Battle\.net|EA app|Origin|Ubisoft Connect|Launcher|Social Club|Uplay') { Add-G $e.DisplayName $e.InstallLocation $st }
        }
    }
    # the game's exe: a known one, else the biggest exe that is not a launcher, installer or crash reporter
    # shortcut: the biggest-exe guess can pick a tool for unusual games; add them to $BoostGames as they come up
    $skip = 'unins|crash|report|setup|install|redist|prereq|launcher|helper|anticheat|battleye|^be_|eac|cef|uploader|updater|service|benchmark|^vc_|directx|dotnet|physx|overlay|console|editor|server'
    $seen = @{}
    $out = foreach ($g in $games) {
        if ($seen.ContainsKey($g.Dir)) { continue }; $seen[$g.Dir] = 1
        $exe = $null
        foreach ($kn in $known.Keys) { if ($g.Name.IndexOf($kn, [StringComparison]::OrdinalIgnoreCase) -ge 0) { foreach ($x in $known[$kn]) { $hit = Get-ChildItem -LiteralPath $g.Dir -Filter $x -Recurse -Depth 5 -File -ErrorAction SilentlyContinue | Select-Object -First 1; if ($hit) { $exe = $hit.FullName; break } } } ; if ($exe) { break } }
        if (-not $exe) { $exe = (Get-ChildItem -LiteralPath $g.Dir -Filter *.exe -Recurse -Depth 4 -File -ErrorAction SilentlyContinue | Where-Object { $_.BaseName -notmatch $skip } | Sort-Object Length -Descending | Select-Object -First 1).FullName }
        [pscustomobject]@{ Name = $g.Name; Dir = $g.Dir; Store = $g.Store; Exe = $exe; Launch = $g.Launch; Img = $g.Img }
    }
    ConvertTo-Json @($out | Sort-Object Name) -Compress
}
$GpuPrefKey = 'HKCU:\Software\Microsoft\DirectX\UserGpuPreferences'
$LayersKey = 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers'
function Test-GpuPref([string]$Exe) { "$((Get-RegValue $GpuPrefKey $Exe).Value)" -match 'GpuPreference=2' }
function Set-GpuPref([string]$Exe, [bool]$On) { if ($On) { Set-RegValue $GpuPrefKey $Exe 'GpuPreference=2;' 'String' } else { Remove-ItemProperty -LiteralPath $GpuPrefKey -Name $Exe -ErrorAction SilentlyContinue } }
function Test-FsoOff([string]$Exe) { "$((Get-RegValue $LayersKey $Exe).Value)" -match 'DISABLEDXMAXIMIZEDWINDOWEDMODE' }
function Set-FsoOff([string]$Exe, [bool]$On) {   # keeps any other compatibility flags on the exe (run as admin, DPI...)
    $tok = @("$((Get-RegValue $LayersKey $Exe).Value)" -split '\s+' | Where-Object { $_ -and $_ -ne '~' -and $_ -ne 'DISABLEDXMAXIMIZEDWINDOWEDMODE' })
    if ($On) { $tok += 'DISABLEDXMAXIMIZEDWINDOWEDMODE' }
    if ($tok) { Set-RegValue $LayersKey $Exe ('~ ' + ($tok -join ' ')) 'String' } else { Remove-ItemProperty -LiteralPath $LayersKey -Name $Exe -ErrorAction SilentlyContinue }
}
function New-Pill([string]$Text, [bool]$On, $Tag, [scriptblock]$Click) {
    $b = New-Object Windows.Controls.Button; $b.Content = $Text; $b.Tag = $Tag; $b.Margin = '0,0,6,0'; $b.Padding = '10,5'; $b.FontSize = 12
    $b.Style = $Window.FindResource($(if ($On) { 'Btn' } else { 'Ghost' })); $b.Add_Click($Click); $b
}
function Start-Game($G) {
    if ($G.Exe -and -not $script:GameNow -and ((Test-GmFor $G.Name) -or (Get-StretchFor $G.Name))) { Start-GameSession $G.Name -Pending }
    # via Explorer so the game runs as you, not as administrator (launchers and anti-cheat expect that)
    if ($G.Launch -and (Test-Path -LiteralPath $G.Launch)) { Start-Process explorer.exe "`"$($G.Launch)`"" } elseif ($G.Launch) { Start-Process explorer.exe $G.Launch } elseif ($G.Exe) { Start-Process explorer.exe "`"$($G.Exe)`"" }
    else { Set-Status "Could not find how to start $($G.Name). Right-click it > Open folder and start it from there." $true; return }
    Set-Status "Starting $($G.Name)..."
}
function Get-Launchers {   # the store apps installed on this PC
    $pf86 = ${env:ProgramFiles(x86)}
    $riot = try { (Get-Content "$env:ProgramData\Riot Games\RiotClientInstalls.json" -Raw -ErrorAction Stop | ConvertFrom-Json).rc_default } catch { $null }
    $l = [ordered]@{ 'Steam' = (Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamExe
        'Epic Games' = @("$pf86\Epic Games\Launcher\Portal\Binaries\Win64\EpicGamesLauncher.exe", "$pf86\Epic Games\Launcher\Portal\Binaries\Win32\EpicGamesLauncher.exe")
        'Riot Client' = $riot; 'Battle.net' = "$pf86\Battle.net\Battle.net Launcher.exe"; 'EA app' = "$env:ProgramFiles\Electronic Arts\EA Desktop\EA Desktop\EALauncher.exe"
        'Ubisoft Connect' = "$pf86\Ubisoft\Ubisoft Game Launcher\UbisoftConnect.exe"; 'GOG Galaxy' = "$pf86\GOG Galaxy\GalaxyClient.exe"; 'Rockstar' = "$env:ProgramFiles\Rockstar Games\Launcher\Launcher.exe" }
    foreach ($k in $l.Keys) {
        $p = @($l[$k] | Where-Object { $_ } | ForEach-Object { "$_" -replace '/', '\' } | Where-Object { Test-Path -LiteralPath $_ }) | Select-Object -First 1
        if ($p) { [pscustomobject]@{ Name = $k; Path = $p } }
    }
    $xbox = try { Get-AppxPackage Microsoft.GamingApp -ErrorAction Stop } catch { $null }
    if ($xbox) { [pscustomobject]@{ Name = 'Xbox'; Path = 'shell:AppsFolder\Microsoft.GamingApp_8wekyb3d8bbwe!Microsoft.Xbox.App' } }
}
function Get-ExeIcon([string]$Path) {   # the program's own icon as a WPF image, or $null
    try {
        Add-Type -AssemblyName System.Drawing
        $i = [Drawing.Icon]::ExtractAssociatedIcon($Path)
        $src = [Windows.Interop.Imaging]::CreateBitmapSourceFromHIcon($i.Handle, [Windows.Int32Rect]::Empty, [Windows.Media.Imaging.BitmapSizeOptions]::FromEmptyOptions()); $i.Dispose(); $src
    } catch { $null }
}
function Show-Launchers {
    if ($null -eq $script:Launchers) { $script:Launchers = @(Get-Launchers) }
    $ui.LauncherRow.Children.Clear()
    foreach ($l in $script:Launchers) {
        $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'
        $ico = if ($l.Path -notlike 'shell:*') { Get-ExeIcon $l.Path }
        if ($ico) { $im = New-Object Windows.Controls.Image; $im.Source = $ico; $im.Width = 20; $im.Height = 20; $im.Margin = '0,0,9,0'; [void]$sp.Children.Add($im) }
        else { $g = New-Object Windows.Controls.TextBlock; $g.Text = [char]0xE7FC; $g.FontFamily = 'Segoe Fluent Icons, Segoe MDL2 Assets'; $g.FontSize = 16; $g.VerticalAlignment = 'Center'; $g.Margin = '0,0,9,0'; [void]$sp.Children.Add($g) }
        $t = New-Object Windows.Controls.TextBlock; $t.Text = $l.Name; $t.VerticalAlignment = 'Center'; [void]$sp.Children.Add($t)
        $b = New-Object Windows.Controls.Button; $b.Style = $Window.FindResource('Ghost'); $b.Content = $sp; $b.Tag = $l; $b.Margin = '4,0,4,8'; $b.Padding = '14,8'; $b.ToolTip = "Open $($l.Name)"
        $b.Add_Click({ if ($this.Tag.Path -like 'shell:*') { Start-Process explorer.exe $this.Tag.Path } else { Start-Process explorer.exe "`"$($this.Tag.Path)`"" }; Set-Status "Opening $($this.Tag.Name)..." })   # as you, not as admin
        [void]$ui.LauncherRow.Children.Add($b)
    }
    if (-not $script:Launchers) { $t = New-Object Windows.Controls.TextBlock; $t.Text = 'No game launchers found (Steam, Epic, Riot, Battle.net, EA, Ubisoft, GOG, Rockstar, Xbox).'; $t.Style = $Window.FindResource('Small'); $t.Margin = '4,0,0,8'; [void]$ui.LauncherRow.Children.Add($t) }
}
function Get-CustomGames {   # games added by hand: "Name|path to .exe, .lnk or .url"
    foreach ($x in @($AppSettings.CustomGames)) {
        if ("$x" -notmatch '^(.+)\|(.+)$') { continue }
        $name = $Matches[1]; $p = $Matches[2]; $exe = $p -match '(?i)\.exe$'   # read $Matches before the next -match replaces it
        [pscustomobject]@{ Name = $name; Dir = (Split-Path $p); Store = 'Added'; Exe = $(if ($exe) { $p }); Launch = $(if (-not $exe) { $p }); Img = $null; Custom = $true }
    }
}
$ui.BtnAddGame.Add_Click({
    $d = New-Object Microsoft.Win32.OpenFileDialog; $d.Title = 'Pick the game (its .exe or a shortcut)'; $d.Filter = 'Games and shortcuts (*.exe;*.lnk;*.url)|*.exe;*.lnk;*.url'; $d.DereferenceLinks = $false
    if (-not $d.ShowDialog($Window)) { return }
    $p = $d.FileName
    $def = try { $v = (Get-Item -LiteralPath $p).VersionInfo.ProductName; if ($p -match '(?i)\.exe$' -and "$v".Trim()) { "$v".Trim() } else { [IO.Path]::GetFileNameWithoutExtension($p) } } catch { [IO.Path]::GetFileNameWithoutExtension($p) }
    if ((Show-Dialog 'Add a game' 'What should it be called in the Game Hub?' @('Add', 'Cancel') 'question' $def) -ne 'Add') { return }
    $name = ("$DialogInput" -replace '[|\x00-\x1F]').Trim(); if ($name.Length -gt 60) { $name = $name.Substring(0, 60) }
    if (-not $name) { Set-Status 'Give the game a name.' $true; return }
    if (@(@($script:LibGames) + @(Get-CustomGames) | Where-Object { $_ -and $_.Name -eq $name })) { Set-Status "There is already a game called $name." $true; return }
    Set-AppSetting 'CustomGames' (@(@($AppSettings.CustomGames) | Where-Object { $_ }) + "$name|$p")
    $script:GameExes = Get-GameExeMap; Show-Lib; Set-Status "$name added to the Game Hub."
})
$TileSizes = [ordered]@{ Small = 180, 84; Medium = 232, 108; Large = 300, 140 }
function New-GameTile($G) {
    $pt = $Play[$G.Name]; $st = Get-StretchFor $G.Name
    $news = Get-GameNews $G; $fresh = $null
    if ($news) { $days = [int]((Get-Date).ToUniversalTime() - [DateTimeOffset]::FromUnixTimeSeconds($news.Date).UtcDateTime).TotalDays; if ($days -le 7) { $fresh = if ($days -le 0) { 'TODAY' } else { "$($days)D AGO" } } }
    $ts = $TileSizes[$(if ($TileSizes.Contains("$($AppSettings.TileSize)")) { "$($AppSettings.TileSize)" } else { 'Medium' })]
    $sub = (@($(if ($pt) { "$(Format-Play $pt.Sec)  ·  $(Format-Ago $pt.Last)" } elseif ($G.Launch -or $G.Exe) { 'Ready to play' } else { 'Start file not found' }), $(if ($st) { "$($st[0])x$($st[1])" })) | Where-Object { $_ }) -join '  ·  '
    $init = -join @(("$($G.Name)" -split '[^\p{L}\p{N}]+' | Where-Object { $_ } | Select-Object -First 2) | ForEach-Object { $_.Substring(0, 1).ToUpper() })
    $x = @"
<Border xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml' Width='$($ts[0])' Margin='6' CornerRadius='14' BorderThickness='1' Background='#0C0C0E' Cursor='Hand'>
 <Border.Style><Style TargetType='Border'><Setter Property='BorderBrush' Value='#1F1F23'/><Style.Triggers><Trigger Property='IsMouseOver' Value='True'><Setter Property='BorderBrush' Value='#FF2E4A'/></Trigger></Style.Triggers></Style></Border.Style>
 <Grid><Grid.RowDefinitions><RowDefinition Height='$($ts[1])'/><RowDefinition Height='Auto'/></Grid.RowDefinitions>
  <Border CornerRadius='13,13,0,0'><Border.Background><LinearGradientBrush StartPoint='0,0' EndPoint='1,1'><GradientStop Color='#3A0D14' Offset='0'/><GradientStop Color='#0A0A0B' Offset='1'/></LinearGradientBrush></Border.Background>
   <TextBlock Text='$(ConvertTo-XmlText $init)' FontSize='40' FontWeight='Black' Foreground='#30FFFFFF' HorizontalAlignment='Center' VerticalAlignment='Center'/></Border>
  <Border x:Name='Art' CornerRadius='13,13,0,0'/>
  <Border CornerRadius='13,13,0,0'><Border.Background><LinearGradientBrush StartPoint='0,0' EndPoint='0,1'><GradientStop Color='#00000000' Offset='0.45'/><GradientStop Color='#E60C0C0E' Offset='1'/></LinearGradientBrush></Border.Background></Border>
  <Border HorizontalAlignment='Left' VerticalAlignment='Top' Margin='8' Background='#CC000000' CornerRadius='6' Padding='7,2'><TextBlock Text='$(ConvertTo-XmlText $G.Store)' FontSize='10.5' FontWeight='SemiBold' Foreground='#D6D6DC'/></Border>
  $(if ($fresh) { "<Border HorizontalAlignment='Right' VerticalAlignment='Top' Margin='8' Background='#FF2E4A' CornerRadius='6' Padding='7,2' ToolTip='$(ConvertTo-XmlText $news.Title)'><TextBlock Text='UPDATED $(ConvertTo-XmlText $fresh)' FontSize='10' FontWeight='Bold' Foreground='White'/></Border>" })
  <Grid Grid.Row='1' Margin='12,6,10,12'><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width='Auto'/></Grid.ColumnDefinitions>
   <StackPanel VerticalAlignment='Center' Margin='0,0,8,0'><TextBlock Text='$(ConvertTo-XmlText $G.Name)' FontWeight='SemiBold' Foreground='#F2F4F8' TextTrimming='CharacterEllipsis' ToolTip='$(ConvertTo-XmlText $G.Name)'/>
    <TextBlock Text='$(ConvertTo-XmlText $sub)' FontSize='11' Foreground='#7E7E86' TextTrimming='CharacterEllipsis'/></StackPanel>
   <ContentControl x:Name='Slot' Grid.Column='1' Focusable='False'/></Grid>
 </Grid></Border>
"@
    $t = [HT.Theme]::Parse($x); $t.Tag = $G
    if ($G.Img -and (Test-Path -LiteralPath $G.Img)) {
        try {
            $bi = New-Object Windows.Media.Imaging.BitmapImage; $bi.BeginInit(); $bi.UriSource = [uri]$G.Img; $bi.DecodePixelWidth = 464; $bi.CacheOption = 'OnLoad'; $bi.EndInit()
            $t.FindName('Art').Background = New-Object Windows.Media.ImageBrush -Property @{ ImageSource = $bi; Stretch = 'UniformToFill' }
        } catch { }   # a broken cover just leaves the initials
    }
    if ($G.Launch -or $G.Exe) { $play = New-Pill 'Play' $true $G { Start-Game $this.Tag }; $play.Margin = '0'; $play.Padding = '14,6'; $t.FindName('Slot').Content = $play }
    $t.Add_MouseLeftButtonDown({ if ($_.ClickCount -eq 2) { Start-Game $this.Tag } })
    $m = [ordered]@{ 'Play' = { Start-Game $this.Tag }; 'Open install folder' = { Start-Process explorer.exe "`"$($this.Tag.Dir)`"" } }
    if ($news) { $m["News: $(if ($news.Title.Length -gt 50) { $news.Title.Substring(0, 50) + '...' } else { $news.Title })"] = { Start-Process explorer.exe (Get-GameNews $this.Tag).Url } }
    if (Get-SteamId $G) { $m['Verify game files (Steam)'] = { Start-Process explorer.exe "steam://validate/$(Get-SteamId $this.Tag)"; Set-Status "Steam is checking $($this.Tag.Name)'s files and re-downloads any that are broken." } }
    $gmNow = "$(Get-GameOpt 'GmGames' $G.Name)"
    $m["Game Mode for this game: $(switch ($gmNow) { 'on' { 'always' } 'off' { 'never' } default { 'follow the main switch' } })"] = {
        $g = $this.Tag; $nx = switch ("$(Get-GameOpt 'GmGames' $g.Name)") { 'on' { 'off' } 'off' { '' } default { 'on' } }
        Set-GameOpt 'GmGames' $g.Name $nx; Set-Status "$($g.Name): Game Mode $(switch ($nx) { 'on' { 'always on' } 'off' { 'always off' } default { 'follows the main switch' } })."; Show-Lib }
    $m['Apps to close for this game...'] = {
        $g = $this.Tag
        if ((Show-Dialog "Apps to close: $($g.Name)" 'App names separated by commas, as in Task Manager (e.g. Discord, Spotify). Leave empty to use the main list.' @('Save', 'Cancel') 'question' "$(Get-GameOpt 'GmCloseFor' $g.Name)") -ne 'Save') { return }
        Set-GameOpt 'GmCloseFor' $g.Name (("$DialogInput" -replace '[|\x00-\x1F]').Trim()); Set-Status "$($g.Name): apps to close saved." }
    if ($G.Exe) {
        $m['-1'] = $null
        $m['High CPU priority on / off'] = { $g = $this.Tag; $l = Split-Path $g.Exe -Leaf
            try { if (@(Get-Boosted | Where-Object { $_.Exe -eq $l })) { Remove-Item "$Ifeo\$l\PerfOptions" -Recurse -Force -ErrorAction SilentlyContinue; Set-Status "Boost removed from $($g.Name)." } else { Add-Boost $l 3; Set-Status "$($g.Name) starts with High CPU priority from now on." } } catch { Set-Status $_.Exception.Message $true }
            Show-Lib }
        $m["Stretched res when playing: $(if ($st) { 'off' } else { 'on' })"] = { $g = $this.Tag
            if (Get-StretchFor $g.Name) { Set-StretchFor $g.Name $null; Set-Status "$($g.Name) plays at your normal resolution again." }
            else { $r = $(if ($script:StretchPick) { $script:StretchPick } else { @(1440, 1080) }); Set-StretchFor $g.Name $r; Set-Status "$($g.Name) switches to $($r[0]) x $($r[1]) stretched while it runs, and back when it closes. Change the size on the Stretched Res page." }
            Show-Lib }
        $m['Fast graphics card on / off'] = { Set-GpuPref $this.Tag.Exe (-not (Test-GpuPref $this.Tag.Exe)); Set-Status "$($this.Tag.Name): graphics preference saved. Restart the game."; Show-Lib }
    }
    $m['-2'] = $null; $m['Copy install path'] = { Set-Clipboard $this.Tag.Dir; Set-Status 'Copied.' }
    if ($G.Custom) { $m['Remove from Game Hub'] = { $n = $this.Tag.Name; Set-AppSetting 'CustomGames' @(@($AppSettings.CustomGames) | Where-Object { "$_" -match '^(.+)\|' -and $Matches[1] -ne $n }); $script:GameExes = Get-GameExeMap; Show-Lib; Set-Status "$n removed from the Game Hub." } }
    $t.ContextMenu = New-Menu $G $m
    $t
}
function Update-LibFilter {
    $q = $ui.TxtLibFind.Text.Trim(); $ui.TxtLibFindHint.Visibility = if ($ui.TxtLibFind.Text) { 'Collapsed' } else { 'Visible' }
    foreach ($c in $ui.LibHub.Children) { $c.Visibility = if (-not $q -or "$($c.Tag.Name)" -like "*$q*") { 'Visible' } else { 'Collapsed' } }
}
$ui.TxtLibFind.Add_TextChanged({ Update-LibFilter })
function Show-Lib {
    $ui.LibList.Children.Clear(); $ui.LibHub.Children.Clear(); Show-Launchers
    $list = @(@($script:LibGames) + @(Get-CustomGames) | Where-Object { $_ })
    $ui.TxtLib.Text = if ($list.Count) { "$($list.Count) game(s) found. Red buttons are on. Boost = higher CPU priority; GPU = always the fast graphics card; FSO off = classic fullscreen (try it if a game stutters or has input lag in fullscreen)." } else { 'No games found from Steam, Epic, Riot, Battle.net, EA or Ubisoft.' }
    $boosted = @{}; foreach ($b in @(Get-Boosted)) { $boosted[$b.Exe.ToLower()] = 1 }
    foreach ($g in @($list | Sort-Object { if ($Play[$_.Name]) { [datetime]$Play[$_.Name].Last } else { [datetime]::MinValue } } -Descending)) { [void]$ui.LibHub.Children.Add((New-GameTile $g)) }
    foreach ($g in $list) {
        $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'
        if ($g.Exe) {
            $leaf = Split-Path $g.Exe -Leaf
            [void]$sp.Children.Add((New-Pill 'Boost' $boosted.ContainsKey($leaf.ToLower()) $g {
                $l = Split-Path $this.Tag.Exe -Leaf
                try { if ($this.Style -eq $Window.FindResource('Btn')) { Remove-Item "$Ifeo\$l\PerfOptions" -Recurse -Force -ErrorAction SilentlyContinue; Set-Status "Boost removed from $($this.Tag.Name)." } else { Add-Boost $l 3; Set-Status "$($this.Tag.Name) starts with High CPU priority from now on." } } catch { Set-Status $_.Exception.Message $true }
                Show-Lib }))
            [void]$sp.Children.Add((New-Pill 'GPU: high performance' (Test-GpuPref $g.Exe) $g { Set-GpuPref $this.Tag.Exe (-not (Test-GpuPref $this.Tag.Exe)); Set-Status "$($this.Tag.Name): graphics preference saved. Restart the game."; Show-Lib }))
            [void]$sp.Children.Add((New-Pill 'FSO off' (Test-FsoOff $g.Exe) $g { Set-FsoOff $this.Tag.Exe (-not (Test-FsoOff $this.Tag.Exe)); Set-Status "$($this.Tag.Name): fullscreen setting saved. Restart the game."; Show-Lib }))
        }
        [void]$sp.Children.Add((New-Pill 'Folder' $false $g { Start-Process explorer.exe "`"$($this.Tag.Dir)`"" }))
        [void]$ui.LibList.Children.Add((New-Card $g.Name "$(if ($g.Exe) { Split-Path $g.Exe -Leaf } else { 'game file not found' })  ·  $($g.Dir)" @($g.Store) $sp))
    }
    Show-Gotd; Update-LibFilter
    Show-GameCfgs
}
function Start-LibScan {
    $ui.LibBusy.Visibility = 'Visible'; $ui.BtnLibScan.IsEnabled = $false; $ui.TxtLib.Text = 'Looking for installed games...'
    Invoke-Bg $LibWork $BoostGames { param($out)
        $ui.LibBusy.Visibility = 'Collapsed'; $ui.BtnLibScan.IsEnabled = $true
        $script:LibGames = @(try { ($out | ConvertFrom-Json) | ForEach-Object { $_ } } catch { }) | Where-Object { $_ }
        $script:GameExes = Get-GameExeMap
        Show-Lib; if (-not $SelfTest -and -not $ScreenshotDir -and $null -eq $script:News) { $script:News = @{}; Start-NewsScan } }
}
$ui.BtnLibScan.Add_Click({ Start-LibScan })

# ---------------------------------------------------------------- game watcher: auto game mode, stretched res per game, playtime
$PlayFile = Join-Path $DataDir 'playtime.json'
$Play = @{}; if (Test-Path $PlayFile) { try { (Get-Content $PlayFile -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $Play[$_.Name] = $_.Value } } catch { } }
function Add-Playtime([string]$Name, [double]$Sec) {
    $o = $Play[$Name]; $Play[$Name] = [pscustomobject]@{ Sec = [double]$(if ($o) { $o.Sec } else { 0 }) + $Sec; Last = (Get-Date).ToString('o') }
    try { New-Item $DataDir -ItemType Directory -Force | Out-Null; $Play | ConvertTo-Json -Depth 3 | Set-Content $PlayFile } catch { }
}
function Format-Play([double]$Sec) { if ($Sec -ge 3600) { '{0:0.#} h' -f ($Sec / 3600) } else { '{0} min' -f [int][math]::Max(1, $Sec / 60) } }
function Format-Ago([string]$Iso) {
    $d = [int]((Get-Date).Date - ([datetime]$Iso).Date).TotalDays
    if ($d -le 0) { 'today' } elseif ($d -eq 1) { 'yesterday' } else { "$d days ago" }
}
function Get-GameExeMap {   # lower-case exe name -> game name; library names win over the built-in list
    $m = @{}
    foreach ($k in $BoostGames.Keys) { foreach ($e in $BoostGames[$k]) { $m[$e.ToLower()] = $k } }
    foreach ($g in @(@($script:LibGames) + @(Get-CustomGames))) { if ($g.Exe) { $m[(Split-Path $g.Exe -Leaf).ToLower()] = $g.Name } }
    $m
}
$GameExes = Get-GameExeMap
function Get-StretchFor([string]$Name) { foreach ($x in @($AppSettings.StretchGames)) { if ("$x" -match '^(.+)\|(\d+)x(\d+)$' -and $Matches[1] -eq $Name) { return @([int]$Matches[2], [int]$Matches[3]) } } }
function Set-StretchFor([string]$Name, $Res) {
    $l = @(@($AppSettings.StretchGames) | Where-Object { "$_" -match '^(.+)\|' -and $Matches[1] -ne $Name })
    if ($Res) { $l += "$Name|$($Res[0])x$($Res[1])" }
    Set-AppSetting 'StretchGames' $l
}
$GmNever = 'explorer', 'csrss', 'winlogon', 'wininit', 'services', 'lsass', 'svchost', 'smss', 'dwm', 'system', 'registry', 'fontdrvhost', 'sihost', 'ctfmon'   # closing these would crash Windows
function Start-GameSession([string]$Name, [switch]$Pending) {
    $s = @{ Name = $Name; Start = Get-Date; Saved = Get-Date; MaxCpu = 0.0; MaxGpu = 0.0; Pending = [bool]$Pending; Tick = 0; Pings = New-Object System.Collections.Generic.List[int]; Lost = 0; Gm = Test-GmFor $Name }
    $script:GameNow = $s
    Set-SpDuck $true
    if ($s.Gm) {
        if ($AppSettings.GmPower) {
            $cur = [regex]::Match((powercfg /getactivescheme | Out-String), '[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}').Value
            if ($cur) { $s.Plan = $cur; [void](powercfg /setactive SCHEME_MIN) }
        }
        if ($AppSettings.GmUpd) {
            $s.Svc = @(Get-Service wuauserv, BITS, DoSvc -ErrorAction SilentlyContinue | Where-Object Status -eq 'Running' | ForEach-Object Name)
            if ($s.Svc) { Invoke-Bg { param($n) Stop-Service $n -Force -ErrorAction SilentlyContinue } $s.Svc { } }   # can take seconds: off the UI thread
        }
        $close = Get-GameOpt 'GmCloseFor' $Name; if (-not $close -and $AppSettings.GmClose) { $close = "$($AppSettings.GmCloseList)" }
        if ($close) {
            foreach ($n in ($close -split '[,;]')) {
                $n = $n.Trim() -replace '(?i)\.exe$'
                if ($n -and $n -notmatch '[*?\[\]]' -and $n -notin $GmNever -and $n -ne [Diagnostics.Process]::GetCurrentProcess().ProcessName) { Stop-Process -Name $n -Force -ErrorAction SilentlyContinue }   # no wildcards: Stop-Process -Name '*' would end everything
            }
        }
    }
    $st = Get-StretchFor $Name
    if ($st) {
        $modes = Get-StretchModes; $k = "$($st[0])x$($st[1])"
        if (-not $modes.ContainsKey($k)) { Set-Status "$Name is set to play stretched at $($st[0]) x $($st[1]), but your screen does not list that resolution. See the Stretched Res page." $true }
        else {
            if ([HT.Native]::CurrentFixed() -ne 1 -and -not $AppSettings.NativeMode) { $c = [HT.Native]::CurrentMode(); Set-AppSetting 'NativeMode' "$($c[0])x$($c[1])@$($c[2])" }
            if ((Set-StretchMode @($st[0], $st[1], $modes[$k]) (Get-StretchFit) 0) -eq 0) { $s.Stretched = $true }   # not saved: a crash or restart brings the normal resolution back
        }
    }
    Set-Status "$Name started$(if ($s.Gm) { ': Game Mode on' })$(if ($s.Stretched) { ", stretched to $($st[0]) x $($st[1])" })."
}
function Format-SessionPing($Pings, [int]$Lost) {   # ", ping 32 ms avg, 3 spikes, 0.4% lost"
    if ($Pings.Count -lt 5) { return '' }
    $avg = ($Pings | Measure-Object -Average).Average; $spikes = @($Pings | Where-Object { $_ -gt $avg * 2 + 20 }).Count
    ", ping $([int]$avg) ms avg$(if ($spikes) { ", $spikes spike(s)" })$(if ($Lost) { ', {0:0.#}% lost' -f (100 * $Lost / ($Pings.Count + $Lost)) })"
}
function Stop-GameSession {
    $s = $script:GameNow; if (-not $s) { return }; $script:GameNow = $null
    Set-SpDuck $false
    Add-Playtime $s.Name ((Get-Date) - $s.Saved).TotalSeconds
    if ($s.Plan) { [void](powercfg /setactive $s.Plan) }
    if ($s.Svc) { Invoke-Bg { param($n) Start-Service $n -ErrorAction SilentlyContinue } $s.Svc { } }
    if ($s.Stretched) { [void](Set-StretchMode (Get-NativeMode) 0 0) }
    if ($s.Pending) { Set-Status "$($s.Name) did not start."; return }
    $secs = ((Get-Date) - $s.Start).TotalSeconds
    $msg = "$($s.Name): played $(Format-Play $secs)$(if ($s.MaxCpu -gt 0) { ", CPU up to $([int]$s.MaxCpu)°C" })$(if ($s.MaxGpu -gt 0) { ", GPU up to $([int]$s.MaxGpu)°C" })$(Format-SessionPing $s.Pings $s.Lost)."
    Set-Status "$msg$(if ($s.Gm) { ' Game Mode off, settings put back.' })"
    if ($AppSettings.GmSum -ne $false -and $script:Tray -and $secs -ge 120) { $script:Tray.ShowBalloonTip(8000, 'Game session', $msg, [System.Windows.Forms.ToolTipIcon]::Info) }
    if ($ui.PageLib.Visibility -eq 'Visible') { Show-Lib }
}
$GameTimer = New-Object Windows.Threading.DispatcherTimer; $GameTimer.Interval = [TimeSpan]::FromSeconds(3)
$GameTimer.Add_Tick({
    $running = $null
    foreach ($p in [Diagnostics.Process]::GetProcesses()) { $n = "$($p.ProcessName).exe".ToLower(); if ($GameExes.ContainsKey($n)) { $running = $GameExes[$n]; break } }
    $s = $script:GameNow
    if ($s -and $s.Pending) {   # started from the hub: wait up to 2 minutes for the launcher to start the game
        if ($running -eq $s.Name) { $s.Pending = $false; $s.Start = Get-Date; $s.Saved = Get-Date } elseif (((Get-Date) - $s.Start).TotalMinutes -lt 2) { return } else { Stop-GameSession; return }
    }
    if ($running -and -not $s) { Start-GameSession $running }
    elseif ($s -and $running -ne $s.Name) { Stop-GameSession; if ($running) { Start-GameSession $running } }
    elseif ($s) {
        $s.MaxCpu = [math]::Max($s.MaxCpu, [double]"0$($Sensors.CpuTemp)"); $s.MaxGpu = [math]::Max($s.MaxGpu, [double]"0$($Sensors.GpuTemp)")
        if ((++$s.Tick % 20) -eq 0) { Add-Playtime $s.Name ((Get-Date) - $s.Saved).TotalSeconds; $s.Saved = Get-Date }   # once a minute, so a crash loses little
    }
})
$Window.Add_Closed({ $GameTimer.Stop(); Stop-GameSession })
# game mode settings
foreach ($k in 'GmPower', 'GmUpd', 'GmSum') { if ($null -eq $AppSettings[$k]) { $AppSettings[$k] = $true } }
$ui.SwGm.IsChecked = [bool]$AppSettings.GmOn; $ui.CbGmPower.IsChecked = [bool]$AppSettings.GmPower; $ui.CbGmUpd.IsChecked = [bool]$AppSettings.GmUpd
$ui.CbGmClose.IsChecked = [bool]$AppSettings.GmClose; $ui.CbGmSum.IsChecked = [bool]$AppSettings.GmSum; $ui.TxtGmClose.Text = "$($AppSettings.GmCloseList)"
$ui.SwGm.Add_Click({ Set-AppSetting 'GmOn' ([bool]$ui.SwGm.IsChecked); Set-Status $(if ($ui.SwGm.IsChecked) { 'Auto Game Mode on: it starts with your next game.' } else { 'Auto Game Mode off.' }) })
foreach ($n in 'CbGmPower', 'CbGmUpd', 'CbGmClose', 'CbGmSum') { $ui[$n].Add_Click({ Set-AppSetting ($this.Name -replace '^Cb') ([bool]$this.IsChecked) }) }
$ui.TxtGmClose.Add_LostFocus({ Set-AppSetting 'GmCloseList' $ui.TxtGmClose.Text.Trim() })

# game settings files. Only keys that already exist in the file are changed, so a wrong guess can never add junk.
$Docs = [Environment]::GetFolderPath('MyDocuments')
$GameCfgs = @(
    @{ Name = 'Fortnite'; Proc = 'FortniteClient-Win64-Shipping'; Fmt = 'ini'; What = 'V-Sync, motion blur and dynamic resolution off'
       Files = { "$env:LOCALAPPDATA\FortniteGame\Saved\Config\WindowsClient\GameUserSettings.ini" }; Set = [ordered]@{ bUseVSync = 'False'; bMotionBlur = 'False'; bUseDynamicResolution = 'False' } }
    @{ Name = 'Valorant'; Proc = 'VALORANT-Win64-Shipping'; Fmt = 'ini'; What = 'V-Sync and dynamic resolution off, for every Riot account on this PC'
       Files = { Get-ChildItem "$env:LOCALAPPDATA\VALORANT\Saved\Config\*\Windows\GameUserSettings.ini" -ErrorAction SilentlyContinue | ForEach-Object FullName }; Set = [ordered]@{ bUseVSync = 'False'; bUseDynamicResolution = 'False' } }
    @{ Name = 'Apex Legends'; Proc = 'r5apex', 'r5apex_dx12'; Fmt = 'quoted'; What = 'V-Sync, volumetric lighting, ambient occlusion and soft particles off'
       Files = { "$env:USERPROFILE\Saved Games\Respawn\Apex\local\videoconfig.txt" }; Set = [ordered]@{ 'setting.mat_vsync_mode' = '0'; 'setting.volumetric_lighting' = '0'; 'setting.ssao_enabled' = '0'; 'setting.mat_depthfeather_enable' = '0' } }
    @{ Name = 'Counter-Strike 2'; Proc = 'cs2'; Fmt = 'quoted'; What = 'V-Sync off, NVIDIA Reflex on'
       Files = { $sp = (Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath; if ($sp) { Get-ChildItem (Join-Path ($sp -replace '/', '\') 'userdata\*\730\local\cfg\cs2_video.txt') -ErrorAction SilentlyContinue | ForEach-Object FullName } }
       Set = [ordered]@{ 'setting.mat_vsync' = '0'; 'setting.r_low_latency' = '1' } }
    @{ Name = 'Rocket League'; Proc = 'RocketLeague'; Fmt = 'ini'; What = 'V-Sync, motion blur, depth of field, bloom and lens flares off'
       Files = { "$Docs\My Games\Rocket League\TAGame\Config\TASystemSettings.ini" }; Set = [ordered]@{ UseVsync = 'False'; MotionBlur = 'False'; DepthOfField = 'False'; Bloom = 'False'; LensFlares = 'False' } }
    @{ Name = 'Overwatch 2'; Proc = 'Overwatch'; Fmt = 'ow'; What = 'V-Sync and triple buffering off'
       Files = { "$Docs\Overwatch\Settings\Settings_v0.ini" }; Set = [ordered]@{ VerticalSyncEnabled = '0'; TripleBufferingEnabled = '0' } }
    @{ Name = 'Minecraft (Java)'; Proc = 'javaw'; Fmt = 'colon'; What = 'V-Sync off'
       Files = { "$env:APPDATA\.minecraft\options.txt" }; Set = [ordered]@{ enableVsync = 'false' } }
)
function Get-CfgFiles($C) { @(& $C.Files | Where-Object { $_ -and (Test-Path -LiteralPath $_) }) }
function Set-CfgText([string]$Text, $C) {   # returns @(new text, number of keys changed)
    $n = 0
    foreach ($k in $C.Set.Keys) {
        $v = $C.Set[$k]; $ek = [regex]::Escape($k)
        $rx = switch ($C.Fmt) { 'ini' { "(?m)^([ \t]*$ek[ \t]*=[ \t]*)[^\r\n]*" } 'quoted' { "(?m)^([ \t]*`"$ek`"[ \t]+`")[^`"\r\n]*(`")" } 'ow' { "(?m)^([ \t]*$ek[ \t]*=[ \t]*`")[^`"\r\n]*(`")" } 'colon' { "(?m)^(${ek}:)[^\r\n]*" } }
        $rep = if ($C.Fmt -in 'quoted', 'ow') { '${1}' + $v + '${2}' } else { '${1}' + $v }
        $new = [regex]::Replace($Text, $rx, $rep)
        if ([regex]::IsMatch($Text, $rx)) { if ($new -cne $Text) { $n++ }; $Text = $new }   # -cne: True to true is a change too
    }
    @($Text, $n)
}
function Read-TextKeep([string]$Path) {   # text plus the exact encoding (BOM or not), so the game reads the file back unchanged
    $b = [IO.File]::ReadAllBytes($Path)
    $enc = if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { New-Object Text.UTF8Encoding($true) }
           elseif ($b.Length -ge 2 -and $b[0] -eq 0xFF -and $b[1] -eq 0xFE) { New-Object Text.UnicodeEncoding($false, $true) }
           elseif ($b.Length -ge 2 -and $b[0] -eq 0xFE -and $b[1] -eq 0xFF) { New-Object Text.UnicodeEncoding($true, $true) }
           else { New-Object Text.UTF8Encoding($false) }
    $pre = $enc.GetPreamble().Length
    @($enc.GetString($b, $pre, $b.Length - $pre), $enc)
}
function Invoke-GameCfg($C) {
    if (@(Get-Process -Name $C.Proc -ErrorAction SilentlyContinue).Count) { throw "Close $($C.Name) first: it saves its own settings over these when it exits." }
    $files = Get-CfgFiles $C; if (-not $files) { throw "No settings file found. Start $($C.Name) once and change any setting." }
    $tot = 0
    foreach ($f in $files) {
        $t = Read-TextKeep $f; $r = Set-CfgText $t[0] $C
        if (-not $r[1]) { continue }
        if (-not (Test-Path -LiteralPath "$f.hypebak")) { Copy-Item -LiteralPath $f "$f.hypebak" -Force }
        $item = Get-Item -LiteralPath $f; $ro = $item.IsReadOnly; if ($ro) { $item.IsReadOnly = $false }
        [IO.File]::WriteAllText($f, $r[0], $t[1])
        if ($ro) { (Get-Item -LiteralPath $f).IsReadOnly = $true }
        $tot += $r[1]
    }
    $tot
}
function Undo-GameCfg($C) {
    if (@(Get-Process -Name $C.Proc -ErrorAction SilentlyContinue).Count) { throw "Close $($C.Name) first." }
    $n = 0
    foreach ($f in (Get-CfgFiles $C)) {
        if (Test-Path -LiteralPath "$f.hypebak") {
            $item = Get-Item -LiteralPath $f; if ($item.IsReadOnly) { $item.IsReadOnly = $false }
            Copy-Item -LiteralPath "$f.hypebak" $f -Force; Remove-Item -LiteralPath "$f.hypebak" -Force; $n++
        }
    }
    $n
}
function Show-GameCfgs {
    $ui.GameCfgList.Children.Clear()
    $found = 0
    foreach ($c in $GameCfgs) {
        $files = Get-CfgFiles $c; if (-not $files) { continue }
        $found++; $done = @($files | Where-Object { Test-Path -LiteralPath "$_.hypebak" }).Count
        $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'
        [void]$sp.Children.Add((New-Pill $(if ($done) { 'Apply again' } else { 'Apply' }) (-not $done) $c {
            try { $n = Invoke-GameCfg $this.Tag; Set-Status $(if ($n) { "$($this.Tag.Name): $n setting(s) changed. Start the game to use them." } else { "$($this.Tag.Name) already uses these settings." }) } catch { Set-Status $_.Exception.Message $true }
            Show-GameCfgs }))
        if ($done) { [void]$sp.Children.Add((New-Pill 'Restore' $false $c { try { $n = Undo-GameCfg $this.Tag; Set-Status "$($this.Tag.Name): original settings file put back." } catch { Set-Status $_.Exception.Message $true }; Show-GameCfgs })) }
        [void]$ui.GameCfgList.Children.Add((New-Card $c.Name $c.What @($(if ($done) { 'Active' })) $sp))
    }
    if (-not $found) { [void]$ui.GameCfgList.Children.Add((New-Card 'No supported game settings found' "Supported: $(($GameCfgs | ForEach-Object Name) -join ', '). Start one of them once so it creates its settings file." @() $null)) }
}

# ---------------------------------------------------------------- PresentMon: real FPS (overlay and frame test)
$PmPath = Join-Path $DataDir 'PresentMon.exe'
$PmDl = @{ Url = 'https://github.com/GameTechDev/PresentMon/releases/download/v2.6.1/PresentMon-2.6.1-x64.exe'; Digest = 'sha256:809c339627136cb618b1c702a330045614d90bed42a9a4c74f0d817d8142845a' }
# Users may create files in ProgramData, so a planted or swapped PresentMon.exe must never run with our admin rights:
# every start checks the checksum while holding the file open with write and delete blocked
$PmLockCode = {
    param($Path, $Digest)
    $fs = try { [IO.File]::Open($Path, 'Open', 'Read', 'Read') } catch { return $null }
    $h = -join ([Security.Cryptography.SHA256]::Create().ComputeHash($fs) | ForEach-Object { $_.ToString('x2') })
    if ("sha256:$h" -ne $Digest) { $fs.Close(); return $null }
    $fs.Position = 0; $fs
}
function Open-PmChecked { & $PmLockCode $PmPath $PmDl.Digest }
function Test-PmReady { $l = Open-PmChecked; if ($l) { $l.Close(); $true } else { $false } }
function Show-PmState {
    $have = Test-PmReady
    $ui.TxtPm.Text = if ($have) { 'PresentMon is ready: real FPS in the overlay and the frame test.' } else { 'PresentMon is not downloaded yet. The overlay still shows CPU, GPU, temperatures and ping without it.' }
    $ui.BtnPmGet.Visibility = if ($have) { 'Collapsed' } else { 'Visible' }
}
$ui.BtnPmGet.Add_Click({ Start-PmDownload })
function Start-PmDownload {
    if (-not $ui.BtnPmGet.IsEnabled) { return }   # already downloading
    $ui.BtnPmGet.IsEnabled = $false; $ui.TxtPm.Text = 'Downloading PresentMon from GitHub (Intel)...'; Set-Status 'Getting PresentMon for the FPS counter (one time)...'
    New-Item $DataDir -ItemType Directory -Force | Out-Null
    Remove-Item -LiteralPath $PmPath -Force -ErrorAction SilentlyContinue   # a fresh file, owned by admins, not one someone else created
    Invoke-Bg $UpdateDownloadWork @{ Url = $PmDl.Url; Digest = $PmDl.Digest; Dest = $PmPath } { param($out)
        $ui.BtnPmGet.IsEnabled = $true; Show-PmState
        if ($out -ne 'OK' -or -not (Test-PmReady)) { $ui.TxtPm.Text = "Download failed: $($out -replace '^(ERR:\s*|OK)')"; return }
        Set-Status 'PresentMon is ready (checksum verified).'; if ($script:Overlay) { Stop-Overlay; Start-Overlay }
    }
}
function Stop-PmSession([string]$Name) {   # a killed PresentMon leaves its Windows trace session running; this ends it
    $l = Open-PmChecked; if (-not $l) { return }
    try { $p = Start-Process $PmPath "--terminate_existing_session --session_name $Name" -WindowStyle Hidden -PassThru -ErrorAction Stop; $l.Close(); [void]$p.WaitForExit(10000) } catch { } finally { $l.Close() }
}

# overlay: a click-through window that stays on top; FPS is for the window in front
$OvItemNames = [ordered]@{ Fps = 'FPS'; Cpu = 'CPU'; Gpu = 'GPU'; Temp = 'Temps'; Ram = 'RAM'; Ping = 'Ping'; Song = 'Spotify song' }
if (-not $AppSettings.OvItems) { $AppSettings.OvItems = @('Fps', 'Cpu', 'Gpu', 'Temp', 'Ping') }
if (-not $AppSettings.OvPos) { $AppSettings.OvPos = 'TL' }
function Set-OvPosition {
    if (-not $script:Overlay) { return }
    $w = [Windows.SystemParameters]::WorkArea; $o = $script:Overlay
    $o.Left = if ($AppSettings.OvPos -like '*L') { $w.Left + 12 } else { $w.Right - $o.ActualWidth - 12 }
    $o.Top = if ($AppSettings.OvPos -like 'T*') { $w.Top + 12 } else { $w.Bottom - $o.ActualHeight - 12 }
}
function Start-Overlay {
    if ($script:Overlay) { return }
    $o = [HT.Theme]::Parse(@"
<Window xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml' WindowStyle='None' AllowsTransparency='True' Background='Transparent'
  Topmost='True' ShowInTaskbar='False' ShowActivated='False' SizeToContent='WidthAndHeight' ResizeMode='NoResize' Left='-2000' Top='0' FontFamily='Segoe UI'>
 <Border CornerRadius='8' Background='#C8101012' BorderBrush='#55FF2E4A' BorderThickness='1' Padding='10,6'><TextBlock x:Name='T' FontSize='13' Foreground='White' FontWeight='SemiBold'/></Border>
</Window>
"@)
    $o.Add_SourceInitialized({ [HT.Native]::ClickThrough((New-Object Windows.Interop.WindowInteropHelper($this)).Handle) })
    $o.Add_SizeChanged({ Set-OvPosition })
    $script:OvText = $o.FindName('T'); $script:Overlay = $o
    $o.Show(); Set-OvPosition
    $script:OvHwnd = (New-Object Windows.Interop.WindowInteropHelper($o)).Handle
    Start-OvFps; $OvTimer.Start(); Update-Overlay
}
function Start-OvFps {   # PresentMon reads frames for every game (DirectX 9-12, Vulkan, OpenGL) from Windows itself: nothing is injected, so anti-cheat is fine
    $script:Fps = $null; $script:FpsAt = Get-Date
    if ($AppSettings.OvItems -notcontains 'Fps') { return }
    if (-not (Test-PmReady)) { Start-PmDownload; return }   # the overlay restarts itself when the download is done
    if ($l = Open-PmChecked) {
        $script:Fps = New-Object HT.FpsStream
        try { if (-not $script:Fps.Start($PmPath, 'HypeTweaksOverlay')) { Set-Status "FPS counter could not start: $($script:Fps.Error)" $true } } finally { $l.Close() }
    }
}
function Get-OvFps {   # the game in front; else whatever draws the most frames (some games draw from another process than their window)
    if (-not $script:Fps) { return -1 }
    $f = $script:Fps.Fps([HT.Native]::ForegroundPid())
    if ($f -le 0) { $b = $script:Fps.Busiest($PID); if ($b -gt 0) { $f = $script:Fps.Fps($b) } }
    $f
}
function Test-FsoTweakOn { [bool]@($Cards | Where-Object { $_.T.Id -eq 'fso' -and $_.Sw.IsChecked }).Count }
function Stop-Overlay {
    $OvTimer.Stop()
    if ($script:Fps) { $script:Fps.Stop(); $script:Fps = $null; Stop-PmSession 'HypeTweaksOverlay' }
    if ($script:Overlay) { $script:Overlay.Close(); $script:Overlay = $null }
}
function Update-Overlay {
    if (-not $script:Overlay) { return }
    if ($script:OvHwnd) { [HT.Native]::KeepOnTop($script:OvHwnd) }
    if ($script:Fps -and -not $script:Fps.Running -and ((Get-Date) - $script:FpsAt).TotalSeconds -gt 15) { Start-OvFps }   # PresentMon stopped (sleep, driver reset): start it again
    $parts = foreach ($k in $AppSettings.OvItems) {
        switch ($k) {
            'Fps'  { $f = Get-OvFps; if ($f -gt 0) { 'FPS {0:N0}' -f $f } else { 'FPS --' } }
            'Cpu'  { "CPU $($ui.TxtCpu.Text)" }
            'Gpu'  { if ($null -ne $Sensors.Gpu) { 'GPU {0:N0}%' -f $Sensors.Gpu } }
            'Temp' { $t = @(if ($Sensors.CpuTemp) { 'CPU {0:N0}°' -f $Sensors.CpuTemp }; if ($Sensors.GpuTemp) { 'GPU {0:N0}°' -f $Sensors.GpuTemp }); if ($t) { $t -join '  ' } }
            'Ram'  { "RAM $($ui.TxtRam.Text)" }
            'Ping' { if ($PingHist.Count) { "Ping $($PingHist[$PingHist.Count - 1]) ms" } }
            'Song' { if (-not $script:OvSongAt -or ((Get-Date) - $script:OvSongAt).TotalSeconds -ge 3) { $script:OvSongAt = Get-Date; $script:OvSong = Get-SpSong }; if ($script:OvSong) { "$([char]0x266A) $($script:OvSong)" } }   # asked every 3 s, not every tick
        }
    }
    $script:OvText.Text = (@($parts) | Where-Object { $_ }) -join '   '
    if ($script:Fps -and -not $script:Fps.Running -and $script:Fps.Error) { $script:OvText.Text += '   (FPS stopped)' }
}
$OvTimer = New-Object Windows.Threading.DispatcherTimer; $OvTimer.Interval = [TimeSpan]::FromMilliseconds(500); $OvTimer.Add_Tick({ Update-Overlay })
$ui.SwOverlay.Add_Click({ if ($ui.SwOverlay.IsChecked) { Start-Overlay; Set-Status $(if (Test-FsoTweakOn) { 'Overlay on. You turned on "Disable fullscreen optimizations": in exclusive fullscreen nothing can draw over a game, so play borderless or undo that tweak.' } else { 'Overlay on. Works in borderless, windowed and most fullscreen games.' }) } else { Stop-Overlay; Set-Status 'Overlay off.' } })
$OvCorners = [ordered]@{ TL = 'Top left'; TR = 'Top right'; BL = 'Bottom left'; BR = 'Bottom right' }
foreach ($p in $OvCorners.GetEnumerator()) {
    $b = New-Object Windows.Controls.Button; $b.Content = $p.Value; $b.Tag = $p.Key; $b.Margin = '0,0,6,6'; $b.Padding = '12,5'
    $b.Add_Click({ Set-AppSetting 'OvPos' $this.Tag; Show-OvOptions; Set-OvPosition }); [void]$ui.OvPos.Children.Add($b)
}
foreach ($p in $OvItemNames.GetEnumerator()) {
    $b = New-Object Windows.Controls.Button; $b.Content = $p.Value; $b.Tag = $p.Key; $b.Margin = '0,0,6,6'; $b.Padding = '12,5'
    $b.Add_Click({
        $on = @($AppSettings.OvItems | Where-Object { $_ -ne $this.Tag }); if ($AppSettings.OvItems -notcontains $this.Tag) { $on = @($OvItemNames.Keys | Where-Object { $_ -in (@($on) + $this.Tag) }) }
        Set-AppSetting 'OvItems' @($on); Show-OvOptions
        if ($script:Overlay) { Stop-Overlay; Start-Overlay }
    }); [void]$ui.OvItems.Children.Add($b)
}
function Show-OvOptions {
    foreach ($b in $ui.OvPos.Children) { $b.Style = $Window.FindResource($(if ($b.Tag -eq $AppSettings.OvPos) { 'Btn' } else { 'Ghost' })) }
    foreach ($b in $ui.OvItems.Children) { $b.Style = $Window.FindResource($(if ($AppSettings.OvItems -contains $b.Tag) { 'Btn' } else { 'Ghost' })) }
    $ui.SwOverlay.IsChecked = [bool]$script:Overlay
}

# frame test: PresentMon records one game for N seconds; the CSV gives average FPS and the 1% / 0.1% lows
$FrameTestWork = {
    param($o)
    try {
        Remove-Item $o.Csv -ErrorAction SilentlyContinue
        $l = & ([scriptblock]::Create($o.Lock)) $o.Pm $o.Digest
        if (-not $l) { return 'ERROR: PresentMon.exe is missing or was changed. Download it again at the top of this page.' }
        $a = "--process_name `"$($o.Proc)`" --output_file `"$($o.Csv)`" --timed $($o.Sec) --terminate_after_timed --no_console_stats --stop_existing_session --session_name HypeTweaksTest"
        try { $p = Start-Process $o.Pm $a -WindowStyle Hidden -PassThru } finally { $l.Close() }
        if (-not $p.WaitForExit(($o.Sec + 30) * 1000)) { try { $p.Kill() } catch { }; return 'ERROR: PresentMon did not finish.' }
        if (-not (Test-Path $o.Csv)) { return 'ERROR: No frames were recorded. Keep the game running and on screen during the test.' }
        'OK'
    } catch { "ERROR: $($_.Exception.Message)" }
}
function Get-FrameStats([string]$Csv) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $ft = New-Object System.Collections.Generic.List[double]
    foreach ($r in (Import-Csv $Csv)) {
        $v = 0.0
        $s = if ($null -ne $r.MsBetweenPresents) { $r.MsBetweenPresents } else { $a = 0.0; $b = 0.0; if ([double]::TryParse("$($r.MsCPUBusy)", [Globalization.NumberStyles]::Float, $inv, [ref]$a) -and [double]::TryParse("$($r.MsCPUWait)", [Globalization.NumberStyles]::Float, $inv, [ref]$b)) { "$(($a + $b).ToString($inv))" } }
        if ([double]::TryParse("$s", [Globalization.NumberStyles]::Float, $inv, [ref]$v) -and $v -gt 0 -and $v -lt 5000) { $ft.Add($v) }
    }
    if ($ft.Count -lt 30) { return $null }
    $sum = 0.0; foreach ($x in $ft) { $sum += $x }
    $sorted = $ft.ToArray(); [array]::Sort($sorted); [array]::Reverse($sorted)   # slowest frames first
    $low = { param($frac) $n = [math]::Max(1, [int][math]::Floor($ft.Count * $frac)); $s2 = 0.0; for ($i = 0; $i -lt $n; $i++) { $s2 += $sorted[$i] }; [math]::Round(1000 * $n / $s2, 1) }
    [pscustomobject]@{ Avg = [math]::Round(1000 * $ft.Count / $sum, 1); Low1 = & $low 0.01; Low01 = & $low 0.001; Frames = $ft.Count }
}
function Read-FpsRuns { $f = Join-Path $DataDir 'fps-tests.json'; if (Test-Path $f) { @(try { (Get-Content $f -Raw | ConvertFrom-Json) | ForEach-Object { $_ } } catch { }) } else { @() } }
function Show-FpsRuns {
    $ui.FpsRuns.Children.Clear(); $runs = @(Read-FpsRuns)
    if (-not $runs.Count) { [void]$ui.FpsRuns.Children.Add((New-Card 'No tests yet' 'Run a frame test before and after tweaking to see what changed.' @() $null)); return }
    for ($i = $runs.Count - 1; $i -ge 0; $i--) {
        $r = $runs[$i]; $prev = $null; for ($j = $i - 1; $j -ge 0; $j--) { if ($runs[$j].Game -eq $r.Game) { $prev = $runs[$j]; break } }
        $cmp = if ($prev -and $prev.Avg) { $d = [math]::Round(100 * ($r.Avg - $prev.Avg) / $prev.Avg); "   $(if ($d -ge 0) { '+' })$d% average, $(if ($r.Low1 -ge $prev.Low1) { '+' })$([math]::Round(100 * ($r.Low1 - $prev.Low1) / [math]::Max(1, $prev.Low1)))% 1% lows vs the test before" }
        [void]$ui.FpsRuns.Children.Add((New-Card "$($r.Game): $($r.Avg) FPS average" "1% low $($r.Low1)  ·  0.1% low $($r.Low01)  ·  $($r.Sec) s, $($r.Frames) frames  ·  $($r.Date)$cmp" @() $null))
    }
}
function Show-FpsProcs {
    $ui.FpsProcs.Children.Clear()
    $skip = 'explorer|chrome|msedge|firefox|opera|brave|discord|steam|steamwebhelper|epicgameslauncher|riotclient|battle\.net|spotify|code|devenv|powershell|windowsterminal|textinputhost|applicationframehost|systemsettings|searchhost|startmenuexperiencehost|shellexperiencehost|hype|nvidia|claude|xboxpcapp|gamebar|obs|slack|teams|ms-teams|outlook|olk|notepad|winword|excel|taskmgr|msedgewebview2|radeonsoftware|amdrs|lghub|icue|nzxt|armoury|signalrgb|wallpaper|medal|overwolf|usblcd|vlc|zoom|whatsapp|telegram'   # launchers and everyday apps; games are what remains
    $ps = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 -and $_.Id -ne $PID -and $_.ProcessName -notmatch "^($skip)" -and "$($_.Path)" -notlike "$env:windir\*" } | Sort-Object WorkingSet64 -Descending | Select-Object -First 10)
    if (-not $ps) { [void]$ui.FpsProcs.Children.Add([HT.Theme]::Parse("<TextBlock xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Text='No game window found. Start the game, then press Refresh list.' Foreground='#9A9AA2' FontSize='12.5'/>")); return }
    if ($script:FpsProc -notin @($ps | ForEach-Object ProcessName)) { $script:FpsProc = $ps[0].ProcessName }
    foreach ($p in $ps) {
        $b = New-Object Windows.Controls.Button; $b.Content = $(if ($p.MainWindowTitle) { "$($p.MainWindowTitle)  ($($p.ProcessName).exe)" } else { "$($p.ProcessName).exe" }); $b.Tag = $p.ProcessName
        $b.Margin = '0,0,6,6'; $b.Padding = '12,5'; $b.Style = $Window.FindResource($(if ($p.ProcessName -eq $script:FpsProc) { 'Btn' } else { 'Ghost' }))
        $b.Add_Click({ $script:FpsProc = $this.Tag; foreach ($x in $ui.FpsProcs.Children) { $x.Style = $Window.FindResource($(if ($x.Tag -eq $script:FpsProc) { 'Btn' } else { 'Ghost' })) } })
        [void]$ui.FpsProcs.Children.Add($b)
    }
}
$script:FpsSec = 60
foreach ($s in 30, 60, 120) {
    $b = New-Object Windows.Controls.Button; $b.Content = "$s seconds"; $b.Tag = $s; $b.Margin = '0,0,6,6'; $b.Padding = '12,5'
    $b.Add_Click({ $script:FpsSec = [int]$this.Tag; foreach ($x in $ui.FpsDur.Children) { $x.Style = $Window.FindResource($(if ([int]$x.Tag -eq $script:FpsSec) { 'Btn' } else { 'Ghost' })) } })
    $b.Style = $Window.FindResource($(if ($s -eq 60) { 'Btn' } else { 'Ghost' })); [void]$ui.FpsDur.Children.Add($b)
}
$ui.BtnFpsProcs.Add_Click({ Show-FpsProcs })
$FpsRunTimer = New-Object Windows.Threading.DispatcherTimer; $FpsRunTimer.Interval = [TimeSpan]::FromMilliseconds(250)
$FpsRunTimer.Add_Tick({ $e = ((Get-Date) - $script:FpsRunStart).TotalSeconds; $ui.FpsRunBar.Value = [math]::Min(100.0, 100 * $e / $script:FpsSec); $ui.TxtFpsRun.Text = "Recording $($script:FpsProc).exe... $([int][math]::Max(0, $script:FpsSec - $e)) s left. Keep playing." })
$ui.BtnFpsRun.Add_Click({
    if (-not (Test-PmReady)) { Set-Status 'Download PresentMon first (button at the top of this page).' $true; Show-PmState; return }
    if (-not $script:FpsProc -or -not (Get-Process -Name $script:FpsProc -ErrorAction SilentlyContinue)) { Set-Status 'Start the game and pick it from the list first.' $true; Show-FpsProcs; return }
    $ui.BtnFpsRun.IsEnabled = $false; $ui.FpsRunBar.Visibility = 'Visible'; $script:FpsRunStart = Get-Date; $FpsRunTimer.Start()
    $script:FpsCsv = Join-Path $env:TEMP 'hypetweaks-frametest.csv'; $script:FpsGame = $script:FpsProc
    Invoke-Bg $FrameTestWork @{ Pm = $PmPath; Digest = $PmDl.Digest; Lock = "$PmLockCode"; Proc = "$($script:FpsProc).exe"; Sec = $script:FpsSec; Csv = $script:FpsCsv } { param($out)
        $FpsRunTimer.Stop(); $ui.BtnFpsRun.IsEnabled = $true; $ui.FpsRunBar.Visibility = 'Collapsed'
        if ($out -ne 'OK') { $ui.TxtFpsRun.Text = $out -replace '^ERROR:\s*'; return }
        $st = try { Get-FrameStats $script:FpsCsv } catch { $null }
        Remove-Item $script:FpsCsv -ErrorAction SilentlyContinue
        if (-not $st) { $ui.TxtFpsRun.Text = 'Too few frames were recorded. Keep the game in front (not minimized) during the test.'; return }
        $runs = @(Read-FpsRuns) + [pscustomobject]@{ Date = (Get-Date).ToString('g'); Game = $script:FpsGame; Sec = $script:FpsSec; Avg = $st.Avg; Low1 = $st.Low1; Low01 = $st.Low01; Frames = $st.Frames }
        if ($runs.Count -gt 50) { $runs = $runs[($runs.Count - 50)..($runs.Count - 1)] }
        ConvertTo-Json @($runs) | Set-Content (Join-Path $DataDir 'fps-tests.json') -Encoding UTF8
        $ui.TxtFpsRun.Text = "Done: $($st.Avg) FPS average, 1% low $($st.Low1), 0.1% low $($st.Low01)."; Show-FpsRuns
    }
})
function Show-FpsTool { Show-PmState; Show-OvOptions; Show-FpsProcs; Show-FpsRuns }

# ---------------------------------------------------------------- alerts in the notification area
$script:AlertLast = @{}; $script:AlertTick = 0
function Set-Tray([bool]$On) {
    if ($On -and -not $script:Tray) {
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        $t = New-Object System.Windows.Forms.NotifyIcon
        $t.Icon = try { [Drawing.Icon]::ExtractAssociatedIcon((Get-Process -Id $PID).Path) } catch { [Drawing.SystemIcons]::Application }
        $t.Text = $AppName; $t.Visible = $true
        $t.Add_MouseClick({ if ($_.Button -eq 'Left') { $Window.Show(); $Window.WindowState = 'Normal'; [void]$Window.Activate() } })
        $t.ContextMenuStrip = New-Object System.Windows.Forms.ContextMenuStrip; $t.ContextMenuStrip.Add_Opening({ Update-TrayMenu $this })
        $script:Tray = $t
    } elseif (-not $On -and $script:Tray -and $Window.IsVisible) { $script:Tray.Visible = $false; $script:Tray.Dispose(); $script:Tray = $null }   # never take the icon away while the window is hidden in it
}
function Send-Alert([string]$Key, [string]$Title, [string]$Text) {
    if (-not $script:Tray) { return }
    if ($script:AlertLast[$Key] -and ((Get-Date) - $script:AlertLast[$Key]).TotalMinutes -lt 30) { return }   # at most once per half hour each
    $script:AlertLast[$Key] = Get-Date
    $script:Tray.ShowBalloonTip(8000, $Title, $Text, [System.Windows.Forms.ToolTipIcon]::Warning)
}
function Test-Alerts {
    if (-not $script:Tray) { return }
    if ($Sensors.GpuTemp -ge 87) { Send-Alert 'gpu' 'Graphics card is very hot' "$([int]$Sensors.GpuTemp)°C. Clean the dust filters or raise the fan curve." }
    if ($Sensors.CpuTemp -ge 95) { Send-Alert 'cpu' 'CPU is very hot' "$([int]$Sensors.CpuTemp)°C. Check the cooler and the case fans." }
    if (($script:AlertTick++ % 40) -ne 0) { return }   # the rest about once a minute
    if ($null -eq $script:DrvAge) { $v = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | Where-Object Name -eq $GpuName | Select-Object -First 1; $script:DrvAge = if ($v.DriverDate) { [int]((Get-Date) - $v.DriverDate).TotalDays } else { 0 } }
    $today = (Get-Date).ToString('yyyy-MM-dd')
    if ($script:DrvAge -gt 120 -and $AppSettings.DrvWarned -ne $today) { Set-AppSetting 'DrvWarned' $today; Send-Alert 'drv' 'Graphics driver is out of date' "Your $GpuName driver is $([int]($script:DrvAge / 30)) months old. New drivers often add FPS: update it in the NVIDIA app or AMD Software." }
    $d = Get-PSDrive $env:SystemDrive[0] -ErrorAction SilentlyContinue
    if ($d -and $d.Free -lt [math]::Max(5GB, 0.05 * ($d.Free + $d.Used))) { Send-Alert 'disk' 'Windows drive almost full' "$(Format-Size $d.Free) free. Open Hype Tweaks > Cleaner." }
    if ($License -and $License.Type -ne 'Lifetime' -and $License.Expires) {
        $left = $License.Expires - [DateTime]::UtcNow
        if ($left.TotalHours -gt 0 -and $left.TotalHours -lt 24) { Send-Alert 'lic' 'Your Hype Tweaks key runs out soon' "About $([int][math]::Ceiling($left.TotalHours)) hour(s) left." }
    }
}
if ($null -eq $AppSettings.Alerts) { $AppSettings.Alerts = $true }
$ui.SwAlerts.Add_Click({ Set-AppSetting 'Alerts' ([bool]$ui.SwAlerts.IsChecked); Set-Tray ([bool]$ui.SwAlerts.IsChecked) })

# ---------------------------------------------------------------- announcements (a text file in the GitHub repo; empty = nothing shown)
$AnnWork = {
    param($u)
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        "$((Invoke-WebRequest $u -UseBasicParsing -TimeoutSec 8 -Headers @{ 'User-Agent' = 'HypeTweaks' }).Content)"
    } catch { '' }
}
function Show-Announcement([string]$Text) {
    $t = ($Text -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]').Trim(); if ($t.Length -gt 400) { $t = $t.Substring(0, 400) }
    if (-not $t -or $t -eq "$($AppSettings.AnnHidden)") { $ui.AnnBar.Visibility = 'Collapsed'; return }
    $ui.TxtAnn.Text = $t; $ui.AnnBar.Visibility = 'Visible'
}
$ui.BtnAnnClose.Add_Click({ Set-AppSetting 'AnnHidden' $ui.TxtAnn.Text; $ui.AnnBar.Visibility = 'Collapsed' })

# ---------------------------------------------------------------- setup codes: a short text to share a setup with a friend
function Get-SetupCode {
    $ids = @($Cards | Where-Object { $_.Sw.IsChecked } | ForEach-Object { $_.T.Id })
    $b = [Text.Encoding]::UTF8.GetBytes($ids -join ','); $ms = New-Object IO.MemoryStream
    $z = New-Object IO.Compression.DeflateStream($ms, [IO.Compression.CompressionMode]::Compress); $z.Write($b, 0, $b.Length); $z.Close()
    'HT1-' + [Convert]::ToBase64String($ms.ToArray())
}
function Read-SetupCode([string]$Code) {
    if ("$Code".Trim() -notmatch '^HT1-([A-Za-z0-9+/=]{4,8000})$') { throw 'That is not a Hype Tweaks setup code (they start with HT1-).' }
    $raw = try { [Convert]::FromBase64String($Matches[1]) } catch { throw 'The setup code is damaged. Copy all of it.' }
    $sr = New-Object IO.StreamReader((New-Object IO.Compression.DeflateStream((New-Object IO.MemoryStream(, $raw)), [IO.Compression.CompressionMode]::Decompress)))
    $buf = New-Object char[] 20000; $n = try { $sr.ReadBlock($buf, 0, $buf.Length) } catch { throw 'The setup code is damaged. Copy all of it.' } finally { $sr.Close() }   # capped: a code can never unpack into something huge
    $known = @{}; foreach ($t in $Tweaks) { $known[$t.Id] = $t }
    @([string]::new($buf, 0, $n) -split ',' | Where-Object { $known.ContainsKey($_) } | ForEach-Object { $known[$_] })
}
function Invoke-SetupImport($Set) {
    $todo = @($Set | Where-Object { -not (Test-Tweak $_) })
    if (-not $todo) { Set-Status 'Everything in that setup is already active.'; return }
    $q = "Apply $($todo.Count) tweak(s) from this setup?`n`n" + (($todo | Select-Object -First 25 | ForEach-Object { "  - $($_.Title)" }) -join "`n") + $(if ($todo.Count -gt 25) { "`n  ...and $($todo.Count - 25) more" }) + "`n`nTweaks you already have on stay on. Every change is backed up."
    if ((Show-Dialog $AppName $q @('Yes', 'No') 'question') -eq 'Yes') { Invoke-TweakSet $todo }
}
$ui.BtnCodeCopy.Add_Click({ $c = Get-SetupCode; [Windows.Clipboard]::SetText($c); Set-Status "Setup code copied ($(@($Cards | Where-Object { $_.Sw.IsChecked }).Count) tweaks). Paste it to a friend." })
$ui.BtnCodePaste.Add_Click({
    if ((Show-Dialog 'Paste a setup code' 'Paste the code a friend sent you (it starts with HT1-).' @('Next', 'Cancel') 'question' '') -ne 'Next') { return }
    try { $set = @(Read-SetupCode $DialogInput) } catch { Set-Status $_.Exception.Message $true; return }
    if (-not $set) { Set-Status 'That code has no tweaks this version knows.' $true; return }
    Invoke-SetupImport $set
})

# ---------------------------------------------------------------- accent color (applied when the app starts)
function Restart-App {
    $exe = (Get-Process -Id $PID).Path
    if ($exe -match '\\powershell(_ise)?\.exe$') { Start-Process $exe "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$PSCommandPath`"" } else { Start-Process $exe }
    $Window.Close()
}
foreach ($k in $Accents.Keys) {
    $b = New-Object Windows.Controls.Button; $b.Tag = $k; $b.ToolTip = $k; $b.Width = 30; $b.Height = 30; $b.Margin = '0,0,8,0'; $b.Cursor = 'Hand'
    $c = if ($Accents[$k]) { "#$($Accents[$k][0])" } else { '#FF2E4A' }
    $b.Template = [Windows.Markup.XamlReader]::Parse("<ControlTemplate xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' TargetType='Button'><Border CornerRadius='15' Background='$c' BorderBrush='{TemplateBinding BorderBrush}' BorderThickness='{TemplateBinding BorderThickness}'/></ControlTemplate>")
    $b.Add_Click({
        if ($this.Tag -eq "$($AppSettings.Accent)" -or (-not $AppSettings.Accent -and $this.Tag -eq 'Red')) { return }
        Set-AppSetting 'Accent' $this.Tag; Show-AccentRow
        if ((Show-Dialog 'New color saved' "Hype Tweaks uses $($this.Tag.ToLower()) after a restart." @('Restart now', 'Later') 'success') -eq 'Restart now') { Restart-App }
    })
    [void]$ui.ThemeRow.Children.Add($b)
}
function Show-AccentRow {
    $cur = if ($AppSettings.Accent) { "$($AppSettings.Accent)" } else { 'Red' }
    foreach ($b in $ui.ThemeRow.Children) { $b.BorderBrush = 'White'; $b.BorderThickness = $(if ($b.Tag -eq $cur) { 2.5 } else { 0 }) }
}

# ---------------------------------------------------------------- customize: app size, background, own color, hub tiles, start page, hidden pages
$Scales = [ordered]@{ '90%' = 0.9; '100%' = 1.0; '110%' = 1.1; '125%' = 1.25 }
function Set-AppScale([double]$S) { $ui.Root.LayoutTransform = New-Object Windows.Media.ScaleTransform $S, $S }
function Set-Fx([bool]$On) { foreach ($n in 'FxGlow1', 'FxGlow2', 'FxGrid') { $ui[$n].Visibility = if ($On) { 'Visible' } else { 'Collapsed' } } }
# graphics without full hardware drawing (old or basic GPUs, remote desktop): effects start off unless turned on
$LowGfx = ([Windows.Media.RenderCapability]::Tier -shr 16) -lt 2
function Test-Fx { if ($null -ne $AppSettings.Fx) { [bool]$AppSettings.Fx } else { -not $LowGfx } }
function Update-NavHidden {   # hidden pages, and pages in a folded group (the open page always shows)
    $h = @($AppSettings.HiddenPages); $fold = @($AppSettings.NavFolded); $bar = $script:Dock -in 'Top', 'Bottom'; $sec = $null
    foreach ($c in $NavPanel.Children) {
        if ($c -is [Windows.Controls.TextBlock]) { $sec = "$($c.Tag)"; Set-NavHeading $c ($sec -in $fold); continue }
        $c.Visibility = if ($c.Name -in $h -or (-not $bar -and $sec -in $fold -and -not $c.IsChecked)) { 'Collapsed' } else { 'Visible' }
    }
}
function Set-NavHeading($T, [bool]$Folded) {   # "v GROUP" or "> GROUP"; the group name stays in Tag, which the saved order uses
    $T.Inlines.Clear()
    $T.Inlines.Add((New-Object Windows.Documents.Run -Property @{ Text = [string][char]$(if ($Folded) { 0xE76C } else { 0xE70D }); FontFamily = $Window.FindResource('Icons'); FontSize = 8 }))
    $T.Inlines.Add((New-Object Windows.Documents.Run -Property @{ Text = "   $($T.Tag)" }))
}
function Show-PillRow($Row, $Keys, [string]$Cur, [scriptblock]$Click) {
    $Row.Children.Clear(); foreach ($k in $Keys) { $b = New-Pill $k ($k -eq $Cur) $k $Click; $b.Margin = '0,0,8,0'; [void]$Row.Children.Add($b) }
}
function Show-DockPills { Show-PillRow $ui.DockRow @('Left', 'Right', 'Top', 'Bottom') "$script:Dock" { Set-Dock $this.Tag; Save-Dock; Show-DockPills }; foreach ($b in $ui.DockRow.Children) { $b.Margin = '0,0,6,6' } }
function Show-Customize {
    Show-DockPills
    Show-PillRow $ui.ScaleRow $Scales.Keys $(if ($Scales.Contains("$($AppSettings.Scale)")) { "$($AppSettings.Scale)" } else { '100%' }) { Set-AppSetting 'Scale' $this.Tag; Set-AppScale $Scales[$this.Tag]; Show-Customize }
    Show-PillRow $ui.TileRow $TileSizes.Keys $(if ($TileSizes.Contains("$($AppSettings.TileSize)")) { "$($AppSettings.TileSize)" } else { 'Medium' }) { Set-AppSetting 'TileSize' $this.Tag; Show-Customize; if ($null -ne $script:LibGames) { Show-Lib } }
    $ui.SwFx.IsChecked = Test-Fx
    $ui.TxtHex.Text = if (Get-AccentFamily "$($AppSettings.Accent)") { "$($AppSettings.Accent)" } elseif ($Accents["$($AppSettings.Accent)"]) { "#$($Accents["$($AppSettings.Accent)"][0])" } else { '#FF2E4A' }
    $sp = "$($AppSettings.StartPage)"; $spName = if ($sp -and $ui[$sp]) { "$($ui[$sp].Content)" } else { 'Dashboard' }
    $ui.TxtStartPage.Text = "Hype Tweaks opens on $spName. To change it, right-click any page in the sidebar > Open this page at start."
    $ui.BtnStartPageReset.IsEnabled = $spName -ne 'Dashboard'
    $h = @(@($AppSettings.HiddenPages) | Where-Object { $_ -and $ui[$_] })
    $ui.TxtHiddenPages.Text = if ($h) { "$($h.Count) hidden: $(($h | ForEach-Object { "$($ui[$_].Content)" }) -join ', '). They still show up in search." } else { 'None. Right-click a page in the sidebar > Hide from sidebar to tidy it up.' }
    $ui.BtnShowPages.IsEnabled = [bool]$h
}
$ui.SwFx.Add_Click({ Set-AppSetting 'Fx' ([bool]$ui.SwFx.IsChecked); Set-Fx ([bool]$ui.SwFx.IsChecked) })
$ui.TxtHex.Add_TextChanged({ $f = Get-AccentFamily $ui.TxtHex.Text.Trim(); if ($f) { $ui.HexPreview.Background = [Windows.Media.BrushConverter]::new().ConvertFromString("#$($f[0])") } })
$ui.BtnHex.Add_Click({
    $f = Get-AccentFamily $ui.TxtHex.Text.Trim()
    if (-not $f) { Set-Status 'Enter a color as 6 hex digits, like #00E5FF.' $true; return }
    Set-AppSetting 'Accent' "#$($f[0])"; Show-AccentRow
    if ((Show-Dialog 'New color saved' "Hype Tweaks uses #$($f[0]) after a restart." @('Restart now', 'Later') 'success') -eq 'Restart now') { Restart-App }
})
$ui.BtnStartPageReset.Add_Click({ Set-AppSetting 'StartPage' $null; Show-Customize; Set-Status 'Hype Tweaks opens on the Dashboard again.' })
$ui.BtnShowPages.Add_Click({ Set-AppSetting 'HiddenPages' @(); Update-NavHidden; Show-Customize; Set-Status 'Every page is back in the sidebar.' })

# ---------------------------------------------------------------- startup extras: tray alerts, announcement, key-expiry reminder
$Window.Add_ContentRendered({ Invoke-AfterIntro {
    if ($SelfTest -or $ScreenshotDir) { return }
    if ($AppSettings.Alerts) { Set-Tray $true }
    Invoke-Bg $AnnWork "https://raw.githubusercontent.com/$UpdateRepo/main/announcement.txt" { param($out) Show-Announcement $out }
    if ($License -and $License.Type -ne 'Lifetime' -and $License.Expires) {
        $left = $License.Expires - [DateTime]::UtcNow; $today = (Get-Date).ToString('yyyy-MM-dd')
        if ($left.TotalDays -gt 0 -and $left.TotalDays -lt 2 -and $AppSettings.ExpiryWarned -ne $today) {
            Set-AppSetting 'ExpiryWarned' $today
            [void](Show-Dialog 'Your key runs out soon' "About $(if ($left.TotalHours -ge 24) { '1 day' } else { "$([int][math]::Ceiling($left.TotalHours)) hour(s)" }) left. Get a new key from the seller before then so the app keeps working." @('OK') 'warn')
        }
    }
} })
$Window.Add_Closed({ Stop-Overlay; if ($script:Tray) { $script:Tray.Visible = $false; $script:Tray.Dispose(); $script:Tray = $null } })   # also when quit from the tray while hidden: no ghost icon

# ---------------------------------------------------------------- hardware IDs (read-only)
$HwidWork = {
    $r = New-Object System.Collections.Generic.List[object]
    function Add-I($S, $N, $V) { $v = "$V".Trim(); if ($v) { $r.Add([pscustomobject]@{ S = $S; N = "$N".Trim(); V = $v }) } }
    $cim = { param($c, $ns = 'root/cimv2') try { @(Get-CimInstance -Namespace $ns -ClassName $c -ErrorAction Stop) } catch { @() } }
    foreach ($b in (& $cim Win32_ComputerSystemProduct)) { Add-I 'Motherboard' 'System UUID (SMBIOS)' $b.UUID }
    foreach ($b in (& $cim Win32_BaseBoard)) { Add-I 'Motherboard' "Board serial  ($("$($b.Manufacturer) $($b.Product)".Trim()))" $b.SerialNumber }
    foreach ($b in (& $cim Win32_BIOS)) { Add-I 'Motherboard' "BIOS serial  ($($b.Manufacturer) $($b.SMBIOSBIOSVersion))" $b.SerialNumber }
    foreach ($b in (& $cim Win32_SystemEnclosure)) { Add-I 'Motherboard' 'Chassis serial' $b.SerialNumber }
    foreach ($c in (& $cim Win32_Processor)) { Add-I 'Processor' "Processor ID  ($($c.Name))" $c.ProcessorId }
    foreach ($d in @(Get-PhysicalDisk -ErrorAction SilentlyContinue | Sort-Object DeviceId)) { Add-I 'Drives' "$($d.FriendlyName)  ($($d.BusType))" $d.SerialNumber }
    foreach ($v in (& $cim Win32_LogicalDisk | Where-Object { $_.VolumeSerialNumber })) { Add-I 'Drives' "Volume serial  $($v.DeviceID)" $v.VolumeSerialNumber }
    foreach ($m in (& $cim Win32_PhysicalMemory)) { Add-I 'Memory' "$($m.DeviceLocator)  ($("$($m.Manufacturer) $($m.PartNumber)".Trim()))" $m.SerialNumber }
    foreach ($g in (& $cim Win32_VideoController)) { Add-I 'Graphics' "$($g.Name)" $g.PNPDeviceID }
    foreach ($m in (& $cim WmiMonitorID 'root/wmi')) {
        $dec = { param($a) -join ([char[]]@($a | Where-Object { $_ }) ) }
        Add-I 'Monitors' "$(& $dec $m.UserFriendlyName)$(if (-not $m.UserFriendlyName) { 'Monitor' })  ($(& $dec $m.ManufacturerName))" (& $dec $m.SerialNumberID)
    }
    foreach ($a in @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Sort-Object Name)) { Add-I 'Network' "MAC  $($a.Name)  ($($a.InterfaceDescription))" $a.MacAddress }
    try { $t = Get-TpmEndorsementKeyInfo -HashAlgorithm Sha256 -ErrorAction Stop; Add-I 'Security chip (TPM)' 'Endorsement key hash' $t.PublicKeyHash } catch { }
    foreach ($t in (& $cim Win32_Tpm 'root/cimv2/Security/MicrosoftTpm')) { Add-I 'Security chip (TPM)' 'Maker and version' "$($t.ManufacturerIdTxt) $($t.ManufacturerVersion)  (TPM $(("$($t.SpecVersion)" -split ',')[0].Trim()))" }
    Add-I 'Windows' 'Machine GUID' (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Cryptography' -ErrorAction SilentlyContinue).MachineGuid
    foreach ($o in (& $cim Win32_OperatingSystem)) { Add-I 'Windows' 'Product ID' $o.SerialNumber }
    Add-I 'Windows' 'Computer name' $env:COMPUTERNAME
    ConvertTo-Json -InputObject $r.ToArray() -Compress   # not @($r): PS 5.1's array binder can fail on a generic List here
}
$HwidJunk = '^(to be filled.*|default string|system serial number|none|n/?a|not (specified|applicable|available)|0+|chassis serial number|base board serial number|123456789|[0\-]+)$'   # placeholders makers leave in
function Format-Hwid([string]$V) {
    if ($V -match $HwidJunk) { return 'not set by the maker' }
    if ($script:HwidShow -or $V.Length -le 4) { return $V }
    ([string][char]0x2022 * [math]::Min(12, $V.Length - 4)) + $V.Substring($V.Length - 4)   # last 4 stay visible to tell parts apart
}
function Show-HwidResult([string]$Out) {
    $ui.HwidBusy.Visibility = 'Collapsed'; $ui.BtnHwidRefresh.IsEnabled = $true
    $list = @(try { ($Out | ConvertFrom-Json) | ForEach-Object { $_ } } catch { }) | Where-Object { $_ }
    $script:HwidItems = @([pscustomobject]@{ S = 'Hype Tweaks'; N = 'PC ID (what your key is locked to)'; V = (Format-PcId (Get-PcId)) }) + $list
    Show-HwidList
}
function Show-HwidList {
    $ui.HwidList.Children.Clear()
    $ui.BtnHwidShow.Content = if ($script:HwidShow) { 'Hide serials' } else { 'Show serials' }
    foreach ($grp in ($script:HwidItems | Group-Object S)) {
        $sp = New-Object Windows.Controls.StackPanel
        [void]$sp.Children.Add([HT.Theme]::Parse("<TextBlock xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Text='$(ConvertTo-XmlText $grp.Name.ToUpper())' FontSize='11' FontWeight='SemiBold' Foreground='#FF4A62' Margin='0,0,0,6'/>"))
        foreach ($i in $grp.Group) {
            $junk = $i.V -match $HwidJunk
            [void]$sp.Children.Add([HT.Theme]::Parse(@"
<Grid xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Margin='0,3'><Grid.ColumnDefinitions><ColumnDefinition Width='5*'/><ColumnDefinition Width='4*'/><ColumnDefinition Width='Auto'/></Grid.ColumnDefinitions>
 <TextBlock Text='$(ConvertTo-XmlText $i.N)' FontSize='12.5' Foreground='#C9C9CF' TextTrimming='CharacterEllipsis' VerticalAlignment='Center' Margin='0,0,12,0' ToolTip='$(ConvertTo-XmlText $i.N)'/>
 <TextBlock Grid.Column='1' Text='$(ConvertTo-XmlText (Format-Hwid $i.V))' FontFamily='Consolas' FontSize='12.5' Foreground='$(if ($junk) { '#77777F' } else { 'White' })' TextTrimming='CharacterEllipsis' VerticalAlignment='Center' Margin='0,0,12,0'/>
 <Button Grid.Column='2' Content='Copy' Tag='$(ConvertTo-XmlText $i.V)' Padding='10,2' Margin='0' Visibility='$(if ($junk) { 'Hidden' } else { 'Visible' })'/>
</Grid>
"@))
        }
        foreach ($g in @($sp.Children | Where-Object { $_ -is [Windows.Controls.Grid] })) { $g.Children[2].Style = $Window.FindResource('Ghost') }
        $b = New-Object Windows.Controls.Border; $b.Style = $Window.FindResource('Card'); $b.Margin = '0,0,0,10'; $b.Child = $sp
        [void]$ui.HwidList.Children.Add($b)
    }
}
function Show-Hwid { $ui.HwidBusy.Visibility = 'Visible'; $ui.BtnHwidRefresh.IsEnabled = $false; Invoke-Bg $HwidWork $null { param($out) Show-HwidResult $out } }
$ui.HwidList.AddHandler([Windows.Controls.Primitives.ButtonBase]::ClickEvent, [Windows.RoutedEventHandler]{
    param($s, $e); $v = "$($e.OriginalSource.Tag)"; if ($v) { [Windows.Clipboard]::SetText($v); Set-Status 'Copied.' }
})
$ui.BtnHwidShow.Add_Click({ $script:HwidShow = -not $script:HwidShow; if ($script:HwidItems) { Show-HwidList } })
$ui.BtnHwidRefresh.Add_Click({ Show-Hwid })
$ui.BtnHwidCopy.Add_Click({
    if (-not $script:HwidItems) { return }
    $t = ($script:HwidItems | Group-Object S | ForEach-Object { "[$($_.Name)]"; foreach ($i in $_.Group) { "$($i.N): $(if ($i.V -match $HwidJunk) { 'not set' } else { $i.V })" }; '' }) -join "`r`n"
    [Windows.Clipboard]::SetText($t); Set-Status "All $(@($script:HwidItems).Count) IDs copied (full values: share them only with people you trust)."
})

# ---------------------------------------------------------------- spec names: the registry names Task Manager shows (K = key, V = value, N = current name)
$SpecCpuKey = 'Registry::HKEY_LOCAL_MACHINE\HARDWARE\DESCRIPTION\System\CentralProcessor'   # volatile: Windows rewrites it at every boot
function Get-SpecParts {
    $oem = 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\OEMInformation'; $o = Get-ItemProperty $oem -ErrorAction SilentlyContinue
    $bios = Get-ItemProperty 'HKLM:\HARDWARE\DESCRIPTION\System\BIOS' -ErrorAction SilentlyContinue   # shown when Windows has no maker name of its own
    $cpu = "$((Get-ItemProperty "$SpecCpuKey\0" -ErrorAction SilentlyContinue).ProcessorNameString)"
    $r = @([pscustomobject]@{ S = 'Manufacturer'; K = $oem; V = 'Manufacturer'; O = "$($o.Manufacturer)"; N = $(if ($o.Manufacturer) { $o.Manufacturer } else { "$($bios.SystemManufacturer)" }) },
        [pscustomobject]@{ S = 'Model'; K = $oem; V = 'Model'; O = "$($o.Model)"; N = $(if ($o.Model) { $o.Model } else { "$($bios.SystemProductName)" }) },
        [pscustomobject]@{ S = 'Processor'; K = $SpecCpuKey; V = 'ProcessorNameString'; O = $cpu; N = $cpu.Trim() })
    $main = (Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | Where-Object Name -eq "$GpuName" | Select-Object -First 1).PNPDeviceID   # WMI keeps the real name, so this survives a rename
    foreach ($g in @(Get-PnpDevice -Class Display -PresentOnly -ErrorAction SilentlyContinue | Sort-Object { $_.InstanceId -ne $main }, { $_.InstanceId -notlike 'PCI\*' })) {   # main card first: whole PC presets fill the first box   # the device's FriendlyName: Task Manager and Device Manager pick it up at once (DriverDesc needs a reboot)
        $k = "Registry::HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Enum\$($g.InstanceId)"; $f = "$((Get-ItemProperty $k -ErrorAction SilentlyContinue).FriendlyName)"
        if ($g.FriendlyName) { $r += [pscustomobject]@{ S = 'Graphics card'; K = $k; V = 'FriendlyName'; O = $f; N = $g.FriendlyName } } }
    foreach ($d in @(Get-CimInstance Win32_DiskDrive -ErrorAction SilentlyContinue | Sort-Object Index)) {   # Disk 0 first, as in Task Manager
        $k = "Registry::HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Enum\$($d.PNPDeviceID)"; $n = (Get-ItemProperty $k -ErrorAction SilentlyContinue).FriendlyName
        if ($n) { $r += [pscustomobject]@{ S = 'Drive'; K = $k; V = 'FriendlyName'; O = $n; N = $n } } }
    $r
}
function Get-SpecOrig { $h = @{}; if ($AppSettings.SpecOrig) { $AppSettings.SpecOrig.PSObject.Properties | ForEach-Object { $h[$_.Name] = $_.Value } }; $h }
function Set-SpecName([string]$K, [string]$V, [string]$Name) {
    $keys = if ($K -eq $SpecCpuKey) { @(Get-ChildItem $K).PSPath } else { @($K) }   # each CPU thread has its own copy of the name
    foreach ($k in $keys) {
        if (-not $Name) { Remove-ItemProperty $k $V -ErrorAction SilentlyContinue; continue }   # restoring a name Windows never had
        if ($k -like '*\OEMInformation' -and -not (Test-Path $k)) { New-Item $k -Force -ErrorAction Stop | Out-Null }   # device keys of unplugged parts must never be recreated
        Set-ItemProperty $k $V $Name -ErrorAction Stop
    }
}
if ($AppSettings.SpecCpu -and -not $SelfTest -and -not $ScreenshotDir) { try { Set-SpecName $SpecCpuKey 'ProcessorNameString' $AppSettings.SpecCpu } catch { } }   # boot put the real name back
$SpecCpuPresets = @(   # name as Windows spells it, real cores, real threads: Task Manager shows the true counts, so matching ones are listed first
    @('AMD Ryzen 9 9950X3D 16-Core Processor', 16, 32), @('AMD Ryzen 9 9950X 16-Core Processor', 16, 32), @('AMD Ryzen 9 7950X3D 16-Core Processor', 16, 32), @('AMD Ryzen 9 7950X 16-Core Processor', 16, 32), @('AMD Ryzen 9 5950X 16-Core Processor', 16, 32),
    @('AMD Ryzen 9 9900X3D 12-Core Processor', 12, 24), @('AMD Ryzen 9 9900X 12-Core Processor', 12, 24), @('AMD Ryzen 9 7900X3D 12-Core Processor', 12, 24), @('AMD Ryzen 9 7900X 12-Core Processor', 12, 24), @('AMD Ryzen 9 5900X 12-Core Processor', 12, 24),
    @('AMD Ryzen 7 9800X3D 8-Core Processor', 8, 16), @('AMD Ryzen 7 9700X 8-Core Processor', 8, 16), @('AMD Ryzen 7 7800X3D 8-Core Processor', 8, 16), @('AMD Ryzen 7 7700X 8-Core Processor', 8, 16), @('AMD Ryzen 7 5800X3D 8-Core Processor', 8, 16), @('AMD Ryzen 7 5700X3D 8-Core Processor', 8, 16),
    @('AMD Ryzen 5 9600X 6-Core Processor', 6, 12), @('AMD Ryzen 5 7600X 6-Core Processor', 6, 12), @('AMD Ryzen 5 5600X3D 6-Core Processor', 6, 12), @('AMD Ryzen 5 5600X 6-Core Processor', 6, 12),
    @('Intel(R) Core(TM) Ultra 9 285K', 24, 24), @('Intel(R) Core(TM) Ultra 7 265K', 20, 20), @('Intel(R) Core(TM) Ultra 5 245K', 14, 14),
    @('Intel(R) Core(TM) i9-14900K', 24, 32), @('Intel(R) Core(TM) i9-13900K', 24, 32), @('Intel(R) Core(TM) i9-12900K', 16, 24), @('Intel(R) Core(TM) i7-14700K', 20, 28), @('Intel(R) Core(TM) i7-13700K', 16, 24), @('Intel(R) Core(TM) i7-12700K', 12, 20),
    @('Intel(R) Core(TM) i5-14600K', 14, 20), @('Intel(R) Core(TM) i5-13600K', 14, 20), @('Intel(R) Core(TM) i5-14400F', 10, 16), @('Intel(R) Core(TM) i5-12400F', 6, 12),
    @('Intel(R) Core(TM) i9-9900K CPU @ 3.60GHz', 8, 16), @('Intel(R) Core(TM) i7-9700K CPU @ 3.60GHz', 8, 8)
)
function Get-CpuPresets([int]$Cores, [int]$Threads) {   # every chip; the ones with this PC's cores and threads first, above a '-' separator
    $m = @($SpecCpuPresets | Where-Object { $_[1] -eq $Cores -and $_[2] -eq $Threads } | ForEach-Object { $_[0] })
    $rest = @($SpecCpuPresets | ForEach-Object { $_[0] } | Where-Object { $m -notcontains $_ })
    if ($m) { $m + '-' + $rest } else { $rest }
}
$SpecPresets = @{   # spelled the way each maker's driver / firmware writes them, so they look real in Task Manager
    'Manufacturer' = 'ASUS', 'MSI', 'GIGABYTE', 'ASRock', 'Alienware', 'Dell Inc.', 'HP', 'LENOVO', 'Razer', 'Corsair', 'NZXT', 'Origin PC', 'Maingear', 'CyberPowerPC', 'iBUYPOWER'
    'Model' = 'ROG Strix G16', 'ROG Maximus Z890 Hero', 'MEG Trident X2', 'MAG Infinite S3', 'AORUS Master', 'Alienware Aurora R16', 'OMEN 45L', 'Legion Tower 7i', 'Razer Blade 18', 'Corsair ONE i500', 'NZXT Player: Three', 'Maingear North', 'Origin PC Neuron'
    'Graphics card' = 'NVIDIA GeForce RTX 5090', 'NVIDIA GeForce RTX 5080', 'NVIDIA GeForce RTX 5070 Ti', 'NVIDIA GeForce RTX 5070', 'NVIDIA GeForce RTX 5060 Ti', 'NVIDIA GeForce RTX 4090', 'NVIDIA GeForce RTX 4080 SUPER', 'NVIDIA GeForce RTX 4070 Ti SUPER',
        'AMD Radeon RX 9070 XT', 'AMD Radeon RX 9070', 'AMD Radeon RX 7900 XTX', 'Intel(R) Arc(TM) B580 Graphics'
    'Drive' = 'Samsung SSD 9100 PRO 4TB', 'Samsung SSD 990 PRO 2TB', 'Samsung SSD 990 PRO 4TB', 'WD_BLACK SN8100 2TB', 'WD_BLACK SN850X 2TB', 'Crucial T705 2TB', 'Kingston FURY Renegade 2TB', 'Seagate FireCuda 540 2TB'
}
$SpecBuilds = [ordered]@{   # fills the first box of each kind; nothing changes until Apply
    'Best gaming PC' = @{ Manufacturer = 'Origin PC'; Model = 'Origin PC Neuron'; Processor = 'AMD Ryzen 9 9950X3D 16-Core Processor'; 'Graphics card' = 'NVIDIA GeForce RTX 5090'; Drive = 'Samsung SSD 9100 PRO 4TB' }
    'Mid PC' = @{ Manufacturer = 'CyberPowerPC'; Model = 'Gamer Xtreme VR'; Processor = 'AMD Ryzen 5 7600X 6-Core Processor'; 'Graphics card' = 'NVIDIA GeForce RTX 5060 Ti'; Drive = 'Kingston NV2 1TB' }
    'Trash PC' = @{ Manufacturer = 'Acer'; Model = 'Aspire XC-704'; Processor = 'Intel(R) Celeron(R) CPU N4020 @ 1.10GHz'; 'Graphics card' = 'Intel(R) UHD Graphics 600'; Drive = 'ST500DM002-1BD142' }
}
function Set-SpecBuild([string]$Name) {
    $set = $SpecBuilds[$Name]; $done = @{}
    foreach ($tb in @($script:SpecBoxes)) { $k = $tb.Tag.S; if ($set[$k] -and -not $done[$k]) { $tb.Text = $set[$k]; $done[$k] = 1 } }
}
foreach ($n in $SpecBuilds.Keys) {
    $b = New-Object Windows.Controls.Button; $b.Content = $n; $b.Tag = $n; $b.Style = $Window.FindResource('Ghost'); $b.Margin = '0,0,8,8'
    $b.Add_Click({ Set-SpecBuild $this.Tag; Set-Status "$($this.Tag) names filled in. Click Apply to use them." }); [void]$ui.SpecBuilds.Children.Add($b)
}
function Show-Specs {
    $ui.SpecsList.Children.Clear(); $script:SpecParts = @(Get-SpecParts); $orig = Get-SpecOrig; $script:SpecBoxes = @()
    $cpu = @(Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue)
    $SpecPresets['Processor'] = Get-CpuPresets ($cpu | Measure-Object NumberOfCores -Sum).Sum ($cpu | Measure-Object NumberOfLogicalProcessors -Sum).Sum
    foreach ($grp in ($script:SpecParts | Group-Object S)) {
        $sp = New-Object Windows.Controls.StackPanel
        [void]$sp.Children.Add([HT.Theme]::Parse("<TextBlock xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Text='$(ConvertTo-XmlText $grp.Name.ToUpper())' FontSize='11' FontWeight='SemiBold' Foreground='#FF4A62' Margin='0,0,0,6'/>"))
        foreach ($p in $grp.Group) {
            $real = $orig["$($p.K)|$($p.V)"]; $had = $orig.ContainsKey("$($p.K)|$($p.V)")
            $tb = New-Object Windows.Controls.TextBox; $tb.Text = $p.N; $tb.Tag = $p; $tb.Height = 32; $tb.Padding = '10,0'; $tb.MaxLength = 120
            $tb.ToolTip = if ($had -and $real -ne $p.N) { "Real name: $(if ($real) { $real } else { 'none (Windows had no name here)' })" } else { 'Type a new name or pick a preset, then Apply' }
            $items = [ordered]@{}; foreach ($n in $SpecPresets[$p.S]) { $items[$n] = { $this.Tag.Text = "$($this.Header)" } }
            $pb = New-Object Windows.Controls.Button; $pb.Content = 'Presets'; $pb.Style = $Window.FindResource('Ghost'); $pb.Margin = '8,0,0,0'; $pb.ContextMenu = New-Menu $tb $items
            $pb.ToolTip = if ($p.S -eq 'Processor' -and $SpecPresets['Processor'] -contains '-') { 'The ones above the line have the same cores and threads as your processor, so Task Manager matches' } else { 'Pick a name, then Apply' }
            $pb.Add_Click({ $this.ContextMenu.PlacementTarget = $this; $this.ContextMenu.IsOpen = $true })
            $row = New-Object Windows.Controls.DockPanel; $row.Margin = '0,3'; [Windows.Controls.DockPanel]::SetDock($pb, 'Right'); [void]$row.Children.Add($pb); [void]$row.Children.Add($tb)
            [void]$sp.Children.Add($row); $script:SpecBoxes += $tb
        }
        $b = New-Object Windows.Controls.Border; $b.Style = $Window.FindResource('Card'); $b.Margin = '0,0,0,10'; $b.Child = $sp
        [void]$ui.SpecsList.Children.Add($b)
    }
}
$ui.BtnSpecsApply.Add_Click({
    $orig = Get-SpecOrig; $n = 0; $err = $null
    foreach ($tb in @($script:SpecBoxes)) {
        $p = $tb.Tag; $new = $tb.Text.Trim(); if (-not $new -or $new -ceq $p.N) { continue }
        $id = "$($p.K)|$($p.V)"; if (-not $orig.ContainsKey($id)) { $orig[$id] = $p.O }   # the first change keeps the real name for Restore
        try { Set-SpecName $p.K $p.V $new; $n++; if ($p.K -eq $SpecCpuKey) { Set-AppSetting 'SpecCpu' $new }; Add-History 'specs' "$($p.S) name: $new" 'Applied' } catch { $err = $_.Exception.Message }
    }
    Set-AppSetting 'SpecOrig' ([pscustomobject]$orig); Show-Specs
    if ($err) { Set-Status "Some names could not be changed: $err" $true } elseif ($n) { Set-Status "$n name$(if ($n -ne 1) { 's' }) changed. Reopen Task Manager to see them." } else { Set-Status 'Nothing changed: type a new name first.' }
})
$ui.BtnSpecsReset.Add_Click({
    $orig = Get-SpecOrig; $left = @{}
    foreach ($id in $orig.Keys) { $k, $v = $id -split '\|', 2; try { Set-SpecName $k $v $orig[$id] } catch { if (Test-Path $k) { $left[$id] = $orig[$id] } } }   # a part that is gone needs no restore
    Set-AppSetting 'SpecCpu' $null; Set-AppSetting 'SpecOrig' $(if ($left.Count) { [pscustomobject]$left }); Show-Specs
    if ($orig.Count) { Add-History 'specs' 'Real part names' 'Undone' }
    Set-Status $(if ($left.Count) { "$($left.Count) name(s) could not be restored. Try again, or restart the PC." } elseif ($orig.Count) { 'Real names restored. Reopen Task Manager to see them.' } else { 'Nothing to restore: no names were changed.' })
})
$ui.BtnSpecsTm.Add_Click({ Start-Process taskmgr })

# ---------------------------------------------------------------- stretched resolution
$StretchPresets = @(@(1440, 1080, '4:3 (most popular)'), @(1600, 1200, '4:3'), @(1280, 960, '4:3'), @(1152, 864, '4:3'), @(1024, 768, '4:3'), @(1280, 1024, '5:4'),
    @(1728, 1080, '16:10'), @(1680, 1050, '16:10'), @(1440, 900, '16:10'), @(1600, 900, '16:9'), @(1280, 720, '16:9'))
$StretchFits = [ordered]@{ 'Stretch to fill' = 1; 'Centered (black border)' = 2; 'Let the GPU / monitor decide' = 0 }   # Windows' DMDFO_ values
function Get-StretchFit { $f = $AppSettings.StretchFit; if ($null -ne $f -and [int]$f -in 0, 1, 2) { [int]$f } else { 1 } }
function Get-ModeHz([int]$W, [int]$H) { @([HT.Native]::ListModes() | ForEach-Object { if ($_ -match "^$W x $H @ (\d+) Hz$") { [int]$Matches[1] } } | Sort-Object -Unique -Descending) }
function Get-StretchModes {   # @{ 'WxH' = highest Hz } for the main screen
    $m = @{}; foreach ($x in [HT.Native]::ListModes()) { if ($x -match '^(\d+) x (\d+) @ (\d+) Hz$') { $k = "$($Matches[1])x$($Matches[2])"; if ([int]$Matches[3] -gt [int]$m[$k]) { $m[$k] = [int]$Matches[3] } } }; $m
}
function Get-NativeMode {   # remembered before the first stretch; otherwise the current mode (when not stretched) or the biggest one
    if ("$($AppSettings.NativeMode)" -match '^(\d+)x(\d+)@(\d+)$') { return @([int]$Matches[1], [int]$Matches[2], [int]$Matches[3]) }
    $c = [HT.Native]::CurrentMode(); if ([HT.Native]::CurrentFixed() -ne 1) { return $c }
    $f = @([HT.Native]::ListModes())[0]; if ($f -match '^(\d+) x (\d+) @ (\d+) Hz$') { @([int]$Matches[1], [int]$Matches[2], [int]$Matches[3]) } else { $c }
}
function Show-Stretch {
    $c = [HT.Native]::CurrentMode(); $n = Get-NativeMode; $modes = Get-StretchModes
    $ui.TxtStretchCur.Text = "$($c[0]) x $($c[1]) @ $($c[2]) Hz$(if ([HT.Native]::CurrentFixed() -eq 1 -or $c[0] -ne $n[0]) { '  ·  stretched' })"
    $ui.TxtStretchNative.Text = "Normal: $($n[0]) x $($n[1]) @ $($n[2]) Hz"
    if (-not $script:StretchPick) { $script:StretchPick = @(1440, 1080) }
    $ui.StretchPresets.Children.Clear()
    foreach ($p in @(, @($n[0], $n[1], 'native, full sharpness')) + $StretchPresets) {
        if ($p[2] -notlike 'native*' -and ($p[0] -gt $n[0] -or $p[1] -gt $n[1] -or ($p[0] -eq $n[0] -and $p[1] -eq $n[1]))) { continue }   # the screen can't show more pixels than it has
        $ok = $modes.ContainsKey("$($p[0])x$($p[1])")
        $b = New-Object Windows.Controls.Button; $b.Content = "$($p[0]) x $($p[1])  $($p[2])$(if (-not $ok) { '  (add first)' })"; $b.Tag = @($p[0], $p[1]); $b.Margin = '0,0,8,8'; $b.Padding = '12,6'
        $b.Style = $Window.FindResource($(if ($p[0] -eq $script:StretchPick[0] -and $p[1] -eq $script:StretchPick[1]) { 'Btn' } else { 'Ghost' }))
        $b.Add_Click({ $script:StretchPick = $this.Tag; Show-Stretch }); [void]$ui.StretchPresets.Children.Add($b)
    }
    $ui.TxtStretchW.Text = "$($script:StretchPick[0])"; $ui.TxtStretchH.Text = "$($script:StretchPick[1])"
    $fit = Get-StretchFit; Show-PillRow $ui.StretchFitRow $StretchFits.Keys "$(@($StretchFits.Keys | Where-Object { $StretchFits[$_] -eq $fit })[0])" { Set-AppSetting 'StretchFit' $StretchFits[$this.Tag]; Show-Stretch }
    $hz = @(Get-ModeHz $script:StretchPick[0] $script:StretchPick[1]); if ($script:StretchHz -notin $hz) { $script:StretchHz = $hz | Select-Object -First 1 }
    Show-PillRow $ui.StretchHzRow @($hz | ForEach-Object { "$_ Hz" }) "$($script:StretchHz) Hz" { $script:StretchHz = [int]($this.Tag -replace ' Hz'); Show-Stretch }
    foreach ($b in @($ui.StretchFitRow.Children) + @($ui.StretchHzRow.Children)) { $b.Margin = '0,0,6,6' }
    $k = "$($script:StretchPick[0])x$($script:StretchPick[1])"
    $ui.BtnStretchApply.IsEnabled = $modes.ContainsKey($k)
    $ui.TxtStretchNote.Text = if ($modes.ContainsKey($k)) { "$($script:StretchPick[0]) x $($script:StretchPick[1]) runs at up to $($modes[$k]) Hz on this screen. If you see black bars after applying, open GPU scaling settings: NVIDIA: Adjust desktop size and position > Full-screen, scaling on GPU. AMD: Display > GPU Scaling on, Scaling Mode Full panel." }
        else { "$($script:StretchPick[0]) x $($script:StretchPick[1]) is not in your screen's list yet. Add it as a custom resolution: NVIDIA Control Panel > Change resolution > Customize > Create custom resolution. AMD Software > Display > Custom Resolutions. Then come back and press Refresh (switch pages)." }
    Show-StretchGames
}
function Set-StretchMode([int[]]$M, [int]$Fixed, [int]$Flags) { [HT.Native]::SetScaled($M[0], $M[1], $M[2], $Fixed, $Flags) }
$StretchTimer = New-Object Windows.Threading.DispatcherTimer; $StretchTimer.Interval = [TimeSpan]::FromSeconds(1)
function Stop-StretchKeep([bool]$Keep) {
    $StretchTimer.Stop(); $ui.StretchKeepBar.Visibility = 'Collapsed'
    if (-not $Keep) { [void](Set-StretchMode $script:StretchOld 0 0); Set-Status 'Changed back.' } else { Set-Status 'Stretched resolution kept.' }
    Show-Stretch
}
$StretchTimer.Add_Tick({ $script:StretchLeft--; if ($script:StretchLeft -le 0) { Stop-StretchKeep $false } else { $ui.TxtStretchKeep.Text = "Keep this resolution? Going back in $($script:StretchLeft) s." } })
$ui.BtnStretchKeep.Add_Click({ Stop-StretchKeep $true })
$ui.BtnStretchRevert.Add_Click({ Stop-StretchKeep $false })
$ui.BtnStretchApply.Add_Click({
    $modes = Get-StretchModes; $k = "$($script:StretchPick[0])x$($script:StretchPick[1])"; if (-not $modes.ContainsKey($k)) { return }
    if ([HT.Native]::CurrentFixed() -ne 1 -and -not $AppSettings.NativeMode) { $c = [HT.Native]::CurrentMode(); Set-AppSetting 'NativeMode' "$($c[0])x$($c[1])@$($c[2])" }
    $script:StretchOld = [HT.Native]::CurrentMode()
    $hz = if ($script:StretchHz) { $script:StretchHz } else { $modes[$k] }
    $r = Set-StretchMode @($script:StretchPick[0], $script:StretchPick[1], $hz) (Get-StretchFit) $(if ($ui.SwStretchKeep.IsChecked) { 1 } else { 0 })
    if ($r -ne 0) { Set-Status "Your screen or driver does not accept that mode (code $r)." $true; return }
    Add-History 'stretch' "Stretched resolution $($script:StretchPick[0]) x $($script:StretchPick[1])" 'Applied'
    $script:StretchLeft = 15; $ui.TxtStretchKeep.Text = 'Keep this resolution? Going back in 15 s.'; $ui.StretchKeepBar.Visibility = 'Visible'; $StretchTimer.Start(); Show-Stretch
})
$ui.BtnStretchNative.Add_Click({
    $r = Set-StretchMode (Get-NativeMode) 0 1   # saved, so a stretch that was kept after restart is undone too
    if ($r -ne 0) { Set-Status "Could not switch back (code $r). Use Windows Display settings." $true; return }
    Set-AppSetting 'NativeMode' $null; Add-History 'stretch' 'Normal resolution' 'Undone'; Set-Status 'Back to your normal resolution.'; Show-Stretch
})
$ui.BtnStretchCustom.Add_Click({
    $w = 0; $h = 0
    if (-not [int]::TryParse($ui.TxtStretchW.Text, [ref]$w) -or -not [int]::TryParse($ui.TxtStretchH.Text, [ref]$h) -or $w -lt 640 -or $h -lt 480 -or $w -gt 7680 -or $h -gt 4320) { Set-Status 'Enter a width and height, like 1440 x 1080.' $true; return }
    $script:StretchPick = @($w, $h); Show-Stretch
})
$ui.BtnStretchGpu.Add_Click({
    if ("$GpuName" -match 'NVIDIA') { try { Start-Process 'shell:AppsFolder\NVIDIACorp.NVIDIAControlPanel_56jk63e9ld8a8!NVIDIACorp.NVIDIAControlPanel' -ErrorAction Stop } catch { Set-Status 'Open NVIDIA Control Panel from the Start menu.' $true } }
    elseif ("$GpuName" -match 'AMD|Radeon') { $a = "$env:ProgramFiles\AMD\CNext\CNext\RadeonSoftware.exe"; if (Test-Path $a) { Start-Process $a } else { Set-Status 'Open AMD Software: Adrenalin Edition from the Start menu.' $true } }
    else { Start-Process 'ms-settings:display' }
})
function Get-StretchCfg($Base) {   # a game config entry from $GameCfgs with the picked resolution and black bars off
    $w = "$($script:StretchPick[0])"; $h = "$($script:StretchPick[1])"
    $set = [ordered]@{ ResolutionSizeX = $w; ResolutionSizeY = $h; LastUserConfirmedResolutionSizeX = $w; LastUserConfirmedResolutionSizeY = $h; DesiredScreenWidth = $w; DesiredScreenHeight = $h
        LastUserConfirmedDesiredScreenWidth = $w; LastUserConfirmedDesiredScreenHeight = $h; FullscreenMode = '0'; LastConfirmedFullscreenMode = '0'; PreferredFullscreenMode = '0'; bShouldLetterbox = 'False'; bLastConfirmedShouldLetterbox = 'False' }
    @{ Name = $Base.Name; Proc = $Base.Proc; Fmt = 'ini'; Files = $Base.Files; Set = $set }
}
function Show-StretchGames {
    $ui.StretchGames.Children.Clear()
    foreach ($g in @($GameCfgs | Where-Object { $_.Name -in 'Valorant', 'Fortnite' })) {
        $files = Get-CfgFiles $g; $done = @($files | Where-Object { Test-Path -LiteralPath "$_.hypebak" }).Count
        $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'
        if ($files) {
            [void]$sp.Children.Add((New-Pill "Set $($script:StretchPick[0]) x $($script:StretchPick[1])" $true $g {
                try { $n = Invoke-GameCfg (Get-StretchCfg $this.Tag); Set-Status $(if ($n) { "$($this.Tag.Name): set to $($script:StretchPick[0]) x $($script:StretchPick[1]) fullscreen, black bars off. Apply the stretched resolution here before starting the game." } else { "$($this.Tag.Name) already uses this resolution." }) } catch { Set-Status $_.Exception.Message $true }
                Show-StretchGames }))
            if ($done) { [void]$sp.Children.Add((New-Pill 'Restore' $false $g { try { [void](Undo-GameCfg $this.Tag); Set-Status "$($this.Tag.Name): original settings file put back." } catch { Set-Status $_.Exception.Message $true }; Show-StretchGames })) }
        }
        [void]$ui.StretchGames.Children.Add((New-Card $g.Name $(if ($files) { 'Sets the resolution, fullscreen mode and black bars off in its settings file.' } else { 'Not found: start the game once so it creates its settings file.' }) @($(if ($done) { 'Changed' })) $sp))
    }
    [void]$ui.StretchGames.Children.Add((New-Card 'Counter-Strike 2 and others' 'Set it in game: Video > Aspect ratio 4:3, the same resolution, and Display mode Fullscreen. Then pick "Stretched" in GPU scaling settings (above).' @() $null))
}

# ---------------------------------------------------------------- overclocking
$OcWork = {
    param($smi)
    $r = [ordered]@{}
    try { $c = Get-CimInstance Win32_Processor -Property Name, MaxClockSpeed, NumberOfCores, NumberOfLogicalProcessors -ErrorAction Stop | Select-Object -First 1; $r.Cpu = "$($c.Name)".Trim(); $r.CpuBase = [int]$c.MaxClockSpeed; $r.Cores = [int]$c.NumberOfCores; $r.Threads = [int]$c.NumberOfLogicalProcessors } catch { }
    try { $pp = (Get-Counter '\Processor Information(_Total)\% Processor Performance' -SampleInterval 1 -MaxSamples 1 -ErrorAction Stop).CounterSamples[0].CookedValue; $r.CpuNow = [int]($r.CpuBase * $pp / 100) } catch { }
    try { $m = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction Stop); $r.RamNow = [int]($m | Measure-Object ConfiguredClockSpeed -Minimum).Minimum; $r.RamRated = [int]($m | Measure-Object Speed -Maximum).Maximum; $r.RamType = [int]$m[0].SMBIOSMemoryType; $r.RamParts = (@($m | ForEach-Object { "$($_.PartNumber)".Trim() } | Select-Object -Unique) -join ', ') } catch { }
    if ($smi) {
        $psi = New-Object Diagnostics.ProcessStartInfo($smi, '--query-gpu=name,power.limit,power.default_limit,power.min_limit,power.max_limit,clocks.gr,clocks.max.gr,clocks.mem,clocks.max.mem,temperature.gpu --format=csv,noheader,nounits')
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
        try { $p = [Diagnostics.Process]::Start($psi); $r.Smi = ($p.StandardOutput.ReadToEnd() -split "`n")[0].Trim(); $p.WaitForExit() } catch { }
    }
    ConvertTo-Json $r -Compress
}
function Get-SmiNum([string[]]$F, [int]$I) { $x = 0.0; if ($I -lt $F.Count -and [double]::TryParse($F[$I].Trim(), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$x)) { $x } else { $null } }
function Show-OcResult([string]$Out) {
    $ui.OcBusy.Visibility = 'Collapsed'; $ui.BtnOcRefresh.IsEnabled = $true; $ui.OcList.Children.Clear(); $ui.OcSteps.Children.Clear()
    $r = try { $Out | ConvertFrom-Json } catch { $null }; if (-not $r) { return }; $r.Cpu = Get-RealCpu "$($r.Cpu)"
    $amd = "$($r.Cpu)" -match 'AMD|Ryzen'; $x3d = "$($r.Cpu)" -match 'X3D'; $k = "$($r.Cpu)" -match '\d{4,5}K'
    $cpuLine = "$($r.Cores) cores, $($r.Threads) threads  ·  base $([math]::Round($r.CpuBase / 1000, 2)) GHz$(if ($r.CpuNow) { "  ·  now $([math]::Round($r.CpuNow / 1000, 2)) GHz" })"
    Add-HealthRow $true "$($r.Cpu)" $cpuLine $ui.OcList
    $ddr = @{ 26 = 'DDR4'; 34 = 'DDR5' }[[int]$r.RamType]
    $slow = ($r.RamType -eq 26 -and $r.RamNow -le 2666) -or ($r.RamType -eq 34 -and $r.RamNow -le 4800)
    if ($r.RamNow) { Add-HealthRow (-not $slow) "Memory: $ddr $($r.RamNow) MT/s" $(if ($slow) { "Running at the safe default speed. Your sticks ($($r.RamParts)) are almost surely rated faster: turn on $(if ($amd) { 'EXPO' } else { 'XMP' }) in the BIOS (step 1 below)." } else { "XMP/EXPO is on ($($r.RamParts))." }) $ui.OcList }
    $f = @("$($r.Smi)" -split ',')
    $pl = Get-SmiNum $f 1; $pld = Get-SmiNum $f 2; $plmin = Get-SmiNum $f 3; $plmax = Get-SmiNum $f 4
    if ($f.Count -ge 10) { Add-HealthRow $true "$($f[0].Trim())" "core $(Get-SmiNum $f 5) / max $(Get-SmiNum $f 6) MHz  ·  memory $(Get-SmiNum $f 7) / max $(Get-SmiNum $f 8) MHz  ·  $([math]::Round([double](Get-SmiNum $f 9)))°C" $ui.OcList }
    if ($null -ne $pl -and $null -ne $plmin -and $null -ne $plmax -and $plmax -gt $plmin) {
        $ui.OcPlCard.Visibility = 'Visible'; $script:OcPl = @($pld, $plmin, $plmax)
        $ui.SlOcPl.Minimum = [math]::Floor($plmin); $ui.SlOcPl.Maximum = [math]::Floor($plmax); $ui.SlOcPl.Value = [math]::Round($pl)
        Update-OcPlText
    } else { $ui.OcPlCard.Visibility = 'Collapsed' }
    $steps = @(, @('1. Memory: XMP / EXPO', "Restart into the BIOS (Del or F2 while booting), find $(if ($amd) { 'EXPO (AMD Extreme Memory Profile)' } else { 'XMP (Extreme Memory Profile)' }) and pick Profile 1. Free performance, made for exactly this. $(if (-not $slow) { 'Already on for you.' })", $(if ($slow) { 'Do this first' } else { 'Done' })))
    if ($amd) {
        $steps += , @('2. CPU: Precision Boost Overdrive', "$(if ($x3d) { 'X3D chips gain little from PBO, but Curve Optimizer works: ' } else { '' })In the BIOS, enable PBO, then Curve Optimizer > All Cores > Negative, start at 10. Test, then try 15, 20, 25 or 30. Lower voltage at the same clock = higher boost and less heat. If games crash, go back 5.", $(if ($x3d) { 'Small gain' } else { 'Free 3-8%' }))
    } elseif ($k) {
        $steps += , @('2. CPU: power limits and undervolt', 'K chips can boost higher with raised power limits (PL1/PL2) in the BIOS, if your cooler keeps it under 90 °C. Intel 13th/14th gen: update the BIOS first and keep the Intel Default profile for stability.', 'Advanced')
    } else {
        $steps += , @('2. CPU', 'This CPU is locked for overclocking. Keep it cool and use Aggressive CPU boost (FPS & Performance page): that is the safe headroom.', 'Locked')
    }
    $steps += , @('3. Graphics card: power limit', 'Raise it to the maximum above. The card then holds its top boost clock longer in heavy games. Watch temperatures in Monitor.', 'One click')
    $steps += , @('4. Graphics card: core and memory', 'In MSI Afterburner: core clock +50 MHz steps, memory +200 MHz steps, testing a game after each. Or undervolt: flatten the curve at around 0.9-0.95 V for the same speed with far less heat. Save as a profile and enable "apply at startup".', 'Advanced')
    $steps += , @('5. Test', 'After every change: OCCT or y-cruncher 15+ minutes, then an hour of your hardest game. Crashes, freezes, errors or WHEA warnings mean the last step was too far: go back one.', 'Every step')
    foreach ($st in $steps) { [void]$ui.OcSteps.Children.Add((New-Card $st[0] $st[1] @($st[2]) $null)) }
    $script:OcStepTitles = @($steps | ForEach-Object { $_[0] })
}
function Update-OcPlText { if ($script:OcPl) { $ui.TxtOcPl.Text = "$([int]$ui.SlOcPl.Value) W  ·  default $([int]$script:OcPl[0]) W  ·  range $([int]$script:OcPl[1])-$([int]$script:OcPl[2]) W" } }
$ui.SlOcPl.Add_ValueChanged({ Update-OcPlText })
function Set-GpuPowerLimit([int]$W) {
    if (-not $NvSmi -or -not $script:OcPl -or $W -lt [math]::Floor($script:OcPl[1]) -or $W -gt [math]::Floor($script:OcPl[2])) { Set-Status 'That power limit is outside what your card allows.' $true; return }
    $ui.BtnOcPlApply.IsEnabled = $false; Set-Status "Setting the power limit to $W W..."
    Invoke-Bg { param($o)
        $psi = New-Object Diagnostics.ProcessStartInfo($o.Smi, "-i 0 -pl $($o.W)"); $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $p = [Diagnostics.Process]::Start($psi); $t = $p.StandardOutput.ReadToEnd() + $p.StandardError.ReadToEnd(); $p.WaitForExit(); "$($p.ExitCode)|$($t.Trim())"
    } @{ Smi = $NvSmi; W = $W } { param($out)
        $ui.BtnOcPlApply.IsEnabled = $true; $code, $msg = "$out" -split '\|', 2
        if ($code -eq '0') { Set-Status "Power limit set to $W W (until the PC restarts)."; Add-History 'gpupl' "GPU power limit $W W" 'Applied' } else { Set-Status "NVIDIA refused: $msg" $true }
        Show-Oc
    }
}
$ui.BtnOcPlApply.Add_Click({ Set-GpuPowerLimit ([int]$ui.SlOcPl.Value) })
$ui.BtnOcPlMax.Add_Click({ if ($script:OcPl) { $ui.SlOcPl.Value = [math]::Floor($script:OcPl[2]); Set-GpuPowerLimit ([int]$ui.SlOcPl.Value) } })
$ui.BtnOcPlDef.Add_Click({ if ($script:OcPl) { $ui.SlOcPl.Value = [math]::Round($script:OcPl[0]); Set-GpuPowerLimit ([int]$ui.SlOcPl.Value) } })
function Show-Oc {
    if (-not $ui.OcTools.Children.Count) {
        $links = [ordered]@{ 'MSI Afterburner' = 'https://www.msi.com/Landing/afterburner/graphics-cards'; 'OCCT (stability test)' = 'https://www.ocbase.com/'; 'y-cruncher (stability test)' = 'http://www.numberworld.org/y-cruncher/'; 'HWiNFO (sensors)' = 'https://www.hwinfo.com/download/' }
        if ("$env:PROCESSOR_IDENTIFIER" -match 'AMD') { $links['AMD Ryzen Master'] = 'https://www.amd.com/en/products/software/ryzen-master.html' } else { $links['Intel XTU'] = 'https://www.intel.com/content/www/us/en/download/17881/intel-extreme-tuning-utility-intel-xtu.html' }
        foreach ($k in $links.Keys) { $b = New-Object Windows.Controls.Button; $b.Content = $k; $b.Tag = $links[$k]; $b.Style = $Window.FindResource('Ghost'); $b.Margin = '0,0,8,8'; $b.Add_Click({ Start-Process $this.Tag }); [void]$ui.OcTools.Children.Add($b) }
    }
    $ui.OcBusy.Visibility = 'Visible'; $ui.BtnOcRefresh.IsEnabled = $false
    Invoke-Bg $OcWork $NvSmi { param($out) Show-OcResult $out }
}
$ui.BtnOcRefresh.Add_Click({ Show-Oc })

# ---------------------------------------------------------------- events
$ui.BtnChangeKey.Add_Click({ [void](Request-License 'Enter a new key. If you cancel, your current key stays active.' 'Cancel') })
$Pages = @{ NavUninst = 'PageUninst'; NavRecApps = 'PageRecApps'; NavMacro = 'PageMacro'; NavSpotify = 'PageSpotify'; NavAbout = 'PageAbout'; NavDash = 'PageDash'; NavPerf = 'PagePerf'; NavInput = 'PageInput'; NavNet = 'PageNet'; NavPriv = 'PagePriv'; NavWin = 'PageWin'
            NavClean = 'PageClean'; NavStart = 'PageStart'; NavBoost = 'PageBoost'; NavDebloat = 'PageDebloat'; NavBench = 'PageBench'; NavMon = 'PageMon'; NavSettings = 'PageSettings'
            NavDisplay = 'PageDisplay'; NavPad = 'PagePad'; NavApps = 'PageApps'; NavTools = 'PageTools'; NavFans = 'PageFans'; NavFixer = 'PageFixer'
            NavProfiles = 'PageProfiles'; NavColor = 'PageColor'; NavTasks = 'PageTasks'; NavRec = 'PageRec'; NavMouse = 'PageMouse'; NavKeys = 'PageKeys'
            NavGpu = 'PageGpu'; NavAudio = 'PageAudio'; NavSvc = 'PageSvc'; NavStorage = 'PageStorage'; NavSec = 'PageSec'; NavLib = 'PageLib'; NavFpsTool = 'PageFpsTool'; NavHist = 'PageHist'; NavHwid = 'PageHwid'; NavSpecs = 'PageSpecs'; NavStretch = 'PageStretch'; NavOc = 'PageOc' }
$PageWords = @{ NavUninst = 'uninstall uninstaller remove delete program leftovers revo force registry'; NavTools = 'mp3 mp4 youtube tiktok video audio song music download downloader converter link yt-dlp tools'; NavRecApps = 'recommended apps best browser launcher steam epic discord vencord obs install programs software'; NavMacro = 'macro auto clicker autoclicker anti afk idle kick record play keys mouse'; NavSpotify = 'spotify music song play pause skip next shuffle'; NavAbout = 'about help guide what does every tool explain'; NavFixer = 'repair fix sfc dism bluetooth winsock network reset search start menu sound audio printer'; NavFpsTool = 'overlay fps counter presentmon frame test 1% lows frametime'; NavLib = 'games hub library launch play steam epic riot battle.net config settings file'; NavStorage = 'ssd hdd trim drive disk page file space wear'
    NavSec = 'defender antivirus firewall tpm secure boot exclusion'; NavGpu = 'gpu nvidia amd clocks overclock afterburner pcie power'; NavAudio = 'sound headset headphones volume mixer per app booster eq equalizer bass footsteps loud'
    NavSvc = 'services background'; NavHist = 'history undo log changes'; NavHwid = 'hwid serial number hardware id uuid mac address motherboard disk'; NavSpecs = 'larp specs spec names rename manufacturer maker model oem brand cpu processor gpu graphics card ssd drive task manager fake'; NavStretch = 'stretched stretch res resolution 4:3 1440x1080 black bars native scaling centered refresh rate'; NavOc = 'overclock oc xmp expo pbo undervolt power limit afterburner'; NavClean = 'junk temp cache space'; NavTasks = 'process end task'; NavBench = 'benchmark score report card share'; NavStart = 'boot time startup speed'; NavKeys = 'key tester chatter keyboard'; NavDisplay = 'dead pixel test ufo ghosting motion'; NavColor = 'oled black deep contrast dark mode'; NavMouse = 'polling rate hz dpi acceleration sensitivity converter cm 360 valorant cs2 fortnite r6 siege marvel rivals'
    NavNet = 'ping dns tcp wifi ethernet server region mac address changer spoof'; NavBoost = 'priority'; NavRec = 'recommended best settings'; NavSettings = 'theme color accent alerts setup code customize size scale background hex start page hide' }
foreach ($n in $Pages.Keys) {
    $ui[$n].Add_Checked({
        if ($ui.TxtSearch.Text) { $ui.TxtSearch.Text = '' }   # leaving search puts the cards back
        if ($AppSettings.NavFolded) { Update-NavHidden }   # a page opened from search or a link shows in its folded group
        foreach ($p in @($Pages.Values) + 'PageSys') { $ui[$p].Visibility = 'Collapsed' }
        $page = $ui[$Pages[$this.Name]]
        $page.Visibility = 'Visible'
        if (Test-Fx) {   # fade and rise in; skipped with effects off, so slow PCs switch pages instantly
            $page.BeginAnimation([Windows.UIElement]::OpacityProperty, (New-Object Windows.Media.Animation.DoubleAnimation(0.0, 1.0, (New-Object Windows.Duration([TimeSpan]::FromMilliseconds(180))))))
            if ($page.RenderTransform -isnot [Windows.Media.TranslateTransform]) { $page.RenderTransform = New-Object Windows.Media.TranslateTransform }
            $slide = New-Object Windows.Media.Animation.DoubleAnimation 10, 0, ([TimeSpan]::FromMilliseconds(240)); $slide.EasingFunction = New-Object Windows.Media.Animation.CubicEase -Property @{ EasingMode = 'EaseOut' }
            $page.RenderTransform.BeginAnimation([Windows.Media.TranslateTransform]::YProperty, $slide)
        }
        switch ($this.Name) {
            'NavStart' { Show-Startup; Show-Boot } 'NavBoost' { Show-Boost } 'NavNet' { Show-Dns; Show-Mac } 'NavDebloat' { Show-Debloat }
            'NavClean' { Show-AutoClean; Show-Disk; if (-not $script:CleanScanned) { $script:CleanScanned = $true; Start-Clean $true } } 'NavBench' { Show-Bench (Read-Bench) } 'NavTools' { Update-DlInstalled } 'NavRecApps' { Show-RecApps; Update-DlInstalled } 'NavUninst' { Show-Uninst } 'NavFans' { Show-Fans; Update-DlInstalled } 'NavSettings' { Show-Settings; Show-Customize } 'NavDisplay' { Show-Display } 'NavPad' { $PadTimer.Start() } 'NavApps' { Show-Apps } 'NavInput' { Show-Timer }
            'NavProfiles' { Show-Profiles } 'NavColor' { Show-Color } 'NavSpotify' { Update-Spotify; Show-SpOptions; $SpTimer.Start() } 'NavAbout' { Show-About } 'NavMacro' { Show-Macro; $MacroTimer.Start() } 'NavTasks' { $Tasks.Refresh(); Update-TaskStats; $TaskTimer.Start() }
            'NavMon' { if (-not $script:UpdChecked) { $script:UpdChecked = $true; Start-UpdateCheck } }
            'NavRec' { Show-Rec } 'NavMouse' { Show-Mouse; Show-Sens } 'NavKeys' { Show-FilterKeys } 'NavPerf' { Show-Fps }
            'NavGpu' { Show-Gpu } 'NavAudio' { Show-Audio; Show-Mixer; Show-Eq } 'NavStorage' { if (-not $script:DiskShown) { $script:DiskShown = $true; Show-Storage } } 'NavSec' { if (-not $script:SecShown) { $script:SecShown = $true; Show-Security } }
            'NavLib' { if ($null -eq $script:LibGames) { Start-LibScan } else { Show-Lib }; if (-not $script:CapsShown) { $script:CapsShown = $true; Start-CapScan } } 'NavFpsTool' { Show-FpsTool } 'NavHist' { Show-History } 'NavHwid' { if (-not $script:HwidItems) { Show-Hwid } } 'NavSpecs' { Show-Specs } 'NavStretch' { Show-Stretch } 'NavOc' { Show-Oc }
        }
    })
}
# sidebar order: right-click > Move to top / up / down; saved as the list of sidebar items (pages by name, headings as "label:TEXT")
$NavPanel = $ui.NavDash.Parent; $NavOrig = @($NavPanel.Children)
function Get-NavKey($C) { if ($C.Name) { $C.Name } else { "label:$($C.Tag)" } }
foreach ($c in $NavOrig) {   # click a group heading to fold it
    if ($c -isnot [Windows.Controls.TextBlock]) { continue }
    $c.Add_MouseLeftButtonUp({ $f = @(@($AppSettings.NavFolded) | Where-Object { $_ }); $g = "$($this.Tag)"
        Set-AppSetting 'NavFolded' @(if ($g -in $f) { $f | Where-Object { $_ -ne $g } } else { $f + $g }); Update-NavHidden })
}
function Set-NavOrder {   # items missing from the saved list (new pages in an update) keep their normal place
    $saved = @(@($AppSettings.NavOrder) | Where-Object { $_ }); $list = New-Object System.Collections.ArrayList
    if ('label:OPTIMIZE' -in $saved -or 'label:TOOLS' -in $saved) { $saved = @() }   # an order saved with the old two groups: start from the new groups
    foreach ($k in $saved) { $c = @($NavOrig | Where-Object { (Get-NavKey $_) -eq $k })[0]; if ($c -and -not $list.Contains($c)) { [void]$list.Add($c) } }
    for ($i = 0; $i -lt $NavOrig.Count; $i++) { if (-not $list.Contains($NavOrig[$i])) { $list.Insert([math]::Min($i, $list.Count), $NavOrig[$i]) } }
    $NavPanel.Children.Clear(); foreach ($c in $list) { [void]$NavPanel.Children.Add($c) }
}
function Move-Nav([string]$Name, [int]$Dir) {   # -1 up, 1 down, -100 to the very top
    $kids = $NavPanel.Children; $nav = $ui[$Name]; $i = $kids.IndexOf($nav)
    $top = 0; while ($top -lt $kids.Count -and $kids[$top] -isnot [Windows.Controls.RadioButton]) { $top++ }
    $j = if ($Dir -eq -100) { $top } else { $j = $i; do { $j += $Dir } while ($j -ge $top -and $j -lt $kids.Count -and $kids[$j].Visibility -ne 'Visible'); $j }   # hidden pages are stepped over
    if ($j -lt $top -or $j -ge $kids.Count -or $j -eq $i) { return }
    $kids.RemoveAt($i); $kids.Insert($j, $nav)
    Set-AppSetting 'NavOrder' @($kids | ForEach-Object { Get-NavKey $_ }); $nav.BringIntoView()
}

# sidebar position: left, right, top or bottom. The window grid gets two extra rows (1 and 3) for a top or bottom bar.
$DockRoot = $ui.Root
foreach ($c in @($DockRoot.Children)) {   # rows 0,1,2 -> 0,2,4
    $r = [Windows.Controls.Grid]::GetRow($c); $e = $r + [Windows.Controls.Grid]::GetRowSpan($c) - 1; $m = @(0, 2, 4)
    [Windows.Controls.Grid]::SetRow($c, $m[$r]); [Windows.Controls.Grid]::SetRowSpan($c, $m[$e] - $m[$r] + 1)
}
$DockRoot.RowDefinitions.Insert(1, (New-Object Windows.Controls.RowDefinition -Property @{ Height = [Windows.GridLength]::Auto }))
$DockRoot.RowDefinitions.Insert(3, (New-Object Windows.Controls.RowDefinition -Property @{ Height = [Windows.GridLength]::Auto }))
$DockSide = @(); $DockMain = @()
foreach ($c in @($DockRoot.Children)) {
    if ([Windows.Controls.Grid]::GetColumnSpan($c) -ne 1) { continue }
    $o = @{ El = $c; Row = [Windows.Controls.Grid]::GetRow($c); Span = [Windows.Controls.Grid]::GetRowSpan($c); Margin = $c.Margin; HA = $c.HorizontalAlignment; VA = $c.VerticalAlignment }
    if ([Windows.Controls.Grid]::GetColumn($c) -eq 0) { $DockSide += $o } else { $DockMain += $o }
}
$script:Dock = 'Left'
function Set-Dock([string]$Side) {
    if ($Side -notin 'Left', 'Right', 'Top', 'Bottom') { $Side = 'Left' }
    $script:Dock = $Side; $bar = $Side -in 'Top', 'Bottom'; $sc = [int]($Side -eq 'Right'); $navRow = if ($Side -eq 'Top') { 1 } else { 3 }
    $DockRoot.ColumnDefinitions[0].Width = if ($Side -eq 'Right') { New-Object Windows.GridLength 1, 'Star' } elseif ($bar) { [Windows.GridLength]::Auto } else { New-Object Windows.GridLength 236 }
    $DockRoot.ColumnDefinitions[1].Width = if ($Side -eq 'Right') { New-Object Windows.GridLength 236 } else { New-Object Windows.GridLength 1, 'Star' }
    foreach ($o in $DockMain) {   # search and window buttons stay in the title row; pages and the status line take the full width under a bar
        $full = $bar -and $o.Row -ne 0
        [Windows.Controls.Grid]::SetColumn($o.El, $(if ($bar) { [int](-not $full) } else { 1 - $sc })); [Windows.Controls.Grid]::SetColumnSpan($o.El, $(if ($full) { 2 } else { 1 }))
    }
    foreach ($o in $DockSide) {
        $c = $o.El; [Windows.Controls.Grid]::SetColumn($c, $sc); [Windows.Controls.Grid]::SetColumnSpan($c, 1); [Windows.Controls.Grid]::SetRow($c, $o.Row); [Windows.Controls.Grid]::SetRowSpan($c, $o.Span)
        $c.Margin = $o.Margin; $c.HorizontalAlignment = $o.HA; $c.VerticalAlignment = $o.VA
        if (-not $bar) { continue }
        switch ($c) {
            { $_ -eq $ui.SideBg -or $_ -eq $ui.NavScroll } { [Windows.Controls.Grid]::SetRow($c, $navRow); [Windows.Controls.Grid]::SetRowSpan($c, 1); [Windows.Controls.Grid]::SetColumnSpan($c, 2) }
            { $_ -eq $ui.NavScroll } { $c.Margin = '48,6,8,6' }
            { $_ -eq $ui.SideGrip } { [Windows.Controls.Grid]::SetRow($c, $navRow); [Windows.Controls.Grid]::SetRowSpan($c, 1); $c.HorizontalAlignment = 'Left'; $c.Margin = '12,0,0,0' }
            { $_ -eq $ui.BtnUpdPill } { [Windows.Controls.Grid]::SetRow($c, 0); [Windows.Controls.Grid]::SetRowSpan($c, 1); [Windows.Controls.Grid]::SetColumn($c, 1); $c.HorizontalAlignment = 'Right'; $c.VerticalAlignment = 'Center'; $c.Margin = '0,0,110,0' }
        }
    }
    $ui.TxtVersion.Visibility = if ($bar) { 'Collapsed' } else { 'Visible' }
    $ui.SideBg.BorderThickness = switch ($Side) { 'Left' { '0,0,1,0' } 'Right' { '1,0,0,0' } 'Top' { '0,0,0,1' } 'Bottom' { '0,1,0,0' } }
    $NavPanel.Orientation = if ($bar) { 'Horizontal' } else { 'Vertical' }
    $ui.NavScroll.VerticalScrollBarVisibility = if ($bar) { 'Disabled' } else { 'Auto' }; $ui.NavScroll.HorizontalScrollBarVisibility = if ($bar) { 'Hidden' } else { 'Disabled' }
    foreach ($c in $NavOrig) {
        if ($c -is [Windows.Controls.TextBlock]) { $c.Visibility = if ($bar) { 'Collapsed' } else { 'Visible' } }
        elseif ($bar) { $c.Margin = '2,0' } else { $c.ClearValue([Windows.FrameworkElement]::MarginProperty) }
    }
    Update-NavHidden   # a top or bottom bar shows every page; folded groups apply on the sides
}
function Save-Dock { if (-not $SelfTest) { Set-AppSetting 'Dock' $script:Dock }; Set-Status "Sidebar moved to the $($script:Dock.ToLower())." }
$ui.NavScroll.Add_PreviewMouseWheel({ if ($script:Dock -in 'Top', 'Bottom') { $this.ScrollToHorizontalOffset($this.HorizontalOffset - $_.Delta); $_.Handled = $true } })   # the wheel scrolls a top or bottom bar sideways
function Get-DockEdge($P) {   # the window edge nearest the mouse
    $w = $DockRoot.ActualWidth; $h = $DockRoot.ActualHeight; $d = @{ Left = $P.X; Right = $w - $P.X; Top = $P.Y; Bottom = $h - $P.Y }
    @($d.Keys | Sort-Object { $d[$_] })[0]
}
$ui.SideGrip.Add_MouseLeftButtonDown({ $script:DockDrag = $true; [void]$this.CaptureMouse(); $_.Handled = $true })
$ui.SideGrip.Add_MouseMove({
    if (-not $script:DockDrag) { return }
    $e = Get-DockEdge ($_.GetPosition($DockRoot)); $pv = $ui.DockPreview; $pv.Visibility = 'Visible'
    $pv.HorizontalAlignment = if ($e -in 'Left', 'Right') { $e } else { 'Stretch' }; $pv.VerticalAlignment = if ($e -in 'Top', 'Bottom') { $e } else { 'Stretch' }
    $pv.Width = if ($e -in 'Left', 'Right') { 236 } else { [double]::NaN }; $pv.Height = if ($e -in 'Top', 'Bottom') { 60 } else { [double]::NaN }
})
$ui.SideGrip.Add_MouseLeftButtonUp({
    if (-not $script:DockDrag) { return }
    $script:DockDrag = $false; $this.ReleaseMouseCapture(); $ui.DockPreview.Visibility = 'Collapsed'
    $e = Get-DockEdge ($_.GetPosition($DockRoot)); if ($e -ne $script:Dock) { Set-Dock $e; Save-Dock; Show-DockPills }
})
$ui.SideGrip.Add_LostMouseCapture({ $script:DockDrag = $false; $ui.DockPreview.Visibility = 'Collapsed' })

# sidebar right-click: start page and hiding; saved size, background and hidden pages apply right away
foreach ($n in $Pages.Keys) {
    $ui[$n].ContextMenu = New-Menu $n ([ordered]@{
        'Sidebar on the left' = { Set-Dock 'Left'; Save-Dock; Show-DockPills }; 'Sidebar on the right' = { Set-Dock 'Right'; Save-Dock; Show-DockPills }; 'Sidebar on top' = { Set-Dock 'Top'; Save-Dock; Show-DockPills }; 'Sidebar at the bottom' = { Set-Dock 'Bottom'; Save-Dock; Show-DockPills }; '-0' = $null
        'Move to top' = { Move-Nav $this.Tag -100 }; 'Move up' = { Move-Nav $this.Tag -1 }; 'Move down' = { Move-Nav $this.Tag 1 }; 'Reset sidebar order' = { Set-AppSetting 'NavOrder' $null; Set-NavOrder; Set-Status 'Sidebar back to its normal order.' }; '-1' = $null
        'Open this page at start' = { Set-AppSetting 'StartPage' $this.Tag; Set-Status "Hype Tweaks now opens on $($ui[$this.Tag].Content)."; Show-Customize }
        'Hide from sidebar' = {
            if ($this.Tag -in 'NavDash', 'NavSettings') { Set-Status 'Dashboard and Settings always stay in the sidebar.' $true; return }
            Set-AppSetting 'HiddenPages' @(@(@($AppSettings.HiddenPages) | Where-Object { $_ }) + $this.Tag | Select-Object -Unique)
            Update-NavHidden; Show-Customize; Set-Status "$($ui[$this.Tag].Content) hidden. Settings > Customize > Show all brings it back." } })
}
if ($Scales.Contains("$($AppSettings.Scale)")) { Set-AppScale $Scales["$($AppSettings.Scale)"] }
Set-Fx (Test-Fx); Set-NavOrder; Set-Dock "$($AppSettings.Dock)"; Update-NavHidden
$ui.BtnCheckUpd.Add_Click({ Start-UpdateCheck })
$ui.BtnOpenWU.Add_Click({ Start-Process 'ms-settings:windowsupdate' })
$ui.BtnDevMgr.Add_Click({ Start-Process 'devmgmt.msc' })
$ui.BtnGpuDriver.Add_Click({
    $url = switch -Regex ("$GpuName") {
        'NVIDIA'        { 'https://www.nvidia.com/en-us/geforce/drivers/'; break }
        'AMD|Radeon'    { 'https://www.amd.com/en/support/download/drivers.html'; break }
        'Intel'         { 'https://www.intel.com/content/www/us/en/support/detect.html'; break }
        default         { 'ms-settings:windowsupdate-optionalupdates' }
    }
    Start-Process $url
})
$Window.Add_SourceInitialized({
    # Windows 11: rounded corners and a red window border (ignored on Windows 10)
    $h = (New-Object Windows.Interop.WindowInteropHelper $Window).Handle
    $round = 2; [void][HT.Native]::DwmSetWindowAttribute($h, 33, [ref]$round, 4)
    $hex = if ([HT.Theme]::Map.ContainsKey('FF2E4A')) { [HT.Theme]::Map['FF2E4A'] } else { 'FF2E4A' }   # the accent color, as Windows wants it: 0x00BBGGRR
    $border = [Convert]::ToInt32($hex.Substring(4, 2) + $hex.Substring(2, 2) + $hex.Substring(0, 2), 16); [void][HT.Native]::DwmSetWindowAttribute($h, 34, [ref]$border, 4)
})
$ui.BtnMin.Add_Click({ $Window.WindowState = 'Minimized' })
$ui.BtnClose.Add_Click({   # X hides to the tray icon by the clock; quit from its right-click menu (or Alt+F4)
    Set-Tray $true; $Window.Hide()
    if (-not $AppSettings.TrayTold) { Set-AppSetting 'TrayTold' $true; if ($script:Tray) { $script:Tray.ShowBalloonTip(4000, $AppName, 'Still running here. Click the icon to open it, right-click > Quit to close it.', [System.Windows.Forms.ToolTipIcon]::None) } }
})
$ui.BtnClose.ToolTip = 'Hide to the tray (to quit: right-click the Hype Tweaks icon by the clock > Quit)'
if ($Minimized) { $Window.WindowState = 'Minimized' }
$Window.Add_StateChanged({ $ui.Root.Margin = New-Object Windows.Thickness($(if ($Window.WindowState -eq 'Maximized') { 7 } else { 0 })) })

foreach ($b in 'BtnRecPerf', 'BtnRecDisplay', 'BtnRecInput', 'BtnRecMouse', 'BtnRecKeys', 'BtnRecNet', 'BtnRecTcp', 'BtnRecPad', 'BtnRecAudio', 'BtnRecDisk', 'BtnRecSvc', 'BtnRecPriv', 'BtnRecWin') {
    $ui[$b].Add_Click({
        $cat = $this.Tag; $set = @($Tweaks | Where-Object { $_.Cat -eq $cat -and $_.Rec })
        $todo = @($set | Where-Object { -not (Test-Tweak $_) }); if (-not $todo) { Set-Status 'Everything recommended here is already on.'; return }
        if ($AppSettings.Confirm -and (Show-Dialog "Apply $($todo.Count) recommended tweak(s)?" ((($todo | ForEach-Object { "$([char]0x2022) $($_.Title)" }) -join "`n") + "`n`nEach one is backed up and has its own Undo.") @('Apply', 'Cancel') 'question') -ne 'Apply') { return }
        Invoke-TweakSet $set
    })
}

$ui.BtnOptimize.Add_Click({
    $n = @($Tweaks | Where-Object { $_.Rec -and -not (Test-Tweak $_) }).Count
    if ($n -eq 0) { Set-Status 'All recommended optimizations are already active.'; return }
    if ($script:RestoreRunning) { Set-Status 'A safety restore point is still being created. Try again in a moment.'; return }
    $fresh = $script:LastRestore -and ((Get-Date) - $script:LastRestore).TotalMinutes -lt 60
    $q = $(if ($fresh) { "A restore point was created $([int]((Get-Date) - $script:LastRestore).TotalMinutes) minute(s) ago." } else { 'Hype Tweaks will create a System Restore point first.' }) +
         " Then $n recommended optimizations will be applied.`n`nEvery change is backed up and has its own Undo button.`n`nContinue?"
    if ((Show-Dialog $AppName $q @('Yes', 'No') 'question') -ne 'Yes') { return }
    if ($fresh) { Invoke-TweakSet @($Tweaks | Where-Object { $_.Rec }); return }
    Set-Busy $true 'Creating restore point (this can take a minute)...'
    Invoke-Bg $RestoreWork $null {
        param($out)
        Set-Busy $false; Show-RestoreResult $out
        if ($out -notlike 'OK*') {
            $q = "Could not create a restore point:`n$out`n`nApply the optimizations anyway? (Hype Tweaks still keeps its own backup of every change.)"
            if ((Show-Dialog $AppName $q @('Yes', 'No') 'warn') -ne 'Yes') { Set-Status 'Cancelled.'; return }
        }
        Invoke-TweakSet @($Tweaks | Where-Object { $_.Rec })
    }
})
$ui.BtnRestore.Add_Click({
    Set-Busy $true 'Creating restore point (this can take a minute)...'
    Invoke-Bg $RestoreWork $null { param($out) Set-Busy $false; Show-RestoreResult $out; if ($out -like 'OK*') { Set-Status 'Restore point created.' } else { Set-Status "Restore point failed: $out" $true } }
})
$ui.BtnRevertAll.Add_Click({
    $b = Read-Backup
    $set = @($Tweaks | Where-Object { $b.ContainsKey($_.Id) })
    if (-not $set) { Set-Status 'Nothing to revert. No changes have been made by Hype Tweaks.'; return }
    if ((Show-Dialog $AppName "Restore the original settings for $($set.Count) optimization(s)?" @('Yes', 'No') 'question') -ne 'Yes') { return }
    $fail = @(); foreach ($t in $set) { try { Undo-Tweak $t } catch { $fail += $t.Title } }
    Update-AllSwitches
    if ($fail) { Set-Status "Reverted with errors: $($fail -join ', ')" $true } else { Set-Status "Restored $($set.Count) optimization(s) to original. Restart to fully apply." }
})
$ui.BtnOpenDisplay.Add_Click({ Start-Process 'ms-settings:display-advanced' })
$ui.BtnOpenGraphics.Add_Click({ Start-Process 'ms-settings:display-advancedgraphics' })
$ui.BtnOpenUpdates.Add_Click({ Start-Process 'ms-settings:windowsupdate-optionalupdates' })

$ui.BtnPing.Add_Click({
    $hosts = @($ui.TxtHosts.Text -split '[,\s]+' | Where-Object { $_ -match '^[A-Za-z0-9\.\-:]+$' } | Select-Object -First 8)
    if (-not $hosts) { Set-Status 'Enter at least one host, e.g. 1.1.1.1' $true; return }
    $ui.TxtPingOut.Text = "Pinging $($hosts -join ', ') (10 packets each)..."
    Set-Busy $true 'Running ping test...'
    Invoke-Bg $PingWork @{ Hosts = $hosts; Count = 10 } { param($out) Set-Busy $false 'Ping test finished.'; $ui.TxtPingOut.Text = $out }
})
$ui.BtnDnsBench.Add_Click({
    $servers = [ordered]@{}
    $cur = Get-CurrentDns | Select-Object -First 1
    if ($cur) { $servers['Current'] = $cur }
    foreach ($k in $DnsSets.Keys) { $servers[$k] = $DnsSets[$k][0] }
    $ui.TxtDnsOut.Text = 'Benchmarking DNS servers...'
    Set-Busy $true 'Benchmarking DNS...'
    Invoke-Bg $DnsBenchWork $servers { param($out) Set-Busy $false 'DNS benchmark finished.'; $ui.TxtDnsOut.Text = $out }
})
foreach ($b in 'BtnDns1', 'BtnDns2', 'BtnDns3', 'BtnDns4', 'BtnDns5', 'BtnDns6') {
    $ui[$b].Add_Click({ Set-Dns $this.Tag $(if ($this.Tag -ne 'Auto') { $DnsSets[$this.Tag] }) })
}
$ui.BtnDnsCustom.Add_Click({
    $list = Get-DnsList $ui.TxtDnsCustom.Text
    if (-not $list) { Set-Status 'Enter at least one valid DNS server address, e.g. 1.1.1.1' $true; return }
    Set-Dns ($list -join ', ') $list
})
function Set-SpeedGauge([double]$Mbps) {   # log scale so 10, 100 and 1000 Mbps all move the needle
    $f = [math]::Min(1.0, [math]::Log10(1 + [math]::Max(0, $Mbps)) / 3)
    $ui.SpdArc.Data = Get-Arc 115 125 100 -135 (270 * $f)   # 270-degree dial: lower-left to lower-right
}
function Read-SpeedHistory { if (Test-Path $SpeedFile) { @(Get-Content $SpeedFile -Raw | ConvertFrom-Json | ForEach-Object { $_ }) } else { @() } }
function Show-SpeedHistory {
    $ui.SpdHist.Children.Clear(); $h = @(Read-SpeedHistory)
    $ui.SpdHistBox.Visibility = if ($h) { 'Visible' } else { 'Collapsed' }
    [array]::Reverse($h)
    foreach ($r in $h) {
        $t = New-Object Windows.Controls.TextBlock; $t.Style = $Window.FindResource('Small'); $t.FontFamily = 'Consolas'; $t.Margin = '0,2'
        $t.Text = '{0,-18} {1,8} down {2,8} up {3,6} ms  lag {4,-3} {5}' -f $r.Date, $r.Down, $r.Up, $r.Ping, $r.Grade, $r.Isp
        [void]$ui.SpdHist.Children.Add($t)
    }
}
$SpeedPhases = 'Measuring ping...', 'Download', 'Upload', 'Done'
$SpeedTimer = New-Object Windows.Threading.DispatcherTimer; $SpeedTimer.Interval = [TimeSpan]::FromMilliseconds(100)
$SpeedTimer.Add_Tick({
    $t = $script:SpeedRun; if (-not $t) { $this.Stop(); return }
    if ($t.Phase -ge 0) { $ui.TxtSpdPhase.Text = $SpeedPhases[$t.Phase] }
    if ($t.Phase -in 1, 2) { $ui.TxtSpdLive.Text = '{0:N0}' -f $t.Live; Set-SpeedGauge $t.Live }
    if ($t.Phase -ge 1 -and $ui.TxtSpdPing.Text -eq '...') { $ui.TxtSpdPing.Text = [math]::Round($t.Ping); $ui.TxtSpdJit.Text = "ms, jitter $([math]::Round($t.Jitter, 1))" }
    if ($t.Phase -ge 2 -and $ui.TxtSpdDown.Text -eq '...') { $ui.TxtSpdDown.Text = '{0:N0}' -f $t.Down }
    if ($t.Phase -lt 3) { return }
    $this.Stop(); $script:SpeedRun = $null; $ui.TxtSpeedBtn.Text = 'Start test'
    if ($t.Error -and -not $t.Down) { foreach ($n in 'TxtSpdDown', 'TxtSpdUp', 'TxtSpdPing', 'TxtSpdGrade', 'TxtSpdLive') { $ui[$n].Text = '--' }; Set-SpeedGauge 0; Set-Status "Speed test failed: $($t.Error)" $true; return }
    $loaded = [math]::Max($t.LoadedDown, $t.LoadedUp); $g = Get-LagGrade $t.Ping $loaded
    $ui.TxtSpdUp.Text = '{0:N0}' -f $t.Up; $ui.TxtSpdDown.Text = '{0:N0}' -f $t.Down; $ui.TxtSpdLive.Text = '{0:N0}' -f $t.Down; $ui.TxtSpdPhase.Text = 'Mbps down'; Set-SpeedGauge $t.Down
    $ui.TxtSpdGrade.Text = $g[0]; $ui.TxtSpdLoaded.Text = "ping $([math]::Round($loaded)) ms when busy"
    $ui.TxtSpdSub.Text = "$($g[1]) Used $([math]::Round($t.Used / 1MB)) MB of data."
    $rec = [pscustomobject]@{ Date = (Get-Date).ToString('g'); Down = [math]::Round($t.Down, 1); Up = [math]::Round($t.Up, 1); Ping = [math]::Round($t.Ping); Loaded = [math]::Round($loaded); Grade = $g[0]; Isp = $script:SpeedIsp }
    try { New-Item $DataDir -ItemType Directory -Force | Out-Null; ConvertTo-Json @(@(Read-SpeedHistory) + $rec | Select-Object -Last 15) | Set-Content $SpeedFile -Encoding UTF8 } catch { }
    Show-SpeedHistory
    Set-Status "Speed test: $($rec.Down) Mbps down, $($rec.Up) Mbps up, $($rec.Ping) ms ping, lag under load $($g[0])."
})
$ui.BtnSpeed.Add_Click({
    if ($script:SpeedRun) { $script:SpeedRun.Cancel(); Set-Status 'Speed test stopped.'; return }
    foreach ($n in 'TxtSpdDown', 'TxtSpdUp', 'TxtSpdPing', 'TxtSpdGrade') { $ui[$n].Text = '...' }
    $ui.TxtSpdJit.Text = 'ms'; $ui.TxtSpdLoaded.Text = 'bufferbloat'; $ui.TxtSpdLive.Text = '0'; Set-SpeedGauge 0; $ui.TxtSpeedBtn.Text = 'Stop'
    $ui.TxtSpdSub.Text = 'Testing... keep other downloads and streams closed.'
    $t = New-Object HT.SpeedTest; $script:SpeedRun = $t
    $th = New-Object Threading.Thread ([Threading.ThreadStart][Delegate]::CreateDelegate([Threading.ThreadStart], $t, 'Run_8')); $th.IsBackground = $true; $th.Start()
    $SpeedTimer.Start(); Set-Status 'Running speed test (about 20 s)...'
    if (-not $script:SpeedIsp) {
        Invoke-Bg $SpeedMetaWork $null { param($out) if ($out -like '{*') { $m = $out | ConvertFrom-Json; $script:SpeedIsp = $m.Isp; $ui.TxtSpdServer.Text = "$($m.Isp)  $([char]0xB7)  server: $($m.Server)" } }
    }
})
foreach ($b in 'BtnTimer05', 'BtnTimer1', 'BtnTimerOff') {
    $ui[$b].Add_Click({
        if ($script:TimerHeld) { [void][HT.Native]::SetTimerRes($script:TimerHeld, $false); $script:TimerHeld = 0 }
        $want = [uint32]$this.Tag
        if ($want) { [void][HT.Native]::SetTimerRes($want, $true); $script:TimerHeld = $want }
        Show-Timer
        $tip = if ($want -and [Environment]::OSVersion.Version.Build -ge 22000 -and -not (Test-Tweak ($Tweaks | Where-Object Id -eq 'timerres'))) { '  On Windows 11, also turn on "Global timer resolution" below so games get it too.' }
        Set-Status $(if ($want) { "Timer resolution set to $($want / 10000) ms while $AppName is open.$tip" } else { 'Timer resolution back to the Windows default.' })
    })
}
# fixer: one card per fix, one fix at a time
foreach ($id in $Fixes.Keys) {
    $f = $Fixes[$id]
    $btn = New-Object Windows.Controls.Button
    $btn.Style = $Window.FindResource('Btn'); $btn.Content = 'Run fix'; $btn.Margin = '0'; $btn.Tag = $id
    $btn.Add_Click({
        $script:FixTitle = $title = $Fixes[$this.Tag][0]
        foreach ($c in $ui.FixList.Children) { $c.FindName('Slot').Content.IsEnabled = $false }
        $ui.TxtFixOut.Text = "$title`r`nRunning... (you can keep using the app)"
        Set-Status "Running fix: $title..."
        Invoke-Bg $FixWork @{ Id = $this.Tag; Hidden = ${function:Invoke-Hidden}.ToString() } {
            param($out)
            foreach ($c in $ui.FixList.Children) { $c.FindName('Slot').Content.IsEnabled = $true }
            $ui.TxtFixOut.Text = "$script:FixTitle`r`n$('-' * 44)`r`n$out"
            Set-Status $(if ($out -like 'ERROR*') { "Fix failed: $out" } else { "Fix finished: $script:FixTitle" }) ($out -like 'ERROR*')
        }
    })
    [void]$ui.FixList.Children.Add((New-Card $f[0] $f[1] @($f[2]) $btn))
}
$ui.BtnFlushDns.Add_Click({ Clear-DnsClientCache; Set-Status 'DNS cache flushed.' })

# ---------------------------------------------------------------- boot time: Windows logs each startup's duration (needs admin)
$BootWork = {
    try {
        $ev = Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-Diagnostics-Performance/Operational'; Id = 100 } -MaxEvents 12 -ErrorAction Stop
        ConvertTo-Json @($ev | ForEach-Object { $d = ([xml]$_.ToXml()).Event.EventData.Data; [pscustomobject]@{ Date = $_.TimeCreated.ToString('MMM d'); Ms = [int](($d | Where-Object Name -eq 'BootTime').'#text') } } | Where-Object Ms -gt 0) -Compress
    } catch { '' }
}
function Show-BootResult([string]$Out) {
    $ui.BootBars.Children.Clear()
    $b = @(try { ($Out | ConvertFrom-Json) | ForEach-Object { $_ } } catch { }) | Where-Object { $_ }
    $ui.BootBars.Visibility = if ($b) { 'Visible' } else { 'Collapsed' }
    if (-not $b) { $ui.TxtBoot.Text = "Windows has not recorded any startup times on this PC yet (its boot performance log is empty or turned off). Restart once and check again."; return }
    [array]::Reverse($b)   # oldest first, left to right
    $max = ($b | Measure-Object Ms -Maximum).Maximum; $last = $b[-1].Ms / 1000; $avg = ($b | Measure-Object Ms -Average).Average / 1000
    $ui.TxtBoot.Text = "Last startup took $([math]::Round($last, 1)) s (average of the last $($b.Count): $([math]::Round($avg, 1)) s). Turning off apps below makes the bars shorter after your next restart.$(if ($last -gt 60) { ' Over a minute is slow: switch off apps you do not need right away.' })"
    for ($i = 0; $i -lt $b.Count; $i++) {
        $sec = $b[$i].Ms / 1000; $h = [math]::Max(6, 90 * $b[$i].Ms / $max)
        [void]$ui.BootBars.Children.Add([HT.Theme]::Parse(@"
<StackPanel xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Width='54' Margin='0,0,8,0' VerticalAlignment='Bottom'>
 <TextBlock Text='$([math]::Round($sec))s' HorizontalAlignment='Center' FontSize='11' Foreground='$(if ($i -eq $b.Count - 1) { '#FFFFFF' } else { '#9A9AA2' })' Margin='0,0,0,4'/>
 <Border Height='$h' CornerRadius='6,6,2,2' Background='$(if ($i -eq $b.Count - 1) { '#FF2E4A' } else { '#2A2A2F' })'/>
 <TextBlock Text='$($b[$i].Date)' HorizontalAlignment='Center' FontSize='10.5' Foreground='#7E7E86' Margin='0,4,0,0'/></StackPanel>
"@))
    }
    $script:BootLast = $b
}
function Show-Boot { Invoke-Bg $BootWork $null { param($out) Show-BootResult $out } }

# ---------------------------------------------------------------- mouse polling rate: count raw input reports in 250 ms windows, keep the best
$MPollTimer = New-Object Windows.Threading.DispatcherTimer; $MPollTimer.Interval = [TimeSpan]::FromMilliseconds(250)
function Get-PollSnap([double]$Hz) {   # nearest standard rate when within 15%
    foreach ($r in 125, 250, 500, 1000, 2000, 4000, 8000) { if ([math]::Abs($Hz - $r) -le 0.15 * $r) { return $r } }
    [int]$Hz
}
function Show-MPoll([double]$Hz) {
    $ui.TxtMPoll.Text = if ($Hz -gt 0) { "$(Get-PollSnap $Hz) Hz" } else { '-- Hz' }
    $ui.BarMPoll.Value = if ($Hz -gt 0) { [math]::Max(0, [math]::Log($Hz / 125, 2)) } else { 0 }   # 125 ... 8000 evenly spaced
}
$MPollTimer.Add_Tick({
    $now = [HT.RawMouse]::Count; $hz = ($now - $script:MPoll.Prev) * 4; $script:MPoll.Prev = $now
    if ($hz -gt $script:MPoll.Best) { $script:MPoll.Best = $hz }
    Show-MPoll $hz
    if (((Get-Date) - $script:MPoll.Start).TotalSeconds -lt 5) { return }
    $MPollTimer.Stop(); [HT.RawMouse]::Stop(); $ui.BtnMPoll.IsEnabled = $true; $ui.BtnMPoll.Content = 'Start (5 s)'
    $best = Get-PollSnap $script:MPoll.Best; Show-MPoll $script:MPoll.Best
    $ui.TxtMPollNote.Text = if ($script:MPoll.Best -lt 60) { 'No movement seen. Press Start and keep moving the mouse fast the whole 5 seconds.' }
        elseif ($best -ge 2000) { "$best Hz: a high-end rate. If games stutter, try 1000 Hz in your mouse software: very high rates cost CPU time." }
        elseif ($best -ge 900) { "$best Hz: the gaming standard, 1 ms between reports. Nothing to gain unless your mouse supports more." }
        else { "$best Hz: $([math]::Round(1000 / [math]::Max(1, $best), 1)) ms between reports. Set 1000 Hz in your mouse's software (or its button on the bottom) for smoother, quicker aim." }
})
$ui.BtnMPoll.Add_Click({
    if (-not [HT.RawMouse]::Start($Window)) { Set-Status 'Windows did not allow reading the mouse directly.' $true; return }
    $script:MPoll = @{ Prev = [HT.RawMouse]::Count; Best = 0; Start = Get-Date }
    $ui.BtnMPoll.IsEnabled = $false; $ui.BtnMPoll.Content = 'Move the mouse!'; $ui.TxtMPollNote.Text = 'Move the mouse fast in circles...'; $MPollTimer.Start()
})

# ---------------------------------------------------------------- route tracer: which hop adds the delay
$TraceWork = {
    param($o)
    ${function:Invoke-Hidden} = [scriptblock]::Create($o.Hidden)
    (Invoke-Hidden 'tracert.exe' @('-d', '-w', '800', '-h', '24', $o.Target)) -join "`n"
}
function Read-Trace([string]$Out) {   # tracert lines -> hops with their best time (ms) and address
    foreach ($l in $Out -split '\r?\n') {
        if ($l -notmatch '^\s*(\d+)\s+(.*)$') { continue }
        $n = [int]$Matches[1]; $rest = $Matches[2]
        $t = @([regex]::Matches($rest, '<?(\d+)\s*ms') | ForEach-Object { [int]$_.Groups[1].Value })
        $ip = [regex]::Match($rest, '(\d{1,3}(\.\d{1,3}){3}|[0-9a-fA-F]*:[0-9a-fA-F:]+)\s*$').Groups[1].Value
        [pscustomobject]@{ N = $n; Ms = $(if ($t) { ($t | Measure-Object -Minimum).Minimum } else { $null }); Ip = $ip }
    }
}
function Test-PrivateIp([string]$Ip) { $Ip -match '^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.|fe80:|fd)' }
function Get-LagHop($Hops) {   # the hop where the time jumps by 20+ ms and stays up; $null if none
    $h = @($Hops | Where-Object { $null -ne $_.Ms }); $best = $null; $prev = 0
    for ($i = 0; $i -lt $h.Count; $i++) {
        $jump = $h[$i].Ms - $prev
        $after = @($h | Select-Object -Skip $i | ForEach-Object Ms | Measure-Object -Minimum).Minimum
        if ($jump -ge 20 -and $after -ge $h[$i].Ms - 15 -and (-not $best -or $jump -gt $best.Jump)) { $best = [pscustomobject]@{ Hop = $h[$i]; Jump = $jump } }
        $prev = [math]::Max($prev, $h[$i].Ms)
    }
    if ($best) { $best.Hop }
}
function Show-Trace([string]$Out) {
    $ui.TraceList.Children.Clear()
    $hops = @(Read-Trace $Out); if (-not $hops) { $ui.TxtTrace.Text = 'The trace got no answers. Check the address and your connection.'; return }
    $lag = Get-LagHop $hops; $max = [math]::Max(1, ($hops | Where-Object Ms | Measure-Object Ms -Maximum).Maximum)
    foreach ($x in $hops) {
        $who = if ($x.N -eq 1) { 'Your router' } elseif ($x -eq $hops[-1]) { 'Destination' } elseif (Test-PrivateIp $x.Ip) { 'Your internet provider' } elseif (-not $x.Ip) { 'No answer (normal for some routers)' } else { 'Internet' }
        $isLag = $lag -and $x.N -eq $lag.N
        [void]$ui.TraceList.Children.Add([HT.Theme]::Parse(@"
<Grid xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Margin='0,2'>
 <Grid.ColumnDefinitions><ColumnDefinition Width='34'/><ColumnDefinition Width='150'/><ColumnDefinition Width='210'/><ColumnDefinition/><ColumnDefinition Width='70'/></Grid.ColumnDefinitions>
 <TextBlock Text='$($x.N)' Foreground='#7E7E86'/>
 <TextBlock Grid.Column='1' Text='$(ConvertTo-XmlText $(if ($x.Ip) { $x.Ip } else { '*' }))' FontFamily='Cascadia Mono, Consolas' Foreground='#C9C9CF'/>
 <TextBlock Grid.Column='2' Text='$(ConvertTo-XmlText "$who$(if ($isLag) { '  ·  lag starts here' })")' Foreground='$(if ($isLag) { '#FF4A62' } else { '#9A9AA2' })' FontWeight='$(if ($isLag) { 'SemiBold' } else { 'Normal' })'/>
 <Border Grid.Column='3' Height='6' CornerRadius='3' Background='#1E1E22' VerticalAlignment='Center'><Border HorizontalAlignment='Left' CornerRadius='3' Width='$(if ($x.Ms) { [math]::Round(300 * $x.Ms / $max) } else { 0 })' MaxWidth='300' Background='$(if ($isLag) { '#FF2E4A' } else { '#4A4A52' })'/></Border>
 <TextBlock Grid.Column='4' Text='$(if ($null -ne $x.Ms) { "$($x.Ms) ms" } else { '--' })' HorizontalAlignment='Right' Foreground='#E8EAF0'/></Grid>
"@))
    }
    $ui.TxtTrace.Text = if (-not $lag) { "No hop adds much delay ($($hops.Count) hops). The route to this server looks healthy." }
        elseif ($lag.N -eq 1) { "Your own network adds the delay (+$($lag.Ms) ms at your router). Use a cable instead of Wi-Fi, move closer to the router, or restart it." }
        elseif ((Test-PrivateIp $lag.Ip) -or $lag.N -le 3) { "The delay starts at your internet provider (hop $($lag.N), $($lag.Ms) ms). Restart your modem; if it stays, contact your provider." }
        else { "The delay starts far away (hop $($lag.N), $($lag.Ms) ms), on the way to the server. Not something you can fix at home: try a closer server or region." }
}
$ui.BtnTrace.Add_Click({
    $t = $ui.TxtTraceHost.Text.Trim()
    if ($t -notmatch '^[A-Za-z0-9][A-Za-z0-9.\-:]{0,252}$') { Set-Status 'Enter a server address like 1.1.1.1 or a name like google.com.' $true; return }
    $ui.BtnTrace.IsEnabled = $false; $ui.TraceBusy.Visibility = 'Visible'; $ui.TxtTrace.Text = "Tracing the route to $t (up to a minute)..."; $ui.TraceList.Children.Clear()
    Invoke-Bg $TraceWork @{ Target = $t; Hidden = ${function:Invoke-Hidden}.ToString() } { param($out) $ui.BtnTrace.IsEnabled = $true; $ui.TraceBusy.Visibility = 'Collapsed'; Show-Trace "$out" }
})

# ---------------------------------------------------------------- share report card: a picture of the results for Discord
function New-ReportCard {
    $runs = @(Read-Bench); $fps = @(Read-FpsRuns); $spd = @(Read-SpeedHistory)
    $opt = [int](100 * @($Cards | Where-Object { $_.Sw.IsChecked }).Count / [math]::Max(1, $Cards.Count))
    $tile = { param($label, $big, $small) "<Border Background='#111113' BorderBrush='#26262B' BorderThickness='1' CornerRadius='16' Padding='24,26' Margin='8'><StackPanel><TextBlock Text='$(ConvertTo-XmlText $label)' FontSize='14' FontWeight='Bold' Foreground='#FF4A62'/><TextBlock Text='$(ConvertTo-XmlText $big)' FontSize='44' FontWeight='Bold' Foreground='White' Margin='0,4,0,0'/><TextBlock Text='$(ConvertTo-XmlText $small)' FontSize='15' Foreground='#9A9AA2' TextWrapping='Wrap'/></StackPanel></Border>" }
    $bench = if ($runs) { $lt = Get-BenchTotal $runs[-1]; & $tile 'BENCHMARK' "$lt  $(Get-BenchGrade $lt)" $(if ($runs.Count -gt 1) { $d = (Get-BenchTotal $runs[-1]) - (Get-BenchTotal $runs[0]); "$(if ($d -ge 0) { '+' })$d vs before tweaking" } else { 'first run' }) } else { & $tile 'BENCHMARK' '--' 'not run yet' }
    $f = if ($fps) { $l = $fps[-1]; & $tile "FPS  ·  $($l.Game)" "$($l.Avg)" "1% low $($l.Low1)" } else { & $tile 'FPS' '--' 'no frame test yet' }
    $boot = if ($script:BootLast) { $bl = $script:BootLast; & $tile 'BOOT TIME' "$([math]::Round($bl[-1].Ms / 1000, 1)) s" $(if ($bl.Count -gt 1) { "was $([math]::Round($bl[0].Ms / 1000, 1)) s on $($bl[0].Date)" } else { 'last startup' }) } else { & $tile 'BOOT TIME' '--' 'open Startup Apps first' }
    $net = if ($spd) { $s = $spd[-1]; & $tile 'INTERNET' "$($s.Ping) ms" "$($s.Down) down  ·  $($s.Up) up" } else { & $tile 'INTERNET' '--' 'no speed test yet' }
    $hrs = ($Play.Values | Measure-Object Sec -Sum).Sum
    $x = @"
<Border xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Width='1200' Height='630' Background='#000000'>
 <Grid>
  <Border><Border.Background><RadialGradientBrush Center='1,0' GradientOrigin='1,0' RadiusX='0.9' RadiusY='1.2'><GradientStop Color='#40FF1F3D' Offset='0'/><GradientStop Color='#00FF1F3D' Offset='1'/></RadialGradientBrush></Border.Background></Border>
  <StackPanel Margin='48,40'>
   <Grid><StackPanel Orientation='Horizontal'><Border Width='44' Height='44' CornerRadius='12' Background='#0E0E10' BorderBrush='#3A0D14' BorderThickness='1'><Viewbox Margin='8'><Canvas Width='24' Height='24'><Rectangle Canvas.Left='1' Canvas.Top='8.6' Width='4.4' Height='11.4' RadiusX='1.2' RadiusY='1.2' Fill='White'/><Rectangle Canvas.Left='5' Canvas.Top='12.4' Width='5' Height='3.6' Fill='White'/><Rectangle Canvas.Left='9.6' Canvas.Top='8.6' Width='4.4' Height='11.4' RadiusX='1.2' RadiusY='1.2' Fill='White'/><Rectangle Canvas.Left='8.4' Canvas.Top='4' Width='14.6' Height='3.6' RadiusX='1.2' RadiusY='1.2' Fill='#FF2E4A'/><Rectangle Canvas.Left='15.6' Canvas.Top='4' Width='4.4' Height='16' RadiusX='1.2' RadiusY='1.2' Fill='#FF2E4A'/></Canvas></Viewbox></Border>
     <TextBlock Text='HYPE TWEAKS' FontSize='30' FontWeight='Black' Foreground='White' VerticalAlignment='Center' Margin='14,0,0,0'/><TextBlock Text='  PC REPORT' FontSize='30' FontWeight='Black' Foreground='#FF4A62' VerticalAlignment='Center'/></StackPanel>
    <TextBlock Text='$((Get-Date).ToString('MMMM d, yyyy'))' FontSize='16' Foreground='#7E7E86' HorizontalAlignment='Right' VerticalAlignment='Center'/></Grid>
   <TextBlock Text='$(ConvertTo-XmlText "$CpuName  ·  $GpuName")' FontSize='17' Foreground='#C9C9CF' Margin='0,14,0,18' TextTrimming='CharacterEllipsis'/>
   <UniformGrid Columns='3' Margin='-8,0'>
    $(& $tile 'OPTIMIZED' "$opt%" "$(@($Cards | Where-Object { $_.Sw.IsChecked }).Count) of $($Cards.Count) tweaks on")
    $bench
    $f
    $boot
    $net
    $(& $tile 'GAMING' $(if ($hrs) { Format-Play $hrs } else { '--' }) $(if ($hrs) { "played in $($Play.Count) game(s)" } else { 'no games tracked yet' }))
   </UniformGrid>
  </StackPanel>
  <TextBlock Text='Optimized with Hype Tweaks' FontSize='15' Foreground='#5A5A62' HorizontalAlignment='Right' VerticalAlignment='Bottom' Margin='0,0,48,32'/>
 </Grid></Border>
"@
    [HT.Theme]::Parse($x)
}
$ui.BtnShareCard.Add_Click({
    try {
        if (-not $script:BootLast) { Show-BootResult (& $BootWork) }
        $c = New-ReportCard; $c.Measure([Windows.Size]::new(1200, 630)); $c.Arrange([Windows.Rect]::new(0, 0, 1200, 630)); $c.UpdateLayout()
        $bmp = New-Object Windows.Media.Imaging.RenderTargetBitmap(1200, 630, 96, 96, [Windows.Media.PixelFormats]::Pbgra32); $bmp.Render($c)
        $path = Join-Path ([Environment]::GetFolderPath('Desktop')) "Hype Tweaks report $(Get-Date -Format 'yyyy-MM-dd').png"
        $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder; $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
        $fs = [IO.File]::Create($path); try { $enc.Save($fs) } finally { $fs.Close() }
        [Windows.Clipboard]::SetImage($bmp)
        Set-Status "Report card copied: paste it in Discord with Ctrl+V. Also saved to your desktop."
    } catch { Set-Status "Could not make the report card: $($_.Exception.Message)" $true }
})

# ---------------------------------------------------------------- sensitivity converter: same cm/360 in every game (yaw = degrees per count at sensitivity 1)
# shortcut: games with one fixed yaw only (PUBG, Battlefield and Rust scale non-linearly; The Finals' yaw is disputed), add more as their yaw is confirmed
# Fortnite: the X sensitivity % shown in game; R6 Siege: with the default multiplier 0.02
$SensGames = [ordered]@{ 'Valorant' = 0.07; 'CS2' = 0.022; 'Apex Legends' = 0.022; 'Fortnite (%)' = 0.005555; 'Overwatch 2' = 0.0066; 'Call of Duty' = 0.0066; 'Marvel Rivals' = 0.017453
    'R6 Siege' = 0.00572958; 'Destiny 2' = 0.0066; 'Titanfall 2' = 0.022; 'Quake Champions' = 0.022; 'TF2' = 0.022 }
function Convert-Sens([double]$Sens, [string]$From, [string]$To) { $Sens * $SensGames[$From] / $SensGames[$To] }
function Get-Cm360([double]$Sens, [string]$Game, [double]$Dpi) { 360 / ($Sens * $SensGames[$Game] * $Dpi) * 2.54 }
function Show-Sens {
    if (-not $script:SensPick) { $script:SensPick = @('Valorant', 'CS2') }
    foreach ($i in 0, 1) {
        $row = @($ui.SensFrom, $ui.SensTo)[$i]
        Show-PillRow $row $SensGames.Keys $script:SensPick[$i] $(if ($i -eq 0) { { $script:SensPick[0] = $this.Tag; Show-Sens } } else { { $script:SensPick[1] = $this.Tag; Show-Sens } })
        foreach ($b in $row.Children) { $b.Margin = '0,0,6,6' }
    }
    $s = 0.0; $d = 0.0
    if (-not [double]::TryParse($ui.TxtSens.Text.Replace(',', '.'), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$s) -or $s -le 0 -or
        -not [double]::TryParse($ui.TxtDpi.Text, [ref]$d) -or $d -le 0) { $ui.TxtSensOut.Text = 'Enter your sensitivity and DPI.'; $ui.TxtSensSub.Text = ''; return }
    $out = Convert-Sens $s $script:SensPick[0] $script:SensPick[1]
    $ui.TxtSensOut.Text = "$($script:SensPick[1]): $([math]::Round($out, 4).ToString([Globalization.CultureInfo]::InvariantCulture))"
    $ui.TxtSensSub.Text = "{0:0.#} cm per full turn (360°) at {1} DPI, the same in both games. eDPI: {2:0}" -f (Get-Cm360 $s $script:SensPick[0] $d), $d, ($s * $d)
}
$ui.TxtSens.Add_TextChanged({ if ($script:SensPick) { Show-Sens } }); $ui.TxtDpi.Add_TextChanged({ if ($script:SensPick) { Show-Sens } })

# ---------------------------------------------------------------- key tester: a key that goes down again within 40 ms of going up is chatter (a worn switch)
function Show-KeyChips {
    $ui.KeyChips.Children.Clear(); $k = $script:KeyTest
    foreach ($n in $k.Order) {
        $bad = $k.Chatter[$n]
        [void]$ui.KeyChips.Children.Add([HT.Theme]::Parse("<Border xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' CornerRadius='7' Padding='10,5' Margin='0,0,6,6' Background='$(if ($bad) { '#3A0D14' } else { '#1C1C1F' })' BorderBrush='$(if ($bad) { '#FF2E4A' } else { '#2E2E33' })' BorderThickness='1'><TextBlock Text='$(ConvertTo-XmlText "$n$(if ($k.Count[$n] -gt 1) { "  x$($k.Count[$n])" })$(if ($bad) { "  chatter x$bad" })")' Foreground='$(if ($bad) { '#FF7A8C' } else { '#E8EAF0' })' FontSize='12.5'/></Border>"))
    }
    $c = @($k.Chatter.Keys).Count
    $ui.TxtKeyTest.Text = if (-not $k.On) { if ($c) { "$c key(s) chattered: they sometimes type twice. Clean under the keycap with compressed air; if it continues, the switch needs replacing (or raise the debounce time in your keyboard's software)." } elseif ($k.Order.Count) { "$($k.Order.Count) keys tested, no chatter. Your keyboard is fine." } else { 'Press Start, then press each key once, slowly.' } }
        else { "Testing: press each key once. $($k.Order.Count) keys so far$(if ($c) { ", $c chattered" }). Press Stop when done." }
}
$Window.Add_PreviewKeyDown({
    $k = $script:KeyTest; if (-not $k -or -not $k.On) { return }
    $n = "$(if ($_.Key -eq 'System') { $_.SystemKey } else { $_.Key })"; $_.Handled = $true   # keys go to the test, not to the app
    if ($_.IsRepeat) { return }
    $now = [Diagnostics.Stopwatch]::GetTimestamp() * 1000.0 / [Diagnostics.Stopwatch]::Frequency
    if ($k.Up.ContainsKey($n) -and ($now - $k.Up[$n]) -lt 40) { $k.Chatter[$n] = 1 + [int]$k.Chatter[$n] }
    if (-not $k.Count.ContainsKey($n)) { $k.Order.Add($n) }
    $k.Count[$n] = 1 + [int]$k.Count[$n]; Show-KeyChips
})
$Window.Add_PreviewKeyUp({ $k = $script:KeyTest; if ($k -and $k.On) { $n = "$(if ($_.Key -eq 'System') { $_.SystemKey } else { $_.Key })"; $k.Up[$n] = [Diagnostics.Stopwatch]::GetTimestamp() * 1000.0 / [Diagnostics.Stopwatch]::Frequency; $_.Handled = $true } })
$ui.BtnKeyTest.Add_Click({
    if ($script:KeyTest -and $script:KeyTest.On) { $script:KeyTest.On = $false; $ui.BtnKeyTest.Content = 'Start'; Show-KeyChips; return }
    $script:KeyTest = @{ On = $true; Up = @{}; Count = @{}; Chatter = @{}; Order = New-Object System.Collections.Generic.List[string] }
    $ui.BtnKeyTest.Content = 'Stop'; [Windows.Input.Keyboard]::ClearFocus(); Show-KeyChips
})

# ---------------------------------------------------------------- screen tests
function Step-DeadPx($W) { $t = $W.Tag; $t.I++; if ($t.I -ge $t.C.Count) { $W.Close() } else { $W.Background = $t.C[$t.I] } }
$ui.BtnDeadPx.Add_Click({
    $w = New-Object Windows.Window -Property @{ WindowStyle = 'None'; ResizeMode = 'NoResize'; WindowState = 'Maximized'; Topmost = $true; Cursor = [Windows.Input.Cursors]::None; Background = 'Black'; ShowInTaskbar = $false }
    $w.Tag = @{ I = 0; C = @('Black', 'White', '#FF0000', '#00FF00', '#0000FF', '#808080') }
    $w.Add_MouseDown({ Step-DeadPx $this }); $w.Add_KeyDown({ if ($_.Key -eq 'Escape') { $this.Close() } else { Step-DeadPx $this } })
    [void]$w.ShowDialog()
})
$ui.BtnUfo.Add_Click({ Start-Process explorer.exe 'https://www.testufo.com/' })

# ---------------------------------------------------------------- Game Hub: recent screenshots and clips (Game Bar, Steam, NVIDIA, Win+PrtScn)
$CapWork = {
    param($steam)
    $dirs = @("$env:USERPROFILE\Videos", "$env:USERPROFILE\Pictures\Screenshots")
    $files = foreach ($d in $dirs) { Get-ChildItem -LiteralPath $d -Recurse -Depth 2 -File -Include *.png, *.jpg, *.mp4 -ErrorAction SilentlyContinue }
    if ($steam) { $files += Get-ChildItem "$steam\userdata\*\760\remote\*\screenshots\*.jpg" -File -ErrorAction SilentlyContinue }
    ConvertTo-Json @($files | Sort-Object LastWriteTime -Descending | Select-Object -First 12 | ForEach-Object { [pscustomobject]@{ Path = $_.FullName; Name = $_.Name; Date = $_.LastWriteTime.ToString('MMM d') } }) -Compress
}
function Start-CapScan {
    $ui.TxtCaps.Text = 'Looking for screenshots and clips...'
    Invoke-Bg $CapWork $(try { ((Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction Stop).SteamPath -replace '/', '\') } catch { '' }) { param($out) Show-Caps $out }
}
function Show-Caps([string]$Out) {
    $ui.CapList.Children.Clear()
    $caps = @(try { ($Out | ConvertFrom-Json) | ForEach-Object { $_ } } catch { }) | Where-Object { $_ }
    $ui.TxtCaps.Text = if ($caps) { 'Your newest captures from Xbox Game Bar, Steam, NVIDIA and Win+PrtScn. Click one to open it.' } else { 'No screenshots or clips found yet. Win+Alt+PrtScn takes a game screenshot; Win+Alt+R records a clip.' }
    foreach ($c in $caps) {
        $vid = $c.Path -match '(?i)\.mp4$'
        $t = [HT.Theme]::Parse(@"
<Border xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml' Width='170' Height='120' Margin='4' CornerRadius='10' Background='#111113' BorderThickness='1' Cursor='Hand' ToolTip='$(ConvertTo-XmlText $c.Name)'>
 <Border.Style><Style TargetType='Border'><Setter Property='BorderBrush' Value='#1F1F23'/><Style.Triggers><Trigger Property='IsMouseOver' Value='True'><Setter Property='BorderBrush' Value='#FF2E4A'/></Trigger></Style.Triggers></Style></Border.Style>
 <Grid><Border x:Name='Img' CornerRadius='9'/>
  <TextBlock Text='$(if ($vid) { '&#xE768;' })' FontFamily='Segoe Fluent Icons, Segoe MDL2 Assets' FontSize='26' Foreground='#CCFFFFFF' HorizontalAlignment='Center' VerticalAlignment='Center'/>
  <Border VerticalAlignment='Bottom' CornerRadius='0,0,9,9' Background='#CC000000' Padding='8,4'><TextBlock Text='$(ConvertTo-XmlText "$($c.Date)  ·  $($c.Name)")' FontSize='10.5' Foreground='#D6D6DC' TextTrimming='CharacterEllipsis'/></Border></Grid></Border>
"@)
        if (-not $vid) { try { $bi = New-Object Windows.Media.Imaging.BitmapImage; $bi.BeginInit(); $bi.UriSource = [uri]$c.Path; $bi.DecodePixelWidth = 340; $bi.CacheOption = 'OnLoad'; $bi.EndInit(); $t.FindName('Img').Background = New-Object Windows.Media.ImageBrush -Property @{ ImageSource = $bi; Stretch = 'UniformToFill' } } catch { } }
        $t.Tag = $c.Path
        $t.Add_MouseLeftButtonUp({ Start-Process explorer.exe "`"$($this.Tag)`"" })
        $t.ContextMenu = New-Menu $c.Path ([ordered]@{ 'Open' = { Start-Process explorer.exe "`"$($this.Tag)`"" }; 'Show in folder' = { Start-Process explorer.exe "/select,`"$($this.Tag)`"" } })
        [void]$ui.CapList.Children.Add($t)
    }
}
$ui.BtnCapRefresh.Add_Click({ Start-CapScan })

# ---------------------------------------------------------------- Game Hub: Steam news per game (public Steam API, no account needed)
$NewsWork = {
    param($ids)
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $r = @{}
    foreach ($id in $ids) {
        try { $n = (Invoke-RestMethod "https://api.steampowered.com/ISteamNews/GetNewsForApp/v2/?appid=$id&count=1&maxlength=1&format=json" -TimeoutSec 6).appnews.newsitems[0]
              if ($n) { $r["$id"] = @{ Title = "$($n.title)"; Url = "$($n.url)"; Date = [int64]$n.date } } } catch { }
    }
    $r | ConvertTo-Json -Compress
}
function Get-SteamId($G) { if ("$($G.Launch)" -match '^steam://rungameid/(\d+)$') { $Matches[1] } }
function Start-NewsScan {
    $ids = @(@($script:LibGames) | ForEach-Object { Get-SteamId $_ } | Where-Object { $_ } | Select-Object -First 40)
    if (-not $ids) { return }
    Invoke-Bg $NewsWork $ids { param($out) $script:News = @{}; try { ($out | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $script:News[$_.Name] = $_.Value } } catch { }; Show-Lib }
}
function Get-GameNews($G) { $id = Get-SteamId $G; if ($id -and $script:News) { $script:News[$id] } }

# ---------------------------------------------------------------- per-game options: "Name|value" lists in settings (Game Mode on/off per game, apps to close per game)
function Get-GameOpt([string]$Key, [string]$Name) { foreach ($x in @($AppSettings[$Key])) { $s = "$x"; $i = $s.LastIndexOf('|'); if ($i -gt 0 -and $s.Substring(0, $i) -eq $Name) { return $s.Substring($i + 1) } } }
function Set-GameOpt([string]$Key, [string]$Name, $Value) {
    $l = @(@($AppSettings[$Key]) | Where-Object { $s = "$_"; $i = $s.LastIndexOf('|'); $i -gt 0 -and $s.Substring(0, $i) -ne $Name })
    if ("$Value") { $l += "$Name|$Value" }
    Set-AppSetting $Key $l
}
function Test-GmFor([string]$Name) { switch ("$(Get-GameOpt 'GmGames' $Name)") { 'on' { $true } 'off' { $false } default { [bool]$AppSettings.GmOn } } }

# ---------------------------------------------------------------- hotkeys (Ctrl+Alt+S / G / O)
function Switch-Stretch {   # returns what it did
    $n = Get-NativeMode; $c = [HT.Native]::CurrentMode()
    if ([HT.Native]::CurrentFixed() -eq 1 -or $c[0] -ne $n[0]) { [void](Set-StretchMode $n 0 0); return 'Normal resolution' }
    $p = if ($script:StretchPick) { $script:StretchPick } else { @(1440, 1080) }; $modes = Get-StretchModes; $k = "$($p[0])x$($p[1])"
    if (-not $modes.ContainsKey($k)) { return "$($p[0]) x $($p[1]) is not available on this screen" }
    if (-not $AppSettings.NativeMode) { Set-AppSetting 'NativeMode' "$($c[0])x$($c[1])@$($c[2])" }
    if ((Set-StretchMode @($p[0], $p[1], $modes[$k]) (Get-StretchFit) 0) -eq 0) { "Stretched $($p[0]) x $($p[1])" } else { 'The screen refused that resolution' }
}
function Show-Toast([string]$Text) { Set-Status $Text; if ($script:Tray) { $script:Tray.ShowBalloonTip(2500, $AppName, $Text, [System.Windows.Forms.ToolTipIcon]::None) } }
function Switch-Gm { Set-AppSetting 'GmOn' (-not $AppSettings.GmOn); $ui.SwGm.IsChecked = [bool]$AppSettings.GmOn; "Auto Game Mode $(if ($AppSettings.GmOn) { 'on' } else { 'off' })" }
function Switch-Overlay { if ($script:Overlay) { Stop-Overlay } else { Start-Overlay }; $ui.SwOverlay.IsChecked = [bool]$script:Overlay; "FPS overlay $(if ($script:Overlay) { 'on' } else { 'off' })" }
# saved as "id|mods+vk" in HotkeyMap; mods are Windows' MOD_ values, which match WPF's ModifierKeys: 1 Alt, 2 Ctrl, 4 Shift, 8 Win
$HotkeyActs = [ordered]@{ '1' = 'Stretched res on / off'; '2' = 'Auto Game Mode on / off'; '3' = 'FPS overlay on / off'; '4' = 'Spotify play / pause'; '5' = 'Spotify next song'; '6' = 'Spotify previous song'; '7' = 'Open / hide Hype Tweaks'; '8' = 'Auto clicker on / off'; '9' = 'Anti-AFK on / off'; '10' = 'Play / stop macro'; '11' = 'Record macro start / stop' }   # string keys: [ordered][int] means position, not key
$HotkeyDefault = @{ 1 = '3+83'; 2 = '3+71'; 3 = '3+79'; 4 = '3+80'; 5 = '3+190'; 6 = '3+188'; 7 = '3+72'; 8 = '3+67'; 9 = '3+65'; 10 = '3+77'; 11 = '3+82' }   # Ctrl+Alt+S, G, O, P, period, comma, H, C, A, M, R (not arrows: Intel graphics rotate the screen with Ctrl+Alt+arrows)
function Get-Hotkey([int]$Id) { $v = "$(Get-GameOpt 'HotkeyMap' "$Id")"; if ($v -notmatch '^\d+\+\d+$') { $v = $HotkeyDefault[$Id] }; $m, $k = $v -split '\+'; @([int]$m, [int]$k) }
function Format-Hotkey([int]$Mods, [int]$Vk) {
    $k = "$([Windows.Input.KeyInterop]::KeyFromVirtualKey($Vk))" -replace '^D(\d)$', '$1' -replace '^NumPad', 'Num ' -replace '^Oem', ''
    (@(if ($Mods -band 2) { 'Ctrl' }; if ($Mods -band 1) { 'Alt' }; if ($Mods -band 4) { 'Shift' }; if ($Mods -band 8) { 'Win' }) + $k) -join '+'
}
function Set-Hotkeys([bool]$On) {
    foreach ($id in $HotkeyActs.Keys) { [HT.Hotkeys]::Remove($id) }
    if (-not $On) { return }
    $bad = @(foreach ($id in $HotkeyActs.Keys) { $h = Get-Hotkey $id; if (-not [HT.Hotkeys]::Add($Window, $id, $h[0], $h[1])) { Format-Hotkey $h[0] $h[1] } })
    if ($bad) { Set-Status "Another app (or Windows) already uses $($bad -join ', '); pick other keys in Settings." $true }
}
function Show-Hotkeys {
    $ui.HotkeyRows.Children.Clear()
    foreach ($id in $HotkeyActs.Keys) {
        $h = Get-Hotkey $id; $g = New-Object Windows.Controls.Grid; $g.Margin = '0,0,0,6'
        $t = New-Object Windows.Controls.TextBlock; $t.Text = $HotkeyActs["$id"]; $t.VerticalAlignment = 'Center'; $t.Foreground = '#C9C9CF'; [void]$g.Children.Add($t)
        $b = New-Object Windows.Controls.Button; $b.Tag = $id; $b.HorizontalAlignment = 'Right'; $b.Padding = '12,4'; $b.Margin = '0'; $b.MinWidth = 120
        $b.Style = $Window.FindResource($(if ($script:HkCapture -eq $id) { 'Btn' } else { 'Ghost' }))
        $b.Content = if ($script:HkCapture -eq $id) { 'Press keys...' } else { Format-Hotkey $h[0] $h[1] }
        $b.Add_Click({ $script:HkCapture = $this.Tag; Set-Hotkeys $false; Show-Hotkeys; [void]$Window.Focus() })   # off while picking, so the old keys reach the app
        $b.ContextMenu = New-Menu $id ([ordered]@{ 'Reset to default' = { Set-GameOpt 'HotkeyMap' "$($this.Tag)" ''; $script:HkCapture = $null; Set-Hotkeys ($AppSettings.Hotkeys -ne $false); Show-Hotkeys } })
        [void]$g.Children.Add($b); [void]$ui.HotkeyRows.Children.Add($g)
    }
}
function Set-HotkeyFromKey([int]$Id, [int]$Mods, [int]$Vk) {   # '' when saved, else why not
    if (-not $Mods -and ([Windows.Input.KeyInterop]::KeyFromVirtualKey($Vk) -notmatch '^F\d+$')) { return 'Hold Ctrl, Alt or Shift with the key (or use an F key), so normal typing never sets it off.' }
    foreach ($o in $HotkeyActs.Keys) { if ([int]$o -ne $Id) { $h = Get-Hotkey $o; if ($h[0] -eq $Mods -and $h[1] -eq $Vk) { return "$(Format-Hotkey $Mods $Vk) is already used for $($HotkeyActs["$o"])." } } }
    Set-GameOpt 'HotkeyMap' "$Id" "$Mods+$Vk"; ''
}
$Window.Add_PreviewKeyDown({
    if (-not $script:HkCapture) { return }
    $_.Handled = $true; $k = if ($_.Key -eq 'System') { $_.SystemKey } else { $_.Key }
    if ("$k" -match 'Ctrl|Alt|Shift|Win|^System$|^None$') { return }   # wait for the main key
    $id = $script:HkCapture
    if ($k -eq 'Escape') { $script:HkCapture = $null } else {
        $why = Set-HotkeyFromKey $id ([int][Windows.Input.Keyboard]::Modifiers) ([Windows.Input.KeyInterop]::VirtualKeyFromKey($k))
        if ($why) { Set-Status $why $true; return }
        $script:HkCapture = $null; $h = Get-Hotkey $id; Set-Status "$($HotkeyActs["$id"]): $(Format-Hotkey $h[0] $h[1])"
    }
    Set-Hotkeys ($AppSettings.Hotkeys -ne $false); Show-Hotkeys
})
[HT.Hotkeys]::add_Pressed([Action[int]]{ param($id) try { $t = switch ($id) { 1 { Switch-Stretch } 2 { Switch-Gm } 3 { Switch-Overlay } 4 { Invoke-SpAction 'play' } 5 { Invoke-SpAction 'next' } 6 { Invoke-SpAction 'prev' } 7 { Switch-Window } 8 { Switch-Clicker (-not [HT.Input]::Clicking) 0 } 9 { Switch-Afk (-not [HT.Input]::Afk) } 10 { Switch-Macro } 11 { Switch-Record $false } }; if ($id -in 4..7) { if ($t) { Set-Status $t } } else { Show-Toast $t } } catch { Set-Status $_.Exception.Message $true } })
$ui.SwHotkeys.IsChecked = $AppSettings.Hotkeys -ne $false; Show-Hotkeys
$ui.SwHotkeys.Add_Click({ Set-AppSetting 'Hotkeys' ([bool]$ui.SwHotkeys.IsChecked); Set-Hotkeys ([bool]$ui.SwHotkeys.IsChecked) })

# ---------------------------------------------------------------- tray menu: right-click the icon by the clock
function Update-TrayMenu($M) {
    $M.Items.Clear()
    $add = { param($text, $tag, $click) $i = New-Object System.Windows.Forms.ToolStripMenuItem $text; $i.Tag = $tag; $i.Add_Click($click); [void]$M.Items.Add($i) }
    & $add "Open $AppName" $null { $Window.Show(); $Window.WindowState = 'Normal'; [void]$Window.Activate() }
    $games = @(@(@($script:LibGames) + @(Get-CustomGames)) | Where-Object { $_ -and ($_.Launch -or $_.Exe) } | Sort-Object { if ($Play[$_.Name]) { [datetime]$Play[$_.Name].Last } else { [datetime]::MinValue } } -Descending | Select-Object -First 5)
    if ($games) { [void]$M.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)); foreach ($g in $games) { & $add "Play $($g.Name)" $g { Start-Game $this.Tag } } }
    [void]$M.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    & $add "Auto Game Mode: $(if ($AppSettings.GmOn) { 'on' } else { 'off' })" $null { Show-Toast (Switch-Gm) }
    & $add 'Stretched res on / off' $null { Show-Toast (Switch-Stretch) }
    if (Get-Process Spotify -ErrorAction SilentlyContinue) { [void]$M.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)); & $add 'Spotify: play / pause' $null { [void](Invoke-SpAction 'play') }; & $add 'Spotify: next song' $null { [void](Invoke-SpAction 'next') } }
    & $add "FPS overlay: $(if ($script:Overlay) { 'on' } else { 'off' })" $null { Show-Toast (Switch-Overlay) }
    [void]$M.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    & $add "Quit $AppName" $null { $Window.Close() }
}

# ---------------------------------------------------------------- Discord status (Rich Presence through the Discord app on this PC)
$DiscordAppId = '1584380841558024274'   # the Discord application ID (discord.com/developers > New Application); empty = feature hidden
# Discord shows images straight from a web link: the logo lives in the GitHub repo; a Steam game shows its own cover with the logo as the small badge
$DiscordLogo = 'https://raw.githubusercontent.com/stayhypedordie/HypeTweaks/main/assets/discord-logo.png'
function Get-DiscordArt([string]$Game) {
    $id = if ($Game) { Get-SteamId (@($script:LibGames) | Where-Object { $_.Name -eq $Game } | Select-Object -First 1) }
    if ($id) { @{ large_image = "https://cdn.cloudflare.steamstatic.com/steam/apps/$id/header.jpg"; large_text = $Game; small_image = $DiscordLogo; small_text = $AppName } }
    else { @{ large_image = $DiscordLogo; large_text = $AppName } }
}
function Update-Discord {
    if (-not $DiscordAppId -or -not $AppSettings.Discord) { if ([HT.Discord]::Connected) { [HT.Discord]::Close() }; $script:DiscordLast = $null; return }
    if (-not [HT.Discord]::Connected) {
        if ($script:DiscordTry -and ((Get-Date) - $script:DiscordTry).TotalSeconds -lt 30) { return }   # Discord closed: try again every 30 s
        $script:DiscordTry = Get-Date; $script:DiscordLast = $null
        [HT.Discord]::Start($DiscordAppId); return   # the status is sent on the next tick, once connected
    }
    $s = $script:GameNow; $playing = $s -and -not $s.Pending
    $opt = [int](100 * @($Cards | Where-Object { $_.Sw.IsChecked }).Count / [math]::Max(1, $Cards.Count))
    $start = if ($playing) { $s.Start } else { $script:AppStart }
    # status_display_type 2: Discord's status line says "Playing <details>", so it names the game itself (no game registration in Discord needed)
    $act = @{ type = 0; status_display_type = $(if ($playing) { 2 } else { 0 }); details = $(if ($playing) { $s.Name } else { 'Tuning my PC' }); state = "PC $opt% optimized$(if ($playing) { ' · Hype Tweaks' })"
        timestamps = @{ start = [int64]([DateTimeOffset]$start).ToUnixTimeSeconds() }; assets = Get-DiscordArt $(if ($playing) { $s.Name }) }
    $key = "$($act.details)|$($act.state)|$($act.assets.large_image)"; if ($key -eq $script:DiscordLast) { return }   # Discord allows few updates: send only changes
    if ([HT.Discord]::Send((@{ cmd = 'SET_ACTIVITY'; args = @{ pid = $PID; activity = $act }; nonce = [guid]::NewGuid().ToString() } | ConvertTo-Json -Depth 6 -Compress))) { $script:DiscordLast = $key }
}
$AppStart = Get-Date
$DiscordTimer = New-Object Windows.Threading.DispatcherTimer; $DiscordTimer.Interval = [TimeSpan]::FromSeconds(5); $DiscordTimer.Add_Tick({ Update-Discord })
$ui.SwDiscord.IsChecked = [bool]$AppSettings.Discord
if (-not $DiscordAppId) { $ui.SwDiscord.IsEnabled = $false; $ui.TxtDiscord.Text = 'Coming soon: show what you play and your optimization score on your Discord profile.' }
$ui.SwDiscord.Add_Click({ Set-AppSetting 'Discord' ([bool]$ui.SwDiscord.IsChecked); $script:DiscordTry = $null; Update-Discord; Set-Status $(if ($ui.SwDiscord.IsChecked) { 'Discord status on. Discord must be open on this PC.' } else { 'Discord status off.' }) })
$Window.Add_Closed({ $DiscordTimer.Stop(); [HT.Discord]::Close() })

# ---------------------------------------------------------------- cloud backup: tweaks and settings saved with the license key (license server /sync)
$CloudKeys = 'Accent', 'Scale', 'TileSize', 'Fx', 'StretchGames', 'CustomGames', 'GmOn', 'GmPower', 'GmUpd', 'GmClose', 'GmCloseList', 'GmSum', 'GmGames', 'GmCloseFor', 'OvItems', 'HiddenPages', 'StartPage', 'Hotkeys', 'Discord', 'AutoUpdate', 'Restore', 'Confirm', 'Alerts'
$CloudWork = {
    param($o)
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $w = New-Object Net.WebClient; $w.Headers['Content-Type'] = 'application/json'; $w.Encoding = [Text.Encoding]::UTF8
        $w.UploadString("$($o.Url)/sync/$($o.Op)", (@{ key = $o.Key; pc = $o.Pc; data = $o.Data } | ConvertTo-Json -Compress))
    } catch [Net.WebException] { $r = $_.Exception.Response; "ERR:$(if ($r) { [int]$r.StatusCode } else { 0 })" } catch { 'ERR:0' }
}
function Get-CloudMessage([string]$Out) {
    switch -Regex ($Out) { '^ERR:404' { 'Cloud backup is not switched on yet on the server. Try again after the next update.'; break } '^ERR:403' { 'Cloud backup only works on the PC your key is locked to.'; break } '^ERR:4' { 'The server refused the backup (it may be too big).'; break } '^ERR' { 'Could not reach the server. Check your connection.' } }
}
function Start-Cloud([string]$Op, $Data, [scriptblock]$Done) {
    if (-not $LockOn -or -not $License) { Set-Status 'Cloud backup needs an activated key.' $true; return }
    $ui.BtnCloudPut.IsEnabled = $false; $ui.BtnCloudGet.IsEnabled = $false
    $script:CloudDone = $Done
    Invoke-Bg $CloudWork @{ Url = $LockUrl; Op = $Op; Key = $License.Canon; Pc = Get-PcId; Data = $Data } { param($out)
        $ui.BtnCloudPut.IsEnabled = $true; $ui.BtnCloudGet.IsEnabled = $true
        $err = Get-CloudMessage "$out"; if ($err) { Set-Status $err $true; return }
        & $script:CloudDone "$out" }
}
$ui.BtnCloudPut.Add_Click({
    $set = @{}; foreach ($k in $CloudKeys) { if ($null -ne $AppSettings[$k]) { $set[$k] = $AppSettings[$k] } }
    Start-Cloud 'put' (@{ v = 1; code = Get-SetupCode; settings = $set; date = (Get-Date).ToString('s') } | ConvertTo-Json -Depth 4 -Compress) { param($out) Set-AppSetting 'CloudDate' (Get-Date).ToString('g'); $ui.TxtCloud.Text = "Backed up $($AppSettings.CloudDate)."; Set-Status 'Tweaks and settings backed up to the cloud.' }
})
$ui.BtnCloudGet.Add_Click({
    Start-Cloud 'get' '' { param($out)
        $d = try { (($out | ConvertFrom-Json).data | ConvertFrom-Json) } catch { $null }
        if (-not $d -or $d.v -ne 1) { Set-Status 'There is no backup for this key yet. Press Back up now first.' $true; return }
        if ((Show-Dialog 'Restore from the cloud' "Restore the backup from $($d.date -replace 'T', ' ')? Your Hype Tweaks settings are replaced, then you pick which tweaks to apply." @('Restore', 'Cancel') 'question') -ne 'Restore') { return }
        foreach ($p in $d.settings.PSObject.Properties) { if ($p.Name -in $CloudKeys) { Set-AppSetting $p.Name $p.Value } }   # only known settings: the backup is data, never code
        try { $set = @(Read-SetupCode $d.code); if ($set) { Invoke-SetupImport $set } } catch { Set-Status $_.Exception.Message $true }
        if ((Show-Dialog 'Settings restored' 'Restart Hype Tweaks to use the restored colors, size and layout?' @('Restart now', 'Later') 'success') -eq 'Restart now') { Restart-App }
    }
})
if ($AppSettings.CloudDate) { $ui.TxtCloud.Text = "Saves your tweaks and settings online with your key. Last backup: $($AppSettings.CloudDate)." }

# ---------------------------------------------------------------- volume mixer: every app playing sound on the default device
function Get-MixApps {   # @{ Name; Pids; Vol; Mute; Path } per app (an app's several sessions or processes become one row)
    $rows = [ordered]@{}
    foreach ($l in @([HT.Audio]::Sessions())) {
        $f = $l -split "`t"; $id = [int]$f[0]; $p = $null
        if ($f[3] -eq '1') { $n = 'System sounds' } else {
            $p = Get-Process -Id $id -ErrorAction SilentlyContinue; if (-not $p) { continue }
            $n = if ($f[4] -and $f[4] -notmatch '^@') { $f[4] } elseif ($p.Description) { $p.Description } else { $p.ProcessName }
        }
        if (-not $rows.Contains($n)) { $rows[$n] = @{ Name = $n; Pids = New-Object System.Collections.Generic.List[int]; Vol = [int]$f[1]; Mute = $f[2] -eq '1'; Path = $(try { $p.Path } catch { $null }) } }
        $rows[$n].Pids.Add($id)
    }
    $rows.Values
}
function New-MixRow([string]$Name, $Icon, [int]$Vol, [bool]$Mute, $Tag) {
    $g = [HT.Theme]::Parse(@"
<Grid xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml' Margin='0,6'>
 <Grid.ColumnDefinitions><ColumnDefinition Width='34'/><ColumnDefinition Width='190'/><ColumnDefinition/><ColumnDefinition Width='52'/><ColumnDefinition Width='Auto'/></Grid.ColumnDefinitions>
 <Image x:Name='Ic' Width='22' Height='22' HorizontalAlignment='Left'/>
 <TextBlock Grid.Column='1' Text='$(ConvertTo-XmlText $Name)' Foreground='White' VerticalAlignment='Center' TextTrimming='CharacterEllipsis' Margin='0,0,12,0'/>
 <Slider x:Name='Sl' Grid.Column='2' Minimum='0' Maximum='100' Value='$Vol' SmallChange='1' LargeChange='10' IsSnapToTickEnabled='True' TickFrequency='1' VerticalAlignment='Center'/>
 <TextBlock x:Name='Val' Grid.Column='3' Text='$Vol%' Foreground='#FF4A62' FontWeight='SemiBold' HorizontalAlignment='Right' VerticalAlignment='Center'/>
 <Button x:Name='Mu' Grid.Column='4' FontFamily='Segoe Fluent Icons, Segoe MDL2 Assets' Content='$(if ($Mute) { '&#xE74F;' } else { '&#xE767;' })' Padding='9,5' Margin='12,0,0,0' ToolTip='Mute'/>
</Grid>
"@)
    if ($Icon) { $g.FindName('Ic').Source = $Icon } else { $g.FindName('Ic').Visibility = 'Hidden' }
    $sl = $g.FindName('Sl'); $sl.Tag = $Tag; $mu = $g.FindName('Mu'); $mu.Tag = $Tag; $mu.Style = $Window.FindResource($(if ($Mute) { 'Btn' } else { 'Ghost' }))
    $sl.Add_ValueChanged({ $this.Parent.FindName('Val').Text = "$([int]$this.Value)%"; Set-MixVol $this.Tag ([int]$this.Value) (-1) })
    $mu.Add_Click({ $m = $this.Style -ne $Window.FindResource('Btn'); Set-MixVol $this.Tag (-1) ([int]$m); $this.Style = $Window.FindResource($(if ($m) { 'Btn' } else { 'Ghost' })); $this.Content = if ($m) { [string][char]0xE74F } else { [string][char]0xE767 } })
    $g
}
function Set-MixVol($Tag, [int]$Vol, [int]$Mute) {   # -1 = leave as is; Tag.Pids empty = the master volume
    if (-not $Tag.Pids) { if ($Vol -ge 0) { [void][HT.Audio]::SetVolume($Vol) }; if ($Mute -ge 0) { [void][HT.Audio]::SetMute($Mute -eq 1) }; return }
    foreach ($i in $Tag.Pids) { [void][HT.Audio]::SetApp($i, $Vol, $Mute) }
}
function Show-Mixer {
    $ui.MixList.Children.Clear()
    $d = [HT.Audio]::Default()
    if (-not $d) { [void]$ui.MixList.Children.Add((New-Object Windows.Controls.TextBlock -Property @{ Text = 'No playback device.'; Foreground = '#9A9AA2' })); return }
    [void]$ui.MixList.Children.Add((New-MixRow "Master: $($d[0])" $null ([int]$d[2]) ($d[1] -eq '1') @{ Pids = $null }))
    $apps = @(Get-MixApps)
    foreach ($a in $apps) {
        [void]$ui.MixList.Children.Add((New-MixRow $a.Name $(if ($a.Path) { Get-ExeIcon $a.Path }) $a.Vol $a.Mute @{ Pids = $a.Pids }))
    }
    if (-not $apps) { [void]$ui.MixList.Children.Add((New-Object Windows.Controls.TextBlock -Property @{ Text = 'No apps are playing sound right now. Start a game or music, then press Refresh.'; Foreground = '#9A9AA2'; Margin = '0,6,0,0' })) }
}
$ui.BtnMixRefresh.Add_Click({ Show-Mixer })

# ---------------------------------------------------------------- booster and EQ: the app's own audio engine (HT.EqEngine) takes sound from one device, EQs it and plays it on another
$EqFreqs = 31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000
$EqPresets = [ordered]@{ 'Flat' = @(0, 0, 0, 0, 0, 0, 0, 0, 0, 0); 'Footsteps (FPS)' = @(-4, -4, -3, -2, 0, 2, 4, 5, 3, 0); 'Bass boost' = @(6, 5, 4, 2, 0, 0, 0, 0, 0, 0)
    'Voice / chat' = @(-3, -2, -1, 0, 2, 3, 3, 2, 0, -1); 'Music' = @(3, 2, 1, 0, -1, 0, 1, 2, 3, 3) }
$Eq = New-Object HT.EqEngine
function Initialize-EqGains { if (-not $script:EqGains) { $script:EqGains = @(if ("$($AppSettings.Eq)" -match '^-?\d+(,-?\d+){9}$') { "$($AppSettings.Eq)" -split ',' | ForEach-Object { [int]$_ } } else { $EqPresets['Flat'] }) } }
function Get-EqDevices {   # @{ In = [ordered]label -> @{Id; Loop}; Out = [ordered]label -> id }; playback devices are inputs too ("what plays on" them)
    $in = [ordered]@{}; $out = [ordered]@{}
    foreach ($d in @([HT.EqEngine]::Devices(1))) { $f = $d -split "`t", 2; $in[$f[1]] = @{ Id = $f[0]; Loop = $false } }
    foreach ($d in @([HT.EqEngine]::Devices(0))) { $f = $d -split "`t", 2; $in["What plays on $($f[1])"] = @{ Id = $f[0]; Loop = $true }; $out[$f[1]] = $f[0] }
    @{ In = $in; Out = $out }
}
function Get-EqPick($Map, [string]$Id) { @($Map.Keys | Where-Object { $v = $Map[$_]; "$(if ($v -is [hashtable]) { "$($v.Id)|$($v.Loop)" } else { $v })" -eq $Id }) | Select-Object -First 1 }
function Save-Eq { Set-AppSetting 'Eq' (@($script:EqGains) -join ','); Set-AppSetting 'EqBoost' ([int]$ui.SlBoost.Value) }
function Update-EqSound { Initialize-EqGains; $Eq.Set([double[]]@($script:EqGains), [double]$(if ($ui.EqBands.Children.Count) { $ui.SlBoost.Value } else { [int]$AppSettings.EqBoost })) }
function Start-EqEngine {   # '' when running, else why not
    $Eq.Stop(); if (-not $AppSettings.EqOn) { return '' }
    $d = Get-EqDevices; $in = @($d.In.Values | Where-Object { "$($_.Id)|$($_.Loop)" -eq $AppSettings.EqIn })[0]; $out = @($d.Out.Values | Where-Object { $_ -eq $AppSettings.EqOut })[0]
    if (-not $in -or -not $out) { return 'Pick where the sound comes from and where you want to hear it.' }
    if ($in.Loop -and $in.Id -eq $out) { return 'The input and the output are the same device: that would echo forever. Pick a different output.' }
    Update-EqSound
    if (-not $Eq.Start($in.Id, $in.Loop, $out)) { return "The EQ could not start: $($Eq.Error)" }
    ''
}
$EqTimer = New-Object Windows.Threading.DispatcherTimer; $EqTimer.Interval = [TimeSpan]::FromMilliseconds(400); $EqTimer.Add_Tick({ $EqTimer.Stop(); Save-Eq })   # one settings write after dragging stops
function Set-EqGains($G) {
    $script:EqGains = @($G); $script:EqLoading = $true
    for ($i = 0; $i -lt 10; $i++) { $ui.EqBands.Children[$i].FindName('Sl').Value = $G[$i] }
    $script:EqLoading = $false; Show-EqPresets; Update-EqSound
}
function Show-EqPresets {
    $now = @($script:EqGains) -join ','; $cur = @($EqPresets.Keys | Where-Object { (@($EqPresets[$_]) -join ',') -eq $now }) | Select-Object -First 1
    Show-PillRow $ui.EqPresets $EqPresets.Keys "$cur" { Set-EqGains $EqPresets[$this.Tag]; Save-Eq; Set-Status "EQ: $($this.Tag)." }
    foreach ($b in $ui.EqPresets.Children) { $b.Margin = '0,0,6,6' }
}
function Show-EqState([string]$Why) {
    $ui.SwEq.IsChecked = [bool]$AppSettings.EqOn
    $ui.TxtEqState.Text = if (-not $AppSettings.EqOn) { 'Off' } elseif ($Eq.Running) { 'On: EQ and booster are working' } else { 'On, but not running' }
    $ui.TxtEq.Text = if ($Why) { $Why } else { 'To EQ a game or music: send it to a device you are not listening on (Voicemod Dummy Output, a virtual cable or your monitor) with the button below, pick "What plays on" that device as the input and your headphones as the output. For your mic: pick the mic as the input. Adds about 30 ms of delay.' }
}
function Show-EqDevices {
    $d = Get-EqDevices; $script:EqDev = $d
    Show-PillRow $ui.EqInRow $d.In.Keys "$(Get-EqPick $d.In $AppSettings.EqIn)" { $v = $script:EqDev.In[$this.Tag]; Set-AppSetting 'EqIn' "$($v.Id)|$($v.Loop)"; Show-EqDevices; Show-EqState (Start-EqEngine) }
    Show-PillRow $ui.EqOutRow $d.Out.Keys "$(Get-EqPick $d.Out $AppSettings.EqOut)" { Set-AppSetting 'EqOut' $script:EqDev.Out[$this.Tag]; Show-EqDevices; Show-EqState (Start-EqEngine) }
    foreach ($b in @($ui.EqInRow.Children) + @($ui.EqOutRow.Children)) { $b.Margin = '0,0,6,6' }
}
function Show-Eq {
    Initialize-EqGains
    if (-not $ui.EqBands.Children.Count) {
        for ($i = 0; $i -lt 10; $i++) {
            $f = $EqFreqs[$i]; $lab = if ($f -ge 1000) { "$($f / 1000) kHz" } else { "$f Hz" }
            $row = [HT.Theme]::Parse("<Grid xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml' Margin='0,2,18,2'><Grid.ColumnDefinitions><ColumnDefinition Width='60'/><ColumnDefinition/><ColumnDefinition Width='52'/></Grid.ColumnDefinitions><TextBlock Text='$lab' Foreground='#C9C9CF' VerticalAlignment='Center'/><Slider x:Name='Sl' Grid.Column='1' Minimum='-12' Maximum='12' SmallChange='1' LargeChange='3' IsSnapToTickEnabled='True' TickFrequency='1' VerticalAlignment='Center'/><TextBlock x:Name='Val' Grid.Column='2' Foreground='#FF4A62' FontWeight='SemiBold' HorizontalAlignment='Right' VerticalAlignment='Center'/></Grid>")
            $sl = $row.FindName('Sl'); $sl.Tag = $i
            $sl.Add_ValueChanged({ $this.Parent.FindName('Val').Text = '{0:+0;-0;0} dB' -f $this.Value; if ($script:EqLoading) { return }; $script:EqGains[$this.Tag] = [int]$this.Value; Show-EqPresets; Update-EqSound; $EqTimer.Stop(); $EqTimer.Start() })
            [void]$ui.EqBands.Children.Add($row)
        }
        $script:EqLoading = $true; $ui.SlBoost.Value = [int]$AppSettings.EqBoost; $script:EqLoading = $false
        $old = "$env:ProgramFiles\EqualizerAPO\config"   # v1.22 wrote an Equalizer APO file: take it out so the sound is not EQ'd twice
        try { if (Test-Path -LiteralPath "$old\HypeTweaks.txt") { Remove-Item -LiteralPath "$old\HypeTweaks.txt" -Force; $c = "$old\config.txt"; if (Test-Path -LiteralPath $c) { [IO.File]::WriteAllText($c, ([IO.File]::ReadAllText($c) -replace '(?m)^\s*Include:\s*HypeTweaks\.txt\s*\r?\n?')) } } } catch { }
    }
    $ui.TxtBoost.Text = "+$([int]$ui.SlBoost.Value) dB"
    Set-EqGains $script:EqGains; Show-EqDevices; Show-EqState ''
}
$ui.SlBoost.Add_ValueChanged({ $ui.TxtBoost.Text = "+$([int]$ui.SlBoost.Value) dB"; if (-not $script:EqLoading) { Update-EqSound; $EqTimer.Stop(); $EqTimer.Start() } })
$ui.SwEq.Add_Click({ Set-AppSetting 'EqOn' ([bool]$ui.SwEq.IsChecked); $why = Start-EqEngine; Show-EqState $why; if ($why) { Set-Status $why $true } })
$ui.BtnAppOut.Add_Click({ Start-Process 'ms-settings:apps-volume'; Set-Status 'In Volume mixer, pick an app and set its Output device to the one you chose as the EQ input.' })
$ui.BtnEqDevRefresh.Add_Click({ Show-EqDevices })
$Window.Add_Closed({ $Eq.Stop() })

# ---------------------------------------------------------------- Spotify: Windows' media controls (the ones behind the volume popup), so no Spotify login is needed
function Wait-WinRt($Op, [type]$T) { $task = $script:AsTask.MakeGenericMethod($T).Invoke($null, @($Op)); if ($task.Wait(1500)) { $task.Result } }
function Initialize-Media {
    if ($null -ne $script:MediaMgr) { return [bool]$script:MediaMgr }
    try {
        Add-Type -AssemblyName System.Runtime.WindowsRuntime
        $script:AsTask = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object { $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' } | Select-Object -First 1
        $script:MgrType = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager, Windows.Media.Control, ContentType = WindowsRuntime]
        $script:PropType = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties, Windows.Media.Control, ContentType = WindowsRuntime]
        $script:StreamType = [Windows.Storage.Streams.IRandomAccessStreamWithContentType, Windows.Storage.Streams, ContentType = WindowsRuntime]
        $script:RepeatType = [Windows.Media.MediaPlaybackAutoRepeatMode, Windows.Media, ContentType = WindowsRuntime]
        $script:AsStream = [System.IO.WindowsRuntimeStreamExtensions].GetMethod('AsStreamForRead', [type[]]@([Windows.Storage.Streams.IInputStream, Windows.Storage.Streams, ContentType = WindowsRuntime]))   # called directly: PowerShell can't match the COM stream to it
        $script:MediaMgr = Wait-WinRt ($script:MgrType::RequestAsync()) $script:MgrType
        if (-not $script:MediaMgr) { $script:MediaMgr = $false }
    } catch { $script:MediaMgr = $false }
    [bool]$script:MediaMgr
}
function Get-SpSession { if (Initialize-Media) { @($script:MediaMgr.GetSessions() | Where-Object { $_.SourceAppUserModelId -match 'Spotify' })[0] } }
function Format-Clock([TimeSpan]$T) { '{0}:{1:00}' -f [int][math]::Floor($T.TotalMinutes), $T.Seconds }
function Update-Spotify {
    if ($ui.PageSpotify.Visibility -ne 'Visible') { $SpTimer.Stop() }
    $s = Get-SpSession; $run = [bool](Get-Process Spotify -ErrorAction SilentlyContinue)
    $ui.BtnSpOpen.Visibility = if ($s) { 'Collapsed' } else { 'Visible' }
    foreach ($e in $ui.SpControls, $ui.SpTimeRow, $ui.SpVolRow, $ui.SpExtra) { $e.Visibility = if ($s) { 'Visible' } else { 'Collapsed' } }
    if (-not $s) {
        $ui.TxtSpState.Text = if (-not (Initialize-Media)) { "THIS WINDOWS VERSION CAN'T SHARE MEDIA CONTROLS" } elseif ($run) { 'SPOTIFY IS OPEN' } else { 'SPOTIFY IS NOT OPEN' }
        $ui.TxtSpTitle.Text = if ($run) { 'Play something in Spotify' } else { 'Open Spotify to control it here' }; $ui.TxtSpArtist.Text = ''; $ui.TxtSpAlbum.Text = ''
        $ui.SpArt.Background = $null; $script:SpKey = $null; return
    }
    $p = Wait-WinRt ($s.TryGetMediaPropertiesAsync()) $script:PropType; $i = $s.GetPlaybackInfo(); $tl = $s.GetTimelineProperties(); $c = $i.Controls
    $playing = "$($i.PlaybackStatus)" -eq 'Playing'
    $ui.TxtSpState.Text = if ($playing) { 'NOW PLAYING' } else { 'PAUSED' }
    if ($p) { $ui.TxtSpTitle.Text = "$($p.Title)"; $ui.TxtSpArtist.Text = "$($p.Artist)"; $ui.TxtSpAlbum.Text = "$($p.AlbumTitle)" }
    $ui.BtnSpPlay.Content = [string][char]$(if ($playing) { 0xE769 } else { 0xE768 })
    $ui.BtnSpPrev.IsEnabled = $c.IsPreviousEnabled; $ui.BtnSpNext.IsEnabled = $c.IsNextEnabled
    $ui.BtnSpShuffle.Visibility = if ($c.IsShuffleEnabled) { 'Visible' } else { 'Collapsed' }; $ui.BtnSpRepeat.Visibility = if ($c.IsRepeatEnabled) { 'Visible' } else { 'Collapsed' }
    $ui.BtnSpShuffle.Style = $Window.FindResource($(if ($i.IsShuffleActive) { 'Btn' } else { 'Ghost' }))
    $rep = "$($i.AutoRepeatMode)"; $ui.BtnSpRepeat.Style = $Window.FindResource($(if ($rep -in 'List', 'Track') { 'Btn' } else { 'Ghost' })); $ui.BtnSpRepeat.Content = [string][char]$(if ($rep -eq 'Track') { 0xE8ED } else { 0xE8EE })
    $len = $tl.EndTime; $pos = $tl.Position
    if ($playing -and $tl.LastUpdatedTime.Year -gt 2000) { $pos += [DateTimeOffset]::Now - $tl.LastUpdatedTime }   # Windows only updates the position now and then
    if ($pos -gt $len) { $pos = $len }; if ($pos -lt [TimeSpan]::Zero) { $pos = [TimeSpan]::Zero }
    $ui.SpTimeRow.Visibility = if ($len.TotalSeconds -gt 0) { 'Visible' } else { 'Collapsed' }; $ui.SlSpPos.IsEnabled = $c.IsPlaybackPositionEnabled
    if (-not $ui.SlSpPos.IsMouseCaptureWithin) { $script:SpLoading = $true; $ui.SlSpPos.Maximum = [math]::Max(1, $len.TotalSeconds); $ui.SlSpPos.Value = $pos.TotalSeconds; $script:SpLoading = $false }
    $ui.TxtSpPos.Text = Format-Clock $pos; $ui.TxtSpLen.Text = Format-Clock $len
    $ids = @(Get-Process Spotify -ErrorAction SilentlyContinue).Id; $vol = @([HT.Audio]::Sessions() | ForEach-Object { $f = $_ -split "`t"; if ([int]$f[0] -in $ids) { [int]$f[1] } })[0]
    $ui.SpVolRow.Visibility = if ($null -ne $vol) { 'Visible' } else { 'Collapsed' }
    if ($null -ne $vol -and -not $ui.SlSpVol.IsMouseCaptureWithin) { $script:SpLoading = $true; $ui.SlSpVol.Value = $vol; $ui.TxtSpVol.Text = "$vol%"; $script:SpLoading = $false }
    $key = "$($p.Title)|$($p.Artist)"
    if ($p -and $key -ne $script:SpKey) {   # album art: only when the song changes
        $script:SpKey = $key; $ui.SpArt.Background = $null
        try {
            $st = Wait-WinRt ($p.Thumbnail.OpenReadAsync()) $script:StreamType
            if ($st) { $ns = $script:AsStream.Invoke($null, @($st)); $ms = New-Object IO.MemoryStream; $ns.CopyTo($ms); $ns.Dispose(); $ms.Position = 0
                $bi = New-Object Windows.Media.Imaging.BitmapImage; $bi.BeginInit(); $bi.StreamSource = $ms; $bi.CacheOption = 'OnLoad'; $bi.EndInit(); $ms.Dispose()
                $ui.SpArt.Background = New-Object Windows.Media.ImageBrush -Property @{ ImageSource = $bi; Stretch = 'UniformToFill' } }
        } catch { }
    }
}
$SpTimer = New-Object Windows.Threading.DispatcherTimer; $SpTimer.Interval = [TimeSpan]::FromSeconds(1); $SpTimer.Add_Tick({ Update-Spotify })
function Invoke-Sp([scriptblock]$Do) { $s = Get-SpSession; if ($s) { try { [void](& $Do $s) } catch { Set-Status "Spotify did not accept that: $($_.Exception.Message)" $true } } }
$ui.BtnSpPlay.Add_Click({ Invoke-Sp { param($s) $s.TryTogglePlayPauseAsync() } })
$ui.BtnSpNext.Add_Click({ Invoke-Sp { param($s) $s.TrySkipNextAsync() } })
$ui.BtnSpPrev.Add_Click({ Invoke-Sp { param($s) $s.TrySkipPreviousAsync() } })
$ui.BtnSpShuffle.Add_Click({ Invoke-Sp { param($s) $s.TryChangeShuffleActiveAsync(-not $s.GetPlaybackInfo().IsShuffleActive) } })
$ui.BtnSpRepeat.Add_Click({ Invoke-Sp { param($s) $n = switch ("$($s.GetPlaybackInfo().AutoRepeatMode)") { 'None' { 'List' } 'List' { 'Track' } default { 'None' } }; $s.TryChangeAutoRepeatModeAsync([Enum]::Parse($script:RepeatType, $n)) } })
$ui.SlSpPos.Add_PreviewMouseLeftButtonUp({ $v = $ui.SlSpPos.Value; Invoke-Sp { param($s) $s.TryChangePlaybackPositionAsync([int64]([TimeSpan]::FromSeconds($v).Ticks)) } })
$ui.SlSpVol.Add_ValueChanged({ $ui.TxtSpVol.Text = "$([int]$ui.SlSpVol.Value)%"; if ($script:SpLoading) { return }; foreach ($id in @(Get-Process Spotify -ErrorAction SilentlyContinue).Id) { [void][HT.Audio]::SetApp($id, [int]$ui.SlSpVol.Value, -1) } })
$ui.BtnSpOpen.Add_Click({ Start-Process explorer.exe 'spotify:'; Set-Status 'Opening Spotify...' })
function Get-SpPos($S) {   # where the song is now: Windows only refreshes the position now and then
    $tl = $S.GetTimelineProperties(); $pos = $tl.Position
    if ("$($S.GetPlaybackInfo().PlaybackStatus)" -eq 'Playing' -and $tl.LastUpdatedTime.Year -gt 2000) { $pos += [DateTimeOffset]::Now - $tl.LastUpdatedTime }
    if ($pos -gt $tl.EndTime) { $pos = $tl.EndTime }; if ($pos -lt [TimeSpan]::Zero) { $pos = [TimeSpan]::Zero }; $pos
}
function Get-SpSong {   # "Title - Artist", or '' when nothing plays
    $s = Get-SpSession; if (-not $s) { return '' }
    $p = Wait-WinRt ($s.TryGetMediaPropertiesAsync()) $script:PropType; if ($p -and $p.Title) { "$($p.Title)$(if ($p.Artist) { " - $($p.Artist)" })" } else { '' }
}
function Invoke-SpAction([string]$A) {   # for hotkeys and the tray: what happened, in words
    $s = Get-SpSession; if (-not $s) { return 'Spotify is not open' }
    switch ($A) { 'play' { [void]$s.TryTogglePlayPauseAsync(); 'Spotify: play / pause' } 'next' { [void]$s.TrySkipNextAsync(); 'Spotify: next song' } 'prev' { [void]$s.TrySkipPreviousAsync(); 'Spotify: previous song' } }
}
function Step-Sp([int]$Sec) { Invoke-Sp { param($s) $s.TryChangePlaybackPositionAsync([int64]((Get-SpPos $s) + [TimeSpan]::FromSeconds($Sec)).Ticks) } }
$ui.BtnSpBack.Add_Click({ Step-Sp -10 }); $ui.BtnSpFwd.Add_Click({ Step-Sp 10 })
$ui.BtnSpFind.Add_Click({ $t = Get-SpSong; if ($t) { Start-Process explorer.exe "spotify:search:$([uri]::EscapeDataString(($t -replace ' - ', ' ')))" } })   # there you can like it or add it to a playlist
$ui.BtnSpLyrics.Add_Click({ $t = Get-SpSong; if ($t) { Start-Process explorer.exe "https://genius.com/search?q=$([uri]::EscapeDataString(($t -replace ' - ', ' ')))" } })
$ui.BtnSpCopy.Add_Click({ $t = Get-SpSong; if ($t) { [Windows.Clipboard]::SetText($t); Set-Status "Copied: $t" } })
# sleep timer
$SpSleeps = [ordered]@{ 'Off' = 0; '15 min' = 15; '30 min' = 30; '45 min' = 45; '1 hour' = 60; '2 hours' = 120 }
$SpSleepTimer = New-Object Windows.Threading.DispatcherTimer; $SpSleepTimer.Interval = [TimeSpan]::FromSeconds(15)
$SpSleepTimer.Add_Tick({
    $left = ($script:SpSleepAt - (Get-Date)).TotalMinutes
    if ($left -gt 0) { $ui.TxtSpSleep.Text = "Pausing Spotify in $([math]::Ceiling($left)) min."; return }
    $SpSleepTimer.Stop(); $script:SpSleepPick = 'Off'; Show-SpOptions
    $s = Get-SpSession; if ($s -and "$($s.GetPlaybackInfo().PlaybackStatus)" -eq 'Playing') { [void]$s.TryPauseAsync(); Set-Status 'Sleep timer: Spotify paused.' }
})
function Show-SpOptions {
    if (-not $script:SpSleepPick) { $script:SpSleepPick = 'Off' }
    Show-PillRow $ui.SpSleepRow $SpSleeps.Keys $script:SpSleepPick {
        $script:SpSleepPick = $this.Tag; $m = $SpSleeps[$this.Tag]
        if ($m) { $script:SpSleepAt = (Get-Date).AddMinutes($m); $SpSleepTimer.Start(); Set-Status "Spotify pauses in $($this.Tag)." } else { $SpSleepTimer.Stop(); Set-Status 'Sleep timer off.' }
        Show-SpOptions }
    if ($script:SpSleepPick -eq 'Off') { $ui.TxtSpSleep.Text = 'Pauses Spotify after a while.' } elseif ($script:SpSleepAt) { $ui.TxtSpSleep.Text = "Pausing Spotify in $([math]::Ceiling(($script:SpSleepAt - (Get-Date)).TotalMinutes)) min." }
    $duck = [int]$AppSettings.SpDuck; $dk = [ordered]@{ 'Off' = 0; '20%' = 20; '35%' = 35; '50%' = 50 }
    Show-PillRow $ui.SpDuckRow $dk.Keys "$(@($dk.Keys | Where-Object { $dk[$_] -eq $duck })[0])" { $v = @{ 'Off' = 0; '20%' = 20; '35%' = 35; '50%' = 50 }[$this.Tag]; Set-AppSetting 'SpDuck' $v; Show-SpOptions; Set-Status $(if ($v) { "Spotify goes down to $v% of its volume while you play." } else { 'Spotify keeps its volume while you play.' }) }
    foreach ($b in @($ui.SpSleepRow.Children) + @($ui.SpDuckRow.Children)) { $b.Margin = '0,0,6,6' }
}
function Set-SpDuck([bool]$On) {   # while a game runs: Spotify to SpDuck% of where it was; back when the game closes
    $ids = @(Get-Process Spotify -ErrorAction SilentlyContinue).Id; if (-not $ids) { return }
    if ($On) {
        if (-not [int]$AppSettings.SpDuck -or $null -ne $script:SpDucked) { return }   # already down: keep the volume to go back to
        $v = @([HT.Audio]::Sessions() | ForEach-Object { $f = $_ -split "`t"; if ([int]$f[0] -in $ids) { [int]$f[1] } })[0]; if ($null -eq $v) { return }
        $script:SpDucked = $v; foreach ($id in $ids) { [void][HT.Audio]::SetApp($id, [int]($v * [int]$AppSettings.SpDuck / 100), -1) }
    } elseif ($null -ne $script:SpDucked) { foreach ($id in $ids) { [void][HT.Audio]::SetApp($id, $script:SpDucked, -1) }; $script:SpDucked = $null }
}

# ---------------------------------------------------------------- Macros: auto clicker, anti-AFK, record and play back
$ClickBtns = [ordered]@{ 'Left' = 0; 'Right' = 1; 'Middle' = 2 }
$AfkModes = [ordered]@{ 'Move the mouse a little' = 0; 'Jump (Space)' = 1; 'Step forward and back (W, S)' = 2 }
$AfkEvery = [ordered]@{ '30 s' = 30; '1 min' = 60; '2 min' = 120; '5 min' = 300 }
$MacroReps = [ordered]@{ 'Once' = 1; '5 times' = 5; '10 times' = 10; 'Loop until stopped' = 0 }
$MacroSpeeds = [ordered]@{ '0.5x' = 0.5; '1x' = 1; '2x' = 2 }
function Get-Pick($Map, $Val, [string]$Def) { $k = @($Map.Keys | Where-Object { "$($Map[$_])" -eq "$Val" })[0]; if ($k) { $k } else { $Def } }
function Get-HkText([int]$Id) { $h = Get-Hotkey $Id; Format-Hotkey $h[0] $h[1] }
function Get-Macros { foreach ($m in @($AppSettings.Macros)) { if ("$m" -match '^([^|]+)\|(.+)$') { [pscustomobject]@{ Name = $Matches[1]; Data = $Matches[2] } } } }
function Get-MacroInfo([string]$Data) { $st = @($Data -split ';'); "$(@($st | Where-Object { $_ -match ',0,\d+$' }).Count) presses, $('{0:0.#}' -f ((($st | ForEach-Object { [int](($_ -split ',')[-1]) }) | Measure-Object -Sum).Sum / 1000)) s" }
function Switch-Window { if ($Window.IsVisible -and $Window.WindowState -ne 'Minimized' -and $Window.IsActive) { Set-Tray $true; $Window.Hide() } else { $Window.Show(); $Window.WindowState = 'Normal'; [void]$Window.Activate() } }
function Switch-Clicker([bool]$On, [int]$Wait) {
    $cps = if ([int]$AppSettings.ClickCps -gt 0) { [int]$AppSettings.ClickCps } else { 10 }
    if ($On) { [HT.Input]::StartClicker([int]$AppSettings.ClickBtn, $cps, $Wait) } else { [HT.Input]::StopClicker() }
    Show-MacroState; if ($On) { "Auto clicker on: $cps clicks a second$(if ($Wait) { ', starting in 3 s' }). $(Get-HkText 8) stops it." } else { 'Auto clicker off' }
}
function Switch-Afk([bool]$On) {
    $sec = if ([int]$AppSettings.AfkSec -gt 0) { [int]$AppSettings.AfkSec } else { 60 }
    if ($On) { [HT.Input]::StartAfk([int]$AppSettings.AfkMode, $sec) } else { [HT.Input]::StopAfk() }
    Show-MacroState; "Anti-AFK $(if ($On) { 'on' } else { 'off' })"
}
function Start-Macro([string]$Name, [int]$Wait) {
    $m = @(Get-Macros | Where-Object { $_.Name -eq $Name })[0]; if (-not $m) { $m = @(Get-Macros)[0] }
    if (-not $m) { return 'Record a macro first (Macros page)' }
    $sp = if ($AppSettings.MacroSpeed) { [double]$AppSettings.MacroSpeed } else { 1 }
    [HT.Input]::Play($m.Data, $(if ($null -ne $AppSettings.MacroRep) { [int]$AppSettings.MacroRep } else { 1 }), $sp, $Wait); Show-MacroState
    "Playing $($m.Name)$(if ($Wait) { ' in 3 s, in the window behind Hype Tweaks' })"
}
function Switch-Macro { if ([HT.Input]::Playing) { [HT.Input]::StopPlay(); Show-MacroState; 'Macro stopped' } else { Start-Macro "$($AppSettings.MacroPick)" 0 } }
function Switch-Record([bool]$FromClick) {
    if (-not [HT.Input]::Recording) { [HT.Input]::StopPlay(); [HT.Input]::StartRecord(); Show-MacroState; return "Recording keys and clicks. $(Get-HkText 11) stops it." }
    $data = [HT.Input]::StopRecord($FromClick); Show-MacroState
    if (-not $data) { return 'Nothing was recorded.' }
    $n = 1; $names = @(Get-Macros | ForEach-Object Name); while ("Macro $n" -in $names) { $n++ }
    Set-AppSetting 'Macros' @(@($AppSettings.Macros | Where-Object { $_ }) + "Macro $n|$data")
    if (-not $AppSettings.MacroPick -or $AppSettings.MacroPick -notin $names) { Set-AppSetting 'MacroPick' "Macro $n" }
    Show-Macro; "Saved Macro $n ($(Get-MacroInfo $data))"
}
function Show-MacroState {
    $on = [HT.Input]::Clicking; $ui.SwClicker.IsChecked = $on; $cps = if ([int]$AppSettings.ClickCps -gt 0) { [int]$AppSettings.ClickCps } else { 10 }
    $ui.TxtClicker.Text = if ($on) { "Clicking $cps times a second" } else { 'Auto clicker is off' }
    $ui.TxtClickerSub.Text = "$(Get-HkText 8) turns it on and off in a game. Clicks wherever the mouse is; the switch here waits 3 s first."
    $a = [HT.Input]::Afk; $ui.SwAfk.IsChecked = $a
    $ui.TxtAfk.Text = if ($a) { "Anti-AFK is on$(if ([HT.Input]::AfkCount) { ": moved $([HT.Input]::AfkCount) time(s)" })" } else { 'Anti-AFK is off' }
    $ui.TxtAfkSub.Text = "Keeps games from kicking you for being idle. Leave the game window in front. $(Get-HkText 9) turns it on and off."
    $ui.BtnMacroRec.Content = if ([HT.Input]::Recording) { 'Stop recording' } else { 'Record new' }
    $ui.TxtMacro.Text = if ([HT.Input]::Recording) { "Recording... $([HT.Input]::RecCount) step(s)" } elseif ([HT.Input]::Playing) { 'Playing a macro' } else { "$(@(Get-Macros).Count) macro(s) saved" }
    $ui.TxtMacroSub.Text = "Records your keys and mouse clicks with their timing (not mouse movement). $(Get-HkText 11) starts and stops recording in a game; $(Get-HkText 10) plays or stops the macro marked HOTKEY."
}
function Show-Macro {
    Show-PillRow $ui.ClickBtnRow $ClickBtns.Keys (Get-Pick $ClickBtns $AppSettings.ClickBtn 'Left') { Set-AppSetting 'ClickBtn' $ClickBtns[$this.Tag]; if ([HT.Input]::Clicking) { [void](Switch-Clicker $true 0) }; Show-Macro }
    Show-PillRow $ui.AfkModeRow $AfkModes.Keys (Get-Pick $AfkModes $AppSettings.AfkMode 'Move the mouse a little') { Set-AppSetting 'AfkMode' $AfkModes[$this.Tag]; if ([HT.Input]::Afk) { [void](Switch-Afk $true) }; Show-Macro }
    Show-PillRow $ui.AfkEveryRow $AfkEvery.Keys (Get-Pick $AfkEvery $AppSettings.AfkSec '1 min') { Set-AppSetting 'AfkSec' $AfkEvery[$this.Tag]; if ([HT.Input]::Afk) { [void](Switch-Afk $true) }; Show-Macro }
    Show-PillRow $ui.MacroRepRow $MacroReps.Keys (Get-Pick $MacroReps $AppSettings.MacroRep 'Once') { Set-AppSetting 'MacroRep' $MacroReps[$this.Tag]; Show-Macro }
    Show-PillRow $ui.MacroSpeedRow $MacroSpeeds.Keys (Get-Pick $MacroSpeeds $AppSettings.MacroSpeed '1x') { Set-AppSetting 'MacroSpeed' $MacroSpeeds[$this.Tag]; Show-Macro }
    foreach ($r in $ui.ClickBtnRow, $ui.AfkModeRow, $ui.AfkEveryRow, $ui.MacroRepRow, $ui.MacroSpeedRow) { foreach ($b in $r.Children) { $b.Margin = '0,0,6,6' } }
    $script:MacroLoading = $true; $ui.SlCps.Value = if ([int]$AppSettings.ClickCps -gt 0) { [int]$AppSettings.ClickCps } else { 10 }; $script:MacroLoading = $false; $ui.TxtCps.Text = "Clicks a second: $([int]$ui.SlCps.Value)"
    $ui.MacroList.Children.Clear()
    foreach ($m in @(Get-Macros)) {
        $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'
        [void]$sp.Children.Add((New-Pill 'Play' $false $m.Name { Set-Status (Start-Macro $this.Tag 3000); if ([HT.Input]::Playing) { $Window.WindowState = 'Minimized' } }))
        [void]$sp.Children.Add((New-Pill 'HOTKEY' ($AppSettings.MacroPick -eq $m.Name) $m.Name { Set-AppSetting 'MacroPick' $this.Tag; Show-Macro; Set-Status "$(Get-HkText 10) now plays $($this.Tag)." }))
        $c = New-Card $m.Name (Get-MacroInfo $m.Data) @() $sp
        $c.ContextMenu = New-Menu $m.Name ([ordered]@{
            'Rename' = { $old = $this.Tag; if ((Show-Dialog 'Rename macro' 'New name:' @('Save', 'Cancel') 'question' $old) -ne 'Save') { return }
                $new = ("$DialogInput" -replace '[|\x00-\x1F]').Trim(); if (-not $new -or $new -in @(Get-Macros | ForEach-Object Name)) { return }
                Set-AppSetting 'Macros' @(foreach ($x in @(Get-Macros)) { "$(if ($x.Name -eq $old) { $new } else { $x.Name })|$($x.Data)" }); if ($AppSettings.MacroPick -eq $old) { Set-AppSetting 'MacroPick' $new }; Show-Macro }
            'Delete' = { $old = $this.Tag; if ((Show-Dialog 'Delete macro?' "$old is removed for good." @('Delete', 'Cancel') 'warn') -ne 'Delete') { return }
                Set-AppSetting 'Macros' @(foreach ($x in @(Get-Macros)) { if ($x.Name -ne $old) { "$($x.Name)|$($x.Data)" } }); Show-Macro } })
        [void]$ui.MacroList.Children.Add($c)
    }
    Show-MacroState
}
$MacroTimer = New-Object Windows.Threading.DispatcherTimer; $MacroTimer.Interval = [TimeSpan]::FromMilliseconds(500)
$MacroTimer.Add_Tick({ if ($ui.PageMacro.Visibility -ne 'Visible') { $MacroTimer.Stop() } else { Show-MacroState } })
$ui.SwClicker.Add_Click({ $on = [bool]$ui.SwClicker.IsChecked; Set-Status (Switch-Clicker $on 3000); if ($on) { $Window.WindowState = 'Minimized' } })   # out of the way, so the clicks land in the game, not on this switch
$ui.SwAfk.Add_Click({ Set-Status (Switch-Afk ([bool]$ui.SwAfk.IsChecked)) })
$ui.SlCps.Add_ValueChanged({ $ui.TxtCps.Text = "Clicks a second: $([int]$ui.SlCps.Value)" })
$ui.SlCps.Add_PreviewMouseLeftButtonUp({ Set-AppSetting 'ClickCps' ([int]$ui.SlCps.Value); if ([HT.Input]::Clicking) { [void](Switch-Clicker $true 0) }; Show-MacroState })
$ui.BtnMacroRec.Add_Click({ Set-Status (Switch-Record $true) })
$Window.Add_Closed({ [HT.Input]::StopClicker(); [HT.Input]::StopAfk(); [HT.Input]::StopPlay(); [void][HT.Input]::StopRecord($false) })

# ---------------------------------------------------------------- Game Hub: game of the day, and a pick from games you have not played in a while
function Get-AllGames { @(@($script:LibGames) + @(Get-CustomGames) | Where-Object { $_ -and ($_.Launch -or $_.Exe) }) }
function Get-GameOfDay($List) { $s = @($List | Sort-Object Name); if ($s) { $s[(New-Object Random ([int](Get-Date -Format 'yyyyMMdd'))).Next($s.Count)] } }   # same game all day, a new one tomorrow
function Get-GameReco($List, [string[]]$Skip) {
    $c = @($List | Where-Object { $_.Name -notin $Skip }); if (-not $c) { return }
    @($c | Sort-Object { if ($Play[$_.Name]) { [datetime]$Play[$_.Name].Last } else { [datetime]::MinValue } } | Select-Object -First ([math]::Max(1, [math]::Ceiling($c.Count / 2)))) | Get-Random
}
function Get-GameWhy($G) { $pt = $Play[$G.Name]; if ($pt) { "Last played $(Format-Ago $pt.Last), $(Format-Play $pt.Sec) so far." } else { 'You have not played it with Hype Tweaks running yet.' } }
function Show-Gotd {
    $list = Get-AllGames; $ui.GotdRow.Visibility = if ($list) { 'Visible' } else { 'Collapsed' }; if (-not $list) { return }
    $d = Get-GameOfDay $list; $ui.GotdTile.Content = New-GameTile $d; $ui.TxtGotd.Text = "$($d.Name), picked from your library for $((Get-Date).ToString('dddd')). $(Get-GameWhy $d)"
    if (-not $script:Reco -or $script:Reco.Name -notin $list.Name -or $script:Reco.Name -eq $d.Name) { $script:Reco = Get-GameReco $list @($d.Name) }
    $ui.RecoCard.Visibility = if ($script:Reco) { 'Visible' } else { 'Hidden' }
    if ($script:Reco) { $ui.RecoTile.Content = New-GameTile $script:Reco; $ui.TxtReco.Text = "Try $($script:Reco.Name). $(Get-GameWhy $script:Reco)" }
}
$ui.BtnRecoNext.Add_Click({ $list = Get-AllGames; $d = Get-GameOfDay $list; $n = Get-GameReco $list @($d.Name, $script:Reco.Name); if ($n) { $script:Reco = $n }; Show-Gotd })

# ---------------------------------------------------------------- Dashboard widgets: add, drag anywhere, right-click to remove. Saved as "type|x|y"
$WidgetTypes = [ordered]@{ Clock = @('Clock', 200, 104); Cpu = @('CPU', 200, 104); Gpu = @('GPU', 200, 104); Ram = @('Memory', 200, 104); Ping = @('Ping', 200, 104)
    Score = @('Optimized', 200, 104); Uptime = @('PC on for', 200, 104); Song = @('Spotify', 290, 104); Gotd = @('Game of the day', 270, 104); Notes = @('Notes', 270, 150) }
function Get-Widgets { foreach ($w in @($AppSettings.Widgets)) { $f = "$w" -split '\|'; if ($f.Count -ge 3 -and $WidgetTypes.Contains($f[0])) { [pscustomobject]@{ Type = $f[0]; X = [double]$f[1]; Y = [double]$f[2] } } } }
function Save-Widgets {
    $v = @(foreach ($c in $ui.WidgetBoard.Children) { "$($c.Tag)|$([int][Windows.Controls.Canvas]::GetLeft($c))|$([int][Windows.Controls.Canvas]::GetTop($c))" })
    if ($SelfTest) { $AppSettings.Widgets = $v } else { Set-AppSetting 'Widgets' $v }   # the self-test never writes settings.json
}
function Update-BoardSize {
    $b = $ui.WidgetBoard; $max = 0
    foreach ($c in $b.Children) {
        if ($b.ActualWidth -gt 0) { $x = [Windows.Controls.Canvas]::GetLeft($c); if ($x + $c.Width -gt $b.ActualWidth) { [Windows.Controls.Canvas]::SetLeft($c, [math]::Max(0, $b.ActualWidth - $c.Width)) } }   # a narrower window: keep widgets on screen
        $max = [math]::Max($max, [Windows.Controls.Canvas]::GetTop($c) + $c.Height)
    }
    $b.Height = if ($b.Children.Count) { $max + 6 } else { 0 }; $ui.TxtWidgetHint.Visibility = if ($b.Children.Count) { 'Collapsed' } else { 'Visible' }
}
function New-Widget([string]$Type, [double]$X, [double]$Y) {
    $t = $WidgetTypes[$Type]
    $w = [HT.Theme]::Parse(@"
<Border Width="$($t[1])" Height="$($t[2])" CornerRadius="14" Background="#111113" BorderBrush="#232327" BorderThickness="1.5" Padding="14,10" Cursor="SizeAll" xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml">
  <Grid><Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition/></Grid.RowDefinitions>
    <TextBlock Text="$(ConvertTo-XmlText $t[0].ToUpper())" FontSize="10.5" FontWeight="Bold" Foreground="#FF4A62" VerticalAlignment="Center"/>
    <Button x:Name="B" HorizontalAlignment="Right" Padding="9,2" Margin="0" FontSize="11.5" Visibility="Collapsed"/>
    <StackPanel x:Name="P" Grid.Row="1" VerticalAlignment="Center">
      <TextBlock x:Name="V" FontSize="$(if ($Type -in 'Song', 'Gotd') { 17 } else { 26 })" FontWeight="SemiBold" Foreground="White" TextTrimming="CharacterEllipsis"/>
      <TextBlock x:Name="S" FontSize="11.5" Foreground="#8A8A92" TextTrimming="CharacterEllipsis" Margin="0,2,0,0"/></StackPanel>
    <TextBox x:Name="T" Grid.Row="1" Margin="0,8,0,0" AcceptsReturn="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto" Visibility="Collapsed" Cursor="IBeam"/>
  </Grid>
</Border>
"@)
    $w.Tag = $Type; [Windows.Controls.Canvas]::SetLeft($w, $X); [Windows.Controls.Canvas]::SetTop($w, $Y)
    $btn = $w.FindName('B'); $btn.Style = $Window.FindResource('Ghost')
    if ($Type -eq 'Notes') { $w.FindName('P').Visibility = 'Collapsed'; $tb = $w.FindName('T'); $tb.Visibility = 'Visible'; $tb.Text = "$($AppSettings.WidgetNotes)"; $tb.Add_TextChanged({ $script:NotesDirty = $this.Text }) }   # saved by the widget timer within a second, and on close
    if ($Type -eq 'Song') { $btn.Visibility = 'Visible'; $btn.Content = 'Play / pause'; $btn.Add_Click({ Set-Status (Invoke-SpAction 'play') }) }
    if ($Type -eq 'Gotd') { $btn.Visibility = 'Visible'; $btn.Content = 'Play'; $btn.Add_Click({ $g = Get-GameOfDay (Get-AllGames); if ($g) { Start-Game $g } }) }
    $w.ContextMenu = New-Menu $Type ([ordered]@{ 'Remove widget' = { $c = @($ui.WidgetBoard.Children | Where-Object { $_.Tag -eq $this.Tag })[0]; if ($c) { $ui.WidgetBoard.Children.Remove($c); Update-BoardSize; Save-Widgets } } })
    $w.Add_MouseLeftButtonDown({ $script:WDrag = @{ El = $this; Off = $_.GetPosition($this) }; [void]$this.CaptureMouse(); [Windows.Controls.Panel]::SetZIndex($this, ++$script:WZ); $_.Handled = $true })
    $w.Add_MouseMove({
        if (-not $script:WDrag -or $script:WDrag.El -ne $this) { return }
        if ($_.LeftButton -ne 'Pressed') { $this.ReleaseMouseCapture(); return }   # button let go somewhere we did not see: end the drag
        $p = $_.GetPosition($ui.WidgetBoard); $mx = [math]::Max(0, $ui.WidgetBoard.ActualWidth - $this.Width)
        [Windows.Controls.Canvas]::SetLeft($this, [math]::Max(0, [math]::Min($mx, $p.X - $script:WDrag.Off.X))); [Windows.Controls.Canvas]::SetTop($this, [math]::Max(0, $p.Y - $script:WDrag.Off.Y))
        $ui.WidgetBoard.Height = [math]::Max($ui.WidgetBoard.Height, [Windows.Controls.Canvas]::GetTop($this) + $this.Height + 6)   # room to drag lower
    })
    $w.Add_LostMouseCapture({ if ($script:WDrag -and $script:WDrag.El -eq $this) { $script:WDrag = $null; Update-BoardSize; Save-Widgets } })   # Alt+Tab or a popup mid-drag: keep it where it is
    $w.Add_MouseLeftButtonUp({
        if (-not $script:WDrag -or $script:WDrag.El -ne $this) { return }
        $script:WDrag = $null; $this.ReleaseMouseCapture()
        foreach ($a in 'Left', 'Top') { $prop = [Windows.Controls.Canvas]::"$($a)Property"; $this.SetValue($prop, [math]::Round($this.GetValue($prop) / 10) * 10) }   # snap to 10 px so rows line up
        Update-BoardSize; Save-Widgets
    })
    $w
}
function Test-WidgetHit([double]$X, [double]$Y, [double]$W, [double]$H, [double]$Gap = 10) {   # does this spot overlap a widget on the board?
    foreach ($c in $ui.WidgetBoard.Children) { $cx = [Windows.Controls.Canvas]::GetLeft($c); $cy = [Windows.Controls.Canvas]::GetTop($c); if ($X -lt $cx + $c.Width + $Gap -and $X + $W + $Gap -gt $cx -and $Y -lt $cy + $c.Height + $Gap -and $Y + $H + $Gap -gt $cy) { return $true } }
    $false
}
function Get-FreeSpot([double]$W, [double]$H) {   # first place, left to right and top to bottom, that does not overlap a widget
    $bw = [math]::Max($W, $ui.WidgetBoard.ActualWidth); if ($bw -lt 300) { $bw = 900 }
    for ($y = 0; ; $y += 10) { for ($x = 0; $x + $W -le $bw; $x += 10) { if (-not (Test-WidgetHit $x $y $W $H)) { return @($x, $y) } } }
}
function Add-Widget([string]$Type) {
    if (@($ui.WidgetBoard.Children | Where-Object { $_.Tag -eq $Type }).Count) { return }
    $t = $WidgetTypes[$Type]; $at = Get-FreeSpot $t[1] $t[2]
    [void]$ui.WidgetBoard.Children.Add((New-Widget $Type $at[0] $at[1])); Update-BoardSize; Save-Widgets; Update-Widgets
}
function Show-Widgets {
    $ui.WidgetBoard.Children.Clear()
    foreach ($w in @(Get-Widgets)) {
        if (@($ui.WidgetBoard.Children | Where-Object { $_.Tag -eq $w.Type }).Count) { continue }
        $t = $WidgetTypes[$w.Type]; $at = @($w.X, $w.Y)
        if (Test-WidgetHit $w.X $w.Y $t[1] $t[2] 0) { $at = Get-FreeSpot $t[1] $t[2] }   # saved before a widget grew (Spotify got wider): never stack them
        [void]$ui.WidgetBoard.Children.Add((New-Widget $w.Type $at[0] $at[1]))
    }
    Update-BoardSize; Update-Widgets
}
function Update-Widgets {
    foreach ($c in $ui.WidgetBoard.Children) {
        $v = $c.FindName('V'); $s = $c.FindName('S')
        $pair = switch ($c.Tag) {
            'Clock' { (Get-Date).ToShortTimeString(), (Get-Date).ToString('dddd, MMM d') }
            'Cpu' { $ui.TxtCpu.Text, $ui.TxtCpuName.Text } 'Gpu' { $ui.TxtGpu.Text, $ui.TxtGpuSub.Text } 'Ram' { $ui.TxtRam.Text, $ui.TxtRamSub.Text } 'Ping' { $ui.TxtPing.Text, $ui.TxtPingSub.Text }
            'Score' { $ui.TxtScore.Text, 'of the tweaks are on' }
            'Uptime' {
                if (-not $script:BootAt) { $script:BootAt = try { (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime } catch { (Get-Date) } }
                $u = (Get-Date) - $script:BootAt; $(if ($u.TotalDays -ge 1) { '{0}d {1}h' -f [int][math]::Floor($u.TotalDays), $u.Hours } else { '{0}h {1}m' -f $u.Hours, $u.Minutes }), "since $($script:BootAt.ToString('ddd h:mm tt'))"
            }
            'Song' { if (-not $script:WSongAt -or ((Get-Date) - $script:WSongAt).TotalSeconds -ge 3) { $script:WSongAt = Get-Date; $script:WSong = Get-SpSong }   # asked every 3 s, not every tick
                $a = "$script:WSong" -split ' - ', 2; if ($script:WSong) { $a[0], $(if ($a.Count -gt 1) { $a[1] } else { '' }) } else { 'Nothing playing', 'Open Spotify to see the song' } }
            'Gotd' { $g = Get-GameOfDay (Get-AllGames); if ($g) { $g.Name, (Get-GameWhy $g) } else { 'No games yet', 'Your Game Hub has no games' } }
        }
        if ($pair) { $v.Text = "$($pair[0])"; $s.Text = "$($pair[1])" }
    }
}
$WidgetTimer = New-Object Windows.Threading.DispatcherTimer; $WidgetTimer.Interval = [TimeSpan]::FromSeconds(1)
function Save-Notes { if ($null -ne $script:NotesDirty) { if (-not $SelfTest) { Set-AppSetting 'WidgetNotes' $script:NotesDirty }; $script:NotesDirty = $null } }
$Window.Add_Closed({ Save-Notes })
$WidgetTimer.Add_Tick({ Save-Notes; if ($ui.PageDash.Visibility -eq 'Visible' -and $ui.WidgetBoard.Children.Count -and $Window.IsVisible) { Update-Widgets } }); $WidgetTimer.Start()
$ui.WidgetBoard.Add_SizeChanged({ Update-BoardSize })
$ui.BtnAddWidget.Add_Click({
    $items = [ordered]@{}; foreach ($k in $WidgetTypes.Keys) { if (-not @($ui.WidgetBoard.Children | Where-Object { $_.Tag -eq $k }).Count) { $items[$WidgetTypes[$k][0]] = { Add-Widget $this.Tag } } }
    if (-not $items.Count) { Set-Status 'Every widget is already on your dashboard.'; return }
    $m = New-Menu $null $items; foreach ($mi in $m.Items) { $mi.Tag = @($WidgetTypes.Keys | Where-Object { $WidgetTypes[$_][0] -eq $mi.Header })[0] }
    $m.PlacementTarget = $this; $m.Placement = 'Bottom'; $m.IsOpen = $true
})
Show-Widgets

# ---------------------------------------------------------------- About: every page, what it does, click to open
$AboutInfo = [ordered]@{
    NavDash = 'Live CPU, GPU, RAM and ping, your optimization score, health checks, and Optimize Now: the safe, recommended tweaks in one click. Restore points, revert everything, export and import your setup.'
    NavRec = 'Only the tweaks that fit your hardware, plus the in-game settings that suit your PC.'
    NavProfiles = 'One-click profiles that set your network drivers, NVIDIA driver and Windows game settings for how you play. Switching undoes the last profile.'
    NavMon = 'Live graphs of CPU, GPU, memory, disk, network, clocks and temperatures, plus driver and Windows Update checks.'
    NavFans = 'Fan speeds and temperatures, your fan software and the cooling profile Windows uses.'
    NavPerf = 'CPU, GPU and scheduler tweaks for higher, steadier FPS.'
    NavGpu = 'Live clocks, power, temperature and PCIe link of your graphics card, and tools to tune it.'
    NavOc = 'Where your CPU, memory and graphics card stand, safe one-click limits (like the GPU power limit), and a step-by-step plan for the rest.'
    NavDisplay = 'Refresh rate, monitor details, screen tests (dead pixels, motion blur) and frame presentation tweaks for smoother motion.'
    NavStretch = 'Play at 4:3 or any lower resolution stretched (or native), with scaling and refresh rate choices and per-game settings for Valorant and Fortnite.'
    NavColor = 'Vibrance, brightness, contrast, gamma and color temperature with live preview, presets including the OLED look, and dark mode.'
    NavInput = 'Mouse, keyboard and system latency tweaks for responsive input.'
    NavMouse = 'Raw 1:1 aim, a polling rate test (real Hz) and a sensitivity converter between games.'
    NavKeys = 'Faster key repeat, no Sticky Keys popups in game, and a key tester that catches keys typing twice.'
    NavMacro = 'Auto clicker, anti-AFK so idle games do not kick you, and macros: record keys and clicks, then play them back with a hotkey.'
    NavNet = 'Lower ping, a speed test, the fastest DNS, game server ping, a route tracer that finds where lag starts, a MAC address changer and network repairs.'
    NavPad = 'Test your controller live, check stick drift and polling rate.'
    NavAudio = 'Volume mixer for every app, a booster and 10-band EQ that run inside Hype Tweaks, and sound tweaks.'
    NavPriv = 'Turn off tracking, ads and background services that take CPU, RAM and bandwidth.'
    NavWin = 'Stop surprise restarts and annoyances, and make Windows nicer to use.'
    NavSvc = 'Windows services you can safely switch off if you do not use them.'
    NavLib = 'All your games and launchers in one place: play, playtime, news and updates, verify files, screenshots and clips, Auto Game Mode and stretched res per game.'
    NavFpsTool = 'An FPS overlay that works in your games, plus a frame test that measures average FPS and 1% lows.'
    NavSpotify = 'Play, pause, skip, shuffle, repeat, seek and set Spotify''s volume without leaving the app.'
    NavClean = 'Frees disk space safely: temp files, caches and leftovers, with the size of each shown first.'
    NavStorage = 'Drive health, SSD wear and TRIM, what fills your disk, and the page file.'
    NavFixer = 'One-click repairs for common Windows problems (network, sound, search, Bluetooth, Windows files).'
    NavTasks = 'A fast task manager: see what uses CPU and RAM, end it or change its priority.'
    NavApps = 'Update your programs and uninstall the ones you do not need, through winget.'
    NavStart = 'Apps that start with Windows (turn them off for a faster boot) and how long your last boots took.'
    NavBoost = 'Games you add always start with higher CPU priority.'
    NavDebloat = 'Remove preinstalled Windows apps you never use, in one go.'
    NavBench = 'Benchmark before and after tweaking to see what really changed, and share a report card.'
    NavSec = 'A quick check of what keeps your PC safe, and what anti-cheat games need.'
    NavHist = 'Every change Hype Tweaks made, newest first. Undo any of them here.'
    NavHwid = 'The serial numbers and IDs of every part (read-only).'
    NavSpecs = 'Rename your processor, graphics cards, drives, PC maker and model as Windows shows them.'
    NavUninst = 'Removes programs completely: runs their uninstaller, then finds and deletes the files and registry entries they leave behind.'
    NavRecApps = 'Our pick of the best apps for each job, like browsers, game launchers, Discord, recording and PC tools, with why and one-click install.'
    NavTools = 'Link to MP3 / MP4 downloader, plus trusted tools and apps installed in one click from their official sources.'
    NavAbout = 'This page.'
    NavSettings = 'Your key, updates, hotkeys, Discord status, cloud backup, accent color, app size, intro animation and sidebar layout.'
}
function Show-About {
    $ui.TxtAboutSub.Text = "Version $AppVersion  $([char]0xB7)  Windows performance, latency and network tuning"
    $u = $script:UpdInfo
    $ui.TxtAboutUpd.Text = if ($u) { "Version $($u.Tag.TrimStart('v')) is ready to install." } elseif ($script:AppUpdChecked) { $ui.TxtAppUpd.Text } else { 'Updates are checked when the app opens.' }
    $ui.IcoAboutUpd.Text = [string][char]$(if ($u) { 0xE896 } else { 0xE73E }); $ui.IcoAboutUpd.Foreground = if ($u) { '#FF4A62' } else { '#3DDC97' }
    $on = @($Cards | Where-Object { $_.Sw.IsChecked }).Count; $ui.AboutStats.Children.Clear()
    foreach ($st in @(@("$($Cards.Count)", 'tweaks, each with Undo'), @("$on", 'turned on for this PC'), @("$($Pages.Count)", 'pages and tools'), @("$(@(Read-History).Count)", 'changes in History'))) {
        $c = [HT.Theme]::Parse("<Border xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' CornerRadius='12' Margin='5' Padding='18,14' Background='#111113' BorderBrush='#1F1F23' BorderThickness='1'><StackPanel><TextBlock Text='$($st[0])' FontSize='26' FontWeight='SemiBold' Foreground='White'/><TextBlock Text='$($st[1])' FontSize='12' Foreground='#8E8E96'/></StackPanel></Border>")
        [void]$ui.AboutStats.Children.Add($c)
    }
    if ($ui.AboutList.Children.Count) { return }
    $sec = $null
    foreach ($c in $NavOrig) {
        if ($c -is [Windows.Controls.TextBlock]) { $sec = "$($c.Tag)"; continue }
        if ($c -isnot [Windows.Controls.RadioButton] -or -not $AboutInfo.Contains($c.Name)) { continue }
        if ($sec) { [void]$ui.AboutList.Children.Add((New-Object Windows.Controls.TextBlock -Property @{ Text = $sec; Style = $Window.FindResource('H2') })); $grid = New-Object Windows.Controls.Primitives.UniformGrid -Property @{ Columns = 2; Margin = '-5,0' }; [void]$ui.AboutList.Children.Add($grid); $sec = $null }
        $card = [HT.Theme]::Parse(@"
<Border xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' CornerRadius='12' Margin='5' Padding='16,14' Background='#111113' BorderThickness='1' Cursor='Hand'>
 <Border.Style><Style TargetType='Border'><Setter Property='BorderBrush' Value='#1F1F23'/><Style.Triggers><Trigger Property='IsMouseOver' Value='True'><Setter Property='BorderBrush' Value='#FF2E4A'/></Trigger></Style.Triggers></Style></Border.Style>
 <Grid><Grid.ColumnDefinitions><ColumnDefinition Width='40'/><ColumnDefinition/></Grid.ColumnDefinitions>
  <Border Width='30' Height='30' CornerRadius='8' Background='#2A1015' VerticalAlignment='Top'><TextBlock Text='$(ConvertTo-XmlText $c.Tag)' FontFamily='Segoe Fluent Icons, Segoe MDL2 Assets' Foreground='#FF4A62' FontSize='14' HorizontalAlignment='Center' VerticalAlignment='Center'/></Border>
  <StackPanel Grid.Column='1'><TextBlock Text='$(ConvertTo-XmlText $c.Content)' Foreground='White' FontWeight='SemiBold' FontSize='14'/>
   <TextBlock Text='$(ConvertTo-XmlText $AboutInfo[$c.Name])' Foreground='#9A9AA2' FontSize='12' TextWrapping='Wrap' Margin='0,3,0,0'/></StackPanel></Grid></Border>
"@)
        $card.Tag = $c.Name; $card.Add_MouseLeftButtonUp({ $ui[$this.Tag].IsChecked = $true })
        [void]$grid.Children.Add($card)
    }
}

# ---------------------------------------------------------------- intro animation (click to skip; Settings > Customize turns it off)
function New-Anim([double]$From, [double]$To, [double]$At, [double]$Len, $Ease) {
    $a = New-Object Windows.Media.Animation.DoubleAnimation($From, $To, (New-Object Windows.Duration([TimeSpan]::FromSeconds($Len)))); $a.BeginTime = [TimeSpan]::FromSeconds($At)
    if ($Ease) { $a.EasingFunction = $Ease }; $a
}
$script:AfterIntro = @()
function Invoke-AfterIntro([scriptblock]$Do) {   # UI-thread work during the intro freezes its animation, so it waits for the intro to end
    if ($ui.Intro.Visibility -eq 'Visible' -and -not $script:IntroEnding) { $script:AfterIntro += $Do } else { & $Do }
}
function Invoke-IntroQueue { $q = $script:AfterIntro; $script:AfterIntro = @(); foreach ($d in $q) { & $d } }
function Start-Intro {
    $out = New-Object Windows.Media.Animation.CubicEase -Property @{ EasingMode = 'EaseOut' }; $back = New-Object Windows.Media.Animation.BackEase -Property @{ EasingMode = 'EaseOut'; Amplitude = 0.6 }
    $ui.IntroVer.Text = "v$AppVersion"; $tg = $ui.IntroLogo.RenderTransform.Children
    $ui.IntroGlow.BeginAnimation([Windows.UIElement]::OpacityProperty, (New-Anim 0 1 0 0.9 $out))
    $ui.IntroLogo.BeginAnimation([Windows.UIElement]::OpacityProperty, (New-Anim 0 1 0.05 0.35 $out))
    $tg[0].BeginAnimation([Windows.Media.ScaleTransform]::ScaleXProperty, (New-Anim 0.3 1 0.05 0.7 $back)); $tg[0].BeginAnimation([Windows.Media.ScaleTransform]::ScaleYProperty, (New-Anim 0.3 1 0.05 0.7 $back))
    $tg[1].BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, (New-Anim -25 0 0.05 0.7 $back))
    $pulse = New-Anim 40 80 0.7 0.45 $out; $pulse.AutoReverse = $true; $ui.IntroShadow.BeginAnimation([Windows.Media.Effects.DropShadowEffect]::BlurRadiusProperty, $pulse)
    $ui.IntroName.BeginAnimation([Windows.UIElement]::OpacityProperty, (New-Anim 0 1 0.55 0.45 $out)); $ui.IntroName.RenderTransform.BeginAnimation([Windows.Media.TranslateTransform]::YProperty, (New-Anim 24 0 0.55 0.55 $out))
    $ui.IntroLine.RenderTransform.BeginAnimation([Windows.Media.ScaleTransform]::ScaleXProperty, (New-Anim 0 1 0.95 0.5 $out))
    $ui.IntroTag.BeginAnimation([Windows.UIElement]::OpacityProperty, (New-Anim 0 1 1.2 0.45 $out)); $ui.IntroVer.BeginAnimation([Windows.UIElement]::OpacityProperty, (New-Anim 0 1 1.2 0.45 $out))
    # 1.7 s: the entrance has settled, so startup work runs during the hold instead of adding to it; the fade comes at 2.3 s or right after the work
    $script:IntroClock = [Diagnostics.Stopwatch]::StartNew()
    $script:IntroTimer = New-Object Windows.Threading.DispatcherTimer -Property @{ Interval = [TimeSpan]::FromSeconds(1.7) }
    $script:IntroTimer.Add_Tick({
        if ($script:AfterIntro.Count) { Invoke-IntroQueue; $this.Interval = [TimeSpan]::FromSeconds([math]::Max(0.1, 2.3 - $script:IntroClock.Elapsed.TotalSeconds)) }
        else { $this.Stop(); Stop-Intro 0.5 }
    }); $script:IntroTimer.Start()
}
function Stop-Intro([double]$Len) {
    if ($script:IntroTimer) { $script:IntroTimer.Stop() }
    if ($ui.Intro.Visibility -ne 'Visible' -or $script:IntroEnding) { return }; $script:IntroEnding = $true
    Invoke-IntroQueue   # anything still waiting runs while the logo holds still, not mid-fade
    $in = New-Object Windows.Media.Animation.CubicEase -Property @{ EasingMode = 'EaseIn' }
    $z = New-Anim 1 1.06 0 $Len $in; $ui.IntroBody.RenderTransform.BeginAnimation([Windows.Media.ScaleTransform]::ScaleXProperty, $z); $ui.IntroBody.RenderTransform.BeginAnimation([Windows.Media.ScaleTransform]::ScaleYProperty, $z)
    $f = New-Anim 1 0 0 $Len $in
    $f.Add_Completed({ $ui.Intro.Visibility = 'Collapsed'; Show-Welcome }); $ui.Intro.BeginAnimation([Windows.UIElement]::OpacityProperty, $f)
}
function Show-Welcome {   # first start only
    if ($AppSettings.WelcomeSeen) { return }; Set-AppSetting 'WelcomeSeen' $true
    if ((Show-Dialog "Welcome to $AppName" 'Press Optimize Now on the Dashboard for the safe, recommended tweaks; every change can be undone. The About page explains every tool in the app.' @('Show me around', 'Start') 'success') -eq 'Show me around') { $ui.NavAbout.IsChecked = $true }
}
$ui.Intro.Add_MouseLeftButtonDown({ Stop-Intro 0.2 })
$ui.SwIntro.IsChecked = $AppSettings.Intro -ne $false
$ui.SwIntro.Add_Click({ Set-AppSetting 'Intro' ([bool]$ui.SwIntro.IsChecked) })
if ($SelfTest -or $ScreenshotDir -or $Minimized -or $AppSettings.Intro -eq $false) { $ui.Intro.Visibility = 'Collapsed' }

# MAC address changer: the driver's NetworkAddress value overrides the burned-in MAC; removing it brings the original back
$NicClass = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}'
function ConvertTo-Mac([string]$s) {   # 12 hex digits, or $null if not a usable unicast address
    $h = ($s -replace '[-:.\s]').ToUpper()
    if ($h -match '^[0-9A-F]{12}$' -and $h -ne '000000000000' -and $h -ne 'FFFFFFFFFFFF' -and ([Convert]::ToByte($h.Substring(0, 2), 16) -band 1) -eq 0) { $h }
}
function New-RandomMac {   # locally administered unicast (second digit 2, 6, A or E): the only kind Wi-Fi drivers accept
    $b = New-Object byte[] 6; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
    $b[0] = ($b[0] -band 0xFC) -bor 0x02
    -join ($b | ForEach-Object { $_.ToString('X2') })
}
function Format-Mac([string]$h) { $h -replace '(..)(?!$)', '$1-' }
function Get-NicKey([string]$Guid) {
    foreach ($k in (Get-ChildItem $NicClass -ErrorAction SilentlyContinue)) { if ((Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue).NetCfgInstanceId -eq $Guid) { return "$NicClass\$($k.PSChildName)" } }
}
$MacWork = {
    param($o)
    try {
        if ($o.Mac) { Set-ItemProperty -LiteralPath $o.Key -Name NetworkAddress -Value $o.Mac -Type String -ErrorAction Stop }
        else { Remove-ItemProperty -LiteralPath $o.Key -Name NetworkAddress -ErrorAction SilentlyContinue }
        Restart-NetAdapter -Name $o.Name -Confirm:$false -ErrorAction Stop
        Start-Sleep 2
        "$((Get-NetAdapter -Name $o.Name -ErrorAction Stop).MacAddress)" -replace '-'
    } catch { "ERR: $($_.Exception.Message)" }
}
function Set-Mac($A, [string]$Mac) {   # $Mac '' = original
    if (-not $A.Key) { Set-Status "Could not find the driver settings for $($A.Name)." $true; return }
    foreach ($c in $ui.MacList.Children) { $c.IsEnabled = $false }
    Set-Status "Changing the MAC address of $($A.Name) (it reconnects in a few seconds)..."
    $script:MacJob = @{ A = $A; Mac = $Mac }
    Invoke-Bg $MacWork @{ Key = $A.Key; Name = $A.Name; Mac = $Mac } {
        param($out)
        $j = $script:MacJob; $now = "$out".Trim()
        if ($now -like 'ERR:*') { Set-Status "MAC change failed: $($now -replace '^ERR:\s*')" $true }
        elseif ($j.Mac -and $now -ne $j.Mac) {
            Remove-ItemProperty -LiteralPath $j.A.Key -Name NetworkAddress -ErrorAction SilentlyContinue   # the driver ignored it: do not leave a dead value behind
            Set-Status "The $($j.A.Name) driver did not accept $(Format-Mac $j.Mac). Try Random (Wi-Fi only takes addresses whose second digit is 2, 6, A or E)." $true
        } else {
            Add-History 'mac' "MAC address of $($j.A.Name)" $(if ($j.Mac) { "Changed to $(Format-Mac $now)" } else { 'Original restored' })
            Set-Status "$($j.A.Name) now uses MAC $(Format-Mac $now)$(if (-not $j.Mac) { ' (original)' })."
        }
        Show-Mac
    }
}
function Show-Mac {
    $ui.MacList.Children.Clear()
    foreach ($a in @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object Status -ne 'Not Present' | Sort-Object Name)) {
        $key = Get-NicKey $a.InterfaceGuid
        $spoof = $key -and "$((Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue).NetworkAddress)"
        $info = @{ Name = $a.Name; Key = $key; Mac = "$($a.MacAddress)" -replace '-' }
        $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'
        $tb = New-Object Windows.Controls.TextBox; $tb.Width = 200; $tb.Margin = '0,0,8,0'; $tb.Padding = '6,5'; $tb.FontFamily = 'Cascadia Mono, Consolas'; $tb.Text = Format-Mac $info.Mac; $tb.ToolTip = 'Type a MAC address, e.g. 02-1A-2B-3C-4D-5E'
        $info.Box = $tb
        [void]$sp.Children.Add($tb)
        [void]$sp.Children.Add((New-Pill 'Random' $false $info { $this.Tag.Box.Text = Format-Mac (New-RandomMac) }))
        [void]$sp.Children.Add((New-Pill 'Apply' $true $info {
            $m = ConvertTo-Mac $this.Tag.Box.Text
            if (-not $m) { Set-Status 'That is not a valid MAC address: use 12 hex digits (0-9, A-F), and the second digit must be even.' $true; return }
            if ($m -eq $this.Tag.Mac) { Set-Status 'That is already the MAC address of this adapter.'; return }
            Set-Mac $this.Tag $m }))
        $orig = New-Pill 'Original' $false $info { Set-Mac $this.Tag '' }; $orig.IsEnabled = [bool]$spoof; $orig.Margin = '0'
        [void]$sp.Children.Add($orig)
        $card = New-Card $a.Name "$($a.InterfaceDescription)  $([char]0xB7)  $($a.Status)" @($(if ($spoof) { 'Active' })) $sp
        $card.ContextMenu = New-Menu $info ([ordered]@{ 'New random MAC now' = { Set-Mac $this.Tag (New-RandomMac) }; 'Put the original MAC back' = { Set-Mac $this.Tag '' }
            '-1' = $null; 'Copy MAC address' = { Set-Clipboard (Format-Mac $this.Tag.Mac); Set-Status 'Copied.' } })
        [void]$ui.MacList.Children.Add($card)
    }
    if (-not $ui.MacList.Children.Count) { $t = New-Object Windows.Controls.TextBlock; $t.Text = 'No network adapters found.'; $t.Style = $Window.FindResource('Small'); [void]$ui.MacList.Children.Add($t) }
}
$ui.BtnResetNet.Add_Click({
    if ((Show-Dialog $AppName "Reset Winsock and TCP/IP to Windows defaults?`n`nThis also clears custom DNS and network tweaks. You must restart afterwards." @('Yes', 'No') 'warn') -ne 'Yes') { return }
    netsh winsock reset | Out-Null; netsh int ip reset | Out-Null; ipconfig /flushdns | Out-Null
    Set-Status 'Network stack reset. Restart your PC to finish.'
})

# key = title, description, icon, ticked by default (= recommended)
$CleanItems = [ordered]@{
    Temp = @('User temp files', 'Leftovers apps did not clean up.', 0xE8B7, $true); WinTemp = @('Windows temp files', 'System-wide temporary files.', 0xE7B8, $true)
    Update = @('Windows Update cache', 'Installers of updates already installed. Often several GB.', 0xE895, $true); Browser = @('Browser caches', 'Chrome, Edge, Brave, Firefox. You stay logged in.', 0xE774, $true)
    Apps = @('App & launcher caches', 'Discord, Steam, Epic, Spotify, Battle.net web caches.', 0xE7FC, $true); DrvLeft = @('Driver installer leftovers', 'Unpacked NVIDIA, AMD and Intel driver installers.', 0xE964, $true)
    Dumps = @('Crash dumps & reports', 'Debug files from old crashes.', 0xE7BA, $true); DelivOpt = @('Delivery Optimization', 'Update pieces Windows shares with other PCs.', 0xE8CE, $true)
    Logs = @('Windows log files', 'Old servicing and update logs.', 0xE9F9, $true); Shader = @('GPU shader caches', 'Fixes stutter after driver updates. Games rebuild them.', 0xE7F4, $false)
    Thumb = @('Thumbnail cache', 'Image previews in File Explorer. Rebuilt as you browse.', 0xEB9F, $false); Recycle = @('Recycle Bin', 'Permanently deletes what is in the Recycle Bin.', 0xE74D, $false)
}
$CleanKeys = @($CleanItems.Keys)
$script:CleanSizes = @{}
foreach ($k in $CleanKeys) {
    $it = $CleanItems[$k]
    $sp = [HT.Theme]::Parse(@"
<StackPanel xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml' Margin='0,0,24,0'>
 <Border Width='38' Height='38' CornerRadius='10' Background='#1E1E22' HorizontalAlignment='Left'><TextBlock Text='&#x$('{0:X}' -f $it[2]);' FontFamily='Segoe Fluent Icons, Segoe MDL2 Assets' FontSize='17' Foreground='#FF4A62' HorizontalAlignment='Center' VerticalAlignment='Center'/></Border>
 <TextBlock Text='$(ConvertTo-XmlText $it[0])' FontWeight='SemiBold' Margin='0,10,0,0'/>
 <TextBlock Text='$(ConvertTo-XmlText $it[1])' Foreground='#9A9AA2' FontSize='11.5' Margin='0,3,0,0' Height='32' TextWrapping='Wrap'/>
 <Grid Margin='0,8,0,0'><TextBlock x:Name='Sz' Text='--' FontSize='19' FontWeight='Bold'/><TextBlock x:Name='Pct' HorizontalAlignment='Right' VerticalAlignment='Bottom' Foreground='#77777F' FontSize='11.5'/></Grid>
 <Grid Height='4' Margin='0,6,0,0'><Border CornerRadius='2' Background='#232327'/><Border x:Name='Bar' CornerRadius='2' Background='#FF2E4A' RenderTransformOrigin='0,0.5'><Border.RenderTransform><ScaleTransform ScaleX='0'/></Border.RenderTransform></Border></Grid>
</StackPanel>
"@)
    $cb = New-Object Windows.Controls.CheckBox; $cb.Style = $Window.FindResource('Tile'); $cb.Content = $sp; $cb.IsChecked = $it[3]; $cb.Margin = '5,0,5,10'
    $ui["Chk$k"] = $cb; $ui["Sz$k"] = $sp.FindName('Sz'); $ui["Pct$k"] = $sp.FindName('Pct'); $ui["Bar$k"] = $sp.FindName('Bar')
    $cb.Add_Click({ Update-CleanTotal })
    [void]$ui.CleanGrid.Children.Add($cb)
}
function Update-CleanTotal {   # after Analyze: what the ticked items add up to, and each item's share of everything found
    if (-not $script:CleanSizes.Count -or $script:CleanBusyNow) { return }
    $all = [math]::Max([double]1, [double]($script:CleanSizes.Values | Measure-Object -Sum).Sum)
    $sel = 0; foreach ($k in $CleanKeys) { $v = [double]$script:CleanSizes[$k]; if ($ui["Chk$k"].IsChecked) { $sel += $v }
        $ui["Bar$k"].RenderTransform.ScaleX = $v / $all; $ui["Pct$k"].Text = if ($v -gt 0) { '{0:N0}%' -f (100 * $v / $all) } else { '' } }
    $ui.TxtCleanHead.Text = 'READY TO FREE'; $ui.TxtCleanTotal.Text = Format-Size $sel
    $ui.TxtCleanSub.Text = "$(Format-Size $all) found in all. The ticked items add up to $(Format-Size $sel). Nothing is deleted until you click Clean now."
}
function Get-CleanOptions([bool]$DryRun) {
    $o = @{ DryRun = $DryRun }; foreach ($k in $CleanKeys) { $o[$k] = $DryRun -or [bool]$ui["Chk$k"].IsChecked }   # Analyze measures every item
    $o
}
function Format-Size([double]$B) { if ($B -ge 1GB) { '{0:N1} GB' -f ($B / 1GB) } elseif ($B -ge 1MB) { '{0:N0} MB' -f ($B / 1MB) } elseif ($B -gt 0) { '{0:N0} KB' -f ($B / 1KB) } else { '0 MB' } }
function Get-Arc([double]$Cx, [double]$Cy, [double]$R, [double]$Start, [double]$Sweep) {   # degrees clockwise from 12 o'clock
    $Sweep = [math]::Max(0, [math]::Min(359.99, $Sweep)); if ($Sweep -le 0) { return $null }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $pt = { param($d) $a = $d * [math]::PI / 180; ($Cx + $R * [math]::Sin($a)).ToString($inv) + ',' + ($Cy - $R * [math]::Cos($a)).ToString($inv) }
    [Windows.Media.Geometry]::Parse("M $(& $pt $Start) A $($R.ToString($inv)),$($R.ToString($inv)) 0 $(if ($Sweep -gt 180) { 1 } else { 0 }) 1 $(& $pt ($Start + $Sweep))")
}
function Show-Disk {
    $d = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$env:SystemDrive'" -ErrorAction SilentlyContinue
    if (-not $d.Size) { return }
    $used = 100 * ($d.Size - $d.FreeSpace) / $d.Size
    $ui.DiskArc.Data = Get-Arc 65 65 59 0 (3.6 * $used); $ui.TxtDiskPct.Text = "$([math]::Round($used))%"
    $ui.TxtDiskInfo.Text = "Drive $($env:SystemDrive)  $([char]0xB7)  $(Format-Size $d.FreeSpace) free of $(Format-Size $d.Size)"
}
function Show-CleanResult([string]$Out, [bool]$DryRun) {
    $script:CleanBusyNow = $false
    $ui.CleanBusy.Visibility = 'Hidden'; $ui.BtnClean.IsEnabled = $true; $ui.BtnScan.IsEnabled = $true
    $line = @($Out -split '\r?\n' | Where-Object { $_ -like '#JSON *' })[-1]
    $ui.TxtCleanOut.Text = (@($Out -split '\r?\n' | Where-Object { $_ -notlike '#JSON *' }) -join "`r`n")
    $r = try { $line.Substring(6) | ConvertFrom-Json } catch { $null }
    if (-not $r) { $ui.TxtCleanTotal.Text = 'Something went wrong'; $ui.CleanDetails.IsExpanded = $true; return }
    $script:CleanBusyNow = $false
    foreach ($k in $CleanKeys) { if ($null -ne $r.Sizes.$k) { $ui["Sz$k"].Text = Format-Size $r.Sizes.$k; if ($DryRun) { $script:CleanSizes[$k] = [double]$r.Sizes.$k } else { $script:CleanSizes[$k] = 0 } } }
    if ($DryRun) { Update-CleanTotal }
    else {
        $ui.TxtCleanHead.Text = 'FREED'; $ui.TxtCleanTotal.Text = Format-Size $r.Total
        $ui.TxtCleanSub.Text = "Done at $((Get-Date).ToString('t')). Your PC has $(Format-Size $r.Total) more free space. Click Analyze to measure again."
        foreach ($k in $CleanKeys) { if ($ui["Chk$k"].IsChecked) { $ui["Sz$k"].Text = 'cleaned'; $ui["Bar$k"].RenderTransform.ScaleX = 0; $ui["Pct$k"].Text = '' } }
    }
    Show-Disk
    if (-not $DryRun) {   # a little bounce on the number
        $st = New-Object Windows.Media.ScaleTransform 1, 1; $ui.TxtCleanTotal.RenderTransformOrigin = '0,0.5'; $ui.TxtCleanTotal.RenderTransform = $st
        $b = New-Object Windows.Media.Animation.DoubleAnimation 1.25, 1, ([TimeSpan]::FromMilliseconds(600)); $b.EasingFunction = New-Object Windows.Media.Animation.ElasticEase -Property @{ Oscillations = 2; Springiness = 4 }
        $st.BeginAnimation([Windows.Media.ScaleTransform]::ScaleXProperty, $b); $st.BeginAnimation([Windows.Media.ScaleTransform]::ScaleYProperty, $b)
    }
}
function Start-Clean([bool]$DryRun) {
    $ui.CleanBusy.Visibility = 'Visible'; $ui.BtnClean.IsEnabled = $false; $ui.BtnScan.IsEnabled = $false
    $ui.TxtCleanTotal.Text = if ($DryRun) { 'Analyzing...' } else { 'Cleaning...' }
    $script:CleanBusyNow = $true
    foreach ($k in $CleanKeys) { if ($DryRun -or $ui["Chk$k"].IsChecked) { $ui["Sz$k"].Text = '...' } }
    Set-Status $(if ($DryRun) { 'Analyzing disk usage...' } else { 'Cleaning...' })
    Invoke-Bg $CleanWork (Get-CleanOptions $DryRun) { param($out) Show-CleanResult $out $script:CleanDry; Set-Status $(if ($script:CleanDry) { 'Analysis finished.' } else { 'Cleaning finished.' }) }
    $script:CleanDry = $DryRun
}
$ui.BtnScan.Add_Click({ Start-Clean $true })
$ui.BtnClean.Add_Click({
    if (-not @($CleanKeys | Where-Object { $ui["Chk$_"].IsChecked }).Count) { Set-Status 'Pick at least one thing to clean.' $true; return }
    if ($ui.ChkRecycle.IsChecked -and (Show-Dialog 'Empty the Recycle Bin?' 'Everything in it is deleted for good.' @('Clean', 'Cancel') 'warn') -ne 'Clean') { return }
    Start-Clean $false
})
$ui.BtnCleanAll.Add_Click({ foreach ($k in $CleanKeys) { $ui["Chk$k"].IsChecked = $true }; Update-CleanTotal })
$ui.BtnCleanSafe.Add_Click({ foreach ($k in $CleanKeys) { $ui["Chk$k"].IsChecked = $CleanItems[$k][3] }; Update-CleanTotal })

$ui.BtnStartRefresh.Add_Click({ Show-Startup; Set-Status 'Startup list refreshed.' })
$ui.BtnBrowse.Add_Click({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = 'Programs (*.exe)|*.exe'; $dlg.Title = 'Pick the game executable'
    if ($dlg.ShowDialog()) { $ui.TxtExe.Text = [IO.Path]::GetFileName($dlg.FileName) }
})
$ui.BtnDebloatAll.Add_Click({
    $pick = @($script:BloatBoxes | Where-Object IsChecked | ForEach-Object Tag); if (-not $pick) { return }
    $careful = @($pick | Where-Object { $BloatCareful[$_.Name] })
    $msg = "$(($pick | ForEach-Object Friendly) -join ', ')$(if ($careful) { "`n`nCareful: $(($careful | ForEach-Object Friendly) -join ', ') can matter for some people (see the notes on their tiles)." })"
    if ((Show-Dialog "Remove $($pick.Count) app(s)?" $msg @('Remove', 'Cancel') 'warn') -eq 'Remove') { Remove-Bloat $pick }
})
$ui.BtnBloatRec.Add_Click({ foreach ($cb in $script:BloatBoxes) { $cb.IsChecked = -not $BloatCareful[$cb.Tag.Name] } })
$ui.BtnBloatNone.Add_Click({ foreach ($cb in $script:BloatBoxes) { $cb.IsChecked = $false } })
$ui.TxtBloatFind.Add_TextChanged({ Find-Bloat })
# search waits for a pause in typing (it rebuilds every list); clearing it puts the cards back at once
$SearchTimer = New-Object Windows.Threading.DispatcherTimer -Property @{ Interval = [TimeSpan]::FromMilliseconds(160) }
$SearchTimer.Add_Tick({ $this.Stop(); Update-Search $ui.TxtSearch.Text })
$ui.TxtSearch.Add_TextChanged({ $SearchTimer.Stop(); if ($ui.TxtSearch.Text) { $ui.TxtSearchHint.Visibility = 'Collapsed'; $SearchTimer.Start() } else { Update-Search '' } })
$ui.TxtSearch.Add_KeyDown({ if ($_.Key -eq 'Escape') { $ui.TxtSearch.Text = '' } elseif ($_.Key -eq 'Return') { $SearchTimer.Stop(); Update-Search $ui.TxtSearch.Text } })
$ui.TxtSearchHint.Text = 'Search all tweaks and pages   (Ctrl+F)'

# ---------------------------------------------------------------- keyboard: Ctrl+F search, Ctrl+Tab next page, Ctrl+Shift+Tab previous, Ctrl+1-9 the first pages
function Get-NavVisible { @($NavPanel.Children | Where-Object { $_ -is [Windows.Controls.RadioButton] -and $_.Visibility -eq 'Visible' }) }
function Step-Page([int]$Dir) {
    $v = @($NavPanel.Children | Where-Object { $_ -is [Windows.Controls.RadioButton] -and ($_.Visibility -eq 'Visible' -or $_.IsChecked) })
    $i = [array]::IndexOf($v, @($v | Where-Object IsChecked)[0]); if ($v.Count) { $n = $v[($i + $Dir + $v.Count) % $v.Count]; $n.IsChecked = $true; $n.BringIntoView() }
}
$Window.Add_PreviewKeyDown({
    if ([Windows.Input.Keyboard]::Modifiers -band [Windows.Input.ModifierKeys]::Alt) { return }
    $ctrl = [Windows.Input.Keyboard]::Modifiers -band [Windows.Input.ModifierKeys]::Control; if (-not $ctrl) { return }
    $shift = [Windows.Input.Keyboard]::Modifiers -band [Windows.Input.ModifierKeys]::Shift
    switch -Regex ("$($_.Key)") {
        '^F$' { [void]$ui.TxtSearch.Focus(); $ui.TxtSearch.SelectAll(); $_.Handled = $true }
        '^Tab$' { Step-Page $(if ($shift) { -1 } else { 1 }); $_.Handled = $true }
        '^D([1-9])$' { $v = Get-NavVisible; $i = [int]$Matches[1] - 1; if ($i -lt $v.Count) { $v[$i].IsChecked = $true }; $_.Handled = $true }
    }
})

# ---------------------------------------------------------------- right-click anywhere on a page (cards, games and lists keep their own menus)
foreach ($n in $Pages.Keys) {
    $ui[$Pages[$n]].ContextMenu = New-Menu $n ([ordered]@{
        'Back to top' = { $ui[$Pages[$this.Tag]].ScrollToTop() }
        'Search all tweaks   (Ctrl+F)' = { [void]$ui.TxtSearch.Focus() }
        'Next page   (Ctrl+Tab)' = { Step-Page 1 }
        '-0' = $null
        'Move this page to the top of the sidebar' = { Move-Nav $this.Tag -100; Set-Status "$($ui[$this.Tag].Content) is now at the top of the sidebar." }
        'Open this page when Hype Tweaks starts' = { Set-AppSetting 'StartPage' $this.Tag; Set-Status "Hype Tweaks now opens on $($ui[$this.Tag].Content)." }
        '-1' = $null
        'Dashboard' = { $ui.NavDash.IsChecked = $true }
        'Settings' = { $ui.NavSettings.IsChecked = $true }
        'Open the Hype Tweaks data folder' = { Start-Process explorer.exe "`"$DataDir`"" } })
}

$ui.BtnExport.Add_Click({
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.Filter = 'Hype Tweaks setup (*.json)|*.json'; $dlg.FileName = "HypeTweaks-setup-$(Get-Date -Format yyyy-MM-dd).json"
    if (-not $dlg.ShowDialog()) { return }
    try { $n = Export-Setup $dlg.FileName; Set-Status "Exported $n active tweak(s) to $($dlg.FileName)." } catch { Set-Status "Export failed: $($_.Exception.Message)" $true }
})
$ui.BtnImport.Add_Click({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = 'Hype Tweaks setup (*.json)|*.json'
    if (-not $dlg.ShowDialog()) { return }
    try { $set = @(Read-SetupFile $dlg.FileName) } catch { Set-Status "Import failed: $($_.Exception.Message)" $true; return }
    $todo = @($set | Where-Object { -not (Test-Tweak $_) })
    if (-not $todo) { Set-Status 'Everything in that setup is already active.'; return }
    $q = "Apply $($todo.Count) tweak(s) from this setup?`n`n" + (($todo | ForEach-Object { "  - $($_.Title)" }) -join "`n") + "`n`nTweaks you already have on stay on. Every change is backed up."
    if ((Show-Dialog $AppName $q @('Yes', 'No') 'question') -eq 'Yes') { Invoke-TweakSet $todo }
})

$ui.SwAutoClean.Add_Click({
    try {
        if ($ui.SwAutoClean.IsChecked) { Enable-AutoClean; Set-Status 'Weekly auto-clean is on. It will clean the items that are ticked right now.' }
        else { Unregister-ScheduledTask -TaskName $AutoTask -Confirm:$false -ErrorAction Stop; Set-Status 'Weekly auto-clean is off.' }
    } catch { Set-Status "Auto-clean change failed: $($_.Exception.Message)" $true }
    Show-AutoClean
})

$ui.BtnBench.Add_Click({
    Set-Busy $true 'Benchmark running...'; $ui.BtnBench.IsEnabled = $false; $ui.BtnBenchReset.IsEnabled = $false
    $script:BenchProg.Stage = 0; Set-BenchStage 0; Set-CarDriving $true; $BenchTimer.Start()
    Invoke-Bg $BenchWork $script:BenchProg {
        param($out)
        Set-Busy $false; $ui.BtnBench.IsEnabled = $true; $ui.BtnBenchReset.IsEnabled = $true
        $BenchTimer.Stop(); Set-BenchStage 6; Set-CarDriving $false
        try {
            $run = $out | ConvertFrom-Json -ErrorAction Stop
            $runs = @(Read-Bench) + $run
            if (-not (Test-Path $DataDir)) { New-Item $DataDir -ItemType Directory -Force | Out-Null }
            ConvertTo-Json @($runs) -Depth 3 | Set-Content $BenchFile -Encoding UTF8
            Show-Bench $runs -Animate
            $ui.TxtBenchStage.Text = "Finished! Grade $($ui.TxtGrade.Text)."
            Set-Status $(if ($runs.Count -eq 1) { 'Baseline saved. Apply tweaks, restart, then run the benchmark again.' } else { 'Benchmark finished.' })
        } catch { $ui.TxtBenchOut.Text = "Benchmark failed:`r`n$out"; $ui.TxtBenchStage.Text = 'The race crashed. Details are in the full results table.'; Set-Status 'Benchmark failed.' $true }
    }
})
$ui.BtnBenchReset.Add_Click({
    Remove-Item $BenchFile -ErrorAction SilentlyContinue
    Show-Bench @(); Set-BenchStage -1; $ui.TxtBenchStage.Text = 'Baseline cleared. The next race becomes your new baseline.'; Set-Status 'Baseline cleared. The next run becomes the new baseline.'
})

$ui.BtnBoostHigh.Add_Click({ Add-BoostFromUi 3 })
$ui.BtnBoostAbove.Add_Click({ Add-BoostFromUi 6 })

$Window.Add_ContentRendered({
    if ($ui.Intro.Visibility -eq 'Visible') { Start-Intro }
    Invoke-AfterIntro {
    Update-Score
    try { Show-SystemInfo } catch { Set-Status "Could not read all system info: $($_.Exception.Message)" $true }
    $script:SensorPS = [powershell]::Create().AddScript($SensorWork.ToString()).AddArgument($Sensors)
    [void]$script:SensorPS.BeginInvoke()
    $LiveTimer.Start()
    # automatic safety net: one restore point per day, made in the background as soon as the app opens
    if ($AppSettings.Restore) {
        $script:RestoreRunning = $true
        Invoke-Bg $RestoreWork @{ SkipIfRecent = $true } { param($out) $script:RestoreRunning = $false; Show-RestoreResult $out }
    } else { $ui.TxtSafety.Text = 'Safety: daily restore point is off (Settings). Tweak backups and Undo still work.' }
    if ($ui.Intro.Visibility -ne 'Visible' -and -not $SelfTest -and -not $ScreenshotDir) { Show-Welcome }   # with the intro, its fade shows it
    if (-not $ScreenshotDir) { $GameTimer.Start(); if ($null -eq $script:LibGames) { Start-LibScan }; Set-Hotkeys ($AppSettings.Hotkeys -ne $false); $DiscordTimer.Start(); Update-Discord; if ($AppSettings.EqOn) { $why = Start-EqEngine; if ($why) { Set-Status "EQ: $why" $true } } }
    if (-not $ScreenshotDir -and $AppSettings.StartPage -and $ui["$($AppSettings.StartPage)"] -and "$($AppSettings.StartPage)" -ne 'NavDash') { $ui["$($AppSettings.StartPage)"].IsChecked = $true }
    if ("$(Get-Content $UpdTriedFile -ErrorAction SilentlyContinue)".Trim() -eq "v$AppVersion") { Remove-Item $UpdTriedFile -ErrorAction SilentlyContinue; Set-Status "Updated to v$AppVersion. See what's new under Settings > All releases." }
    if (-not $ScreenshotDir) { Show-UpdateResult }
    if (-not $ScreenshotDir -and $AppSettings.AutoUpdate) { Start-AppUpdCheck }
    if (-not $ScreenshotDir -and -not (Test-ColorDefault $script:ColorKept)) { Set-ScreenColor $script:ColorKept }
    }
})
$Window.Add_Closed({ $LiveTimer.Stop(); $Sensors.Run = $false; if ($script:Keep) { & $script:Keep.Revert } })

# ---------------------------------------------------------------- auto-update from GitHub releases
$ui.TxtVersion.Text = "v$AppVersion  $([char]0xB7)  every change can be undone"
$UpdTriedFile = Join-Path $DataDir 'update-tried.txt'   # the release tag the last auto-install went for
$UpdateCheckWork = {
    param($repo, [switch]$NoApi)   # -NoApi: self-test of the fallback
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    if (-not $NoApi) {
        try {
            $r = Invoke-RestMethod "https://api.github.com/repos/$repo/releases/latest" -TimeoutSec 15 -Headers @{ 'User-Agent' = 'HypeTweaks-Updater' }
            $a = @($r.assets | Where-Object { $_.name -like '*.exe' })[0]
            if ($a) { return (@{ Tag = $r.tag_name; Url = $a.browser_download_url; Digest = $a.digest; Page = $r.html_url; Size = [long]$a.size; Notes = "$($r.body)" } | ConvertTo-Json -Compress) }
        } catch { }
    }
    # the API allows 60 calls an hour per internet address (shared on many networks); the plain release links have no such limit
    try {
        $req = [Net.HttpWebRequest]::Create("https://github.com/$repo/releases/latest"); $req.Method = 'HEAD'; $req.AllowAutoRedirect = $false; $req.Timeout = 15000; $req.UserAgent = 'HypeTweaks-Updater'
        $res = $req.GetResponse(); $loc = "$($res.Headers['Location'])"; $res.Close()
        $tag = [regex]::Match($loc, '/releases/tag/([\w.-]+)$').Groups[1].Value
        if (-not $tag) { return '' }
        $base = "https://github.com/$repo/releases/download/$tag"
        $sum = try { [regex]::Match((New-Object Net.WebClient).DownloadString("$base/Hype.Tweaks.exe.sha256"), '\b[0-9a-fA-F]{64}\b').Value } catch { '' }   # published by release.yml
        $dg = $null; if ($sum) { $dg = "sha256:$sum" }
        @{ Tag = $tag; Url = "$base/Hype.Tweaks.exe"; Digest = $dg; Page = "https://github.com/$repo/releases/tag/$tag"; Size = 0; Notes = '' } | ConvertTo-Json -Compress
    } catch { '' }   # offline or no release yet: stay quiet
}
# downloads next to the running exe (same drive, so the swap is one move) and checks the sha256 GitHub publishes for the file
$UpdateDownloadWork = {
    param($o)
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $ProgressPreference = 'SilentlyContinue'
        $want = [regex]::Match("$($o.Digest)", '^sha256:([0-9a-fA-F]{64})$')
        if (-not $want.Success) { throw 'the release has no checksum, so it cannot be verified' }   # never install an unverified file
        if ($o.Url -notmatch '^https://github\.com/') { throw 'the download is not on GitHub' }
        for ($i = 1; $i -le 3; $i++) {   # a dropped connection should not cost the update
            try { Invoke-WebRequest $o.Url -OutFile $o.Dest -UseBasicParsing -TimeoutSec 300 -ErrorAction Stop; break }
            catch { if ($i -eq 3) { throw "download failed ($($_.Exception.Message))" }; Start-Sleep -Seconds (2 * $i) }
        }
        if ((Get-FileHash $o.Dest -Algorithm SHA256).Hash -ne $want.Groups[1].Value) { throw 'download is damaged (checksum mismatch)' }
        $fs = [IO.File]::OpenRead($o.Dest); $mz = $fs.ReadByte() -eq 0x4D -and $fs.ReadByte() -eq 0x5A; $fs.Close()
        if (-not $mz) { throw 'download is not a Windows program' }
        'OK'
    } catch { Remove-Item $o.Dest -Force -ErrorAction SilentlyContinue; "ERR: $($_.Exception.Message)" }
}
function Test-NewerVersion([string]$Tag, [string]$Current) {
    $v = $null; [version]::TryParse($Tag.TrimStart('v', 'V'), [ref]$v) -and $v -gt [version]$Current
}
# the running exe is locked: a hidden helper waits for process $WaitPid to exit (15 s at most, then ends it), swaps in the new
# file and starts it. If the old exe is still held (a second copy, antivirus), it is renamed aside, which Windows allows for a
# running exe, and the new one takes its place. The result goes to $Log, which the next start reports.
function Start-SwapHelper([int]$WaitPid, [string]$New, [string]$Exe, [string]$Log = (Join-Path $DataDir 'update-log.txt'), [switch]$NoStart) {
    $q = { param($p) "'" + $p.Replace("'", "''") + "'" }
    $old = "$Exe.$([guid]::NewGuid().ToString('n').Substring(0, 6)).old"   # unique: an older .old may still be running
    $cmd = "`$p = Get-Process -Id $WaitPid -ErrorAction SilentlyContinue; if (`$p -and -not `$p.WaitForExit(15000)) { Stop-Process -Id $WaitPid -Force -ErrorAction SilentlyContinue; Start-Sleep -Milliseconds 500 }
`$ok = `$false; `$err = ''
for (`$i = 0; `$i -lt 10 -and -not `$ok; `$i++) { try { Move-Item -LiteralPath $(& $q $New) -Destination $(& $q $Exe) -Force -ErrorAction Stop; `$ok = `$true } catch { `$err = `$_.Exception.Message; Start-Sleep -Milliseconds 500 } }
if (-not `$ok) { try { Move-Item -LiteralPath $(& $q $Exe) -Destination $(& $q $old) -ErrorAction Stop; Move-Item -LiteralPath $(& $q $New) -Destination $(& $q $Exe) -ErrorAction Stop; `$ok = `$true } catch { `$err = `$_.Exception.Message; if (-not (Test-Path -LiteralPath $(& $q $Exe))) { Move-Item -LiteralPath $(& $q $old) -Destination $(& $q $Exe) -ErrorAction SilentlyContinue } } }
Set-Content -LiteralPath $(& $q $Log) -Value `$(if (`$ok) { 'OK' } else { `"FAIL `$err`" }) -ErrorAction SilentlyContinue
$(if (-not $NoStart) { "Start-Process -FilePath $(& $q $Exe)" })"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))   # computed first: inline in -ArgumentList it would not parse
    Start-Process powershell.exe -WindowStyle Hidden -PassThru -ArgumentList '-NoProfile', '-EncodedCommand', $enc
}
# release notes are the commit message (see release.yml): bullets kept, links and sign-offs dropped
function Format-ReleaseNotes([string]$Body) {
    $l = @($Body -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^(Co-Authored-By|\*\*Full Changelog|Full Changelog|## )' } |
        ForEach-Object { ($_ -replace '^[-*]\s+', "$([char]0x2022) " -replace '\(?https?://\S+\)?', '' -replace '\*\*|__|`', '').Trim() } | Where-Object { $_ })
    if ($l) { $l -join "`n" } else { 'Fixes and improvements.' }
}
function Start-AppUpdCheck([switch]$Manual) {
    $ui.TxtAppUpd.Text = 'Checking...'; $ui.BtnAppUpdCheck.IsEnabled = $false
    Invoke-Bg $UpdateCheckWork $UpdateRepo { param($out) $ui.BtnAppUpdCheck.IsEnabled = $true; Show-UpdateOffer $out -Manual:$script:UpdManual; if ($ui.PageAbout.IsVisible) { Show-About } }
    $script:UpdManual = [bool]$Manual
}
function Show-UpdateOffer([string]$Out, [switch]$Manual) {
    $r = try { $Out | ConvertFrom-Json -ErrorAction Stop } catch { $null }   # offline, rate-limited or odd reply: stay quiet
    $script:AppUpdChecked = Get-Date
    if (-not $r -or -not $r.Tag) { $ui.TxtAppUpd.Text = "Could not reach GitHub. Check your connection and try again."; if ($Manual) { Set-Status 'Update check failed: no connection.' $true }; return }
    if (-not (Test-NewerVersion $r.Tag $AppVersion)) {
        $ui.TxtAppUpd.Text = "You're on the latest version. Checked $((Get-Date).ToString('t'))."; $ui.UpdStateIcon.Text = [char]0xE73E; $ui.UpdStateIcon.Foreground = '#3DDC97'
        if ($Manual) { Set-Status "You're on the latest version (v$AppVersion)." }
        return
    }
    $script:UpdInfo = $r
    $ui.TxtAppUpd.Text = "Version $($r.Tag.TrimStart('v')) is ready to install."; $ui.UpdStateIcon.Text = [char]0xE896; $ui.UpdStateIcon.Foreground = '#FF4A62'
    $ui.TxtUpdPill.Text = "Update to $($r.Tag)"; $ui.BtnUpdPill.Visibility = 'Visible'; $ui.TxtVersion.Visibility = 'Collapsed'
    Show-UpdatePopup
    # auto-install on open; one try per version, so a swap that fails (exe locked) cannot restart the app in a loop
    $tried = "$(Get-Content $UpdTriedFile -ErrorAction SilentlyContinue)".Trim()
    if (-not $Manual -and $AppSettings.AutoUpdate -and (Test-RunningExe) -and $r.Url -and $tried -ne $r.Tag) {
        Set-Content $UpdTriedFile $r.Tag
        $ui.BtnUpdNow.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Button]::ClickEvent)))
    }
}
function Start-Anim($Target, $Prop, [double]$To, [int]$Ms, $Ease = $null, [int]$Delay = 0) {
    $a = New-Object Windows.Media.Animation.DoubleAnimation $To, ([TimeSpan]::FromMilliseconds($Ms))
    if ($Ease) { $a.EasingFunction = $Ease }; if ($Delay) { $a.BeginTime = [TimeSpan]::FromMilliseconds($Delay) }
    $Target.BeginAnimation($Prop, $a)
}
function Show-UpdatePopup {
    $r = $script:UpdInfo; if (-not $r) { return }
    $ui.UpdTitle.Text = "$AppName $($r.Tag)"; $ui.UpdFrom.Text = "You have v$AppVersion$(if ($r.Size) { "  $([char]0xB7)  $([math]::Round($r.Size / 1KB)) KB download" })"
    $ui.UpdNotes.Text = Format-ReleaseNotes $r.Notes
    $ui.UpdProgBox.Visibility = 'Collapsed'; $ui.BtnUpdNow.IsEnabled = $true; $ui.BtnUpdLater.IsEnabled = $true; $ui.TxtUpdNow.Text = 'Update now'; $ui.BtnUpdManual.Visibility = 'Collapsed'; $ui.UpdProgTxt.ClearValue([Windows.Controls.TextBlock]::ForegroundProperty)
    $ui.UpdOverlay.Visibility = 'Visible'; $ui.UpdOverlay.Opacity = 0
    $back = New-Object Windows.Media.Animation.BackEase -Property @{ EasingMode = 'EaseOut'; Amplitude = 0.5 }
    Start-Anim $ui.UpdOverlay ([Windows.UIElement]::OpacityProperty) 1 200
    Start-Anim $ui.UpdCard ([Windows.UIElement]::OpacityProperty) 1 260
    foreach ($p in [Windows.Media.ScaleTransform]::ScaleXProperty, [Windows.Media.ScaleTransform]::ScaleYProperty) { Start-Anim $ui.UpdScale $p 1 420 $back }
    Start-Anim $ui.UpdShift ([Windows.Media.TranslateTransform]::YProperty) 0 420 $back
    $pop = New-Object Windows.Media.Animation.ElasticEase -Property @{ EasingMode = 'EaseOut'; Oscillations = 2; Springiness = 5 }
    foreach ($p in [Windows.Media.ScaleTransform]::ScaleXProperty, [Windows.Media.ScaleTransform]::ScaleYProperty) { Start-Anim $ui.UpdIconSc $p 1 800 $pop 180 }
    $spin = New-Object Windows.Media.Animation.DoubleAnimation 0, 360, ([TimeSpan]::FromSeconds(8)); $spin.RepeatBehavior = 'Forever'
    $ui.UpdRot.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, $spin)
}
function Hide-UpdatePopup {
    Start-Anim $ui.UpdOverlay ([Windows.UIElement]::OpacityProperty) 0 160
    foreach ($p in [Windows.Media.ScaleTransform]::ScaleXProperty, [Windows.Media.ScaleTransform]::ScaleYProperty) { Start-Anim $ui.UpdScale $p 0.9 160 }
    Start-Anim $ui.UpdShift ([Windows.Media.TranslateTransform]::YProperty) 20 160
    $t = New-Object Windows.Threading.DispatcherTimer; $t.Interval = [TimeSpan]::FromMilliseconds(170)
    $t.Add_Tick({ $this.Stop(); $ui.UpdRot.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, $null); $ui.UpdOverlay.Visibility = 'Collapsed'; $ui.UpdCard.Opacity = 0; $ui.UpdScale.ScaleX = 0.8; $ui.UpdScale.ScaleY = 0.8; $ui.UpdShift.Y = 30; $ui.UpdIconSc.ScaleX = 0; $ui.UpdIconSc.ScaleY = 0 })
    $t.Start()
}
function Show-UpdateFailed([string]$Why) {   # every failure offers the release page, so nobody is stuck on an old version
    $ui.UpdProgBox.Visibility = 'Visible'; $ui.UpdProgTxt.Text = "Update failed: $Why"; $ui.UpdProgTxt.Foreground = '#FF7A8C'
    $ui.TxtUpdNow.Text = 'Try again'; $ui.BtnUpdNow.IsEnabled = $true; $ui.BtnUpdLater.IsEnabled = $true; $ui.BtnUpdManual.Visibility = 'Visible'
}
$ui.BtnUpdManual.Add_Click({ Start-Process explorer.exe $(if ($script:UpdInfo.Page) { $script:UpdInfo.Page } else { "https://github.com/$UpdateRepo/releases/latest" }) })
# after an update: say it worked, or why it did not, and clear the old exe the swap left behind
function Show-UpdateResult {
    if (-not (Test-RunningExe)) { return }
    $exe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    Get-ChildItem -LiteralPath (Split-Path $exe) -Filter "$(Split-Path $exe -Leaf).*.old" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath "$exe.new" -Force -ErrorAction SilentlyContinue
    $log = Join-Path $DataDir 'update-log.txt'; $res = "$(Get-Content $log -ErrorAction SilentlyContinue)".Trim(); Remove-Item $log -ErrorAction SilentlyContinue
    if ($res -like 'FAIL*') { Set-Status "The last update could not be installed ($($res.Substring(4).Trim())). Settings > Check for updates tries again." $true }
    elseif ($AppSettings.SeenVersion -and "$($AppSettings.SeenVersion)" -ne $AppVersion) { Set-Status "Updated to v$AppVersion. See what's new in Settings > Updates." }
    if ("$($AppSettings.SeenVersion)" -ne $AppVersion) { Set-AppSetting 'SeenVersion' $AppVersion }
}
$ui.BtnUpdLater.Add_Click({ Hide-UpdatePopup; Set-Status "Update saved for later: click ""Update to $($script:UpdInfo.Tag)"" in the sidebar any time." })
$ui.BtnUpdPill.Add_Click({ Show-UpdatePopup })
$ui.UpdOverlay.Add_MouseLeftButtonDown({ if ($_.OriginalSource -eq $ui.UpdOverlay -and $ui.BtnUpdLater.IsEnabled) { Hide-UpdatePopup } })
$ui.BtnUpdNow.Add_Click({
    $r = $script:UpdInfo
    $exe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    if (-not $r.Url -or $exe -match '\\(powershell|pwsh)\.exe$') { Start-Process explorer.exe $r.Page; Hide-UpdatePopup; return }   # running the .ps1: the release page has the exe
    $script:UpdExe = $exe; $script:UpdNew = "$exe.new"
    $ui.BtnUpdNow.IsEnabled = $false; $ui.BtnUpdLater.IsEnabled = $false; $ui.TxtUpdNow.Text = 'Downloading...'
    $ui.UpdProgBox.Visibility = 'Visible'; $ui.UpdProg.Value = 0; $ui.UpdProgTxt.Text = 'Starting download...'
    $script:UpdProgTimer = New-Object Windows.Threading.DispatcherTimer; $script:UpdProgTimer.Interval = [TimeSpan]::FromMilliseconds(120)
    $script:UpdProgTimer.Add_Tick({
        $len = (Get-Item -LiteralPath $script:UpdNew -ErrorAction SilentlyContinue).Length
        if ($len -and $script:UpdInfo.Size) { $ui.UpdProg.Value = [math]::Min(100, 100 * $len / $script:UpdInfo.Size); $ui.UpdProgTxt.Text = "$([math]::Round($len / 1KB)) of $([math]::Round($script:UpdInfo.Size / 1KB)) KB" }
    })
    $script:UpdProgTimer.Start()
    Invoke-Bg $UpdateDownloadWork @{ Url = $r.Url; Digest = $r.Digest; Dest = $script:UpdNew } {
        param($out)
        $script:UpdProgTimer.Stop()
        if ($out -ne 'OK') { Show-UpdateFailed ($out -replace '^ERR:\s*'); return }
        $ui.UpdProg.Value = 100; $ui.UpdProgTxt.Text = 'Verified. Installing and restarting...'; $ui.TxtUpdNow.Text = 'Restarting...'
        try { [void](Start-SwapHelper $PID $script:UpdNew $script:UpdExe) } catch { Show-UpdateFailed $_.Exception.Message; return }
        $script:UpdExit = $true   # end the process for sure (see the last line): the helper cannot swap the exe while it runs
        $t = New-Object Windows.Threading.DispatcherTimer; $t.Interval = [TimeSpan]::FromMilliseconds(700); $t.Add_Tick({ $this.Stop(); $Window.Close() }); $t.Start()
    }
})

# ---------------------------------------------------------------- settings page
$StartTask = 'Hype Tweaks (start with Windows)'
$ConfigDir = Join-Path $DataDir 'configs'
function Test-RunningExe { [Diagnostics.Process]::GetCurrentProcess().ProcessName -notmatch '^(powershell|pwsh)$' }
function Show-Settings {
    $ui.TxtUpdVer.Text = "$AppName v$AppVersion"
    if (-not $script:AppUpdChecked) { $ui.TxtAppUpd.Text = 'Not checked yet this session.' }
    $ui.SwAutoUpd.IsChecked = [bool]$AppSettings.AutoUpdate; $ui.SwRestore.IsChecked = [bool]$AppSettings.Restore; $ui.SwConfirm.IsChecked = [bool]$AppSettings.Confirm
    $ui.SwAlerts.IsChecked = [bool]$AppSettings.Alerts; Show-AccentRow
    $ui.SwStartWin.IsChecked = [bool](Get-ScheduledTask -TaskName $StartTask -ErrorAction SilentlyContinue)
    $ui.SwStartWin.IsEnabled = Test-RunningExe
    if (-not (Test-RunningExe)) { $ui.TxtStartWin.Text = 'Available in the .exe version.' }
    $n = @((Read-Backup).Keys).Count
    $ui.TxtDataInfo.Text = "Backups of $n changed setting(s), configs and app settings are kept in $DataDir. Your license and backups survive updates."
    $ui.TxtAbout.Text = "$AppName v$AppVersion"
    $ui.TxtAcct.Text = if ($AppUser) { "Logged in as $AppUser" } else { 'Logged in (no username saved)' }
    Show-Configs
    Show-License
}
function Show-Configs {
    $ui.CfgList.Children.Clear()
    $files = @(Get-ChildItem $ConfigDir -Filter *.json -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
    if (-not $files) { [void]$ui.CfgList.Children.Add((New-Card 'No saved configs yet' 'Click "Save current setup" to keep a snapshot of the tweaks you have on now.' @() $null)); return }
    foreach ($f in $files) {
        $cnt = try { @((Get-Content $f.FullName -Raw | ConvertFrom-Json).tweaks).Count } catch { 0 }
        $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'
        foreach ($a in @('Apply', 'Btn'), @('Export', 'Ghost'), @('Delete', 'Danger')) {
            $b = New-Object Windows.Controls.Button; $b.Content = $a[0]; $b.Style = $Window.FindResource($a[1]); $b.Tag = @{ Act = $a[0]; Path = $f.FullName; Name = $f.BaseName }
            $b.Margin = '0,0,8,0'; [void]$sp.Children.Add($b)
            $b.Add_Click({
                $t = $this.Tag
                switch ($t.Act) {
                    'Apply' {
                        try { $set = @(Read-SetupFile $t.Path) } catch { Set-Status "Could not read $($t.Name): $($_.Exception.Message)" $true; return }
                        $todo = @($set | Where-Object { -not (Test-Tweak $_) })
                        if (-not $todo) { Set-Status "Everything in ""$($t.Name)"" is already on."; return }
                        if ((Show-Dialog "Apply ""$($t.Name)""?" ("Turns on $($todo.Count) tweak(s):`n" + (($todo | Select-Object -First 12 | ForEach-Object { "$([char]0x2022) $($_.Title)" }) -join "`n") + $(if ($todo.Count -gt 12) { "`n and $($todo.Count - 12) more" }) + "`n`nTweaks you already have stay on. Every change is backed up.") @('Apply', 'Cancel') 'question') -eq 'Apply') { Invoke-TweakSet $todo }
                    }
                    'Export' {
                        $dlg = New-Object Microsoft.Win32.SaveFileDialog; $dlg.Filter = 'Hype Tweaks setup (*.json)|*.json'; $dlg.FileName = "$($t.Name).json"
                        if ($dlg.ShowDialog()) { Copy-Item $t.Path $dlg.FileName -Force; Set-Status "Exported ""$($t.Name)"" to $($dlg.FileName)." }
                    }
                    'Delete' { if ((Show-Dialog "Delete ""$($t.Name)""?" 'Only the saved config is deleted. Your current tweaks do not change.' @('Delete', 'Cancel') 'danger') -eq 'Delete') { Remove-Item $t.Path -Force; Show-Configs; Set-Status "Deleted config ""$($t.Name)""." } }
                }
            })
        }
        [void]$ui.CfgList.Children.Add((New-Card $f.BaseName "$cnt tweak(s)  $([char]0xB7)  saved $($f.LastWriteTime.ToString('g'))" @() $sp))
    }
}
$ui.BtnAppUpdCheck.Add_Click({ Start-AppUpdCheck -Manual })
$ui.BtnChangelog.Add_Click({ Start-Process explorer.exe "https://github.com/$UpdateRepo/releases" })
$ui.SwAutoUpd.Add_Click({ Set-AppSetting AutoUpdate ([bool]$ui.SwAutoUpd.IsChecked) })
$ui.SwRestore.Add_Click({ Set-AppSetting Restore ([bool]$ui.SwRestore.IsChecked) })
$ui.SwConfirm.Add_Click({ Set-AppSetting Confirm ([bool]$ui.SwConfirm.IsChecked) })
$ui.SwStartWin.Add_Click({
    try {
        if ($ui.SwStartWin.IsChecked) {
            $exe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
            $a = New-ScheduledTaskAction -Execute $exe -Argument '-Minimized'
            $tr = New-ScheduledTaskTrigger -AtLogOn -User ([Security.Principal.WindowsIdentity]::GetCurrent().Name)
            $pr = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Highest   # no UAC prompt at sign-in
            $st = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)
            Register-ScheduledTask -TaskName $StartTask -Action $a -Trigger $tr -Principal $pr -Settings $st -Description 'Starts Hype Tweaks minimized at sign-in' -Force -ErrorAction Stop | Out-Null
            Set-Status 'Hype Tweaks will start minimized when you sign in.'
        } else { Unregister-ScheduledTask -TaskName $StartTask -Confirm:$false -ErrorAction Stop; Set-Status 'Hype Tweaks no longer starts with Windows.' }
    } catch { Set-Status "Could not change startup: $($_.Exception.Message)" $true }
    $ui.SwStartWin.IsChecked = [bool](Get-ScheduledTask -TaskName $StartTask -ErrorAction SilentlyContinue)
})
$ui.BtnCfgSave.Add_Click({
    if ((Show-Dialog 'Save current setup' 'Give this config a name (for example "Valorant" or "Before experimenting").' @('Save', 'Cancel') 'question' "My setup $((Get-Date).ToString('yyyy-MM-dd'))") -ne 'Save') { return }
    $name = ("$DialogInput".Trim() -replace '[\\/:*?"<>|]', '-'); if (-not $name) { return }
    New-Item $ConfigDir -ItemType Directory -Force | Out-Null
    $n = Export-Setup (Join-Path $ConfigDir "$name.json"); Show-Configs; Set-Status "Saved config ""$name"" ($n tweak(s))."
})
$ui.BtnCfgImport.Add_Click({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog; $dlg.Filter = 'Hype Tweaks setup (*.json)|*.json'
    if (-not $dlg.ShowDialog()) { return }
    try { [void](Read-SetupFile $dlg.FileName) } catch { Set-Status "Import failed: $($_.Exception.Message)" $true; return }
    New-Item $ConfigDir -ItemType Directory -Force | Out-Null; Copy-Item $dlg.FileName (Join-Path $ConfigDir ([IO.Path]::GetFileName($dlg.FileName))) -Force
    Show-Configs; Set-Status "Imported $([IO.Path]::GetFileNameWithoutExtension($dlg.FileName)). Click Apply to use it."
})
$ui.BtnOpenData.Add_Click({ New-Item $DataDir -ItemType Directory -Force | Out-Null; Start-Process explorer.exe $DataDir })
$ui.BtnUndoAll.Add_Click({ $ui.BtnRevertAll.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Button]::ClickEvent))) })
$ui.BtnResetApp.Add_Click({
    if ((Show-Dialog 'Reset app settings?' "Puts the Settings switches back to default, resets your screen colors and forgets the selected game profile.`n`nYour tweaks, backups, saved configs and license are kept." @('Reset', 'Cancel') 'warn') -ne 'Reset') { return }
    Remove-Item $SettingsFile, $ProfileFile -ErrorAction SilentlyContinue
    $script:AppSettings = @{ AutoUpdate = $true; Restore = $true; Confirm = $false }
    Reset-ScreenColor
    Show-Settings; Set-Status 'App settings reset.'
})
$ui.BtnGitHub.Add_Click({ Start-Process explorer.exe "https://github.com/$UpdateRepo" })
$ui.BtnAboutUpd.Add_Click({ Start-AppUpdCheck -Manual; $ui.TxtAboutUpd.Text = 'Checking...' })
$ui.BtnAboutNews.Add_Click({ Start-Process explorer.exe "https://github.com/$UpdateRepo/releases" })
$ui.BtnAboutBug.Add_Click({ Start-Process explorer.exe "https://github.com/$UpdateRepo/issues/new" })
$ui.BtnReport.Add_Click({ Start-Process explorer.exe "https://github.com/$UpdateRepo/issues/new" })

# ---------------------------------------------------------------- self-test (no admin needed): .\Hype Tweaks.ps1 -SelfTest
if ($SelfTest) {
    foreach ($t in $Tweaks) { [void](Test-Tweak $t) }
    $BackupFile = Join-Path $env:TEMP 'hypetweaks-selftest.json'; $DataDir = $env:TEMP
    Remove-Item $BackupFile -ErrorAction SilentlyContinue
    $k = 'HKCU:\Software\HypeTweaksSelfTest'
    Remove-Item $k -Recurse -ErrorAction SilentlyContinue
    Set-RegValue $k 'A' 5 'DWord'
    $t = @{ Id = 'st'; Title = 'st'; Regs = @((Reg $k 'A' 1), (Reg $k 'B' 'x' 'String'), (Reg $k 'C' -1)) }
    Invoke-Tweak $t; if (-not (Test-Tweak $t)) { throw 'apply failed' }
    Invoke-Tweak $t   # applying twice must keep the original backup
    Undo-Tweak $t
    if ((Get-RegValue $k 'A').Value -ne 5 -or (Get-RegValue $k 'B') -or (Get-RegValue $k 'C')) { throw 'revert failed' }
    if ((Read-Backup).ContainsKey('st')) { throw 'backup not cleared' }
    Remove-Item $k -Recurse; Remove-Item $BackupFile
    [void](New-Card 'A & <b>' "it's" @('Recommended', 'Custom') $null)
    [void]@(Get-StartupItems); [void]@(Get-Boosted); [void]@(Get-BloatInstalled)
    if ($null -eq (Get-PowerSetting '2a737441-1930-4402-8d77-b2bebba308a3' '48e6b7a6-50f5-4782-a5d4-53bb8f07e226')) { throw 'power setting read failed' }
    $ids = $Tweaks | ForEach-Object Id; if (($ids | Select-Object -Unique).Count -ne $ids.Count) { throw 'duplicate tweak id' }
    # search moves cards and puts every one back
    $placed = { @($ui.SearchList.Children | Where-Object { $_ -isnot [Windows.Controls.WrapPanel] }).Count + (('Perf', 'Display', 'Input', 'Mouse', 'Keys', 'Net', 'Tcp', 'Pad', 'Audio', 'Disk', 'Svc', 'Priv', 'Win', 'Fan' | ForEach-Object { $ui["List$_"].Children.Count }) | Measure-Object -Sum).Sum }
    $ui.TxtSearch.Text = 'mouse'; if (-not $SearchTimer.IsEnabled) { throw 'search wait not started' }; $SearchTimer.Stop(); Update-Search $ui.TxtSearch.Text   # as if typing paused
    if ($ui.SearchList.Children.Count -lt 2 -or (& $placed) -ne $Cards.Count) { throw 'search failed' }
    $ui.TxtSearch.Text = ''
    if ($ui.SearchList.Children.Count -ne 0 -or (& $placed) -ne $Cards.Count -or $ui.PageDash.Visibility -ne 'Visible') { throw 'search restore failed' }
    # export / import round trip, and a foreign file is rejected
    $sf = Join-Path $env:TEMP 'hypetweaks-setup-test.json'
    $cards0 = $Cards[0]; $cards0.Sw.IsChecked = $true
    $n = Export-Setup $sf; if (@(Read-SetupFile $sf).Count -ne $n -or $n -lt 1) { throw 'export/import mismatch' }
    '{"app":"Other","tweaks":["powerplan"]}' | Set-Content $sf
    $bad = $false; try { [void](Read-SetupFile $sf) } catch { $bad = $true }; if (-not $bad) { throw 'foreign setup accepted' }
    Remove-Item $sf
    # auto-clean script survives encoding and runs (dry run)
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes((Get-AutoCleanScript $(foreach ($k in $CleanKeys) { $ui["Chk$k"].IsChecked = $k -notin 'Update', 'DelivOpt', 'Recycle' }; $ao = Get-CleanOptions $false; $ao.DryRun = $true; $ao))))
    powershell.exe -NoProfile -NonInteractive -EncodedCommand $enc; if ($LASTEXITCODE -ne 0) { throw 'auto-clean script failed' }
    if ($enc.Length -gt 30000) { throw 'auto-clean command too long' }
    # benchmark produces sane numbers and formats
    $run = & $BenchWork | ConvertFrom-Json
    if ($run.LatAvg -le 0 -or $run.Cpu -le 0 -or $run.CpuN -le $run.Cpu -or $run.Mem -le 0 -or $run.DiskR -le 0) { throw "benchmark failed: $($run | ConvertTo-Json -Compress)" }
    [void](Format-Bench @($run, $run))
    $old = [pscustomobject]@{ Date = 'x'; LatAvg = 1.5; LatP99 = 2; Cpu = 50; Ping = 20; Jitter = 1 }   # a v1.6 run, without the new tests
    Show-Bench @($old, $run); if ($ui.BenchTiles.Children.Count -lt 7 -or $ui.TxtGrade.Text -notmatch '^[SABCD]$') { throw 'bench tiles' }
    if ((Get-BenchGrade 1000) -ne 'S' -or (Get-BenchGrade 10) -ne 'D' -or (Get-BenchPoints ([pscustomobject]@{ Jitter = 0 }) $BenchParts[7]) -ne 1500) { throw 'bench grading' }
    Show-Bench @()
    # history survives save/reload over several runs (flat list, not nested)
    $BenchFile = Join-Path $env:TEMP 'hypetweaks-bench-test.json'; Remove-Item $BenchFile -ErrorAction SilentlyContinue
    foreach ($i in 1..3) { ConvertTo-Json @(@(Read-Bench) + $run) -Depth 3 | Set-Content $BenchFile -Encoding UTF8 }
    $rb = @(Read-Bench); Remove-Item $BenchFile
    if ($rb.Count -ne 3 -or $rb[0].LatAvg -ne $run.LatAvg) { throw "bench history: $($rb.Count) runs read back" }
    # cleaner dry run raises no errors (e.g. for browsers that are not installed)
    $ce = @(& $CleanWork @{ DryRun = $true; Temp = $true; Browser = $true; Dumps = $true; Shader = $true } 2>&1 | Where-Object { $_ -is [Management.Automation.ErrorRecord] })
    if ($ce.Count) { throw "cleaner errors: $($ce[0])" }
    # 1.12: every cleaner item (Recycle Bin too) is measured and lands in the JSON
    $all = @{ DryRun = $true }; foreach ($k in $CleanKeys) { $all[$k] = $true }
    $co = @(& $CleanWork $all 2>&1); if (@($co | Where-Object { $_ -is [Management.Automation.ErrorRecord] }).Count) { throw "cleaner errors (all): $(@($co | Where-Object { $_ -is [Management.Automation.ErrorRecord] })[0])" }
    $cj = ("$(@($co | Where-Object { "$_" -like '#JSON *' })[-1])").Substring(6) | ConvertFrom-Json
    foreach ($k in $CleanKeys) { if ($null -eq $cj.Sizes.$k) { throw "cleaner did not measure $k" } }
    if ($ui.CleanGrid.Children.Count -ne $CleanItems.Count) { throw 'cleaner tiles' }
    $Error.Clear(); Show-CleanResult ($co -join "`n") $true; if ($Error.Count -or $ui.TxtCleanTotal.Text -eq 'Click Analyze') { throw "cleaner total: $($Error[0])" }
    "cleaner: $(Format-Size $cj.Total) found ($(($CleanKeys | ForEach-Object { "$_ $(Format-Size $cj.Sizes.$_)" }) -join ', '))"
    # predicted FPS: card matching (specific names first, laptops scaled) and the estimate rules
    $gs = @{ 'NVIDIA GeForce RTX 4070 Ti SUPER' = 68; 'NVIDIA GeForce RTX 4070' = 50; 'AMD Radeon RX 5700' = 21; 'AMD Radeon RX 7600 XT' = 32; 'NVIDIA GeForce GTX 1660 SUPER' = 16; 'NVIDIA GeForce RTX 4070 Laptop GPU' = 36 }
    foreach ($n in $gs.Keys) { if ([math]::Round((Get-GpuScore $n)) -ne $gs[$n]) { throw "gpu score $n = $(Get-GpuScore $n)" } }
    if ($null -ne (Get-GpuScore 'Microsoft Basic Display Adapter')) { throw 'unknown gpu should have no score' }
    $er = Get-FpsEstimate ($FpsGames | Where-Object { $_[0] -eq 'Elden Ring' }) 100 1 1080 'High' $false; if ($er.Fps -ne 60 -or $er.By -ne 'cap') { throw "fps cap: $($er | ConvertTo-Json -Compress)" }
    $va = Get-FpsEstimate $FpsGames[1] 100 1 1080 'High' $false; if ($va.Fps -ne 600 -or $va.By -ne 'CPU') { throw "fps cpu bound: $($va | ConvertTo-Json -Compress)" }
    $lo = Get-FpsEstimate $FpsGames[0] 30 1 2160 'Ultra' $false; $hi = Get-FpsEstimate $FpsGames[0] 30 1 2160 'Ultra' $true; if ($hi.Fps -le $lo.Fps) { throw 'upscaling does not help' }
    Show-Fps; if ($ui.FpsList.Children.Count -ne $FpsGames.Count -or $ui.FpsRes.Children.Count -ne 3) { throw 'fps list' }
    "fps: $GpuName = class $(Get-GpuScore "$GpuName"), cpu x$([math]::Round((Get-CpuFactor), 2)), $($script:FpsRes)p"
    # stick curve: deadzone gives 0, full tilt gives 100%, always rising
    if ([math]::Abs((Get-CurveOut 0.5 0 0 0 1) - 0.5) -gt 1e-9) { throw 'curve rounds' }
    if ((Get-CurveOut 0.05 0.08 0 0.02 1.5) -ne 0 -or [math]::Abs((Get-CurveOut 1 0.08 0.1 0.02 2) - 1) -gt 1e-9) { throw 'curve ends' }
    $prev = -1; foreach ($i in 0..20) { $y = Get-CurveOut ($i / 20) 0.08 0.1 0.02 2.2; if ($y -lt $prev) { throw 'curve not rising' }; $prev = $y }
    if ($ui.CurveLine.Points.Count -ne 41 -or (Get-SteamCurve 1) -ne 'Linear' -or (Get-SteamCurve 0.6) -ne 'Aggressive') { throw 'curve preview' }
    # new pages render
    Show-Rec; if (-not $ui.RecList.Children.Count -or $ui.RecGame.Children.Count -lt 6 -or $ui.RecHw.Children.Count -lt 5) { throw 'recommended page' }
    Show-Mouse; Show-FilterKeys; if ($ui.FkPresets.Children.Count -ne $FkPresets.Count -or $ui.SlPtr.Value -lt 1) { throw 'mouse / keyboard page' }
    Show-BoostPresets; if ($ui.BoostPresets.Children.Count -ne $BoostGames.Count) { throw 'boost presets' }
    if (@($BoostGames.Values | ForEach-Object { $_ } | Where-Object { $_ -notmatch '^[A-Za-z0-9_\-\. ]+\.exe$' }).Count) { throw 'bad preset exe name' }
    if ($ui.DashChecks.Children.Count -ne $DashTiles.Count) { throw 'dashboard switches' }
    $AppSettings.DashHidden = @('DashPing'); Set-DashLayout; if ($ui.DashPing.Visibility -ne 'Collapsed' -or $ui.DashCpu.Visibility -ne 'Visible') { throw 'dashboard layout' }
    $AppSettings.DashHidden = @(); Set-DashLayout
    Update-MonExtra; Start-Sleep -Milliseconds 300; Update-MonExtra
    $Tasks.Refresh(); Update-TaskStats; if ($ui.TkCount.Text -notmatch '^\d+$') { throw 'task stats' }
    foreach ($id in 'tcpautotune', 'tcprss', 'tcpheur', 'tcpts', 'tcpecn', 'tcprsc') { $t = $Tweaks | Where-Object Id -eq $id; if (-not "$(& $t.Tcp[0])") { throw "tcp read $id" } }
    "tcp: $(($Tweaks | Where-Object Cat -eq 'Tcp' | Where-Object Tcp | ForEach-Object { "$($_.Id)=$(& $_.Tcp[0])" }) -join ', '); telemetry tasks $(@(Get-TeleTasks).Count); filter keys flags $(Get-FkFlags)"
    Show-SystemInfo; if ($ui.HealthList.Children.Count -lt 8) { throw 'health rows' }
    "health: $($ui.TxtHealthSum.Text); monitor: $($Mon.Clock.Val.Text), disk $($Mon.Disk.Val.Text), net $($Mon.Net.Val.Text), commit $($Mon.Commit.Val.Text)"
    "bench: latency avg $($run.LatAvg) ms, p99 $($run.LatP99) ms, cpu $($run.Cpu)/$($run.CpuN), mem $($run.Mem) GB/s, disk R $($run.DiskR) W $($run.DiskW) MB/s, ping $($run.Ping) ms, score $(Get-BenchTotal $run) ($(Get-BenchGrade (Get-BenchTotal $run)))"
    # ring, cards, sensors, update check
    Set-Ring 50; if (-not $ui.RingArc.Data) { throw 'ring failed' }; Set-Ring 100; Set-Ring 0
    if (@($Cards | Where-Object { -not $_.Undo -or -not $_.Strip }).Count) { throw 'card parts missing' }
    $s = [hashtable]::Synchronized(@{ Run = $true; Once = $true }); & $SensorWork $s
    "sensors: gpu $($s.Gpu)%, gpu temp $($s.GpuTemp), cpu temp $($s.CpuTemp), vram $([math]::Round($s.Vram / 1GB, 2)) GB of $([math]::Round($VramTotal / 1GB, 1)) GB ($GpuName)"
    $Sensors.Gpu = $s.Gpu; $Sensors.GpuTemp = $s.GpuTemp; $Sensors.Vram = $s.Vram; Update-Sensors 12 40 'x'
    if ((Invoke-Hidden 'powercfg.exe' @('/getactivescheme')) -notmatch $GuidRx) { throw 'hidden powercfg failed' }
    $u = & $UpdateWork | ConvertFrom-Json
    "updates: $(@($u.Gpus).Count) gpu(s), $(@($u.Pending).Count) pending, reboot pending $($u.RebootPending), $(@($u.BadDevices | Where-Object { $_ }).Count) bad device(s), last update $($u.LastUpdateDays) days ago"
    # new pages: monitor modes, winget table, installed apps, adapter matching, tool links
    $hz = [HT.Native]::DisplayHz(); if ($hz[0] -le 0 -or $hz[1] -lt $hz[0]) { throw "display modes not read: $hz" }
    $hd = 'Name'.PadRight(20) + 'Id'.PadRight(22) + 'Version'.PadRight(10) + 'Available'.PadRight(11) + 'Source'
    $wt = "   - `r   \ `r$hd`n$('-' * 70)`n$('Git'.PadRight(20) + 'Git.Git'.PadRight(22) + '2.45.0'.PadRight(10) + '2.47.1'.PadRight(11) + 'winget')`r`n$('Discord'.PadRight(20) + 'Discord.Discord'.PadRight(22) + '1.0.9'.PadRight(10) + '1.0.9170')`r`n2 upgrades available.`r`n"
    $wr = @(Read-WingetTable $wt)
    if ($wr.Count -ne 2 -or $wr[0].Id -ne 'Git.Git' -or $wr[0].Available -ne '2.47.1' -or $wr[1].Version -ne '1.0.9' -or $wr[1].Available -ne '1.0.9170') { throw "winget table: $($wr | Out-String)" }
    if (@(Read-WingetTable 'No installed package found matching input criteria.').Count) { throw 'winget empty output' }
    $apps = @(Get-InstalledApps); if ($apps.Count -lt 3) { throw 'installed apps not read' }
    $nic = ($Tweaks | Where-Object Id -eq 'ethintmod'); [void](Test-Tweak $nic)
    if ($ui.ToolGrid.Children.Count -ne $ToolLinks.Count -or $ui.DlList.Children.Count -ne 2 * $Downloads.Count) { throw 'tool links missing' }
    if (@($script:DlButtons | Where-Object { $_.Tag.Id -notmatch '^[\w.+-]+$' }).Count) { throw 'bad winget id' }   # ids go into a command line
    foreach ($bad in 'https://x.com/a" --exec calc', 'https://x.com/a\', 'file:///C:/x', 'notaurl', 'https://a b') { if (Get-MediaArgs $bad 'mp3' 'C:\D') { throw "media link let through: $bad" } }
    $ma = Get-MediaArgs 'https://www.youtube.com/watch?v=jNQXAC9IVRw&t=1' 'mp4' 'C:\D'; if ($ma -notmatch '-P "C:\\D" .* -- https://www\.youtube\.com/watch\?v=jNQXAC9IVRw&t=1$' -or $ma -notmatch 'merge-output-format mp4' -or $ma -notmatch '--encoding utf-8' -or (Get-MediaArgs 'https://a.b/c' 'mp3' 'C:\D') -notmatch '^-x --audio-format mp3 ') { throw "media args: $ma" }
    if (-not (Test-Path (Get-DownloadsDir)) -or $MediaParts.Count -ne 3 -or @($MediaParts | Where-Object { $_.Url -notmatch '^https://github\.com/' -or $_.Sums -notmatch '^https://github\.com/' }).Count) { throw 'media tool' }
    $hx = 'a' * 64; $hy = 'b' * 64; if ((Get-SumFor "$hx  yt-dlp`n$hy  yt-dlp.exe`n" 'yt-dlp.exe') -ne $hy -or (Get-SumFor "`r`nAlgorithm : SHA256`r`nHash      : $($hx.ToUpper())`r`n" 'deno.zip') -ne $hx.ToUpper() -or (Get-SumFor "$hx  a.zip`n$hy  b.zip" 'c.zip')) { throw 'checksum lookup' }
    "media: tools ready $(Test-MediaReady) in $MediaDir"
    "new pages: $($hz[0]) of $($hz[1]) Hz, $($apps.Count) installed apps, $(@(Get-NicMatches $nic).Count) ethernet match(es), $(@($PadRegs).Count / 3) usb controller(s), $(@($BtRegs).Count / 3) bluetooth adapter(s), usb3 link power $(Get-PowerSetting '2a737441-1930-4402-8d77-b2bebba308a3' 'd4e98f31-5ffe-4ce1-be31-1b38b384c009')"
    if ($Cards.Count -ne $Tweaks.Count) { throw 'card count mismatch' }
    # 1.4: startup flags, task list, system details, screen color, display modes, profiles, controller
    $si = @(Get-StartupItems); if (-not $si.Count -or @($si | Where-Object { $_.Enabled -isnot [bool] }).Count) { throw 'startup items' }
    "startup: $($si.Count) items, $(@($si | Where-Object { -not $_.Enabled }).Count) disabled"
    $tl = New-Object HT.TaskList; $tl.Refresh(); Start-Sleep -Milliseconds 300; $tl.Refresh()
    if ($tl.Rows.Count -lt 20 -or -not @($tl.Rows | Where-Object Id -eq $PID).Count) { throw "task list: $($tl.Rows.Count) rows" }
    $tl.SetFilter("$PID"); if (@($tl.View).Count -ne 1) { throw 'task filter' }; $tl.SortBy('Mem'); $tl.SortBy('Name')
    $sys = & $SysWork | ConvertFrom-Json
    foreach ($k in 'Windows', 'Processor', 'Memory', 'Graphics', 'Storage') { if (-not $sys.$k) { throw "system details: no $k" } }
    "system details: $(@($sys.PSObject.Properties).Count) sections"
    if (-not [HT.Native]::SetGamma(0, 0, 1, 0)) { throw 'gamma ramp' }
    $r = [HT.Native]::GammaRamp(0.1, 0.1, 1.2, -0.3); if ($r.Count -ne 768 -or $r[255] -lt $r[128] -or $r[767] -ge $r[255]) { throw 'gamma math' }
    $cm = [HT.Native]::CurrentMode(); if (@([HT.Native]::ListModes()) -notcontains "$($cm[0]) x $($cm[1]) @ $($cm[2]) Hz") { throw 'display modes' }
    foreach ($p in $Profiles.Values) { foreach ($id in $p.On) { if (-not ($Tweaks | Where-Object Id -eq $id)) { throw "profile uses unknown tweak $id" } } }
    Show-Profiles; if ($ui.ProfileList.Children.Count -ne $Profiles.Count + 1) { throw 'profile cards' }
    Show-Color; if (-not $ui.ModeList.Items.Count) { throw 'color page' }
    if ($ui.PadSlots.Children.Count -ne 5 -or $ui.ListFan.Children.Count -ne 1) { throw 'controller slots / fan card' }
    # names with hidden control characters (e.g. Roblox's uninstall entry ends in a NUL) must still make a card
    if ((New-Card "Roblox Player for x$([char]0)" "a$([char]1)b" @('Tag')).GetType().Name -ne 'Border') { throw 'card with NUL failed' }
    $ed = [byte[]](0,255,255,255,255,255,255,0, 30,109, 0x7F,0x5B, 1,1,1,1, 12,31, 1,4, 0xB5, 60,34, 0x78) + [byte[]](,0 * 30)
    $ed += [byte[]](0x56,0x5E, 0x00,0xA0,0xA0, 0xA0,0x29,0x50, 0x30,0x20,0x35,0x00, 0x55,0x50,0x21, 0,0,0x1A)   # 2560x1440, 597x336 mm
    $ed += [byte[]](0,0,0,0xFC,0) + [Text.Encoding]::ASCII.GetBytes("LG ULTRAGEAR`n") + [byte[]](0,0,0,0xFF,0) + [Text.Encoding]::ASCII.GetBytes("123ABC`n      ") + [byte[]](,0 * 20)
    $ep = Read-Edid $ed
    if ($ep.Maker -ne 'GSM' -or $ep.Name -ne 'LG ULTRAGEAR' -or $ep.Serial -ne '123ABC' -or $ep.W -ne 2560 -or $ep.H -ne 1440 -or $ep.Inch -ne 27 -or $ep.Year -ne 2021) { throw "edid: $($ep | ConvertTo-Json -Compress)" }
    "monitors: $((Get-MonitorInfo | ForEach-Object { "$($_.Maker) $($_.Name) $($_.W)x$($_.H)@$($_.Hz)/$($_.MaxHz) $($_.Link) $($_.Inch)in HDR $($_.Hdr) $($_.Bits)bit main=$($_.Main)" }) -join ' | ')"
    Show-Monitors; if (-not $ui.MonList.Children.Count) { throw 'monitor cards' }
    Show-Debloat; if (@($script:BloatBoxes).Count -ne @($script:BloatFound).Count) { throw 'debloat tiles' }
    $ui.TxtBloatFind.Text = 'zzz-none'; if (@($script:BloatBoxes | Where-Object Visibility -eq 'Visible').Count) { throw 'debloat search' }; $ui.TxtBloatFind.Text = ''
    if ($BloatApps.Count -lt 60) { throw "bloat list: $($BloatApps.Count)" }
    "debloat: $($BloatApps.Count) known, $(@($script:BloatFound).Count) installed here, onedrive $([bool](Get-OneDrivePath))"
    Show-Fans; if ($ui.FanApps.Children.Count -lt 2) { throw 'fan apps' }
    "fans: $($ui.TxtFanPc.Text), vendor app $(if ($script:FanPc.Vendor) { $FanVendors[$script:FanPc.Vendor][0] } else { 'none' }), profile $(@($FanProfiles.Keys | Where-Object { $ui[$_].IsChecked }) -join ',') (max $(Get-PowerIndex SUB_PROCESSOR PROCTHROTTLEMAX), cooling $(Get-PowerIndex SUB_PROCESSOR SYSCOOLPOL))"
    $ad = [HT.Audio]::Default(); "audio: $(if ($ad) { "default output $($ad[0]), muted $($ad[1]), volume $($ad[2])%" } else { 'no playback device' })"
    # color keeper: its script parses, and the gamma read-back sees the identity curve after a reset
    $kt = $null; $ke = $null; [void][Management.Automation.Language.Parser]::ParseInput((Get-ColorKeeperScript), [ref]$kt, [ref]$ke); if ($ke.Count) { throw "color keeper script: $($ke[0].Message)" }
    [void][HT.Native]::SetGamma(0, 0, 1, 0); if (-not [HT.Native]::GammaIs(0, 0, 1, 0) -or [HT.Native]::GammaIs(0.3, 0, 1, 0)) { throw 'gamma read-back' }
    # keep bar: a second kind of change keeps the first; Revert runs only the pending one
    $script:kt = @()
    Start-Keep 'a' { $script:kt += 'revert a' } { $script:kt += 'save a' }; Start-Keep 'b' { $script:kt += 'revert b' } { $script:kt += 'save b' }; Stop-Keep $false
    if (($script:kt -join ',') -ne 'save a,revert b' -or $script:Keep -or $ui.KeepBar.Visibility -ne 'Collapsed') { throw "keep bar: $($script:kt -join ',')" }
    "nvidia: $(if ($NvOk) { "driver settings readable, vibrance $([HT.Native]::GetVibrance())%" } else { 'not present' })"
    # updater: version compare, and the release lookup does not throw
    if (-not (Test-NewerVersion 'v1.4' '1.3') -or (Test-NewerVersion 'v1.3' '1.3') -or (Test-NewerVersion 'v1.10' '1.9') -eq $false -or (Test-NewerVersion 'junk' '1.3')) { throw 'version compare failed' }
    "latest release: $(& $UpdateCheckWork $UpdateRepo)"
    # updater download: the real release file passes its checksum, a wrong checksum is caught and the file removed
    $rel = (& $UpdateCheckWork $UpdateRepo) | ConvertFrom-Json; $df = Join-Path $env:TEMP 'hypetweaks-dl-test.exe'
    if ((& $UpdateDownloadWork @{ Url = $rel.Url; Digest = $rel.Digest; Dest = $df }) -ne 'OK') { throw 'update download failed' }
    if ((& $UpdateDownloadWork @{ Url = $rel.Url; Digest = 'sha256:' + ('0' * 64); Dest = $df }) -notlike 'ERR*damaged*' -or (Test-Path $df)) { throw 'bad download not caught' }
    if ((& $UpdateDownloadWork @{ Url = $rel.Url; Digest = $null; Dest = $df }) -notlike 'ERR*no checksum*' -or (Test-Path $df)) { throw 'unverified download allowed' }
    Show-UpdateOffer 'not json'; Show-UpdateOffer ''; Show-UpdateOffer '{"Tag":"v0.1"}'   # must stay quiet, not throw
    # updater swap: waits for the app to exit, replaces the exe (path with a space and an apostrophe) and starts it
    $ud = Join-Path $env:TEMP "hype upd'test"; Remove-Item $ud -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory $ud | Out-Null
    $ux = Join-Path $ud 'Hype Tweaks.exe'; Copy-Item "$env:windir\System32\whoami.exe" $ux; Copy-Item "$env:windir\System32\hostname.exe" "$ux.new"
    $sleeper = Start-Process powershell.exe -WindowStyle Hidden -PassThru -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 2'
    $ul = Join-Path $ud 'log.txt'
    $hp = Start-SwapHelper $sleeper.Id "$ux.new" $ux $ul -NoStart; [void]$hp.WaitForExit(40000)
    if ((Get-FileHash $ux).Hash -ne (Get-FileHash "$env:windir\System32\hostname.exe").Hash -or (Test-Path "$ux.new") -or "$(Get-Content $ul)" -ne 'OK') { throw 'update swap failed' }
    # the old exe still running (a second copy): it is renamed aside and the new one still goes in
    Copy-Item "$env:windir\System32\PING.EXE" $ux -Force; Copy-Item "$env:windir\System32\hostname.exe" "$ux.new"
    $busy = Start-Process $ux -ArgumentList '-n', '30', '127.0.0.1' -WindowStyle Hidden -PassThru; Start-Sleep -Milliseconds 300
    $sleeper = Start-Process powershell.exe -WindowStyle Hidden -PassThru -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 1'
    $hp = Start-SwapHelper $sleeper.Id "$ux.new" $ux $ul -NoStart; [void]$hp.WaitForExit(40000); $busy | Stop-Process -Force -ErrorAction SilentlyContinue
    if ((Get-FileHash $ux).Hash -ne (Get-FileHash "$env:windir\System32\hostname.exe").Hash -or "$(Get-Content $ul)" -ne 'OK' -or -not (Get-ChildItem $ud -Filter '*.old')) { throw "locked update swap failed: $(Get-Content $ul)" }
    Remove-Item $ud -Recurse -Force -ErrorAction SilentlyContinue
    # update check without the GitHub API (rate limit): the plain release link finds the same version
    $nf = (& $UpdateCheckWork $UpdateRepo -NoApi) | ConvertFrom-Json
    if ($nf.Tag -ne $rel.Tag -or $nf.Url -notmatch "/releases/download/$([regex]::Escape($rel.Tag))/Hype\.Tweaks\.exe$") { throw "update fallback: $($nf | ConvertTo-Json -Compress)" }
    "update fallback: $($nf.Tag), checksum file $(if ($nf.Digest) { 'found' } else { 'not in this release yet' })"
    # dns box, fixer wiring, timer resolution, speed test
    if ((Get-DnsList '1.1.1.1, 8.8.8.8;2606:4700::1111 1 999.1.1.1 abc').Count -ne 3) { throw "dns list: $(Get-DnsList '1.1.1.1, 8.8.8.8;2606:4700::1111 1 999.1.1.1 abc')" }
    if ($ui.FixList.Children.Count -ne $Fixes.Count) { throw 'fixer cards missing' }
    if ((& $FixWork @{ Id = 'nope'; Hidden = ${function:Invoke-Hidden}.ToString() }) -notlike 'ERROR*unknown fix*') { throw 'fixer did not reject unknown id' }
    $tr = [HT.Native]::TimerRes(); [void][HT.Native]::SetTimerRes(10000, $true); $t2 = [HT.Native]::TimerRes()[2]; [void][HT.Native]::SetTimerRes(10000, $false)
    if ($tr[1] -le 0 -or $t2 -gt 10000) { throw "timer resolution: $tr -> $t2" }
    Show-Timer
    $st = New-Object HT.SpeedTest; $st.Run(3)
    if ($st.Error -and -not $st.Down) { "speed test skipped: $($st.Error)" } else {
        if ($st.Down -le 0 -or $st.Up -le 0 -or $st.Ping -le 0) { throw "speed test: down $($st.Down) up $($st.Up) ping $($st.Ping)" }
        "speed: $([math]::Round($st.Down)) down, $([math]::Round($st.Up)) up, ping $([math]::Round($st.Ping, 1)) ms, loaded $([math]::Round($st.LoadedDown))/$([math]::Round($st.LoadedUp)) ms, grade $((Get-LagGrade $st.Ping ([math]::Max($st.LoadedDown, $st.LoadedUp)))[0]), $([math]::Round($st.Used / 1MB)) MB; meta $(& $SpeedMetaWork)" }
    Set-SpeedGauge 50; Set-SpeedGauge 0; Show-SpeedHistory
    # genuine keys (a week key that expired 2026-01-01, a lifetime key) read back; one changed character, junk and empty are refused
    $sk = 'HT-AgC5VWkBAgME9npu8alZSIjvunGTupW5P5EBTQgSqhvzPG8QTRudEJFNoAXyryr-NeJTKekyX7mjxqt_ORP114g0MIly0Za0og=='
    $lk = 'HT-BAAAAAABAgMEeTxaAq3Jl0BBCRAhBgy1gMAP3OCXbTQwWFXdbNVlXU1EvJz8As-y3yN5LkV9a63o1viEx5xYMkJzFnTKqpuOfw=='
    $l = Test-LicenseKey $sk; if ($l.Type -ne 'Week' -or $l.Expires -ne [DateTime]'2026-01-01') { throw 'week key not read' }
    $l = Test-LicenseKey $lk; if ($l.Type -ne 'Lifetime' -or $l.Expires -ne [DateTime]::MaxValue) { throw 'lifetime key not read' }
    if ((Test-LicenseKey $sk.Replace('AgC5', 'AwC5')) -or (Test-LicenseKey 'HT-abc') -or (Test-LicenseKey '') -or (Test-LicenseKey $null)) { throw 'bad license key accepted' }
    # policy: signed file reads, tampered one does not; time math (same vectors as HypeKeygen.ps1 -SelfTest)
    $sp = '{"sig":"5wXSigs2D8WDDdupp8u0cUAMSaeCK0UzMHk/uJrpm3HhY0CA+61LPBJNSeNaRHTEtDXkjqwjK5O+JUjoX+I0Eg==","data":"{\"serial\":7,\"events\":[],\"adj\":{\"abc\":{\"add\":0,\"revoked\":true}}}"}'
    if ((Read-Policy $sp).serial -ne 7 -or (Read-Policy $sp.Replace('serial\":7', 'serial\":8')) -or (Read-Policy 'junk')) { throw 'policy signature check failed' }
    $ev = { param($t, $k, $s) @{ t = $t; kind = $k; secs = $s } }
    foreach ($v in @(
        @(2000, $null), @(1500, @{ adj = @{ x = @{ add = -500 } } }), @(-1, @{ adj = @{ x = @{ revoked = $true } } }),
        @(2100, @{ events = @((& $ev 1500 'all' 100)) }), @(2000, @{ events = @((& $ev 500 'all' 100), (& $ev 3000 'all' 100)) }),
        @(2300, @{ events = @((& $ev 1500 'pause'), (& $ev 1800 'resume')) }), @(5500, @{ events = @((& $ev 1500 'pause')) }),
        @(2200, @{ events = @((& $ev 500 'pause'), (& $ev 1200 'resume')) }), @(2000, @{ events = @((& $ev 2500 'pause')) }))) {
        $got = Get-KeyEnd 1000 2000 'x' $v[1] 5000; if ($got -ne $v[0]) { throw "Get-KeyEnd: expected $($v[0]), got $got" }
    }
    $pj = '{"events":[{"t":1500,"kind":"pause"},{"t":1800,"kind":"resume"}],"adj":{"x":{"add":-100}}}' | ConvertFrom-Json   # the app reads JSON, not hashtables
    if ((Get-KeyEnd 1000 2000 'x' $pj 5000) -ne 2200) { throw 'Get-KeyEnd on JSON policy failed' }
    # new keys: spelling, lookup in the signed policy; PC lock: only signed replies about this key on this PC count
    if ((ConvertTo-LicenseText ' HYPETWEAKS 1234-5678 9012 3456 7890 1234 ') -ne 'hypetweaks-123456789012345678901234' -or (ConvertTo-LicenseText 'hypetweaks-1') -or (ConvertTo-LicenseText $lk) -ne $lk) { throw 'key spelling' }
    $nk = 'hypetweaks-111111222222333333444444'; $nh = Get-Sha256Hex $nk; $savedPol = $Policy
    $script:Policy = [pscustomobject]@{ serial = 1; events = @(); adj = [pscustomobject]@{}; keys = [pscustomobject]@{ $nh.Substring(0, 12) = [pscustomobject]@{ h = $nh.Substring(0, 32); type = 'Month'; made = 1000; end = 2593000 } } }
    $l = Test-LicenseKey 'hypetweaks-111111-222222-333333-444444'
    if ($l.Type -ne 'Month' -or $l.LockHash -ne $nh -or $l.Canon -ne $nk -or $l.Expires -ne [DateTimeOffset]::FromUnixTimeSeconds(2593000).UtcDateTime) { throw 'new key not read' }
    if (Test-LicenseKey 'hypetweaks-111111-222222-333333-444445') { throw 'unlisted key accepted' }
    $script:Policy = $savedPol
    $pcid = Get-PcId; if ($pcid -notmatch '^[0-9A-F]{16}$') { throw "pc id: $pcid" }; $script:PcId = $null; if ((Get-PcId) -ne $pcid) { throw 'pc id not stable' }
    $realEc = $LockEc; $script:LockEc = New-Object Security.Cryptography.ECDsaCng 256
    $mk = { param($st, $pc) $t = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); @{ h = $nh; pc = $pc; status = $st; t = $t; sig = [Convert]::ToBase64String($LockEc.SignData([Text.Encoding]::UTF8.GetBytes("$nh|$pc|$st|$t"))) } | ConvertTo-Json -Compress }
    if ((Read-LockReply (& $mk 'ok' $pcid) $nh).status -ne 'ok') { throw 'lock reply refused' }
    if (Read-LockReply (& $mk 'ok' 'AAAAAAAAAAAAAAAA') $nh) { throw 'reply for another PC accepted' }
    if (Read-LockReply ((& $mk 'taken' $pcid) -replace 'taken', 'ok') $nh) { throw 'tampered reply accepted' }
    if (Read-LockReply (& $mk 'ok' $pcid) ('0' * 64)) { throw 'reply for another key accepted' }
    $script:LockEc = $realEc
    if (-not $LockOn -and ((Invoke-LockCheck @{ Canon = 'x' }) -ne 'ok' -or -not (Test-LockProof @{ Canon = 'x' }))) { throw 'lock off must let keys through' }
    "license: pc id $(Format-PcId $pcid), new keys and lock replies ok"
    # key window: expired key cannot activate, lifetime key can and lights up its tile; settings page fills in
    [void](New-KeyWindow 'x' 'Quit')
    $KeyUi.TxtUser.Text = ''; $KeyUi.TxtKey.Text = " $lk`n"; if ($KeyUi.BtnActivate.IsEnabled) { throw 'login allowed without a username' }
    $KeyUi.TxtUser.Text = 'tester'
    $KeyUi.TxtKey.Text = $sk; if ($KeyUi.BtnActivate.IsEnabled -or $KeyUi.TxtState.Text -notmatch 'expired') { throw 'expired key not flagged' }
    $KeyUi.TxtKey.Text = " $lk`n"; if (-not $KeyUi.BtnActivate.IsEnabled -or $KeyUi.TierLifetime.Opacity -ne 1 -or $KeyUi.TierDay.Opacity -eq 1) { throw 'lifetime key not shown' }
    $License = @{ Type = 'Week'; Expires = [DateTime]::UtcNow.AddDays(3.5) }; Show-License
    if ($ui.LicLeft.Text -ne '3d 12h 0m left' -and $ui.LicLeft.Text -ne '3d 11h 59m left' -or [math]::Round($ui.LicBar.Value) -ne 50) { throw "settings license wrong: $($ui.LicLeft.Text) $($ui.LicBar.Value)" }
    # 1.13: history, game configs, setup codes, frame stats, live FPS reader, theme, exclusions, per-game flags, new pages
    Add-History 'st' 'Self-test tweak' 'Applied'; if (@(Read-History)[-1].Id -ne 'st') { throw 'history' }; Show-History; if (-not $ui.HistList.Children.Count) { throw 'history page' }
    foreach ($fx in @(
        @(@{ Fmt = 'ini'; Set = [ordered]@{ bUseVSync = 'False' } }, "[S]`r`nbUseVSync=True`r`nbUseVSyncX=True", "[S]`r`nbUseVSync=False`r`nbUseVSyncX=True"),
        @(@{ Fmt = 'quoted'; Set = [ordered]@{ 'setting.mat_vsync' = '0' } }, "`t`"setting.mat_vsync`"`t`t`"1`"`n`t`"setting.mat_vsync_mode`"`t`"1`"", "`t`"setting.mat_vsync`"`t`t`"0`"`n`t`"setting.mat_vsync_mode`"`t`"1`""),
        @(@{ Fmt = 'ow'; Set = [ordered]@{ VerticalSyncEnabled = '0' } }, "VerticalSyncEnabled = `"1`"", "VerticalSyncEnabled = `"0`""),
        @(@{ Fmt = 'colon'; Set = [ordered]@{ enableVsync = 'false' } }, "version:3465`nenableVsync:true", "version:3465`nenableVsync:false"))) {
        $r = Set-CfgText $fx[1] $fx[0]; if ($r[0] -cne $fx[2] -or $r[1] -ne 1) { throw "game config $($fx[0].Fmt): $($r[0])" }
        if ((Set-CfgText $r[0] $fx[0])[1] -ne 0) { throw "game config $($fx[0].Fmt) changed twice" }
    }
    if ((Set-CfgText 'nothing=here' @{ Fmt = 'ini'; Set = [ordered]@{ bUseVSync = 'False' } })[0] -ne 'nothing=here') { throw 'game config added a key' }
    $tf = Join-Path $env:TEMP 'ht-cfg-test.ini'; Remove-Item "$tf.hypebak" -ErrorAction SilentlyContinue
    [IO.File]::WriteAllText($tf, "[S]`r`nbUseVSync=True`r`n", (New-Object Text.UnicodeEncoding($false, $true))); $orig = [IO.File]::ReadAllBytes($tf)
    $fc = @{ Name = 'Test'; Proc = 'zzz-no-such-game'; Fmt = 'ini'; Files = { $tf }; Set = [ordered]@{ bUseVSync = 'False' } }
    if ((Invoke-GameCfg $fc) -ne 1 -or (Read-TextKeep $tf)[0] -notmatch 'bUseVSync=False' -or [IO.File]::ReadAllBytes($tf)[0] -ne 0xFF -or -not (Test-Path "$tf.hypebak")) { throw 'game config write' }
    if ((Invoke-GameCfg $fc) -ne 0) { throw 'game config applied twice' }
    [void](Undo-GameCfg $fc); if ((Compare-Object $orig ([IO.File]::ReadAllBytes($tf))) -or (Test-Path "$tf.hypebak")) { throw 'game config restore' }
    Remove-Item $tf
    $code = Get-SetupCode; $want = @($Cards | Where-Object { $_.Sw.IsChecked }).Count; if (@(Read-SetupCode $code).Count -ne $want -or $code -notmatch '^HT1-') { throw "setup code round trip ($want)" }
    foreach ($bad in 'HT1-', 'xyz', 'HT1-!!!!', 'HT1-AAAA', ('HT1-' + 'A' * 9000)) { $n = try { @(Read-SetupCode $bad).Count } catch { 0 }; if ($n) { throw "bad setup code accepted: $($bad.Substring(0, [math]::Min(12, $bad.Length)))" } }
    $csv = Join-Path $env:TEMP 'ht-fps-test.csv'
    (@('Application,ProcessID,MsBetweenPresents') + @(1..990 | ForEach-Object { 'game.exe,1,10.0' }) + @(1..10 | ForEach-Object { 'game.exe,1,50.0' })) | Set-Content $csv
    $fst = Get-FrameStats $csv; if ($fst.Frames -ne 1000 -or [math]::Abs($fst.Avg - 96.2) -gt 0.05 -or $fst.Low1 -ne 20 -or $fst.Low01 -ne 20) { throw "frame stats: $($fst | ConvertTo-Json -Compress)" }
    (@('Application,ProcessID,MsCPUBusy,MsCPUWait') + @(1..100 | ForEach-Object { 'game.exe,1,4,6' })) | Set-Content $csv
    if ((Get-FrameStats $csv).Avg -ne 100) { throw 'frame stats (PresentMon 2 columns)' }
    Remove-Item $csv
    $fs = New-Object HT.FpsStream; $fs.Feed('Application,ProcessID,MsBetweenPresents', [string[]](1..600 | ForEach-Object { 'g.exe,42,4.000' }))
    if ([math]::Abs($fs.Fps(42) - 250) -gt 1.5 -or $fs.Fps(7) -ne -1) { throw "live fps: $($fs.Fps(42))" }
    $tm = @{}; foreach ($k in [HT.Theme]::Map.Keys) { $tm[$k] = [HT.Theme]::Map[$k] }; [HT.Theme]::Map.Clear(); [HT.Theme]::Map['FF2E4A'] = '2E7BFF'
    $th = [HT.Theme]::Apply("<B Background='#ff2e4a' X='#22FF2E4A' Y='#FF7A8F'/>"); [HT.Theme]::Map.Clear(); foreach ($k in $tm.Keys) { [HT.Theme]::Map[$k] = $tm[$k] }
    foreach ($k in @($Accents.Keys)) { if ($Accents[$k] -and @($Accents[$k]).Count -ne $AccentKeys.Count) { throw "accent $k" } }
    if ($th -ne "<B Background='#2E7BFF' X='#222E7BFF' Y='#FF7A8F'/>") { throw "theme: $th" }
    $xd = Join-Path $env:TEMP 'ht-excl-test'; New-Item $xd -ItemType Directory -Force | Out-Null
    if ((Test-ExclusionPath 'C:\') -or (Test-ExclusionPath $env:windir) -or (Test-ExclusionPath "$env:windir\System32") -or (Test-ExclusionPath $env:USERPROFILE) -or (Test-ExclusionPath $env:ProgramFiles) -or (Test-ExclusionPath 'Z:\nope') -or -not (Test-ExclusionPath $xd)) { throw 'exclusion safety' }
    Remove-Item $xd
    $fx = 'C:\HypeTweaksSelfTest\game.exe'
    Set-RegValue $LayersKey $fx '~ RUNASADMIN' 'String'; Set-FsoOff $fx $true
    if ((Get-RegValue $LayersKey $fx).Value -ne '~ RUNASADMIN DISABLEDXMAXIMIZEDWINDOWEDMODE' -or -not (Test-FsoOff $fx)) { throw 'fso flag on' }
    Set-FsoOff $fx $false; if ((Get-RegValue $LayersKey $fx).Value -ne '~ RUNASADMIN') { throw 'fso flag off' }
    Remove-ItemProperty -LiteralPath $LayersKey -Name $fx; Set-FsoOff $fx $true; Set-FsoOff $fx $false; if (Get-RegValue $LayersKey $fx) { throw 'fso flag left behind' }
    Set-GpuPref $fx $true; if (-not (Test-GpuPref $fx)) { throw 'gpu pref' }; Set-GpuPref $fx $false; if (Get-RegValue $GpuPrefKey $fx) { throw 'gpu pref left behind' }
    foreach ($t in @($Tweaks | Where-Object Cat -eq 'Svc')) { if ($t.Svcs -and @($t.Regs).Count -ne @($t.Svcs).Count) { throw "service tweak $($t.Id)" } }
    $ui.TxtSearch.Text = 'storage'; $SearchTimer.Stop(); Update-Search $ui.TxtSearch.Text; if ($ui.SearchList.Children[0] -isnot [Windows.Controls.WrapPanel]) { throw 'page search' }; $ui.TxtSearch.Text = ''
    Show-Audio; if (-not $ui.TxtAudioDev.Text) { throw 'audio page' }
    Show-StorageResult (& $DiskWork); if ($ui.DiskList.Children.Count -lt 2 -or -not $ui.TxtPage.Text) { throw 'storage page' }
    Show-SecResult (& $SecWork); if ($ui.SecList.Children.Count -lt 5) { throw 'security page' }
    Show-GpuResult 'NVIDIA GeForce RTX 4060 Laptop GPU, 566.36, 61, [N/A], [N/A], [N/A], 210, 3105, 405, 8001, 3, 412, 8188, P8, [N/A], 4, 8, 8'
    if ($GpuT.Fan[0].Text -ne 'n/a' -or $GpuT.Pcie[0].Text -ne 'n/a' -or $GpuT.Temp[0].Text -ne '61°C' -or $GpuT.Core[0].Text -ne '210 MHz' -or $ui.TxtGpuNote.Text) { throw "gpu n/a: $($GpuT.Fan[0].Text) $($GpuT.Pcie[0].Text) $($ui.TxtGpuNote.Text)" }
    Show-GpuResult $(if ($NvSmi) { & $GpuWork $NvSmi } else { '' }); if ($ui.GpuGrid.Children.Count -ne 8 -or $GpuT.Load[0].Text -eq '--') { throw 'graphics card page' }
    $script:LibGames = @((& $LibWork $BoostGames | ConvertFrom-Json) | ForEach-Object { $_ }) | Where-Object { $_ }; Show-Lib
    if ((ConvertTo-Mac '02-1a-2b-3c-4d-5e') -ne '021A2B3C4D5E' -or (ConvertTo-Mac '01-00-5E-00-00-01') -or (ConvertTo-Mac 'xyz') -or (ConvertTo-Mac '00:00:00:00:00:00')) { throw 'mac parse' }
    foreach ($i in 1..50) { $m = New-RandomMac; if (-not (ConvertTo-Mac $m) -or "$($m[1])" -notmatch '[26AE]') { throw "random mac $m" } }
    if ((Format-Mac '021A2B3C4D5E') -ne '02-1A-2B-3C-4D-5E') { throw 'mac format' }
    Show-Mac; if (-not $ui.MacList.Children.Count) { throw 'mac list' }
    $realLib = $script:LibGames
    $script:LibGames = @([pscustomobject]@{ Name = 'Test Game: Deluxe'; Dir = $env:TEMP; Store = 'Steam'; Exe = $null; Launch = 'steam://rungameid/1'; Img = "$env:windir\Web\Screen\img100.jpg" }); Show-Lib
    if ($ui.LibHub.Children.Count -ne 1 -or $ui.LibHub.Children[0].ContextMenu.Items.Count -lt 3) { throw 'game hub' }
    $ui.TxtLibFind.Text = 'zzz'; if ($ui.LibHub.Children[0].Visibility -ne 'Collapsed') { throw 'hub filter' }; $ui.TxtLibFind.Text = 'deluxe'; if ($ui.LibHub.Children[0].Visibility -ne 'Visible') { throw 'hub filter 2' }; $ui.TxtLibFind.Text = ''
    $script:LibGames = $realLib; Show-Lib
    if (-not $Cards[0].Card.ContextMenu -or $Cards[0].Card.ContextMenu.Items.Count -ne 4) { throw 'tweak card menu' }
    # route tracer: lag at hop 3 (provider), parsing of timeouts and <1 ms
    $tr = "Tracing route to 1.1.1.1`n`n  1    <1 ms    <1 ms    <1 ms  192.168.1.1`n  2     *        *        *     Request timed out.`n  3    48 ms    45 ms    47 ms  10.20.0.1`n  4    49 ms    50 ms    48 ms  72.14.1.9`n  5    50 ms    51 ms    49 ms  1.1.1.1`n`nTrace complete."
    $hp = @(Read-Trace $tr); if ($hp.Count -ne 5 -or $hp[0].Ms -ne 1 -or $null -ne $hp[1].Ms -or $hp[2].Ip -ne '10.20.0.1') { throw "trace parse: $($hp | ConvertTo-Json -Compress)" }
    if ((Get-LagHop $hp).N -ne 3) { throw 'lag hop' }; if (Get-LagHop @(Read-Trace "  1  1 ms 1 ms 1 ms 192.168.1.1`n  2  9 ms 9 ms 9 ms 8.8.8.8")) { throw 'false lag' }
    Show-Trace $tr; if ($ui.TraceList.Children.Count -ne 5 -or $ui.TxtTrace.Text -notmatch 'provider') { throw "trace view: $($ui.TxtTrace.Text)" }
    Show-BootResult '[{"Date":"Dec 20","Ms":31000},{"Date":"Dec 19","Ms":52000}]'; if ($ui.BootBars.Children.Count -ne 2 -or $ui.TxtBoot.Text -notmatch '31') { throw 'boot view' }
    Show-BootResult (& $BootWork)   # real log: either bars or the "not recorded" note, never an error
    if ((Get-PollSnap 1010) -ne 1000 -or (Get-PollSnap 7400) -ne 8000 -or (Get-PollSnap 700) -ne 700 -or [HT.RawMouse]::Count -lt 0) { throw 'mouse poll' }
    if ((Format-Play 5400) -ne '1.5 h' -or (Format-Play 30) -ne '1 min' -or (Format-Ago (Get-Date).ToString('o')) -ne 'today') { throw 'playtime format' }
    $AppSettings.StretchGames = @('Valorant|1440x1080', 'A|B|1280x960'); if ((Get-StretchFor 'Valorant')[1] -ne 1080 -or (Get-StretchFor 'A|B')[0] -ne 1280 -or (Get-StretchFor 'Fortnite')) { throw 'stretch per game' }; $AppSettings.StretchGames = $null
    if ((Get-GameExeMap)['valorant-win64-shipping.exe'] -ne 'Valorant') { throw "exe map: $((Get-GameExeMap).Keys -join ',')" }
    $af = @(Get-AccentFamily '#FF2E4A'); if ($af.Count -ne 11 -or $af[0] -ne 'FF2E4A' -or $af[10] -notmatch '^FF[0-9A-F]{4}$' -or (Get-AccentFamily 'red') -or (Get-AccentFamily '#12345')) { throw "accent family: $($af -join ',')" }
    $AppSettings.CustomGames = @('My Emu|C:\Emu\emu.exe', 'Shortcut|C:\Games\x.lnk', 'bad'); $cg = @(Get-CustomGames)
    if ($cg.Count -ne 2 -or $cg[0].Name -ne 'My Emu' -or $cg[0].Exe -ne 'C:\Emu\emu.exe' -or $cg[1].Launch -ne 'C:\Games\x.lnk' -or $cg[1].Exe) { throw 'custom games' }
    if ((Get-GameExeMap)['emu.exe'] -ne 'My Emu') { throw 'custom game detection' }
    if ((New-GameTile $cg[0]).ContextMenu.Items.Count -lt 5) { throw 'custom game menu' }; $AppSettings.CustomGames = $null
    [void]@(Get-Launchers); Show-Launchers; if (-not $ui.LauncherRow.Children.Count) { throw 'launcher row' }
    Show-Customize; if ($ui.ScaleRow.Children.Count -ne 4 -or $ui.TileRow.Children.Count -ne 3) { throw 'customize' }; Set-AppScale 1.1; Set-AppScale 1; Set-Fx $false; Set-Fx $true
    if (-not $ui.NavMouse.ContextMenu) { throw 'sidebar menu' }
    if (([HT.Theme]::Parse("<TextBlock xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Text='a$([char]0)b'/>")).Text -ne 'ab') { throw 'NUL in XAML' }
    $sv2 = Convert-Sens 0.4 'Valorant' 'CS2'; if ([math]::Abs($sv2 - 1.2727) -gt 0.001 -or [math]::Abs((Get-Cm360 1 'CS2' 800) - 51.95) -gt 0.1) { throw "sensitivity: $sv2" }
    $script:SensPick = $null; Show-Sens; if ($ui.SensFrom.Children.Count -ne $SensGames.Count -or $ui.TxtSensOut.Text -notmatch '^CS2: 1\.27') { throw "sensitivity page: $($ui.TxtSensOut.Text)" }
    $AppSettings.GmGames = @('Valorant|off', 'A|B|on'); $AppSettings.GmOn = $true
    if ((Test-GmFor 'Valorant') -or -not (Test-GmFor 'A|B') -or -not (Test-GmFor 'CS2') -or (Get-GameOpt 'GmGames' 'A') -ne $null) { throw 'per-game game mode' }
    $AppSettings.GmOn = $false; $AppSettings.GmGames = $null
    $pl = New-Object System.Collections.Generic.List[int]; 30, 31, 29, 30, 200, 30 | ForEach-Object { $pl.Add($_) }
    if ((Format-SessionPing $pl 1) -ne ', ping 58 ms avg, 1 spike(s), 14.3% lost' -or (Format-SessionPing $pl.GetRange(0, 3) 0)) { throw "session ping: $(Format-SessionPing $pl 1)" }
    if ((Get-SteamId @{ Launch = 'steam://rungameid/730' }) -ne '730' -or (Get-SteamId @{ Launch = 'com.epicgames.launcher://x' })) { throw 'steam id' }
    $script:News = @{ '730' = [pscustomobject]@{ Title = 'Big patch'; Url = 'https://example.com'; Date = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() } }
    $nt = New-GameTile ([pscustomobject]@{ Name = 'CS2'; Store = 'Steam'; Launch = 'steam://rungameid/730'; Dir = $env:TEMP; Exe = $null; Img = $null; Size = 0 })
    $mi = @($nt.ContextMenu.Items | ForEach-Object { "$($_.Header)" }); $script:News = $null
    if (-not ($mi -match '^News: Big patch') -or -not ($mi -contains 'Verify game files (Steam)') -or -not ($mi -match '^Game Mode for this game')) { throw "tile menu: $($mi -join ' | ')" }
    Show-Caps (& $CapWork ''); if (-not $ui.TxtCaps.Text) { throw 'captures' }
    Show-Caps '[{"Path":"C:\\none.mp4","Name":"clip.mp4","Date":"Dec 1"}]'; if ($ui.CapList.Children.Count -ne 1) { throw 'capture tile' }
    $script:KeyTest = @{ On = $true; Up = @{ A = 0.0 }; Count = @{ A = 2 }; Chatter = @{ A = 1 }; Order = New-Object System.Collections.Generic.List[string] }; $script:KeyTest.Order.Add('A')
    Show-KeyChips; $script:KeyTest.On = $false; Show-KeyChips; if ($ui.KeyChips.Children.Count -ne 1 -or $ui.TxtKeyTest.Text -notmatch 'chattered') { throw 'key tester' }; $script:KeyTest = $null
    Add-Type -AssemblyName System.Windows.Forms; $tm = New-Object System.Windows.Forms.ContextMenuStrip; Update-TrayMenu $tm; if ($tm.Items.Count -lt 6) { throw 'tray menu' }; $tm.Dispose()
    Set-Hotkeys $true; Set-Hotkeys $false
    if ((Get-CloudMessage 'ERR:403') -notmatch 'locked' -or (Get-CloudMessage 'ERR:404') -notmatch 'server' -or (Get-CloudMessage 'ERR:0') -notmatch 'connection' -or (Get-CloudMessage '{"ok":true}')) { throw 'cloud messages' }
    if ([HT.Discord]::Send('{}') -or [HT.Discord]::Connected) { throw 'discord offline' }
    $lg = $script:LibGames; $script:LibGames = @([pscustomobject]@{ Name = 'CS2'; Launch = 'steam://rungameid/730' }); $da = Get-DiscordArt 'CS2'; $db = Get-DiscordArt ''; $script:LibGames = $lg
    if ($da.large_image -notmatch '/apps/730/header\.jpg$' -or $da.small_image -ne $DiscordLogo -or $db.large_image -ne $DiscordLogo -or $db.small_image) { throw 'discord art' }
    $AppSettings.HotkeyMap = $null; $h1 = Get-Hotkey 1; if ($h1[0] -ne 3 -or $h1[1] -ne 83 -or (Format-Hotkey 3 83) -ne 'Ctrl+Alt+S' -or (Format-Hotkey 6 0x31) -ne 'Ctrl+Shift+1') { throw "hotkey format: $(Format-Hotkey 3 83)" }
    if (-not (Set-HotkeyFromKey 1 0 0x53) -or (Set-HotkeyFromKey 1 3 71) -notmatch 'Auto Game Mode') { throw 'hotkey rules' }   # only refusals here: a saved key would write settings.json
    $AppSettings.HotkeyMap = @('1|0+117'); if ((Format-Hotkey @(Get-Hotkey 1)[0] @(Get-Hotkey 1)[1]) -ne 'F6') { throw 'hotkey saved' }
    Show-Hotkeys; if ($ui.HotkeyRows.Children.Count -ne $HotkeyActs.Count -or $ui.HotkeyRows.Children[0].Children[0].Text -ne 'Stretched res on / off' -or $ui.HotkeyRows.Children[0].Children[1].Content -ne 'F6') { throw 'hotkey rows' }
    $AppSettings.HotkeyMap = $null
    if ([math]::Abs((Convert-Sens 6.5 'Fortnite (%)' 'CS2') - 1.6412) -gt 0.001 -or [math]::Abs((Get-Cm360 10 'R6 Siege' 800) - 19.95) -gt 0.1) { throw 'sens new games' }
    $fs = New-Object HT.FpsStream; $fs.Feed('Application,ProcessID,MsBetweenPresents', [string[]]@('a.exe,10,16.6', 'a.exe,10,16.6', 'a.exe,10,16.6', 'b.exe,20,8.3', 'b.exe,20,8.3', 'b.exe,20,8.3', 'b.exe,20,8.3', 'b.exe,20,8.3'))
    if ($fs.Busiest(0) -ne 20 -or $fs.Busiest(20) -ne 10 -or $fs.Fps(20) -lt 100) { throw "fps busiest: $($fs.Busiest(0))" }
    $eb = [float[]](0.1, 0.1, 2.0, -2.0); $Eq.Set([double[]]@(0) * 10, 6); $Eq.Process($eb, 4); if ([math]::Abs($eb[0] - 0.1995) -gt 0.001 -or $eb[2] -gt 1.0 -or $eb[3] -lt -1.0) { throw "eq engine: $($eb -join ',')" }
    $ed = Get-EqDevices; if (-not $ed.Out.Count) { throw 'eq devices' }; $AppSettings.EqOn = $true; $AppSettings.EqIn = "$(@($ed.Out.Values)[0])|True"; $AppSettings.EqOut = @($ed.Out.Values)[0]
    if ((Start-EqEngine) -notmatch 'echo') { throw 'eq feedback guard' }; $AppSettings.EqOn = $null; $AppSettings.EqIn = $null; $AppSettings.EqOut = $null
    Show-Eq; if ($ui.EqBands.Children.Count -ne 10 -or $ui.EqPresets.Children.Count -ne $EqPresets.Count -or $ui.EqInRow.Children.Count -lt 2 -or $ui.EqOutRow.Children.Count -lt 1 -or $ui.TxtEqState.Text -ne 'Off') { throw 'eq page' }
    Set-EqGains $EqPresets['Bass boost']; if (@($ui.EqPresets.Children | Where-Object { $_.Tag -eq 'Bass boost' })[0].Style -ne $Window.FindResource('Btn')) { "eq preset style not marked (ok if pill style differs)" }
    Set-EqGains $EqPresets['Flat']; $script:EqGains = $null
    $ms = @([HT.Audio]::Sessions()); Show-Mixer; if ($ui.MixList.Children.Count -lt 1) { throw 'mixer' }
    "mixer: $($ms.Count) sessions, $($ui.MixList.Children.Count) rows ($(@(Get-MixApps | ForEach-Object Name) -join ', '))"
    $n = Get-NativeMode; $script:StretchPick = @($n[0], $n[1]); Show-Stretch
    if ($ui.StretchPresets.Children[0].Content -notmatch 'native' -or $ui.StretchFitRow.Children.Count -ne 3 -or $ui.StretchHzRow.Children.Count -lt 1 -or $script:StretchHz -ne (Get-ModeHz $n[0] $n[1])[0]) { throw "stretch options: $($ui.StretchPresets.Children[0].Content)" }
    "stretch: native $($n[0])x$($n[1]), hz $((Get-ModeHz $n[0] $n[1]) -join '/'), $($ui.StretchPresets.Children.Count) choices"
    if (-not $ColorPresets['OLED look'] -or -not $ui.BtnOled) { throw 'oled' }
    Show-About; $ac = @($ui.AboutList.Children | Where-Object { $_ -is [Windows.Controls.Primitives.UniformGrid] } | ForEach-Object { $_.Children.Count } | Measure-Object -Sum).Sum
    $missing = @($Pages.Keys | Where-Object { -not $AboutInfo.Contains($_) }); if ($missing -or $ac -ne $AboutInfo.Count) { throw "about: $ac cards, missing $($missing -join ',')" }
    $keys = @($NavPanel.Children | ForEach-Object { Get-NavKey $_ }); $AppSettings.NavOrder = @($keys[0], 'NavSpotify') + @($keys | Select-Object -Skip 1 | Where-Object { $_ -ne 'NavSpotify' }); Set-NavOrder
    if ($NavPanel.Children[1].Name -ne 'NavSpotify' -or $NavPanel.Children.Count -ne $NavOrig.Count) { throw "nav order: $($NavPanel.Children[1].Name)" }
    $AppSettings.NavOrder = $null; Set-NavOrder; if ($NavPanel.Children[1] -ne $NavOrig[1]) { throw 'nav order reset' }
    $AppSettings.NavOrder = @('label:OPTIMIZE', 'NavSpotify'); Set-NavOrder; if ($NavPanel.Children[1] -ne $NavOrig[1]) { throw 'old nav order not reset' }; $AppSettings.NavOrder = $null
    # sidebar groups fold; the open page stays visible; a top bar shows everything
    $AppSettings.NavFolded = @('OVERVIEW'); $ui.NavDash.IsChecked = $true; Update-NavHidden
    if ($ui.NavRec.Visibility -ne 'Collapsed' -or $ui.NavDash.Visibility -ne 'Visible' -or $ui.NavPerf.Visibility -ne 'Visible' -or $NavOrig[0].Inlines.Count -ne 2) { throw "nav fold: rec $($ui.NavRec.Visibility) dash $($ui.NavDash.Visibility) perf $($ui.NavPerf.Visibility) dock $script:Dock inlines $($NavOrig[0].Inlines.Count)" }
    $AppSettings.NavFolded = $null; Update-NavHidden; if ($ui.NavRec.Visibility -ne 'Visible') { throw 'nav unfold' }
    Step-Page 1; if (-not $ui.NavRec.IsChecked) { throw 'ctrl+tab' }; Step-Page -1; if (-not $ui.NavDash.IsChecked) { throw 'ctrl+shift+tab' }
    if (@($Pages.Values | Where-Object { -not $ui[$_].ContextMenu }).Count) { throw 'page menus' }
    Show-About; if ($ui.AboutStats.Children.Count -ne 4) { throw 'about stats' }
    Update-Spotify; if (-not $ui.TxtSpState.Text) { throw 'spotify' }; "spotify: $($ui.TxtSpState.Text) $($ui.TxtSpTitle.Text) - $($ui.TxtSpArtist.Text) [$($ui.TxtSpPos.Text)/$($ui.TxtSpLen.Text)] art $([bool]$ui.SpArt.Background)$(if (-not $ui.SpArt.Background -and $ui.TxtSpState.Text -match 'PLAY|PAUSE') { throw 'spotify album art' }) shuffle $($ui.BtnSpShuffle.Visibility) seek $($ui.SlSpPos.IsEnabled) vol $($ui.SpVolRow.Visibility)"
    if ([HT.Input]::Size -ne $(if ([IntPtr]::Size -eq 8) { 40 } else { 28 })) { throw "input size $([HT.Input]::Size)" }
    [HT.Input]::Clear(); foreach ($e in @(@('k,17,29,0', 1), @('k,65,30,0', 0), @('k,65,30,0', 0), @('k,65,30,0', 1), @('m,1', 0), @('m,1', 1), @('m,0', 0), @('m,0', 1))) { [HT.Input]::Test($e[0], [bool]$e[1]) }
    $md = [HT.Input]::StopRecord($true); if ($md -notmatch '^k,65,30,0,0,0;k,65,30,0,1,\d+;m,1,0,\d+;m,1,1,\d+$') { throw "macro record: $md" }   # Ctrl-up with no down, the key repeat and the Stop click are dropped
    [HT.Input]::Clear(); foreach ($e in @(@('k,65,30,0', 0), @('k,65,30,0', 1), @('k,17,29,0', 0), @('k,82,19,0', 0))) { [HT.Input]::Test($e[0], [bool]$e[1]) }
    if (([HT.Input]::StopRecord($false) -split ';').Count -ne 2) { throw 'macro trims the stop hotkey' }
    if ((Get-MacroInfo 'k,65,30,0,0,0;k,65,30,0,1,1500') -ne '1 presses, 1.5 s') { throw "macro info: $(Get-MacroInfo 'k,65,30,0,0,0;k,65,30,0,1,1500')" }
    $mm = $AppSettings.Macros; $AppSettings.Macros = @('Farm|k,65,30,0,0,0;k,65,30,0,1,100', 'bad'); Show-Macro
    if ($ui.MacroList.Children.Count -ne 1 -or $ui.ClickBtnRow.Children.Count -ne 3 -or $ui.AfkModeRow.Children.Count -ne 3 -or $ui.TxtMacroSub.Text -notmatch 'Ctrl\+Alt\+R') { throw 'macro page' }
    $AppSettings.Macros = $mm; [HT.Input]::StopPlay()
    [HT.Input]::Play('k,135,0,0,0,0;k,135,0,0,1,20', 2, 1, 0); $t0 = Get-Date; while ([HT.Input]::Playing -and ((Get-Date) - $t0).TotalSeconds -lt 3) { Start-Sleep -Milliseconds 20 }; if ([HT.Input]::Playing) { throw 'macro play did not finish' }   # F24: a key no app uses
    [HT.Input]::Play('k,abc,0,0,0,0', 1, 1, 0); Start-Sleep -Milliseconds 300; if ([HT.Input]::Playing) { throw 'damaged macro' }   # must end quietly, not close the app
    [HT.Input]::StartClicker(0, 10, 600000); [HT.Input]::StartAfk(0, 3600); if (-not [HT.Input]::Clicking -or -not [HT.Input]::Afk) { throw 'clicker start' }
    [HT.Input]::StopClicker(); [HT.Input]::StopAfk(); if ([HT.Input]::Clicking -or [HT.Input]::Afk) { throw 'clicker stop' }
    "hotkeys now: $((@($HotkeyActs.Keys) | ForEach-Object { Get-HkText $_ }) -join ' ')"
    $lg = $script:LibGames; $script:LibGames = @('Alpha', 'Bravo', 'Charlie', 'Delta' | ForEach-Object { [pscustomobject]@{ Name = $_; Dir = $env:TEMP; Store = 'Steam'; Exe = $null; Launch = 'steam://rungameid/1'; Img = $null } })
    $g1 = Get-GameOfDay (Get-AllGames); $g2 = Get-GameOfDay (Get-AllGames); $r = Get-GameReco (Get-AllGames) @($g1.Name); Show-Gotd
    if (-not $g1 -or $g1.Name -ne $g2.Name -or -not $r -or $r.Name -eq $g1.Name -or $ui.GotdRow.Visibility -ne 'Visible' -or -not $ui.GotdTile.Content -or -not $ui.RecoTile.Content) { throw 'game of the day' }
    "game of the day: $($g1.Name), recommend $($r.Name)"; $script:LibGames = $lg; $script:Reco = $null; Show-Lib
    $ww = $AppSettings.Widgets; $AppSettings.Widgets = @('Clock|0|0', 'Cpu|210|0', 'Nope|0|0', 'Notes|0|120'); Show-Widgets
    if ($ui.WidgetBoard.Children.Count -ne 3 -or $ui.WidgetBoard.Height -ne 276 -or -not $ui.WidgetBoard.Children[0].FindName('V').Text) { throw "widgets: $($ui.WidgetBoard.Children.Count) h $($ui.WidgetBoard.Height)" }
    $AppSettings.Widgets = @('Song|0|0', 'Gotd|240|0'); Show-Widgets   # a layout saved when Spotify was narrower
    $wa = @($ui.WidgetBoard.Children); if ([Windows.Controls.Canvas]::GetLeft($wa[1]) -lt $wa[0].Width -and [Windows.Controls.Canvas]::GetTop($wa[1]) -lt $wa[0].Height) { throw 'old widget layout overlaps' }
    $AppSettings.Widgets = @('Clock|0|0', 'Cpu|210|0', 'Nope|0|0', 'Notes|0|120'); Show-Widgets
    Add-Widget 'Song'; Add-Widget 'Song'; $sw = @($ui.WidgetBoard.Children | Where-Object Tag -eq 'Song')
    if ($sw.Count -ne 1 -or @($AppSettings.Widgets).Count -ne 4 -or [Windows.Controls.Canvas]::GetTop($sw[0]) -lt 0) { throw 'add widget' }
    $at = Get-FreeSpot 200 104; foreach ($c in $ui.WidgetBoard.Children) { $cx = [Windows.Controls.Canvas]::GetLeft($c); $cy = [Windows.Controls.Canvas]::GetTop($c); if ($at[0] -lt $cx + $c.Width -and $at[0] + 200 -gt $cx -and $at[1] -lt $cy + $c.Height -and $at[1] + 104 -gt $cy) { throw "free spot overlaps $($c.Tag)" } }
    "widgets: $((@($ui.WidgetBoard.Children) | ForEach-Object { "$($_.Tag) '$($_.FindName('V').Text)'" }) -join ', ')"
    $AppSettings.Widgets = $ww; Show-Widgets
    "dock: side $(@($DockSide | ForEach-Object { if ($_.El.Name) { $_.El.Name } else { $_.El.GetType().Name } }) -join ' '); main $(@($DockMain | ForEach-Object { if ($_.El.Name) { $_.El.Name } else { $_.El.GetType().Name } }) -join ' ')"
    foreach ($d in 'Right', 'Top', 'Bottom', 'Left') {
        Set-Dock $d; $g = [Windows.Controls.Grid]
        $want = switch ($d) { 'Right' { @(1, 2, 0) } 'Top' { @(0, 1, 0) } 'Bottom' { @(0, 3, 0) } 'Left' { @(0, 2, 1) } }   # nav column, nav row, page column
        if ($g::GetColumn($ui.NavScroll) -ne $want[0] -or $g::GetRow($ui.NavScroll) -ne $want[1] -or $g::GetColumn($ui.PageDash.Parent) -ne $want[2] -or $g::GetRow($ui.PageDash.Parent) -ne 2) { throw "dock $d" }
        if (($d -in 'Top', 'Bottom') -ne ($NavPanel.Orientation -eq 'Horizontal')) { throw "dock $d orientation" }
    }
    if ($ui.SideBg.BorderThickness.Right -ne 1 -or $ui.TxtVersion.Visibility -ne 'Visible' -or $ui.NavDash.Margin.Left -ne 10) { throw 'dock back to left' }
    $tr = Join-Path $env:TEMP "ht-uninst-test-$PID"; Remove-Item $tr -Recurse -Force -ErrorAction SilentlyContinue
    foreach ($d in 'PF\Contoso Widget Pro\bin', 'AD\HTTestContoso\Contoso Widget Pro', 'AD\Contoso Widget Pro Shared', 'LD\ContosoWidgetPro', 'PF\Other App\Contoso Widget Pro', 'PD\Contoso Widget Pro', 'DK') { New-Item (Join-Path $tr $d) -ItemType Directory -Force | Out-Null }
    Set-Content (Join-Path $tr 'PF\Contoso Widget Pro\bin\a.dll') ('x' * 2048); Set-Content (Join-Path $tr 'DK\Contoso Widget Pro.lnk') 'x'; Set-Content (Join-Path $tr 'DK\Notepad.lnk') 'x'
    $rk = 'HKCU:\Software\HTTestContoso'; New-Item "$rk\Contoso Widget Pro" -Force | Out-Null; New-Item "$rk\Keep Me" -Force | Out-Null; New-Item 'HKCU:\Software\HTTestUninstEntry' -Force | Out-Null
    $fa = [pscustomobject]@{ Name = 'Contoso Widget Pro 2.4.1 (x64)'; Publisher = 'HTTestContoso, Inc.'; KeyName = '{01234567-89AB-CDEF-0123-456789ABCDEF}'; Location = (Join-Path $tr 'PF\Contoso Widget Pro'); Key = 'HKCU:\Software\HTTestUninstEntry' }
    $la = @{ Name = $fa.Name; Publisher = $fa.Publisher; KeyName = $fa.KeyName; Location = $fa.Location; Key = $fa.Key; Roots = @('PF', 'AD', 'LD', 'PD' | ForEach-Object { Join-Path $tr $_ }); Desktops = @(Join-Path $tr 'DK')
             KeyRoots = @('HKCU:\Software'); Protect = @(@('PF', 'AD', 'LD', 'PD', 'DK') | ForEach-Object { Join-Path $tr $_ }) + $tr; Others = @((Join-Path $tr 'PD\Contoso Widget Pro\Some Game')) }   # another program installed inside: that folder must stay
    $lo = @((& $LeftoverWork (ConvertTo-Json $la -Depth 4 -Compress) | ConvertFrom-Json) | ForEach-Object { $_ }); $lp = @($lo | ForEach-Object { $_.Path.Replace($tr, '~') })
    $want = '~\PF\Contoso Widget Pro', '~\AD\HTTestContoso\Contoso Widget Pro', '~\DK\Contoso Widget Pro.lnk', 'HKEY_CURRENT_USER\Software\HTTestContoso\Contoso Widget Pro', 'HKEY_CURRENT_USER\Software\HTTestUninstEntry'
    "uninstaller leftovers: $($lp -join ' | ')"
    foreach ($w in $want) { if ($w -notin $lp) { throw "leftover missed: $w" } }
    foreach ($w in '~\AD\Contoso Widget Pro Shared', '~\PF\Other App\Contoso Widget Pro', '~\PD\Contoso Widget Pro', '~\DK\Notepad.lnk', 'HKEY_CURRENT_USER\Software\HTTestContoso\Keep Me', 'HKEY_CURRENT_USER\Software\HTTestContoso') { if ($w -in $lp) { throw "leftover too wide: $w" } }
    if ($lp -contains '~\LD\ContosoWidgetPro' -eq $false) { throw 'leftover: name without spaces missed' }
    $pf = @($lo | Where-Object { $_.Path -eq $fa.Location })
    if (@($lo | Where-Object { $_.Path -like '*Contoso Widget Pro\bin*' }).Count -or $pf.Count -ne 1 -or [int64]$pf[0].Size -lt 2048) { throw "leftover folder size or nesting: $(@($lo | ForEach-Object { "$($_.Path)=$($_.Size)" }) -join ', ')" }
    if (@($lo | Where-Object { $_.Sure -ne $true }).Count) { throw 'leftover marked unsure' }
    $la.OtherNames = @('contosowidgetprohelper'); $ls = @((& $LeftoverWork (ConvertTo-Json $la -Depth 4 -Compress) | ConvertFrom-Json) | ForEach-Object { $_ })   # another program's name starts the same
    $bad = @($ls | Where-Object { ($_.Path -eq $fa.Location -or $_.Path -like '*HTTestUninstEntry') -ne [bool]$_.Sure }); if ($bad.Count -or $ls.Count -ne $lo.Count) { throw "leftover shared names: $(@($ls | ForEach-Object { "$($_.Path)=$($_.Sure)" }) -join ', ')" }
    $bk = Join-Path $tr 'backup'; $dr = & $LeftDelWork (ConvertTo-Json @{ Items = @($lo); Recycle = $false; Backup = $bk } -Depth 4 -Compress)
    if ($dr -ne "$($lo.Count)|" -or (Test-Path "$rk\Contoso Widget Pro") -or -not (Test-Path "$rk\Keep Me") -or (Test-Path $fa.Location) -or @(Get-ChildItem $bk -Filter *.reg).Count -ne 2) { throw "leftover delete: $dr" }
    Remove-Item $rk -Recurse -Force; Remove-Item $tr -Recurse -Force
    $sa = @(Get-InstalledApps)[0]; $ga = Get-LeftoverArgs $sa @(Get-InstalledApps); if ($ga.Protect -notcontains $env:ProgramFiles -or $ga.Roots -notcontains $env:APPDATA -or @($ga.Others) -contains $sa.Location) { throw 'leftover args' }
    Update-UnList; if ($ui.UnList.Children.Count -lt 3 -or $ui.UnSortRow.Children.Count -ne 3 -or $ui.TxtUnCount.Text -notmatch '^\d+ PROGRAM') { throw "uninstaller list: $($ui.TxtUnCount.Text)" }
    $script:UnSort = 'Size'; Update-UnList; $s1 = [double]$ui.UnList.Children[0].Tag.SizeMB; $s2 = [double]$ui.UnList.Children[1].Tag.SizeMB; if ($s1 -lt $s2) { throw 'uninstaller sort' }; $script:UnSort = 'Name'
    $ui.TxtUnSearch.Text = 'zzzz-nothing'; if (@($ui.UnList.Children | Where-Object Visibility -eq 'Visible').Count) { throw 'uninstaller search' }; $ui.TxtUnSearch.Text = ''
    "uninstaller: $($ui.TxtUnCount.Text), $(@($ui.UnList.Children | Where-Object { $_.Child.Children[0].Child -is [Windows.Controls.Image] }).Count) with icons"
    # startup speed-ups must read the same values as the slow calls they replaced (the PC id ties licenses to this PC)
    if (@(Get-CimInstance Win32_Processor -Property ProcessorId)[0].ProcessorId -ne @(Get-CimInstance Win32_Processor)[0].ProcessorId) { throw 'narrow processor query: ProcessorId differs' }
    $tOn = @(Get-TeleTaskOn); $tOld = @(Get-TeleTasks | ForEach-Object { $_.State -ne 'Disabled' })
    if (($tOn -join ',') -ne ($tOld -join ',')) { throw "telemetry task check: $($tOn -join ',') vs $($tOld -join ',')" }
    $nt = @($Tweaks | Where-Object Nic); $script:NicCache = @{}; $n1 = @($nt | ForEach-Object { Test-Tweak $_ }) -join ','; $script:NicCache = $null; $n2 = @($nt | ForEach-Object { Test-Tweak $_ }) -join ','
    if ($n1 -ne $n2) { throw "nic cache: $n1 vs $n2" }
    "startup checks: pc id ok, telemetry tasks $($tOn -join ','), $($nt.Count) adapter tweaks same with cache"
    Show-RecApps; $na = @($RecApps.Values | ForEach-Object { $_ }).Count
    if ($ui.AppsList.Children.Count -ne 2 * $RecApps.Count -or @($ui.AppsList.Children | Where-Object { $_ -is [Windows.Controls.Primitives.UniformGrid] } | ForEach-Object { $_.Children.Count } | Measure-Object -Sum).Sum -ne $na) { throw 'recommended apps' }
    foreach ($c in $RecApps.Keys) { if (@($RecApps[$c] | Where-Object { $_[6] }).Count -ne 1 -or @($RecApps[$c] | Where-Object { $_.Count -lt 7 -or $_[3] -notmatch '^https://' }).Count) { throw "recommended apps data: $c" } }
    Show-SpOptions; if ($ui.SpSleepRow.Children.Count -ne $SpSleeps.Count -or $ui.SpDuckRow.Children.Count -ne 4) { throw 'spotify options' }
    $sg = Get-SpSong; $p0 = if (Get-SpSession) { Get-SpPos (Get-SpSession) }; "spotify extra: song '$sg', at $p0, hotkeys $((@($HotkeyActs.Keys) | ForEach-Object { $h = Get-Hotkey $_; Format-Hotkey $h[0] $h[1] }) -join ' ')"
    if ((Format-Hotkey 3 39) -ne 'Ctrl+Alt+Right') { throw "hotkey arrow: $(Format-Hotkey 3 39)" }
    $oi = $AppSettings.OvItems; $AppSettings.OvItems = @('Song'); Start-Overlay; Update-Overlay; $ovs = $script:OvText.Text; Stop-Overlay; $AppSettings.OvItems = $oi; "overlay song: '$ovs'"
    if (-not $ui.IntroShadow -or @($ui.IntroLogo.RenderTransform.Children).Count -ne 2 -or -not $ui.IntroLine.RenderTransform -or -not $ui.IntroName.RenderTransform -or $ui.IntroBody.RenderTransform -isnot [Windows.Media.ScaleTransform]) { throw 'intro parts' }
    $AppSettings.WelcomeSeen = $true; $ui.Intro.Visibility = 'Visible'; Start-Intro; $script:IntroQ = 0; Invoke-AfterIntro { $script:IntroQ++ }; if ($script:IntroQ) { throw 'intro queue ran early' }
    Stop-Intro 0.01; if ($script:IntroQ -ne 1) { throw "intro queue ran $($script:IntroQ) times" }; $ui.Intro.Visibility = 'Collapsed'; $script:IntroEnding = $false
    $rc = New-ReportCard; $rc.Measure([Windows.Size]::new(1200, 630)); $rc.Arrange([Windows.Rect]::new(0, 0, 1200, 630)); if ($rc.ActualWidth -ne 1200) { throw 'report card' }
    Show-GamePing (& $GamePingWork ([ordered]@{ 'US East (Virginia)' = 'us-east-1'; 'Europe (Frankfurt)' = 'eu-central-1' })); if ($ui.GamePingList.Children.Count -ne 2 -or $ui.GamePingList.Children[0].Children[2].Text -notmatch '^\d+ ms$') { throw 'game ping' }
    $fk = Join-Path $env:TEMP 'ht-fake-pm.exe'; [IO.File]::WriteAllBytes($fk, [byte[]](0x4D, 0x5A, 1, 2, 3))
    if (& $PmLockCode $fk $PmDl.Digest) { throw 'fake PresentMon accepted' }
    if ((& $FrameTestWork @{ Pm = $fk; Digest = $PmDl.Digest; Lock = "$PmLockCode"; Proc = 'x.exe'; Sec = 1; Csv = "$env:TEMP\ht-none.csv" }) -notmatch 'changed') { throw 'frame test ran a fake PresentMon' }
    $hk = (Get-FileHash $fk -Algorithm SHA256).Hash.ToLower(); $l = & $PmLockCode $fk "sha256:$hk"; if (-not $l) { throw 'checked open' }
    try { [IO.File]::WriteAllText($fk, 'swap'); throw 'not locked' } catch [IO.IOException] { } finally { $l.Close() }; Remove-Item $fk
    Show-Specs; $sp = @($script:SpecParts)   # read-only: the self-test never renames anything
    if (-not ($sp | Where-Object { $_.S -eq 'Processor' -and $_.N }) -or $ui.SpecsList.Children.Count -lt 1 -or @($script:SpecBoxes).Count -ne $sp.Count -or @($sp | Where-Object { $_.O -and -not (Test-Path $_.K) }).Count -or -not ($sp | Where-Object S -eq 'Model')) { throw "spec names: $($sp.Count)" }
    $g0 = @($sp | Where-Object S -eq 'Graphics card')[0]; $mainId = (Get-CimInstance Win32_VideoController | Where-Object Name -eq "$GpuName" | Select-Object -First 1).PNPDeviceID   # by device, so a LARP-renamed card still counts
    if ($mainId -and $g0 -and -not $g0.K.EndsWith("\$mainId", 'OrdinalIgnoreCase')) { throw "main gpu not first: $($g0.N) ($($g0.K))" }
    Set-SpecBuild 'Trash PC'; if (@($script:SpecBoxes | Where-Object { $_.Tag.S -eq 'Processor' })[0].Text -notlike '*Celeron*') { throw 'whole pc preset' }; Show-Specs   # fills boxes only, never applies
    $keep = $AppSettings.SpecOrig; $AppSettings.SpecOrig = [pscustomobject]@{ "$SpecCpuKey|ProcessorNameString" = 'Real Chip 8-Core Processor  ' }
    $rc = Get-RealCpu 'Fake 9950X3D'; $AppSettings.SpecOrig = $null; $rn = Get-RealCpu 'Same Chip'; $AppSettings.SpecOrig = $keep
    if ($rc -ne 'Real Chip 8-Core Processor' -or $rn -ne 'Same Chip') { throw "real cpu name: '$rc' '$rn'" }
    $cp = [Collections.ArrayList]@(Get-CpuPresets 8 16); $line = $cp.IndexOf('-')
    if ($line -lt 1 -or $cp.IndexOf('AMD Ryzen 7 9800X3D 8-Core Processor') -gt $line -or $cp.IndexOf('Intel(R) Core(TM) i9-14900K') -lt $line -or $cp.Count -ne $SpecCpuPresets.Count + 1 -or @(Get-CpuPresets 3 5) -contains '-' -or @(Get-CpuPresets 3 5).Count -ne $SpecCpuPresets.Count) { throw 'cpu presets' }
    $hw = & $HwidWork; Show-HwidResult $hw; $hi = @($script:HwidItems)
    if ($hi.Count -lt 6 -or $ui.HwidList.Children.Count -lt 4 -or -not ($hi | Where-Object S -eq 'Motherboard')) { throw "hardware ids: $($hi.Count)" }
    $hv = ($hi | Where-Object { $_.V.Length -gt 8 -and $_.V -notmatch $HwidJunk } | Select-Object -First 1).V
    $script:HwidShow = $false; if ((Format-Hwid $hv) -eq $hv -or (Format-Hwid $hv) -notlike "*$($hv.Substring($hv.Length - 4))") { throw 'hwid masking' }
    $script:HwidShow = $true; if ((Format-Hwid $hv) -ne $hv) { throw 'hwid show' }; $script:HwidShow = $false
    if ((Format-Hwid 'To be filled by O.E.M.') -ne 'not set by the maker' -or (Format-Hwid 'Default string') -ne 'not set by the maker') { throw 'hwid placeholder' }
    "hardware ids: $($hi.Count) in $((@($hi | Group-Object S) | ForEach-Object { "$($_.Name) $($_.Count)" }) -join ', ')"
    $cm = [HT.Native]::CurrentMode(); if ([HT.Native]::SetScaled($cm[0], $cm[1], $cm[2], 1, 2) -ne 0) { throw 'stretch test mode' }
    if ([HT.Native]::SetScaled(123, 77, 1, 1, 2) -ne -2) { throw 'stretch accepted a bad mode' }
    $script:StretchPick = @(1440, 1080); Show-Stretch; if (-not $ui.TxtStretchCur.Text -or -not $ui.StretchPresets.Children.Count -or $ui.StretchGames.Children.Count -lt 1) { throw 'stretch page' }
    $sc = Get-StretchCfg @{ Name = 'Valorant'; Proc = 'x'; Files = { } }
    $sv = Set-CfgText "[/Script/ShooterGame.ShooterGameUserSettings]`r`nResolutionSizeX=1920`r`nResolutionSizeY=1080`r`nbShouldLetterbox=True`r`nFullscreenMode=1`r`nbUseVSync=False" $sc
    if ($sv[1] -ne 3 -or $sv[0] -notmatch 'ResolutionSizeX=1440' -or $sv[0] -notmatch 'bShouldLetterbox=False' -or $sv[0] -notmatch 'FullscreenMode=0' -or $sv[0] -match 'DesiredScreen') { throw "stretch config: $($sv[1])" }
    Show-OcResult (& $OcWork $NvSmi); if ($ui.OcList.Children.Count -lt 2 -or @($script:OcStepTitles).Count -ne 5 -or $script:OcStepTitles[0] -ne '1. Memory: XMP / EXPO' -or $script:OcStepTitles[4] -ne '5. Test') { throw "overclocking steps: $($script:OcStepTitles -join ' / ')" }
    Show-OcResult '{"Cpu":"AMD Ryzen 7 9800X3D","CpuBase":4700,"Cores":8,"Threads":16,"RamNow":4800,"RamRated":4800,"RamType":34,"RamParts":"X","Smi":"NVIDIA GeForce RTX 5070, 250.00, 250.00, 175.00, 250.00, 210, 3090, 405, 14001, 40"}'
    if ($ui.OcPlCard.Visibility -ne 'Visible' -or $ui.SlOcPl.Minimum -ne 175 -or $ui.SlOcPl.Maximum -ne 250 -or $ui.OcList.Children[1].Children[0].Text -eq [string][char]0xE73E) { throw 'overclocking parse' }
    Show-OcResult '{"Cpu":"Intel Core i5-12400","CpuBase":2500,"Cores":6,"Threads":12,"Smi":"Laptop GPU, [N/A], [N/A], [N/A], [N/A], 210, 3105, 405, 8001, 40"}'; if ($ui.OcPlCard.Visibility -eq 'Visible') { throw 'power limit on a card without one' }
    Set-GpuPowerLimit 99999; Show-OcResult (& $OcWork $NvSmi)
    "stretch: now $($ui.TxtStretchCur.Text), $($ui.StretchPresets.Children.Count) presets; overclocking: $(@($ui.OcList.Children | ForEach-Object { $_.Children[1].Children[0].Text }) -join ' | '); power limit $($ui.TxtOcPl.Text)"
    Show-FpsTool; Start-Overlay; Update-Overlay; $ovt = $script:OvText.Text; Stop-Overlay; if (-not $ovt -or $script:Overlay) { throw 'overlay' }
    "1.13: storage $($ui.DiskList.Children.Count) rows, security $($ui.TxtSecSum.Text), gpu $($GpuT.Temp[0].Text) $($GpuT.Core[0].Text) $($GpuT.Pcie[0].Text), library $(@($script:LibGames).Count) games ($((@($script:LibGames) | Select-Object -First 6 | ForEach-Object { "$($_.Name) [$(if ($_.Exe) { Split-Path $_.Exe -Leaf })]" }) -join '; ')), game configs $(@($GameCfgs | Where-Object { Get-CfgFiles $_ }).Count), ping $((@($ui.GamePingList.Children) | ForEach-Object { $_.Children[2].Text }) -join '/'), overlay '$ovt', services $(@($Tweaks | Where-Object Cat -eq 'Svc').Count)"
    Remove-Item (Join-Path $DataDir 'history.json') -ErrorAction SilentlyContinue
    "SELFTEST OK: $($Tweaks.Count) tweaks, $(@(Get-StartupItems).Count) startup items, XAML loaded"
    exit 0
}

# ---------------------------------------------------------------- license gate: nothing starts until a valid, unexpired key is in
if (-not $ScreenshotDir) {
    $License = if (Test-Path $LicenseFile) { Test-LicenseKey (Get-Content $LicenseFile -Raw) }
    $note = Get-LicenseProblem
    if ($note -and -not $PolicyFresh -and (Test-Path $LicenseFile)) {   # the saved policy may be older than an extension or unpause: check the newest before asking
        Update-Policy; $License = Test-LicenseKey (Get-Content $LicenseFile -Raw); $note = Get-LicenseProblem
    }
    if (-not $note -and -not (Test-LockProof $License)) {   # no recent proof that this key belongs to this PC: ask the server
        $st = Invoke-LockCheck $License
        if ($st -ne 'ok') { $note = $LockMessages[$st] }
    }
    if (-not $note -and -not $AppUser) { $note = 'Log in once more: enter your Discord username with your key.' }
    if ($note -and -not (Request-License $note)) { exit }
    $script:LockState = 'ok'
    $Window.Add_ContentRendered({ Invoke-AfterIntro { Update-LicenseOnline; $LicenseTimer.Start() } })
}

if ($ScreenshotDir) {
    $License = @{ Type = 'Week'; Expires = [DateTime]::UtcNow.AddDays(4.3) }
    # the key window, rendered off-screen with a sample (lifetime) key typed in
    $kw = New-KeyWindow "Paste your license key to unlock $AppName." 'Quit'
    $KeyUi.TxtKey.Text = 'hypetweaks-482913-075521-936604-218847'
    $kw.WindowStartupLocation = 'Manual'; $kw.Left = -5000; $kw.Show()
    $kb = New-Object Windows.Media.Imaging.RenderTargetBitmap([int]$kw.ActualWidth, [int]$kw.ActualHeight, 96, 96, [Windows.Media.PixelFormats]::Pbgra32); $kb.Render($kw)
    $ke = New-Object Windows.Media.Imaging.PngBitmapEncoder; $ke.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($kb))
    $kf = [IO.File]::Create((Join-Path $ScreenshotDir 'KeyWindow.png')); $ke.Save($kf); $kf.Close(); $kw.Close()
    $Window.WindowStartupLocation = 'Manual'; $Window.Left = -5000; $Window.Top = 0
    $script:Shots = @('NavDash', 'NavAbout', 'NavPerf', 'NavMon', 'NavClean', 'NavSettings', 'NavDisplay', 'NavNet', 'NavPad', 'NavApps', 'NavTools', 'NavFixer', 'NavInput', 'NavProfiles', 'NavColor', 'NavTasks', 'NavBench', 'NavDebloat', 'NavFans', 'NavRec', 'NavMouse', 'NavKeys', 'NavBoost', 'NavGpu', 'NavAudio', 'NavSvc', 'NavStorage', 'NavSec', 'NavLib', 'NavFpsTool', 'NavHist', 'NavHwid', 'NavSpecs', 'NavStretch', 'NavOc', 'Tcp', 'GamePing', 'LibCfg', 'SetGen', 'Curves', 'Health', 'MonMore', 'CleanMore', 'Speed', 'Sys', 'Upd', 'Mac'); $script:ShotIdx = -1
    $ShotScroll = @{ Mac = 'NavNet', 'MacList'; SetGen = 'NavSettings', 'ThemeRow'; GamePing = 'NavNet', 'GamePingList'; LibCfg = 'NavLib', 'GameCfgList'; Tcp = 'NavNet', 'ListTcp'; Curves = 'NavPad', 'CurveLine'; Health = 'NavDash', 'HealthList'; MonMore = 'NavMon', 'BtnDrvFind'; CleanMore = 'NavClean', 'BtnCleanAll' }   # page, element scrolled into view
    $st = New-Object Windows.Threading.DispatcherTimer; $st.Interval = [TimeSpan]::FromSeconds(4)
    $st.Add_Tick({
        if ($script:ShotIdx -ge 0) {
            $r = $ui.Root
            $bmp = New-Object Windows.Media.Imaging.RenderTargetBitmap([int]$r.ActualWidth, [int]$r.ActualHeight, 96, 96, [Windows.Media.PixelFormats]::Pbgra32)
            $bmp.Render($r)
            $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder; $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
            $fs = [IO.File]::Create((Join-Path $ScreenshotDir "$($script:Shots[$script:ShotIdx]).png")); $enc.Save($fs); $fs.Close()
        }
        $script:ShotIdx++
        if ($script:ShotIdx -ge $script:Shots.Count) { $this.Stop(); $Window.Close(); return }
        if ($script:Shots[$script:ShotIdx] -eq 'Upd') { $ui.NavSettings.IsChecked = $true; Show-UpdateOffer '{"Tag":"v9.9","Notes":"**New:** cartoon benchmark, faster speed test\n- Fans page\n- Cleaner redesign","Size":420000}'; $this.Interval = [TimeSpan]::FromSeconds(3) }
        elseif ($script:Shots[$script:ShotIdx] -eq 'Speed') { $ui.NavNet.IsChecked = $true; $Window.Dispatcher.BeginInvoke([Action]{ $ui.BtnSpeed.BringIntoView() }, [Windows.Threading.DispatcherPriority]::Background) | Out-Null }
        elseif ($ShotScroll[$script:Shots[$script:ShotIdx]]) { $sc = $ShotScroll[$script:Shots[$script:ShotIdx]]; $ui[$sc[0]].IsChecked = $true; $script:ShotEl = $ui[$sc[1]]; $Window.Dispatcher.BeginInvoke([Action]{ $script:ShotEl.BringIntoView() }, [Windows.Threading.DispatcherPriority]::Background) | Out-Null }
        elseif ($script:Shots[$script:ShotIdx] -eq 'Sys') { $ui.NavDash.IsChecked = $true; Show-SysDetail; $this.Interval = [TimeSpan]::FromSeconds(14) } else { $ui[$script:Shots[$script:ShotIdx]].IsChecked = $true }
    })
    $Window.Add_ContentRendered({ $st.Start() })
}

# Show + Dispatcher.Run, not ShowDialog: hiding a dialog window (X = to the tray) would end ShowDialog and strand the process
$Window.Add_Closed({ $Window.Dispatcher.InvokeShutdown() })
$Window.Show(); [Windows.Threading.Dispatcher]::Run()
if ($script:UpdExit) { [Environment]::Exit(0) }   # a leftover background job must not keep the old exe running (and locked) during an update
