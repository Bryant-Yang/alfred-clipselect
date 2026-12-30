# ClipSelect for Alfred

Zero-shift multi-select, cross-type batch paste, deletion with `⌘Z` undo, and a `:` command palette for Alfred Clipboard History.

[English](README.md) · [简体中文](README.zh-CN.md) · [Releases](https://github.com/Bryant-Yang/alfred-clipselect/releases)

![ClipSelect Preview](assets/preview.png)

## Highlights

- **Zero-shift multi-select** — Press `Space` (or `⌘↵`) to mark items with numbered badges; rows never jump.
- **Cross-type batch paste** — Press `↵` to paste text, images (including image files from chat apps or Finder), and files in exact selection order; press `⇧↵` to paste files as plain-text paths.
- **Distinct type cues** — Real image thumbnails and native file icons stay intact with color-coded corner badges, `[Image]` / `[File]` / `[Text]` / `[Link]` tags, and live selection counts.
- **Delete, Clean All & `⌘Z` undo** — Delete single or selected items (`⌘⌫` / `⌃↵`), confirm Clean All (`:clear`), and undo losslessly within the session.
- **Command palette & bilingual UI** — Type `:` to filter (`:text`, `:image`, `:file`), undo, or clear. Auto-adapts to English / 简体中文 (configurable in Workflow Configuration).

## Install

1. Download **`ClipSelect.alfredworkflow`** from [Releases](https://github.com/Bryant-Yang/alfred-clipselect/releases) and double-click to import into Alfred.
2. Open with keyword `clip`, or bind a Hotkey (e.g. `⌃⌥V`) in the workflow editor.

> **macOS Gatekeeper note:** The release binary is unsigned. On first run, allow it in **System Settings → Privacy & Security**, or build locally from source:
> ```bash
> git clone https://github.com/Bryant-Yang/alfred-clipselect.git
> cd alfred-clipselect
> ./scripts/build.sh --package && open dist/ClipSelect.alfredworkflow
> ```
> To update an existing install while preserving your Hotkey, run `./scripts/build.sh --install`.

## Shortcuts

| Shortcut | Action |
| --- | --- |
| `clip` or Hotkey | Open ClipSelect |
| `Space` / `⌘↵` | Toggle selection |
| `↵` | Paste current item, or all selected items in order |
| `⇧↵` | Paste files as plain-text paths (supports mixed selections) |
| `⌘⌫` / `⌃↵` / `fn+⌫` | Delete current or selected items |
| `⌘Z` | Undo delete or Clean All (current session) |
| `:` | Command palette (`:text`, `:image`, `:file`, `:clear`, `:undo`) |
| `⌘Y` / `⌥↵` | Quick Look preview / Copy original media without pasting |

## Requirements & Privacy

- **Requirements:** macOS 13.0+ (Apple Silicon & Intel Universal Binary), Alfred 5 or 6 with Powerpack, Clipboard History enabled, and Accessibility permission for Alfred.
- **100% local:** Zero network requests, zero telemetry. Reads/updates Alfred's local `clipboard.alfdb` via parameterized `libsqlite3` transactions; temporary undo snapshots and caches are purged automatically on close or Clean All.
- **Optional helper:** `space-select` runs only while ClipSelect is open and exits immediately when Alfred closes. It can be disabled in **Configure Workflow…** (native `⌘↵`, `⌃↵`, `⇧↵`, `:` still work).

## License

[MIT](LICENSE)
