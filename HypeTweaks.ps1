#Requires -Version 5.1
# Hype Tweaks - Windows performance / latency / network tweaker. Every change is backed up and reversible.
param([switch]$SelfTest, [string]$ScreenshotDir)   # -ScreenshotDir: test-only, renders pages to PNG off-screen

$AppName    = 'Hype Tweaks'
$ProgressPreference = 'SilentlyContinue'   # in the exe every progress bar (web downloads, module loads) pops up as its own window
# In the exe (ps2exe) every non-fatal error also pops up as its own window. Failures are reported in the status bar instead;
# code that must stop on an error already uses -ErrorAction Stop, which this does not change. The .ps1 keeps showing errors.
if ([Diagnostics.Process]::GetCurrentProcess().ProcessName -notmatch '^(powershell|pwsh)$') { $ErrorActionPreference = 'SilentlyContinue' }
$AppVersion = '1.6'                          # bump for each release; the GitHub release tag must be v<this>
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
Add-Type -Namespace HT -Name Native -ErrorAction SilentlyContinue -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SystemParametersInfo(uint action, uint uiParam, int[] pvParam, uint winIni);
[DllImport("user32.dll", EntryPoint = "SystemParametersInfo")] public static extern bool SPIPtr(uint action, uint uiParam, IntPtr pvParam, uint winIni);
[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int val, int size);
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
'@

# Task Manager rows: updated in place so the list does not flicker or lose its scroll position
Add-Type -ReferencedAssemblies PresentationFramework, WindowsBase, System.Xaml -ErrorAction SilentlyContinue -TypeDefinition @'
using System; using System.Collections.Generic; using System.Collections.ObjectModel; using System.ComponentModel; using System.Diagnostics; using System.Windows.Data;
namespace HT {
public class ProcRow : INotifyPropertyChanged {
    public event PropertyChangedEventHandler PropertyChanged;
    void On(string n) { var h = PropertyChanged; if (h != null) h(this, new PropertyChangedEventArgs(n)); }
    public int Id { get; set; }
    public string Name { get; set; }
    double cpu; long mem;
    public double Cpu { get { return cpu; } set { if (cpu != value) { cpu = value; On("Cpu"); On("CpuText"); } } }
    public long Mem { get { return mem; } set { if (mem != value) { mem = value; On("Mem"); On("MemText"); } } }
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
$LicenseEc        = New-Object Security.Cryptography.ECDsaCng ([Security.Cryptography.CngKey]::Import([Convert]::FromBase64String($LicensePublicKey), [Security.Cryptography.CngKeyBlobFormat]::EccPublicBlob))
# Key types, in key-byte order (1..4): color, icon, length shown to the user, exact length (expiry minus this = when the key was made)
$Tiers = [ordered]@{
    Day      = '#4FD1C5', 'E8BF', '24 hours', [TimeSpan]::FromDays(1)
    Week     = '#7C9CFF', 'E8C0', '7 days',   [TimeSpan]::FromDays(7)
    Month    = '#B388FF', 'E787', '30 days',  [TimeSpan]::FromDays(30)
    Lifetime = '#FFC94D', 'E735', 'Forever',  [TimeSpan]::Zero
}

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
if ($PolicyGist -and -not $SelfTest -and -not $ScreenshotDir) {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $txt = (Invoke-RestMethod "https://api.github.com/gists/$PolicyGist" -TimeoutSec 6).files.'hypetweaks-licenses.json'.content
        $new = Read-Policy $txt
        if ($new -and $new.serial -ge [int]$Policy.serial) { $Policy = $new; New-Item $DataDir -ItemType Directory -Force | Out-Null; Set-Content $PolicyFile $txt }
    } catch { }   # offline: keep using the last policy we saw
}

# Key = "HT-" + base64url(type [1] + expiry unix seconds [4] + nonce [4] + ECDSA P-256 signature [64]).
# Returns @{ Type; Expires (UTC, after policy; MaxValue lifetime, MinValue revoked); Revoked; Id }, or $null if forged/garbled.
function Test-LicenseKey([string]$Key) {
    try {
        [byte[]]$b = [Convert]::FromBase64String(($Key -replace '\s' -replace '^HT-').Replace('-', '+').Replace('_', '/'))
        if ($b.Length -ne 73 -or $b[0] -lt 1 -or $b[0] -gt $Tiers.Count) { return $null }
        if (-not $LicenseEc.VerifyData($b, 0, 9, [byte[]]$b[9..72])) { return $null }
        $type = @($Tiers.Keys)[$b[0] - 1]
        $id = -join ([Security.Cryptography.SHA256]::Create().ComputeHash($b)[0..5] | ForEach-Object { $_.ToString('x2') })
        $base = [long][BitConverter]::ToUInt32($b, 1)
        $end = if ($type -eq 'Lifetime') { if ($Policy.adj.$id.revoked) { -1 } else { [long]::MaxValue } }
               else { Get-KeyEnd ($base - $Tiers[$type][3].TotalSeconds) $base $id $Policy ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) }
        @{ Type = $type; Id = $id; Revoked = $end -lt 0
           Expires = $(if ($end -lt 0) { [DateTime]::MinValue } elseif ($end -eq [long]::MaxValue) { [DateTime]::MaxValue } else { [DateTimeOffset]::FromUnixTimeSeconds($end).UtcDateTime }) }
    } catch { $null }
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
    if ($t.After) { & $t.After }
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
    if ($t.After) { & $t.After }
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
    foreach ($a in @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.NdisPhysicalMedium -eq $t.Nic[0] -and $_.Status -ne 'Not Present' })) {
        foreach ($p in @(Get-NetAdapterAdvancedProperty -Name $a.Name -ErrorAction SilentlyContinue)) {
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
$PadRegs = Get-UsbPowerRegs (Get-PnpDevice -PresentOnly -Class XnaComposite, HIDClass -ErrorAction SilentlyContinue | Where-Object { $_.Class -eq 'XnaComposite' -or $_.FriendlyName -match 'game controller|gamepad|DualSense|DualShock' })
$BtRegs  = Get-UsbPowerRegs (Get-PnpDevice -PresentOnly -Class Bluetooth -ErrorAction SilentlyContinue | Where-Object InstanceId -like 'USB\*')   # the radio, not paired devices
$MsiRegs = @(Get-PnpDevice -PresentOnly -Class Display -ErrorAction SilentlyContinue | Where-Object InstanceId -like 'PCI\*' | ForEach-Object {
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
    @{ Id='sysmain'; Cat='Perf'; Level='Advanced'; Title='Disable SysMain (Superfetch)'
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
    @{ Id='wsearch'; Cat='Perf'; Level='Advanced'; Title='Disable search indexing'
       Desc='Stops the background disk indexer. Start menu file search gets slower; app search still works.'
       Regs=@((Reg "$SVC\WSearch" 'Start' 4)); After={ Sync-Service 'WSearch' } }
    @{ Id='spooler'; Cat='Perf'; Level='Advanced'; Title='Disable Print Spooler'
       Desc='Turns off the printing service. It frees resources and closes a common security hole. Only do this if you never print.'
       Regs=@((Reg "$SVC\Spooler" 'Start' 4)); After={ Sync-Service 'Spooler' } }
    @{ Id='xboxsvc'; Cat='Perf'; Level='Advanced'; Title='Disable Xbox Live services'
       Desc='Turns off Xbox sign-in and cloud-save services. Do NOT enable this if you play Game Pass / Xbox app games.'
       Regs=@((Reg "$SVC\XblAuthManager" 'Start' 4), (Reg "$SVC\XblGameSave" 'Start' 4), (Reg "$SVC\XboxNetApiSvc" 'Start' 4))
       After={ 'XblAuthManager', 'XblGameSave', 'XboxNetApiSvc' | ForEach-Object { Sync-Service $_ } } }

    # ---- Input
    @{ Id='mouseaccel'; Cat='Input'; Rec=$true; Title='Disable mouse acceleration'
       Desc='Turns off "Enhance pointer precision", so the same hand movement always moves the same distance. Essential for aim.'
       Regs=@((Reg 'HKCU:\Control Panel\Mouse' 'MouseSpeed' '0' 'String'), (Reg 'HKCU:\Control Panel\Mouse' 'MouseThreshold1' '0' 'String'), (Reg 'HKCU:\Control Panel\Mouse' 'MouseThreshold2' '0' 'String'))
       After=$SyncMouse }
    @{ Id='keyboard'; Cat='Input'; Rec=$true; Title='Fastest keyboard response'
       Desc='Sets the shortest key repeat delay and the highest repeat rate.'
       Regs=@((Reg 'HKCU:\Control Panel\Keyboard' 'KeyboardDelay' '0' 'String'), (Reg 'HKCU:\Control Panel\Keyboard' 'KeyboardSpeed' '31' 'String'))
       After=$SyncKeyboard }
    @{ Id='stickykeys'; Cat='Input'; Rec=$true; Restart='Sign out'; Title='Disable Sticky / Filter / Toggle keys shortcuts'
       Desc='Stops the "Sticky Keys" popup from stealing focus when you press Shift 5 times in-game.'
       Regs=@((Reg 'HKCU:\Control Panel\Accessibility\StickyKeys' 'Flags' '506' 'String'), (Reg 'HKCU:\Control Panel\Accessibility\ToggleKeys' 'Flags' '58' 'String'),
              (Reg 'HKCU:\Control Panel\Accessibility\Keyboard Response' 'Flags' '122' 'String')) }
    @{ Id='prisep'; Cat='Input'; Rec=$true; Level='Advanced'; Title='Foreground app priority boost'
       Desc='Gives the window you are using (your game) short, boosted CPU time slices, for snappier input handling.'
       Regs=@((Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl' 'Win32PrioritySeparation' 38)) }
    @{ Id='mousespeed'; Cat='Input'; Rec=$true; Title='1:1 pointer speed (6/11)'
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
)

# ---------------------------------------------------------------- debloat (preinstalled Store apps)
$BloatApps = [ordered]@{
    'Microsoft.BingNews' = 'Microsoft News'; 'Microsoft.BingWeather' = 'Weather'; 'Microsoft.BingSearch' = 'Bing Search'
    'Microsoft.GetHelp' = 'Get Help'; 'Microsoft.Getstarted' = 'Tips'; 'Microsoft.MicrosoftSolitaireCollection' = 'Solitaire Collection'
    'Microsoft.People' = 'People'; 'Microsoft.ZuneVideo' = 'Movies & TV'; 'Microsoft.WindowsFeedbackHub' = 'Feedback Hub'
    'Microsoft.WindowsMaps' = 'Maps'; 'Microsoft.MicrosoftOfficeHub' = 'Microsoft 365 (Office) hub'; 'Microsoft.Todos' = 'Microsoft To Do'
    'Clipchamp.Clipchamp' = 'Clipchamp video editor'; 'MicrosoftTeams' = 'Teams (personal)'; 'MSTeams' = 'Microsoft Teams'
    'Microsoft.PowerAutomateDesktop' = 'Power Automate'; 'Microsoft.549981C3F5F10' = 'Cortana'; 'Microsoft.MixedReality.Portal' = 'Mixed Reality Portal'
    'Microsoft.SkypeApp' = 'Skype'; 'Microsoft.Windows.DevHome' = 'Dev Home'; 'Microsoft.OutlookForWindows' = 'Outlook (new)'
    'Microsoft.Copilot' = 'Copilot app'; 'Microsoft.YourPhone' = 'Phone Link'; 'Microsoft.WindowsSoundRecorder' = 'Sound Recorder'
    'MicrosoftCorporationII.QuickAssist' = 'Quick Assist'; 'Microsoft.ZuneMusic' = 'Media Player'
}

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
        $c = Get-CimInstance Win32_Processor | Select-Object -First 1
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
$SpeedWork = {
    try {
        Add-Type -AssemblyName System.Net.Http
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        [Net.ServicePointManager]::DefaultConnectionLimit = 16   # .NET Framework allows only 2 per server by default
        $base = 'https://speed.cloudflare.com'
        $h = New-Object Net.Http.HttpClient; $h.Timeout = [TimeSpan]::FromSeconds(60)
        $lat = foreach ($i in 0..8) { $sw = [Diagnostics.Stopwatch]::StartNew(); [void]$h.GetByteArrayAsync("$base/__down?bytes=0").Result; $sw.Elapsed.TotalMilliseconds }
        $lat = @($lat | Select-Object -Skip 1)   # the first request includes the TLS handshake
        $jit = 0; for ($i = 1; $i -lt $lat.Count; $i++) { $jit += [math]::Abs($lat[$i] - $lat[$i - 1]) }
        # 4 parallel streams like browser speed tests, so one TCP connection does not cap a fast line
        # shortcut: fixed sizes (4x10 MB down, 4x4 MB up), very slow lines may hit the 60 s timeout; upgrade to time-boxed streams if users report it
        $go = { param($mk) $sw = [Diagnostics.Stopwatch]::StartNew(); $t = [Threading.Tasks.Task[]]@(1..4 | ForEach-Object { & $mk }); [Threading.Tasks.Task]::WaitAll($t); $t; $sw.Elapsed.TotalSeconds }
        $dn = 10MB; $r = & $go { $h.GetByteArrayAsync("$base/__down?bytes=$dn") }
        $down = 4 * $dn * 8 / $r[-1] / 1e6
        $up = 4MB; $body = New-Object byte[] $up
        $r = & $go { $h.PostAsync("$base/__up", [Net.Http.ByteArrayContent]::new($body)) }
        foreach ($t in $r[0..3]) { [void]$t.Result.EnsureSuccessStatusCode() }
        $upl = 4 * $up * 8 / $r[-1] / 1e6
        $h.Dispose()
        @{ Down = [math]::Round($down, 1); Up = [math]::Round($upl, 1); Ping = [math]::Round(($lat | Measure-Object -Minimum).Minimum); Jitter = [math]::Round($jit / ($lat.Count - 1), 1) } | ConvertTo-Json -Compress
    } catch { "ERR: $($_.Exception.GetBaseException().Message)" }
}

# Fixer page: one-click repairs. Title, description, tag. Runs elevated off the UI thread.
$Fixes = [ordered]@{
    sfc      = 'Repair system files (SFC)', 'Scans every protected Windows file and replaces damaged ones. Fixes crashes, missing DLL errors and broken Windows features.', 'Takes 5-15 min'
    dism     = 'Repair the Windows image (DISM)', 'Downloads clean copies of damaged Windows components. Run this, then SFC again, if SFC says it could not fix everything.', 'Takes 5-20 min'
    chkdsk   = 'Check the system drive for errors', 'Scans the C: drive for file system errors while Windows runs. It only reports; nothing is changed.', 'Takes a few min'
    wu       = 'Reset Windows Update', 'Fixes updates that fail, hang or keep reinstalling. Stops the update services, moves their cache aside and starts them again.', ''
    explorer = 'Restart File Explorer', 'Fixes a frozen taskbar, Start menu or desktop without restarting the PC.', ''
    icons    = 'Rebuild icon and thumbnail cache', 'Fixes blank, wrong or broken icons. The taskbar disappears for a moment while Explorer restarts.', ''
    audio    = 'Fix no sound', 'Restarts the Windows audio services. Fixes sound that stops working until you reboot.', ''
    net      = 'Renew IP address', 'Releases and renews your IP address and flushes DNS. Fixes "no internet" after sleep or a router restart. You disconnect for a few seconds.', ''
    time     = 'Sync the clock', 'Resyncs the Windows clock with the internet. A wrong clock breaks logins, game launchers and secure websites.', ''
    store    = 'Reset Microsoft Store', 'Clears the Store cache. Fixes Store apps and downloads that will not start. The Store opens when it is done.', ''
    print    = 'Clear stuck print jobs', 'Empties the print queue and restarts the printer service.', ''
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
                Stop-Service Audiosrv -Force -ErrorAction Stop; Restart-Service AudioEndpointBuilder -Force -ErrorAction Stop; Start-Service Audiosrv -ErrorAction Stop
                'Audio services restarted. If there is still no sound, check the output device in the taskbar sound menu.'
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
        Dumps   = @{ Label = 'Crash dumps / error reports'; Paths = @("$L\CrashDumps", "$W\Minidump", "$env:ProgramData\Microsoft\Windows\WER\ReportArchive", "$env:ProgramData\Microsoft\Windows\WER\ReportQueue") }
    }
    $total = 0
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
        $total += $freed
        '{0,-30} {1,10:N1} MB' -f $t.Label, ($freed / 1MB)
    }
    if ($o.Recycle) {
        if ($o.DryRun) { '{0,-30} {1,13}' -f 'Recycle Bin', '(not measured)' }
        else { Clear-RecycleBin -Force -ErrorAction SilentlyContinue; '{0,-30} {1,13}' -f 'Recycle Bin', 'emptied' }
    }
    '-' * 44
    '{0,-30} {1,10:N1} MB' -f $(if ($o.DryRun) { 'TOTAL that can be freed' } else { 'TOTAL FREED' }), ($total / 1MB)
}

# ---------------------------------------------------------------- UI
$Xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Hype Tweaks" Width="1180" Height="780" MinWidth="980" MinHeight="720"
        WindowStartupLocation="CenterScreen" Background="#030203" Foreground="#F0E6E8"
        FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="13.5" UseLayoutRounding="True">
  <WindowChrome.WindowChrome>
    <WindowChrome CaptionHeight="48" ResizeBorderThickness="6" GlassFrameThickness="0" CornerRadius="0" UseAeroCaptionButtons="False"/>
  </WindowChrome.WindowChrome>
  <Window.Resources>
    <LinearGradientBrush x:Key="AccentBrush" StartPoint="0,0" EndPoint="1,1">
      <GradientStop Color="#FF2E4A" Offset="0"/><GradientStop Color="#A3001B" Offset="1"/>
    </LinearGradientBrush>
    <FontFamily x:Key="Icons">Segoe Fluent Icons, Segoe MDL2 Assets</FontFamily>
    <!-- aura: red glow on black -->
    <DropShadowEffect x:Key="Glow" Color="#FF1F3D" BlurRadius="22" ShadowDepth="0" Opacity="0.75"/>
    <DropShadowEffect x:Key="GlowText" Color="#FF1F3D" BlurRadius="16" ShadowDepth="0" Opacity="0.6"/>

    <Style x:Key="H1" TargetType="TextBlock"><Setter Property="FontSize" Value="26"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Foreground" Value="White"/><Setter Property="Effect" Value="{StaticResource GlowText}"/></Style>
    <Style x:Key="Sub" TargetType="TextBlock"><Setter Property="FontSize" Value="13.5"/><Setter Property="Foreground" Value="#A8979A"/><Setter Property="Margin" Value="0,4,0,0"/><Setter Property="TextWrapping" Value="Wrap"/></Style>
    <Style x:Key="H2" TargetType="TextBlock"><Setter Property="FontSize" Value="11.5"/><Setter Property="FontWeight" Value="Bold"/><Setter Property="Foreground" Value="#FF4A62"/><Setter Property="Margin" Value="2,20,0,10"/><Setter Property="Effect" Value="{StaticResource GlowText}"/></Style>
    <Style x:Key="Label" TargetType="TextBlock"><Setter Property="FontSize" Value="11.5"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Foreground" Value="#9A6E76"/></Style>
    <Style x:Key="Small" TargetType="TextBlock"><Setter Property="FontSize" Value="12.5"/><Setter Property="Foreground" Value="#A8979A"/><Setter Property="TextWrapping" Value="Wrap"/></Style>

    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background"><Setter.Value><LinearGradientBrush StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#170A0D" Offset="0"/><GradientStop Color="#0C0708" Offset="1"/></LinearGradientBrush></Setter.Value></Setter><Setter Property="CornerRadius" Value="14"/><Setter Property="Padding" Value="20,16"/>
      <Setter Property="BorderBrush" Value="#2E1218"/><Setter Property="BorderThickness" Value="1"/><Setter Property="Margin" Value="0,0,0,10"/>
      <Style.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter Property="BorderBrush" Value="#FF2E4A"/><Setter Property="Effect" Value="{StaticResource Glow}"/></Trigger></Style.Triggers>
    </Style>

    <Style x:Key="Bar" TargetType="ProgressBar">
      <Setter Property="Height" Value="6"/><Setter Property="Maximum" Value="100"/><Setter Property="Foreground" Value="{StaticResource AccentBrush}"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ProgressBar">
        <Grid><Border x:Name="PART_Track" CornerRadius="3" Background="#2A1015"/>
              <Border x:Name="PART_Indicator" CornerRadius="3" HorizontalAlignment="Left" Background="{TemplateBinding Foreground}" Effect="{StaticResource Glow}"/></Grid>
      </ControlTemplate></Setter.Value></Setter>
    </Style>

    <Style x:Key="Switch" TargetType="ToggleButton">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ToggleButton">
        <Grid Width="46" Height="24" Background="Transparent">
          <Border x:Name="Track" CornerRadius="12" Background="#26262A" BorderBrush="#3A3A40" BorderThickness="1"/>
          <Ellipse x:Name="Knob" Width="16" Height="16" Fill="#A0A0A8" HorizontalAlignment="Left" Margin="4,0,0,0">
            <Ellipse.Effect><DropShadowEffect BlurRadius="6" ShadowDepth="1" Opacity="0.4" Color="Black"/></Ellipse.Effect>
          </Ellipse>
        </Grid>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Track" Property="BorderBrush" Value="#FF2E4A"/></Trigger>
          <Trigger Property="IsChecked" Value="True">
            <Setter TargetName="Track" Property="Background" Value="{StaticResource AccentBrush}"/>
            <Setter TargetName="Track" Property="BorderBrush" Value="Transparent"/>
            <Setter TargetName="Knob" Property="Fill" Value="White"/>
            <Trigger.EnterActions><BeginStoryboard><Storyboard>
              <ThicknessAnimation Storyboard.TargetName="Knob" Storyboard.TargetProperty="Margin" To="26,0,0,0" Duration="0:0:0.16"><ThicknessAnimation.EasingFunction><CubicEase EasingMode="EaseOut"/></ThicknessAnimation.EasingFunction></ThicknessAnimation>
            </Storyboard></BeginStoryboard></Trigger.EnterActions>
            <Trigger.ExitActions><BeginStoryboard><Storyboard>
              <ThicknessAnimation Storyboard.TargetName="Knob" Storyboard.TargetProperty="Margin" To="4,0,0,0" Duration="0:0:0.16"><ThicknessAnimation.EasingFunction><CubicEase EasingMode="EaseOut"/></ThicknessAnimation.EasingFunction></ThicknessAnimation>
            </Storyboard></BeginStoryboard></Trigger.ExitActions>
          </Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>

    <Style x:Key="Nav" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#A0A0A8"/><Setter Property="Margin" Value="12,1"/><Setter Property="Cursor" Value="Hand"/><Setter Property="GroupName" Value="Nav"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RadioButton">
        <Border x:Name="Bd" CornerRadius="9" Padding="14,8" Background="Transparent">
          <Grid>
            <Border x:Name="Bar" Width="3" CornerRadius="2" HorizontalAlignment="Left" Margin="-14,1,0,1" Background="{StaticResource AccentBrush}" Visibility="Collapsed" Effect="{StaticResource Glow}"/>
            <StackPanel Orientation="Horizontal">
              <TextBlock x:Name="Ico" Text="{Binding Tag, RelativeSource={RelativeSource TemplatedParent}}" FontFamily="{StaticResource Icons}" FontSize="15" VerticalAlignment="Center" Margin="0,0,12,0"/>
              <ContentPresenter VerticalAlignment="Center"/>
            </StackPanel>
          </Grid>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#161618"/><Setter Property="Foreground" Value="#E8EAF0"/></Trigger>
          <Trigger Property="IsChecked" Value="True"><Setter TargetName="Bd" Property="Background"><Setter.Value><LinearGradientBrush StartPoint="0,0" EndPoint="1,0"><GradientStop Color="#5A0F1D" Offset="0"/><GradientStop Color="#1A080C" Offset="1"/></LinearGradientBrush></Setter.Value></Setter><Setter Property="Foreground" Value="White"/><Setter TargetName="Ico" Property="Foreground" Value="#FF4A62"/><Setter TargetName="Bar" Property="Visibility" Value="Visible"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>

    <Style x:Key="Btn" TargetType="Button">
      <Setter Property="Foreground" Value="White"/><Setter Property="Background" Value="{StaticResource AccentBrush}"/><Setter Property="BorderBrush" Value="Transparent"/>
      <Setter Property="BorderThickness" Value="0"/><Setter Property="Padding" Value="16,9"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Cursor" Value="Hand"/><Setter Property="Margin" Value="0,0,8,0"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="Bd" Background="{TemplateBinding Background}" CornerRadius="8" Padding="{TemplateBinding Padding}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}">
          <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True">
            <Setter TargetName="Bd" Property="Effect"><Setter.Value><DropShadowEffect Color="#FF2E4A" BlurRadius="22" ShadowDepth="0" Opacity="0.65"/></Setter.Value></Setter>
          </Trigger>
          <Trigger Property="IsPressed" Value="True"><Setter TargetName="Bd" Property="Opacity" Value="0.8"/></Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="Bd" Property="Opacity" Value="0.4"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Ghost" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="#18181B"/><Setter Property="BorderBrush" Value="#2E2E33"/><Setter Property="BorderThickness" Value="1"/><Setter Property="Foreground" Value="#DDE1EA"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="Bd" Background="{TemplateBinding Background}" CornerRadius="8" Padding="{TemplateBinding Padding}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}">
          <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#211317"/><Setter TargetName="Bd" Property="BorderBrush" Value="#6A2430"/></Trigger>
          <Trigger Property="IsPressed" Value="True"><Setter TargetName="Bd" Property="Opacity" Value="0.8"/></Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="Bd" Property="Opacity" Value="0.4"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Danger" TargetType="Button" BasedOn="{StaticResource Ghost}"><Setter Property="Foreground" Value="#FF7A8F"/></Style>

    <Style x:Key="Cap" TargetType="Button">
      <Setter Property="WindowChrome.IsHitTestVisibleInChrome" Value="True"/><Setter Property="Width" Value="46"/><Setter Property="Height" Value="48"/>
      <Setter Property="Foreground" Value="#A0A0A8"/><Setter Property="FontFamily" Value="{StaticResource Icons}"/><Setter Property="FontSize" Value="10"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="Bd" Background="Transparent"><ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#22121A"/></Trigger></ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="CapClose" TargetType="Button" BasedOn="{StaticResource Cap}">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="Bd" Background="Transparent"><ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#C42B1C"/></Trigger></ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>

    <Style TargetType="TextBox">
      <Setter Property="Background" Value="#0E0E10"/><Setter Property="Foreground" Value="#E8EAF0"/><Setter Property="BorderBrush" Value="#2E2E33"/>
      <Setter Property="Padding" Value="10,8"/><Setter Property="CaretBrush" Value="White"/><Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="TextBox">
        <Border x:Name="Bd" Background="{TemplateBinding Background}" CornerRadius="8" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1">
          <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}"/>
        </Border>
        <ControlTemplate.Triggers><Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#FF2E4A"/></Trigger></ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Log" TargetType="TextBox" BasedOn="{StaticResource {x:Type TextBox}}">
      <Setter Property="IsReadOnly" Value="True"/><Setter Property="FontFamily" Value="Cascadia Mono, Consolas"/><Setter Property="FontSize" Value="12"/>
      <Setter Property="Background" Value="#0A0A0B"/><Setter Property="Foreground" Value="#C9C9CF"/><Setter Property="VerticalContentAlignment" Value="Top"/>
      <Setter Property="VerticalScrollBarVisibility" Value="Auto"/><Setter Property="HorizontalScrollBarVisibility" Value="Auto"/>
    </Style>

    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="#DDE1EA"/><Setter Property="Margin" Value="0,7"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="CheckBox">
        <StackPanel Orientation="Horizontal" Background="Transparent">
          <Border x:Name="Box" Width="18" Height="18" CornerRadius="5" BorderThickness="1.5" BorderBrush="#3A3A40" Background="#0E0E10" VerticalAlignment="Top" Margin="0,2,0,0">
            <TextBlock x:Name="Mark" Text="&#xE73E;" FontFamily="{StaticResource Icons}" FontSize="11" Foreground="White" HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed"/>
          </Border>
          <ContentPresenter Margin="12,0,0,0"/>
        </StackPanel>
        <ControlTemplate.Triggers>
          <Trigger Property="IsChecked" Value="True">
            <Setter TargetName="Box" Property="Background" Value="{StaticResource AccentBrush}"/><Setter TargetName="Box" Property="BorderBrush" Value="Transparent"/>
            <Setter TargetName="Mark" Property="Visibility" Value="Visible"/>
          </Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>

    <Style TargetType="Slider">
      <Setter Property="Cursor" Value="Hand"/><Setter Property="IsMoveToPointEnabled" Value="True"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Slider">
        <Grid Height="22" Background="Transparent">
          <Border Height="4" CornerRadius="2" Background="#2A1015" VerticalAlignment="Center"/>
          <Track x:Name="PART_Track">
            <Track.DecreaseRepeatButton><RepeatButton Command="Slider.DecreaseLarge" Focusable="False"><RepeatButton.Template><ControlTemplate><Border Height="4" CornerRadius="2" VerticalAlignment="Center" Background="{StaticResource AccentBrush}"/></ControlTemplate></RepeatButton.Template></RepeatButton></Track.DecreaseRepeatButton>
            <Track.IncreaseRepeatButton><RepeatButton Command="Slider.IncreaseLarge" Focusable="False"><RepeatButton.Template><ControlTemplate><Border Background="Transparent"/></ControlTemplate></RepeatButton.Template></RepeatButton></Track.IncreaseRepeatButton>
            <Track.Thumb><Thumb><Thumb.Template><ControlTemplate><Ellipse Width="16" Height="16" Fill="White" Effect="{StaticResource Glow}"/></ControlTemplate></Thumb.Template></Thumb></Track.Thumb>
          </Track>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Rows" TargetType="ListBox">
      <Setter Property="Background" Value="#0C0708"/><Setter Property="BorderBrush" Value="#2E1218"/><Setter Property="BorderThickness" Value="1"/><Setter Property="Foreground" Value="#F0E6E8"/>
      <Setter Property="ScrollViewer.HorizontalScrollBarVisibility" Value="Disabled"/><Setter Property="VirtualizingPanel.IsVirtualizing" Value="True"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ListBox">
        <Border CornerRadius="12" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" Padding="4">
          <ScrollViewer Focusable="False" CanContentScroll="True" HorizontalScrollBarVisibility="Disabled"><ItemsPresenter/></ScrollViewer></Border>
      </ControlTemplate></Setter.Value></Setter>
      <Setter Property="ItemContainerStyle"><Setter.Value><Style TargetType="ListBoxItem">
        <Setter Property="HorizontalContentAlignment" Value="Stretch"/><Setter Property="Foreground" Value="#F0E6E8"/>
        <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ListBoxItem">
          <Border x:Name="Bd" CornerRadius="8" Padding="10,5" Background="Transparent"><ContentPresenter/></Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#1E0B10"/></Trigger>
            <Trigger Property="IsSelected" Value="True"><Setter TargetName="Bd" Property="Background" Value="#4A0F1D"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate></Setter.Value></Setter>
      </Style></Setter.Value></Setter>
    </Style>
    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="8"/><Setter Property="MinWidth" Value="8"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ScrollBar">
        <Track x:Name="PART_Track" IsDirectionReversed="True"><Track.Thumb><Thumb><Thumb.Template><ControlTemplate TargetType="Thumb">
          <Border CornerRadius="4" Background="#3A1A20" Margin="1"/></ControlTemplate></Thumb.Template></Thumb></Track.Thumb></Track>
      </ControlTemplate></Setter.Value></Setter>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Width" Value="Auto"/><Setter Property="MinWidth" Value="0"/><Setter Property="Height" Value="8"/><Setter Property="MinHeight" Value="8"/>
          <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ScrollBar">
            <Track x:Name="PART_Track"><Track.Thumb><Thumb><Thumb.Template><ControlTemplate TargetType="Thumb">
              <Border CornerRadius="4" Background="#3A1A20" Margin="1"/></ControlTemplate></Thumb.Template></Thumb></Track.Thumb></Track>
          </ControlTemplate></Setter.Value></Setter>
        </Trigger>
      </Style.Triggers>
    </Style>
  </Window.Resources>

  <Grid x:Name="Root" Background="#030203">
    <Grid.ColumnDefinitions><ColumnDefinition Width="236"/><ColumnDefinition/></Grid.ColumnDefinitions>
    <Grid.RowDefinitions><RowDefinition Height="48"/><RowDefinition/><RowDefinition Height="34"/></Grid.RowDefinitions>

    <Border Grid.ColumnSpan="2" Grid.RowSpan="3" IsHitTestVisible="False"><Border.Background><RadialGradientBrush Center="1,0" GradientOrigin="1,0" RadiusX="0.8" RadiusY="1"><GradientStop Color="#40FF1F3D" Offset="0"/><GradientStop Color="#14FF1F3D" Offset="0.45"/><GradientStop Color="#00FF1F3D" Offset="1"/></RadialGradientBrush></Border.Background></Border>
    <Border Grid.ColumnSpan="2" Grid.RowSpan="3" IsHitTestVisible="False"><Border.Background><RadialGradientBrush Center="0.15,1" GradientOrigin="0.15,1" RadiusX="0.7" RadiusY="0.8"><GradientStop Color="#30B0001C" Offset="0"/><GradientStop Color="#00B0001C" Offset="1"/></RadialGradientBrush></Border.Background></Border>
    <Border Grid.RowSpan="3" Background="#B0070305" BorderBrush="#3A1018" BorderThickness="0,0,1,0"/>
    <StackPanel Orientation="Horizontal" Margin="22,0,0,0" VerticalAlignment="Center">
      <Border Width="28" Height="28" CornerRadius="8" Background="{StaticResource AccentBrush}" Effect="{StaticResource Glow}">
        <TextBlock Text="&#xE945;" FontFamily="{StaticResource Icons}" Foreground="White" FontSize="14" HorizontalAlignment="Center" VerticalAlignment="Center"/>
      </Border>
      <TextBlock FontSize="17" FontWeight="Black" Margin="10,0,0,0" VerticalAlignment="Center"><Run Text="HYPE"/><Run Text=" TWEAKS" Foreground="#FF2E4A"/><TextBlock.Effect><DropShadowEffect Color="#FF1F3D" BlurRadius="14" ShadowDepth="0" Opacity="0.8"/></TextBlock.Effect></TextBlock>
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

    <ScrollViewer Grid.Row="1" Margin="0,10,0,34" VerticalScrollBarVisibility="Auto"><StackPanel>
      <TextBlock Text="OPTIMIZE" Style="{StaticResource Label}" Margin="26,0,0,8"/>
      <RadioButton x:Name="NavDash"  Style="{StaticResource Nav}" Tag="&#xE80F;" Content="Dashboard" IsChecked="True"/>
      <RadioButton x:Name="NavProfiles" Style="{StaticResource Nav}" Tag="&#xE8FD;" Content="Game Profiles"/>
      <RadioButton x:Name="NavMon"   Style="{StaticResource Nav}" Tag="&#xE7F4;" Content="Monitor"/>
      <RadioButton x:Name="NavPerf"  Style="{StaticResource Nav}" Tag="&#xEC4A;" Content="FPS &amp; Performance"/>
      <RadioButton x:Name="NavDisplay" Style="{StaticResource Nav}" Tag="&#xE7F8;" Content="Display"/><RadioButton x:Name="NavColor" Style="{StaticResource Nav}" Tag="&#xE790;" Content="Color &amp; Quality"/><RadioButton x:Name="NavInput" Style="{StaticResource Nav}" Tag="&#xE962;" Content="Input &amp; Latency"/>
      <RadioButton x:Name="NavNet"   Style="{StaticResource Nav}" Tag="&#xE968;" Content="Network &amp; Wi-Fi"/><RadioButton x:Name="NavPad" Style="{StaticResource Nav}" Tag="&#xE7FC;" Content="Controller"/>
      <RadioButton x:Name="NavPriv"  Style="{StaticResource Nav}" Tag="&#xE72E;" Content="Privacy &amp; Bloat"/>
      <RadioButton x:Name="NavWin"   Style="{StaticResource Nav}" Tag="&#xE770;" Content="Windows &amp; QoL"/>
      <TextBlock Text="TOOLS" Style="{StaticResource Label}" Margin="26,18,0,8"/>
      <RadioButton x:Name="NavClean" Style="{StaticResource Nav}" Tag="&#xE74D;" Content="Cleaner"/>
      <RadioButton x:Name="NavFixer" Style="{StaticResource Nav}" Tag="&#xE90F;" Content="Fixer"/>
      <RadioButton x:Name="NavTasks" Style="{StaticResource Nav}" Tag="&#xE950;" Content="Task Manager"/>
      <RadioButton x:Name="NavApps"  Style="{StaticResource Nav}" Tag="&#xE895;" Content="Apps &amp; Updates"/><RadioButton x:Name="NavStart" Style="{StaticResource Nav}" Tag="&#xE7E8;" Content="Startup Apps"/>
      <RadioButton x:Name="NavBoost" Style="{StaticResource Nav}" Tag="&#xE945;" Content="Game Boost"/>
      <RadioButton x:Name="NavDebloat" Style="{StaticResource Nav}" Tag="&#xE7B8;" Content="Debloat Apps"/>
      <RadioButton x:Name="NavBench" Style="{StaticResource Nav}" Tag="&#xE9D9;" Content="Benchmark"/>
      <RadioButton x:Name="NavTools" Style="{StaticResource Nav}" Tag="&#xE896;" Content="Tool Downloads"/><RadioButton x:Name="NavSettings" Style="{StaticResource Nav}" Tag="&#xE713;" Content="Settings"/>
    </StackPanel></ScrollViewer>
    <TextBlock Grid.Row="1" Grid.RowSpan="2" VerticalAlignment="Bottom" Margin="26,0,0,16" Style="{StaticResource Small}" FontSize="11.5" x:Name="TxtVersion"/>

    <Grid Grid.Row="1" Grid.Column="1">
      <!-- DASHBOARD -->
      <ScrollViewer x:Name="PageDash" VerticalScrollBarVisibility="Auto">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Dashboard" Style="{StaticResource H1}"/>
          <TextBlock Text="Live system status, one-click optimization and health checks." Style="{StaticResource Sub}" Margin="0,4,0,18"/>
          <Border CornerRadius="18" Padding="28,24" Margin="0,0,0,12" BorderBrush="#4A1018" BorderThickness="1">
            <Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="1,1"><GradientStop Color="#4A0711" Offset="0"/><GradientStop Color="#1A0709" Offset="0.55"/><GradientStop Color="#0D0A0B" Offset="1"/></LinearGradientBrush></Border.Background>
            <Border.Effect><DropShadowEffect Color="#FF1F3D" BlurRadius="40" ShadowDepth="0" Opacity="0.18"/></Border.Effect>
            <Grid>
              <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <Grid Width="136" Height="136" VerticalAlignment="Center">
                <Ellipse Stroke="#2E1015" StrokeThickness="11" Margin="5.5"/>
                <Path x:Name="RingArc" Stroke="{StaticResource AccentBrush}" StrokeThickness="11" StrokeStartLineCap="Round" StrokeEndLineCap="Round">
                  <Path.Effect><DropShadowEffect Color="#FF2E4A" BlurRadius="16" ShadowDepth="0" Opacity="0.7"/></Path.Effect>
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
                  <TextBlock x:Name="TxtSafety" Grid.Column="1" Text="Safety: checking restore points..." Foreground="#E2C5C9" FontSize="12.5" TextWrapping="Wrap"/>
                </Grid>
                <TextBlock Text="Every tweak has its own Undo button and is backed up before it changes." Foreground="#A88A8F" FontSize="12" Margin="0,4,0,0" TextWrapping="Wrap"/>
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

          <UniformGrid Columns="4">
            <Border Style="{StaticResource Card}" Margin="0,0,6,10"><StackPanel>
              <TextBlock Text="CPU" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtCpu" Text="--" FontSize="28" FontWeight="Bold" Margin="0,4,0,0"/>
              <ProgressBar x:Name="BarCpu" Style="{StaticResource Bar}" Margin="0,8"/>
              <TextBlock x:Name="TxtCpuName" Style="{StaticResource Small}" TextWrapping="NoWrap" TextTrimming="CharacterEllipsis"/>
            </StackPanel></Border>
            <Border Style="{StaticResource Card}" Margin="6,0,6,10"><StackPanel>
              <TextBlock Text="GPU" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtGpu" Text="--" FontSize="28" FontWeight="Bold" Margin="0,4,0,0"/>
              <ProgressBar x:Name="BarGpu" Style="{StaticResource Bar}" Margin="0,8"/>
              <TextBlock x:Name="TxtGpuSub" Style="{StaticResource Small}" TextWrapping="NoWrap" TextTrimming="CharacterEllipsis"/>
            </StackPanel></Border>
            <Border Style="{StaticResource Card}" Margin="6,0,6,10"><StackPanel>
              <TextBlock Text="MEMORY" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtRam" Text="--" FontSize="28" FontWeight="Bold" Margin="0,4,0,0"/>
              <ProgressBar x:Name="BarRam" Style="{StaticResource Bar}" Margin="0,8"/>
              <TextBlock x:Name="TxtRamSub" Style="{StaticResource Small}" TextWrapping="NoWrap"/>
            </StackPanel></Border>
            <Border Style="{StaticResource Card}" Margin="6,0,0,10"><StackPanel>
              <TextBlock Text="PING (1.1.1.1)" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtPing" Text="--" FontSize="28" FontWeight="Bold" Margin="0,4,0,0"/>
              <ProgressBar x:Name="BarPing" Style="{StaticResource Bar}" Maximum="150" Margin="0,8"/>
              <TextBlock x:Name="TxtPingSub" Style="{StaticResource Small}" TextWrapping="NoWrap"/>
            </StackPanel></Border>
          </UniformGrid>

          <Grid>
            <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition/></Grid.ColumnDefinitions>
            <Border x:Name="CardSys" Style="{StaticResource Card}" Margin="0,0,6,10" Cursor="Hand" ToolTip="Click for full system details"><StackPanel>
              <Grid Margin="0,0,0,10"><TextBlock Text="SYSTEM" Style="{StaticResource Label}"/>
                <TextBlock Text="View all details &#x203A;" Foreground="#FF4A62" FontSize="12" FontWeight="SemiBold" HorizontalAlignment="Right"/></Grid>
              <StackPanel x:Name="SysInfo"/>
            </StackPanel></Border>
            <Border Grid.Column="1" Style="{StaticResource Card}" Margin="6,0,0,10"><StackPanel>
              <TextBlock Text="HEALTH CHECK" Style="{StaticResource Label}" Margin="0,0,0,6"/>
              <StackPanel x:Name="HealthList"><TextBlock Text="Checking..." Style="{StaticResource Small}"/></StackPanel>
              <WrapPanel Margin="0,10,0,0">
                <Button x:Name="BtnOpenDisplay" Content="Display settings" Style="{StaticResource Ghost}" Padding="12,6" Margin="0,4,8,0"/>
                <Button x:Name="BtnOpenGraphics" Content="Graphics settings" Style="{StaticResource Ghost}" Padding="12,6" Margin="0,4,8,0"/>
                <Button x:Name="BtnOpenUpdates" Content="Driver updates" Style="{StaticResource Ghost}" Padding="12,6" Margin="0,4,0,0"/>
              </WrapPanel>
            </StackPanel></Border>
          </Grid>
        </StackPanel>
      </ScrollViewer>

      <!-- PERFORMANCE -->
      <ScrollViewer x:Name="PagePerf" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,200,0"><TextBlock Text="FPS &amp; Performance" Style="{StaticResource H1}"/>
            <TextBlock Text="CPU, GPU and scheduler settings for higher, steadier frame rates." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnRecPerf" Tag="Perf" Content="Apply recommended" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <StackPanel x:Name="ListPerf" Margin="0,12,0,0"/>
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
            <Border Width="56" Height="56" CornerRadius="14" Background="#2A0D14" Margin="0,0,18,0" Effect="{StaticResource Glow}"><TextBlock Text="&#xE916;" FontFamily="{StaticResource Icons}" FontSize="24" Foreground="#FF4A62" HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
            <StackPanel Grid.Column="1" VerticalAlignment="Center" Margin="0,0,16,0">
              <TextBlock Text="TIMER RESOLUTION" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtTimerRes" FontSize="26" FontWeight="SemiBold" Foreground="White" Effect="{StaticResource GlowText}"/>
              <TextBlock x:Name="TxtTimerSub" Style="{StaticResource Small}" Margin="0,2,0,0"/>
            </StackPanel>
            <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
              <Button x:Name="BtnTimer05" Tag="5000" Content="0.5 ms" Style="{StaticResource Btn}"/>
              <Button x:Name="BtnTimer1" Tag="10000" Content="1 ms" Style="{StaticResource Ghost}"/>
              <Button x:Name="BtnTimerOff" Tag="0" Content="Default" Style="{StaticResource Ghost}" Margin="0"/>
            </StackPanel>
          </Grid></Border>
          <StackPanel x:Name="ListInput"/>
          <Border Style="{StaticResource Card}" Background="#1A0B0E" BorderBrush="#3D1A20"><TextBlock Style="{StaticResource Small}" Foreground="#E5A9B1"
            Text="Biggest real wins for input delay: run your monitor at its highest refresh rate, cap FPS a few frames below it (or use NVIDIA Reflex / AMD Anti-Lag in game), and set your mouse polling rate to 1000 Hz or higher in its own software."/></Border>
        </StackPanel>
      </ScrollViewer>

      <!-- NETWORK -->
      <ScrollViewer x:Name="PageNet" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,200,0"><TextBlock Text="Network &amp; Wi-Fi" Style="{StaticResource H1}"/>
            <TextBlock Text="Lower ping on Ethernet and Wi-Fi, test your connection, pick the fastest DNS and repair networking." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnRecNet" Tag="Net" Content="Apply recommended" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <StackPanel x:Name="ListNet" Margin="0,12,0,0"/>

          <TextBlock Text="INTERNET SPEED TEST" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}"><StackPanel>
            <Grid>
              <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <StackPanel><TextBlock Text="DOWNLOAD" Style="{StaticResource Label}"/><TextBlock x:Name="TxtSpdDown" Text="--" FontSize="30" FontWeight="Bold" Effect="{StaticResource GlowText}"/><TextBlock Text="Mbps" Style="{StaticResource Small}"/></StackPanel>
              <StackPanel Grid.Column="1"><TextBlock Text="UPLOAD" Style="{StaticResource Label}"/><TextBlock x:Name="TxtSpdUp" Text="--" FontSize="30" FontWeight="Bold" Effect="{StaticResource GlowText}"/><TextBlock Text="Mbps" Style="{StaticResource Small}"/></StackPanel>
              <StackPanel Grid.Column="2"><TextBlock Text="PING" Style="{StaticResource Label}"/><TextBlock x:Name="TxtSpdPing" Text="--" FontSize="30" FontWeight="Bold" Effect="{StaticResource GlowText}"/><TextBlock x:Name="TxtSpdJit" Text="ms" Style="{StaticResource Small}"/></StackPanel>
              <Button x:Name="BtnSpeed" Grid.Column="3" Content="Run speed test" Style="{StaticResource Btn}" VerticalAlignment="Center" Margin="0"/>
            </Grid>
            <TextBlock x:Name="TxtSpdSub" Style="{StaticResource Small}" Margin="0,10,0,0" Text="Tests against Cloudflare's nearest server and uses about 60 MB of data. Close downloads and streams first for a true result."/>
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
          <TextBlock Text="Live CPU, GPU, memory and temperatures over the last 2 minutes, plus driver and Windows Update checks." Style="{StaticResource Sub}" Margin="0,4,0,18"/>
          <UniformGrid x:Name="MonGrid" Columns="3" Margin="0,0,-10,0"/>
          <TextBlock Text="FANS &amp; COOLING" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <StackPanel Margin="0,0,20,0">
              <TextBlock Text="GPU FAN" Style="{StaticResource Label}"/>
              <TextBlock x:Name="TxtFanGpu" Text="--" FontSize="26" FontWeight="Bold" Effect="{StaticResource GlowText}"/>
              <TextBlock Style="{StaticResource Small}" Margin="0,4,0,0" Text="CPU and case fans are run by your motherboard, and Windows has no way to set their speed on its own. For custom fan curves on every fan, use the free FanControl app or your BIOS fan settings. GPU fan curves are set in MSI Afterburner. The switch below makes Windows spin fans up before it slows your CPU."/>
            </StackPanel>
            <StackPanel Grid.Column="1" VerticalAlignment="Center">
              <Button x:Name="BtnFanControl" Content="Get FanControl (all fans)" Style="{StaticResource Btn}" Margin="0,0,0,8"/>
              <Button x:Name="BtnAfterburner" Content="Get MSI Afterburner (GPU fan)" Style="{StaticResource Ghost}" Margin="0"/>
            </StackPanel>
          </Grid></Border>
          <StackPanel x:Name="ListFan"/>
          <TextBlock Text="DRIVERS &amp; UPDATES" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}"><StackPanel>
            <Grid>
              <TextBlock x:Name="TxtUpdState" Text="Not checked yet." Style="{StaticResource Small}" VerticalAlignment="Center" Margin="0,0,160,0"/>
              <Button x:Name="BtnCheckUpd" Content="Run checks" Style="{StaticResource Btn}" HorizontalAlignment="Right" Margin="0"/>
            </Grid>
            <StackPanel x:Name="UpdList" Margin="0,6,0,0"/>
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
          <Border Style="{StaticResource Card}" Background="#1A0B0E" BorderBrush="#3D1A20"><TextBlock Style="{StaticResource Small}" Foreground="#E5A9B1"
            Text="Each setting a profile uses also has its own switch on the Network, FPS &amp; Performance and Display pages, so you can fine-tune after picking a profile. Settings your PC has no hardware for (for example Wi-Fi on a desktop) are skipped."/></Border>
        </StackPanel>
      </ScrollViewer>

      <!-- COLOR & QUALITY -->
      <ScrollViewer x:Name="PageColor" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Color &amp; Quality" Style="{StaticResource H1}"/>
          <TextBlock Text="Change your screen's colors and resolution and see it live. Every change goes back by itself after 15 seconds unless you click Keep, so you can never get stuck with a bad picture." Style="{StaticResource Sub}" Margin="0,4,0,14"/>
          <Border x:Name="KeepBar" Visibility="Collapsed" CornerRadius="12" Padding="18,12" Margin="0,0,0,12" Background="#3A0F19" BorderBrush="#FF2E4A" BorderThickness="1" Effect="{StaticResource Glow}"><Grid>
            <TextBlock x:Name="TxtKeep" VerticalAlignment="Center" FontWeight="SemiBold" Foreground="White" Margin="0,0,200,0" TextWrapping="Wrap"/>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right"><Button x:Name="BtnKeep" Content="Keep" Style="{StaticResource Btn}"/><Button x:Name="BtnRevert" Content="Revert" Style="{StaticResource Ghost}" Margin="0"/></StackPanel>
          </Grid></Border>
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
              <TextBlock x:Name="TxtModeCur" FontSize="22" FontWeight="SemiBold" Effect="{StaticResource GlowText}"/>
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
        <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition/></Grid.RowDefinitions>
        <StackPanel><TextBlock Text="Task Manager" Style="{StaticResource H1}"/>
          <TextBlock x:Name="TxtTaskSub" Style="{StaticResource Sub}" Text="Everything running on your PC, updated every 2 seconds. End what you don't need before gaming."/></StackPanel>
        <Grid Grid.Row="1" Margin="0,14,0,10">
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
        <Grid Grid.Row="2" Margin="19,0,23,6">
          <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="80"/><ColumnDefinition Width="80"/><ColumnDefinition Width="100"/><ColumnDefinition Width="160"/></Grid.ColumnDefinitions>
          <TextBlock Text="NAME" Style="{StaticResource Label}"/><TextBlock Grid.Column="1" Text="PID" Style="{StaticResource Label}"/>
          <TextBlock Grid.Column="2" Text="CPU" Style="{StaticResource Label}"/><TextBlock Grid.Column="3" Text="MEMORY" Style="{StaticResource Label}"/>
        </Grid>
        <ListBox x:Name="TaskList" Grid.Row="3" Style="{StaticResource Rows}">
          <ListBox.ItemTemplate><DataTemplate><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="80"/><ColumnDefinition Width="80"/><ColumnDefinition Width="100"/><ColumnDefinition Width="160"/></Grid.ColumnDefinitions>
            <TextBlock Text="{Binding Name}" VerticalAlignment="Center" TextTrimming="CharacterEllipsis" FontWeight="SemiBold" Margin="0,0,10,0"/>
            <TextBlock Grid.Column="1" Text="{Binding Id}" Foreground="#A8979A" VerticalAlignment="Center"/>
            <TextBlock Grid.Column="2" Text="{Binding CpuText}" VerticalAlignment="Center"/>
            <TextBlock Grid.Column="3" Text="{Binding MemText}" VerticalAlignment="Center"/>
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
      <ScrollViewer x:Name="PageSearch" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Search results" Style="{StaticResource H1}"/>
          <TextBlock x:Name="TxtSearchCount" Style="{StaticResource Sub}" Margin="0,4,0,18"/>
          <StackPanel x:Name="SearchList"/>
        </StackPanel>
      </ScrollViewer>

      <!-- BENCHMARK -->
      <ScrollViewer x:Name="PageBench" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Benchmark" Style="{StaticResource H1}"/>
          <TextBlock Text="Run it once before you tweak (that run becomes your baseline), then again after applying tweaks and restarting, to see what actually changed. Close games and heavy apps first." Style="{StaticResource Sub}" Margin="0,4,0,18"/>
          <Border Style="{StaticResource Card}"><StackPanel>
            <StackPanel Orientation="Horizontal" Margin="0,0,0,12">
              <Button x:Name="BtnBench" Content="Run benchmark (about 20 s)" Style="{StaticResource Btn}"/>
              <Button x:Name="BtnBenchReset" Content="Reset baseline" Style="{StaticResource Ghost}" Margin="0"/>
            </StackPanel>
            <TextBox x:Name="TxtBenchOut" Style="{StaticResource Log}" Height="190"/>
          </StackPanel></Border>
          <Border Style="{StaticResource Card}" Background="#1A0B0E" BorderBrush="#3D1A20"><TextBlock Style="{StaticResource Small}" Foreground="#E5A9B1"
            Text="What is measured: Wake-up latency is how late Windows wakes a thread that asked for 1 ms (games rely on this for frame pacing and input polling); lower and steadier is better. CPU score is single-core speed, which shows the effect of power plans and throttling. Ping and jitter go to 1.1.1.1. This is not an in-game FPS counter: for FPS, compare the same scene in your game's own benchmark or an overlay."/></Border>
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
            <TextBlock Text="Uninstall the preinstalled apps you never use. Only apps that are installed on this PC are listed. Any of them can be reinstalled from the Microsoft Store." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnDebloatAll" Content="Remove all listed" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <StackPanel x:Name="DebloatList" Margin="0,12,0,0"/>
        </StackPanel>
      </ScrollViewer>

      <!-- CLEANER -->
      <ScrollViewer x:Name="PageClean" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Cleaner" Style="{StaticResource H1}"/>
          <TextBlock Text="Free disk space safely. Analyze first to see how much each item takes. Files in use are skipped." Style="{StaticResource Sub}" Margin="0,4,0,18"/>
          <Border Style="{StaticResource Card}"><StackPanel>
            <CheckBox x:Name="ChkTemp" IsChecked="True"><StackPanel><TextBlock Text="User temp files" FontWeight="SemiBold"/><TextBlock Text="Leftover files apps did not clean up." Style="{StaticResource Small}"/></StackPanel></CheckBox>
            <CheckBox x:Name="ChkWinTemp" IsChecked="True"><StackPanel><TextBlock Text="Windows temp files" FontWeight="SemiBold"/><TextBlock Text="System-wide temporary files." Style="{StaticResource Small}"/></StackPanel></CheckBox>
            <CheckBox x:Name="ChkUpdate" IsChecked="True"><StackPanel><TextBlock Text="Windows Update cache" FontWeight="SemiBold"/><TextBlock Text="Update installers that are already installed. Often several GB." Style="{StaticResource Small}"/></StackPanel></CheckBox>
            <CheckBox x:Name="ChkDumps" IsChecked="True"><StackPanel><TextBlock Text="Crash dumps and error reports" FontWeight="SemiBold"/><TextBlock Text="Debug files from old crashes." Style="{StaticResource Small}"/></StackPanel></CheckBox>
            <CheckBox x:Name="ChkBrowser" IsChecked="True"><StackPanel><TextBlock Text="Browser caches (Chrome / Edge / Brave / Firefox)" FontWeight="SemiBold"/><TextBlock Text="Cached web files. You stay logged in; pages load a little slower the first time. Close the browser first to clean it all." Style="{StaticResource Small}"/></StackPanel></CheckBox>
            <CheckBox x:Name="ChkDelivOpt" IsChecked="True"><StackPanel><TextBlock Text="Delivery Optimization cache" FontWeight="SemiBold"/><TextBlock Text="Update pieces Windows keeps to share with other PCs." Style="{StaticResource Small}"/></StackPanel></CheckBox>
            <CheckBox x:Name="ChkThumb"><StackPanel><TextBlock Text="Thumbnail cache" FontWeight="SemiBold"/><TextBlock Text="Image previews in File Explorer. Rebuilt as you browse." Style="{StaticResource Small}"/></StackPanel></CheckBox>
            <CheckBox x:Name="ChkShader"><StackPanel><TextBlock Text="GPU shader caches (DirectX / NVIDIA / AMD / Intel)" FontWeight="SemiBold"/><TextBlock Text="Fixes stutter after driver updates. Games rebuild shaders on next launch (the first minutes may stutter)." Style="{StaticResource Small}"/></StackPanel></CheckBox>
            <CheckBox x:Name="ChkRecycle"><StackPanel><TextBlock Text="Empty Recycle Bin" FontWeight="SemiBold"/><TextBlock Text="Permanently deletes everything in the Recycle Bin." Style="{StaticResource Small}"/></StackPanel></CheckBox>
            <StackPanel Orientation="Horizontal" Margin="0,14,0,12">
              <Button x:Name="BtnScan" Content="Analyze" Style="{StaticResource Ghost}"/>
              <Button x:Name="BtnClean" Content="Clean selected" Style="{StaticResource Btn}"/>
            </StackPanel>
            <TextBox x:Name="TxtCleanOut" Style="{StaticResource Log}" Height="170"/>
          </StackPanel></Border>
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
          <StackPanel x:Name="StartupList" Margin="0,12,0,0"/>
        </StackPanel>
      </ScrollViewer>

      <!-- BOOST -->
      <!-- DISPLAY -->
      <ScrollViewer x:Name="PageDisplay" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <Grid Margin="0,0,0,8"><StackPanel Margin="0,0,200,0"><TextBlock Text="Display" Style="{StaticResource H1}"/>
            <TextBlock Text="Monitor and frame presentation settings for smoother motion and lower display latency." Style="{StaticResource Sub}"/></StackPanel>
            <Button x:Name="BtnRecDisplay" Tag="Display" Content="Apply recommended" Style="{StaticResource Btn}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0"/></Grid>
          <Border Style="{StaticResource Card}" Margin="0,12,0,10" Padding="22,18"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <Border Width="56" Height="56" CornerRadius="14" Background="#2A0D14" Margin="0,0,18,0"><TextBlock Text="&#xE7F8;" FontFamily="{StaticResource Icons}" FontSize="24" Foreground="#FF4A62" HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
            <StackPanel Grid.Column="1" VerticalAlignment="Center">
              <TextBlock x:Name="TxtMonHz" FontSize="26" FontWeight="SemiBold" Foreground="White"/>
              <TextBlock x:Name="TxtMonSub" Style="{StaticResource Small}" Margin="0,2,0,0"/>
            </StackPanel>
            <Button x:Name="BtnDispAdv" Grid.Column="2" Content="Advanced display settings" Style="{StaticResource Ghost}" VerticalAlignment="Center" Margin="0"/>
          </Grid></Border>
          <StackPanel x:Name="ListDisplay"/>
          <Border Style="{StaticResource Card}" Background="#1A0B0E" BorderBrush="#3D1A20"><TextBlock Style="{StaticResource Small}" Foreground="#E5A9B1"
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
                <Ellipse x:Name="DotL" Width="8" Height="8" Canvas.Left="61" Canvas.Top="61" Fill="#FF2E4A"><Ellipse.Effect><DropShadowEffect Color="#FF2E4A" BlurRadius="12" ShadowDepth="0"/></Ellipse.Effect></Ellipse>
              </Canvas></Border>
              <TextBlock x:Name="TxtDriftL" Style="{StaticResource Small}" HorizontalAlignment="Center" Margin="0,8,0,0"/>
            </StackPanel>
            <StackPanel Grid.Column="1" Margin="0,0,26,0">
              <TextBlock Text="RIGHT STICK" Style="{StaticResource Label}" HorizontalAlignment="Center" Margin="0,0,0,8"/>
              <Border Width="132" Height="132" CornerRadius="66" Background="#0C0C0E" BorderBrush="#2E2E33" BorderThickness="1"><Canvas Width="130" Height="130">
                <Line X1="65" Y1="8" X2="65" Y2="122" Stroke="#1E1E22"/><Line X1="8" Y1="65" X2="122" Y2="65" Stroke="#1E1E22"/>
                <Ellipse x:Name="DzR" Stroke="#FF4A62" StrokeThickness="1.5" StrokeDashArray="3 2" Fill="#22FF2E4A"/>
                <Ellipse x:Name="DotR" Width="8" Height="8" Canvas.Left="61" Canvas.Top="61" Fill="#FF2E4A"><Ellipse.Effect><DropShadowEffect Color="#FF2E4A" BlurRadius="12" ShadowDepth="0"/></Ellipse.Effect></Ellipse>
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
              <StackPanel Orientation="Horizontal" Margin="0,10,0,0">
                <Button x:Name="BtnRumble" Content="Test vibration" Style="{StaticResource Ghost}"/>
                <Button x:Name="BtnPoll" Content="Measure polling rate" Style="{StaticResource Ghost}" Margin="0"/>
              </StackPanel>
              <TextBlock x:Name="TxtPoll" Style="{StaticResource Small}" Margin="0,8,0,0" Text="Polling rate: move both sticks in circles while it measures (3 s)."/>
            </StackPanel>
          </Grid></Border>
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
          <StackPanel x:Name="ListPad"/>
          <Border Style="{StaticResource Card}" Background="#1A0B0E" BorderBrush="#3D1A20"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <TextBlock Style="{StaticResource Small}" Foreground="#E5A9B1" Margin="0,0,16,0" VerticalAlignment="Center"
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
          <Grid><TextBlock x:Name="TxtAppsHead" Text="INSTALLED PROGRAMS" Style="{StaticResource H2}" VerticalAlignment="Bottom"/>
            <Grid Width="260" HorizontalAlignment="Right" Margin="0,12,0,8">
              <TextBox x:Name="TxtAppSearch" Height="34" Padding="16,0,6,0"/>
              <TextBlock Text="&#xE721;" FontFamily="{StaticResource Icons}" Foreground="#77777F" Margin="12,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
              <TextBlock x:Name="TxtAppSearchHint" Text="Filter programs..." Foreground="#5E5E66" Margin="35,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
            </Grid></Grid>
          <StackPanel x:Name="AppList"/>
        </StackPanel>
      </ScrollViewer>

      <!-- TOOL DOWNLOADS -->
      <ScrollViewer x:Name="PageTools" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Tool Downloads" Style="{StaticResource H1}"/>
          <TextBlock Text="Trusted free tools for monitoring, testing and fixing your PC. Each button opens the official download page in your browser. Nothing is downloaded automatically." Style="{StaticResource Sub}" Margin="0,4,0,14"/>
          <UniformGrid x:Name="ToolGrid" Columns="2" Margin="-5,0,-5,0"/>
        </StackPanel>
      </ScrollViewer>

      <!-- SETTINGS -->
      <ScrollViewer x:Name="PageSettings" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
        <StackPanel Margin="32,6,32,28">
          <TextBlock Text="Settings" Style="{StaticResource H1}"/>
          <TextBlock Text="Your license and how long it has left." Style="{StaticResource Sub}" Margin="0,4,0,0"/>
          <TextBlock Text="LICENSE" Style="{StaticResource H2}"/>
          <Border Style="{StaticResource Card}" Padding="24,20"><Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <Border x:Name="LicIconBox" Width="64" Height="64" CornerRadius="16" VerticalAlignment="Top" Margin="0,0,20,0">
              <TextBlock x:Name="LicIcon" FontFamily="{StaticResource Icons}" FontSize="28" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <StackPanel Grid.Column="1">
              <Border x:Name="LicBadge" CornerRadius="6" Padding="9,2" HorizontalAlignment="Left"><TextBlock x:Name="LicType" FontSize="11" FontWeight="Bold"/></Border>
              <TextBlock x:Name="LicLeft" FontSize="32" FontWeight="SemiBold" Foreground="White" Margin="0,6,0,0"/>
              <TextBlock x:Name="LicUntil" Style="{StaticResource Small}" Margin="0,2,0,14"/>
              <ProgressBar x:Name="LicBar" Style="{StaticResource Bar}"/>
            </StackPanel>
            <Button x:Name="BtnChangeKey" Grid.Column="2" Content="Change key" Style="{StaticResource Ghost}" VerticalAlignment="Top" Margin="20,0,0,0"/>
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
          <TextBlock Text="BOOSTED GAMES" Style="{StaticResource H2}"/>
          <StackPanel x:Name="BoostList"/>
        </StackPanel>
      </ScrollViewer>
    </Grid>

    <Border Grid.Row="2" Grid.Column="1" BorderBrush="#2E1218" BorderThickness="0,1,0,0">
      <TextBlock x:Name="TxtStatus" Margin="32,0" VerticalAlignment="Center" Foreground="#85858D" FontSize="12" Text="Ready." TextTrimming="CharacterEllipsis"/>
    </Border>
  </Grid>
</Window>
'@

[xml]$xml = $Xaml
$Window = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xml))
$Window.Dispatcher.Add_UnhandledException({
    param($s, $e)
    $e.Handled = $true   # one failing button or timer must not close the app
    try { Set-Status "Something went wrong: $($e.Exception.Message)" $true } catch { }
})
$ui = @{}
foreach ($node in $xml.SelectNodes('//*[@*[local-name()="Name"]]')) {
    $n = ($node.Attributes | Where-Object LocalName -eq 'Name' | Select-Object -First 1).Value
    $el = $Window.FindName($n)
    if ($el) { $ui[$n] = $el }
}

$TagColors = @{ Recommended = '#3A0D14', '#FF7A8C'; Active = '#FF2E4A', '#FFFFFF'; Advanced = '#3A2A12', '#FFB648'; Restart = '#232327', '#D6D6DC'; 'Sign out' = '#232327', '#D6D6DC'; Default = '#1E1E22', '#A0A0A8' }
# drops control characters XML forbids: some installers leave a hidden NUL at the end of their name (Roblox does)
function ConvertTo-XmlText($s) { [Security.SecurityElement]::Escape(("$s" -replace '[\x00-\x08\x0B\x0C\x0E-\x1F\uFFFE\uFFFF]').Trim()) }

function New-Card([string]$Title, [string]$Desc, [string[]]$Tags, $Control) {
    $tagXml = ($Tags | Where-Object { $_ } | ForEach-Object {
        $c = $TagColors[$_]; if (-not $c) { $c = $TagColors.Default }
        "<Border Background='$($c[0])' CornerRadius='6' Padding='7,1' Margin='8,0,0,0' VerticalAlignment='Center'><TextBlock Text='$(ConvertTo-XmlText $_)' FontSize='10.5' FontWeight='SemiBold' Foreground='$($c[1])'/></Border>"
    }) -join ''
    $x = @"
<Border xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml' Background='#120809' CornerRadius='12' Padding='20,15' Margin='0,0,0,10' BorderThickness='1'>
 <Border.Style><Style TargetType='Border'><Setter Property='BorderBrush' Value='#2E1218'/><Style.Triggers><Trigger Property='IsMouseOver' Value='True'><Setter Property='BorderBrush' Value='#FF2E4A'/><Setter Property='Effect'><Setter.Value><DropShadowEffect Color='#FF1F3D' BlurRadius='22' ShadowDepth='0' Opacity='0.7'/></Setter.Value></Setter></Trigger></Style.Triggers></Style></Border.Style>
 <Grid><Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width='Auto'/></Grid.ColumnDefinitions>
  <Border x:Name='Strip' Grid.ColumnSpan='2' Width='3' CornerRadius='2' HorizontalAlignment='Left' Margin='-20,0,0,0' Background='#FF2E4A' Visibility='Hidden'><Border.Effect><DropShadowEffect Color='#FF1F3D' BlurRadius='12' ShadowDepth='0'/></Border.Effect></Border>
  <StackPanel Margin='0,0,20,0' VerticalAlignment='Center'>
   <WrapPanel><TextBlock Text='$(ConvertTo-XmlText $Title)' FontSize='14.5' FontWeight='SemiBold' Foreground='#F2F4F8'/>$tagXml</WrapPanel>
   <TextBlock Text='$(ConvertTo-XmlText $Desc)' TextWrapping='Wrap' Foreground='#9A9AA2' FontSize='12.5' Margin='0,5,0,0'/>
  </StackPanel>
  <ContentControl x:Name='Slot' Grid.Column='1' VerticalAlignment='Center' Focusable='False'/>
 </Grid></Border>
"@
    $card = [Windows.Markup.XamlReader]::Parse($x)
    $card.FindName('Slot').Content = $Control
    $card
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
    foreach ($b in 'BtnOptimize', 'BtnRestore', 'BtnClean', 'BtnScan', 'BtnPing', 'BtnDnsBench') { $ui[$b].IsEnabled = -not $On }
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
$CardBackup = Read-Backup
foreach ($t in $Tweaks) {
    $tags = @($(if ($t.Rec) { 'Recommended' }), $(if ($t.Level -eq 'Advanced') { 'Advanced' }), $t.Restart)
    $entry = @{ T = $t }
    $entry.Sw = New-Switch $entry $false $OnTweakClick
    $undo = New-Object Windows.Controls.Button
    $undo.Style = $Window.FindResource('Ghost'); $undo.Padding = '10,5'; $undo.Margin = '0,0,14,0'; $undo.Tag = $entry
    $undo.ToolTip = 'Undo: put back the setting you had before Hype Tweaks changed it'
    $undo.Content = [Windows.Markup.XamlReader]::Parse("<StackPanel xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Orientation='Horizontal'><TextBlock Text='&#xE7A7;' FontFamily='Segoe Fluent Icons, Segoe MDL2 Assets' FontSize='11' VerticalAlignment='Center' Margin='0,0,6,0'/><TextBlock Text='Undo' FontSize='12'/></StackPanel>")
    $undo.Add_Click($OnUndoClick)
    $entry.Undo = $undo
    $slot = New-Object Windows.Controls.StackPanel; $slot.Orientation = 'Horizontal'
    [void]$slot.Children.Add($undo); [void]$slot.Children.Add($entry.Sw)
    $entry.Card = New-Card $t.Title $t.Desc $tags $slot
    $entry.Strip = $entry.Card.FindName('Strip')
    Update-Card $entry $CardBackup
    [void]$ui["List$($t.Cat)"].Children.Add($entry.Card)
    [void]$Cards.Add($entry)
}

# search: matching cards are moved into the results page, and put back in catalogue order when the box is cleared
function Update-Search([string]$Q) {
    $Q = $Q.Trim()
    $ui.TxtSearchHint.Visibility = if ($ui.TxtSearch.Text) { 'Collapsed' } else { 'Visible' }
    foreach ($cat in 'Perf', 'Display', 'Input', 'Net', 'Pad', 'Priv', 'Win', 'Fan') { $ui["List$cat"].Children.Clear() }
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
    $ui.TxtSearchCount.Text = "$hits tweak(s) match `"$Q`""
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
    $lat = [HT.Native]::SleepLatency(300) | Sort-Object
    $cpu = (1..5 | ForEach-Object { [HT.Native]::CpuScore(300) } | Sort-Object)[2]   # median of 5
    $p = New-Object Net.NetworkInformation.Ping; $pings = @()
    for ($i = 0; $i -lt 20; $i++) { try { $r = $p.Send('1.1.1.1', 1000); if ($r.Status -eq 'Success') { $pings += [int]$r.RoundtripTime } } catch { }; Start-Sleep -Milliseconds 100 }
    $j = 0; for ($i = 1; $i -lt $pings.Count; $i++) { $j += [math]::Abs($pings[$i] - $pings[$i - 1]) }
    [pscustomobject]@{
        Date = (Get-Date).ToString('g')
        LatAvg = [math]::Round(($lat | Measure-Object -Average).Average, 3)
        LatP99 = [math]::Round($lat[[int]($lat.Count * 0.99) - 1], 3)
        Cpu = [math]::Round($cpu, 1)
        Ping = $(if ($pings) { [math]::Round(($pings | Measure-Object -Average).Average, 1) } else { $null })
        Jitter = $(if ($pings.Count -gt 1) { [math]::Round($j / ($pings.Count - 1), 1) } else { $null })
    } | ConvertTo-Json -Compress
}
function Read-Bench { if (Test-Path $BenchFile) { @(Get-Content $BenchFile -Raw | ConvertFrom-Json | ForEach-Object { $_ }) } else { @() } }   # ForEach unrolls: PS 5.1 returns a JSON array as one object
function Format-Bench($Runs) {
    if (-not $Runs) { return 'No results yet. Click "Run benchmark" to record your baseline.' }
    $b = $Runs[0]; $l = $Runs[-1]
    $rows = @(
        @('Wake-up latency (avg)', 'LatAvg', 'ms', $false), @('Wake-up latency (worst 1%)', 'LatP99', 'ms', $false),
        @('CPU score (single core)', 'Cpu', '', $true), @('Ping to 1.1.1.1', 'Ping', 'ms', $false), @('Network jitter', 'Jitter', 'ms', $false))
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
        $out += '{0,-28}{1,14}{2,14}{3,12}' -f $r[0], "$bv $($r[2])", "$lv $($r[2])", $chg
    }
    $out += ''
    $out += "$($Runs.Count) run(s) recorded. Changes under 3% are within normal run-to-run noise."
    $out -join "`r`n"
}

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
        [void][Windows.MessageBox]::Show(($fail -join "`n`n"), $AppName, 'OK', 'Warning')
    } else { Set-Status $msg }
}

# ---------------------------------------------------------------- game profiles: sets of catalogue tweaks (so each keeps its backup and Undo)
$Profiles = [ordered]@{
    Competitive = @{ Title = 'Competitive (lowest latency)'; Tag = 'Shooters, esports'
        Desc = 'Everything for the lowest, steadiest ping and input delay: Ethernet and Wi-Fi power saving, interrupt moderation, flow control and offloads off, Wi-Fi roaming off, NVIDIA max performance + low latency + fast textures, Game Mode and GPU scheduling on.'
        On = 'ethpower', 'ethintmod', 'ethflow', 'ethlso', 'wifiplan', 'wifipsave', 'wifiroam', 'wifiband', 'wifithrough', 'nagle', 'netthrottle', 'dosvc', 'nvpower', 'nvlatency', 'nvtexture', 'gamemode', 'gamedvr', 'hags' }
    Balanced = @{ Title = 'Balanced'; Tag = 'Most games'
        Desc = 'The safe wins with no downsides: network power saving off, 5 GHz Wi-Fi, no update uploads, NVIDIA max performance + low latency, Game Mode on. Big downloads stay full speed.'
        On = 'ethpower', 'wifiplan', 'wifipsave', 'wifiband', 'netthrottle', 'dosvc', 'nvpower', 'nvlatency', 'gamemode', 'gamedvr' }
    Streaming = @{ Title = 'Streaming & downloads'; Tag = 'OBS, Discord, big downloads'
        Desc = 'Steady connection with full upload and download speed: power saving off but offloads and interrupt moderation kept on (they help throughput), NVIDIA max performance, Game DVR left alone so recording works.'
        On = 'ethpower', 'wifiplan', 'wifipsave', 'wifiband', 'dosvc', 'nvpower', 'gamemode' }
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
    if ([Windows.MessageBox]::Show($q, $AppName, 'YesNo', 'Question') -ne 'Yes') { return }
    $fail = @(); foreach ($t in $off) { try { Undo-Tweak $t } catch { $fail += "$($t.Title): $($_.Exception.Message)" } }
    Invoke-TweakSet $set
    if ($fail) { [void][Windows.MessageBox]::Show(($fail -join "`n`n"), $AppName, 'OK', 'Warning') }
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
        $card = New-Card $p.Title $p.Desc $tags $btn
        if ($k -eq $cur) { $card.FindName('Strip').Visibility = 'Visible' }
        [void]$ui.ProfileList.Children.Add($card)
    }
}

# ---------------------------------------------------------------- dashboard
function Add-InfoRow($Panel, $Label, $Value, [int]$LabelWidth = 92) {
    $x = "<Grid xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Margin='0,0,0,7'><Grid.ColumnDefinitions><ColumnDefinition Width='$LabelWidth'/><ColumnDefinition/></Grid.ColumnDefinitions>" +
         "<TextBlock Text='$(ConvertTo-XmlText $Label)' Foreground='#77777F' FontSize='12.5'/><TextBlock Grid.Column='1' Text='$(ConvertTo-XmlText $Value)' TextWrapping='Wrap' FontSize='12.5'/></Grid>"
    [void]$Panel.Children.Add([Windows.Markup.XamlReader]::Parse($x))
}
function Add-HealthRow([bool]$Ok, $Title, $Detail, $Panel = $ui.HealthList) {
    $icon = if ($Ok) { '&#xE73E;' } else { '&#xE7BA;' }; $col = if ($Ok) { '#3DDC97' } else { '#FFB648' }
    $x = "<Grid xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Margin='0,6,0,0'><Grid.ColumnDefinitions><ColumnDefinition Width='26'/><ColumnDefinition/></Grid.ColumnDefinitions>" +
         "<TextBlock Text='$icon' FontFamily='Segoe Fluent Icons, Segoe MDL2 Assets' Foreground='$col' FontSize='13' Margin='0,2,0,0'/>" +
         "<StackPanel Grid.Column='1'><TextBlock Text='$(ConvertTo-XmlText $Title)' FontSize='12.5' FontWeight='SemiBold'/><TextBlock Text='$(ConvertTo-XmlText $Detail)' Foreground='#9A9AA2' FontSize='12' TextWrapping='Wrap'/></StackPanel></Grid>"
    [void]$Panel.Children.Add([Windows.Markup.XamlReader]::Parse($x))
}
$CompInfo = New-Object Microsoft.VisualBasic.Devices.ComputerInfo
function Show-SystemInfo {
    $os  = Get-CimInstance Win32_OperatingSystem
    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    $gpu = (Get-CimInstance Win32_VideoController | Where-Object { $_.Name -notmatch 'Virtual|Basic Display|Remote|Parsec|Mirage|Citrix' } | ForEach-Object Name) -join ', '
    $up  = (Get-Date) - $os.LastBootUpTime
    $ui.TxtCpuName.Text = $cpu.Name.Trim()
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
}

$CpuCounter = $null
foreach ($c in @(@('Processor Information', '% Processor Utility'), @('Processor', '% Processor Time'))) {
    try { $CpuCounter = New-Object Diagnostics.PerformanceCounter($c[0], $c[1], '_Total'); [void]$CpuCounter.NextValue(); break } catch { $CpuCounter = $null }
}
# ---------------------------------------------------------------- monitor tiles (2-minute graphs)
$Deg = "$([char]0xB0)C"
$GpuName = (Get-CimInstance Win32_VideoController | Where-Object { $_.Name -notmatch 'Virtual|Basic Display|Remote|Parsec|Mirage|Citrix' } | Sort-Object AdapterRAM -Descending | Select-Object -First 1).Name
$VramTotal = (Get-ItemProperty 'HKLM:\SYSTEM\ControlSet001\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\0*' -Name 'HardwareInformation.qwMemorySize' -ErrorAction SilentlyContinue |
              ForEach-Object { [double]$_.'HardwareInformation.qwMemorySize' } | Measure-Object -Maximum).Maximum
$Mon = [ordered]@{}
function New-MonTile($Key, $Label) {
    $x = @"
<Border xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml' Background='#120809' CornerRadius='12' Padding='18,14,18,12' Margin='0,0,10,10' BorderBrush='#2E1218' BorderThickness='1'>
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
    $b = [Windows.Markup.XamlReader]::Parse($x)
    $Mon[$Key] = @{ Val = $b.FindName('Val'); Sub = $b.FindName('Sub'); Line = $b.FindName('Line'); Area = $b.FindName('Area'); Chart = $b.FindName('Chart')
                    Hist = New-Object System.Collections.Generic.List[double] }
    [void]$ui.MonGrid.Children.Add($b)
}
New-MonTile 'Cpu' 'CPU USAGE'; New-MonTile 'Gpu' 'GPU USAGE'; New-MonTile 'Ram' 'MEMORY'
New-MonTile 'CpuTemp' 'CPU TEMPERATURE'; New-MonTile 'GpuTemp' 'GPU TEMPERATURE'; New-MonTile 'Vram' 'VIDEO MEMORY'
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
    $ui.TxtFanGpu.Text = if ($null -ne $Sensors.GpuFan) { "$($Sensors.GpuFan)%$(if ($Sensors.GpuFan -eq 0) { '  (fans stop when the GPU is cool)' })" } else { 'n/a (shown for NVIDIA GPUs)' }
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
        $ui.TxtSafety.Text = "Safety: restore point created $($Out.Substring(3))"; $ui.TxtSafety.Foreground = '#E2C5C9'
    } elseif ($Out -like 'RECENT|*') {
        $ui.TxtSafety.Text = "Safety: restore point from $($Out.Substring(7)) is ready"; $ui.TxtSafety.Foreground = '#E2C5C9'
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
    if ($License.Expires -lt [DateTime]::UtcNow) {   # key ran out while the app was open
        $LiveTimer.Stop()
        if (Request-License "Your $($License.Type.ToLower()) key has expired. Enter a new key to keep using $AppName.") { $LiveTimer.Start() } else { $Window.Close() }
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

        if ($script:PingTask -and $script:PingTask.IsCompleted) {
            if (-not $script:PingTask.IsFaulted -and $script:PingTask.Result.Status -eq 'Success') {
                $ms = [int]$script:PingTask.Result.RoundtripTime
                $PingHist.Add($ms); if ($PingHist.Count -gt 20) { $PingHist.RemoveAt(0) }
                $j = 0; for ($i = 1; $i -lt $PingHist.Count; $i++) { $j += [math]::Abs($PingHist[$i] - $PingHist[$i - 1]) }
                if ($PingHist.Count -gt 1) { $j /= ($PingHist.Count - 1) }
                $ui.TxtPing.Text = "$ms ms"; $ui.BarPing.Value = [math]::Min(150, $ms)
                $ui.TxtPingSub.Text = 'jitter {0:N1} ms  |  avg {1:N0} ms' -f $j, ($PingHist | Measure-Object -Average).Average
            } else { $ui.TxtPing.Text = 'Timeout'; $ui.TxtPingSub.Text = 'No reply - check your connection' }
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
function Remove-Bloat($Items) {
    $fail = @()
    $Window.Cursor = [Windows.Input.Cursors]::Wait
    foreach ($i in $Items) { try { Remove-AppxPackage -Package $i.Full -ErrorAction Stop } catch { $fail += $i.Friendly } }
    $Window.Cursor = $null
    if ($fail) { Set-Status "Could not remove: $($fail -join ', ')" $true } else { Set-Status "Removed $(@($Items).Count) app(s)." }
    Show-Debloat
}
function Show-Debloat {
    $ui.DebloatList.Children.Clear()
    $script:BloatFound = @(Get-BloatInstalled)
    $ui.BtnDebloatAll.IsEnabled = [bool]$script:BloatFound
    if (-not $script:BloatFound) { [void]$ui.DebloatList.Children.Add((New-Card 'All clean' 'None of the known bloat apps are installed.' @() $null)); return }
    foreach ($a in $script:BloatFound) {
        $btn = New-Object Windows.Controls.Button
        $btn.Content = 'Uninstall'; $btn.Style = $Window.FindResource('Danger'); $btn.Margin = 0; $btn.Tag = $a
        $btn.Add_Click({
            if ([Windows.MessageBox]::Show("Uninstall $($this.Tag.Friendly)?", $AppName, 'YesNo', 'Question') -eq 'Yes') { Remove-Bloat @($this.Tag) }
        })
        [void]$ui.DebloatList.Children.Add((New-Card $a.Friendly $a.Name @() $btn))
    }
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
function Show-Display {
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
    $PadChips[$n] = [Windows.Markup.XamlReader]::Parse("<Border xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' CornerRadius='7' Padding='9,4' Margin='0,0,6,6' Background='#18181B' BorderBrush='#2E2E33' BorderThickness='1'><TextBlock Text='$n' FontSize='11.5' FontWeight='SemiBold' Foreground='#8A8A92'/></Border>")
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
    foreach ($n in $PadBits.Keys) {
        $on = [bool]($p.Buttons -band $PadBits[$n])
        if ($PadChips[$n].Tag -ne $on) { $PadChips[$n].Tag = $on; $PadChips[$n].Background = if ($on) { '#FF2E4A' } else { '#18181B' }; $PadChips[$n].Child.Foreground = if ($on) { 'White' } else { '#8A8A92' } }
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
    if ($PadIdx -lt 0) { $ui.TxtPadBattery.Text = 'Battery: no controller connected.'; return }
    $b = [HT.Native]::PadBattery($PadIdx)
    $ui.TxtPadBattery.Text = switch ($b[0]) {
        1 { 'Battery: wired, no battery needed.' }
        { $_ -in 2, 3 } { "Battery: $(@('empty - charge now', 'low', 'medium', 'full')[$b[1]]) ($(if ($b[0] -eq 2) { 'AA batteries' } else { 'rechargeable' }))" }
        default { 'Battery: unknown (this controller does not report it).' }
    }
}
$ui.BtnJoyCpl.Add_Click({ Start-Process 'joy.cpl' })
$ui.BtnBtSettings.Add_Click({ Start-Process 'ms-settings:bluetooth' })
$ui.BtnSteamInput.Add_Click({ Start-Process 'https://ryochan7.github.io/ds4windows-site/' })
$ui.BtnPoll.Add_Click({
    if ($PadIdx -lt 0) { Set-Status 'No controller connected.' $true; return }
    $ui.BtnPoll.IsEnabled = $false; $ui.TxtPoll.Text = 'Measuring... keep moving both sticks in circles.'
    Invoke-Bg { param($i) [HT.Native]::PollRate($i, 3000) } $PadIdx { param($out)
        $ui.BtnPoll.IsEnabled = $true
        $ui.TxtPoll.Text = if ([int]"0$out" -gt 0) { "Polling rate: about $out Hz while moving (input reports per second your games see)." } else { 'No movement seen. Move both sticks in circles while it measures.' }
    }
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
                               SizeMB = $(if ($_.EstimatedSize -as [int]) { [math]::Round(($_.EstimatedSize -as [int]) / 1024) }) } }
}
function Update-AppList {
    $ui.AppList.Children.Clear()
    foreach ($a in @(Get-InstalledApps)) {
        $btn = New-Object Windows.Controls.Button; $btn.Content = 'Uninstall'; $btn.Style = $Window.FindResource('Danger'); $btn.Margin = 0; $btn.Tag = $a
        $btn.Add_Click({ Uninstall-App $this.Tag })
        $desc = @($a.Publisher, $(if ($a.Version) { "v$($a.Version)" }), $(if ($a.SizeMB) { "$($a.SizeMB) MB" }) | Where-Object { $_ }) -join "   $([char]0xB7)   "
        $card = New-Card $a.Name $desc @() $btn; $card.Tag = $a.Name
        [void]$ui.AppList.Children.Add($card)
    }
    $ui.TxtAppsHead.Text = "INSTALLED PROGRAMS ($($ui.AppList.Children.Count))"
    Update-AppFilter
}
function Update-AppFilter {
    $q = $ui.TxtAppSearch.Text.Trim(); $ui.TxtAppSearchHint.Visibility = if ($q) { 'Collapsed' } else { 'Visible' }
    foreach ($c in $ui.AppList.Children) { $c.Visibility = if (-not $q -or $c.Tag -like "*$q*") { 'Visible' } else { 'Collapsed' } }
}
function Uninstall-App($a) {
    if ([Windows.MessageBox]::Show("Uninstall $($a.Name)?`n`nIts own uninstaller opens next. Uninstalling cannot be undone from $AppName.", $AppName, 'YesNo', 'Question') -ne 'Yes') { return }
    Set-Status "Uninstalling $($a.Name): finish in its own window."
    Invoke-Bg { param($c) (Start-Process cmd.exe -ArgumentList "/c ""$c""" -WindowStyle Hidden -PassThru -Wait).ExitCode } ($a.Uninstall -replace '(?i)(msiexec(\.exe)?"?\s+)/I', '$1/X') {
        param($out) Update-AppList; Set-Status "Uninstaller closed (code $out). The list is refreshed." }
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
        Update-AppList; Start-AppUpdateCheck
    }
}
function Show-Apps { if (-not $script:AppsLoaded) { $script:AppsLoaded = $true; Update-AppList; Start-AppUpdateCheck } }
$ui.BtnAppsCheck.Add_Click({ Start-AppUpdateCheck })
$ui.BtnUpdateAll.Add_Click({
    if ([Windows.MessageBox]::Show("Update all $($AppUpdates.Count) apps now? Close them first; some installers open their own window.", $AppName, 'YesNo', 'Question') -eq 'Yes') { Start-AppUpgrade 'upgrade --all' 'all apps' }
})
$ui.TxtAppSearch.Add_TextChanged({ Update-AppFilter })

# ---------------------------------------------------------------- tool downloads (links only: the browser opens the official page)
$ToolLinks = @(
    ,@('HWiNFO64', 'Every temperature, clock, voltage and fan sensor in your PC. The best way to spot thermal throttling.', 'https://www.hwinfo.com/download/')
    ,@('CPU-Z', 'Shows your exact CPU, motherboard and RAM, including whether XMP / EXPO memory speed is on.', 'https://www.cpuid.com/softwares/cpu-z.html')
    ,@('GPU-Z', 'Graphics card details, clocks and sensors. Confirms PCIe link speed and Resizable BAR.', 'https://www.techpowerup.com/gpuz/')
    ,@('OCCT', 'Stability and stress tests for CPU, GPU, RAM and power supply. Use it after overclocking or to hunt crashes.', 'https://www.ocbase.com/download')
    ,@('MSI Afterburner', 'GPU overclocking, fan curves and the in-game FPS / frame-time overlay. Works with any brand of GPU.', 'https://www.msi.com/Landing/afterburner/graphics-cards')
    ,@('CrystalDiskInfo', 'Health (S.M.A.R.T.) and temperature of your SSDs and hard drives. Warns you before a drive fails.', 'https://crystalmark.info/en/software/crystaldiskinfo/')
    ,@('DDU', 'Display Driver Uninstaller: completely removes GPU drivers before a clean reinstall. Fixes most driver problems. Run it in Safe Mode.', 'https://www.wagnardsoft.com/display-driver-uninstaller-DDU-')
    ,@('Autoruns', 'Microsoft Sysinternals tool showing everything that starts with Windows, far beyond Task Manager.', 'https://learn.microsoft.com/en-us/sysinternals/downloads/autoruns')
)
foreach ($t in $ToolLinks) {
    $btn = New-Object Windows.Controls.Button; $btn.Content = 'Open download page'; $btn.Style = $Window.FindResource('Ghost'); $btn.Margin = 0; $btn.Tag = $t[2]; $btn.ToolTip = $t[2]
    $btn.Add_Click({ Start-Process explorer.exe $this.Tag })   # via Explorer so the browser opens as you, not as administrator
    $card = New-Card $t[0] $t[1] @() $btn; $card.Margin = New-Object Windows.Thickness 5, 0, 5, 10
    [void]$ui.ToolGrid.Children.Add($card)
}

# ---------------------------------------------------------------- license window + settings page
# Separate window, shown before the app opens; borrows the app's styles, hence DynamicResource.
$KeyXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Hype Tweaks" Width="580" SizeToContent="Height" WindowStartupLocation="CenterScreen" WindowStyle="None" AllowsTransparency="True"
        Background="Transparent" ResizeMode="NoResize" FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="13.5" Foreground="#E8EAF0" UseLayoutRounding="True">
 <Border x:Name="Frame" Margin="28" CornerRadius="20" BorderBrush="#4A1018" BorderThickness="1" Padding="32,26,32,28">
  <Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="1,1"><GradientStop Color="#3A0710" Offset="0"/><GradientStop Color="#140809" Offset="0.5"/><GradientStop Color="#0B0B0C" Offset="1"/></LinearGradientBrush></Border.Background>
  <Border.Effect><DropShadowEffect Color="#FF1F3D" BlurRadius="36" ShadowDepth="0" Opacity="0.35"/></Border.Effect>
  <StackPanel>
   <StackPanel Orientation="Horizontal">
    <Border Width="28" Height="28" CornerRadius="8" Background="{DynamicResource AccentBrush}">
     <TextBlock Text="&#xE945;" FontFamily="{DynamicResource Icons}" Foreground="White" FontSize="14" HorizontalAlignment="Center" VerticalAlignment="Center"/>
    </Border>
    <TextBlock FontSize="17" FontWeight="Black" Margin="10,0,0,0" VerticalAlignment="Center"><Run Text="HYPE"/><Run Text=" TWEAKS" Foreground="#FF2E4A"/><TextBlock.Effect><DropShadowEffect Color="#FF1F3D" BlurRadius="14" ShadowDepth="0" Opacity="0.8"/></TextBlock.Effect></TextBlock>
   </StackPanel>
   <TextBlock Text="Activate" FontSize="28" FontWeight="SemiBold" Foreground="White" Margin="0,26,0,0"/>
   <TextBlock x:Name="TxtNote" FontSize="13.5" Foreground="#9A9AA2" TextWrapping="Wrap" Margin="0,4,0,0"/>
   <Grid Margin="0,20,0,0">
    <TextBox x:Name="TxtKey" Height="46" Padding="20,0,6,0" FontFamily="Cascadia Mono, Consolas" FontSize="12.5"/>
    <TextBlock Text="&#xE8D7;" FontFamily="{DynamicResource Icons}" Foreground="#77777F" FontSize="15" Margin="15,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
    <TextBlock x:Name="TxtKeyHint" Text="HT-XXXXXXXXXXXXXXXX..." FontFamily="Cascadia Mono, Consolas" FontSize="12.5" Foreground="#4A4A52" Margin="42,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
   </Grid>
   <UniformGrid Columns="4" Margin="-5,16,-5,0">{TIERS}</UniformGrid>
   <Border CornerRadius="10" Padding="14,11" Margin="0,16,0,0" Background="#0E0E10" BorderBrush="#1F1F23" BorderThickness="1">
    <DockPanel><TextBlock x:Name="StateIcon" FontFamily="{DynamicResource Icons}" FontSize="14" VerticalAlignment="Center" Margin="0,0,10,0"/>
     <TextBlock x:Name="TxtState" VerticalAlignment="Center" TextWrapping="Wrap"/></DockPanel>
   </Border>
   <Grid Margin="0,22,0,0">
    <Button x:Name="BtnCancel" Content="{CANCEL}" Style="{DynamicResource Ghost}" IsCancel="True" HorizontalAlignment="Left" Margin="0"/>
    <Button x:Name="BtnActivate" Content="Activate" Style="{DynamicResource Btn}" IsDefault="True" HorizontalAlignment="Right" Padding="30,10" Margin="0"/>
   </Grid>
  </StackPanel>
 </Border>
</Window>
'@
function New-KeyWindow([string]$Note, [string]$CancelText) {
    $tiles = ($Tiers.Keys | ForEach-Object { $t = $Tiers[$_]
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
    $KeyUi.BtnActivate.Add_Click({ $KeyWin.DialogResult = $true })
    $KeyUi.Frame.Add_MouseLeftButtonDown({ $KeyWin.DragMove() })
    $KeyWin.Add_ContentRendered({ [void]$KeyUi.TxtKey.Focus() })
    Update-KeyWindow
    $KeyWin
}
# Live feedback while typing: lights up the key's type, says whether it works, and only then enables Activate.
function Update-KeyWindow {
    $txt = $KeyUi.TxtKey.Text; $l = Test-LicenseKey $txt
    $KeyUi.TxtKeyHint.Visibility = if ($txt) { 'Collapsed' } else { 'Visible' }
    foreach ($t in $Tiers.Keys) {
        $tile = $KeyUi["Tier$t"]; $on = $l -and $l.Type -eq $t; $c = $Tiers[$t][0]
        $tile.Opacity     = if ($l -and -not $on) { 0.35 } else { 1 }
        $tile.BorderBrush = if ($on) { $c } else { '#26262A' }
        $tile.Background  = if ($on) { '#2E' + $c.Substring(1) } else { '#121214' }
        $tile.Effect      = if ($on) { New-Object Windows.Media.Effects.DropShadowEffect -Property @{ Color = [Windows.Media.ColorConverter]::ConvertFromString($c); BlurRadius = 26; ShadowDepth = 0; Opacity = 0.75 } }
    }
    $ok = $l -and $l.Expires -gt [DateTime]::UtcNow
    $s = if (-not $txt.Trim()) { 'E946', '#8A8A92', 'Paste the key you received. Keys start with HT-' }
         elseif (-not $l)  { 'E783', '#FF7A8F', 'This key is not valid. Check that you copied all of it.' }
         elseif ($l.Revoked) { 'E711', '#FF7A8F', 'This key has been revoked.' }
         elseif (-not $ok) { 'E916', '#FFB648', "This $($l.Type.ToLower()) key expired on $($l.Expires.ToLocalTime().ToString('f'))." }
         elseif ($l.Type -eq 'Lifetime') { 'E73E', $Tiers.Lifetime[0], 'Lifetime key. It never expires.' }
         else { 'E73E', $Tiers[$l.Type][0], "$($l.Type) key: $(Format-TimeLeft ($l.Expires - [DateTime]::UtcNow)) left." }
    $KeyUi.StateIcon.Text = [char][Convert]::ToInt32($s[0], 16); $KeyUi.StateIcon.Foreground = $s[1]; $KeyUi.TxtState.Text = $s[2]
    $KeyUi.BtnActivate.IsEnabled = [bool]$ok
}
# Shows the key window; on Activate saves the key and makes it the current license. Returns $false if the user backed out.
function Request-License([string]$Note, [string]$CancelText = 'Quit') {
    $w = New-KeyWindow $Note $CancelText
    if ($Window.IsVisible) { $w.Owner = $Window; $w.WindowStartupLocation = 'CenterOwner' }
    if (-not $w.ShowDialog()) { return $false }
    $key = $KeyUi.TxtKey.Text -replace '\s'
    New-Item $DataDir -ItemType Directory -Force | Out-Null; Set-Content $LicenseFile $key
    $script:License = Test-LicenseKey $key
    Show-License
    $true
}
function Show-License {
    $t = $Tiers[$License.Type]; $c = $t[0]
    $ui.LicIcon.Text = [char][Convert]::ToInt32($t[1], 16); $ui.LicIcon.Foreground = $c
    $ui.LicIconBox.Background = '#26' + $c.Substring(1); $ui.LicBadge.Background = '#26' + $c.Substring(1)
    $ui.LicType.Text = "$($License.Type.ToUpper()) KEY"; $ui.LicType.Foreground = $c; $ui.LicBar.Foreground = $c
    if ($License.Type -eq 'Lifetime') { $ui.LicLeft.Text = 'Never expires'; $ui.LicUntil.Text = 'Lifetime license.'; $ui.LicBar.Value = 100; return }
    $left = $License.Expires - [DateTime]::UtcNow; if ($left -lt [TimeSpan]::Zero) { $left = [TimeSpan]::Zero }
    $ui.LicLeft.Text  = "$(Format-TimeLeft $left) left"
    $ui.LicUntil.Text = if (@($Policy.events)[-1].kind -eq 'pause') { 'Time is paused: your key is not counting down right now.' } else { "Expires $($License.Expires.ToLocalTime().ToString('f'))" }
    $ui.LicBar.Value  = [math]::Min(100, 100 * $left.TotalSeconds / $t[3].TotalSeconds)
}

# ---------------------------------------------------------------- task manager
$Tasks = New-Object HT.TaskList
$ui.TaskList.ItemsSource = $Tasks.View
$TaskTimer = New-Object Windows.Threading.DispatcherTimer; $TaskTimer.Interval = [TimeSpan]::FromSeconds(2)
$TaskTimer.Add_Tick({
    if (-not $ui.PageTasks.IsVisible) { $this.Stop(); return }   # only refreshes while the page is open
    $Tasks.Refresh()
    $ui.TxtTaskSub.Text = "$($Tasks.Rows.Count) processes running, updated every 2 seconds. End what you don't need before gaming."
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
$ui.TaskList.AddHandler([Windows.Controls.Primitives.ButtonBase]::ClickEvent, [Windows.RoutedEventHandler]{
    param($s, $e)
    $b = $e.OriginalSource; if ($b -isnot [Windows.Controls.Button]) { return }
    $one = $b.Tag -is [HT.ProcRow]
    $name = if ($one) { $b.Tag.Name } else { "$($b.Tag)" }
    if ($CriticalProcs -contains $name) { Set-Status "$name is a core part of Windows. Ending it would crash or restart your PC, so Hype Tweaks will not." $true; return }
    $ids = @(if ($one) { $b.Tag.Id } else { Get-Process -Name $name -ErrorAction SilentlyContinue | ForEach-Object Id }) | Where-Object { $_ -ne $PID }
    if (-not $ids) { Set-Status $(if ($one -and $b.Tag.Id -eq $PID) { 'That is Hype Tweaks itself. Close it with the X instead.' } else { "$name has already closed." }); $Tasks.Refresh(); return }
    $q = if ($one) { "End $name (PID $($ids[0]))?" } else { "End all $($ids.Count) processes named ${name}?" }
    if ([Windows.MessageBox]::Show("$q`n`nAnything unsaved in it is lost.", $AppName, 'YesNo', 'Warning') -ne 'Yes') { return }
    $fail = 0; foreach ($id in $ids) { try { Stop-Process -Id $id -Force -ErrorAction Stop } catch { $fail++ } }
    Start-Sleep -Milliseconds 300; $Tasks.Refresh()
    if ($fail) { Set-Status "Ended $($ids.Count - $fail) of $($ids.Count). Windows protects the rest (often antivirus or anti-cheat)." $true }
    else { Set-Status "Ended $name$(if (-not $one) { " ($($ids.Count) processes)" })." }
})

# ---------------------------------------------------------------- color & quality
$ColorFile = Join-Path $DataDir 'color.json'
$ColorDefault = @{ Vib = 50; Bright = 0; Contrast = 0; Gamma = 100; Temp = 0 }
$ColorPresets = [ordered]@{
    'Default'      = $ColorDefault
    'Vivid'        = @{ Vib = 75; Bright = 0; Contrast = 6; Gamma = 100; Temp = 0 }
    'Competitive'  = @{ Vib = 70; Bright = 4; Contrast = 4; Gamma = 125; Temp = 5 }
    'Cinematic'    = @{ Vib = 58; Bright = -2; Contrast = 10; Gamma = 92; Temp = -8 }
    'Night (warm)' = @{ Vib = 50; Bright = -4; Contrast = 0; Gamma = 100; Temp = -40 }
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
# the Keep / Revert bar: one pending change at a time; nothing confirmed in 15 s goes back by itself
$KeepTimer = New-Object Windows.Threading.DispatcherTimer; $KeepTimer.Interval = [TimeSpan]::FromSeconds(1)
function Update-KeepBar { $ui.TxtKeep.Text = "Keep this $(if ($script:Keep.Kind -eq 'mode') { 'resolution' } else { 'color setting' })? Going back in $($script:KeepLeft) s." }
function Start-Keep([string]$Kind, [scriptblock]$Revert, [scriptblock]$Save) {
    if ($script:Keep -and $script:Keep.Kind -ne $Kind) { & $script:Keep.Save; $script:Keep = $null }   # a different change still waiting is kept
    if (-not $script:Keep) { $script:Keep = @{ Kind = $Kind; Revert = $Revert; Save = $Save } }
    $script:KeepLeft = 15; Update-KeepBar; $ui.KeepBar.Visibility = 'Visible'; $KeepTimer.Start()
}
function Stop-Keep([bool]$Keep) {
    if (-not $script:Keep) { return }
    $k = $script:Keep; $script:Keep = $null; $KeepTimer.Stop(); $ui.KeepBar.Visibility = 'Collapsed'
    if ($Keep) { & $k.Save; Set-Status 'Kept.' } else { & $k.Revert; Set-Status 'Changed back.' }
}
$KeepTimer.Add_Tick({ $script:KeepLeft--; if ($script:KeepLeft -le 0) { Stop-Keep $false } else { Update-KeepBar } })
$ui.BtnKeep.Add_Click({ Stop-Keep $true })
$ui.BtnRevert.Add_Click({ Stop-Keep $false })
$ColorRevert = { Set-ColorUi $script:ColorKept; Set-ScreenColor $script:ColorKept }
$ColorSave = {
    $script:ColorKept = Get-ColorUi
    New-Item $DataDir -ItemType Directory -Force | Out-Null
    if (Test-ColorDefault $script:ColorKept) { Remove-Item $ColorFile -ErrorAction SilentlyContinue } else { $script:ColorKept | ConvertTo-Json | Set-Content $ColorFile }
}
foreach ($n in $ColorSliders.Values) {
    $ui[$n].Add_ValueChanged({ if ($script:ColorLoading) { return }; Update-ColorLabels; Set-ScreenColor (Get-ColorUi); Start-Keep 'color' $ColorRevert $ColorSave })
}
foreach ($k in $ColorPresets.Keys) {
    $b = New-Object Windows.Controls.Button; $b.Style = $Window.FindResource('Ghost'); $b.Content = $k; $b.Tag = $k; $b.Margin = '0,0,8,8'
    $b.Add_Click({ $c = $ColorPresets[$this.Tag]; Set-ColorUi $c; Set-ScreenColor $c; Start-Keep 'color' $ColorRevert $ColorSave; Set-Status "Previewing $($this.Tag). Click Keep to keep it." })
    [void]$ui.PresetPanel.Children.Add($b)
}
function Show-Color {
    if (-not $script:Keep) { Set-ColorUi $script:ColorKept }
    $ui.SlVib.IsEnabled = $NvOk
    $ui.TxtColorNote.Text = if ($NvOk) { 'Vibrance uses your NVIDIA driver (same as NVIDIA Control Panel). The other sliders work on any GPU. Settings you keep come back each time Hype Tweaks starts.' }
        else { 'Digital vibrance needs an NVIDIA GPU (AMD: use Saturation in AMD Software). The other sliders work on any GPU. Settings you keep come back each time Hype Tweaks starts.' }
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
$ui.BtnFanControl.Add_Click({ Start-Process 'https://getfancontrol.com/' })
$ui.BtnAfterburner.Add_Click({ Start-Process 'https://www.msi.com/Landing/afterburner/graphics-cards' })

# ---------------------------------------------------------------- events
$ui.BtnChangeKey.Add_Click({ [void](Request-License 'Enter a new key. If you cancel, your current key stays active.' 'Cancel') })
$Pages = @{ NavDash = 'PageDash'; NavPerf = 'PagePerf'; NavInput = 'PageInput'; NavNet = 'PageNet'; NavPriv = 'PagePriv'; NavWin = 'PageWin'
            NavClean = 'PageClean'; NavStart = 'PageStart'; NavBoost = 'PageBoost'; NavDebloat = 'PageDebloat'; NavBench = 'PageBench'; NavMon = 'PageMon'; NavSettings = 'PageSettings'
            NavDisplay = 'PageDisplay'; NavPad = 'PagePad'; NavApps = 'PageApps'; NavTools = 'PageTools'; NavFixer = 'PageFixer'
            NavProfiles = 'PageProfiles'; NavColor = 'PageColor'; NavTasks = 'PageTasks' }
foreach ($n in $Pages.Keys) {
    $ui[$n].Add_Checked({
        if ($ui.TxtSearch.Text) { $ui.TxtSearch.Text = '' }   # leaving search puts the cards back
        foreach ($p in @($Pages.Values) + 'PageSys') { $ui[$p].Visibility = 'Collapsed' }
        $page = $ui[$Pages[$this.Name]]
        $page.Visibility = 'Visible'
        $page.BeginAnimation([Windows.UIElement]::OpacityProperty, (New-Object Windows.Media.Animation.DoubleAnimation(0.0, 1.0, (New-Object Windows.Duration([TimeSpan]::FromMilliseconds(200))))))
        switch ($this.Name) {
            'NavStart' { Show-Startup } 'NavBoost' { Show-Boost } 'NavNet' { Show-Dns } 'NavDebloat' { Show-Debloat }
            'NavClean' { Show-AutoClean } 'NavBench' { $ui.TxtBenchOut.Text = Format-Bench (Read-Bench) } 'NavSettings' { Show-License } 'NavDisplay' { Show-Display } 'NavPad' { $PadTimer.Start() } 'NavApps' { Show-Apps } 'NavInput' { Show-Timer }
            'NavProfiles' { Show-Profiles } 'NavColor' { Show-Color } 'NavTasks' { $Tasks.Refresh(); $TaskTimer.Start() }
            'NavMon' { if (-not $script:UpdChecked) { $script:UpdChecked = $true; Start-UpdateCheck } }
        }
    })
}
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
    $border = 0x004A2EFF; [void][HT.Native]::DwmSetWindowAttribute($h, 34, [ref]$border, 4)
})
$ui.BtnMin.Add_Click({ $Window.WindowState = 'Minimized' })
$ui.BtnClose.Add_Click({ $Window.Close() })
$Window.Add_StateChanged({ $ui.Root.Margin = New-Object Windows.Thickness($(if ($Window.WindowState -eq 'Maximized') { 7 } else { 0 })) })

foreach ($b in 'BtnRecPerf', 'BtnRecDisplay', 'BtnRecInput', 'BtnRecNet', 'BtnRecPad', 'BtnRecPriv', 'BtnRecWin') {
    $ui[$b].Add_Click({ $cat = $this.Tag; Invoke-TweakSet @($Tweaks | Where-Object { $_.Cat -eq $cat -and $_.Rec }) })
}

$ui.BtnOptimize.Add_Click({
    $n = @($Tweaks | Where-Object { $_.Rec -and -not (Test-Tweak $_) }).Count
    if ($n -eq 0) { Set-Status 'All recommended optimizations are already active.'; return }
    if ($script:RestoreRunning) { Set-Status 'A safety restore point is still being created. Try again in a moment.'; return }
    $fresh = $script:LastRestore -and ((Get-Date) - $script:LastRestore).TotalMinutes -lt 60
    $q = $(if ($fresh) { "A restore point was created $([int]((Get-Date) - $script:LastRestore).TotalMinutes) minute(s) ago." } else { 'Hype Tweaks will create a System Restore point first.' }) +
         " Then $n recommended optimizations will be applied.`n`nEvery change is backed up and has its own Undo button.`n`nContinue?"
    if ([Windows.MessageBox]::Show($q, $AppName, 'YesNo', 'Question') -ne 'Yes') { return }
    if ($fresh) { Invoke-TweakSet @($Tweaks | Where-Object { $_.Rec }); return }
    Set-Busy $true 'Creating restore point (this can take a minute)...'
    Invoke-Bg $RestoreWork $null {
        param($out)
        Set-Busy $false; Show-RestoreResult $out
        if ($out -notlike 'OK*') {
            $q = "Could not create a restore point:`n$out`n`nApply the optimizations anyway? (Hype Tweaks still keeps its own backup of every change.)"
            if ([Windows.MessageBox]::Show($q, $AppName, 'YesNo', 'Warning') -ne 'Yes') { Set-Status 'Cancelled.'; return }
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
    if ([Windows.MessageBox]::Show("Restore the original settings for $($set.Count) optimization(s)?", $AppName, 'YesNo', 'Question') -ne 'Yes') { return }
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
$ui.BtnSpeed.Add_Click({
    $ui.BtnSpeed.IsEnabled = $false; foreach ($n in 'TxtSpdDown', 'TxtSpdUp', 'TxtSpdPing') { $ui[$n].Text = '...' }
    Set-Status 'Running speed test (about 20-40 s)...'
    Invoke-Bg $SpeedWork $null {
        param($out)
        $ui.BtnSpeed.IsEnabled = $true
        if ($out -notlike '{*') { foreach ($n in 'TxtSpdDown', 'TxtSpdUp', 'TxtSpdPing') { $ui[$n].Text = '--' }; Set-Status "Speed test failed: $out" $true; return }
        $r = $out | ConvertFrom-Json
        $ui.TxtSpdDown.Text = $r.Down; $ui.TxtSpdUp.Text = $r.Up; $ui.TxtSpdPing.Text = $r.Ping; $ui.TxtSpdJit.Text = "ms  (jitter $($r.Jitter) ms)"
        Set-Status "Speed test: $($r.Down) Mbps down, $($r.Up) Mbps up, $($r.Ping) ms ping."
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
$ui.BtnResetNet.Add_Click({
    if ([Windows.MessageBox]::Show("Reset Winsock and TCP/IP to Windows defaults?`n`nThis also clears custom DNS and network tweaks. You must restart afterwards.", $AppName, 'YesNo', 'Warning') -ne 'Yes') { return }
    netsh winsock reset | Out-Null; netsh int ip reset | Out-Null; ipconfig /flushdns | Out-Null
    Set-Status 'Network stack reset. Restart your PC to finish.'
})

function Get-CleanOptions([bool]$DryRun) {
    @{ DryRun = $DryRun; Temp = $ui.ChkTemp.IsChecked; WinTemp = $ui.ChkWinTemp.IsChecked; Update = $ui.ChkUpdate.IsChecked; Shader = $ui.ChkShader.IsChecked
       Thumb = $ui.ChkThumb.IsChecked; Dumps = $ui.ChkDumps.IsChecked; Browser = $ui.ChkBrowser.IsChecked; DelivOpt = $ui.ChkDelivOpt.IsChecked; Recycle = $ui.ChkRecycle.IsChecked }
}
$ui.BtnScan.Add_Click({
    $ui.TxtCleanOut.Text = 'Analyzing...'; Set-Busy $true 'Analyzing disk usage...'
    Invoke-Bg $CleanWork (Get-CleanOptions $true) { param($out) Set-Busy $false 'Analysis finished.'; $ui.TxtCleanOut.Text = $out }
})
$ui.BtnClean.Add_Click({
    if ($ui.ChkRecycle.IsChecked -and [Windows.MessageBox]::Show('This will permanently empty the Recycle Bin. Continue?', $AppName, 'YesNo', 'Warning') -ne 'Yes') { return }
    $ui.TxtCleanOut.Text = 'Cleaning...'; Set-Busy $true 'Cleaning...'
    Invoke-Bg $CleanWork (Get-CleanOptions $false) { param($out) Set-Busy $false 'Cleaning finished.'; $ui.TxtCleanOut.Text = $out }
})

$ui.BtnStartRefresh.Add_Click({ Show-Startup; Set-Status 'Startup list refreshed.' })
$ui.BtnBrowse.Add_Click({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = 'Programs (*.exe)|*.exe'; $dlg.Title = 'Pick the game executable'
    if ($dlg.ShowDialog()) { $ui.TxtExe.Text = [IO.Path]::GetFileName($dlg.FileName) }
})
$ui.BtnDebloatAll.Add_Click({
    $names = ($script:BloatFound | ForEach-Object Friendly) -join ', '
    if ([Windows.MessageBox]::Show("Uninstall these $($script:BloatFound.Count) apps?`n`n$names", $AppName, 'YesNo', 'Warning') -eq 'Yes') { Remove-Bloat $script:BloatFound }
})
$ui.TxtSearch.Add_TextChanged({ Update-Search $ui.TxtSearch.Text })
$ui.TxtSearch.Add_KeyDown({ if ($_.Key -eq 'Escape') { $ui.TxtSearch.Text = '' } })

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
    if ([Windows.MessageBox]::Show($q, $AppName, 'YesNo', 'Question') -eq 'Yes') { Invoke-TweakSet $todo }
})

$ui.SwAutoClean.Add_Click({
    try {
        if ($ui.SwAutoClean.IsChecked) { Enable-AutoClean; Set-Status 'Weekly auto-clean is on. It will clean the items that are ticked right now.' }
        else { Unregister-ScheduledTask -TaskName $AutoTask -Confirm:$false -ErrorAction Stop; Set-Status 'Weekly auto-clean is off.' }
    } catch { Set-Status "Auto-clean change failed: $($_.Exception.Message)" $true }
    Show-AutoClean
})

$ui.BtnBench.Add_Click({
    $ui.TxtBenchOut.Text = 'Running... keep the PC idle for about 20 seconds.'
    Set-Busy $true 'Benchmark running...'; $ui.BtnBench.IsEnabled = $false
    Invoke-Bg $BenchWork $null {
        param($out)
        Set-Busy $false; $ui.BtnBench.IsEnabled = $true
        try {
            $run = $out | ConvertFrom-Json -ErrorAction Stop
            $runs = @(Read-Bench) + $run
            if (-not (Test-Path $DataDir)) { New-Item $DataDir -ItemType Directory -Force | Out-Null }
            ConvertTo-Json @($runs) -Depth 3 | Set-Content $BenchFile -Encoding UTF8
            $ui.TxtBenchOut.Text = Format-Bench $runs
            Set-Status $(if ($runs.Count -eq 1) { 'Baseline saved. Apply tweaks, restart, then run the benchmark again.' } else { 'Benchmark finished.' })
        } catch { $ui.TxtBenchOut.Text = "Benchmark failed:`r`n$out"; Set-Status 'Benchmark failed.' $true }
    }
})
$ui.BtnBenchReset.Add_Click({
    Remove-Item $BenchFile -ErrorAction SilentlyContinue
    $ui.TxtBenchOut.Text = Format-Bench @(); Set-Status 'Baseline cleared. The next run becomes the new baseline.'
})

$ui.BtnBoostHigh.Add_Click({ Add-BoostFromUi 3 })
$ui.BtnBoostAbove.Add_Click({ Add-BoostFromUi 6 })

$Window.Add_ContentRendered({
    Update-Score
    try { Show-SystemInfo } catch { Set-Status "Could not read all system info: $($_.Exception.Message)" $true }
    $script:SensorPS = [powershell]::Create().AddScript($SensorWork.ToString()).AddArgument($Sensors)
    [void]$script:SensorPS.BeginInvoke()
    $LiveTimer.Start()
    # automatic safety net: one restore point per day, made in the background as soon as the app opens
    $script:RestoreRunning = $true
    Invoke-Bg $RestoreWork @{ SkipIfRecent = $true } { param($out) $script:RestoreRunning = $false; Show-RestoreResult $out }
    if (-not $ScreenshotDir) { Invoke-Bg $UpdateCheckWork $UpdateRepo { param($out) Show-UpdateOffer $out } }
    if (-not $ScreenshotDir -and -not (Test-ColorDefault $script:ColorKept)) { Set-ScreenColor $script:ColorKept }
})
$Window.Add_Closed({ $LiveTimer.Stop(); $Sensors.Run = $false; if ($script:Keep) { & $script:Keep.Revert } })

# ---------------------------------------------------------------- auto-update from GitHub releases
$ui.TxtVersion.Text = "v$AppVersion  $([char]0xB7)  every change can be undone"
$UpdateCheckWork = {
    param($repo)
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $r = Invoke-RestMethod "https://api.github.com/repos/$repo/releases/latest" -TimeoutSec 8 -Headers @{ 'User-Agent' = 'HypeTweaks-Updater' }
        $a = @($r.assets | Where-Object { $_.name -like '*.exe' })[0]
        @{ Tag = $r.tag_name; Url = $a.browser_download_url; Digest = $a.digest; Page = $r.html_url } | ConvertTo-Json -Compress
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
        Invoke-WebRequest $o.Url -OutFile $o.Dest -UseBasicParsing -TimeoutSec 300 -ErrorAction Stop
        if ((Get-FileHash $o.Dest -Algorithm SHA256).Hash -ne $want.Groups[1].Value) { throw 'download is damaged (checksum mismatch)' }
        $fs = [IO.File]::OpenRead($o.Dest); $mz = $fs.ReadByte() -eq 0x4D -and $fs.ReadByte() -eq 0x5A; $fs.Close()
        if (-not $mz) { throw 'download is not a Windows program' }
        'OK'
    } catch { Remove-Item $o.Dest -Force -ErrorAction SilentlyContinue; "ERR: $($_.Exception.Message)" }
}
function Test-NewerVersion([string]$Tag, [string]$Current) {
    $v = $null; [version]::TryParse($Tag.TrimStart('v', 'V'), [ref]$v) -and $v -gt [version]$Current
}
# the running exe is locked: a hidden helper waits for process $WaitPid to exit, swaps in the new file and starts it.
# Retries the swap for up to 20 s, because antivirus often holds a just-closed exe for a moment.
function Start-SwapHelper([int]$WaitPid, [string]$New, [string]$Exe) {
    $q = { param($p) "'" + $p.Replace("'", "''") + "'" }
    $cmd = "Wait-Process -Id $WaitPid -ErrorAction SilentlyContinue; for (`$i = 0; `$i -lt 40; `$i++) { try { Move-Item -LiteralPath $(& $q $New) -Destination $(& $q $Exe) -Force -ErrorAction Stop; break } catch { Start-Sleep -Milliseconds 500 } }; Start-Process -FilePath $(& $q $Exe)"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))   # computed first: inline in -ArgumentList it would not parse
    Start-Process powershell.exe -WindowStyle Hidden -PassThru -ArgumentList '-NoProfile', '-EncodedCommand', $enc
}
function Show-UpdateOffer([string]$Out) {
    $r = try { $Out | ConvertFrom-Json -ErrorAction Stop } catch { $null }   # offline, rate-limited or odd reply: stay quiet
    if (-not $r -or -not $r.Tag -or -not (Test-NewerVersion $r.Tag $AppVersion)) { return }
    $exe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    if (-not $r.Url -or $exe -match '\\(powershell|pwsh)\.exe$') {   # running the .ps1, not the exe: point to the release page
        Set-Status "$AppName $($r.Tag) is available: $($r.Page)"; return
    }
    if ([Windows.MessageBox]::Show("$AppName $($r.Tag) is available (you have v$AppVersion).`n`nDownload and install it now? The app restarts by itself.", $AppName, 'YesNo', 'Information') -ne 'Yes') { return }
    Set-Status "Downloading $AppName $($r.Tag)..."
    $script:UpdExe = $exe; $script:UpdNew = "$exe.new"
    Invoke-Bg $UpdateDownloadWork @{ Url = $r.Url; Digest = $r.Digest; Dest = $script:UpdNew } {
        param($out)
        if ($out -ne 'OK') { Set-Status "Update failed: $out" $true; return }
        try { [void](Start-SwapHelper $PID $script:UpdNew $script:UpdExe) } catch { Set-Status "Update failed: $($_.Exception.Message)" $true; return }
        $Window.Close()
    }
}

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
    $placed = { ($ui.SearchList.Children.Count) + (('Perf', 'Display', 'Input', 'Net', 'Pad', 'Priv', 'Win', 'Fan' | ForEach-Object { $ui["List$_"].Children.Count }) | Measure-Object -Sum).Sum }
    $ui.TxtSearch.Text = 'mouse'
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
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes((Get-AutoCleanScript ([ordered]@{ DryRun = $true; Temp = $true; WinTemp = $false; Update = $false; Shader = $false; Thumb = $false; Dumps = $true; Browser = $true; DelivOpt = $true; Recycle = $false }))))
    powershell.exe -NoProfile -NonInteractive -EncodedCommand $enc; if ($LASTEXITCODE -ne 0) { throw 'auto-clean script failed' }
    if ($enc.Length -gt 30000) { throw 'auto-clean command too long' }
    # benchmark produces sane numbers and formats
    $run = & $BenchWork | ConvertFrom-Json
    if ($run.LatAvg -le 0 -or $run.Cpu -le 0) { throw 'benchmark failed' }
    [void](Format-Bench @($run, $run))
    # history survives save/reload over several runs (flat list, not nested)
    $BenchFile = Join-Path $env:TEMP 'hypetweaks-bench-test.json'; Remove-Item $BenchFile -ErrorAction SilentlyContinue
    foreach ($i in 1..3) { ConvertTo-Json @(@(Read-Bench) + $run) -Depth 3 | Set-Content $BenchFile -Encoding UTF8 }
    $rb = @(Read-Bench); Remove-Item $BenchFile
    if ($rb.Count -ne 3 -or $rb[0].LatAvg -ne $run.LatAvg) { throw "bench history: $($rb.Count) runs read back" }
    # cleaner dry run raises no errors (e.g. for browsers that are not installed)
    $ce = @(& $CleanWork @{ DryRun = $true; Temp = $true; Browser = $true; Dumps = $true; Shader = $true } 2>&1 | Where-Object { $_ -is [Management.Automation.ErrorRecord] })
    if ($ce.Count) { throw "cleaner errors: $($ce[0])" }
    "bench: latency avg $($run.LatAvg) ms, p99 $($run.LatP99) ms, cpu $($run.Cpu), ping $($run.Ping) ms"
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
    if ($ui.ToolGrid.Children.Count -ne 8) { throw 'tool links missing' }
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
    $hp = Start-SwapHelper $sleeper.Id "$ux.new" $ux; [void]$hp.WaitForExit(40000)
    if ((Get-FileHash $ux).Hash -ne (Get-FileHash "$env:windir\System32\hostname.exe").Hash -or (Test-Path "$ux.new")) { throw 'update swap failed' }
    Remove-Item $ud -Recurse -Force -ErrorAction SilentlyContinue
    # dns box, fixer wiring, timer resolution, speed test
    if ((Get-DnsList '1.1.1.1, 8.8.8.8;2606:4700::1111 1 999.1.1.1 abc').Count -ne 3) { throw "dns list: $(Get-DnsList '1.1.1.1, 8.8.8.8;2606:4700::1111 1 999.1.1.1 abc')" }
    if ($ui.FixList.Children.Count -ne $Fixes.Count) { throw 'fixer cards missing' }
    if ((& $FixWork @{ Id = 'nope'; Hidden = ${function:Invoke-Hidden}.ToString() }) -notlike 'ERROR*unknown fix*') { throw 'fixer did not reject unknown id' }
    $tr = [HT.Native]::TimerRes(); [void][HT.Native]::SetTimerRes(10000, $true); $t2 = [HT.Native]::TimerRes()[2]; [void][HT.Native]::SetTimerRes(10000, $false)
    if ($tr[1] -le 0 -or $t2 -gt 10000) { throw "timer resolution: $tr -> $t2" }
    Show-Timer
    $sp = & $SpeedWork; if ($sp -notlike '{*') { "speed test skipped: $sp" } else { "speed: $sp" }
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
    # key window: expired key cannot activate, lifetime key can and lights up its tile; settings page fills in
    [void](New-KeyWindow 'x' 'Quit')
    $KeyUi.TxtKey.Text = $sk; if ($KeyUi.BtnActivate.IsEnabled -or $KeyUi.TxtState.Text -notmatch 'expired') { throw 'expired key not flagged' }
    $KeyUi.TxtKey.Text = " $lk`n"; if (-not $KeyUi.BtnActivate.IsEnabled -or $KeyUi.TierLifetime.Opacity -ne 1 -or $KeyUi.TierDay.Opacity -eq 1) { throw 'lifetime key not shown' }
    $License = @{ Type = 'Week'; Expires = [DateTime]::UtcNow.AddDays(3.5) }; Show-License
    if ($ui.LicLeft.Text -ne '3d 12h 0m left' -and $ui.LicLeft.Text -ne '3d 11h 59m left' -or [math]::Round($ui.LicBar.Value) -ne 50) { throw "settings license wrong: $($ui.LicLeft.Text) $($ui.LicBar.Value)" }
    "SELFTEST OK: $($Tweaks.Count) tweaks, $(@(Get-StartupItems).Count) startup items, XAML loaded"
    exit 0
}

# ---------------------------------------------------------------- license gate: nothing starts until a valid, unexpired key is in
if (-not $ScreenshotDir) {
    $License = if (Test-Path $LicenseFile) { Test-LicenseKey (Get-Content $LicenseFile -Raw) }
    if (-not $License -or $License.Expires -lt [DateTime]::UtcNow) {
        $note = if ($License.Revoked) { 'Your key has been revoked. Enter a new key.' }
                elseif ($License) { "Your $($License.Type.ToLower()) key expired on $($License.Expires.ToLocalTime().ToString('f')). Enter a new key to keep using $AppName." }
                elseif (Test-Path $LicenseFile) { 'Your saved key is not valid. Enter a new key.' }
                else { "Paste your license key to unlock $AppName." }
        if (-not (Request-License $note)) { exit }
    }
}

if ($ScreenshotDir) {
    $License = @{ Type = 'Week'; Expires = [DateTime]::UtcNow.AddDays(4.3) }
    # the key window, rendered off-screen with a sample (lifetime) key typed in
    $kw = New-KeyWindow "Paste your license key to unlock $AppName." 'Quit'
    $KeyUi.TxtKey.Text = 'HT-BAAAAAABAgMEeTxaAq3Jl0BBCRAhBgy1gMAP3OCXbTQwWFXdbNVlXU1EvJz8As-y3yN5LkV9a63o1viEx5xYMkJzFnTKqpuOfw=='
    $kw.WindowStartupLocation = 'Manual'; $kw.Left = -5000; $kw.Show()
    $kb = New-Object Windows.Media.Imaging.RenderTargetBitmap([int]$kw.ActualWidth, [int]$kw.ActualHeight, 96, 96, [Windows.Media.PixelFormats]::Pbgra32); $kb.Render($kw)
    $ke = New-Object Windows.Media.Imaging.PngBitmapEncoder; $ke.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($kb))
    $kf = [IO.File]::Create((Join-Path $ScreenshotDir 'KeyWindow.png')); $ke.Save($kf); $kf.Close(); $kw.Close()
    $Window.WindowStartupLocation = 'Manual'; $Window.Left = -5000; $Window.Top = 0
    $script:Shots = @('NavDash', 'NavPerf', 'NavMon', 'NavClean', 'NavSettings', 'NavDisplay', 'NavNet', 'NavPad', 'NavApps', 'NavTools', 'NavFixer', 'NavInput', 'NavProfiles', 'NavColor', 'NavTasks', 'Sys'); $script:ShotIdx = -1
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
        if ($script:Shots[$script:ShotIdx] -eq 'Sys') { $ui.NavDash.IsChecked = $true; Show-SysDetail; $this.Interval = [TimeSpan]::FromSeconds(14) } else { $ui[$script:Shots[$script:ShotIdx]].IsChecked = $true }
    })
    $Window.Add_ContentRendered({ $st.Start() })
}

[void]$Window.ShowDialog()
