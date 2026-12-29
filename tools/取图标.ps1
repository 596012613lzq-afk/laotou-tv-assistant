param(
    [Parameter(Mandatory = $true)][string]$Serial,
    [Parameter(Mandatory = $true)][string]$Pkg,
    [Parameter(Mandatory = $true)][string]$Adb,
    [Parameter(Mandatory = $true)][string]$Dir
)
# 单独拉一个包的图标：主服务不阻塞，由这个进程在后台跑
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression | Out-Null
Add-Type -AssemblyName System.IO.Compression.FileSystem | Out-Null
Add-Type -AssemblyName System.Drawing | Out-Null

$skipFile = Join-Path $Dir '_skip.txt'
$logFile = Join-Path $Dir '_job.log'
function WLog($m) {
    try { ((Get-Date -Format 'HH:mm:ss') + ' ' + $Pkg + ' ' + $m) | Add-Content -Path $logFile -Encoding UTF8 } catch {}
}

try {
    foreach ($e in @('.png', '.webp')) {
        if (Test-Path (Join-Path $Dir ($Pkg + $e))) { WLog '已有图标，跳过'; exit 0 }
    }

    $r = & $Adb -s $Serial shell "pm path $Pkg" 2>$null
    $ap = ''
    foreach ($l in ($r -split "`r?`n")) { if ($l -like 'package:*') { $ap = $l.Substring(8).Trim(); break } }
    if (-not $ap) { WLog '取不到 APK 路径'; exit 1 }

    $tmp = Join-Path $env:TEMP ('icon_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.apk')
    & $Adb -s $Serial pull $ap $tmp 2>$null | Out-Null
    if (-not (Test-Path $tmp)) { WLog '拉取 APK 失败'; exit 1 }
    $size = (Get-Item $tmp).Length
    WLog "APK $([math]::Round($size/1MB,1))MB"

    $zip = [System.IO.Compression.ZipFile]::OpenRead($tmp)
    $best = $null; $bestScore = -1
    $sq = $null; $sqLen = 0; $any = $null; $anyLen = 0
    try {
        foreach ($en in $zip.Entries) {
            $n = $en.FullName
            if ($n -match '^(assets|META-INF|lib|kotlin)/') { continue }
            if ($n -notmatch '\.(png|webp)$') { continue }
            if ($n -match '\.9\.png$') { continue }
            if ($en.Length -gt $anyLen -and $en.Length -lt 3145728) { $anyLen = $en.Length; $any = $en }

            $ln = $n.ToLower(); $score = 0
            if ($ln -match 'ic_launcher') { $score += 100 }
            elseif ($ln -match 'launcher') { $score += 60 }
            if ($ln -match 'icon') { $score += 30 }
            if ($ln -match 'logo') { $score += 20 }
            if ($ln -match 'background|foreground|banner|ad_|rating|qrcode|search|splash|bg_') { $score -= 40 }
            if ($score -gt $bestScore) { $bestScore = $score; $best = $en }

            if ($n -match '\.png$' -and $en.Length -gt 1200) {
                $s = $en.Open(); $ms = New-Object System.IO.MemoryStream
                $s.CopyTo($ms); $s.Close()
                $buf = $ms.ToArray(); $ms.Dispose()
                if ($buf.Length -gt 24 -and $buf[0] -eq 0x89) {
                    $w = ([int]$buf[16] * 16777216) + ([int]$buf[17] * 65536) + ([int]$buf[18] * 256) + [int]$buf[19]
                    $h = ([int]$buf[20] * 16777216) + ([int]$buf[21] * 65536) + ([int]$buf[22] * 256) + [int]$buf[23]
                    if ($w -ge 64 -and $h -ge 64 -and $w -le 2048 -and $h -le 2048) {
                        $ratio = [math]::Max($w, $h) / [math]::Min($w, $h)
                        if ($ratio -le 1.12 -and $en.Length -gt $sqLen) { $sqLen = $en.Length; $sq = $en }
                    }
                }
            }
        }
        $pick = $null
        if ($sq) { $pick = $sq }
        elseif ($best -and $bestScore -ge 1) { $pick = $best }
        elseif ($any) { $pick = $any }
        if (-not $pick) {
            WLog 'APK 里没有合适的图'
            $Pkg | Add-Content -Path $skipFile -Encoding UTF8
            exit 1
        }
        $ext = if ($pick.FullName -match '\.webp$') { '.webp' } else { '.png' }
        $outP = Join-Path $Dir ($Pkg + $ext)
        $in = $pick.Open()
        $out = [System.IO.File]::Create($outP)
        $in.CopyTo($out)
        $out.Close(); $in.Close()
        WLog ('完成 ' + $pick.FullName + ' → ' + $ext)
    }
    finally { $zip.Dispose(); Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
}
catch {
    WLog ('异常: ' + $_.Exception.Message)
    exit 1
}
