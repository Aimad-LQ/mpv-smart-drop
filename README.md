# mpv-drag-drop

A smarter drag-and-drop script (`mpv-drag-drop.lua`, **v2.0.0**) for **mpv**. Drop videos, subtitle archives, folders, shaders, playlists, or magnet links into mpv and it does the sensible thing automatically — no config file required.

> **Note:** Built for personal use with AI assistance and shared as-is under the MIT License, without guaranteed ongoing support.

## Drop Modes

| Action | What it does |
| :--- | :--- |
| **Normal Drop** | Plays immediately (replaces playlist). Multiple files are naturally sorted (`1 → 2 → 10`). |
| **`Shift + Drop`** | Adds to the end of the playlist (Queue) without duplicates, and starts playing if mpv is idle. |
| **`Ctrl + Drop`** | Inserts right after the current file (Play Next) in exact sorted order using native `insert-next`. |
| **`Alt + Drop`** *(audio)* | Attaches an audio file as an external audio track (`audio-add`) over a playing video instead of replacing it. |

## What It Handles Automatically

- **Subtitle Archives Without Extracting:** Drop a `.zip`, `.rar`, `.7z`, or `.tar` subtitle pack onto a playing video and it loads directly via `archive://`. `.zip` files are parsed in pure Lua (~0.1 ms, zero external tools); `.rar`/`.7z`/`.tar` fall back to `7z`/`tar`. Nested archives (`.zip` inside `.zip`) are unpacked to temp and cleaned up on exit.
- **Season, Episode & Language Matching:** Automatically follows your mpv `--slang` setting. When you drop a full-season subtitle pack, it loads only the subtitles matching your current season & episode instead of flooding your subtitle menu.
- **Video + Subtitle Together:** Drop a video and its subtitle file at the same time — the subtitle waits for `file-loaded` and attaches cleanly.
- **Folders & Bulk `Ctrl+A` Drops:** Dropping a series or manga folder plays its media (even if subtitles sit next to it), while a subtitle-only folder loads its subtitles onto the active video. Sidecar junk files (`.nfo`, `.txt`, `.ini`, `.db`, etc.) are automatically skipped.
- **GLSL Shaders:** Drop `.glsl` or `.hook` files to append them live without closing your video.
- **Playlists, Shortcuts & Magnet Links:** Resolves `.url`/`.webloc`/`.desktop` shortcuts, parses `.m3u`/`.m3u8`/`.pls` titles, and decodes `magnet:?` `dn=` names so episodes sort and display cleanly.
- **Duplicate Protection:** Dropping the same subtitle, external audio track, shader, or queued item twice won't create duplicates.
- **Seamless `uosc` Integration:** Auto-detects `uosc` (v5+), flashes controls on drop, and opens the `uosc` subtitle menu only when multiple ambiguous subtitle variants are loaded.

## Installation

1. Copy `mpv-drag-drop.lua` into your mpv `scripts/` folder:
   - **Windows:** `%APPDATA%\mpv\scripts\`
   - **Linux / macOS:** `~/.config/mpv/scripts/`
2. Restart mpv. That's it.

## Optional Configuration

Works out of the box, but you can customize defaults in `script-opts/mpv-drag-drop.conf`:

```ini
preferred_langs=                 # Empty = automatically uses mpv --slang
only_matching_episode_subs=yes   # Load only matching episode from season packs
audio_drop_as_track=no           # yes = attach audio on normal drop (no = Alt+Drop only)
uosc_integration=yes             # Auto-flash uosc controls & open menu when ambiguous
uosc_open_sub_menu_on_multi=yes
show_osd=yes
osd_duration=2.5
use_emojis=yes                   # no = plain ASCII tags ([ZIP], [SUB], [MAGNET])
clean_temp_on_shutdown=yes
companion_integrations=yes
```

## Requirements

- **mpv 0.38+** (recommended **mpv 0.42+**) — [mpv.io](https://mpv.io/)
- **Optional:** `7z` (7-Zip / NanaZip) or `tar` if you drop `.rar` / `.7z` subtitle archives (`.zip` needs nothing).

## Works Great With (Optional)

- [**uosc**](https://github.com/tomasklaen/uosc) — Auto-detected for UI feedback and subtitle menus.
- [**mpv-sub-matcher**](https://github.com/Aimad-LQ/mpv-sub-matcher) — Automatic folder & archive subtitle matching on load.
- [**mpv-stbx**](https://github.com/Aimad-LQ/mpv-stbx) — Coordinates playlist pinning and sorting with `Ctrl+Drop`.

## License

MIT License — see [LICENSE](LICENSE).
