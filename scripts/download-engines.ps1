# 一键下载三个引擎到 bin/
# 用法：powershell -ExecutionPolicy Bypass -File scripts\download-engines.ps1
# 也可手动从各自官方 GitHub Release 下载，放到 bin/ 即可。

$ErrorActionPreference = 'Stop'
$Bin = Join-Path (Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)) 'bin'
New-Item -ItemType Directory -Force -Path $Bin | Out-Null

function Download($url, $dest) {
    Write-Host "下载 $url"
    $ProgressPreference = 'SilentlyContinue'
    Invoke-WebRequest -Uri $url -OutFile $dest
    Write-Host ("  完成 -> {0} ({1:N1} MB)" -f $dest, ((Get-Item $dest).Length / 1MB))
}

Write-Host "目标目录：$Bin`n"

# yt-dlp（单文件）
Download 'https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp.exe' (Join-Path $Bin 'yt-dlp.exe')

# ffmpeg（取 gpl 版里的 ffmpeg.exe）
$ffZip = Join-Path $Bin 'ffmpeg.zip'
Download 'https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip' $ffZip
Write-Host "解压 ffmpeg ..."
Expand-Archive -Path $ffZip -DestinationPath $Bin -Force
$ff = Get-ChildItem $Bin -Recurse -Filter 'ffmpeg.exe' | Select-Object -First 1
if ($ff) { Copy-Item $ff.FullName (Join-Path $Bin 'ffmpeg.exe') -Force }
Remove-Item $ffZip -Force -ErrorAction SilentlyContinue

Write-Host "`nN_m3u8DL-RE 需手动下载（无固定直链）："
Write-Host "  https://github.com/nilaoda/N_m3u8DL-RE/releases"
Write-Host "  下载 win-x64 zip，把 N_m3u8DL-RE.exe 解压到："
Write-Host "  $Bin"
