# GuiReady 内置 TUI 监控（scm-top）
#
# 为什么要有内置版：Server Core 上 btop / glances 都不是系统自带，而它们的 choco 包要从
# GitHub 下载 —— 受限网络里会因证书/代理失败（实测 172.26.154.134：choco 包源可访问，
# github.com 的 TLS 校验失败）。内置版只依赖系统自带的 Get-Counter / CIM，零依赖、离线可用。
#
# 独立运行：双击同目录的 scm-top.cmd，或 powershell -NoProfile -ExecutionPolicy Bypass -File scm-top.ps1
# 可选参数：-IntervalSec 2（刷新间隔，秒）；-Ascii（强制 ASCII 边框，老终端用）
# 退出：按 q 或 Esc。按 a 打开关于页（作者 / 官网 / 版本）。

param([int]$IntervalSec = 2, [switch]$Ascii)

$Version  = 'v2.0.0'
$Author   = 'mmm'
$HomePage = 'https://server-core-mananger.github.io/projects/scm-top/'

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
try { [Console]::CursorVisible = $false } catch { }

# ---- 外观模式：默认 Unicode 单线边框，检测不到时自动回退 ASCII ----
$script:AsciiMode = $Ascii.IsPresent
if (-not $script:AsciiMode) {
    try {
        if ([Console]::OutputEncoding.CodePage -ne 65001) { $script:AsciiMode = $true }
    } catch { $script:AsciiMode = $true }
}
if (-not $script:AsciiMode -and [Environment]::OSVersion.Version.Major -lt 10) { $script:AsciiMode = $true }

$script:VtOk = $false
try { $script:VtOk = [bool]$Host.UI.SupportsVirtualTerminal } catch { }

if ($script:AsciiMode) {
    $script:Ch = @{ TL = '+'; TR = '+'; BL = '+'; BR = '+'; H = '-'; V = '|'; LT = '+'; RT = '+'; Full = '#'; Empty = '-'; Sep = '|'; Up = '^'; Down = 'v' }
} else {
    $script:Ch = @{ TL = [string][char]0x250C; TR = [string][char]0x2510; BL = [string][char]0x2514; BR = [string][char]0x2518
                    H = [string][char]0x2500; V = [string][char]0x2502; LT = [string][char]0x251C; RT = [string][char]0x2524
                    Full = [string][char]0x2588; Empty = [string][char]0x2591; Sep = [string][char]0x00B7
                    Up = [string][char]0x2191; Down = [string][char]0x2193 }
}

function Get-ColorByPercent {
    param([double]$Percent)
    if ($Percent -ge 90) { return 'Red' }
    if ($Percent -ge 70) { return 'Yellow' }
    return 'Green'
}

function Get-CpuSamples {
    # 优先用 CIM 格式化性能类：与 Get-Counter 同源、能拿到每个核心，且不需要 1 秒采样等待
    $r = [pscustomobject]@{ Total = $null; Cores = @(); Source = '' }
    try {
        $cores = @()
        foreach ($s in @(Get-CimInstance -ClassName Win32_PerfFormattedData_PerfOS_Processor -ErrorAction Stop)) {
            $inst = [string]$s.Name
            $val  = [Math]::Round([double]$s.PercentProcessorTime, 1)
            if ($inst -eq '_Total') { $r.Total = $val }
            elseif ($inst -match '^\d+$') { $cores += [pscustomobject]@{ Index = [int]$inst; Percent = $val } }
        }
        $r.Cores  = @($cores | Sort-Object -Property Index)
        $r.Source = 'CIM 性能计数器'
        if ($null -ne $r.Total) { return $r }
    } catch { }

    try {
        $c = Get-Counter '\Processor(*)\% Processor Time' -ErrorAction Stop
        $cores = @()
        foreach ($s in @($c.CounterSamples)) {
            $inst = [string]$s.InstanceName
            $val  = [Math]::Round([double]$s.CookedValue, 1)
            if ($inst -eq '_Total') { $r.Total = $val }
            elseif ($inst -match '^\d+$') { $cores += [pscustomobject]@{ Index = [int]$inst; Percent = $val } }
        }
        $r.Cores  = @($cores | Sort-Object -Property Index)
        $r.Source = 'Get-Counter'
        if ($null -ne $r.Total) { return $r }
    } catch { }

    try {
        $lp = @(Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -ExpandProperty LoadPercentage)
        $vals = @($lp | Where-Object { $null -ne $_ })
        if ($vals.Count -gt 0) {
            $r.Total  = [Math]::Round((($vals | Measure-Object -Average).Average), 1)
            $r.Source = 'CIM（估算）'
        }
    } catch { }
    return $r
}

function Get-MemoryInfo {
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $totalKb = [double]$os.TotalVisibleMemorySize
        $freeKb  = [double]$os.FreePhysicalMemory
        $usedKb  = $totalKb - $freeKb
        return [pscustomobject]@{
            TotalGB = [Math]::Round($totalKb / 1MB, 1)
            UsedGB  = [Math]::Round($usedKb / 1MB, 1)
            Percent = $(if ($totalKb -gt 0) { [Math]::Round($usedKb / $totalKb * 100, 1) } else { 0 })
        }
    } catch { return $null }
}

function Get-DiskInfo {
    $out = @()
    try {
        foreach ($d in @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop)) {
            $size = [double]$d.Size
            $free = [double]$d.FreeSpace
            if ($size -le 0) { continue }
            $out += [pscustomobject]@{
                Name    = [string]$d.DeviceID
                TotalGB = [Math]::Round($size / 1GB, 1)
                FreeGB  = [Math]::Round($free / 1GB, 1)
                Percent = [Math]::Round(($size - $free) / $size * 100, 1)
            }
        }
    } catch { }
    return @($out)
}

function Get-GpuInfo {
    # 用 CIM 格式化性能类：不受系统语言影响，且不需要额外组件
    $r = [pscustomobject]@{
        Available  = $false
        Name       = ''
        Engines    = @()
        MemUsedMB  = $null
        MemTotalMB = $null
    }

    $sums = @{}
    try {
        foreach ($i in @(Get-CimInstance -ClassName Win32_PerfFormattedData_GPUPerformanceCounters_GPUEngine -ErrorAction Stop)) {
            $n = [string]$i.Name
            if ($n -notmatch 'engtype_([A-Za-z0-9]+)$') { continue }
            $type = $Matches[1]
            $pct = 0.0
            try { $pct = [double]$i.UtilizationPercentage } catch { }
            if (-not $sums.ContainsKey($type)) { $sums[$type] = 0.0 }
            $sums[$type] = $sums[$type] + $pct
        }
    } catch { }

    if ($sums.Count -gt 0) {
        $r.Available = $true
        $order  = @('3D', 'Copy', 'VideoDecode', 'VideoEncode', 'VideoProcessing', 'Compute')
        $labels = @{ '3D' = '3D'; 'Copy' = '复制'; 'VideoDecode' = '解码'; 'VideoEncode' = '编码'; 'VideoProcessing' = '处理'; 'Compute' = '计算' }
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($t in $order) {
            if ($sums.ContainsKey($t)) {
                $list.Add([pscustomobject]@{ Type = $t; Label = $labels[$t]; Percent = [Math]::Min(100.0, [Math]::Round([double]$sums[$t], 1)) })
            }
        }
        foreach ($t in @($sums.Keys | Sort-Object)) {
            if ($order -notcontains $t) {
                $list.Add([pscustomobject]@{ Type = $t; Label = $t; Percent = [Math]::Min(100.0, [Math]::Round([double]$sums[$t], 1)) })
            }
        }
        $r.Engines = $list.ToArray()
    }

    try {
        $am = @(Get-CimInstance -ClassName Win32_PerfFormattedData_GPUPerformanceCounters_GPUAdapterMemory -ErrorAction Stop | Select-Object -First 1)
        if ($am.Count -gt 0) {
            $r.MemUsedMB = [Math]::Round([double]$am[0].DedicatedUsage / 1MB, 0)
            $r.Available = $true
        }
    } catch { }

    # 显卡型号与总显存几乎不变，缓存 60 秒，避免每帧都查 Win32_VideoController
    $needStatic = $true
    if ($null -ne $script:GpuStaticCache) {
        if (((Get-Date) - $script:GpuStaticCache.At).TotalSeconds -lt 60) { $needStatic = $false }
    }
    if ($needStatic) {
        $sName = ''; $sRam = $null
        try {
            foreach ($v in @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop)) {
                $vn = [string]$v.Name
                if ($vn -match 'Basic Display|Remote Display|标准 VGA|Microsoft Basic') { continue }
                $sName = $vn
                if ($null -ne $v.AdapterRAM -and [double]$v.AdapterRAM -gt 0) {
                    $sRam = [Math]::Round([double]$v.AdapterRAM / 1MB, 0)
                }
                break
            }
        } catch { }
        $script:GpuStaticCache = [pscustomobject]@{ Name = $sName; MemTotalMB = $sRam; At = (Get-Date) }
    }
    $r.Name = $script:GpuStaticCache.Name
    $r.MemTotalMB = $script:GpuStaticCache.MemTotalMB

    # AdapterRAM 有 32 位截断问题，总量明显小于已用时按未知处理
    if ($null -ne $r.MemUsedMB -and $null -ne $r.MemTotalMB -and $r.MemTotalMB -lt $r.MemUsedMB) { $r.MemTotalMB = $null }
    return $r
}

function Get-NetworkInfo {
    $out = @()
    try {
        foreach ($i in @(Get-CimInstance -ClassName Win32_PerfFormattedData_Tcpip_NetworkInterface -ErrorAction Stop)) {
            $name = [string]$i.Name
            if ($name -match 'Loopback|isatap|Teredo|Pseudo') { continue }
            $bw = 0.0; $rx = 0.0; $tx = 0.0
            try { $bw = [double]$i.CurrentBandwidth } catch { }
            try { $rx = [double]$i.BytesReceivedPerSec } catch { }
            try { $tx = [double]$i.BytesSentPerSec } catch { }
            if ($bw -le 0 -and $rx -le 0 -and $tx -le 0) { continue }
            $out += [pscustomobject]@{ Name = $name; RxBps = $rx; TxBps = $tx; BandwidthBps = $bw }
        }
    } catch { }
    return @($out | Sort-Object -Property RxBps -Descending)
}

# ============================ TUI 渲染层 ============================

# OSC 8 超链接不算显示宽度，测量前先剥掉
$script:OscRe = [regex](([string][char]27) + '\]8;;[^' + ([string][char]27) + ']*' + ([string][char]27) + '\\')

function Get-CellWidth {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return 0 }
    $Text = $script:OscRe.Replace($Text, '')
    $w = 0
    foreach ($ch in $Text.ToCharArray()) {
        $c = [int]$ch
        if (($c -ge 0x1100 -and $c -le 0x115F) -or
            ($c -ge 0x2E80 -and $c -le 0xA4CF) -or
            ($c -ge 0xAC00 -and $c -le 0xD7A3) -or
            ($c -ge 0xF900 -and $c -le 0xFAFF) -or
            ($c -ge 0xFE30 -and $c -le 0xFE6F) -or
            ($c -ge 0xFF00 -and $c -le 0xFF60) -or
            ($c -ge 0xFFE0 -and $c -le 0xFFE6) -or
            ($c -ge 0x20000 -and $c -le 0x3FFFD)) { $w += 2 }
        else { $w += 1 }
    }
    return $w
}

function Get-SegWidth {
    param($Segments)
    $w = 0
    foreach ($s in $Segments) { $w += Get-CellWidth ([string]$s.t) }
    return $w
}

function Trim-Segments {
    param($Segments, [int]$MaxWidth)
    $out = New-Object System.Collections.Generic.List[object]
    if ($null -eq $Segments) { return ,($out.ToArray()) }
    $used = 0
    foreach ($s in $Segments) {
        if ($used -ge $MaxWidth) { break }
        $t = [string]$s.t
        if ([string]::IsNullOrEmpty($t)) { continue }
        $remain = $MaxWidth - $used
        $w = Get-CellWidth $t
        if ($w -le $remain) { $out.Add($s); $used += $w; continue }
        if ($t.IndexOf([char]27) -ge 0) { break }
        $sb = New-Object System.Text.StringBuilder
        $cw = 0
        foreach ($ch in $t.ToCharArray()) {
            $chw = Get-CellWidth ([string]$ch)
            if ($cw + $chw -gt $remain) { break }
            [void]$sb.Append($ch)
            $cw += $chw
        }
        if ($cw -lt $remain) { [void]$sb.Append(' ', ($remain - $cw)) }
        $out.Add(@{ t = $sb.ToString(); c = $s.c })
        $used = $MaxWidth
        break
    }
    return ,($out.ToArray())
}

function Format-Rate {
    param([double]$BytesPerSec)
    if ($BytesPerSec -lt 0) { $BytesPerSec = 0 }
    if ($BytesPerSec -lt 1KB) { return ('{0:0} B/s' -f $BytesPerSec) }
    if ($BytesPerSec -lt 1MB) { return ('{0:0.0} KB/s' -f ($BytesPerSec / 1KB)) }
    if ($BytesPerSec -lt 1GB) { return ('{0:0.0} MB/s' -f ($BytesPerSec / 1MB)) }
    return ('{0:0.00} GB/s' -f ($BytesPerSec / 1GB))
}

function Limit-Text {
    # 按显示宽度截断，保证中文设备名不会把同一行的其他数值挤掉
    param([string]$Text, [int]$MaxWidth)
    if ([string]::IsNullOrEmpty($Text) -or $MaxWidth -le 0) { return '' }
    if ((Get-CellWidth $Text) -le $MaxWidth) { return $Text }
    $segs = Trim-Segments -Segments @(@{ t = $Text; c = 'Gray' }) -MaxWidth $MaxWidth
    if (@($segs).Count -gt 0) { return ([string]@($segs)[0].t).TrimEnd() }
    return ''
}

function Write-Row {
    param([int]$Row, $Segments, [int]$Width)
    try { [Console]::SetCursorPosition(0, $script:OriginTop + $Row) } catch { return }
    $used = 0
    foreach ($s in $Segments) {
        $t = [string]$s.t
        if ($t.Length -eq 0) { continue }
        try { [Console]::ForegroundColor = [ConsoleColor]$s.c } catch { }
        [Console]::Write($t)
        $used += Get-CellWidth $t
    }
    $pad = $Width - $used
    if ($pad -gt 0) {
        try { [Console]::ForegroundColor = [ConsoleColor]'Gray' } catch { }
        [Console]::Write((' ' * $pad))
    }
}

function Complete-Row {
    param($Segments, [int]$InnerWidth)
    $trimmed = Trim-Segments -Segments $Segments -MaxWidth $InnerWidth
    $used = Get-SegWidth $trimmed
    $out = New-Object System.Collections.Generic.List[object]
    $out.Add(@{ t = $script:Ch.V; c = 'DarkGray' })
    foreach ($s in $trimmed) { $out.Add($s) }
    if ($used -lt $InnerWidth) { $out.Add(@{ t = (' ' * ($InnerWidth - $used)); c = 'Gray' }) }
    $out.Add(@{ t = $script:Ch.V; c = 'DarkGray' })
    return ,($out.ToArray())
}

function New-Frame-Row {
    param([ValidateSet('top', 'sep', 'bottom')][string]$Kind, [string]$Label, [int]$Width, [string]$LabelColor = 'White')
    $ch = $script:Ch
    $left = $ch.TL; $right = $ch.TR
    if ($Kind -eq 'sep') { $left = $ch.LT; $right = $ch.RT }
    elseif ($Kind -eq 'bottom') { $left = $ch.BL; $right = $ch.BR }

    $labelText = ''
    if (-not [string]::IsNullOrEmpty($Label)) {
        $maxLabel = $Width - 5
        if ($maxLabel -lt 0) { $maxLabel = 0 }
        if ((Get-CellWidth $Label) -gt $maxLabel) {
            $Label = Limit-Text -Text $Label -MaxWidth $maxLabel
        }
        if ($Label) { $labelText = ' ' + $Label + ' ' }
    }
    $fill = $Width - 3 - (Get-CellWidth $labelText)
    if ($fill -lt 0) { $fill = 0 }

    $segs = New-Object System.Collections.Generic.List[object]
    $segs.Add(@{ t = $left; c = 'DarkGray' })
    $segs.Add(@{ t = $ch.H; c = 'DarkGray' })
    if ($labelText) { $segs.Add(@{ t = $labelText; c = $LabelColor }) }
    if ($fill -gt 0) { $segs.Add(@{ t = ($ch.H * $fill); c = 'DarkGray' }) }
    $segs.Add(@{ t = $right; c = 'DarkGray' })
    return ,($segs.ToArray())
}

function New-Bar {
    param([double]$Percent, [int]$Width = 20)
    $p = [Math]::Max(0, [Math]::Min(100, $Percent))
    $n = [int][Math]::Round($p / 100.0 * $Width)
    return '[' + ($script:Ch.Full * $n) + ($script:Ch.Empty * ($Width - $n)) + ']'
}

function Get-CardBarWidth {
    param([int]$InnerW)
    if ($InnerW -ge 80) { return 20 }
    if ($InnerW -ge 54) { return 14 }
    return 10
}

function New-Frame-Blank {
    param([int]$InnerWidth)
    $out = New-Object System.Collections.Generic.List[object]
    $out.Add(@{ t = $script:Ch.V; c = 'DarkGray' })
    $out.Add(@{ t = (' ' * $InnerWidth); c = 'Gray' })
    $out.Add(@{ t = $script:Ch.V; c = 'DarkGray' })
    return ,($out.ToArray())
}

function New-CardLines {
    # 生成一张卡片：顶部边框带标题、内容行、底部边框，每行宽度都是 Width
    param([string]$Title, [int]$Width, $BodyRows)
    $ch = $script:Ch
    if ($Width -lt 6) { $Width = 6 }
    $innerW = $Width - 2
    $rows = New-Object System.Collections.Generic.List[object]

    $titleText = ' ' + $Title + ' '
    $fill = $Width - 3 - (Get-CellWidth $titleText)
    if ($fill -lt 0) { $fill = 0 }
    $top = New-Object System.Collections.Generic.List[object]
    $top.Add(@{ t = $ch.TL; c = 'DarkGray' })
    $top.Add(@{ t = $ch.H; c = 'DarkGray' })
    $top.Add(@{ t = $titleText; c = 'Cyan' })
    if ($fill -gt 0) { $top.Add(@{ t = ($ch.H * $fill); c = 'DarkGray' }) }
    $top.Add(@{ t = $ch.TR; c = 'DarkGray' })
    $rows.Add($top.ToArray())

    if ($null -ne $BodyRows) {
        foreach ($segs in @($BodyRows)) {
            $trimmed = Trim-Segments -Segments $segs -MaxWidth $innerW
            $used = Get-SegWidth $trimmed
            $line = New-Object System.Collections.Generic.List[object]
            $line.Add(@{ t = $ch.V; c = 'DarkGray' })
            foreach ($s in $trimmed) { $line.Add($s) }
            if ($used -lt $innerW) { $line.Add(@{ t = (' ' * ($innerW - $used)); c = 'Gray' }) }
            $line.Add(@{ t = $ch.V; c = 'DarkGray' })
            $rows.Add($line.ToArray())
        }
    }

    $bottom = New-Object System.Collections.Generic.List[object]
    $bottom.Add(@{ t = $ch.BL; c = 'DarkGray' })
    $bottom.Add(@{ t = ($ch.H * ($Width - 2)); c = 'DarkGray' })
    $bottom.Add(@{ t = $ch.BR; c = 'DarkGray' })
    $rows.Add($bottom.ToArray())
    return ,($rows.ToArray())
}

function Add-WrappedCard {
    # 把卡片行放进外框：│ + 左边距 + 卡片 + 右边距 + │
    param($Rows, $CardLines)
    $ch = $script:Ch
    foreach ($line in $CardLines) {
        $composed = New-Object System.Collections.Generic.List[object]
        $composed.Add(@{ t = $ch.V; c = 'DarkGray' })
        $composed.Add(@{ t = ' '; c = 'Gray' })
        foreach ($s in $line) { $composed.Add($s) }
        $composed.Add(@{ t = ' '; c = 'Gray' })
        $composed.Add(@{ t = $ch.V; c = 'DarkGray' })
        $Rows.Add($composed.ToArray())
    }
}

function Get-CpuCardBody {
    param($Cpu, $Cores, [int]$Cpr, [int]$InnerW, [int]$BarW)
    $body = New-Object System.Collections.Generic.List[object]

    if ($null -ne $Cpu.Total) {
        $col = Get-ColorByPercent $Cpu.Total
        $body.Add(@(
            @{ t = '  总利用率'; c = 'White' },
            @{ t = ('  {0,5:0.0}%' -f $Cpu.Total); c = $col },
            @{ t = '  '; c = 'Gray' },
            @{ t = (New-Bar -Percent $Cpu.Total -Width $BarW); c = $col },
            @{ t = ('   ' + $Cpu.Source); c = 'DarkGray' }
        ))
    } else {
        $body.Add(@(@{ t = '  不可用（取不到 CPU 计数器）'; c = 'Red' }))
    }

    $list = @($Cores)
    for ($i = 0; $i -lt $list.Count; $i += $Cpr) {
        $segs = New-Object System.Collections.Generic.List[object]
        for ($j = 0; $j -lt $Cpr; $j++) {
            $idx = $i + $j
            if ($idx -ge $list.Count) { continue }
            $core = $list[$idx]
            $cc = Get-ColorByPercent ([double]$core.Percent)
            if ($segs.Count -gt 0) { $segs.Add(@{ t = '   '; c = 'Gray' }) }
            $segs.Add(@{ t = ('  c{0,-3}' -f $core.Index); c = 'DarkGray' })
            $segs.Add(@{ t = (New-Bar -Percent ([double]$core.Percent) -Width 10); c = $cc })
            $segs.Add(@{ t = (' {0,5:0.0}%' -f $core.Percent); c = $cc })
        }
        $body.Add($segs.ToArray())
    }
    return ,($body.ToArray())
}

function Get-MemCardBody {
    param($Mem, [int]$InnerW, [int]$BarW)
    $body = New-Object System.Collections.Generic.List[object]
    if ($null -eq $Mem) {
        $body.Add(@(@{ t = '  不可用'; c = 'Red' }))
        return ,($body.ToArray())
    }
    $col = Get-ColorByPercent $Mem.Percent
    if ($InnerW -ge 58) {
        $body.Add(@(
            @{ t = '  已用'; c = 'White' },
            @{ t = ('  {0,5:0.0} / {1,5:0.0} GB' -f $Mem.UsedGB, $Mem.TotalGB); c = $col },
            @{ t = '  '; c = 'Gray' },
            @{ t = (New-Bar -Percent $Mem.Percent -Width $BarW); c = $col },
            @{ t = ('   {0,5:0.0}%' -f $Mem.Percent); c = $col }
        ))
    } else {
        $body.Add(@(
            @{ t = '  已用'; c = 'White' },
            @{ t = ('  {0:0.0} / {1:0.0} GB' -f $Mem.UsedGB, $Mem.TotalGB); c = $col }
        ))
        $body.Add(@(
            @{ t = '  '; c = 'Gray' },
            @{ t = (New-Bar -Percent $Mem.Percent -Width $BarW); c = $col },
            @{ t = ('  {0:0.0}%' -f $Mem.Percent); c = $col }
        ))
    }
    return ,($body.ToArray())
}

function Get-DiskCardBody {
    param($Disk, [int]$Shown, [int]$InnerW, [int]$BarW)
    $body = New-Object System.Collections.Generic.List[object]
    if (@($Disk).Count -eq 0) {
        $body.Add(@(@{ t = '  未检测到固定磁盘'; c = 'DarkGray' }))
        return ,($body.ToArray())
    }
    $compact = ($InnerW -lt 60)
    foreach ($d in @($Disk | Select-Object -First $Shown)) {
        $dc = Get-ColorByPercent $d.Percent
        if ($compact) {
            $body.Add(@(
                @{ t = ('  {0,-3}' -f $d.Name); c = 'White' },
                @{ t = (' {0,5:0.0}%' -f $d.Percent); c = $dc },
                @{ t = ' '; c = 'Gray' },
                @{ t = (New-Bar -Percent $d.Percent -Width $BarW); c = $dc },
                @{ t = ('  {0:0}/{1:0} GB' -f $d.FreeGB, $d.TotalGB); c = 'DarkGray' }
            ))
        } else {
            $body.Add(@(
                @{ t = ('  {0,-3}' -f $d.Name); c = 'White' },
                @{ t = ('  已用 {0,5:0.0}%' -f $d.Percent); c = $dc },
                @{ t = '  '; c = 'Gray' },
                @{ t = (New-Bar -Percent $d.Percent -Width $BarW); c = $dc },
                @{ t = ('   剩余 {0:0.0} / {1:0.0} GB' -f $d.FreeGB, $d.TotalGB); c = 'DarkGray' }
            ))
        }
    }
    return ,($body.ToArray())
}

function Get-GpuCardBody {
    param($Gpu, [int]$EngineShown, [int]$PerRow, [int]$InnerW, [int]$BarW)
    $body = New-Object System.Collections.Generic.List[object]

    if ($Gpu.Name) {
        $body.Add(@(
            @{ t = ('  ' + (Limit-Text -Text $Gpu.Name -MaxWidth ([Math]::Max(6, $InnerW - 2)))); c = 'DarkGray' }
        ))
    }

    $total = 0.0
    foreach ($e in @($Gpu.Engines)) {
        if ([double]$e.Percent -gt $total) { $total = [double]$e.Percent }
    }
    $col = Get-ColorByPercent $total
    $segs = New-Object System.Collections.Generic.List[object]
    $segs.Add(@{ t = '  GPU'; c = 'White' })
    $segs.Add(@{ t = ('  {0,5:0.0}%' -f $total); c = $col })
    $segs.Add(@{ t = '  '; c = 'Gray' })
    $segs.Add(@{ t = (New-Bar -Percent $total -Width $BarW); c = $col })
    if ($InnerW -ge 56 -and $null -ne $Gpu.MemUsedMB -and $Gpu.MemUsedMB -ge 1) {
        if ($null -ne $Gpu.MemTotalMB) {
            $segs.Add(@{ t = ('  显存 {0:0.0}/{1:0.0} GB' -f ($Gpu.MemUsedMB / 1KB), ($Gpu.MemTotalMB / 1KB)); c = 'DarkGray' })
        } else {
            $segs.Add(@{ t = ('  显存 {0:0.0} GB' -f ($Gpu.MemUsedMB / 1KB)); c = 'DarkGray' })
        }
    }
    $body.Add($segs.ToArray())

    $engs = @($Gpu.Engines | Select-Object -First $EngineShown)
    for ($i = 0; $i -lt $engs.Count; $i += $PerRow) {
        $line = New-Object System.Collections.Generic.List[object]
        for ($j = 0; $j -lt $PerRow; $j++) {
            $idx = $i + $j
            if ($idx -ge $engs.Count) { continue }
            $e  = $engs[$idx]
            $ec = Get-ColorByPercent ([double]$e.Percent)
            if ($line.Count -gt 0) { $line.Add(@{ t = '  '; c = 'Gray' }) }
            $lab = [string]$e.Label
            $pad = 5 - (Get-CellWidth $lab)
            if ($pad -lt 1) { $pad = 1 }
            $line.Add(@{ t = ('  ' + $lab + (' ' * $pad)); c = 'DarkGray' })
            $line.Add(@{ t = (New-Bar -Percent ([double]$e.Percent) -Width 8); c = $ec })
            $line.Add(@{ t = (' {0,5:0.0}%' -f $e.Percent); c = $ec })
        }
        $body.Add($line.ToArray())
    }
    return ,($body.ToArray())
}

function Get-NetCardBody {
    param($Net, [int]$Shown, [int]$InnerW, [int]$BarW)
    $body = New-Object System.Collections.Generic.List[object]
    $showBar = ($InnerW -ge 64)
    foreach ($ni in @($Net | Select-Object -First $Shown)) {
        $segs = New-Object System.Collections.Generic.List[object]
        $reserve = 30
        if ($showBar) { $reserve += $BarW + 12 }
        $segs.Add(@{ t = ('  ' + (Limit-Text -Text $ni.Name -MaxWidth ([Math]::Max(6, $InnerW - $reserve)))); c = 'White' })
        $segs.Add(@{ t = ('  ' + [string]$script:Ch.Down + ' ' + (Format-Rate $ni.RxBps)); c = 'Cyan' })
        $segs.Add(@{ t = ('  ' + [string]$script:Ch.Up + ' ' + (Format-Rate $ni.TxBps)); c = 'Magenta' })
        if ($showBar -and $ni.BandwidthBps -gt 0) {
            $pct = [Math]::Round((($ni.RxBps + $ni.TxBps) * 8) / $ni.BandwidthBps * 100, 1)
            if ($pct -gt 100) { $pct = 100 }
            $nc = Get-ColorByPercent $pct
            $segs.Add(@{ t = '  '; c = 'Gray' })
            $segs.Add(@{ t = (New-Bar -Percent $pct -Width $BarW); c = $nc })
            $segs.Add(@{ t = ('  {0,5:0.0}%' -f $pct); c = $nc })
        }
        $body.Add($segs.ToArray())
    }
    return ,($body.ToArray())
}

function Get-UsableSize {
    $w = 0; $h = 0
    try { $w = [Console]::WindowWidth; $h = [Console]::WindowHeight } catch { }
    if ($w -le 0) { $w = 100 }
    if ($h -le 0) { $h = 30 }
    return [pscustomobject]@{ Width = $w; Height = $h }
}

function Show-TooSmall {
    param([int]$Width, [int]$Height)
    $w = [Math]::Max(24, $Width)
    $msgs = @(
        '',
        '  终端窗口太小，请放大到至少 60 x 15',
        ('  当前 ' + $Width + ' x ' + $Height),
        '',
        '  按 q 退出'
    )
    for ($i = 0; $i -lt $msgs.Count -and $i -lt ($Height - 1); $i++) {
        $c = 'DarkGray'
        if ($i -eq 1) { $c = 'Yellow' }
        Write-Row -Row $i -Segments @(@{ t = $msgs[$i]; c = $c }) -Width $w
    }
    try { [Console]::ForegroundColor = 'Gray' } catch { }
}

function Build-MonitorRows {
    param([int]$Width, [int]$Height, $Rows)

    $ch       = $script:Ch
    $inner    = $Width - 2
    $contentW = $inner - 2          # 外框内再留一列边距放卡片
    $sep      = [string]$ch.Sep

    $now   = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $title = 'scm-top ' + $Version + '  ' + $sep + '  ' + $env:COMPUTERNAME + '  ' + $sep + '  ' + $now
    $Rows.Add((New-Frame-Row -Kind 'top' -Label $title -Width $Width -LabelColor 'Cyan'))

    $cpu  = Get-CpuSamples
    $mem  = Get-MemoryInfo
    $disk = @(Get-DiskInfo)
    $gpu  = Get-GpuInfo
    $net  = @(Get-NetworkInfo)

    $cores     = @($cpu.Cores)
    $showCores = [Math]::Min($cores.Count, 16)

    # 卡片列数：宽窗口三列，中等两列，窄窗口单列
    $perRow = 1
    if ($contentW -ge 78)  { $perRow = 2 }
    if ($contentW -ge 148) { $perRow = 3 }

    $cardOrder = @('mem', 'disk')
    if ($gpu.Available) { $cardOrder += 'gpu' }
    if ($net.Count -gt 0) { $cardOrder += 'net' }

    $grid = @()
    for ($i = 0; $i -lt $cardOrder.Count; $i += $perRow) {
        $end = [Math]::Min($i + $perRow - 1, $cardOrder.Count - 1)
        $grid += ,@($cardOrder[$i..$end])
    }

    # 每张卡片的宽度（同一行均分，最后一张吃掉余数）
    $cardW = @{}
    for ($gi = 0; $gi -lt $grid.Count; $gi++) {
        $names = @($grid[$gi])
        $n  = $names.Count
        $bw = [int][Math]::Floor(($contentW - ($n - 1)) / $n)
        for ($ci = 0; $ci -lt $n; $ci++) {
            if ($ci -eq $n - 1) { $cardW[$names[$ci]] = $contentW - ($bw + 1) * ($n - 1) }
            else { $cardW[$names[$ci]] = $bw }
        }
    }

    # CPU 卡横跨整行
    $cpuInner = $contentW - 2
    $cpr = 1
    if ($cpuInner -ge 90) { $cpr = 3 } elseif ($cpuInner -ge 60) { $cpr = 2 }

    $coreRowsMax = 0
    if ($showCores -gt 0) { $coreRowsMax = [int][Math]::Ceiling($showCores / [double]$cpr) }

    $engPerRow = 1
    $engRowsWanted = 0
    if ($gpu.Available) {
        $gpuInner = $cardW['gpu'] - 2
        if ($gpuInner -ge 96) { $engPerRow = 3 } elseif ($gpuInner -ge 40) { $engPerRow = 2 }
        $engRowsWanted = [int][Math]::Ceiling(@($gpu.Engines).Count / [double]$engPerRow)
        if ($engRowsWanted -gt 2) { $engRowsWanted = 2 }
        if ($engRowsWanted -lt 0) { $engRowsWanted = 0 }
    }

    $diskShown = [Math]::Min([Math]::Max($disk.Count, 1), 3)
    $netShown  = [Math]::Min($net.Count, 3)

    $memBodyRows = 1
    if ($null -ne $mem -and ($cardW['mem'] - 2) -lt 58) { $memBodyRows = 2 }

    $gpuNameRows = 0
    if ($gpu.Available -and $gpu.Name) { $gpuNameRows = 1 }

    # 终端太矮时逐级压缩：核心行 → GPU 引擎行 → 网卡行 → 磁盘行
    $coreRows = $coreRowsMax
    $engRows  = $engRowsWanted

    $measure = {
        $t = 3 + (3 + $coreRows) + 1
        for ($gi = 0; $gi -lt $grid.Count; $gi++) {
            $mx = 3
            foreach ($cn in $grid[$gi]) {
                $h = 3
                switch ($cn) {
                    'mem'  { $h = 2 + $memBodyRows }
                    'disk' { $h = 2 + $diskShown }
                    'gpu'  { $h = 2 + $gpuNameRows + 1 + $engRows }
                    'net'  { $h = 2 + $netShown }
                }
                if ($h -gt $mx) { $mx = $h }
            }
            $t += $mx
            if ($gi -gt 0) { $t += 1 }
        }
        $t
    }

    $total = & $measure
    while ($total -gt $Height -and ($engRows -gt 0 -or $netShown -gt 1 -or $diskShown -gt 1 -or $coreRows -gt 0)) {
        if ($engRows -gt 0) { $engRows-- }
        elseif ($netShown -gt 1) { $netShown-- }
        elseif ($diskShown -gt 1) { $diskShown-- }
        elseif ($coreRows -gt 0) { $coreRows-- }
        $total = & $measure
    }

    # 还是放不下（窗口极矮）就从后往前舍弃整行卡片
    while (($total -gt $Height) -and ($grid.Count -gt 0)) {
        if ($grid.Count -le 1) { $grid = @() }
        else { $grid = $grid[0..($grid.Count - 2)] }
        $total = & $measure
    }

    # ---- CPU 卡片（横跨整行）----
    $cpuBody = Get-CpuCardBody -Cpu $cpu -Cores @($cores | Select-Object -First ($coreRows * $cpr)) -Cpr $cpr -InnerW $cpuInner -BarW (Get-CardBarWidth $cpuInner)
    Add-WrappedCard -Rows $Rows -CardLines (New-CardLines -Title 'CPU' -Width $contentW -BodyRows $cpuBody)

    # ---- 其它卡片 ----
    for ($gi = 0; $gi -lt $grid.Count; $gi++) {
        $names = @($grid[$gi])
        $n = $names.Count

        # 本行高度取最高的一张卡
        $rowH = 3
        foreach ($cn in $names) {
            $h = 3
            switch ($cn) {
                'mem'  { $h = 2 + $memBodyRows }
                'disk' { $h = 2 + $diskShown }
                'gpu'  { $h = 2 + $gpuNameRows + 1 + $engRows }
                'net'  { $h = 2 + $netShown }
            }
            if ($h -gt $rowH) { $rowH = $h }
        }

        $cards = @()
        foreach ($cn in $names) {
            $w   = $cardW[$cn]
            $ciw = $w - 2
            $barW = Get-CardBarWidth $ciw
            $body = $null
            $cardTitle = ''
            switch ($cn) {
                'mem' {
                    $cardTitle = '内存'
                    $body = Get-MemCardBody -Mem $mem -InnerW $ciw -BarW $barW
                }
                'disk' {
                    $cardTitle = '磁盘'
                    if ($disk.Count -gt 0) { $cardTitle = '磁盘  ' + $sep + '  ' + $disk.Count + ' 个' }
                    $body = Get-DiskCardBody -Disk $disk -Shown $diskShown -InnerW $ciw -BarW $barW
                }
                'gpu' {
                    $cardTitle = 'GPU'
                    $body = Get-GpuCardBody -Gpu $gpu -EngineShown ($engRows * $engPerRow) -PerRow $engPerRow -InnerW $ciw -BarW $barW
                }
                'net' {
                    $cardTitle = '网络'
                    if ($net.Count -gt 1) { $cardTitle = '网络  ' + $sep + '  ' + $net.Count + ' 块' }
                    $body = Get-NetCardBody -Net $net -Shown $netShown -InnerW $ciw -BarW $barW
                }
            }
            # 补空行到本行高度，避免矮卡片先闭合再落出孤立的竖线
            $rowPad = $rowH - 2 - @($body).Count
            for ($p = 0; $p -lt $rowPad; $p++) {
                $body = @($body) + ,@(@{ t = ''; c = 'Gray' })
            }
            $cards += ,(New-CardLines -Title $cardTitle -Width $w -BodyRows $body)
        }

        $Rows.Add((New-Frame-Blank -InnerWidth $inner))

        for ($li = 0; $li -lt $rowH; $li++) {
            $line = New-Object System.Collections.Generic.List[object]
            $line.Add(@{ t = $ch.V; c = 'DarkGray' })
            $line.Add(@{ t = ' '; c = 'Gray' })
            for ($ci = 0; $ci -lt $n; $ci++) {
                if ($ci -gt 0) { $line.Add(@{ t = ' '; c = 'Gray' }) }
                $cl = $cards[$ci]
                if ($li -lt $cl.Count) {
                    foreach ($s in $cl[$li]) { $line.Add($s) }
                }
            }
            $line.Add(@{ t = ' '; c = 'Gray' })
            $line.Add(@{ t = $ch.V; c = 'DarkGray' })
            $Rows.Add($line.ToArray())
        }
    }

    # 剩余高度补空行，让底部边框始终贴在窗口底部
    while ($Rows.Count -lt ($Height - 1)) {
        $Rows.Add((New-Frame-Blank -InnerWidth $inner))
    }

    $Rows.Add((New-Frame-Row -Kind 'bottom' -Label ('按 a 关于   ' + $sep + '   按 q 退出') -Width $Width -LabelColor 'DarkGray'))
}

function Build-AboutRows {
    param([int]$Width, [int]$Height, $Rows)

    $ch    = $script:Ch
    $inner = $Width - 2
    $sep   = [string]$ch.Sep
    $body  = New-Object System.Collections.Generic.List[object]

    $body.Add((Complete-Row -InnerWidth $inner -Segments @()))
    $body.Add((Complete-Row -InnerWidth $inner -Segments @(
        @{ t = '  作者'; c = 'White' }, @{ t = ('    ' + $Author); c = 'Gray' }
    )))
    $body.Add((Complete-Row -InnerWidth $inner -Segments @(
        @{ t = '  版本'; c = 'White' }, @{ t = ('    ' + $Version); c = 'Gray' }
    )))

    $linkLabel = '在浏览器中打开'
    if ($script:VtOk) {
        $esc = [string][char]27
        $linkSeg = @{ t = ($esc + ']8;;' + $HomePage + $esc + '\' + $linkLabel + $esc + ']8;;' + $esc + '\'); c = 'Cyan' }
    } else {
        $linkSeg = @{ t = $linkLabel; c = 'Cyan' }
    }
    $body.Add((Complete-Row -InnerWidth $inner -Segments @(
        @{ t = '  官网'; c = 'White' }, @{ t = '    '; c = 'Gray' }, $linkSeg
    )))
    $body.Add((Complete-Row -InnerWidth $inner -Segments @(
        @{ t = ('        ' + $HomePage); c = 'DarkGray' }
    )))
    $body.Add((Complete-Row -InnerWidth $inner -Segments @()))
    $body.Add((Complete-Row -InnerWidth $inner -Segments @(
        @{ t = '  Server Core 上的资源监控，纯 PowerShell 实现'; c = 'DarkGray' }
    )))
    $body.Add((Complete-Row -InnerWidth $inner -Segments @(
        @{ t = '  零依赖：只用系统自带的 Get-Counter / CIM，离线与受限网络同样可用'; c = 'DarkGray' }
    )))
    $body.Add((Complete-Row -InnerWidth $inner -Segments @()))
    $body.Add((Complete-Row -InnerWidth $inner -Segments @(
        @{ t = ('  按任意键返回监控页   ' + $sep + '   按 q 退出'); c = 'DarkGray' }
    )))

    $Rows.Add((New-Frame-Row -Kind 'top' -Label ('scm-top ' + $Version + '  ' + $sep + '  关于') -Width $Width -LabelColor 'Cyan'))
    foreach ($r in $body) {
        if ($Rows.Count -ge ($Height - 1)) { break }
        $Rows.Add($r)
    }
    while ($Rows.Count -lt ($Height - 1)) {
        $Rows.Add((Complete-Row -InnerWidth $inner -Segments @()))
    }
    $Rows.Add((New-Frame-Row -Kind 'bottom' -Label ('返回   ' + $sep + '   退出') -Width $Width -LabelColor 'DarkGray'))
}

function Show-UI {
    param([string]$Screen)

    $size = Get-UsableSize
    $w = $size.Width
    $h = $size.Height
    $drawH = $h - 1   # 预留最后一行，避免写满右下角触发滚屏

    $script:OriginTop = 0
    try { $script:OriginTop = [Console]::WindowTop } catch { }

    if ($w -lt 60 -or $drawH -lt 14) {
        Show-TooSmall -Width $w -Height $h
        return
    }

    $rows = New-Object System.Collections.Generic.List[object]
    if ($Screen -eq 'about') {
        Build-AboutRows -Width $w -Height $drawH -Rows $rows
    } else {
        Build-MonitorRows -Width $w -Height $drawH -Rows $rows
    }

    for ($i = 0; $i -lt $drawH; $i++) {
        if ($i -lt $rows.Count) {
            Write-Row -Row $i -Segments $rows[$i] -Width $w
        } else {
            Write-Row -Row $i -Segments @(@{ t = (' ' * $w); c = 'Gray' }) -Width $w
        }
    }
    try { [Console]::ForegroundColor = 'Gray' } catch { }
}

# ============================ 主循环 ============================

$quit   = $false
$screen = 'monitor'
try {
    try { [Console]::Clear() } catch { }
    while (-not $quit) {
        # 先定截止时间再采集，保证采集耗时不会把刷新周期整体拖长
        $deadline = (Get-Date).AddSeconds($(if ($screen -eq 'about') { 3600 } else { $IntervalSec }))
        Show-UI -Screen $screen

        $lastW = 0; $lastH = 0
        try { $lastW = [Console]::WindowWidth; $lastH = [Console]::WindowHeight } catch { }
        $redraw = $false

        while ((-not $redraw) -and ((Get-Date) -lt $deadline)) {
            try {
                if ([Console]::KeyAvailable) {
                    $k = [Console]::ReadKey($true)
                    if ($k.Key -eq 'Q' -or $k.Key -eq 'Escape') { $quit = $true; break }
                    if ($k.Key -eq 'A') {
                        $screen = $(if ($screen -eq 'about') { 'monitor' } else { 'about' })
                        $redraw = $true
                        break
                    }
                    if ($screen -eq 'about') {
                        $screen = 'monitor'
                        $redraw = $true
                        break
                    }
                }
            } catch { }

            try {
                if ([Console]::WindowWidth -ne $lastW -or [Console]::WindowHeight -ne $lastH) { $redraw = $true; break }
            } catch { }

            Start-Sleep -Milliseconds 150
        }
    }
} finally {
    try { [Console]::ForegroundColor = 'Gray' } catch { }
    try { [Console]::CursorVisible = $true } catch { }
    try { [Console]::Clear() } catch { }
}
