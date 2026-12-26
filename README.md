# ClipSelect for Alfred

Native Swift workflow that upgrades Alfred Clipboard History with zero-shift multi-select, batch paste, file path pasting, deletion with session undo, and a `:` command palette.

## Features

- **Zero-shift multi-select**: Press `Space` (or `⌘↵`) to check/uncheck items with numbered badges; row positions never jump.
- **In-place batch paste (including cross-type)**: Press `↵` from any row to paste all selected items in exact order:
  - **Text**: Adjacent text items are joined with newlines into a single paste.
  - **Images**: Adaptive sequential native paste (`NSPasteboardItemDataProvider`) so multi-image paste works reliably in chat/Electron/web apps, or multi-file PNG paste in Finder.
  - **Files**: Native file paste (`↵`) or newline-separated full file paths (`⇧↵`).
  - **Mixed (e.g. Image + Text, File + Text)**: Automatically sequenced via `paste-seq` in selection order (`⇧↵` converts any files in the mix into plain-text paths).
- **Delete & Clean All with `⌘Z` Undo**:
  - Single delete or cross-type batch delete (`⌘⌫` / `⌃↵` / `fn+⌫`) with media reference counting.
  - Two-step Clean All confirmation (`:清空` / `clean all`).
  - Multi-level lossless `⌘Z` undo within the active session; temporary undo storage and cached thumbnails are purged automatically when closing Alfred or running Clean All.
- **Command Palette (`:`)**: Type `:` (or `：`) to filter by `:文字` / `:图片` / `:文件` (`:text` / `:image` / `:file`), undo, or clear all.
- **Fast & IME-friendly**: Single native Swift binary using `libsqlite3` (~11 ms warm refresh); `Space` never interferes with search typing or CJK IME composition.

## Shortcuts

| Action | Shortcut |
| --- | --- |
| Open ClipSelect | Keyword `clip` (configurable) or your custom Hotkey (e.g. `⌃⌥V`) |
| Paste current item / all selected items (including mixed types) | `↵` |
| Paste with files converted to plain-text paths | `⇧↵` |
| Select / unselect item | `Space` or `⌘↵` |
| Delete current item / batch-delete selected items | `⌘⌫`, `⌃↵`, or `fn+⌫` |
| Undo delete or Clean All (current session) | `⌘Z` |
| Command palette (filter / clean / undo) | `:` or `：` |
| Quick Look preview (image / file) | `⌘Y` |
| Copy original image / file without pasting | `⌥↵` |

## Requirements

- macOS 13.0+ (Apple Silicon & Intel Universal Binary)
- Alfred 5 or Alfred 6 with Powerpack and **Clipboard History** enabled (`Alfred Preferences → Features → Clipboard History`)
- macOS **Accessibility** permission granted to Alfred (for auto-paste and optional `Space` / `⌘⌫` / `⌘Z` shortcuts)
- Xcode Command Line Tools (`swiftc`) to build from source

## Build & Install

```bash
git clone https://github.com/Bryant-Yang/alfred-clipselect.git
cd alfred-clipselect
./scripts/build.sh --package
open dist/ClipSelect.alfredworkflow
```

To update an already-installed copy in place (preserving your bound Hotkey):

```bash
./scripts/build.sh --install
```

## Privacy & Architecture

- **100% local, zero network calls, zero telemetry.**
- Reads and manages Alfred's local `clipboard.alfdb` via parameterized `libsqlite3` queries inside `BEGIN IMMEDIATE` transactions.
- `space-select` is an optional, session-scoped keyboard helper that starts only while ClipSelect is open and exits immediately when Alfred closes (cleaning up session state and temporary undo backups). You can disable it in **Configure Workflow…** and still use all native Alfred modifiers (`⌘↵`, `⌃↵`, `⇧↵`, `:`).

## License

[MIT](LICENSE)
