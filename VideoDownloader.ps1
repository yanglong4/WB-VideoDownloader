# 视频下载器 —— M3U8 / HLS 专用 + 浏览器一键推送 + 多任务并发 + 下载同步转码
# 引擎: yt-dlp（通用页面解析 + HLS）+ N_m3u8DL-RE（HLS 专精）+ ffmpeg（封装/转码）
# 流程: 每个任务 下载(多线程) -> 转换(标准 MP4 / 硬件转码)，多个任务可同时进行，均有百分比进度
# 用法: 双击桌面快捷方式运行；命令行 -SelfTest 只画界面并截图后退出

param([switch]$SelfTest)

$ErrorActionPreference = 'Stop'
$BaseDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($BaseDir)) { $BaseDir = $env:M3U8TOOL_DIR }
if ([string]::IsNullOrWhiteSpace($BaseDir)) {
    try {
        $def = $MyInvocation.MyCommand.Definition
        if ($def -and (Test-Path -LiteralPath $def -ErrorAction Stop)) { $BaseDir = Split-Path -Parent $def }
    } catch { }
}
if ([string]::IsNullOrWhiteSpace($BaseDir)) { $BaseDir = Join-Path $env:LOCALAPPDATA 'M3U8Tool' }
if ($env:M3U8TOOL_SELFTEST -eq '1') { $SelfTest = $true }

$Bin      = Join-Path $BaseDir 'bin'
$YtDlp    = Join-Path $Bin 'yt-dlp.exe'
$Nm3u8    = Join-Path $Bin 'N_m3u8DL-RE.exe'
$FFmpeg   = Join-Path $Bin 'ffmpeg.exe'
$CfgFile  = Join-Path $BaseDir 'settings.json'
# HLS 分片临时目录：统一收在 _dl_tmp 下，合并完成或下载失败（坏链）后自动清空
$DlTmp    = Join-Path $Bin '_dl_tmp'
# 兜底：启动时清掉超过这么多小时的残留分片目录
$DlTmpHours = 12

# 浏览器扩展推送用的本地端口与口令（扩展里必须与此一致）
# 开源版：口令首次运行时随机生成，写入 local-token.txt（已 gitignore，不进仓库）。
# 改端口 / 改口令后，浏览器扩展的 background.js、popup.js 里的 TOKEN/BASE 也要同步改。
$ServerPort = 17890
$TokenFile = Join-Path $BaseDir 'local-token.txt'
$ServerToken = $null
if (Test-Path -LiteralPath $TokenFile) {
    $ServerToken = (Get-Content -LiteralPath $TokenFile -Raw).Trim()
}
if ([string]::IsNullOrWhiteSpace($ServerToken)) {
    $ServerToken = 'wbdl-' + [System.Guid]::NewGuid().ToString('N').Substring(0, 8)
    try { Set-Content -LiteralPath $TokenFile -Value $ServerToken -Encoding UTF8 } catch { }
}

$env:PYTHONUTF8 = '1'
$env:PYTHONIOENCODING = 'utf-8'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# 声明 DPI 感知，避免在 150% 缩放下被系统拉伸变模糊
try {
    Add-Type -TypeDefinition 'using System;using System.Runtime.InteropServices;public class WBDPI{[DllImport("user32.dll")]public static extern bool SetProcessDPIAware();}' -ErrorAction Stop
    [void][WBDPI]::SetProcessDPIAware()
} catch { }

# 暂停 / 继续：直接冻结进程树（ntdll 的 NtSuspendProcess），下载状态原样保留，继续时从原处接着下
$script:canSuspend = $false
try {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class WBSusp {
    [DllImport("ntdll.dll", SetLastError = true)] public static extern int NtSuspendProcess(IntPtr h);
    [DllImport("ntdll.dll", SetLastError = true)] public static extern int NtResumeProcess(IntPtr h);
}
'@ -ErrorAction Stop
    $script:canSuspend = $true
} catch { }

[void][System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)

foreach ($f in @($YtDlp, $Nm3u8, $FFmpeg)) {
    if (-not (Test-Path -LiteralPath $f)) {
        [void][System.Windows.Forms.MessageBox]::Show("缺少组件，程序无法运行：`n$f", '视频下载器')
        exit 1
    }
}

# ---------- 配色 / 字体 ----------
$CBg      = [System.Drawing.Color]::FromArgb(247, 248, 250)
$CInk     = [System.Drawing.Color]::FromArgb(32, 34, 38)
$CMute    = [System.Drawing.Color]::FromArgb(112, 118, 128)
$CLine    = [System.Drawing.Color]::FromArgb(216, 220, 226)
$CAccent  = [System.Drawing.Color]::FromArgb(41, 121, 255)
$CGreen   = [System.Drawing.Color]::FromArgb(22, 140, 90)
$CRed     = [System.Drawing.Color]::FromArgb(200, 60, 60)

$FontUI    = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$FontSmall = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
$FontBold  = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
$FontTitle = New-Object System.Drawing.Font('Microsoft YaHei UI', 14, [System.Drawing.FontStyle]::Bold)
$FontMono  = New-Object System.Drawing.Font('Consolas', 9)

# ---------- 运行状态 ----------
$script:logBuf      = New-Object System.Text.StringBuilder
$script:lastLogKey  = ''
$script:srv         = $null
$script:tasks       = New-Object System.Collections.ArrayList
$script:taskSeq     = 0
$script:maxPar      = 3
$script:pumping     = $false
$script:pushCookie  = ''
$script:hwEnc       = $null
$script:openedOnce  = $false

$script:vidExt = @('.mp4', '.mkv', '.webm', '.ts', '.flv', '.f4v', '.mov', '.m4v', '.m4a', '.mp3', '.avi', '.wmv')

# ---------- 表单 ----------
$form = New-Object System.Windows.Forms.Form
$form.Text = '视频下载器 · M3U8/HLS · 多任务 · 下载即转码'
$form.ClientSize = New-Object System.Drawing.Size(800, 810)
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.BackColor = $CBg
$form.Font = $FontUI
$ico = Join-Path $BaseDir 'app.ico'
if (Test-Path -LiteralPath $ico) { try { $form.Icon = New-Object System.Drawing.Icon($ico) } catch { } }

function New-Label([string]$text, [int]$x, [int]$y, [int]$w, [int]$h) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text
    $l.Location = New-Object System.Drawing.Point($x, $y)
    $l.Size = New-Object System.Drawing.Size($w, $h)
    $l.ForeColor = $CInk
    $l.BackColor = [System.Drawing.Color]::Transparent
    $l.AutoSize = $false
    return $l
}

$lblTitle = New-Label '视频下载器' 18 12 300 30
$lblTitle.Font = $FontTitle
$form.Controls.Add($lblTitle)

$lblSub = New-Label '可同时下多个任务；下载同时自动转成标准 MP4，本地文件也能拖进来单独转换' 20 44 760 20
$lblSub.Font = $FontSmall
$lblSub.ForeColor = $CMute
$form.Controls.Add($lblSub)

$lblUrl = New-Label '视频链接' 18 74 100 18
$lblUrl.Font = $FontBold
$form.Controls.Add($lblUrl)

$txtUrl = New-Object System.Windows.Forms.TextBox
$txtUrl.Location = New-Object System.Drawing.Point(18, 96)
$txtUrl.Size = New-Object System.Drawing.Size(640, 26)
$txtUrl.Font = $FontMono
$txtUrl.BorderStyle = 'FixedSingle'
$form.Controls.Add($txtUrl)

$btnPaste = New-Object System.Windows.Forms.Button
$btnPaste.Text = '从剪贴板粘贴'
$btnPaste.Location = New-Object System.Drawing.Point(666, 94)
$btnPaste.Size = New-Object System.Drawing.Size(116, 29)
$btnPaste.FlatStyle = 'Flat'
$btnPaste.BackColor = [System.Drawing.Color]::White
$btnPaste.FlatAppearance.BorderColor = $CLine
$btnPaste.Cursor = 'Hand'
$form.Controls.Add($btnPaste)

$lblOut = New-Label '保存到' 18 132 100 18
$lblOut.Font = $FontBold
$form.Controls.Add($lblOut)

$txtOut = New-Object System.Windows.Forms.TextBox
$txtOut.Location = New-Object System.Drawing.Point(18, 154)
$txtOut.Size = New-Object System.Drawing.Size(640, 24)
$txtOut.BorderStyle = 'FixedSingle'
$form.Controls.Add($txtOut)

$btnBrowse = New-Object System.Windows.Forms.Button
$btnBrowse.Text = '浏览…'
$btnBrowse.Location = New-Object System.Drawing.Point(666, 152)
$btnBrowse.Size = New-Object System.Drawing.Size(116, 28)
$btnBrowse.FlatStyle = 'Flat'
$btnBrowse.BackColor = [System.Drawing.Color]::White
$btnBrowse.FlatAppearance.BorderColor = $CLine
$btnBrowse.Cursor = 'Hand'
$form.Controls.Add($btnBrowse)

$lblName = New-Label '文件名（留空自动命名）' 18 188 200 18
$form.Controls.Add($lblName)

$txtName = New-Object System.Windows.Forms.TextBox
$txtName.Location = New-Object System.Drawing.Point(18, 208)
$txtName.Size = New-Object System.Drawing.Size(300, 24)
$txtName.BorderStyle = 'FixedSingle'
$form.Controls.Add($txtName)

$lblEngine = New-Label '下载引擎' 336 188 100 18
$lblEngine.Font = $FontBold
$form.Controls.Add($lblEngine)

$cmbEngine = New-Object System.Windows.Forms.ComboBox
$cmbEngine.DropDownStyle = 'DropDownList'
$cmbEngine.Location = New-Object System.Drawing.Point(336, 208)
$cmbEngine.Size = New-Object System.Drawing.Size(250, 24)
[void]$cmbEngine.Items.Add('自动判断（推荐）')
[void]$cmbEngine.Items.Add('yt-dlp（通用 / 网页解析）')
[void]$cmbEngine.Items.Add('N_m3u8DL-RE（HLS 专用）')
$cmbEngine.SelectedIndex = 0
$form.Controls.Add($cmbEngine)

# 小于 N MB 的任务直接不下载（0 / 留空 = 不限制）
$lblMin = New-Label '小于' 596 212 32 18
$lblMin.ForeColor = $CMute
$form.Controls.Add($lblMin)

$txtMin = New-Object System.Windows.Forms.TextBox
$txtMin.Location = New-Object System.Drawing.Point(628, 208)
$txtMin.Size = New-Object System.Drawing.Size(46, 24)
$txtMin.MaxLength = 6
$txtMin.TextAlign = 'Center'
$txtMin.BorderStyle = 'FixedSingle'
$txtMin.Text = '0'
$form.Controls.Add($txtMin)

$lblMinUnit = New-Label 'MB 不下载' 678 212 104 18
$lblMinUnit.ForeColor = $CMute
$lblMinUnit.Font = $FontSmall
$form.Controls.Add($lblMinUnit)

$grpAdv = New-Object System.Windows.Forms.GroupBox
$grpAdv.Text = '高级选项（防盗链 / 下载画质 / 并发）'
$grpAdv.Location = New-Object System.Drawing.Point(18, 244)
$grpAdv.Size = New-Object System.Drawing.Size(764, 104)
$grpAdv.ForeColor = $CMute
$form.Controls.Add($grpAdv)

$lblRef = New-Label 'Referer' 14 28 66 18
$lblRef.ForeColor = $CMute
$grpAdv.Controls.Add($lblRef)

$txtRef = New-Object System.Windows.Forms.TextBox
$txtRef.Location = New-Object System.Drawing.Point(84, 25)
$txtRef.Size = New-Object System.Drawing.Size(250, 24)
$txtRef.BorderStyle = 'FixedSingle'
$grpAdv.Controls.Add($txtRef)

$lblUa = New-Label 'User-Agent' 350 28 80 18
$lblUa.ForeColor = $CMute
$grpAdv.Controls.Add($lblUa)

$txtUA = New-Object System.Windows.Forms.TextBox
$txtUA.Location = New-Object System.Drawing.Point(436, 25)
$txtUA.Size = New-Object System.Drawing.Size(310, 24)
$txtUA.BorderStyle = 'FixedSingle'
$grpAdv.Controls.Add($txtUA)

$lblQ = New-Label '画质' 14 62 66 18
$lblQ.ForeColor = $CMute
$grpAdv.Controls.Add($lblQ)

$cmbQ = New-Object System.Windows.Forms.ComboBox
$cmbQ.DropDownStyle = 'DropDownList'
$cmbQ.Location = New-Object System.Drawing.Point(84, 59)
$cmbQ.Size = New-Object System.Drawing.Size(150, 24)
foreach ($q in @('最高画质', '1080P', '720P', '480P', '只要音频(MP3)')) { [void]$cmbQ.Items.Add($q) }
$cmbQ.SelectedIndex = 0
$grpAdv.Controls.Add($cmbQ)

$chkSingle = New-Object System.Windows.Forms.CheckBox
$chkSingle.Text = '只下单个视频'
$chkSingle.Location = New-Object System.Drawing.Point(252, 60)
$chkSingle.Size = New-Object System.Drawing.Size(130, 22)
$chkSingle.ForeColor = $CInk
$chkSingle.Checked = $true
$grpAdv.Controls.Add($chkSingle)

$lblPar = New-Label '同时任务' 396 62 60 18
$lblPar.ForeColor = $CMute
$grpAdv.Controls.Add($lblPar)

$numPar = New-Object System.Windows.Forms.NumericUpDown
$numPar.Location = New-Object System.Drawing.Point(458, 59)
$numPar.Size = New-Object System.Drawing.Size(52, 24)
$numPar.Minimum = 1
$numPar.Maximum = 8
$numPar.Value = 3
$grpAdv.Controls.Add($numPar)

$lblParTip = New-Label '（同时进行的任务数，建议 3）' 520 62 230 18
$lblParTip.ForeColor = $CMute
$lblParTip.Font = $FontSmall
$grpAdv.Controls.Add($lblParTip)

# ---- 输出与转换 ----
$grpConv = New-Object System.Windows.Forms.GroupBox
$grpConv.Text = '输出与转换（下载的同时自动转成常见格式）'
$grpConv.Location = New-Object System.Drawing.Point(18, 356)
$grpConv.Size = New-Object System.Drawing.Size(764, 70)
$grpConv.ForeColor = $CMute
$form.Controls.Add($grpConv)

$lblOutMode = New-Label '输出' 14 28 38 18
$lblOutMode.ForeColor = $CMute
$grpConv.Controls.Add($lblOutMode)

$cmbOut = New-Object System.Windows.Forms.ComboBox
$cmbOut.DropDownStyle = 'DropDownList'
$cmbOut.Location = New-Object System.Drawing.Point(54, 25)
$cmbOut.Size = New-Object System.Drawing.Size(234, 24)
foreach ($q in @('标准 MP4（无损转封装）', '转码 MP4（通用兼容）', '只提取音频 MP3', '保持原样（不转换）')) { [void]$cmbOut.Items.Add($q) }
$cmbOut.SelectedIndex = 0
$grpConv.Controls.Add($cmbOut)

$lblVQ = New-Label '转码画质' 300 28 62 18
$lblVQ.ForeColor = $CMute
$grpConv.Controls.Add($lblVQ)

$cmbVQ = New-Object System.Windows.Forms.ComboBox
$cmbVQ.DropDownStyle = 'DropDownList'
$cmbVQ.Location = New-Object System.Drawing.Point(364, 25)
$cmbVQ.Size = New-Object System.Drawing.Size(114, 24)
foreach ($q in @('保持原画质', '1080P', '720P', '480P', '360P')) { [void]$cmbVQ.Items.Add($q) }
$cmbVQ.SelectedIndex = 0
$grpConv.Controls.Add($cmbVQ)

$chkLive = New-Object System.Windows.Forms.CheckBox
$chkLive.Text = '边下边转（下载中就能播放）'
$chkLive.Location = New-Object System.Drawing.Point(492, 26)
$chkLive.Size = New-Object System.Drawing.Size(250, 22)
$chkLive.ForeColor = $CInk
$grpConv.Controls.Add($chkLive)

$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Text = '加入下载'
$btnStart.Location = New-Object System.Drawing.Point(18, 438)
$btnStart.Size = New-Object System.Drawing.Size(132, 38)
$btnStart.FlatStyle = 'Flat'
$btnStart.BackColor = $CAccent
$btnStart.ForeColor = [System.Drawing.Color]::White
$btnStart.Font = $FontBold
$btnStart.FlatAppearance.BorderSize = 0
$btnStart.Cursor = 'Hand'
$form.Controls.Add($btnStart)

function New-PlainButton([string]$text, [int]$x, [int]$y, [int]$w) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Size = New-Object System.Drawing.Size($w, 34)
    $b.FlatStyle = 'Flat'
    $b.BackColor = [System.Drawing.Color]::White
    $b.ForeColor = $CInk
    $b.FlatAppearance.BorderColor = $CLine
    $b.Cursor = 'Hand'
    return $b
}

$btnPause = New-PlainButton '暂停 / 继续' 158 440 96
$form.Controls.Add($btnPause)

$btnStop = New-PlainButton '停止' 262 440 72
$form.Controls.Add($btnStop)

$btnRestart = New-PlainButton '重新开始' 342 440 96
$form.Controls.Add($btnRestart)

$btnDel = New-PlainButton '删除' 446 440 72
$form.Controls.Add($btnDel)

$btnConv = New-PlainButton '转换本地文件' 526 440 118
$form.Controls.Add($btnConv)

$btnOpenDir = New-PlainButton '打开保存目录' 652 440 112
$form.Controls.Add($btnOpenDir)

$btnClear = New-PlainButton '清空日志' 18 643 84
$btnClear.Size = New-Object System.Drawing.Size(84, 24)
$form.Controls.Add($btnClear)

$chkOpenAfter = New-Object System.Windows.Forms.CheckBox
$chkOpenAfter.Text = '下载完自动打开文件夹'
$chkOpenAfter.Location = New-Object System.Drawing.Point(112, 645)
$chkOpenAfter.Size = New-Object System.Drawing.Size(180, 22)
$chkOpenAfter.Checked = $true
$form.Controls.Add($chkOpenAfter)

$lblRowTip = New-Label '列表可多选：暂停 / 继续 · 停止 · 重新开始 · 删除（右键还有打开文件、转换为 MP4）' 300 646 464 18
$lblRowTip.ForeColor = $CMute
$lblRowTip.Font = $FontSmall
$form.Controls.Add($lblRowTip)

$prog = New-Object System.Windows.Forms.ProgressBar
$prog.Location = New-Object System.Drawing.Point(18, 484)
$prog.Size = New-Object System.Drawing.Size(764, 8)
$prog.Style = 'Blocks'
$prog.Maximum = 1000
$form.Controls.Add($prog)

$lv = New-Object System.Windows.Forms.ListView
$lv.Location = New-Object System.Drawing.Point(18, 498)
$lv.Size = New-Object System.Drawing.Size(764, 140)
$lv.View = 'Details'
$lv.FullRowSelect = $true
$lv.MultiSelect = $true
$lv.GridLines = $false
$lv.HeaderStyle = 'Nonclickable'
$lv.HideSelection = $false
$lv.Font = $FontUI
$lv.BackColor = [System.Drawing.Color]::White
[void]$lv.Columns.Add('任务', 200)
[void]$lv.Columns.Add('状态', 88)
[void]$lv.Columns.Add('进度', 56)
[void]$lv.Columns.Add('大小', 104)
[void]$lv.Columns.Add('速度', 84)
[void]$lv.Columns.Add('说明', 200)
$form.Controls.Add($lv)

$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Location = New-Object System.Drawing.Point(18, 674)
$txtLog.Size = New-Object System.Drawing.Size(764, 102)
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = 'Vertical'
$txtLog.WordWrap = $false
$txtLog.BackColor = [System.Drawing.Color]::FromArgb(30, 32, 36)
$txtLog.ForeColor = [System.Drawing.Color]::FromArgb(205, 210, 218)
$txtLog.Font = $FontMono
$txtLog.BorderStyle = 'FixedSingle'
$form.Controls.Add($txtLog)

$lblStatus = New-Label '就绪' 18 782 540 20
$lblStatus.ForeColor = $CMute
$lblStatus.Font = $FontSmall
$form.Controls.Add($lblStatus)

$lblServer = New-Label '接收服务：未启动' 560 782 222 20
$lblServer.ForeColor = $CMute
$lblServer.Font = $FontSmall
$lblServer.TextAlign = 'MiddleRight'
$form.Controls.Add($lblServer)

$tip = New-Object System.Windows.Forms.ToolTip
$tip.SetToolTip($btnStop, '停止选中的任务（不选则停止全部）')
$tip.SetToolTip($btnPause, '暂停 = 冻结进程，继续时从原处接着下')
$tip.SetToolTip($btnRestart, '重新开始选中的任务（会重新下载）')
$tip.SetToolTip($btnDel, '从列表删除任务（已下载的文件保留）')
$tip.SetToolTip($btnClear, '清空日志（不影响任务）')
$tip.SetToolTip($lv, '双击已完成的任务可直接打开文件；右键有更多操作')
$tip.SetToolTip($txtMin, '小于这个大小（MB）的视频直接放弃、不下载，已下的半成品会删掉。' + [Environment]::NewLine + '填 0 或留空 = 不限制。只看加入任务时输入框里的值。')
$tip.SetToolTip($lblMin, '小于这个大小（MB）的视频直接放弃、不下载')
$tip.SetToolTip($lblMinUnit, '单位 MB。填 0 或留空 = 不限制');

# ---------- 通用辅助 ----------
function Arg([string]$v) {
    if ($null -eq $v) { return '""' }
    $s = $v.Trim()
    while ($s.EndsWith('\')) { $s = $s.Substring(0, $s.Length - 1) }
    return '"' + $s + '"'
}

function ArgRaw([string]$v) {
    if ($null -eq $v) { return '""' }
    return '"' + $v + '"'
}

function Get-DefaultOutDir {
    foreach ($c in @('E:\下载完成', (Join-Path $env:USERPROFILE 'Downloads'), (Join-Path $env:USERPROFILE 'Videos'))) {
        if (Test-Path -LiteralPath $c) { return $c }
    }
    return (Join-Path $env:USERPROFILE 'Downloads')
}

# 界面上的「小于 N MB 不下载」阈值：解析成 MB 数值，0 = 不限制
function Get-MinMB {
    $s = ''
    try { $s = [string]$txtMin.Text } catch { return 0.0 }
    $s = ($s.Trim() -replace '[^0-9\.]', '')
    if ($s -eq '' -or $s -eq '.') { return 0.0 }
    $v = 0.0
    if (-not [double]::TryParse($s, [ref]$v)) { return 0.0 }
    if ($v -lt 0) { $v = 0.0 }
    if ($v -gt 100000) { $v = 100000.0 }
    return [math]::Round($v, 2)
}

function Add-LogLine([string]$line) {
    if ($null -eq $line) { return }
    $line = $line.TrimEnd()
    if ($line -eq '') { return }
    if ($line.Length -gt 280) { $line = $line.Substring(0, 280) + '…' }
    # 去重：把数字抹掉后比较，混合阶段的告警只差时间戳/偏移量，会重复上万次
    $key = $line -replace '[0-9]', ''
    if ($key -eq $script:lastLogKey) { return }
    $script:lastLogKey = $key
    [void]$script:logBuf.AppendLine($line)
}

function Flush-Log {
    if ($script:logBuf.Length -gt 0) {
        if ($txtLog.TextLength -gt 400000) { $txtLog.Clear() }
        $txtLog.AppendText($script:logBuf.ToString())
        [void]$script:logBuf.Clear()
        $txtLog.SelectionStart = $txtLog.TextLength
        $txtLog.ScrollToCaret()
    }
}

function Fmt-Time([double]$s) {
    if ($s -lt 0) { $s = 0 }
    $t = [System.TimeSpan]::FromSeconds($s)
    if ($t.TotalHours -ge 1) { return $t.ToString('h\:mm\:ss') }
    return $t.ToString('m\:ss')
}

function Fmt-Short([double]$b) {
    if ($b -lt 0) { $b = 0 }
    if ($b -lt 1024) { return ('{0:N0}B' -f $b) }
    if ($b -lt 1048576) { return ('{0:N0}K' -f ($b / 1024)) }
    if ($b -lt 1073741824) { return ('{0:N1}M' -f ($b / 1048576)) }
    return ('{0:N2}G' -f ($b / 1073741824))
}

function Fmt-Rate([double]$b) {
    if ($b -lt 1024) { return '' }
    return (Fmt-Short $b) + '/s'
}

function To-Bytes([string]$num, [string]$unit) {
    $v = 0.0
    try { $v = [double]::Parse($num, [System.Globalization.CultureInfo]::InvariantCulture) } catch { return 0.0 }
    if ([string]::IsNullOrWhiteSpace($unit)) { return $v }
    $u = $unit.ToUpper().Substring(0, 1)
    if ($u -eq 'K') { return $v * 1024 }
    if ($u -eq 'M') { return $v * 1048576 }
    if ($u -eq 'G') { return $v * 1073741824 }
    if ($u -eq 'T') { return $v * 1099511627776 }
    return $v
}

# N_m3u8DL-RE 的输出是同一行反复覆盖，取最后一次出现的数值才是最新状态
function Get-LastMatch([string]$text, [string]$pattern) {
    try {
        $ms = [regex]::Matches($text, $pattern)
        if ($ms.Count -eq 0) { return $null }
        return $ms[$ms.Count - 1]
    } catch { return $null }
}

function Save-Settings {
    try {
        $o = [ordered]@{
            out       = $txtOut.Text
            referer   = $txtRef.Text
            ua        = $txtUA.Text
            quality   = $cmbQ.SelectedIndex
            engine    = $cmbEngine.SelectedIndex
            single    = $chkSingle.Checked
            openAfter = $chkOpenAfter.Checked
            outMode   = $cmbOut.SelectedIndex
            vq        = $cmbVQ.SelectedIndex
            live      = $chkLive.Checked
            parallel  = [int]$numPar.Value
            minMB     = (Get-MinMB)
        }
        $json = $o | ConvertTo-Json
        [System.IO.File]::WriteAllText($CfgFile, $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Load-Settings {
    try {
        if (Test-Path -LiteralPath $CfgFile) {
            $raw = [System.IO.File]::ReadAllText($CfgFile)
            $c = $raw | ConvertFrom-Json
            if ($c.out) { $txtOut.Text = $c.out }
            if ($c.referer) { $txtRef.Text = $c.referer }
            if ($c.ua) { $txtUA.Text = $c.ua }
            if ($null -ne $c.quality) { $cmbQ.SelectedIndex = [int]$c.quality }
            if ($null -ne $c.engine) { $cmbEngine.SelectedIndex = [int]$c.engine }
            if ($null -ne $c.single) { $chkSingle.Checked = [bool]$c.single }
            if ($null -ne $c.openAfter) { $chkOpenAfter.Checked = [bool]$c.openAfter }
            if ($null -ne $c.outMode) { $cmbOut.SelectedIndex = [int]$c.outMode }
            if ($null -ne $c.vq) { $cmbVQ.SelectedIndex = [int]$c.vq }
            if ($null -ne $c.live) { $chkLive.Checked = [bool]$c.live }
            if ($null -ne $c.parallel) {
                $v = [int]$c.parallel
                if ($v -ge 1 -and $v -le 8) { $numPar.Value = $v }
            }
            if ($null -ne $c.minMB) {
                $mv = 0.0
                if ([double]::TryParse([string]$c.minMB, [ref]$mv) -and $mv -gt 0) {
                    $txtMin.Text = [string]$mv
                } else {
                    $txtMin.Text = '0'
                }
            }
        } else {
            $txtOut.Text = Get-DefaultOutDir
        }
    } catch {
        $txtOut.Text = Get-DefaultOutDir
    }
    if ([string]::IsNullOrWhiteSpace($txtOut.Text)) { $txtOut.Text = Get-DefaultOutDir }
}

function Get-DirSnapshot([string]$d) {
    $h = @{}
    try {
        foreach ($f in [System.IO.Directory]::GetFiles($d)) { $h[$f] = 1 }
    } catch { }
    return $h
}

function Find-NewMedia([string]$dir, $snap) {
    $best = ''
    $bestLen = -1
    try {
        foreach ($f in [System.IO.Directory]::GetFiles($dir)) {
            if ($snap -and $snap.ContainsKey($f)) { continue }
            $e = [System.IO.Path]::GetExtension($f).ToLower()
            if ($script:vidExt -notcontains $e) { continue }
            $len = 0
            try { $len = (New-Object System.IO.FileInfo($f)).Length } catch { $len = 0 }
            if ($len -gt $bestLen) { $bestLen = $len; $best = $f }
        }
    } catch { }
    return $best
}

function Get-HwEncoder {
    if ($null -ne $script:hwEnc) { return $script:hwEnc }
    $script:hwEnc = 'libx264'
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $FFmpeg
        $psi.Arguments = '-hide_banner -encoders'
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        [void]$p.Start()
        $txt = $p.StandardOutput.ReadToEnd()
        [void]$p.WaitForExit(6000)
        try { $p.Dispose() } catch { }
        if ($txt -match 'h264_amf') { $script:hwEnc = 'h264_amf' }
        elseif ($txt -match 'h264_nvenc') { $script:hwEnc = 'h264_nvenc' }
        elseif ($txt -match 'h264_qsv') { $script:hwEnc = 'h264_qsv' }
    } catch { }
    return $script:hwEnc
}

function Get-EncArgs([string]$enc, [int]$vq) {
    $br = 6000
    switch ($vq) {
        1 { $br = 5000 }
        2 { $br = 2800 }
        3 { $br = 1400 }
        4 { $br = 800 }
    }
    $a = New-Object System.Collections.Generic.List[string]
    switch ($enc) {
        'h264_amf' {
            [void]$a.Add('-c:v'); [void]$a.Add('h264_amf')
            [void]$a.Add('-quality'); [void]$a.Add('balanced')
            [void]$a.Add('-rc'); [void]$a.Add('cbr')
            [void]$a.Add('-b:v'); [void]$a.Add("${br}k")
            [void]$a.Add('-maxrate'); [void]$a.Add("${br}k")
        }
        'h264_nvenc' {
            [void]$a.Add('-c:v'); [void]$a.Add('h264_nvenc')
            [void]$a.Add('-preset'); [void]$a.Add('p5')
            [void]$a.Add('-rc'); [void]$a.Add('vbr')
            [void]$a.Add('-b:v'); [void]$a.Add("${br}k")
            [void]$a.Add('-maxrate'); [void]$a.Add("$([int]($br * 1.4))k")
        }
        'h264_qsv' {
            [void]$a.Add('-c:v'); [void]$a.Add('h264_qsv')
            [void]$a.Add('-preset'); [void]$a.Add('medium')
            [void]$a.Add('-b:v'); [void]$a.Add("${br}k")
        }
        default {
            [void]$a.Add('-c:v'); [void]$a.Add('libx264')
            [void]$a.Add('-preset'); [void]$a.Add('veryfast')
            [void]$a.Add('-crf'); [void]$a.Add('20')
        }
    }
    [void]$a.Add('-pix_fmt'); [void]$a.Add('yuv420p')
    return ($a -join ' ')
}

# ---------- 进度解析 ----------
function Update-TaskFromLine($t, [string]$line) {
    $l = $line -replace '\x1b\[[0-9;]*[A-Za-z]', ''
    $l = $l.TrimEnd()
    if ($l -eq '') { return }
    if ($l.Length -gt 400) { $l = $l.Substring(0, 400) }

    # ffmpeg 的 time= 进度（边下边转 / 转换阶段）
    if ($l -match 'time=(\d+):(\d+):(\d+(?:\.\d+)?)') {
        $sec = [int]$Matches[1] * 3600 + [int]$Matches[2] * 60 + [double]$Matches[3]
        $t.curSec = $sec
        if ($t.totalSec -gt 0.5) {
            $p = 100.0 * $sec / $t.totalSec
            if ($p -gt 99.5) { $p = 99.5 }
            if ($p -gt $t.percent) { $t.percent = $p }
        }
        $mz = Get-LastMatch $l 'size=\s*(\d+)kB'
        if ($null -ne $mz) { $t.bytesNow = [double]$mz.Groups[1].Value * 1024 }
        if ($t.stage -eq 'download') {
            $t.status = '边下边转'
            if ($t.totalSec -gt 0.5) { $t.detail = '剩余 ' + (Fmt-Time ($t.totalSec - $sec)) + '  ·  边下边转' }
        } else {
            $t.status = '转换中'
            if ($t.totalSec -gt 0.5) { $t.detail = '剩余 ' + (Fmt-Time ($t.totalSec - $sec)) }
        }
        return
    }
    if ($l -match 'Duration:\s*(\d+):(\d+):(\d+(?:\.\d+)?)') {
        $t.totalSec = [int]$Matches[1] * 3600 + [int]$Matches[2] * 60 + [double]$Matches[3]
        return
    }

    if ($t.stage -eq 'download') {
        # yt-dlp: [download]  45.3% of ~ 317.68MiB at  1.78MiB/s ETA 00:38 (frag 12/181)
        if ($l -match '\[download\]\s+([\d\.]+)%') {
            $p = [double]$Matches[1]
            if ($p -gt $t.percent) { $t.percent = $p }
            $t.status = '下载中'
            $mr = Get-LastMatch $l 'of\s+~?\s*([\d\.]+)\s*([KMGT]i?B)'
            if ($null -ne $mr) {
                $sz = To-Bytes $mr.Groups[1].Value $mr.Groups[2].Value
                if ($sz -gt 0) { $t.bytesTotal = $sz; $t.totalOwn = $true }
            }
            $mr = Get-LastMatch $l 'at\s+([\d\.]+)\s*([KMGT]i?B)/s'
            if ($null -ne $mr) {
                $t.speedBps = To-Bytes $mr.Groups[1].Value $mr.Groups[2].Value
                $t.speedStamp = Get-Date
            }
            if ($t.bytesTotal -gt 0) {
                $fn = $p
                if ($fn -gt 100) { $fn = 100 }
                $t.bytesNow = $t.bytesTotal * $fn / 100.0
            }
            $d = ''
            $mr = Get-LastMatch $l 'ETA\s+([\d:]+)'
            if ($null -ne $mr) { $d = '剩余 ' + $mr.Groups[1].Value }
            $mf = Get-LastMatch $l '\(frag\s+(\d+)/(\d+)\)'
            if ($null -ne $mf) {
                if ($d -ne '') { $d += '  ·  ' }
                $d += '分片 ' + $mf.Groups[1].Value + '/' + $mf.Groups[2].Value
            }
            if ($d -ne '') { $t.detail = $d }
            return
        }
        # N_m3u8DL-RE: Vid 1927 Kbps ---- 64/181 35.36% 163.83MB/325.85MB13.55MBps00:00:13
        if ($l -match '(\d+)/(\d+)\s+([\d\.]+)%') {
            $mn = Get-LastMatch $l '(\d+)/(\d+)\s+([\d\.]+)%'
            $done = [int]$mn.Groups[1].Value
            $all = [int]$mn.Groups[2].Value
            $p = [double]$mn.Groups[3].Value
            if ($p -gt $t.percent) { $t.percent = $p }
            $t.status = '下载中'
            $ms = Get-LastMatch $l '([\d\.]+)([KMGT]B)/([\d\.]+)([KMGT]B)'
            if ($null -ne $ms) {
                $t.bytesNow = To-Bytes $ms.Groups[1].Value $ms.Groups[2].Value
                $t.bytesTotal = To-Bytes $ms.Groups[3].Value $ms.Groups[4].Value
                if ($t.bytesTotal -gt 0) { $t.totalOwn = $true }
            }
            $mv = Get-LastMatch $l '([\d\.]+)([KMGT]?B)ps'
            if ($null -ne $mv) {
                $vb = To-Bytes $mv.Groups[1].Value $mv.Groups[2].Value
                # 这个引擎重定向输出时速度字段常年是 -0.00Bps，别拿它覆盖磁盘实测值
                if ($vb -gt 0) {
                    $t.speedBps = $vb
                    $t.speedStamp = Get-Date
                }
            }
            $t.detail = '分片 ' + $done + '/' + $all
            return
        }
        if ($l -match '%') { return }
        if ($l -match 'Bps') { return }
        if ($l -match '^\[download\] Destination') {
            $t.status = '下载中'
            $nm = $l -replace '^\[download\] Destination:?\s*', ''
            $t.detail = [System.IO.Path]::GetFileName($nm)
            return
        }
        if ($l -match '(?i)invalid timestamps|timestamps stream=|\[in#0/|\[out#0/') { return }
        if ($l -match '(?i)Muxing|\[Merger\]|\[ExtractAudio\]|mux') { $t.status = '封装中'; return }
    } else {
        if ($l -match '^(frame=|size=|video:\d|Press \[q\])') { return }
        if ($l -match '^\s*(Stream|Metadata|creation_time|handler_name|vendor_id|major_brand|minor_version|compatible_brands|encoder|Side data|rotate)') { return }
        if ($l -match '^\s*$') { return }
    }

    # 其余当作日志
    Add-LogLine ('[' + $t.id + '] ' + $l)
}

# ---------- 输出读取 ----------
# 引擎输出有两种形态：
#   1) yt-dlp / ffmpeg 常规信息：以 \n 或 \r 结尾，可以是完整行；
#   2) N_m3u8DL-RE、ffmpeg -stats 的进度：同一位置反复覆盖，重定向后**一个换行都没有**
#      （实测 14 秒 6MB 输出里只有 10 个换行）。所以绝不能按行读，必须按字节流增量读。
function Set-TaskField($t, [string]$name, $v) {
    if ($null -eq $t.PSObject.Properties[$name]) {
        $t | Add-Member -NotePropertyName $name -NotePropertyValue $v -Force
    } else {
        $t.$name = $v
    }
}

function Init-TaskReaders($t) {
    foreach ($k in @('Out', 'Err')) {
        $buf = New-Object byte[] 16384
        Set-TaskField $t ('buf' + $k) $buf
        Set-TaskField $t ('pend' + $k) ''
        Set-TaskField $t ('dec' + $k) ([System.Text.Encoding]::UTF8.GetDecoder())
        $st = $null
        try {
            if ($k -eq 'Out') { $st = $t.proc.StandardOutput.BaseStream } else { $st = $t.proc.StandardError.BaseStream }
        } catch { $st = $null }
        if ($null -eq $st) { Set-TaskField $t ('rd' + $k) $null; continue }
        try { Set-TaskField $t ('rd' + $k) ($st.ReadAsync($buf, 0, $buf.Length)) } catch { Set-TaskField $t ('rd' + $k) $null }
    }
    if ($null -eq $t.rdOut -and $null -eq $t.rdErr) {
        Add-LogLine ('[' + $t.id + '] 提示：读不到引擎输出，将只用磁盘增长显示大小/速度')
        Flush-Log
    }
}

# 把一段字节解码并按 \r / \n 切开；没有换行时按「最新状态」解析
function Feed-Bytes($t, [string]$which, [byte[]]$data, [int]$n) {
    if ($n -le 0) { return }
    $chars = New-Object char[] ($n + 8)
    $cn = 0
    try { $cn = $t.("dec$which").GetChars($data, 0, $n, $chars, 0) } catch { $cn = 0 }
    if ($cn -le 0) { return }
    $txt = New-Object string ($chars, 0, $cn)
    $all = ([string]$t.("pend$which")) + $txt
    # 覆盖式输出没有换行，引擎报错会混在进度里，留着供失败时回显
    $probe = $all
    if ($probe.Length -gt 800) { $probe = $probe.Substring($probe.Length - 800) }
    if ($probe -match '(?i)ERROR|Exception|failed|Unsupported|404|403') { $t.errTail = $probe }

    $lastNl = $all.LastIndexOf([char]10)
    $lastCr = $all.LastIndexOf([char]13)
    $last = $lastNl
    if ($lastCr -gt $last) { $last = $lastCr }

    if ($last -ge 0) {
        $done = $all.Substring(0, $last + 1)
        $rest = $all.Substring($last + 1)
        foreach ($piece in $done.Split([char[]]@([char]13, [char]10))) {
            if ($piece.Trim().Length -gt 0) { try { Update-TaskFromLine $t $piece } catch { } }
        }
        if ($rest.Length -gt 4000) {
            $t.lastRaw = $rest.Substring($rest.Length - 400)
            $rest = $rest.Substring($rest.Length - 2000)
        }
        $t.("pend$which") = $rest
    } else {
        # 完全没换行：覆盖式进度。只取尾部最新状态解析（避免半截数字）
        if ($all.Length -gt 600) {
            $t.lastRaw = $all.Substring($all.Length - 400)
            try { Update-TaskFromLine $t $all.Substring($all.Length - 400) } catch { }
            $t.("pend$which") = ''
        } elseif ($all.Length -gt 120) {
            try { Update-TaskFromLine $t $all } catch { }
            $t.("pend$which") = ''
        } else {
            $t.("pend$which") = $all
        }
    }
}

function Pump-Stream($t, [string]$which) {
    $guard = 0
    while ($guard -lt 200) {
        $guard++
        $rd = $t.("rd$which")
        if ($null -eq $rd) { return }
        $isDone = $false
        try { $isDone = $rd.IsCompleted } catch { $isDone = $true }
        if (-not $isDone) { return }
        $n = -1
        try { $n = [int]$rd.Result } catch { $n = -1 }
        if ($n -le 0) {
            $t.("rd$which") = $null
            $pend = [string]$t.("pend$which")
            if (-not [string]::IsNullOrWhiteSpace($pend)) {
                try { Update-TaskFromLine $t $pend } catch { }
                $t.("pend$which") = ''
            }
            return
        }
        Feed-Bytes $t $which $t.("buf$which") $n
        $st = $null
        try {
            if ($which -eq 'Out') { $st = $t.proc.StandardOutput.BaseStream } else { $st = $t.proc.StandardError.BaseStream }
        } catch { $st = $null }
        if ($null -eq $st) { $t.("rd$which") = $null; return }
        $buf2 = $t.("buf$which")
        try { $t.("rd$which") = $st.ReadAsync($buf2, 0, $buf2.Length) } catch { $t.("rd$which") = $null; return }
    }
}

function Pump-Task($t) {
    Pump-Stream $t 'Out'
    Pump-Stream $t 'Err'
}

# ---------- 任务创建 ----------
function New-DownloadTask([string]$url, [string]$referer, [string]$ua, [string]$cookie, [string]$title) {
    $script:taskSeq++
    $script:openedOnce = $false
    $od = $txtOut.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($od)) { $od = Get-DefaultOutDir }
    # 加入任务这一刻的阈值就固定下来，之后改输入框不影响已建的任务
    $minMB = Get-MinMB

    # 同一网页里的多个视频默认同名，自动加序号避免互相覆盖
    if (-not [string]::IsNullOrWhiteSpace($title)) {
        $baseName = $title
        $n = 2
        while ($n -lt 99) {
            $dup = $false
            foreach ($x in $script:tasks) {
                if ($x.title -eq $title -and $x.stage -ne 'fail') { $dup = $true; break }
            }
            if (-not $dup) {
                foreach ($e in @('.mp4', '.mkv', '.ts', '.webm', '.mp3', '.m4a')) {
                    if (Test-Path -LiteralPath (Join-Path $od ($title + $e))) { $dup = $true; break }
                }
            }
            if (-not $dup) { break }
            $title = $baseName + ' (' + $n + ')'
            $n++
        }
    }

    $t = [pscustomobject]@{
        id         = $script:taskSeq
        kind       = 'download'
        url        = $url
        referer    = $referer
        ua         = $ua
        cookie     = $cookie
        title      = $title
        outDir     = $od
        minMB      = $minMB
        minOK      = $false
        engineIdx  = $cmbEngine.SelectedIndex
        qIdx       = $cmbQ.SelectedIndex
        mode       = $cmbOut.SelectedIndex
        vq         = $cmbVQ.SelectedIndex
        live       = $chkLive.Checked
        single     = $chkSingle.Checked
        stage      = 'waiting'
        status     = '等待中'
        detail     = ''
        percent    = 0.0
        curSec     = 0.0
        totalSec   = 0.0
        proc       = $null
        taskOut    = $null
        taskErr    = $null
        item       = $null
        snap       = @{}
        pathFile   = ''
        expected   = ''
        liveSrc    = ''
        src        = ''
        convTmp    = ''
        convDst    = ''
        convDel    = $false
        tried      = 0
        convTried  = 0
        liveNoBsf  = $false
        fallback   = $false
        stageMode  = 0
        engineName = ''
        outFile    = ''
        paused     = $false
        bytesNow   = 0.0
        bytesTotal = 0.0
        speedBps   = 0.0
        speedStamp = [datetime]::MinValue
        sampleT    = [datetime]::MinValue
        sampleB    = 0.0
        outSize    = 0.0
        diskT      = [datetime]::MinValue
        diskB      = 0.0
        rdOut      = $null
        rdErr      = $null
        pendOut    = ''
        pendErr    = ''
        errTail    = ''
        totalOwn   = $false
        lastRaw    = ''
    }
    [void]$script:tasks.Add($t)

    $it = New-Object System.Windows.Forms.ListViewItem(('#' + $t.id + '  ' + $(if ($title) { $title } else { [System.IO.Path]::GetFileName($url) })))
    if ($it.Text.Length -gt 60) { $it.Text = $it.Text.Substring(0, 60) + '…' }
    [void]$it.SubItems.Add('等待中')
    [void]$it.SubItems.Add('')
    [void]$it.SubItems.Add('')
    [void]$it.SubItems.Add('')
    [void]$it.SubItems.Add($url)
    $it.Tag = $t
    [void]$lv.Items.Add($it)
    $t.item = $it
    $it.EnsureVisible()
    return $t
}

function Get-ActiveTasks {
    $a = @()
    foreach ($t in $script:tasks) {
        if ($t.stage -eq 'download' -or $t.stage -eq 'convert') { $a += $t }
    }
    return $a
}

function Start-PumpTasks {
    if ($script:pumping) { return }
    $script:pumping = $true
    try {
        while ($true) {
            $slots = 0
            foreach ($t in $script:tasks) {
                if (($t.stage -eq 'download' -or $t.stage -eq 'convert') -and -not $t.paused) { $slots++ }
            }
            if ($slots -ge $script:maxPar) { break }
            $next = $null
            foreach ($t in $script:tasks) {
                if ($t.stage -eq 'waiting' -and -not $t.paused) { $next = $t; break }
            }
            if ($null -eq $next) { break }
            if ($next.kind -eq 'convert') {
                Start-TaskConvert $next $next.src $next.mode $false
            } else {
                Start-TaskDownload $next
            }
        }
    } finally {
        $script:pumping = $false
    }
    Refresh-Ui
}

# ---------- 任务：下载阶段 ----------
function Start-TaskDownload($t) {
    $url = $t.url
    $t.stage = 'download'
    $t.status = '连接中'
    $t.percent = 0
    $t.curSec = 0
    $t.totalSec = 0
    $t.tried = 0
    $t.convTried = 0
    $t.bytesNow = 0
    $t.bytesTotal = 0
    $t.totalOwn = $false
    $t.speedBps = 0
    $t.speedStamp = [datetime]::MinValue
    $t.sampleT = [datetime]::MinValue
    $t.sampleB = 0
    $t.stageMode = $t.mode

    $outDir = $t.outDir
    if ([string]::IsNullOrWhiteSpace($outDir)) { $outDir = Get-DefaultOutDir }
    if (-not (Test-Path -LiteralPath $outDir)) {
        try { [void](New-Item -ItemType Directory -Path $outDir -Force) } catch { }
    }
    $t.snap = Get-DirSnapshot $outDir
    $t.pathFile = Join-Path $env:TEMP ('wbdl_path_' + $t.id + '.txt')
    try { if (Test-Path -LiteralPath $t.pathFile) { Remove-Item -LiteralPath $t.pathFile -Force } } catch { }

    $isHls = ($url -match '(?i)\.m3u8(\?|#|$)|\.m3u(\?|#|$)|/hls/|/playlist')
    $eng = $t.engineIdx
    if ($eng -eq 0) { $eng = 1; $t.fallback = $isHls } else { $t.fallback = $false }

    $useLive = $t.live -and $t.mode -ne 3
    $parts = New-Object System.Collections.Generic.List[string]
    $exe = $YtDlp
    $t.liveSrc = ''

    if ($useLive) {
        $exe = $FFmpeg
        $t.engineName = 'ffmpeg 实时封装'
        $nm = $t.title
        if ([string]::IsNullOrWhiteSpace($nm) -or $nm -match '(?i)^hls$') { $nm = 'video_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '_' + $t.id }
        $nm = ($nm -replace '[\\/:*?"<>|]', '_').Trim()
        if ($nm -eq '') { $nm = 'video_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '_' + $t.id }
        if ($nm.Length -gt 100) { $nm = $nm.Substring(0, 100).Trim() }
        $ext = '.mp4'
        if ($t.mode -eq 2) { $ext = '.mp3' }
        $liveOut = Join-Path $outDir ($nm + '.live' + $ext)
        $t.liveSrc = $liveOut

        [void]$parts.Add('-y'); [void]$parts.Add('-hide_banner')
        [void]$parts.Add('-loglevel'); [void]$parts.Add('info')
        [void]$parts.Add('-stats'); [void]$parts.Add('-nostdin')
        if ($t.ua -ne '') { [void]$parts.Add('-user_agent'); [void]$parts.Add((Arg $t.ua)) }
        $hl = @()
        if ($t.referer -ne '') { $hl += ('Referer: ' + $t.referer) }
        if ($t.cookie -ne '') { $hl += ('Cookie: ' + $t.cookie) }
        if ($hl.Count -gt 0) {
            # 多行请求头用 CRLF 连接，最后一条不留换行
            $hdr = ($hl -join "`r`n")
            [void]$parts.Add('-headers'); [void]$parts.Add((ArgRaw $hdr))
        }
        [void]$parts.Add('-i'); [void]$parts.Add((Arg $url))

        if ($t.mode -eq 2) {
            [void]$parts.Add('-vn')
            [void]$parts.Add('-c:a'); [void]$parts.Add('libmp3lame')
            [void]$parts.Add('-b:a'); [void]$parts.Add('192k')
            [void]$parts.Add('-f'); [void]$parts.Add('mp3')
        } elseif ($t.mode -eq 1) {
            foreach ($x in ((Get-EncArgs (Get-HwEncoder) $t.vq) -split ' ')) { if ($x -ne '') { [void]$parts.Add($x) } }
            if ($t.vq -ge 1) {
                $h = 1080
                switch ($t.vq) { 2 { $h = 720 } 3 { $h = 480 } 4 { $h = 360 } }
                [void]$parts.Add('-vf'); [void]$parts.Add("scale=-2:$h")
            }
            [void]$parts.Add('-c:a'); [void]$parts.Add('aac')
            [void]$parts.Add('-b:a'); [void]$parts.Add('160k')
            [void]$parts.Add('-movflags'); [void]$parts.Add('+frag_keyframe+empty_moov+default_base_moof')
            [void]$parts.Add('-f'); [void]$parts.Add('mp4')
        } else {
            [void]$parts.Add('-map'); [void]$parts.Add('0:v?')
            [void]$parts.Add('-map'); [void]$parts.Add('0:a?')
            [void]$parts.Add('-c'); [void]$parts.Add('copy')
            if (-not $t.liveNoBsf) { [void]$parts.Add('-bsf:a'); [void]$parts.Add('aac_adtstoasc') }
            [void]$parts.Add('-movflags'); [void]$parts.Add('+frag_keyframe+empty_moov+default_base_moof')
            [void]$parts.Add('-f'); [void]$parts.Add('mp4')
        }
        [void]$parts.Add((Arg $liveOut))
        Add-LogLine ('[' + $t.id + '] 边下边转：文件写入中即可播放')
        $t.detail = '实时写入 ' + (Split-Path -Leaf $liveOut)
    } elseif ($eng -eq 2) {
        $exe = $Nm3u8
        $t.engineName = 'N_m3u8DL-RE'
        $nm = $t.title
        if ([string]::IsNullOrWhiteSpace($nm) -or $nm -match '(?i)^hls$') { $nm = 'video_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '_' + $t.id }
        $nm = $nm -replace '[\\/:*?"<>|]', '_'
        if ($nm.Length -gt 100) { $nm = $nm.Substring(0, 100).Trim() }
        $t.expected = Join-Path $outDir ($nm + '.mp4')
        # 记下本任务的分片目录名，收尾时用于精确清理（N_m3u8DL-RE 以 --save-name 建目录）
        Set-TaskField $t 'tempName' $nm

        [void]$parts.Add((Arg $url))
        [void]$parts.Add('--save-dir'); [void]$parts.Add((Arg $outDir))
        [void]$parts.Add('--save-name'); [void]$parts.Add((Arg $nm))
        [void]$parts.Add('--auto-select')
        [void]$parts.Add('--del-after-done')
        [void]$parts.Add('--tmp-dir'); [void]$parts.Add((Arg $DlTmp))
        [void]$parts.Add('--no-log')
        [void]$parts.Add('--no-ansi-color')
        [void]$parts.Add('--ui-language'); [void]$parts.Add('en-US')
        [void]$parts.Add('--thread-count'); [void]$parts.Add('16')
        [void]$parts.Add('--download-retry-count'); [void]$parts.Add('5')
        [void]$parts.Add('--ffmpeg-binary-path'); [void]$parts.Add((Arg $FFmpeg))
        [void]$parts.Add('-M'); [void]$parts.Add('format=mp4')
        if ($t.referer -ne '') { [void]$parts.Add('-H'); [void]$parts.Add((Arg ('Referer: ' + $t.referer))) }
        if ($t.ua -ne '') { [void]$parts.Add('-H'); [void]$parts.Add((Arg ('User-Agent: ' + $t.ua))) }
        if ($t.cookie -ne '') { [void]$parts.Add('-H'); [void]$parts.Add((Arg ('Cookie: ' + $t.cookie))) }
        $t.detail = $nm + '.mp4'
    } else {
        $exe = $YtDlp
        $t.engineName = 'yt-dlp'
        [void]$parts.Add('--newline')
        [void]$parts.Add('--no-warnings')
        [void]$parts.Add('--concurrent-fragments'); [void]$parts.Add('8')
        [void]$parts.Add('--retries'); [void]$parts.Add('10')
        [void]$parts.Add('--fragment-retries'); [void]$parts.Add('20')
        [void]$parts.Add('--windows-filenames')
        [void]$parts.Add('--ffmpeg-location'); [void]$parts.Add((Arg $Bin))
        [void]$parts.Add('-P'); [void]$parts.Add((Arg $outDir))
        # 用推送来的标题当文件名（一页多视频时每条标题不同，不会互相覆盖）
        $nmYt = [string]$t.title
        if (-not [string]::IsNullOrWhiteSpace($nmYt)) {
            $nmYt = ($nmYt -replace '[\\/:*?"<>|]', '_').Trim().TrimEnd('.')
            $nmYt = $nmYt -replace '%', '%%'
            if ($nmYt.Length -gt 100) { $nmYt = $nmYt.Substring(0, 100).Trim() }
        }
        if ([string]::IsNullOrWhiteSpace($nmYt)) {
            [void]$parts.Add('-o'); [void]$parts.Add('"%(title)s.%(ext)s"')
        } else {
            [void]$parts.Add('-o'); [void]$parts.Add('"' + $nmYt + '.%(ext)s"')
        }
        [void]$parts.Add('--merge-output-format'); [void]$parts.Add('mp4/mkv')
        [void]$parts.Add('--print-to-file'); [void]$parts.Add('after_move:filepath'); [void]$parts.Add((Arg $t.pathFile))
        if ($t.single) { [void]$parts.Add('--no-playlist') }

        switch ($t.qIdx) {
            1 { $fmt = 'bv*[height<=1080]+ba/b[height<=1080]/b' }
            2 { $fmt = 'bv*[height<=720]+ba/b[height<=720]/b' }
            3 { $fmt = 'bv*[height<=480]+ba/b[height<=480]/b' }
            default { $fmt = 'bv*+ba/b' }
        }
        if ($t.qIdx -eq 4) {
            [void]$parts.Add('-f'); [void]$parts.Add('ba/b')
            [void]$parts.Add('-x'); [void]$parts.Add('--audio-format'); [void]$parts.Add('mp3')
        } else {
            [void]$parts.Add('-f'); [void]$parts.Add((Arg $fmt))
        }
        if ($t.referer -ne '') { [void]$parts.Add('--referer'); [void]$parts.Add((Arg $t.referer)) }
        if ($t.ua -ne '') { [void]$parts.Add('--user-agent'); [void]$parts.Add((Arg $t.ua)) }
        if ($t.cookie -ne '') { [void]$parts.Add('--add-header'); [void]$parts.Add((Arg ('Cookie: ' + $t.cookie))) }
        [void]$parts.Add((Arg $url))
        $t.detail = $url
        if ($t.detail.Length -gt 70) { $t.detail = $t.detail.Substring(0, 70) + '…' }
    }

    $argLine = ($parts -join ' ')
    Add-LogLine ('[' + $t.id + '] 引擎 ' + $t.engineName + ' 开始：' + $url)
    Flush-Log

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = $argLine
    $psi.WorkingDirectory = $Bin
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    try {
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    } catch { }

    try {
        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        [void]$p.Start()
    } catch {
        Add-LogLine ('[' + $t.id + '] 启动失败: ' + $_.Exception.Message)
        Flush-Log
        Finish-Task $t 'fail' ('启动失败')
        return
    }

    $t.proc = $p
    Init-TaskReaders $t
}

# ===== 分片缓存自动清理 =====
# 合并成功后删掉该任务的分片目录；下载失败（坏链 / 退流 / 分片 404）同样删掉，
# 否则这些半成品会一直堆在 bin 下，一个任务几百 MB，攒起来能把 C 盘吃满。
function Clear-TaskTemp($t) {
    try {
        $nm = [string]$t.tempName
        if ([string]::IsNullOrWhiteSpace($nm)) { return }
        $d = Join-Path $DlTmp $nm
        if (-not (Test-Path -LiteralPath $d)) { return }
        $sz = 0
        try { $sz = (Get-ChildItem -LiteralPath $d -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum } catch { }
        [System.IO.Directory]::Delete($d, $true)
        if (Test-Path -LiteralPath $d) {
            Add-LogLine ('[' + $t.id + '] 分片目录被占用，暂未清理：' + $nm)
        } else {
            Add-LogLine ('[' + $t.id + '] 已自动清理分片缓存 ' + [math]::Round($sz/1MB,1) + ' MB')
        }
        Flush-Log
    } catch {
        try { Add-LogLine ('[' + $t.id + '] 清理分片缓存失败：' + $_.Exception.Message); Flush-Log } catch { }
    }
}

# 启动兜底：清掉上一次异常退出（关机 / 强杀 / 断电）留下的分片目录
function Clear-OrphanTemp([int]$Hours) {
    try {
        if (-not (Test-Path -LiteralPath $DlTmp)) { return }
        $limit = (Get-Date).AddHours(-$Hours)
        $n = 0
        $gb = 0.0
        foreach ($d in @(Get-ChildItem -LiteralPath $DlTmp -Directory -Force -ErrorAction SilentlyContinue)) {
            if ($d.LastWriteTime -ge $limit) { continue }
            $sz = 0
            try { $sz = (Get-ChildItem -LiteralPath $d.FullName -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum } catch { }
            try { [System.IO.Directory]::Delete($d.FullName, $true); $n++; $gb += $sz } catch { }
        }
        if ($n -gt 0) {
            Add-LogLine ('启动自检：清理 ' + $n + ' 个残留分片目录，释放 ' + [math]::Round($gb/1GB, 2) + ' GB')
            Flush-Log
        }
    } catch { }
}

function On-DownloadExit($t, [int]$code) {
    $wasLive = ($t.liveSrc -ne '')
    if (-not $wasLive -and $code -ne 0 -and $t.fallback -and $t.tried -eq 0) {
        $t.tried = 1
        Add-LogLine ('[' + $t.id + '] yt-dlp 失败，改用 N_m3u8DL-RE 重试')
        Flush-Log
        $t.engineIdx = 2
        $t.percent = 0
        Start-TaskDownload $t
        return
    }

    if ($code -ne 0) {
        if ($wasLive -and (Test-Path -LiteralPath $t.liveSrc)) {
            $sz = 0
            try { $sz = (New-Object System.IO.FileInfo($t.liveSrc)).Length } catch { }
            if ($sz -gt 1048576) {
                if (Test-OutputTooSmall $t $t.liveSrc) { return }
                Add-LogLine ('[' + $t.id + '] 提前结束，已完成部分仍可用，正在整理成标准文件…')
                Flush-Log
                $t.percent = 100
                Start-TaskConvert $t $t.liveSrc $t.mode $true
                return
            }
        }
        if ($wasLive -and -not $t.liveNoBsf) {
            $sz0 = 0
            if (Test-Path -LiteralPath $t.liveSrc) { try { $sz0 = (New-Object System.IO.FileInfo($t.liveSrc)).Length } catch { } }
            if ($sz0 -lt 1048576) {
                $t.liveNoBsf = $true
                try { if (Test-Path -LiteralPath $t.liveSrc) { Remove-Item -LiteralPath $t.liveSrc -Force } } catch { }
                Add-LogLine ('[' + $t.id + '] 实时封装参数不匹配，换一种封装方式重试一次')
                Flush-Log
                $t.percent = 0
                Start-TaskDownload $t
                return
            }
        }
        Add-LogLine ('[' + $t.id + '] 下载失败（退出码 ' + $code + '）')
        $et = [string]$t.errTail
        if ($et.Trim() -ne '') {
            $et = $et.Trim()
            if ($et.Length -gt 300) { $et = $et.Substring($et.Length - 300) }
            Add-LogLine ('[' + $t.id + '] 引擎报错：' + $et)
        }
        Flush-Log
        Clear-TaskTemp $t
        Finish-Task $t 'fail' ('下载失败 ' + $code)
        return
    }

    $t.percent = 100
    $t.status = '下载完成'
    # 合并已完成，分片目录立刻删掉，不再留在 bin 里占空间
    Clear-TaskTemp $t

    if ($t.mode -eq 3) {
        Add-LogLine ('[' + $t.id + '] 当前输出设为「保持原样」，按设置不转换（想转可在任务上右键「转换为标准 MP4」）')
        Flush-Log
        $src = ''
        if ($wasLive) { $src = $t.liveSrc }
        if ($src -eq '') {
            $tmp2 = Find-NewMedia $t.outDir $t.snap
            if ($tmp2 -ne '') { $src = $tmp2 }
        }
        if ($src -ne '') {
            if (Test-OutputTooSmall $t $src) { return }
            $t.outFile = $src
            $t.detail = Split-Path -Leaf $src
        }
        Finish-Task $t 'done' '已下载'
        return
    }

    $src = ''
    if ($wasLive) {
        $src = $t.liveSrc
    } elseif ($t.engineName -eq 'yt-dlp') {
        try {
            if (Test-Path -LiteralPath $t.pathFile) {
                $lines = @(Get-Content -LiteralPath $t.pathFile -Encoding UTF8 | Where-Object { $_.Trim() -ne '' })
                if ($lines.Count -gt 0) { $src = $lines[$lines.Count - 1].Trim() }
            }
        } catch { }
        if ($src -eq '' -or -not (Test-Path -LiteralPath $src)) { $src = Find-NewMedia $t.outDir $t.snap }
    } else {
        if (Test-Path -LiteralPath $t.expected) { $src = $t.expected }
        if ($src -eq '' -or -not (Test-Path -LiteralPath $src)) { $src = Find-NewMedia $t.outDir $t.snap }
    }

    if ([string]::IsNullOrWhiteSpace($src) -or -not (Test-Path -LiteralPath $src)) {
        Add-LogLine ('[' + $t.id + '] 没找到下载产物，跳过转换')
        Flush-Log
        Finish-Task $t 'done' '已下载（未转换）'
        return
    }

    $t.src = $src
    $t.outFile = $src
    # 成品太小：直接扔掉，不浪费时间去转换
    if (Test-OutputTooSmall $t $src) { return }
    Add-LogLine ('[' + $t.id + '] 下载完成，自动开始转换')
    Flush-Log
    Start-TaskConvert $t $src $t.mode $true
}

# ---------- 任务：转换阶段 ----------
function Start-TaskConvert($t, [string]$src, [int]$mode, [bool]$delSrc) {
    if ($mode -eq 3) { Finish-Task $t 'done' '已下载'; return }
    if (-not (Test-Path -LiteralPath $src)) { Finish-Task $t 'done' '文件不存在'; return }

    $dir = Split-Path -Parent $src
    if ([string]::IsNullOrWhiteSpace($dir)) { $dir = $t.outDir }
    $bn = [System.IO.Path]::GetFileNameWithoutExtension($src)
    $bn = $bn -replace '\.live$', ''
    if ([string]::IsNullOrWhiteSpace($bn)) { $bn = 'video' }
    $ext = '.mp4'
    if ($mode -eq 2) { $ext = '.mp3' }

    $t.convDst = Join-Path $dir ($bn + $ext)
    $t.convTmp = Join-Path $dir ($bn + '.conv' + $ext)
    $t.convDel = $delSrc
    $t.stageMode = $mode
    $t.stage = 'convert'
    $t.percent = 0
    $t.totalSec = 0
    $t.curSec = 0
    $t.status = '转换中'
    $t.detail = (Split-Path -Leaf $t.convDst)

    $parts = New-Object System.Collections.Generic.List[string]
    [void]$parts.Add('-y'); [void]$parts.Add('-hide_banner')
    [void]$parts.Add('-loglevel'); [void]$parts.Add('info')
    [void]$parts.Add('-stats'); [void]$parts.Add('-nostdin')
    if ($src -match '(?i)\.m3u8?$') { [void]$parts.Add('-allowed_extensions'); [void]$parts.Add('ALL') }
    [void]$parts.Add('-i'); [void]$parts.Add((Arg $src))

    switch ($mode) {
        0 {
            [void]$parts.Add('-map'); [void]$parts.Add('0:v?')
            [void]$parts.Add('-map'); [void]$parts.Add('0:a?')
            [void]$parts.Add('-c'); [void]$parts.Add('copy')
            [void]$parts.Add('-sn'); [void]$parts.Add('-dn')
            [void]$parts.Add('-movflags'); [void]$parts.Add('+faststart')
            [void]$parts.Add('-f'); [void]$parts.Add('mp4')
        }
        1 {
            $enc = Get-HwEncoder
            if ($t.convTried -ge 1 -and $enc -ne 'libx264') { $enc = 'libx264' }
            [void]$parts.Add('-map'); [void]$parts.Add('0:v:0?')
            [void]$parts.Add('-map'); [void]$parts.Add('0:a:0?')
            foreach ($x in ((Get-EncArgs $enc $t.vq) -split ' ')) { if ($x -ne '') { [void]$parts.Add($x) } }
            if ($t.vq -ge 1) {
                $h = 1080
                switch ($t.vq) { 2 { $h = 720 } 3 { $h = 480 } 4 { $h = 360 } }
                [void]$parts.Add('-vf'); [void]$parts.Add("scale=-2:$h")
            }
            [void]$parts.Add('-c:a'); [void]$parts.Add('aac')
            [void]$parts.Add('-b:a'); [void]$parts.Add('160k')
            [void]$parts.Add('-movflags'); [void]$parts.Add('+faststart')
            [void]$parts.Add('-f'); [void]$parts.Add('mp4')
        }
        2 {
            [void]$parts.Add('-vn')
            [void]$parts.Add('-c:a'); [void]$parts.Add('libmp3lame')
            [void]$parts.Add('-b:a'); [void]$parts.Add('192k')
            [void]$parts.Add('-f'); [void]$parts.Add('mp3')
        }
    }
    [void]$parts.Add((Arg $t.convTmp))

    Add-LogLine ('[' + $t.id + '] 转换开始 → ' + (Split-Path -Leaf $t.convDst))
    Flush-Log

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FFmpeg
    $psi.Arguments = ($parts -join ' ')
    $psi.WorkingDirectory = $Bin
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    try {
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    } catch { }

    try {
        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        [void]$p.Start()
    } catch {
        Add-LogLine ('[' + $t.id + '] 转换启动失败: ' + $_.Exception.Message)
        Flush-Log
        Finish-Task $t 'done' '转换未执行'
        return
    }

    $t.proc = $p
    $t.taskOut = $null
    $t.taskErr = $null
    try { $t.taskErr = $p.StandardError.ReadLineAsync() } catch { }
    try { $t.taskOut = $p.StandardOutput.ReadLineAsync() } catch { }
}

function On-ConvertExit($t, [int]$code) {
    $tmpOk = $false
    if (Test-Path -LiteralPath $t.convTmp) {
        try { if ((New-Object System.IO.FileInfo($t.convTmp)).Length -gt 0) { $tmpOk = $true } } catch { }
    }

    if ($code -ne 0 -or -not $tmpOk) {
        try { if (Test-Path -LiteralPath $t.convTmp) { Remove-Item -LiteralPath $t.convTmp -Force } } catch { }
        if ($t.stageMode -eq 0 -and $t.convTried -eq 0) {
            $t.convTried = 1
            Add-LogLine ('[' + $t.id + '] 这个文件不适合无损转封装，自动改用重新编码')
            Flush-Log
            Start-TaskConvert $t $t.src 1 $t.convDel
            return
        }
        if ($t.stageMode -eq 1 -and $t.convTried -le 1 -and (Get-HwEncoder) -ne 'libx264') {
            $t.convTried = 2
            Add-LogLine ('[' + $t.id + '] 硬件编码失败，自动改用 CPU 编码')
            Flush-Log
            Start-TaskConvert $t $t.src 1 $t.convDel
            return
        }
        Add-LogLine ('[' + $t.id + '] 转换失败（退出码 ' + $code + '），原文件已保留')
        Flush-Log
        Finish-Task $t 'fail' '转换失败'
        return
    }

    try {
        if ($t.src -ne $t.convDst -and (Test-Path -LiteralPath $t.convDst)) {
            Remove-Item -LiteralPath $t.convDst -Force
        }
        Move-Item -LiteralPath $t.convTmp -Destination $t.convDst -Force
        if ($t.convDel -and $t.src -ne $t.convDst) {
            try { Remove-Item -LiteralPath $t.src -Force } catch { }
        }
        $sz = 0
        try { $sz = (New-Object System.IO.FileInfo($t.convDst)).Length / 1MB } catch { }
        $t.outFile = $t.convDst
        $t.percent = 100
        Add-LogLine ('[' + $t.id + '] 完成：' + (Split-Path -Leaf $t.convDst) + '  ' + [math]::Round($sz, 1) + ' MB')
        Flush-Log
        Finish-Task $t 'done' '完成'
    } catch {
        Add-LogLine ('[' + $t.id + '] 保存失败: ' + $_.Exception.Message)
        Flush-Log
        Finish-Task $t 'fail' '保存失败'
    }
}

function Finish-Task($t, [string]$state, [string]$note) {
    $t.proc = $null
    $t.taskOut = $null
    $t.taskErr = $null
    $t.paused = $false
    $t.speedBps = 0
    if ($state -eq 'done') {
        $t.stage = 'done'
        $t.percent = 100
        $t.status = '完成'
        if ($note) { $t.detail = $note }
        if ($t.outFile) { $t.detail = Split-Path -Leaf $t.outFile }
        try { if ($t.outFile -and (Test-Path -LiteralPath $t.outFile)) { $t.outSize = (New-Object System.IO.FileInfo($t.outFile)).Length } } catch { }
        if ($t.outSize -le 0 -and $t.bytesNow -gt 0) { $t.outSize = $t.bytesNow }
    } elseif ($state -eq 'skip') {
        $t.stage = 'skip'
        $t.status = '太小跳过'
        $t.percent = 0
        $t.speedBps = 0
        $t.bytesNow = 0
        $t.bytesTotal = 0
        if ($note) { $t.detail = $note }
    } else {
        $t.stage = 'fail'
        $t.status = '失败'
        $t.speedBps = 0
        if ($note) { $t.detail = $note }
    }
    Start-PumpTasks
    Update-Overall
    if ($chkOpenAfter.Checked -and -not $script:openedOnce) {
        $anyActive = (Get-ActiveTasks).Count -gt 0
        $anyWaiting = $false
        foreach ($x in $script:tasks) { if ($x.stage -eq 'waiting') { $anyWaiting = $true } }
        if (-not $anyActive -and -not $anyWaiting) {
            $script:openedOnce = $true
            try { if (Test-Path -LiteralPath $txtOut.Text.Trim()) { Invoke-Item -Path $txtOut.Text.Trim() } } catch { }
        }
    }
}

function Kill-TaskProc($t) {
    if ($null -eq $t.proc) { return }
    try {
        $procId = $t.proc.Id
        try {
            foreach ($k in @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$procId" -ErrorAction SilentlyContinue)) {
                try { Stop-Process -Id $k.Id -Force -ErrorAction SilentlyContinue } catch { }
            }
        } catch { }
        try { $t.proc.Kill() } catch { }
        try { $t.proc.Dispose() } catch { }
    } catch { }
    $t.proc = $null
    $t.taskOut = $null
    $t.taskErr = $null
}

# ---------- 小于设定大小的任务：直接放弃并删掉产物 ----------
function Remove-TaskOutput($t, [string]$file) {
    $paths = New-Object System.Collections.ArrayList
    if (-not [string]::IsNullOrWhiteSpace($file)) { [void]$paths.Add($file) }
    foreach ($p in @($t.liveSrc, $t.expected, $t.convTmp, $t.convDst)) {
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        if (-not $paths.Contains($p)) { [void]$paths.Add($p) }
    }
    # yt-dlp 自己命名的产物：地址记在 pathFile 里
    try {
        if ($t.pathFile -and (Test-Path -LiteralPath $t.pathFile)) {
            foreach ($ln in @(Get-Content -LiteralPath $t.pathFile -Encoding UTF8)) {
                $ln = $ln.Trim()
                if ($ln -ne '' -and -not $paths.Contains($ln)) { [void]$paths.Add($ln) }
            }
        }
    } catch { }
    foreach ($p in $paths) {
        if (-not (Test-Path -LiteralPath $p)) { continue }
        try {
            Remove-Item -LiteralPath $p -Force -ErrorAction Stop
            Add-LogLine ('[' + $t.id + '] 已删除：' + (Split-Path -Leaf $p))
        } catch { }
    }
}

# 放弃一个任务：结束进程 → 清分片 → 删产物 → 标为「太小跳过」
function Skip-SmallTask($t, [string]$why, [string]$file) {
    $mb = 0.0
    try { $mb = [double]$t.minMB } catch { $mb = 0.0 }
    Kill-TaskProc $t
    Start-Sleep -Milliseconds 200
    Clear-TaskTemp $t
    Remove-TaskOutput $t $file
    $t.paused = $false
    $t.stage = 'skip'
    $t.status = '太小跳过'
    $t.percent = 0
    $t.speedBps = 0
    $t.bytesNow = 0
    $t.bytesTotal = 0
    $t.outFile = ''
    $t.outSize = 0
    if ($why) { $t.detail = $why + '，已跳过' } else { $t.detail = ('小于 ' + $mb + ' MB，已跳过') }
    Add-LogLine ('[' + $t.id + '] ' + $(if ($why) { $why } else { '文件太小' }) + '（阈值 ' + $mb + ' MB），已放弃下载并删除文件')
    Flush-Log
    Start-PumpTasks
    Update-Overall
}

# 下载途中：总量已知且小于阈值就立刻放弃（省流量、省时间）
function Test-TaskTooSmall($t) {
    if ($null -eq $t -or $t.stage -ne 'download') { return }
    $mb = 0.0
    try { $mb = [double]$t.minMB } catch { return }
    if ($mb -le 0) { return }
    if ($t.minOK) { return }
    $lim = $mb * 1048576
    # 已经超过阈值：这条以后不用再判
    if ($t.bytesNow -ge $lim) { $t.minOK = $true; return }
    if ($t.bytesTotal -le 0) { return }
    # totalOwn = 引擎自己报了真实总量（N_m3u8DL-RE 的 163.8MB/325.8MB、yt-dlp 的 of ~317MiB），可以直接信
    # 否则 bytesTotal 只是「已下 ÷ 百分比」反推出来的估值，只有进度很大、已下够多、且明显低于阈值时才敢用
    $trust = $t.totalOwn
    if (-not $trust) {
        $trust = ($t.percent -ge 10 -and $t.bytesNow -ge 2097152 -and $t.bytesTotal -lt ($lim * 0.7))
    }
    if (-not $trust) { return }
    if ($t.bytesTotal -lt $lim) {
        Skip-SmallTask $t ('总量只有 ' + [math]::Round($t.bytesTotal / 1MB, 2) + ' MB') ''
    }
}

# 下载完成：成品文件小于阈值就删掉，不进入转换
function Test-OutputTooSmall($t, [string]$file) {
    if ($null -eq $t) { return $false }
    $mb = 0.0
    try { $mb = [double]$t.minMB } catch { return $false }
    if ($mb -le 0) { return $false }
    if ([string]::IsNullOrWhiteSpace($file)) { return $false }
    if (-not (Test-Path -LiteralPath $file)) { return $false }
    $len = 0.0
    try { $len = (New-Object System.IO.FileInfo($file)).Length } catch { return $false }
    if ($len -ge ($mb * 1048576)) { return $false }
    Skip-SmallTask $t ('成品只有 ' + [math]::Round($len / 1MB, 2) + ' MB') $file
    return $true
}

function Get-ProcTree([int]$rootId) {
    $ids = New-Object System.Collections.ArrayList
    $all = @()
    try { $all = @(Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId -ErrorAction Stop) } catch { $all = @() }
    if ($all.Count -eq 0) { [void]$ids.Add($rootId); return $ids }
    $kids = @{}
    foreach ($p in $all) {
        $pp = [int]$p.ParentProcessId
        if (-not $kids.ContainsKey($pp)) { $kids[$pp] = New-Object System.Collections.ArrayList }
        [void]$kids[$pp].Add([int]$p.ProcessId)
    }
    $stack = New-Object System.Collections.Stack
    $stack.Push($rootId)
    $seen = @{}
    while ($stack.Count -gt 0) {
        $cur = [int]$stack.Pop()
        if ($seen.ContainsKey($cur)) { continue }
        $seen[$cur] = 1
        [void]$ids.Add($cur)
        if ($kids.ContainsKey($cur)) { foreach ($k in $kids[$cur]) { $stack.Push($k) } }
    }
    return $ids
}

function Set-ProcTreeFrozen($t, [bool]$freeze) {
    if ($null -eq $t.proc) { return $false }
    $rootId = 0
    try { $rootId = $t.proc.Id } catch { return $false }
    $ids = Get-ProcTree $rootId
    $ok = $false
    foreach ($id in $ids) {
        try {
            $hp = [System.Diagnostics.Process]::GetProcessById([int]$id)
            if ($script:canSuspend) {
                # 主路径：一次冻结整个进程（ntdll）
                $h = $hp.Handle
                if ($freeze) { [void][WBSusp]::NtSuspendProcess($h) } else { [void][WBSusp]::NtResumeProcess($h) }
                $ok = $true
            } else {
                # 兜底：逐个线程挂起（不需要运行时编译）
                foreach ($th in $hp.Threads) {
                    try {
                        if ($freeze) { $th.Suspend() } else { $th.Resume() }
                        $ok = $true
                    } catch { }
                }
            }
        } catch { }
    }
    return $ok
}

# 用产物文件增长估算实时速度（边下边转 / 转换阶段没有现成的速度字段）
# 正在增长的那个文件（边下边转 / 转换 / N_m3u8DL-RE 直接写目标文件）
function Resolve-ProgressFile($t, [datetime]$now) {
    if ($t.liveSrc -ne '') { return $t.liveSrc }
    if ($t.stage -eq 'convert') { if ($t.convTmp -ne '') { return $t.convTmp }; return '' }
    if ($t.stage -ne 'download') { return '' }
    if ($t.expected) {
        try { if ([System.IO.File]::Exists($t.expected)) { return $t.expected } } catch { }
    }
    # 兜底：目录里快照之外最大的那个文件（限速 1 秒扫一次，避免拖慢界面）
    if (($now - $t.diskT).TotalSeconds -lt 1.0) { return '' }
    $t.diskT = $now
    $best = 0.0
    $bp = ''
    try {
        foreach ($f in [System.IO.Directory]::GetFiles($t.outDir)) {
            if ($t.snap -and $t.snap.ContainsKey($f)) { continue }
            $l = 0.0
            try { $l = (New-Object System.IO.FileInfo($f)).Length } catch { continue }
            if ($l -gt $best) { $best = $l; $bp = $f }
        }
    } catch { }
    return $bp
}

# 用产物文件增长估算实时速度（引擎自己没报速度时）
function Sample-TaskFiles($t, [datetime]$now) {
    if ($t.paused) { $t.speedBps = 0; return }
    if ($t.stage -ne 'download' -and $t.stage -ne 'convert') { return }
    $f = Resolve-ProgressFile $t $now
    if ($f -eq '') { return }
    $sz = 0.0
    try { if ([System.IO.File]::Exists($f)) { $sz = (New-Object System.IO.FileInfo($f)).Length } } catch { }
    if ($sz -le 0) { return }

    $byDisk = ($t.engineName -eq 'N_m3u8DL-RE') -or ($t.liveSrc -ne '') -or ($t.stage -eq 'convert') -or ($t.speedBps -le 0)
    if ($byDisk) { $t.bytesNow = $sz }
    if ($t.stage -eq 'convert' -and $t.bytesTotal -le 0) {
        try {
            if ($t.src -ne '' -and [System.IO.File]::Exists($t.src)) { $t.bytesTotal = (New-Object System.IO.FileInfo($t.src)).Length }
        } catch { }
    }
    if ($t.sampleT -ne [datetime]::MinValue) {
        $dt = ($now - $t.sampleT).TotalSeconds
        if ($dt -ge 0.35) {
            $inst = ($sz - $t.sampleB) / $dt
            if ($inst -lt 0) { $inst = 0 }
            if ($byDisk) {
                if ($t.speedBps -le 0) { $t.speedBps = $inst } else { $t.speedBps = $t.speedBps * 0.55 + $inst * 0.45 }
            }
            $t.sampleT = $now
            $t.sampleB = $sz
        }
    } else {
        $t.sampleT = $now
        $t.sampleB = $sz
    }
    # N_m3u8DL-RE 不报总量，用「已下 / 百分比」反推总量，界面才有 已下载/总量
    if ($t.stage -eq 'download' -and $t.engineName -eq 'N_m3u8DL-RE' -and $t.bytesNow -gt 0 -and $t.percent -ge 3) {
        if (-not $t.totalOwn) {
            $est = $t.bytesNow * 100.0 / $t.percent
            if ($est -gt 0) {
                if ($t.bytesTotal -le 0) { $t.bytesTotal = $est } else { $t.bytesTotal = $t.bytesTotal * 0.6 + $est * 0.4 }
            }
        }
    }
}

function Pause-Task($t) {
    if ($null -eq $t) { return }
    if ($t.stage -eq 'done' -or $t.stage -eq 'fail') { return }
    if ($t.paused) { return }
    if ($null -eq $t.proc) {
        $t.paused = $true
        if ($t.stage -ne 'waiting') { $t.stage = 'waiting'; $t.percent = 0; $t.bytesNow = 0 }
        $t.status = '已暂停'
        $t.speedBps = 0
        Add-LogLine ('[' + $t.id + '] 已暂停（还没真正开始下载）')
        Flush-Log
        return
    }
    $ok = Set-ProcTreeFrozen $t $true
    if (-not $ok) {
        Kill-TaskProc $t
        $t.paused = $true
        $t.stage = 'waiting'
        $t.percent = 0
        $t.bytesNow = 0
        $t.speedBps = 0
        $t.status = '已暂停'
        Add-LogLine ('[' + $t.id + '] 已暂停（这台机器不支持冻结进程，继续时会重新开始下载）')
        Flush-Log
        return
    }
    $t.paused = $true
    $t.status = '已暂停'
    $t.speedBps = 0
    $t.sampleT = [datetime]::MinValue
    Add-LogLine ('[' + $t.id + '] 已暂停（进程已冻结，继续时从原处接着下）')
    Flush-Log
}

function Resume-Task($t) {
    if ($null -eq $t) { return }
    if (-not $t.paused) { return }
    if ($t.stage -eq 'done' -or $t.stage -eq 'fail') { $t.paused = $false; return }
    $t.paused = $false
    $t.sampleT = [datetime]::MinValue
    $t.speedStamp = [datetime]::MinValue
    if ($null -ne $t.proc) {
        $ok = Set-ProcTreeFrozen $t $false
        if ($ok) {
            if ($t.stage -eq 'convert') { $t.status = '转换中' } else { $t.status = '下载中' }
            Add-LogLine ('[' + $t.id + '] 已继续')
            Flush-Log
            return
        }
        Kill-TaskProc $t
    }
    $t.stage = 'waiting'
    $t.status = '等待中'
    $t.percent = 0
    $t.bytesNow = 0
    $t.bytesTotal = 0
    $t.speedBps = 0
    Add-LogLine ('[' + $t.id + '] 已继续')
    Flush-Log
    Start-PumpTasks
}

function Restart-Task($t) {
    if ($null -eq $t) { return }
    Kill-TaskProc $t
    if ($t.convTmp -ne '' -and (Test-Path -LiteralPath $t.convTmp)) {
        try { Remove-Item -LiteralPath $t.convTmp -Force } catch { }
    }
    $t.paused = $false
    $t.stage = 'waiting'
    $t.status = '等待中'
    $t.percent = 0
    $t.curSec = 0
    $t.totalSec = 0
    $t.bytesNow = 0
    $t.bytesTotal = 0
    $t.speedBps = 0
    $t.speedStamp = [datetime]::MinValue
    $t.sampleT = [datetime]::MinValue
    $t.sampleB = 0
    $t.outSize = 0
    $t.tried = 0
    $t.convTried = 0
    $t.fallback = $false
    $t.liveNoBsf = $false
    $t.outFile = ''
    $t.convTmp = ''
    # 重新开始时按输入框当前的值重算阈值（改完数值再点重新开始就生效）
    try { if ($t.kind -ne 'convert') { $t.minMB = Get-MinMB } } catch { }
    $t.minOK = $false
    if ($t.kind -eq 'convert') { $t.src = $t.url; $t.detail = [System.IO.Path]::GetFileName($t.url) }
    else { $t.detail = $t.url }
    Add-LogLine ('[' + $t.id + '] 重新开始')
    Flush-Log
    Start-PumpTasks
    Update-Overall
}

function Delete-Task($t) {
    if ($null -eq $t) { return }
    Kill-TaskProc $t
    $tmp = $t.convTmp
    if ($tmp -ne '' -and (Test-Path -LiteralPath $tmp)) {
        try { Remove-Item -LiteralPath $tmp -Force } catch { }
    }
    try { if ($null -ne $t.item) { [void]$lv.Items.Remove($t.item) } } catch { }
    [void]$script:tasks.Remove($t)
    Add-LogLine ('[' + $t.id + '] 已从列表删除（已下载完成或正在下的文件都保留在磁盘）')
    Flush-Log
    Start-PumpTasks
    Update-Overall
}

function Stop-Task($t) {
    if ($null -eq $t) { return }
    if ($null -eq $t.proc) {
        if ($t.stage -eq 'waiting') {
            $t.paused = $false
            $t.stage = 'fail'
            $t.status = '已取消'
            $t.detail = '已取消'
            Add-LogLine ('[' + $t.id + '] 已取消（排队中）')
            Flush-Log
            Start-PumpTasks
            Update-Overall
        }
        return
    }
    Kill-TaskProc $t
    # 手动停止后同样清掉分片缓存：半成品没有保留价值，留着只会把磁盘吃满
    Start-Sleep -Milliseconds 300
    Clear-TaskTemp $t
    if ($t.convTmp -ne '' -and (Test-Path -LiteralPath $t.convTmp)) {
        try { Remove-Item -LiteralPath $t.convTmp -Force } catch { }
    }
    $t.paused = $false
    $t.speedBps = 0
    $t.stage = 'fail'
    $t.status = '已停止'
    $t.detail = '已停止'
    Add-LogLine ('[' + $t.id + '] 已手动停止')
    Flush-Log
    Start-PumpTasks
    Update-Overall
}

function Get-SelectedTasks {
    $r = New-Object System.Collections.ArrayList
    foreach ($it in @($lv.SelectedItems)) {
        if ($null -ne $it -and $null -ne $it.Tag) { [void]$r.Add($it.Tag) }
    }
    return $r
}

function Invoke-PauseToggle {
    $sel = Get-SelectedTasks
    if ($sel.Count -eq 0) { $lblStatus.Text = '请先在列表里选中要操作的任务'; return }
    $anyRunning = $false
    foreach ($t in $sel) { if (-not $t.paused -and ($t.stage -eq 'download' -or $t.stage -eq 'convert' -or $t.stage -eq 'waiting')) { $anyRunning = $true } }
    foreach ($t in $sel) {
        if ($anyRunning) { if (-not $t.paused) { Pause-Task $t } }
        else { if ($t.paused) { Resume-Task $t } }
    }
    Update-Overall
}

# ---------- 界面刷新 ----------
function Get-SizeText($t) {
    if ($t.stage -eq 'done') {
        if ($t.outSize -le 0) { return '' }
        return (Fmt-Short $t.outSize)
    }
    if ($t.bytesTotal -gt 0) {
        if ($t.bytesNow -gt 0) {
            $n2 = $t.bytesNow
            if ($n2 -gt $t.bytesTotal) { $n2 = $t.bytesTotal }
            return (Fmt-Short $n2) + '/' + (Fmt-Short $t.bytesTotal)
        }
        return (Fmt-Short $t.bytesTotal)
    }
    if ($t.bytesNow -gt 0) { return (Fmt-Short $t.bytesNow) }
    return ''
}

function Update-Overall {
    $n = $script:tasks.Count
    if ($n -eq 0) {
        $prog.Value = 0
        $lblStatus.Text = '就绪'
        return
    }
    $sum = 0.0
    $active = 0
    $done = 0
    $wait = 0
    $pause = 0
    $skip = 0
    foreach ($t in $script:tasks) {
        $st = ''
        $pc = ''
        $rate = ''
        if ($t.paused) {
            $pause++
            if ($t.stage -eq 'convert') { $sum += 50 + $t.percent * 0.5; $pc = ('{0:N0}%' -f $t.percent) }
            elseif ($t.stage -eq 'download') { $sum += $t.percent * 0.5; $pc = ('{0:N0}%' -f $t.percent) }
            $st = '已暂停'
        } else {
            switch ($t.stage) {
                'waiting' { $sum += 0; $wait++; $st = '等待中'; $pc = '' }
                'download' { $sum += $t.percent * 0.5; $active++; $st = $t.status; $pc = ('{0:N0}%' -f $t.percent); $rate = Fmt-Rate $t.speedBps }
                'convert' { $sum += 50 + $t.percent * 0.5; $active++; $st = '转换中'; $pc = ('{0:N0}%' -f $t.percent); $rate = Fmt-Rate $t.speedBps }
                'done' { $sum += 100; $done++; $st = '完成'; $pc = '100%' }
                'skip' { $sum += 100; $skip++; $st = '太小跳过'; $pc = '' }
                default { $sum += 100; $st = $t.status; $pc = '' }
            }
        }
        if ($null -ne $t.item) {
            $t.item.SubItems[1].Text = $st
            $t.item.SubItems[2].Text = $pc
            $t.item.SubItems[3].Text = Get-SizeText $t
            $t.item.SubItems[4].Text = $rate
            $t.item.SubItems[5].Text = $t.detail
        }
    }
    $p = [int](1000 * $sum / (100.0 * $n))
    if ($p -lt 0) { $p = 0 }
    if ($p -gt 1000) { $p = 1000 }
    try { $prog.Value = $p } catch { }
    $lblStatus.Text = '任务 ' + $n + ' 个：运行 ' + $active + ' · 等待 ' + $wait + ' · 暂停 ' + $pause + ' · 完成 ' + $done + $(if ($skip -gt 0) { ' · 跳过 ' + $skip } else { '' })
}

function Refresh-Ui {
    Update-Overall
}

# ---------- 加入任务 ----------
function Add-DownloadTask([string]$url, [string]$title, [string]$referer, [string]$ua, [string]$cookie) {
    if ([string]::IsNullOrWhiteSpace($referer)) { $referer = $txtRef.Text.Trim() }
    if ([string]::IsNullOrWhiteSpace($ua)) { $ua = $txtUA.Text.Trim() }
    if ([string]::IsNullOrWhiteSpace($title)) { $title = $txtName.Text.Trim() }
    $t = New-DownloadTask $url $referer $ua $cookie $title
    Start-PumpTasks
    return $t
}

# ---------- 浏览器推送：本地接收服务 ----------
function Send-HttpJson($stream, [string]$json, [string]$code) {
    $payload = [System.Text.Encoding]::UTF8.GetBytes($json)
    $head = "HTTP/1.1 $code`r`nContent-Type: application/json; charset=utf-8`r`nAccess-Control-Allow-Origin: *`r`nAccess-Control-Allow-Headers: *`r`nAccess-Control-Allow-Methods: GET,POST,OPTIONS`r`nCache-Control: no-store`r`nContent-Length: $($payload.Length)`r`nConnection: close`r`n`r`n"
    $hb = [System.Text.Encoding]::ASCII.GetBytes($head)
    $stream.Write($hb, 0, $hb.Length)
    if ($payload.Length -gt 0) { $stream.Write($payload, 0, $payload.Length) }
    $stream.Flush()
}

function Handle-Client($client) {
    $client.ReceiveTimeout = 3000
    $client.SendTimeout = 3000
    $ns = $client.GetStream()
    $ms = New-Object System.IO.MemoryStream
    $buf = New-Object byte[] 8192
    $all = $null
    $headEnd = -1
    for ($i = 0; $i -lt 12; $i++) {
        $n = $ns.Read($buf, 0, $buf.Length)
        if ($n -le 0) { break }
        $ms.Write($buf, 0, $n)
        $all = $ms.ToArray()
        $headText = [System.Text.Encoding]::ASCII.GetString($all)
        $headEnd = $headText.IndexOf("`r`n`r`n")
        if ($headEnd -ge 0) {
            $cl = 0
            $m = [regex]::Match($headText.Substring(0, $headEnd), '(?im)^Content-Length:\s*(\d+)')
            if ($m.Success) { $cl = [int]$m.Groups[1].Value }
            if (($all.Length - ($headEnd + 4)) -ge $cl) { break }
        }
    }
    if ($headEnd -lt 0) { Send-HttpJson $ns '{"ok":false,"msg":"bad request"}' '400 Bad Request'; return }

    $headText = [System.Text.Encoding]::ASCII.GetString($all)
    $firstLine = ($headText -split "`r`n")[0]
    $path = ''
    if ($firstLine -match '^\S+\s+(\S+)') { $path = $Matches[1] }

    if ($firstLine.StartsWith('OPTIONS')) { Send-HttpJson $ns '{"ok":true}' '200 OK'; return }

    $lenMatch = [regex]::Match($headText.Substring(0, $headEnd), '(?im)^Content-Length:\s*(\d+)')
    $bodyLen = 0
    if ($lenMatch.Success) { $bodyLen = [int]$lenMatch.Groups[1].Value }
    $bodyText = ''
    if ($bodyLen -gt 0 -and $all.Length -ge ($headEnd + 4)) {
        $avail = $all.Length - ($headEnd + 4)
        if ($avail -gt $bodyLen) { $avail = $bodyLen }
        $bodyText = [System.Text.Encoding]::UTF8.GetString($all, $headEnd + 4, $avail)
    }

    if ($path -like '*ping*') {
        $busyFlag = 'false'
        if ((Get-ActiveTasks).Count -gt 0) { $busyFlag = 'true' }
        Send-HttpJson $ns ('{"ok":true,"app":"video-downloader","busy":' + $busyFlag + ',"tasks":' + $script:tasks.Count + '}') '200 OK'
        return
    }

    if ($path -like '*add*') {
        $obj = $null
        try { $obj = $bodyText | ConvertFrom-Json } catch { }
        if ($null -eq $obj) { Send-HttpJson $ns '{"ok":false,"msg":"bad json"}' '400 Bad Request'; return }
        if ($obj.token -ne $ServerToken) { Send-HttpJson $ns '{"ok":false,"msg":"bad token"}' '403 Forbidden'; return }
        if ([string]::IsNullOrWhiteSpace([string]$obj.url)) { Send-HttpJson $ns '{"ok":false,"msg":"empty url"}' '400 Bad Request'; return }
        $u = [string]$obj.url
        if ($u -notmatch '^[a-zA-Z][a-zA-Z0-9+\.\-]*://') { Send-HttpJson $ns '{"ok":false,"msg":"invalid url"}' '400 Bad Request'; return }

        if ($obj.referer) { $rf = [string]$obj.referer } else { $rf = '' }
        if ($obj.ua) { $uax = [string]$obj.ua } else { $uax = '' }
        if ($obj.cookie) { $ck = [string]$obj.cookie } else { $ck = '' }
        $ttl = ''
        if ($obj.title) { $ttl = [string]$obj.title }
        $t = Add-DownloadTask $u $ttl $rf $uax $ck
        try {
            if ($form.WindowState -eq 'Minimized') { $form.WindowState = 'Normal' }
            $form.Activate()
            $form.TopMost = $true
            $form.TopMost = $false
        } catch { }
        $stateTxt = '已加入任务 #' + $t.id
        if ($t.stage -eq 'waiting') { $stateTxt = '已排队（当前 ' + (Get-ActiveTasks).Count + ' 个任务在跑）' }
        Send-HttpJson $ns ('{"ok":true,"msg":"' + $stateTxt + '","task":' + $t.id + '}') '200 OK'
        return
    }

    Send-HttpJson $ns '{"ok":true,"app":"video-downloader"}' '200 OK'
}

function Start-LocalServer {
    try {
        $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $ServerPort)
        $l.Start()
        $script:srv = $l
        $lblServer.Text = '接收服务：' + $ServerPort + ' ✓ 可推送'
        $lblServer.ForeColor = $CGreen
    } catch {
        $script:srv = $null
        $lblServer.Text = '接收服务：端口被占用'
        $lblServer.ForeColor = $CRed
        Add-LogLine ('本地接收服务启动失败：' + $_.Exception.Message)
        Add-LogLine '（不影响手动粘贴下载，但浏览器推送不可用）'
        Flush-Log
    }
}

function Poll-LocalServer {
    if ($null -eq $script:srv) { return }
    $guard = 0
    while ($guard -lt 4) {
        $pending = $false
        try { $pending = $script:srv.Pending() } catch { $pending = $false }
        if (-not $pending) { break }
        $guard++
        $client = $null
        try {
            $client = $script:srv.AcceptTcpClient()
            Handle-Client $client
        } catch {
            Add-LogLine ('推送处理异常：' + $_.Exception.Message)
        } finally {
            if ($null -ne $client) { try { $client.Close() } catch { } }
        }
    }
}

# ---------- 定时器 ----------
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 250
$timer.Add_Tick({
    try { Poll-LocalServer } catch { }
    $changed = $false
    $nowTick = Get-Date
    foreach ($t in $script:tasks) {
        if ($t.paused) {
            $t.speedBps = 0
            if ($null -eq $t.proc) { continue }
        } else {
            if ($t.stage -eq 'download' -or $t.stage -eq 'convert') { try { Sample-TaskFiles $t $nowTick } catch { } }
            # 小于设定大小就立刻放弃，不必等下完
            if ($t.stage -eq 'download' -and $t.minMB -gt 0) {
                try { Test-TaskTooSmall $t } catch { }
                if ($t.stage -ne 'download') { $changed = $true; continue }
            }
            if ($null -eq $t.proc) { continue }
            try { Pump-Task $t } catch { }
        }
        $done = $false
        try { $done = $t.proc.HasExited } catch { $done = $true }
        if (-not $done) { continue }
        # 进程退出后管道里可能还有最后一段（含最后的进度/报错），先排空再判定结果
        for ($i = 0; $i -lt 3; $i++) {
            try { Pump-Task $t } catch { }
            if ($null -eq $t.rdOut -and $null -eq $t.rdErr) { break }
        }
        $code = -1
        try { $code = $t.proc.ExitCode } catch { }
        try { $t.proc.Dispose() } catch { }
        $t.proc = $null
        $changed = $true
        if ($t.stage -eq 'convert') { On-ConvertExit $t $code } else { On-DownloadExit $t $code }
    }
    Flush-Log
    if ($changed) { Start-PumpTasks }
    Update-Overall
    if ($script:tasks.Count -gt 0) {
        $active = (Get-ActiveTasks).Count
        $wait = 0
        foreach ($t in $script:tasks) { if ($t.stage -eq 'waiting') { $wait++ } }
        if ($active -eq 0 -and $wait -eq 0) { $lblServer.Text = '接收服务：' + $ServerPort + ' ✓ 可推送' }
    }
})

# ---------- 事件绑定 ----------
$btnPaste.Add_Click({
    try {
        if ([System.Windows.Forms.Clipboard]::ContainsText()) {
            $t = [System.Windows.Forms.Clipboard]::GetText().Trim()
            if ($t -ne '') { $txtUrl.Text = $t }
        } else {
            $lblStatus.Text = '剪贴板里没有文字'
        }
    } catch { }
})

$btnBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = '选择保存目录'
    if (Test-Path -LiteralPath $txtOut.Text.Trim()) { $dlg.SelectedPath = $txtOut.Text.Trim() }
    if ($dlg.ShowDialog() -eq 'OK') { $txtOut.Text = $dlg.SelectedPath }
})

$numPar.Add_ValueChanged({ $script:maxPar = [int]$numPar.Value; Start-PumpTasks })

# 输入框失焦时规范化：乱七八糟的字符一律按 0（不限制）处理
$txtMin.Add_Leave({
    try { $txtMin.Text = [string](Get-MinMB) } catch { $txtMin.Text = '0' }
})

$btnStart.Add_Click({
    $url = $txtUrl.Text.Trim()
    if ($url -eq '') {
        [void][System.Windows.Forms.MessageBox]::Show('请先把视频链接粘贴到上面。', '提示')
        return
    }
    if ($url -notmatch '^[a-zA-Z][a-zA-Z0-9+\.\-]*://') {
        [void][System.Windows.Forms.MessageBox]::Show('这不像一个网址，请检查是否以 http:// 或 https:// 开头。', '提示')
        return
    }
    $outDir = $txtOut.Text.Trim()
    if ($outDir -eq '') { $outDir = Get-DefaultOutDir; $txtOut.Text = $outDir }
    if (-not (Test-Path -LiteralPath $outDir)) {
        try { [void](New-Item -ItemType Directory -Path $outDir -Force) } catch {
            [void][System.Windows.Forms.MessageBox]::Show("保存目录创建失败：`n$outDir", '错误')
            return
        }
    }
    $mv = Get-MinMB
    if ($mv -ge 200) {
        $r = [System.Windows.Forms.MessageBox]::Show(('「小于 ' + $mv + ' MB 不下载」这个阈值很大，小于 ' + $mv + ' MB 的视频会被全部跳过并删除。' + "`n`n" + '确定要这样吗？'), '确认阈值', 'YesNo', 'Question')
        if ($r -ne 'Yes') { return }
    }
    Add-DownloadTask $url $txtName.Text.Trim() '' '' '' | Out-Null
    $txtName.Text = ''
    $lblStatus.Text = '已加入任务列表'
})

$btnPause.Add_Click({ Invoke-PauseToggle })

$btnRestart.Add_Click({
    $sel = Get-SelectedTasks
    if ($sel.Count -eq 0) { $lblStatus.Text = '请先在列表里选中要重新开始的任务'; return }
    foreach ($t in $sel) { Restart-Task $t }
    Update-Overall
})

$btnDel.Add_Click({
    $sel = Get-SelectedTasks
    if ($sel.Count -eq 0) { $lblStatus.Text = '请先在列表里选中要删除的任务'; return }
    $running = 0
    foreach ($t in $sel) { if ($null -ne $t.proc -or $t.stage -eq 'waiting') { $running++ } }
    if ($running -gt 0) {
        $r = [System.Windows.Forms.MessageBox]::Show(('有 ' + $running + ' 个任务还没结束，删除会中断它们。' + "`n" + '文件都会留在磁盘上，继续删除吗？'), '删除任务', 'YesNo', 'Question')
        if ($r -ne 'Yes') { return }
    }
    foreach ($t in $sel) { Delete-Task $t }
    Update-Overall
})

$btnStop.Add_Click({
    $sel = @($lv.SelectedItems)
    if ($sel.Count -eq 0) {
        $r = [System.Windows.Forms.MessageBox]::Show('没有选中任务，停止全部任务吗？', '确认', 'YesNo', 'Question')
        if ($r -ne 'Yes') { return }
        foreach ($t in $script:tasks) {
            if ($t.stage -eq 'download' -or $t.stage -eq 'convert' -or $t.stage -eq 'waiting') { Stop-Task $t }
        }
    } else {
        foreach ($it in $sel) {
            if ($null -ne $it.Tag) { Stop-Task $it.Tag }
        }
    }
})

$btnConv.Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = '选择要转换的文件（可多选）'
    $dlg.Multiselect = $true
    $dlg.Filter = '视频 / 流文件|*.ts;*.mp4;*.mkv;*.flv;*.f4v;*.webm;*.mov;*.m4v;*.m3u8;*.m3u;*.m4s;*.avi;*.wmv|所有文件|*.*'
    if ($dlg.ShowDialog() -ne 'OK') { return }
    foreach ($f in $dlg.FileNames) { Add-ConvertTask $f }
})

$btnOpenDir.Add_Click({
    $d = $txtOut.Text.Trim()
    if (Test-Path -LiteralPath $d) { try { Invoke-Item -Path $d } catch { } }
    else { [void][System.Windows.Forms.MessageBox]::Show('目录还不存在。', '提示') }
})
$btnClear.Add_Click({ $txtLog.Clear() })

$txtUrl.Add_KeyDown({
    if ($_.KeyCode -eq 'Return') {
        $_.SuppressKeyPress = $true
        $btnStart.PerformClick()
    }
})

$lv.Add_DoubleClick({
    $sel = @($lv.SelectedItems)
    if ($sel.Count -eq 0) { return }
    $t = $sel[0].Tag
    if ($null -eq $t) { return }
    if ($t.paused) { Resume-Task $t; Update-Overall; return }
    if ($t.outFile -and (Test-Path -LiteralPath $t.outFile)) {
        try { Invoke-Item -Path $t.outFile } catch { }
    } elseif ($t.stage -eq 'fail') {
        Restart-Task $t
    }
})

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miOpen = $menu.Items.Add('打开文件')
$miDir = $menu.Items.Add('打开所在文件夹')
[void]$menu.Items.Add('-')
$miPause = $menu.Items.Add('暂停 / 继续')
$miCancel = $menu.Items.Add('停止')
$miRetry = $menu.Items.Add('重新开始')
$miToMp4 = $menu.Items.Add('转换为标准 MP4（无损）')
[void]$menu.Items.Add('-')
$miRemove = $menu.Items.Add('删除任务')
$miOpen.Add_Click({
    $sel = @($lv.SelectedItems)
    if ($sel.Count -gt 0) {
        $t = $sel[0].Tag
        if ($t -and $t.outFile -and (Test-Path -LiteralPath $t.outFile)) { try { Invoke-Item -Path $t.outFile } catch { } }
    }
})
$miDir.Add_Click({
    $sel = @($lv.SelectedItems)
    if ($sel.Count -gt 0) {
        $t = $sel[0].Tag
        if ($t -and $t.outFile -and (Test-Path -LiteralPath $t.outFile)) { try { Invoke-Item -Path (Split-Path -Parent $t.outFile) } catch { } }
    }
})
$miPause.Add_Click({ Invoke-PauseToggle })
$miCancel.Add_Click({
    $sel = Get-SelectedTasks
    foreach ($t in $sel) { Stop-Task $t }
    Update-Overall
})
$miRetry.Add_Click({
    $sel = Get-SelectedTasks
    foreach ($t in $sel) { Restart-Task $t }
    Update-Overall
})
$miToMp4.Add_Click({
    $sel = Get-SelectedTasks
    if ($sel.Count -eq 0) { return }
    $t = $sel[0]
    if ($t.outFile -and (Test-Path -LiteralPath $t.outFile)) {
        Add-ConvertTask $t.outFile 0
    } else {
        $lblStatus.Text = '这个任务还没有可转换的文件'
    }
})
$miRemove.Add_Click({
    $sel = Get-SelectedTasks
    if ($sel.Count -eq 0) { return }
    $running = 0
    foreach ($t in $sel) { if ($null -ne $t.proc -or $t.stage -eq 'waiting') { $running++ } }
    if ($running -gt 0) {
        $r = [System.Windows.Forms.MessageBox]::Show(('有 ' + $running + ' 个任务还没结束，删除会中断它们。' + "`n" + '已下载/未下载的文件都会留在磁盘上，继续删除吗？'), '删除任务', 'YesNo', 'Question')
        if ($r -ne 'Yes') { return }
    }
    foreach ($t in $sel) { Delete-Task $t }
    Update-Overall
})
$lv.ContextMenuStrip = $menu

$form.Add_DragEnter({
    if ($_.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) { $_.Effect = 'Copy' }
    elseif ($_.Data.GetDataPresent([System.Windows.Forms.DataFormats]::Text)) { $_.Effect = 'Copy' }
})
$form.Add_DragDrop({
    try {
        if ($_.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) {
            $files = $_.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop)
            foreach ($f in $files) { Add-ConvertTask ([string]$f) }
            return
        }
        $t = $_.Data.GetData([System.Windows.Forms.DataFormats]::Text)
        if ($t) { $txtUrl.Text = ([string]$t).Trim() }
    } catch { }
})
$form.AllowDrop = $true

$form.Add_FormClosing({
    $running = (Get-ActiveTasks).Count -gt 0
    if ($running) {
        $r = [System.Windows.Forms.MessageBox]::Show('还有任务在跑，确定要退出吗？（会中断下载）', '确认', 'YesNo', 'Warning')
        if ($r -ne 'Yes') { $_.Cancel = $true; return }
        foreach ($t in $script:tasks) { if ($null -ne $t.proc) { Stop-Task $t } }
    }
    Save-Settings
    try { if ($null -ne $script:srv) { $script:srv.Stop() } } catch { }
})

# ---------- 本地文件转换任务 ----------
function Add-ConvertTask([string]$file, [int]$modeOverride = -1) {
    $script:taskSeq++
    $mode = $cmbOut.SelectedIndex
    if ($modeOverride -ge 0) { $mode = $modeOverride }
    if ($mode -eq 3) { $mode = 0 }
    $t = [pscustomobject]@{
        id         = $script:taskSeq
        kind       = 'convert'
        url        = $file
        referer    = ''
        ua         = ''
        cookie     = ''
        title      = [System.IO.Path]::GetFileName($file)
        outDir     = (Split-Path -Parent $file)
        engineIdx  = 0
        qIdx       = 0
        mode       = $mode
        vq         = $cmbVQ.SelectedIndex
        live       = $false
        single     = $true
        stage      = 'waiting'
        status     = '等待中'
        detail     = [System.IO.Path]::GetFileName($file)
        percent    = 0.0
        curSec     = 0.0
        totalSec   = 0.0
        proc       = $null
        taskOut    = $null
        taskErr    = $null
        item       = $null
        snap       = @{}
        pathFile   = ''
        expected   = ''
        liveSrc    = ''
        src        = $file
        convTmp    = ''
        convDst    = ''
        convDel    = $false
        tried      = 0
        convTried  = 0
        liveNoBsf  = $false
        fallback   = $false
        stageMode  = 0
        engineName = 'ffmpeg'
        outFile    = ''
        paused     = $false
        bytesNow   = 0.0
        bytesTotal = 0.0
        speedBps   = 0.0
        speedStamp = [datetime]::MinValue
        sampleT    = [datetime]::MinValue
        sampleB    = 0.0
        outSize    = 0.0
        diskT      = [datetime]::MinValue
        diskB      = 0.0
        rdOut      = $null
        rdErr      = $null
        pendOut    = ''
        pendErr    = ''
        errTail    = ''
        totalOwn   = $false
        lastRaw    = ''
    }
    [void]$script:tasks.Add($t)
    $it = New-Object System.Windows.Forms.ListViewItem(('#' + $t.id + '  ' + $t.title))
    if ($it.Text.Length -gt 60) { $it.Text = $it.Text.Substring(0, 60) + '…' }
    [void]$it.SubItems.Add('等待中')
    [void]$it.SubItems.Add('')
    [void]$it.SubItems.Add('')
    [void]$it.SubItems.Add('')
    [void]$it.SubItems.Add($file)
    $it.Tag = $t
    [void]$lv.Items.Add($it)
    $t.item = $it
    $it.EnsureVisible()
    Start-PumpTasks
    return $t
}

# ---------- 按系统 DPI 等比放大控件 ----------
function Scale-Tree($ctrl, [double]$sf) {
    foreach ($c in $ctrl.Controls) {
        $c.Location = New-Object System.Drawing.Point([int]($c.Left * $sf), [int]($c.Top * $sf))
        $c.Size = New-Object System.Drawing.Size([int]($c.Width * $sf), [int]($c.Height * $sf))
        Scale-Tree $c $sf
    }
}

$script:scaleFactor = 1.0
try {
    $gTmp = $form.CreateGraphics()
    $script:scaleFactor = [double]$gTmp.DpiX / 96.0
    $gTmp.Dispose()
} catch { $script:scaleFactor = 1.0 }
if ($script:scaleFactor -lt 0.95) { $script:scaleFactor = 1.0 }
if ($script:scaleFactor -gt 1.01) {
    $form.ClientSize = New-Object System.Drawing.Size([int](800 * $script:scaleFactor), [int](810 * $script:scaleFactor))
    Scale-Tree $form $script:scaleFactor
    # 列表列宽同步放大，最后一列吃掉剩余宽度
    try {
        foreach ($c in $lv.Columns) { $c.Width = [int]($c.Width * $script:scaleFactor) }
    } catch { }
}
# 最后一列吃掉剩余宽度，避免右侧留白
try {
    $used = 0
    for ($i = 0; $i -lt $lv.Columns.Count - 1; $i++) { $used += $lv.Columns[$i].Width }
    $rest = $lv.ClientSize.Width - $used - 4
    if ($rest -gt 120) { $lv.Columns[$lv.Columns.Count - 1].Width = $rest }
} catch { }

Load-Settings
$script:maxPar = [int]$numPar.Value
$script:minMB0 = Get-MinMB
if ($script:minMB0 -gt 0) {
    Add-LogLine ('提示：小于 ' + $script:minMB0 + ' MB 的视频会自动跳过并删掉文件（改数值在「小于 __ MB 不下载」输入框，填 0 = 不限制）。')
    Flush-Log
}
if ($cmbOut.SelectedIndex -eq 3) {
    Add-LogLine '提示：输出目前设为「保持原样（不转换）」，下载完不会自动转换。要自动转请在「输出与转换」里选「标准 MP4（无损转封装）」。'
    Flush-Log
}
Start-LocalServer
# 临时目录准备 + 清理上次异常退出的残留分片
try { if (-not (Test-Path -LiteralPath $DlTmp)) { [void](New-Item -ItemType Directory -Path $DlTmp -Force) } } catch { }
Clear-OrphanTemp $DlTmpHours
$timer.Start()

# ---------- 自检模式 ----------
if ($SelfTest) {
    # 造几条演示数据，检查列表排版
    foreach ($demo in @(
            @{ n = '#1  演示：课程视频第一讲'; s = '下载中'; p = '46%'; z = '146.2M/317.7M'; v = '15.6M/s'; d = '剩余 00:38  ·  分片 84/181' },
            @{ n = '#2  演示：演唱会现场 4K'; s = '转换中'; p = '72%'; z = '318.2M/527.9M'; v = '42.1M/s'; d = '剩余 01:12' },
            @{ n = '#3  演示：纪录片'; s = '完成'; p = '100%'; z = '527.9M'; v = ''; d = '纪录片.mp4' },
            @{ n = '#4  演示：短视频合集'; s = '已暂停'; p = '23%'; z = '72.4M/304.1M'; v = ''; d = '剩余 02:10' },
            @{ n = '#5  演示：排队中'; s = '等待中'; p = ''; z = ''; v = ''; d = 'https://example.com/v/abc.m3u8' })) {
        $it = New-Object System.Windows.Forms.ListViewItem($demo.n)
        [void]$it.SubItems.Add($demo.s)
        [void]$it.SubItems.Add($demo.p)
        [void]$it.SubItems.Add($demo.z)
        [void]$it.SubItems.Add($demo.v)
        [void]$it.SubItems.Add($demo.d)
        [void]$lv.Items.Add($it)
    }
    $prog.Value = 560
    $lblStatus.Text = '任务 5 个：运行 1 · 等待 1 · 暂停 1 · 完成 1'
    $form.Show()
    [System.Windows.Forms.Application]::DoEvents()
    Start-Sleep -Milliseconds 700
    [System.Windows.Forms.Application]::DoEvents()
    $shot = Join-Path $env:TEMP 'm3u8ui.png'
    try {
        $bw = $form.Width
        $bh = $form.Height
        $bmp = New-Object System.Drawing.Bitmap($bw, $bh)
        $form.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle(0, 0, $bw, $bh)))
        $bmp.Save($shot, [System.Drawing.Imaging.ImageFormat]::Png)
        $bmp.Dispose()
        Write-Output ("SELFTEST OK -> " + $shot + ' window=' + $bw + 'x' + $bh + ' client=' + $form.ClientSize.Width + 'x' + $form.ClientSize.Height)
    } catch {
        Write-Output ("SELFTEST DRAWFAIL: " + $_.Exception.Message)
    }
    try { if ($null -ne $script:srv) { $script:srv.Stop() } } catch { }
    $form.Dispose()
    exit 0
}

[void]$form.ShowDialog()
$form.Dispose()
