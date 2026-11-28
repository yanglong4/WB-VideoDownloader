# WB-VideoDownloader

> **An M3U8 / HLS video downloader for Windows, with a GUI and one-click browser push.** Hit a shortcut on any video page and the stream lands in the local downloader, where it downloads in parallel, merges, and transcodes automatically.

![Windows](https://img.shields.io/badge/Platform-Windows%2010%2F11-lightgrey)
![PowerShell](https://img.shields.io/badge/PowerShell-5.1-blue)
![License](https://img.shields.io/badge/License-MIT-green)

[中文说明](README.md)

---

## Demo

![WB-VideoDownloader demo](docs/demo.gif)

---

## Why

M3U8 / HLS videos are a stream of `.ts` segments — regular download managers (and Thunder) can't grab them. Command-line tools like yt-dlp and N_m3u8DL-RE do the job, but they're hostile to non-technical users.

WB-VideoDownloader wraps them in a GUI plus a browser extension:

- Open a video page → press `Alt+Shift+D` → the video enters the download queue
- No copying m3u8 URLs, no typing commands
- Multi-task parallelism with progress, speed, and ETA per task
- Automatic MP4 / MP3 conversion on completion

## Features

- **GUI**: task list, live progress, pause / resume / stop / delete
- **One-click browser push**: `Alt+Shift+D` pushes every video on the page; `Alt+Shift+S` opens a panel to cherry-pick
- **Three engines**: yt-dlp (generic parsing) + N_m3u8DL-RE (HLS specialist) + ffmpeg (mux / transcode)
- **Concurrency**: 3 parallel tasks by default, up to 8
- **Auto conversion**: lossless MP4 remux / re-encoded MP4 / MP3
- **Anti-hotlink**: carries Referer / User-Agent / Cookie automatically
- **Per-video naming**: multiple videos on one page are named by their own titles
- **Minimum-size filter**: skip tiny ads / trailers below N MB

## Requirements

- Windows 10 / 11, 64-bit
- No .NET, Python, or admin rights required

## Quick start

### Step 1: get the engines

The third-party engine binaries are not in this repo. Download them into `bin/`:

```
bin/
├── yt-dlp.exe
├── N_m3u8DL-RE.exe
└── ffmpeg.exe
```

- yt-dlp: https://github.com/yt-dlp/yt-dlp/releases (`yt-dlp.exe`)
- N_m3u8DL-RE: https://github.com/nilaoda/N_m3u8DL-RE/releases
- ffmpeg: https://github.com/BtbN/FFmpeg-Builds/releases (`ffmpeg-master-latest-win64-gpl.zip`, grab `ffmpeg.exe`)

Or run the one-shot script:

```powershell
powershell -ExecutionPolicy Bypass -File scripts\download-engines.ps1
```

### Step 2: run the downloader

```powershell
powershell -ExecutionPolicy Bypass -File VideoDownloader.ps1
```

### Step 3: load the browser extension

1. Copy the `extension/` folder to a fixed location (don't delete or move it later)
2. Edge: `edge://extensions` → enable "Developer mode" → "Load unpacked" → select the `extension/` folder
   Chrome: `chrome://extensions` → same flow
3. Pin "视频下载器" to the toolbar

> Select the folder that contains `manifest.json`, not its parent.

## Usage

On a video page:

| Action | Effect |
|---|---|
| `Alt+Shift+D` | Push every detected video to the downloader |
| `Alt+Shift+S` | Open the panel to pick a subset |
| Context menu | "Push this page's videos to the downloader" |

> Click play once before pressing the shortcut, or the page hasn't requested the stream yet and nothing will be detected.

## Security

- The extension talks to the downloader over `127.0.0.1:17890` loopback only — nothing leaves your machine
- The auth token is generated randomly on first run and stored in `local-token.txt` (gitignored)
- On first use, paste the token from `local-token.txt` into the extension panel (stored in localStorage)

## Project layout

```
WB-VideoDownloader/
├── VideoDownloader.ps1       # main program: GUI + download scheduling + transcode
├── settings.example.json
├── app.ico
├── extension/                # browser extension (MV3)
│   ├── manifest.json
│   ├── background.js         # shortcuts / context menu / push
│   ├── extract.js            # stream sniffing
│   ├── popup.html / popup.js # panel
│   └── icons/
└── scripts/
    └── download-engines.ps1  # one-click engine download
```

## FAQ

**Downloader reports "missing component"**
`bin/` is missing an engine — follow Step 1.

**Extension push doesn't work**
Check the token in the extension panel matches `local-token.txt`, and that the downloader is running.

**Conversion is slow**
"Standard MP4" is a lossless remux and is fast; "Transcode MP4" re-encodes and is expected to be slow. Enable hardware encoding in settings for a GPU speedup.

## Roadmap

- [ ] One-click engine download with checksum verification
- [ ] Download history and resumable transfers
- [ ] More transcode presets
- [ ] Tray minimize

## License

[MIT](LICENSE) © 2026 WB-VideoDownloader contributors

This repository does not bundle yt-dlp, N_m3u8DL-RE, or ffmpeg binaries. Each follows its own open-source license — check their respective repositories.
