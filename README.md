# WB-VideoDownloader

> **M3U8 / HLS 视频下载器，带图形界面 + 浏览器一键推送。** 在视频网页按一下快捷键，视频自动推送到本机下载器并行下载、自动合并、自动转码。

![Windows](https://img.shields.io/badge/Platform-Windows%2010%2F11-lightgrey)
![PowerShell](https://img.shields.io/badge/PowerShell-5.1-blue)
![License](https://img.shields.io/badge/License-MIT-green)

[English](README.en.md)

---

## 演示

![WB-VideoDownloader 下载演示](docs/demo.gif)

---

## 它解决什么问题

网页里的 M3U8 / HLS 视频，迅雷和普通下载器都抓不到——它们是一堆 `.ts` 分片拼起来的流，需要专门的工具去解析、下载、合并。命令行工具（yt-dlp、N_m3u8DL-RE）能用，但对不熟命令行的人不友好。

WB-VideoDownloader 提供一个图形界面 + 一个浏览器扩展：

- 打开视频网页 → 按 `Alt+Shift+D` → 视频自动进下载队列
- 不用复制粘贴 m3u8 地址，不用敲命令
- 多任务并行，每个都有进度、速度、剩余时间
- 下载完自动转成 MP4 / MP3

## 特性

- **图形界面**：任务列表、实时进度、暂停 / 继续 / 停止 / 删除
- **浏览器一键推送**：`Alt+Shift+D` 推送本页全部视频，`Alt+Shift+S` 打开面板挑着下
- **三引擎驱动**：yt-dlp（通用解析）+ N_m3u8DL-RE（HLS 专精）+ ffmpeg（封装 / 转码）
- **多任务并发**：默认 3 个并行，可调到 8
- **自动转码**：标准 MP4（无损转封装）/ 转码 MP4 / MP3
- **防盗链支持**：自动带 Referer / User-Agent / Cookie
- **按视频标题命名**：一页多个视频时，每个按自己旁边的标题命名
- **最小文件过滤**：小于 N MB 的小广告 / 预告片直接跳过

## 系统要求

- Windows 10 / 11，64 位
- 不需要 .NET、Python、管理员权限

## 快速开始

### 第一步：下载引擎

仓库不含第三方引擎二进制。首次运行前先下载到 `bin/`：

```
bin/
├── yt-dlp.exe
├── N_m3u8DL-RE.exe
└── ffmpeg.exe
```

- yt-dlp：https://github.com/yt-dlp/yt-dlp/releases（`yt-dlp.exe`）
- N_m3u8DL-RE：https://github.com/nilaoda/N_m3u8DL-RE/releases
- ffmpeg：https://github.com/BtbN/FFmpeg-Builds/releases（`ffmpeg-master-latest-win64-gpl.zip`，取 `ffmpeg.exe`）

或者跑一键脚本：

```powershell
powershell -ExecutionPolicy Bypass -File scripts\download-engines.ps1
```

### 第二步：运行主程序

```powershell
powershell -ExecutionPolicy Bypass -File VideoDownloader.ps1
```

或者右键 `VideoDownloader.ps1` →「使用 PowerShell 运行」。

### 第三步：装浏览器扩展

1. 把 `extension/` 文件夹复制到一个固定位置（以后别删、别移动）
2. Edge：`edge://extensions` → 打开「开发人员模式」→「加载解压缩的扩展」→ 选 `extension/` 文件夹
   Chrome：`chrome://extensions` → 同样方式
3. 工具栏把「视频下载器」固定出来

> 选的是**装着 `manifest.json` 的那一层**，不是它的上一级。

## 使用

在视频网页上：

| 操作 | 效果 |
|---|---|
| `Alt+Shift+D` | 把本页检测到的视频全部推送到下载器 |
| `Alt+Shift+S` | 打开面板，挑其中几个推送 |
| 右键菜单 | 「推送本页视频到『视频下载器』」 |

> 按快捷键前先点一下播放，否则页面还没请求视频流，嗅探不到地址。

## 安全说明

- 浏览器扩展和下载器通过 `127.0.0.1:17890` 本地回环通信，不经过外网
- 口令首次运行时随机生成，存在 `local-token.txt`（已 gitignore，不进仓库）
- 扩展首次使用时，把 `local-token.txt` 里的值填到扩展面板的 token 输入框即可（存 localStorage）

## 目录结构

```
WB-VideoDownloader/
├── VideoDownloader.ps1       # 主程序：GUI + 下载调度 + 转码
├── settings.json             # 用户配置
├── app.ico                   # 图标
├── extension/                # 浏览器扩展（MV3）
│   ├── manifest.json
│   ├── background.js         # 快捷键 / 右键 / 推送
│   ├── extract.js            # 视频流嗅探
│   ├── popup.html / popup.js # 面板
│   └── icons/
├── scripts/
│   └── download-engines.ps1  # 一键下载三个引擎
└── docs/
    └── (见 README 内说明)
```

## 常见问题

**下载器启动报「缺少组件」**
`bin/` 里缺引擎，按上面「第一步」补上。

**浏览器扩展推送不成功**
检查扩展面板里的 token 是否和下载器 `local-token.txt` 一致；确认下载器正在运行。

**转码很慢**
「标准 MP4」是无损转封装，速度快；「转码 MP4」才需要重编码，慢是正常的。想用显卡加速，在设置里选硬件编码。

## Roadmap

- [ ] 引擎自动下载 + 校验，一键安装
- [ ] 下载历史与断点续传
- [ ] 更多转码预设
- [ ] 托盘最小化

## 许可

[MIT](LICENSE) © 2026 WB-VideoDownloader contributors

本仓库不包含 yt-dlp、N_m3u8DL-RE、ffmpeg 的二进制，它们各自遵循自己的开源许可，请到各自仓库确认。
