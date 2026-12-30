$ErrorActionPreference = 'Continue'
$HERE = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:PORT = 8770
Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue

$cands = @('C:\platform-tools\adb.exe', 'D:\QtScrcpy\adb.exe')
$script:ADB = 'adb'
function Resolve-Adb {
    foreach ($c in $cands) { if (Test-Path $c) { return $c } }
    $w = Get-Command adb.exe -ErrorAction SilentlyContinue
    if ($w) { return $w.Source }
    return 'adb'
}
$script:ADB = Resolve-Adb
$script:LANPORT = 8777   # 固定从 8777 起，端口被占才顺延（跳过 8776 视频流）

# 局域网中转：非管理员状态下 http.sys 不能监听局域网地址，
# 这里用普通 TCP 端口（0.0.0.0:8771）把请求转发到本机 8770，手机/平板即可访问
$lanSrc = @'
using System;
using System.Net;
using System.Net.Sockets;
using System.Threading;

public static class LanRelay {
    static TcpListener _l = null;

    public static string Start(int port, string host, int targetPort) {
        try {
            if (_l != null) { return "OK"; }
            TcpListener l = new TcpListener(IPAddress.Any, port);
            l.Server.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ExclusiveAddressUse, true);
            l.Start();
            _l = l;
            Thread t = new Thread(() => {
                while (true) {
                    try {
                        TcpClient c = _l.AcceptTcpClient();
                        ThreadPool.QueueUserWorkItem(delegate(object o) { Handle((TcpClient)o, host, targetPort); }, c);
                    } catch { break; }
                }
            });
            t.IsBackground = true;
            t.Start();
            return "OK";
        } catch (Exception e) { return "ERR: " + e.Message; }
    }

    static void Handle(TcpClient c, string host, int port) {
        TcpClient s = null;
        try {
            s = new TcpClient();
            s.NoDelay = true;
            s.Connect(host, port);
            NetworkStream cs = c.GetStream();
            NetworkStream ss = s.GetStream();
            Thread up = new Thread(delegate() { Pump(cs, ss); });
            up.IsBackground = true;
            up.Start();
            Pump(ss, cs);
            up.Join(1500);
        } catch { }
        finally {
            try { c.Close(); } catch { }
            try { if (s != null) { s.Close(); } } catch { }
        }
    }

    static void Pump(NetworkStream from, NetworkStream to) {
        byte[] buf = new byte[32768];
        try {
            while (true) {
                int n = from.Read(buf, 0, buf.Length);
                if (n <= 0) { break; }
                to.Write(buf, 0, n);
                to.Flush();
            }
        } catch { }
        try { to.Close(); } catch { }
    }
}
'@
try { Add-Type -TypeDefinition $lanSrc -ErrorAction Stop } catch { }

# 投屏工具：找不到就留空，按钮会提示"未装 QtScrcpy"，不影响其它功能
$script:SCRCPY = ''
foreach ($sc in @('D:\QtScrcpy\QtScrcpy.exe', 'C:\QtScrcpy\QtScrcpy.exe', 'D:\scrcpy\QtScrcpy.exe')) {
    if (Test-Path $sc) { $script:SCRCPY = $sc; break }
}
if (-not $script:SCRCPY) {
    $qc = Get-Command QtScrcpy -ErrorAction SilentlyContinue
    if ($qc) { $script:SCRCPY = $qc.Source }
}

# 原始帧（RGBA）转 JPEG：比让盒子做 PNG 编码快一倍以上
$rawSrc = @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;

public class RawImg {
    public static byte[] ToJpeg(byte[] b, int quality, int maxW) {
        try {
            int pos = -1, w = 0, h = 0;
            for (int i = 0; i + 12 < b.Length; i++) {
                int tw = BitConverter.ToInt32(b, i);
                int th = BitConverter.ToInt32(b, i + 4);
                int fmt = BitConverter.ToInt32(b, i + 8);
                if (fmt == 1 && tw > 160 && tw <= 4096 && th > 90 && th <= 3072) {
                    long need = 12L + (long)tw * th * 4;
                    if (i + need <= b.Length) { pos = i + 12; w = tw; h = th; break; }
                }
            }
            if (pos < 0) { return null; }
            Bitmap bmp = new Bitmap(w, h, PixelFormat.Format32bppArgb);
            BitmapData bd = bmp.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
            byte[] row = new byte[w * 4];
            for (int y = 0; y < h; y++) {
                Array.Copy(b, pos + y * w * 4, row, 0, w * 4);
                for (int x = 0; x < w * 4; x += 4) {          // RGBA -> BGRA
                    byte r = row[x]; row[x] = row[x + 2]; row[x + 2] = r;
                    if (row[x + 3] == 0 && r == 0) { row[x + 3] = 255; }
                }
                Marshal.Copy(row, 0, IntPtr.Add(bd.Scan0, y * bd.Stride), w * 4);
            }
            bmp.UnlockBits(bd);
            Bitmap target = bmp;
            if (maxW > 0 && w > maxW) {
                int nw = maxW, nh = (int)((long)h * maxW / w);
                target = new Bitmap(nw, nh, PixelFormat.Format32bppArgb);
                using (Graphics g = Graphics.FromImage(target)) {
                    g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBilinear;
                    g.DrawImage(bmp, 0, 0, nw, nh);
                }
            }
            MemoryStream ms = new MemoryStream();
            ImageCodecInfo codec = null;
            foreach (ImageCodecInfo c in ImageCodecInfo.GetImageEncoders()) { if (c.MimeType == "image/jpeg") { codec = c; break; } }
            EncoderParameters ep = new EncoderParameters(1);
            ep.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, (long)quality);
            target.Save(ms, codec, ep);
            byte[] outB = ms.ToArray();
            ms.Dispose(); target.Dispose(); if (!object.ReferenceEquals(target, bmp)) { bmp.Dispose(); }
            return outB;
        } catch { return null; }
    }
}
'@
try { Add-Type -TypeDefinition $rawSrc -ReferencedAssemblies System.Drawing -ErrorAction Stop } catch { }
$script:SAVED = Join-Path $HERE 'devices.json'

# 视频流服务（H.264 直推）：独立线程 + 独立端口，不占用主页面的单线程循环
$vidSrc = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Text;
using System.Threading;

public class VidStream {
    static HttpListener _l;
    static List<Stream> _out;
    static readonly object _lk = new object();
    static bool _running;
    static string _adb;
    static string _serial;
    static int _clients;
    static int _port;
    static long _bytes;

    public static int Port { get { return _port; } }
    public static int Clients { get { lock (_lk) { return _clients; } } }
    public static bool Running { get { lock (_lk) { return _running; } } }
    public static long Bytes { get { lock (_lk) { return _bytes; } } }

    public static void SetSerial(string s) { _serial = s; }

    public static string Start(string adb, string serial, int port) {
        _adb = adb; _serial = serial; _port = port;
        _out = new List<Stream>();
        try {
            _l = new HttpListener();
            _l.Prefixes.Add("http://127.0.0.1:" + port.ToString() + "/");
            _l.Start();
            Thread t = new Thread(new ThreadStart(AcceptLoop));
            t.IsBackground = true;
            t.Start();
            return "OK";
        } catch (Exception e) { _l = null; return "ERR: " + e.Message; }
    }

    static void AcceptLoop() {
        while (true) {
            HttpListenerContext c;
            try { c = _l.GetContext(); } catch { break; }
            ThreadPool.QueueUserWorkItem(new WaitCallback(HandleIt), c);
        }
    }

    static void HandleIt(object state) {
        HttpListenerContext c = (HttpListenerContext)state;
        try {
            c.Response.Headers.Add("Access-Control-Allow-Origin", "*");
            c.Response.Headers.Add("Cache-Control", "no-store");
            string path = c.Request.Url.AbsolutePath;
            if (path.EndsWith("stat")) {
                byte[] jb = Encoding.UTF8.GetBytes("{\"running\":" + (_running ? "true" : "false")
                    + ",\"clients\":" + Clients.ToString() + ",\"bytes\":" + Bytes.ToString()
                    + ",\"port\":" + _port.ToString() + "}");
                c.Response.ContentType = "application/json";
                c.Response.ContentLength64 = jb.Length;
                c.Response.OutputStream.Write(jb, 0, jb.Length);
                c.Response.OutputStream.Close();
                return;
            }
            EnsureRun();
            c.Response.StatusCode = 200;
            c.Response.ContentType = "video/h264";
            c.Response.SendChunked = true;
            Stream os = c.Response.OutputStream;
            lock (_lk) { _out.Add(os); _clients++; }
            while (true) {
                Thread.Sleep(400);
                bool alive;
                lock (_lk) { alive = _out.Contains(os); }
                if (!alive) break;
            }
            try { os.Close(); } catch { }
        } catch {
            try { c.Response.OutputStream.Close(); } catch { }
        }
    }

    static void EnsureRun() {
        lock (_lk) {
            if (_running) return;
            _running = true;
        }
        Thread t = new Thread(new ThreadStart(ReadLoop));
        t.IsBackground = true;
        t.Start();
    }

    static void ReadLoop() {
        while (true) {
            Process p = null;
            try {
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = _adb;
                psi.Arguments = ((_serial != null && _serial.Length > 0) ? ("-s " + _serial + " ") : "")
                    + "exec-out screenrecord --output-format=h264 --size 1280x720 --bit-rate 6000000 --time-limit 170 -";
                psi.UseShellExecute = false;
                psi.RedirectStandardOutput = true;
                psi.RedirectStandardError = true;
                psi.CreateNoWindow = true;
                p = Process.Start(psi);
                p.ErrorDataReceived += new DataReceivedEventHandler(IgnoreErr);
                p.BeginErrorReadLine();
                Stream s = p.StandardOutput.BaseStream;
                byte[] buf = new byte[32768];
                while (true) {
                    int n = s.Read(buf, 0, buf.Length);
                    if (n <= 0) break;
                    List<Stream> copy;
                    lock (_lk) { copy = new List<Stream>(_out); _bytes += n; }
                    for (int i = copy.Count - 1; i >= 0; i--) {
                        try { copy[i].Write(buf, 0, n); copy[i].Flush(); }
                        catch {
                            try { copy[i].Close(); } catch { }
                            lock (_lk) { _out.Remove(copy[i]); _clients = _out.Count; }
                        }
                    }
                }
            } catch { }
            try { if (p != null) p.Kill(); } catch { }
            lock (_lk) {
                if (_out.Count == 0) { _running = false; return; }
            }
            Thread.Sleep(250);
        }
    }

    static void IgnoreErr(object sender, DataReceivedEventArgs e) { }
}
'@
try { Add-Type -TypeDefinition $vidSrc -ErrorAction Stop } catch { }

# H.264 直通：推 scrcpy-server → adb forward → 读 socket → 转发给浏览器
$h264Src = @'
using System;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;

public class H264Pipe {
    static HttpListener _l;
    static string _adb;
    static string _jar;
    static string _serial;
    static int _port;
    static int _devPort;
    static Process _srv;
    static TcpClient _tcp;
    static long _bytes;
    static readonly object _lk = new object();

    public static string Start(string adb, string jar, string serial, int port, int devPort) {
        _adb = adb; _jar = jar; _serial = serial; _port = port; _devPort = devPort;
        try {
            _l = new HttpListener();
            _l.Prefixes.Add("http://127.0.0.1:" + port.ToString() + "/");
            _l.Start();
            Thread t = new Thread(new ThreadStart(AcceptLoop));
            t.IsBackground = true;
            t.Start();
            return "OK";
        } catch (Exception e) { _l = null; return "ERR: " + e.Message; }
    }

    public static void SetSerial(string s) { _serial = s; }

    static void AcceptLoop() {
        while (true) {
            HttpListenerContext c;
            try { c = _l.GetContext(); } catch { break; }
            ThreadPool.QueueUserWorkItem(new WaitCallback(HandleIt), c);
        }
    }

    static void HandleIt(object state) {
        HttpListenerContext c = (HttpListenerContext)state;
        try {
            c.Response.Headers.Add("Access-Control-Allow-Origin", "*");
            c.Response.Headers.Add("Cache-Control", "no-store");
            if (c.Request.Url.AbsolutePath.EndsWith("stat")) {
                byte[] jb = Encoding.UTF8.GetBytes("{\"live\":" + (_tcp != null ? "true" : "false")
                    + ",\"bytes\":" + _bytes.ToString() + ",\"port\":" + _port.ToString() + "}");
                c.Response.ContentType = "application/json";
                c.Response.ContentLength64 = jb.Length;
                c.Response.OutputStream.Write(jb, 0, jb.Length);
                c.Response.OutputStream.Close();
                return;
            }
            StreamIt(c);
        } catch {
            try { c.Response.OutputStream.Close(); } catch { }
        }
    }

    static void StreamIt(HttpListenerContext c) {
        lock (_lk) { StopAll(); }
        c.Response.StatusCode = 200;
        c.Response.ContentType = "video/h264";
        c.Response.SendChunked = true;
        Stream os = c.Response.OutputStream;
        bool ok = false;
        try { ok = Launch(); } catch (Exception ex) { Log("Launch 异常: " + ex.Message); ok = false; }
        Log("Launch 结果: " + ok.ToString());
        if (!ok) { try { os.Close(); } catch { } return; }
        try {
            NetworkStream ns = _tcp.GetStream();
            byte[] first = new byte[8192];
            int got = 0, cut = -1;
            while (got < first.Length) {
                int n = ns.Read(first, got, first.Length - got);
                if (n <= 0) break;
                got += n;
                cut = IndexOfStart(first, got);
                if (cut >= 0) break;
            }
            if (cut < 0) { try { os.Close(); } catch { } return; }
            os.Write(first, cut, got - cut);
            os.Flush();
            byte[] buf = new byte[65536];
            while (true) {
                int n = ns.Read(buf, 0, buf.Length);
                if (n <= 0) break;
                os.Write(buf, 0, n);
                os.Flush();
                _bytes += n;
            }
        } catch { }
        try { os.Close(); } catch { }
        lock (_lk) { StopAll(); }
    }

    static int IndexOfStart(byte[] b, int len) {
        for (int i = 0; i + 3 < len; i++) {
            if (b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 0 && b[i + 3] == 1) return i;
        }
        return -1;
    }

    static void Log(string m) {
        try {
            File.AppendAllText(Path.Combine(Path.GetTempPath(), "h264pipe.log"),
                DateTime.Now.ToString("HH:mm:ss.fff") + " " + m + "\r\n", Encoding.UTF8);
        } catch { }
    }

    static bool Launch() {
        string serial = _serial == null ? "" : _serial;
        Log("开始启动: serial=" + serial + " jar=" + _jar);
        if (serial.Length == 0) { Log("没有 serial"); return false; }
        if (_jar == null || _jar.Length == 0 || !File.Exists(_jar)) { Log("找不到 jar"); return false; }
        for (int attempt = 0; attempt < 3; attempt++) {
            if (TryLaunchOnce(serial)) return true;
            Log("第 " + attempt + " 次启动失败，重试");
            StopAll();
            System.Threading.Thread.Sleep(600);
        }
        return false;
    }

    static bool TryLaunchOnce(string serial) {
        Adb(new string[] { "push", _jar, "/data/local/tmp/scrcpy-server.jar" });
        Log("push 完成");
        // 杀掉上一次遗留在盒子里的服务端，避免抽象 socket 被占
        Adb(new string[] { "shell", "pkill -f com.genymobile.scrcpy.Server" });
        System.Threading.Thread.Sleep(250);
        Adb(new string[] { "forward", "--remove", "tcp:" + _devPort.ToString() });
        Adb(new string[] { "forward", "tcp:" + _devPort.ToString(), "localabstract:scrcpy" });
        Log("forward 完成");
        try {
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = _adb;
            psi.Arguments = "-s " + serial + " shell CLASSPATH=/data/local/tmp/scrcpy-server.jar"
                + " app_process / com.genymobile.scrcpy.Server 4.1 log_level=error"
                + " tunnel_forward=true audio=false control=false max_fps=30 max_size=1280";
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            _srv = Process.Start(psi);
        } catch (Exception e) { Log("起服务端异常: " + e.Message); return false; }
        for (int i = 0; i < 16; i++) {
            try {
                TcpClient t = new TcpClient();
                t.NoDelay = true;
                t.Connect("127.0.0.1", _devPort);
                _tcp = t;
                // adb forward 会立刻接受连接，必须等真的有数据才算成功
                bool ready = false;
                for (int k = 0; k < 30; k++) {
                    try {
                        if (t.Client.Poll(150000, SelectMode.SelectRead) && t.Available > 0) { ready = true; break; }
                    } catch { break; }
                    System.Threading.Thread.Sleep(100);
                }
                if (ready) { Log("socket 就绪并有数据, 第 " + i + " 次"); return true; }
                Log("连上了但没有数据, 第 " + i + " 次");
                try { t.Close(); } catch { }
                _tcp = null;
            } catch (Exception e) {
                if (i == 15) Log("socket 连接失败: " + e.Message);
                System.Threading.Thread.Sleep(350);
            }
        }
        return false;
    }

    static void Adb(string[] args) {
        try {
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = _adb;
            StringBuilder sb = new StringBuilder();
            sb.Append("-s ").Append(_serial).Append(" ");
            for (int i = 0; i < args.Length; i++) { sb.Append('"').Append(args[i]).Append("\" "); }
            psi.Arguments = sb.ToString();
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            Process p = Process.Start(psi);
            p.StandardOutput.ReadToEnd();
            p.StandardError.ReadToEnd();
            p.WaitForExit(15000);
        } catch { }
    }

    static void StopAll() {
        try { if (_tcp != null) _tcp.Close(); } catch { }
        _tcp = null;
        try { if (_srv != null && !_srv.HasExited) _srv.Kill(); } catch { }
        _srv = null;
        _bytes = 0;
    }
}
'@
try { Add-Type -TypeDefinition $h264Src -ErrorAction Stop } catch { }
$script:ICONDIR = Join-Path $HERE 'icons'
if (-not (Test-Path $script:ICONDIR)) { $null = New-Item -ItemType Directory -Path $script:ICONDIR -Force }
$script:ICONSKIP = Join-Path $script:ICONDIR '_skip.txt'
$script:ICONJOB = $null

function Test-IconHave([string]$pkg) {
    if (-not $pkg) { return $false }
    return ((Test-Path (Join-Path $script:ICONDIR ($pkg + '.png'))) -or (Test-Path (Join-Path $script:ICONDIR ($pkg + '.webp'))))
}

function Test-IconSkip([string]$pkg) {
    if (-not (Test-Path $script:ICONSKIP)) { return $false }
    try { return ((Get-Content $script:ICONSKIP -Encoding UTF8) -contains $pkg) } catch { return $false }
}

function Add-IconSkip([string]$pkg) {
    if (-not $pkg) { return }
    try {
        if (-not (Test-IconSkip $pkg)) { $pkg | Add-Content -Path $script:ICONSKIP -Encoding UTF8 }
    } catch {}
}

# 常见电视应用的中文名（取不到系统 label，用这份字典兜底）
$script:NAMES = @{
    'org.smarttube.stable'                = 'SmartTube（YouTube）'
    'com.tcl.browser'                     = 'TCL 浏览器'
    'com.v2ray.ang'                       = 'v2rayNG'
    'com.github.metacubex.clash.meta'     = 'Clash Meta'
    'app.orchard.tv.lite'                 = '电视直播'
    'com.xiaodianshi.tv.yst'              = '小电视'
    'com.xchgtv.tv'                       = '小苹果 TV'
    'com.brlf.tvlivelaunch'               = '电视家'
    'tv.newtv'                            = 'NewTV'
    'com.github.mytv.dv'                  = '我的电视'
    'cn.fuwentuteng.androidtv'            = '浮文TV'
    'com.xiaobaifile.tv'                  = '小白文件管理器'
    'kuying.coowey.tv.com'                = '酷影'
    'com.mcat.tvd1'                       = 'MCAT TV'
    'com.wannengzhibo2'                   = '万能直播'
    'com.gkmobile.xzb.xhzb'               = '小天直播'
    'com.ccc.huya'                        = '虎牙直播'
    'com.aesq.yh'                         = '影视'
    'app.yecao'                           = '野草'
    'app.yecap'                           = '野草 Plus'
    'com.chinasoul.bt'                    = '蓝牙助手'
    'com.droidlogic.inputmethod.remote'   = '系统输入法'
    'com.android.packageinstaller'        = '应用安装器'
    'com.android.settings'                = '系统设置'
    'com.android.webview'                 = 'WebView 内核'
    'com.android.systemui'                = '系统界面'
    'com.xinjing.launcher'                = '桌launcher'
}

function Get-SavedDevices {
    if (-not (Test-Path $script:SAVED)) { return @() }
    try { return @((Get-Content $script:SAVED -Raw -Encoding UTF8 | ConvertFrom-Json)) } catch { return @() }
}

function Save-Device([string]$serial) {
    if (-not $serial -or $serial -notmatch ':') { return }
    $cur = @(Get-SavedDevices | ForEach-Object { "$_" })
    if ($cur -notcontains $serial) { $cur = @($serial) + $cur }
    $cur = $cur | Select-Object -Unique -First 8
    try { ($cur | ConvertTo-Json -Compress) | Set-Content -Path $script:SAVED -Encoding UTF8 } catch {}
}

function Get-LocalPrefix {
    # 注意：WARP/代理开着时不能靠“连 8.8.8.8”取本机地址，那样会拿到隧道地址
    $ips = @()
    try {
        $ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop |
            Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' -and $_.InterfaceAlias -notmatch 'WARP|Loopback' } |
            Select-Object -ExpandProperty IPAddress)
    } catch {
        try {
            $ips = @([System.Net.Dns]::GetHostAddresses([System.Net.Dns]::GetHostName()) |
                Where-Object { $_.AddressFamily -eq 'InterNetwork' } |
                ForEach-Object { $_.ToString() } |
                Where-Object { $_ -notmatch '^(127\.|169\.254\.|172\.1[6-9]\.|172\.2[0-9]\.|172\.3[01]\.)' })
        } catch {}
    }
    $pick = $ips | Where-Object { $_ -like '192.168.*' } | Select-Object -First 1
    if (-not $pick) { $pick = $ips | Select-Object -First 1 }
    if (-not $pick) { return '192.168.1' }
    $b = $pick.Split('.')
    return "$($b[0]).$($b[1]).$($b[2])"
}

function Find-Boxes([string]$serialHint) {
    $prefix = ''
    if ($serialHint -match '^(\d+\.\d+\.\d+)\.\d+:') { $prefix = $Matches[1] }
    if (-not $prefix) { $prefix = Get-LocalPrefix }
    $items = @()
    for ($i = 1; $i -le 254; $i++) {
        $ip = "$prefix.$i"
        $c = New-Object System.Net.Sockets.TcpClient
        try {
            $t = $c.ConnectAsync($ip, 5555)
            $items += [pscustomobject]@{ ip = $ip; client = $c; task = $t }
        } catch { try { $c.Close() } catch {} }
    }
    $found = @()
    if ($items.Count) {
        try {
            $null = [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($items | ForEach-Object { $_.task }), 1800)
        } catch {}
        foreach ($it in $items) {
            if ($it.task.Status -eq 'RanToCompletion') { $found += $it.ip }
            try { $it.client.Close() } catch {}
        }
    }
    return @($found | Sort-Object { [int]($_ -split '\.')[-1] })
}

function Adb {
    param([string[]]$a, [int]$sec = 25, [switch]$Raw)
        if ($script:ADB -ne 'adb' -and -not (Test-Path $script:ADB)) { $script:ADB = Resolve-Adb }
    $argStr = (($a | ForEach-Object { '"' + ($_ -replace '"', '\"') + '"' }) -join ' ')
    $id = [guid]::NewGuid().ToString('N')
    $fOut = Join-Path $env:TEMP "adb_$id.out"
    $fErr = Join-Path $env:TEMP "adb_$id.err"
    try {
        $p = Start-Process -FilePath $script:ADB -ArgumentList $argStr -NoNewWindow -PassThru `
            -RedirectStandardOutput $fOut -RedirectStandardError $fErr -ErrorAction Stop
        $null = $p | Wait-Process -Timeout $sec -ErrorAction SilentlyContinue
        if (-not $p.HasExited) { try { $p.Kill() } catch {} }
        try { $null = $p.WaitForExit(2000) } catch {}
        if ($Raw) {
            if (Test-Path $fOut) { return , ([System.IO.File]::ReadAllBytes($fOut)) }
            return , ([byte[]]@())
        }
        $o = ''
        $e = ''
        if (Test-Path $fOut) { $o = [System.IO.File]::ReadAllText($fOut, [System.Text.Encoding]::UTF8) }
        if (Test-Path $fErr) { $e = [System.IO.File]::ReadAllText($fErr, [System.Text.Encoding]::UTF8) }
        $txt = ($o + $e).Trim()
        if (-not $txt -and -not $p.HasExited) { return 'ERR: timeout' }
        return $txt
    } catch {
        if ($Raw) { return , ([byte[]]@()) }
        return "ERR: $($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $fOut, $fErr -ErrorAction SilentlyContinue
    }
}

function Get-Devices {
    $out = Adb @('devices', '-l')
    $res = @()
    $lines = $out -split "`r?`n"
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $l = $lines[$i].Trim()
        if (-not $l -or $l.StartsWith('*')) { continue }
        $p = $l -split '\s+'
        if ($p.Count -ge 2) { $res += [pscustomobject]@{ serial = $p[0]; state = $p[1] } }
    }
    return $res
}

function Get-LanIp {
    $list = @()
    try {
        $cfg = Get-NetIPConfiguration -ErrorAction Stop | Where-Object {
            $_.IPv4Address -and $_.IPv4DefaultGateway -and $_.NetAdapter.Status -eq 'Up'
        }
        foreach ($c in $cfg) {
            foreach ($a in $c.IPv4Address) {
                $ip = $a.IPAddress
                if ($ip -like '127.*' -or $ip -like '169.254.*') { continue }
                $list += $ip
            }
        }
    } catch {}
    if (-not $list -or $list.Count -eq 0) {
        try {
            $list = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop |
                Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
                ForEach-Object { $_.IPAddress })
        } catch {}
    }
    # 优先家用网段，避开 WARP 的 172.16.* 虚拟网卡
    $pick = $list | Where-Object { $_ -like '192.168.*' } | Select-Object -First 1
    if (-not $pick) { $pick = $list | Where-Object { $_ -like '10.*' } | Select-Object -First 1 }
    if (-not $pick) { $pick = $list | Where-Object { $_ -notlike '172.*' } | Select-Object -First 1 }
    if (-not $pick) { $pick = $list | Select-Object -First 1 }
    if ($pick) { return $pick }
    return '127.0.0.1'
}

# ---------- 自动重连（机顶盒断电重启后 DHCP 会换 IP，这里自动找回来）----------
$script:RECON = @{ last = [datetime]::MinValue; lastIp = ''; hits = 0 }

function Get-OnlineSerial {
    $d = @(Get-Devices | Where-Object { $_.state -eq 'device' })
    if ($d.Count -gt 0) { return $d[0].serial }
    return ''
}

function Auto-Reconnect([string]$want) {
    $on = Get-OnlineSerial
    if ($on) { return $on }
    # 12 秒内只扫一次，避免页面轮询把服务一直堵在扫描上
    if (((Get-Date) - $script:RECON.last).TotalSeconds -lt 12) { return '' }
    $script:RECON.last = Get-Date
    $found = @(Find-Boxes $want)
    if ($found.Count -eq 0) { return '' }
    $alive = @()
    foreach ($ip in $found) {
        $s = "$ip`:5555"
        $r = Adb @('connect', $s) -sec 10
        if ($r -match '(?i)connected to|already connected') { $alive += $s; Save-Device $s }
    }
    if ($alive.Count -eq 0) { return '' }
    # 清掉离线/失效的旧地址，免得下拉框里越堆越多
    foreach ($d in @(Get-Devices | Where-Object { $_.state -ne 'device' })) { $null = Adb @('disconnect', $d.serial) -sec 8 }
    $pick = @($alive | Where-Object { $_ -eq $want } | Select-Object -First 1)
    if (-not $pick) { $pick = $alive[0] }
    $script:RECON.lastIp = $pick
    $script:RECON.hits = $script:RECON.hits + 1
    return $pick
}

function Pick-Serial([string]$s) {
    $online = @(Get-Devices | Where-Object { $_.state -eq 'device' })
    # 指定的设备在线就照旧用
    if ($s -and @($online | Where-Object { $_.serial -eq $s }).Count -gt 0) { return $s }
    # 指定设备离线：先退到任意一台在线设备，一台都没有才触发扫描重连
    if ($online.Count -gt 0) { return $online[0].serial }
    $n = Auto-Reconnect $s
    if ($n) { return $n }
    if ($s) { return $s }
    return ''
}

function Sh([string]$serial, [string]$cmd, [int]$sec = 20) {
    if (-not $serial) { return 'ERR: no device' }
    return Adb @('-s', $serial, 'shell', $cmd) -sec $sec
}

# 常驻 shell：按键/文字这类无输出的指令走这里，延迟从 ~1.4s 降到几十毫秒
$script:SHELLS = @{}

function Get-Shell([string]$serial) {
    if (-not $serial) { return $null }
    $old = $null
    if ($script:SHELLS.ContainsKey($serial)) {
        $old = $script:SHELLS[$serial]
        if ($old -and -not $old.HasExited) { return $old }
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
        if ($script:ADB -ne 'adb' -and -not (Test-Path $script:ADB)) { $script:ADB = Resolve-Adb }
    $psi.FileName = $script:ADB
    $psi.Arguments = "-s `"$serial`" shell"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    try { $p = [System.Diagnostics.Process]::Start($psi) } catch { return $null }
    $script:SHELLS[$serial] = $p
    return $p
}

function Send-Sh([string]$serial, [string]$cmd) {
    $p = Get-Shell $serial
    if (-not $p) { return (Sh $serial $cmd 20) }
    try {
        $p.StandardInput.WriteLine($cmd)
        $p.StandardInput.Flush()
        return ''
    } catch {
        $script:SHELLS.Remove($serial)
        return (Sh $serial $cmd 20)
    }
}

function Get-Info([string]$serial) {
    $map = [ordered]@{}
    $map['model'] = (Sh $serial 'getprop ro.product.model').Trim()
    $map['brand'] = (Sh $serial 'getprop ro.product.brand').Trim()
    $map['android'] = (Sh $serial 'getprop ro.build.version.release').Trim()
    $map['sdk'] = (Sh $serial 'getprop ro.build.version.sdk').Trim()
    $map['abi'] = (Sh $serial 'getprop ro.product.cpu.abi').Trim()
    $map['serial'] = (Sh $serial 'getprop ro.serialno').Trim()
    $map['size'] = (Sh $serial 'wm size') -replace 'Physical size:', '' -replace '\s', ''
    $mem = Sh $serial 'cat /proc/meminfo'
    if ($mem -match 'MemTotal:\s+(\d+)') { $map['ram'] = [math]::Round([int64]$Matches[1] / 1048576, 1) } else { $map['ram'] = '' }
    $df = (Sh $serial 'df -h /data') -split "`r?`n" | Where-Object { $_.Trim() }
    if ($df) {
        $d = $df[-1].Trim()
        if ($d -match '^\S+\s+(\S+)\s+(\S+)\s+(\S+)\s+(\d+)%') { $map['storage'] = "已用 $($Matches[2]) / 共 $($Matches[1])（$($Matches[4])%）" }
        else { $map['storage'] = $d }
    } else { $map['storage'] = '' }
    $rt = (Sh $serial "ip route | grep -m1 src").Trim()
    if ($rt -match 'src\s+(\d+\.\d+\.\d+\.\d+)') { $map['ip'] = $Matches[1] } else { $map['ip'] = $rt }
    if (-not $map['serial']) { $map['serial'] = (Sh $serial 'getprop ro.boot.serialno').Trim() }
    if (-not $map['serial']) { $map['serial'] = $serial }
    return $map
}

function Get-Stats([string]$serial) {
    $o = [ordered]@{}
    if (-not $serial) { $o['ok'] = $false; return $o }
    $cmd = 'echo S1;head -3 /proc/meminfo;echo S2;df /data|tail -1;echo S3;cat /proc/uptime;echo S4;cat /proc/loadavg;echo S5;cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null;echo S6;dumpsys activity activities|grep -m1 -o "[a-zA-Z0-9_.]*/[a-zA-Z0-9_.]*";echo S7;pm list packages -3|wc -l;pm list packages -s|wc -l'
    $raw = Sh $serial $cmd 30
    if ($raw -match '^ERR:') { $o['ok'] = $false; $o['err'] = $raw; return $o }
    $bag = @{}
    $sec = ''
    foreach ($l in ($raw -split "`r?`n")) {
        if ($l -match '^\s*S(\d)\s*$') { $sec = $Matches[1]; if (-not $bag.ContainsKey($sec)) { $bag[$sec] = @() }; continue }
        if ($sec) { $bag[$sec] += $l.Trim() }
    }
    # 内存
    $tot = 0; $avail = 0
    if ($bag['1']) {
        foreach ($l in $bag['1']) {
            if ($l -match 'MemTotal:\s+(\d+)') { $tot = [int64]$Matches[1] }
            elseif ($l -match 'MemAvailable:\s+(\d+)') { $avail = [int64]$Matches[1] }
        }
        if ($avail -eq 0) { foreach ($l in $bag['1']) { if ($l -match 'MemFree:\s+(\d+)') { $avail = [int64]$Matches[1] } } }
    }
    if ($tot -gt 0) {
        $o['memTotalMB'] = [math]::Round($tot / 1024)
        $o['memUsedMB'] = [math]::Round(($tot - $avail) / 1024)
        $o['memPct'] = [int][math]::Round(($tot - $avail) / $tot * 100)
    }
    # 存储
    if ($bag['2']) {
        $d = $bag['2'][0]
        if ($d -match '^\S+\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)%') {
            $o['diskTotalGB'] = [math]::Round([double]$Matches[1] / 1048576, 1)
            $o['diskUsedGB'] = [math]::Round([double]$Matches[2] / 1048576, 1)
            $o['diskPct'] = [int]$Matches[4]
        }
    }
    # 运行时长 / 负载
    if ($bag['3'] -and $bag['3'][0]) { $u = ($bag['3'][0] -split '\s+')[0]; if ($u -match '^\d+(\.\d+)?$') { $o['uptimeSec'] = [int][double]$u } }
    if ($bag['4'] -and $bag['4'][0]) { $ld = ($bag['4'][0] -split '\s+')[0]; if ($ld -match '^\d+(\.\d+)?$') { $o['load1'] = [double]$ld } }
    # 温度（毫度）
    if ($bag['5'] -and $bag['5'][0]) { $t = $bag['5'][0]; if ($t -match '^\d+$') { $o['tempC'] = [math]::Round([double]$t / 1000, 1) } }
    # 前台应用
    if ($bag['6'] -and $bag['6'][0]) {
        $fg = $bag['6'][0]
        if ($fg -match '^([a-zA-Z0-9_.]+)/') {
            $o['foreground'] = $Matches[1]
            try { $o['foregroundName'] = Get-DisplayName $Matches[1] $false } catch { $o['foregroundName'] = $Matches[1] }
        }
    }
    # 应用数量
    $cnt = @()
    if ($bag['7']) { foreach ($l in $bag['7']) { if ($l -match '^\d+$') { $cnt += [int]$l } } }
    if ($cnt.Count -ge 2) { $o['thirdApps'] = $cnt[0]; $o['sysApps'] = $cnt[1] }
    $o['ok'] = $true
    return $o
}

function Get-PkgMeta([string]$serial) {
    $out = Sh $serial 'dumpsys package packages' 60
    $meta = @{}
    $cur = ''
    foreach ($l in ($out -split "`r?`n")) {
        if ($l -match '^\s{2}Package \[(.+?)\]') {
            $cur = $Matches[1]
            $meta[$cur] = [pscustomobject]@{ ver = ''; sys = $false }
        } elseif ($cur) {
            if ($l -match '^\s+versionName=(\S+)') { $meta[$cur].ver = $Matches[1] }
            elseif ($l -match '^.{0,6}pkgFlags=\[(.*?)\]') { if ($Matches[1] -match 'SYSTEM') { $meta[$cur].sys = $true } }
        }
    }
    return $meta
}

function Get-DisplayName([string]$pkg, [bool]$isSys) {
    if ($script:NAMES.ContainsKey($pkg)) { return $script:NAMES[$pkg] }
    $short = $pkg -replace '^(com\.android\.|android\.|com\.|cn\.|org\.|app\.|tv\.|io\.|net\.)', ''
    if ($short -match '\.') {
        $parts = $short -split '\.'
        $short = $parts[-1]
    }
    if (-not $short) { $short = $pkg }
    if ($isSys) { return "系统·$short" }
    return $short
}

function Get-Apps([string]$serial, [string]$kind) {
    $flag = ''
    if ($kind -eq 'third') { $flag = '-3' } elseif ($kind -eq 'system') { $flag = '-s' }
    $cmd = 'pm list packages'
    if ($flag) { $cmd = "$cmd $flag" }
    $out = Sh $serial $cmd 40
    $pkgs = @()
    foreach ($l in ($out -split "`r?`n")) {
        if ($l -like 'package:*') { $pkgs += $l.Substring(8).Trim() }
    }
    if (-not $pkgs.Count) { return @() }
    $meta = @{}
    try { $meta = Get-PkgMeta $serial } catch {}
    # 已禁用的包（pm disable-user），界面据此显示「启用/禁用」
    $dis = @{}
    try {
        foreach ($l in ((Sh $serial 'pm list packages -d' 30) -split "`r?`n")) {
            if ($l -like 'package:*') { $dis[$l.Substring(8).Trim()] = $true }
        }
    } catch {}
    $list = @()
    foreach ($p in ($pkgs | Sort-Object -Unique)) {
        $m = $meta[$p]
        $ver = ''; $sys = $false
        if ($m) { $ver = $m.ver; $sys = $m.sys }
        $list += [pscustomobject]@{
            pkg  = $p
            name = (Get-DisplayName $p $sys)
            ver  = $ver
            sys  = $sys
            icon = (Test-IconHave $p)
            off  = ($dis.ContainsKey($p))
        }
    }
    return @($list)
}

function Start-App([string]$serial, [string]$pkg) {
    $r = Sh $serial "monkey -p $pkg -c android.intent.category.LAUNCHER 1" 20
    if ($r -match 'No activities found') {
        $r2 = Sh $serial "cmd package resolve-activity --brief -c android.intent.category.LEANBACK_LAUNCHER $pkg | tail -1" 15
        if ($r2 -and $r2 -notmatch 'No activity') {
            $r = Sh $serial "am start -n $r2" 20
        }
    }
    if ($r -match 'Events injected|Starting:|Status: ok') { return "已启动 $pkg" }
    if (-not $r) { return "已发送启动请求 $pkg" }
    return "启动结果：$r"
}

function Get-ApkPath([string]$serial, [string]$pkg) {
    $r = Sh $serial "pm path $pkg" 16
    foreach ($l in ($r -split "`r?`n")) {
        if ($l -like 'package:*') { return $l.Substring(8).Trim() }
    }
    return ''
}

function Get-IconFile([string]$serial, [string]$pkg) {
    if ($pkg -notmatch '^[A-Za-z0-9_.]+$') { return '' }
    foreach ($e in @('.png', '.webp')) {
        $hit = Join-Path $script:ICONDIR ($pkg + $e)
        if (Test-Path $hit) { return $hit }
    }
    if (Test-IconSkip $pkg) { return '' }
    $ap = Get-ApkPath $serial $pkg
    if (-not $ap) { return '' }
    # APK 太大就别拉了，一次几十兆会把页面卡死
    $szTxt = (Sh $serial "wc -c < $ap" 12)
    if ($szTxt -match '(\d{6,})') {
        $apkSize = [int64]$Matches[1]
        if ($apkSize -gt 94371840) { Add-IconSkip $pkg; return '' }
    }
    $bytes = $null
    # 用 pull 落盘再读，比 cat 到内存稳（大 APK 也能拿到）
    $tmpApk = Join-Path $env:TEMP ('icon_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.apk')
    try {
        $null = Adb @('-s', $serial, 'pull', $ap, $tmpApk) -sec 180
        if (Test-Path $tmpApk) { $bytes = [System.IO.File]::ReadAllBytes($tmpApk) }
    } catch { } finally { Remove-Item $tmpApk -Force -ErrorAction SilentlyContinue }
    if (-not $bytes -or $bytes.Length -lt 1024) { return '' }
    Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
    $ms = $null; $zip = $null
    try {
        $ms = New-Object System.IO.MemoryStream(,$bytes)
        $zip = New-Object System.IO.Compression.ZipArchive($ms, [System.IO.Compression.ZipArchiveMode]::Read)
        $best = $null; $bestScore = -1; $bestLen = 0
        $useEntry = $null; $topScore = -1000; $topSize = 99999
        $sqCand = $null; $sqLen = 0; $anyCand = $null; $anyLen = 0
        Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
        foreach ($en in $zip.Entries) {
            $n = $en.FullName
            if ($n -match '^(assets|META-INF|lib|kotlin)/') { continue }
            if ($n -notmatch '\.(png|webp)$') { continue }
            if ($n -match '\.9\.png$') { continue }
            $ln = $n.ToLower()
            $score = 0
            if ($ln -match 'ic_launcher') { $score += 100 }
            elseif ($ln -match 'launcher') { $score += 60 }
            if ($ln -match 'icon') { $score += 30 }
            if ($ln -match 'logo|app_?icon|ic_app') { $score += 20 }
            if ($ln -match 'round') { $score -= 8 }
            if ($ln -match 'background|foreground|banner|ad_|rating|qrcode|search|splash|bg_') { $score -= 40 }
            if ($ln -match 'xxxhdpi|xxhdpi') { $score += 10 }
            elseif ($ln -match 'xhdpi') { $score += 6 }
            if ($score -gt $bestScore) { $best = $en; $bestScore = $score; $bestLen = $en.Length }
            # 兜底候选：最大的方形图 / 最大的图（应对资源名被混淆成 res/3E.png 这种）
            if ($en.Length -gt $anyLen -and $en.Length -lt 3145728) { $anyLen = $en.Length; $anyCand = $en }
            # 方形 PNG 内容打分：彩色/不透明/尺寸像图标 → 高分（应对资源名被混淆的 APK）
            if ($n -match '\.png$' -and $en.Length -gt 1200) {
                $s = $null
                try {
                    $s = $en.Open()
                    $msc = New-Object System.IO.MemoryStream
                    $s.CopyTo($msc)
                    $s.Close(); $s = $null
                    if ($msc.Length -gt 33) {
                        $buf = $msc.ToArray()
                        if ($buf[0] -eq 0x89) {
                            $w = ([int]$buf[16] * 16777216) + ([int]$buf[17] * 65536) + ([int]$buf[18] * 256) + [int]$buf[19]
                            $h = ([int]$buf[20] * 16777216) + ([int]$buf[21] * 65536) + ([int]$buf[22] * 256) + [int]$buf[23]
                            if ($w -le $h * 1.06 -and $h -le $w * 1.06 -and $en.Length -gt $sqLen) { $sqLen = $en.Length; $sqCand = $en }
                            if ($w -ge 128 -and $w -le 2048 -and [math]::Abs($w - $h) -le 2) {
                                $msc.Position = 0
                            $img = [System.Drawing.Image]::FromStream($msc)
                            $bmp = New-Object System.Drawing.Bitmap $img
                            $n9 = 0; $op = 0; $satSum = 0.0; $lumSum = 0.0
                            foreach ($fx in 0.15, 0.5, 0.85) {
                                foreach ($fy in 0.15, 0.5, 0.85) {
                                    $px = $bmp.GetPixel([int]($bmp.Width * $fx), [int]($bmp.Height * $fy))
                                    $n9++
                                    if ($px.A -gt 180) { $op++ }
                                    $mx = [math]::Max($px.R, [math]::Max($px.G, $px.B))
                                    $mn = [math]::Min($px.R, [math]::Min($px.G, $px.B))
                                    $satSum += ($mx - $mn)
                                    $lumSum += ($mx + $mn) / 2
                                }
                            }
                            $sat = $satSum / $n9; $opR = $op / $n9; $lum = $lumSum / $n9
                            $bmp.Dispose(); $img.Dispose(); $msc.Dispose()
                            $sc = 0
                            if ($sat -ge 50) { $sc += 60 }
                            elseif ($sat -ge 22) { $sc += 30 }
                            elseif ($opR -ge 0.85 -and ($lum -ge 190 -or $lum -le 70)) { $sc += 45 }
                            if ($opR -ge 0.5) { $sc += 15 }
                            if ($w -ge 160 -and $w -le 512) { $sc += 12 } elseif ($w -gt 512) { $sc += 5 }
                            if ($en.Length -lt 2000) { $sc -= 12 }
                            if ($sc -gt $topScore -or ($sc -eq $topScore -and $w -lt $topSize)) {
                                $topScore = $sc; $useEntry = $en; $topSize = $w
                            }
                        }
                    }
                    }
                } catch {
                    try { ($pkg + ' img ' + $n + ' : ' + $_.Exception.Message) | Add-Content -Path (Join-Path $script:ICONDIR '_err.log') -Encoding UTF8 } catch {}
                }
                finally { if ($s) { try { $s.Close() } catch {} } }
            }
        }
        if ($topScore -lt 35) { $useEntry = $null }
        if (-not $useEntry -and $best -and $bestScore -ge 1) { $useEntry = $best }
        if (-not $useEntry -and $sqCand) { $useEntry = $sqCand }
        if (-not $useEntry -and $anyCand) { $useEntry = $anyCand }
        if (-not $useEntry) {
            Add-IconSkip $pkg; return ''
        }
        $ext = if ($useEntry.FullName -match '\.webp$') { '.webp' } else { '.png' }
        $outP = Join-Path $script:ICONDIR ($pkg + $ext)
        $inS = $useEntry.Open()
        $outS = [System.IO.File]::Create($outP)
        $inS.CopyTo($outS)
        $outS.Close(); $inS.Close()
        return $outP
    } catch {
        try { ($pkg + ' : ' + $_.Exception.Message) | Add-Content -Path (Join-Path $script:ICONDIR '_err.log') -Encoding UTF8 } catch {}
        return ''
    }
    finally {
        if ($zip) { try { $zip.Dispose() } catch {} }
        if ($ms) { try { $ms.Dispose() } catch {} }
    }
}

function App-Action([string]$serial, [string]$pkg, [string]$action) {
    $c = 'echo unknown-action'
    switch ($action) {
        'uninstall' { $c = "pm uninstall --user 0 $pkg" }
        'disable' { $c = "pm disable-user --user 0 $pkg" }
        'enable' { $c = "pm enable $pkg" }
        'stop' { $c = "am force-stop $pkg" }
        'clear' { $c = "pm clear $pkg" }
    }
    $r = Sh $serial $c 40
    if (-not $r) { $r = "已执行：$action（该操作无输出属正常）" }
    if ($r -match 'Failure|Error|Exception') { $r = '执行失败：' + $r }
    return $r
}

$script:KEYS = @{
    up = 19; down = 20; left = 21; right = 22; center = 23; back = 4; home = 3; menu = 82
    volup = 24; voldown = 25; power = 26; play = 126; pause = 127; tab = 61; del = 67
}

function Send-Json($ctx, $obj, [int]$code = 200, [string]$ctype = 'application/json; charset=utf-8') {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes(($obj | ConvertTo-Json -Depth 8 -Compress))
    Send-Bytes $ctx $bytes $code $ctype
}

function Send-Bytes($ctx, [byte[]]$bytes, [int]$code = 200, [string]$ctype = 'application/octet-stream', [string]$filename = '') {
    $ctx.Response.StatusCode = $code
    $ctx.Response.ContentType = $ctype
    $ctx.Response.Headers['Cache-Control'] = 'no-store'
    if ($filename) { $ctx.Response.Headers['Content-Disposition'] = "attachment; filename=`"$filename`"" }
    $ctx.Response.ContentLength64 = $bytes.Length
    $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $ctx.Response.OutputStream.Close()
}

function Png-To-Jpeg([byte[]]$png, [int]$quality = 72, [int]$maxW = 0) {
    try {
        Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
        $ms = New-Object System.IO.MemoryStream (, $png)
        $img = [System.Drawing.Image]::FromStream($ms)
        $bmp = $null
        if ($maxW -gt 0 -and $img.Width -gt $maxW) {
            $h = [int]($img.Height * $maxW / $img.Width)
            $bmp = New-Object System.Drawing.Bitmap $maxW, $h
            $g = [System.Drawing.Graphics]::FromImage($bmp)
            $g.InterpolationMode = 'HighQualityBicubic'
            $g.DrawImage($img, 0, 0, $maxW, $h)
            $g.Dispose()
        } else {
            $bmp = New-Object System.Drawing.Bitmap $img
        }
        $out = New-Object System.IO.MemoryStream
        $codec = ([System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' })[0]
        $ep = New-Object System.Drawing.Imaging.EncoderParameters 1
        $ep.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter ([System.Drawing.Imaging.Encoder]::Quality, [long]$quality)
        $bmp.Save($out, $codec, $ep)
        $bytes = $out.ToArray()
        $bmp.Dispose(); $img.Dispose(); $ms.Dispose(); $out.Dispose()
        return , $bytes
    } catch {
        return , $png
    }
}

function Crop-Jpeg([byte[]]$b) {
    if (-not $b -or $b.Length -lt 200) { return $null }
    if ($b[0] -eq 0xFF -and $b[1] -eq 0xD8) { return $b }
    $start = -1
    for ($i = 0; $i -le $b.Length - 3; $i++) {
        if ($b[$i] -eq 0xFF -and $b[$i + 1] -eq 0xD8 -and $b[$i + 2] -eq 0xFF) { $start = $i; break }
    }
    if ($start -lt 0) { return $null }
    $end = -1
    for ($i = $b.Length - 2; $i -gt $start; $i--) {
        if ($b[$i] -eq 0xFF -and $b[$i + 1] -eq 0xD9) { $end = $i + 1; break }
    }
    if ($end -le $start) { return $null }
    $out = New-Object byte[] ($end - $start + 1)
    [Array]::Copy($b, $start, $out, 0, $out.Length)
    return $out
}

function Crop-Png([byte[]]$b) {
    if (-not $b -or $b.Length -lt 16) { return $b }
    if ($b[0] -eq 0x89 -and $b[1] -eq 0x50 -and $b[2] -eq 0x4E -and $b[3] -eq 0x47) { return $b }
    $sig = [byte[]](0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)
    $n = $b.Length; $m = $sig.Length; $idx = -1
    for ($i = 0; $i -le $n - $m; $i++) {
        if ($b[$i] -eq 0x89 -and $b[$i+1] -eq 0x50 -and $b[$i+2] -eq 0x4E -and $b[$i+3] -eq 0x47) { $idx = $i; break }
    }
    if ($idx -lt 0) { return $b }
    $out = New-Object byte[] ($n - $idx)
    [Array]::Copy($b, $idx, $out, 0, $n - $idx)
    return $out
}

function Parse-Q([string]$s) {
    $h = @{}
    if (-not $s) { return $h }
    foreach ($pair in $s.TrimStart('?').Split('&')) {
        if (-not $pair) { continue }
        $kv = $pair.Split('=', 2)
        $k = [uri]::UnescapeDataString($kv[0])
        if ($kv.Count -eq 2) { $h[$k] = [uri]::UnescapeDataString($kv[1].Replace('+', ' ')) } else { $h[$k] = '' }
    }
    return $h
}

function Read-Body($ctx) {
    $n = $ctx.Request.ContentLength64
    if ($n -le 0) { return [byte[]]@() }
    $ms = New-Object System.IO.MemoryStream
    $ctx.Request.InputStream.CopyTo($ms)
    return , $ms.ToArray()
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://127.0.0.1:$($script:PORT)/")
try { $listener.Start() } catch {
    try {
        $ws = New-Object -ComObject WScript.Shell
        $null = $ws.Popup("老头电视助手已在运行：http://127.0.0.1:$($script:PORT)/`n不必重复启动。", 6, "老头电视助手", 64)
    } catch {}
    exit 1
}

# 起局域网中转（手机/平板用 http://<本机IP>:端口/）
# 端口占用时自动往后顺延（8771→8790），并把实际端口回给页面
# 注意：以前用过的小端口可能被“幽灵监听”（进程已死但句柄还占着），所以范围放宽
$script:LANRES = ''
for ($i = 0; $i -lt 20; $i++) {
    try { $script:LANRES = [LanRelay]::Start($script:LANPORT, '127.0.0.1', $script:PORT) } catch { $script:LANRES = "ERR: $($_.Exception.Message)" }
    if ($script:LANRES -eq 'OK') { break }
    $script:LANPORT = $script:LANPORT + 1
    if ($script:LANPORT -eq 8776) { $script:LANPORT = 8777 }   # 8776 是视频流专用，别占
    if ($script:LANPORT -gt 8790) { $script:LANPORT = 8777 }
    Start-Sleep -Milliseconds 250
}

# 视频流服务（H.264 直通，独立端口，不占主循环）
$script:VIDPORT = 8776
$script:VIDRES = ''
$script:VIDJAR = ''
foreach ($vj in @('D:\QtScrcpy\scrcpy-server', 'C:\QtScrcpy\scrcpy-server', 'D:\scrcpy\scrcpy-server')) {
    if (Test-Path $vj) { $script:VIDJAR = $vj; break }
}
try { $script:VIDRES = [H264Pipe]::Start($script:ADB, $script:VIDJAR, '', $script:VIDPORT, 27183) } catch { $script:VIDRES = "ERR: $($_.Exception.Message)" }

# 启动时自动重连上次用过的设备（放到后台异步跑，别把页面卡住）
foreach ($sd in @(Get-SavedDevices)) {
    try {
        Start-Process -FilePath $script:ADB -ArgumentList @('connect', $sd) -WindowStyle Hidden -ErrorAction SilentlyContinue | Out-Null
    } catch {}
}
# 记忆里的地址全都失效（盒子重启换了 IP）就扫一遍网段
Start-Sleep -Milliseconds 1500
if (-not (Get-OnlineSerial)) { $null = Auto-Reconnect '' }

while ($listener.IsListening) {
    try { $ctx = $listener.GetContext() } catch { break }
    $req = $ctx.Request
    $path = $req.Url.AbsolutePath
    $q = Parse-Q $req.Url.Query
    $serial = Pick-Serial $q['serial']
    try {
        if ($req.HttpMethod -eq 'GET') {
            switch ($path) {
                '/' { Send-Bytes $ctx ([System.IO.File]::ReadAllBytes((Join-Path $HERE 'ui.html'))) 200 'text/html; charset=utf-8' }
                '/index.html' { Send-Bytes $ctx ([System.IO.File]::ReadAllBytes((Join-Path $HERE 'ui.html'))) 200 'text/html; charset=utf-8' }
                '/api/devices' { Send-Json $ctx @{ devices = @(Get-Devices); serial = $serial } }
                '/api/lan' {
                    $ip = Get-LanIp
                    Send-Json $ctx @{ ok = ($script:LANRES -eq 'OK'); ip = $ip; port = $script:LANPORT; url = "http://$ip`:$($script:LANPORT)/"; msg = $script:LANRES }
                }
                '/api/stream' {
                    try { if ($serial) { [H264Pipe]::SetSerial($serial) } } catch {}
                    Send-Json $ctx @{ ok = ($script:VIDRES -eq 'OK'); port = $script:VIDPORT; jar = $script:VIDJAR; msg = $script:VIDRES; url = "http://127.0.0.1:$($script:VIDPORT)/stream" }
                }
                '/api/info' { Send-Json $ctx (Get-Info $serial) }
                '/api/stats' { Send-Json $ctx (Get-Stats $serial) }
                '/api/apps' { Send-Json $ctx @{ apps = @(Get-Apps $serial $q['kind']) } }
                '/api/scan' {
                    $found = @(Find-Boxes $serial)
                    $res = @()
                    foreach ($ip in $found) {
                        $serialTry = "$ip`:5555"
                        $null = Adb @('connect', $serialTry) -sec 15
                        $res += [pscustomobject]@{ ip = $ip; serial = $serialTry }
                        Save-Device $serialTry
                    }
                    Send-Json $ctx @{ found = $res; devices = @(Get-Devices) }
                }
                '/api/icon' {
                    # 只发本地缓存，绝不在请求里拉 APK（那会把整个服务卡死）
                    $pkg = $q['pkg']
                    $f = ''
                    if ($pkg -match '^[A-Za-z0-9_.]+$') {
                        foreach ($e in @('.png', '.webp')) {
                            $hit = Join-Path $script:ICONDIR ($pkg + $e)
                            if (Test-Path $hit) { $f = $hit; break }
                        }
                    }
                    if (-not $f) {
                        $ctx.Response.StatusCode = 404
                        $ctx.Response.Close()
                        break
                    }
                    $ct = if ($f -match '\.webp$') { 'image/webp' } else { 'image/png' }
                    $ctx.Response.Headers['Cache-Control'] = 'max-age=86400'
                    Send-Bytes $ctx ([System.IO.File]::ReadAllBytes($f)) 200 $ct
                }
                '/api/icon_state' {
                    $pkg = $q['pkg']
                    Send-Json $ctx @{ pkg = $pkg; have = (Test-IconHave $pkg); skip = (Test-IconSkip $pkg) }
                }
                '/api/export_apk' {
                    $pkg = $q['pkg']
                    $ap = Get-ApkPath $serial $pkg
                    if (-not $ap) { Send-Json $ctx @{ error = 'apk not found' } 404; break }
                    $b = Adb @('-s', $serial, 'exec-out', 'cat', $ap) -sec 300 -Raw
                    Send-Bytes $ctx $b 200 'application/vnd.android.package-archive' ("$pkg.apk")
                }
                '/api/screenshot' {
                    $fmt = $q['fmt']
                    if ($fmt -eq 'jpeg' -or $fmt -eq 'jpg') {
                        $qty = 72; if ($q['quality']) { $qty = [int]$q['quality'] }
                        if ($qty -lt 30 -or $qty -gt 95) { $qty = 72 }
                        $mw = 0; if ($q['maxw']) { $mw = [int]$q['maxw'] }
                        # 快路：这台盒子 screencap（不加 -p）直接吐 JPEG，0.9 秒一帧
                        $jpg = $null
                        try {
                            $raw = Adb @('-s', $serial, 'exec-out', 'screencap') -sec 30 -Raw
                            if ($raw -and $raw.Length -gt 20000) { $jpg = Crop-Jpeg $raw }
                            if (-not $jpg -and $raw -and $raw.Length -gt 100000) { $jpg = [RawImg]::ToJpeg($raw, $qty, $mw) }
                        } catch {}
                        if ($jpg -and $jpg.Length -gt 1000) {
                            # 盒子给的是高质量 JPEG（约 500KB），本机再压一道到 100KB 左右，省带宽也更流畅
                            $small = Png-To-Jpeg $jpg $qty $mw
                            if ($small -and $small.Length -gt 1000 -and $small.Length -lt $jpg.Length) { $jpg = $small }
                            $ctx.Response.Headers['X-Frame'] = 'jpeg-fast'
                            Send-Bytes $ctx $jpg 200 'image/jpeg'
                        }
                        else {
                            # 慢路兜底：老办法 PNG
                            $png = Adb @('-s', $serial, 'exec-out', 'screencap', '-p') -sec 30 -Raw
                            $png = Crop-Png $png
                            $jpg2 = Png-To-Jpeg $png $qty $mw
                            if ($jpg2 -and $jpg2.Length -gt 100) { Send-Bytes $ctx $jpg2 200 'image/jpeg' }
                            else { Send-Bytes $ctx $png 200 'image/png' }
                        }
                    } else {
                        $png = Adb @('-s', $serial, 'exec-out', 'screencap', '-p') -sec 30 -Raw
                        Send-Bytes $ctx (Crop-Png $png) 200 'image/png'
                    }
                }
                '/api/pull' {
                    $p = $q['path']
                    $b = Adb @('-s', $serial, 'exec-out', 'cat', $p) -sec 120 -Raw
                    Send-Bytes $ctx $b 200 'application/octet-stream' ([System.IO.Path]::GetFileName($p))
                }
                '/api/ls' {
                    $p = $q['path']; if (-not $p) { $p = '/sdcard' }
                    Send-Json $ctx @{ raw = (Sh $serial "ls -l $p") }
                }
                '/api/backup_dir' {
                    $dir = Join-Path $HERE ('备份\' + (Get-Date -Format 'yyyyMMdd-HHmm'))
                    Send-Json $ctx @{ dir = $dir }
                }
                default { Send-Json $ctx @{ error = 'not found' } 404 }
            }
        } elseif ($req.HttpMethod -eq 'POST') {
            $body = Read-Body $ctx
            switch ($path) {
                '/api/connect' {
                    $ip = $q['ip']
                    $port = $q['port']; if (-not $port) { $port = '5555' }
                    if (-not $ip) { Send-Json $ctx @{ result = 'ERR: no ip' }; break }
                    $r = Adb @('connect', "$ip`:$port") -sec 20
                    if ($r -match 'connected') { Save-Device "$ip`:$port" }
                    Send-Json $ctx @{ result = $r; devices = @(Get-Devices) }
                }
                '/api/disconnect' {
                    $ip = $q['ip']
                    if (-not $ip) { Send-Json $ctx @{ result = 'ERR: no ip' } } else { Send-Json $ctx @{ result = (Adb @('disconnect', $ip)) } }
                }
                '/api/key' {
                    $code = $q['code']
                    if ($script:KEYS.ContainsKey($code)) { $code = $script:KEYS[$code] }
                    Send-Json $ctx @{ result = (Send-Sh $serial "input keyevent $code") }
                }
                '/api/text' {
                    $t = $q['text']
                    if (-not $t) { $t = [System.Text.Encoding]::UTF8.GetString($body) }
                    $t = $t.Replace(' ', '%s').Replace("'", '')
                    Send-Json $ctx @{ result = (Send-Sh $serial "input text '$t'") }
                }
                '/api/shell' {
                    $c = $q['cmd']
                    if (-not $c) { $c = [System.Text.Encoding]::UTF8.GetString($body) }
                    Send-Json $ctx @{ result = (Sh $serial $c 60) }
                }
                '/api/app_action' { Send-Json $ctx @{ result = (App-Action $serial $q['pkg'] $q['action']) } }
                '/api/app_start' { Send-Json $ctx @{ result = (Start-App $serial $q['pkg']) } }
                '/api/batch_uninstall' {
                    $pkgs = ($q['pkgs'] -split ',') | Where-Object { $_ }
                    $lines = @()
                    foreach ($p in $pkgs) { $lines += ($p + ' → ' + (Sh $serial "pm uninstall --user 0 $p" 40)) }
                    Send-Json $ctx @{ result = ($lines -join "`n") }
                }
                '/api/install' {
                    $name = [System.IO.Path]::GetFileName($q['name'])
                    if (-not $name) { $name = 'app.apk' }
                    $tmp = Join-Path $env:TEMP $name
                    [System.IO.File]::WriteAllBytes($tmp, $body)
                    $r = Adb @('-s', $serial, 'install', '-r', '-d', $tmp) -sec 300
                    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
                    Send-Json $ctx @{ result = $r }
                }
                '/api/push' {
                    $dir = $q['path']; if (-not $dir) { $dir = '/sdcard/Download/' }
                    if (-not $dir.EndsWith('/')) { $dir = $dir.TrimEnd('/') + '/' }
                    $name = [System.IO.Path]::GetFileName($q['name'])
                    if (-not $name) { $name = 'file.bin' }
                    $tmp = Join-Path $env:TEMP $name
                    [System.IO.File]::WriteAllBytes($tmp, $body)
                    $r = Adb @('-s', $serial, 'push', $tmp, "$dir$name") -sec 300
                    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
                    Send-Json $ctx @{ result = $r }
                }
                '/api/icons_fix' {
                    $pkg = $q['pkg']
                    if (-not $pkg) { Send-Json $ctx @{ ok = $false; err = 'no pkg' }; break }
                    if (Test-IconHave $pkg) { Send-Json $ctx @{ have = $true }; break }
                    if (Test-IconSkip $pkg) { Send-Json $ctx @{ skip = $true }; break }
                    if ($script:ICONJOB -and -not $script:ICONJOB.HasExited) { Send-Json $ctx @{ busy = $true }; break }
                    $tool = Join-Path $HERE 'tools\取图标.ps1'
                    if (-not (Test-Path $tool)) { Send-Json $ctx @{ err = '缺 tools\取图标.ps1' }; break }
                    try {
                        $script:ICONJOB = Start-Process powershell -ArgumentList @(
                            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', $tool,
                            '-Serial', $serial, '-Pkg', $pkg, '-Adb', $script:ADB, '-Dir', $script:ICONDIR
                        ) -PassThru
                        Send-Json $ctx @{ started = $true; pkg = $pkg }
                    } catch { Send-Json $ctx @{ err = $_.Exception.Message } }
                }
                '/api/icon_state' {
                    $pkg = $q['pkg']
                    Send-Json $ctx @{ pkg = $pkg; have = (Test-IconHave $pkg); skip = (Test-IconSkip $pkg) }
                }
                '/api/cleanup' {
                    $before = ((Sh $serial 'df /data | tail -1' 20) -split "\s+")
                    $null = Sh $serial 'pm trim-caches 4096M' 60
                    $null = Sh $serial 'rm -f /data/local/tmp/scrcpy-server.jar' 20
                    $null = Sh $serial 'rm -f /data/local/tmp/*.log /data/local/tmp/*.txt /data/local/tmp/*.apk' 20
                    $null = Sh $serial 'rm -rf /sdcard/Android/data/*/cache/* 2>/dev/null' 40
                    $null = Sh $serial 'am kill-all' 20
                    $null = Sh $serial 'sync' 20
                    $after = ((Sh $serial 'df /data | tail -1' 20) -split "\s+")
                    $b1 = ''; $b2 = ''
                    if ($before.Count -ge 4) { $b1 = "可用 $($before[3]) / 共 $($before[1])" }
                    if ($after.Count -ge 4) { $b2 = "可用 $($after[3]) / 共 $($after[1])" }
                    Send-Json $ctx @{ ok = $true; before = $b1; after = $b2 }
                }
                '/api/optimize' {
                    $a = Sh $serial 'pm trim-caches 999G' 60
                    $b = Sh $serial 'am kill-all' 20
                    $lines = @('清理应用缓存：' + $(if ($a) { $a } else { '已执行' }))
                    $lines += '结束后台进程：' + $(if ($b) { $b } else { '已执行' })
                    Send-Json $ctx @{ result = ($lines -join "`n") }
                }
                '/api/open_dir' {
                    $dir = $q['dir']
                    if ($dir -and (Test-Path $dir)) { Start-Process explorer.exe $dir; Send-Json $ctx @{ ok = $true } }
                    else { Send-Json $ctx @{ ok = $false; err = '目录不存在' } }
                }
                '/api/backup_one' {
                    $pkg = $q['pkg']
                    $dir = $q['dir']
                    if (-not $pkg) { Send-Json $ctx @{ ok = $false; err = 'no pkg' }; break }
                    if (-not $dir) { $dir = Join-Path $HERE ('备份\' + (Get-Date -Format 'yyyyMMdd-HHmm')) }
                    if (-not (Test-Path $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }
                    $ap = Get-ApkPath $serial $pkg
                    if (-not $ap) { Send-Json $ctx @{ ok = $false; pkg = $pkg; err = 'APK 路径取不到（可能是系统应用或受限）' }; break }
                    $outf = Join-Path $dir ("$pkg.apk")
                    $r = Adb @('-s', $serial, 'pull', $ap, $outf) -sec 300
                    if (Test-Path $outf) {
                        Send-Json $ctx @{ ok = $true; pkg = $pkg; file = $outf; size = (Get-Item $outf).Length; dir = $dir }
                    } else {
                        Send-Json $ctx @{ ok = $false; pkg = $pkg; err = $r; dir = $dir }
                    }
                }
                '/api/scrcpy' {
                    if (Test-Path $script:SCRCPY) {
                        if ($serial) { Start-Process $script:SCRCPY -ArgumentList @('-s', $serial) } else { Start-Process $script:SCRCPY }
                        Send-Json $ctx @{ result = 'QtScrcpy launched' }
                    } else { Send-Json $ctx @{ result = 'ERR: 没找到 QtScrcpy（投屏工具没装），其它功能不受影响' } }
                }
                default {
                    $c = [System.Text.Encoding]::UTF8.GetString($body)
                    Send-Json $ctx @{ result = (Sh $serial $c 60) }
                }
            }
        } else { Send-Json $ctx @{ error = 'method' } 405 }
    } catch {
        try { Send-Json $ctx @{ error = $_.Exception.Message } 500 } catch {}
    }
}
$listener.Stop()
