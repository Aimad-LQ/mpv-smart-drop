# mpv-smart-drop

Advanced smart drag-and-drop handler (`drag-drop.lua`) for **mpv** with direct archive subtitle loading, modifier-aware playlist queuing, and magnet/torrent display-name parsing.

> **Note:** Built for personal use with AI assistance and shared as-is under the MIT License, without guaranteed ongoing support.

## Features

- **Direct & Nested Archive Subtitle Loading:** Drop a `.zip`, `.rar`, `.7z`, or `.tar` file onto mpv to load matching subtitles directly via `archive://` without extracting.
- **Smart Episode & Movie Matching:** Automatically picks the best matching subtitle for the currently playing video.
- **Clean OSD / uosc Track Naming:** Formats loaded subtitle titles cleanly by source format (e.g., archive type + episode title + language tag).
- **Modifier-Aware Drag & Drop:**
  - **Normal Drop:** Play immediately (replace current playlist).
  - **`Shift + Drop`:** Append to end of playlist (Queue) with smart natural sorting.
  - **`Ctrl + Drop`:** Insert right after the current item (Play Next, consecutive block insertion).
- **Magnet / Torrent URL Parser:** Extracts the `dn=` display name from dropped magnet/torrent URLs so episodes sort naturally in the playlist.

## Supported Subtitle Formats

`.srt`, `.ass`, `.ssa`, `.vtt`, `.sub`, `.smi` (standalone or inside `.zip`, `.rar`, `.7z`, `.tar` archives).

## Requirements

- **mpv 0.38+** (minimum, required for `~~state/`/`~~temp/` paths) / **mpv 0.42+** (recommended) — [Official Website](https://mpv.io/) · [Downloads / Installation](https://mpv.io/installation/) · [Direct Release v0.42.0](https://github.com/mpv-player/mpv/releases/tag/v0.42.0)

## Installation

1. Copy `drag-drop.lua` into your mpv `scripts/` folder:
   - **Windows:** `%APPDATA%\mpv\scripts\`
   - **Linux / macOS:** `~/.config/mpv/scripts/`
2. Restart mpv.

## Works Great With (Optional Companion Scripts)

- [**mpv-sub-matcher**](https://github.com/Aimad-LQ/mpv-sub-matcher) — Automatic folder & archive subtitle matching on load.
- [**mpv-stbx**](https://github.com/Aimad-LQ/mpv-stbx) — `Ctrl+Drop` (Play Next) integrates smoothly with `mpv-stbx`'s playlist sorting (`statebox-skip-sort`).

## License

MIT License — see [LICENSE](LICENSE).
