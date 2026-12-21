# ReaPrettyBrowser - Visual Plugin Browser for REAPER

**Support ReaPrettyBrowser:** [Donate on Ko-fi](https://ko-fi.com/ilyaorange).

**ReaPrettyBrowser** is a modern, visual **FX Plugin Browser** script for **Cockos REAPER** built with **ReaImGui**. It automatically scans REAPER's plugin database, imports VST/AU/CLAP snapshots/thumbnails, supports category submenus, drag-and-drop to tracks, instrument slot-0 positioning, clipboard thumbnail pasting, targeted plugin GUI screenshots, settings backup/restore, and full cross-platform support for **macOS & Windows**.

<img width="799" height="1280" alt="telegram-cloud-photo-size-2-5197411518159462408-y" src="https://github.com/user-attachments/assets/f4cd1525-2e9a-46d7-bb36-b0c8990b5c2a" />

---

## Features

- **Responsive Single-Column Grid**: Auto-scaling cards that fill 100% of docker width as you resize REAPER panels.
- **Multi-Category Assignment Submenu**: Assign multiple categories to plugins with instant `✓` checkboxes and 1-click toggling.
- **One-click thumbnails**. Click the camera on a card to capture the editor and assign its PNG. The browser prefers floating editors, then selected tracks, and offers a choice for ties. If the FX is absent, it loads a temporary instance on a hidden track with master send disabled. This can mark the project as modified and add undo entries.
- **Paste Clipboard Thumbnail**: Right-click -> `Paste thumbnail from clipboard` converts any copied image into a plugin card preview.
- **Smart Instrument Placement**: Instrument VSTis are automatically instantiated in Slot 0 (first insert slot) on selected or newly created MIDI tracks.
- **Custom Folder Browser & Settings Backup**: Browse for snapshot folders, and export/import all browser settings via `Settings...`.
- **Lazy Texture Loading & Caching**: Efficient texture rendering prevents freeze or lag on large plugin collections.
- **Real-time Search & Filters**: Search by plugin name, vendor, or format instantly (`All`, `Favorites`, `VST3`, `VST`, `AU`, `CLAP`).
- **One-Click Rescan**: Reload the plugin list, formats, snapshots and user overrides after installing or removing plugins.
- **Drag & Drop to Tracks**: Drag single or multiple selected plugins directly onto tracks or empty arrange space to create pre-configured tracks.
- **Cross-Platform**: 100% native support for **macOS & Windows**.

---

## Requirements

- **Cockos REAPER** v6.0 or higher.
- **ReaImGui extension** (Install via ReaPack: `Extensions -> ReaPack -> Browse packages -> search 'ReaImGui'`).
- **Python 3** for web thumbnail search and macOS screenshots. On macOS, install js_ReaScriptAPI and allow Screen Recording for REAPER. Windows capture uses PowerShell.

---

## Installation & Setup

1. **Unzip Archive**:
   Download and extract [ReaPrettyBrowser_v2.1.0.zip](https://github.com/orange303-afk/ReaPrettyBrowser/releases/download/v2.1.0/ReaPrettyBrowser_v2.1.0.zip). Keep `ReaPrettyBrowser.lua` and the entire `modules/` folder together. When upgrading, replace both and restart the script.

2. **Copy Included Snapshots (Optional)**:
   Copy the contents of the included `Thumbnails/` folder to:
   - **macOS**: `~/Documents/Reaper/Thumbnails`
   - **Windows**: `%USERPROFILE%\Documents\Reaper\Thumbnails`

3. **Load Script in REAPER**:
   - Open REAPER.
   - Open Action List (`Actions -> Show action list...` or `?`).
   - Click `New action... -> Load ReaScript...`.
   - Select `ReaPrettyBrowser.lua`.
   - Run the script!

---

## Included Package Structure

- [`ReaPrettyBrowser.lua`](ReaPrettyBrowser.lua): Main script & ReaImGui event loop.
- `Thumbnails/`: 802 pre-made high-resolution plugin GUI snapshots.
- `modules/`:
  - `fx_actions.lua` handles track insertion, drop targets and temporary FX instances.
  - `plugin_scanner.lua`: REAPER INI database parser & snapshot scanner.
  - `ui_views.lua`: Main responsive UI layout, context submenus, and dialogs.
  - `ui_theme.lua`: HSL dark palette & format badge colors.
  - `texture_manager.lua`: Loads visible previews on demand and caches image handles.
  - `config.lua`: ExtState storage, category management, export & import settings.
  - `capture_plugin_gui.py`: macOS window rectangle screenshot engine.
  - `capture_plugin_window.ps1`: Windows plugin-window screenshot engine.
  - `save_clipboard_image.py`: macOS clipboard image extractor.
  - `save_clipboard_image.ps1`: Windows clipboard image extractor.
  - `download_google_thumbnail.py`: background web/Google image search & thumbnail retriever.

---

## Created By

**Ilya Orange**
- Website: [ilyaorange.gumroad.com](https://ilyaorange.gumroad.com)
- Bandcamp: [ilyaorange.bandcamp.com](https://ilyaorange.bandcamp.com)
- Project: [naukograd.bandcamp.com](https://naukograd.bandcamp.com)
- Support: [paypal.me/ilyaorange303](https://paypal.com/paypalme/ilyaorange303)
