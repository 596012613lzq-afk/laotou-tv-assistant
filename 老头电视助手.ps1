# 老头电视助手 · 托盘启动器
# 作用：后台拉起 server.ps1，并在右下角常驻托盘图标（双击打开面板，右键退出）
param([switch]$NoBrowser)

$ErrorActionPreference = 'SilentlyContinue'
$HERE = Split-Path -Parent $MyInvocation.MyCommand.Path
$SERVER = Join-Path $HERE 'server.ps1'
$URL = 'http://127.0.0.1:8770/'
$LOGF = Join-Path $HERE 'launcher.log'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# 只允许一个托盘实例
$script:MUTEX = New-Object System.Threading.Mutex($false, 'Global\LaoTouTVAssistantTray')
$gotIt = $false
try { $gotIt = $script:MUTEX.WaitOne(0) } catch { $gotIt = $true }
if (-not $gotIt) { exit }

function Log([string]$m) {
    try { Add-Content -LiteralPath $LOGF -Value ("[{0}] {1}" -f (Get-Date -Format 'MM-dd HH:mm:ss'), $m) -Encoding UTF8 } catch {}
}

function Test-Server {
    try { $null = Invoke-WebRequest ($URL + 'api/devices') -UseBasicParsing -TimeoutSec 3; return $true } catch { return $false }
}

function Start-Server {
    $running = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.CommandLine -match 'server\.ps1' }
    if ($running) { Log 'server 已在运行'; return }
    Start-Process powershell -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', $SERVER
    Log 'server 已拉起'
    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep -Milliseconds 500
        if (Test-Server) { return }
    }
}

function Open-Panel {
    if (-not (Test-Server)) {
        Start-Server
        # 等服务真正可用再开页面，避免打开就是“无法连接”
        for ($i = 0; $i -lt 60; $i++) {
            if (Test-Server) { break }
            Start-Sleep -Milliseconds 500
        }
    }
    Start-Process $URL
}

# —— 画一个托盘图标：渐变圆角方块 + "老"字 ——
function New-TrayIcon {
    # 优先用 icons\app.ico（多尺寸，自带 16/24/32/48…）
    $icoPath = Join-Path $HERE 'icons\app.ico'
    if (Test-Path -LiteralPath $icoPath) {
        try { return New-Object System.Drawing.Icon ($icoPath, 32, 32) } catch { }
    }
    $bmp = New-Object System.Drawing.Bitmap 32, 32
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.TextRenderingHint = 'AntiAliasGridFit'
    $rect = New-Object System.Drawing.Rectangle 1, 1, 30, 30
    $brush = New-Object System.Drawing.Drawing2D.LinearGradientBrush $rect, ([System.Drawing.Color]::FromArgb(91, 140, 255)), ([System.Drawing.Color]::FromArgb(139, 92, 246)), 45
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $r = 8
    $path.AddArc(1, 1, $r, $r, 180, 90)
    $path.AddArc(31 - $r, 1, $r, $r, 270, 90)
    $path.AddArc(31 - $r, 31 - $r, $r, $r, 0, 90)
    $path.AddArc(1, 31 - $r, $r, $r, 90, 90)
    $path.CloseFigure()
    $g.FillPath($brush, $path)
    $font = New-Object System.Drawing.Font 'Microsoft YaHei', 15, ([System.Drawing.FontStyle]::Bold), ([System.Drawing.GraphicsUnit]::Pixel)
    $sf = New-Object System.Drawing.StringFormat
    $sf.Alignment = 'Center'
    $sf.LineAlignment = 'Center'
    $g.DrawString('老', $font, [System.Drawing.Brushes]::White, (New-Object System.Drawing.RectangleF 0, 0, 32, 33), $sf)
    $g.Dispose()
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

$ni = New-Object System.Windows.Forms.NotifyIcon
$ni.Icon = New-TrayIcon
$ni.Text = '老头电视助手'
$ni.Visible = $true

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miOpen = $menu.Items.Add('打开面板')
$miOpen.Font = New-Object System.Drawing.Font 'Microsoft YaHei', 9, ([System.Drawing.FontStyle]::Bold)
$miLan = $menu.Items.Add('复制手机访问地址')
$miRestart = $menu.Items.Add('重启服务')
$miFolder = $menu.Items.Add('打开程序文件夹')
$null = $menu.Items.Add('-')
$miExit = $menu.Items.Add('退出（停止服务）')

$miOpen.add_Click({ Open-Panel })
$miLan.add_Click({
        try {
            $lan = (Invoke-WebRequest ($URL + 'api/lan') -UseBasicParsing -TimeoutSec 3).Content | ConvertFrom-Json
            if ($lan.url) { Set-Clipboard -Value $lan.url; $ni.ShowBalloonTip(3000, '已复制', $lan.url, 'None') }
            else { $ni.ShowBalloonTip(3000, '拿不到地址', '服务可能没起来', 'Warning') }
        } catch { $ni.ShowBalloonTip(3000, '拿不到地址', '服务可能没起来', 'Warning') }
    })
$miRestart.add_Click({
        Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
            Where-Object { $_.CommandLine -match 'server\.ps1' } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
        Start-Sleep -Seconds 2
        Start-Server
        $ni.ShowBalloonTip(3000, '老头电视助手', '服务已重启', 'None')
    })
$miFolder.add_Click({ Start-Process explorer.exe $HERE })
$miExit.add_Click({
        $r = [System.Windows.Forms.MessageBox]::Show(
            "退出会连服务一起停掉，网页就打不开了（再看电视需要重新启动）。`n`n只是想关掉网页？关浏览器标签就行，不用退出。`n`n确定退出吗？",
            '老头电视助手', 'YesNo', 'Question')
        if ($r -ne 'Yes') { return }
        $ni.Visible = $false
        Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
            Where-Object { $_.CommandLine -match 'server\.ps1' } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
        Log '托盘退出'
        [System.Windows.Forms.Application]::Exit()
        $script:QUIT = $true
    })
$ni.ContextMenuStrip = $menu
$ni.add_MouseDoubleClick({ Open-Panel })

Start-Server
$ni.ShowBalloonTip(3500, '老头电视助手已在后台', '双击托盘图标打开面板；右键有更多菜单', 'None')
Log '托盘启动完成'

$script:QUIT = $false
while (-not $script:QUIT) {
    [System.Windows.Forms.Application]::DoEvents()
    Start-Sleep -Milliseconds 150
}
$ni.Dispose()
