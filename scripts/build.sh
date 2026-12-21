#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
STAGE="$DIST/workflow"
MIN_MACOS="13.0"

MODE="build"
TARGET_DIR=""

usage() {
  cat <<'EOF'
Usage: ./scripts/build.sh [--package | --install [WORKFLOW_DIR]]

Options:
  (no args)                 Compile Universal Binaries (arm64 + x86_64, macOS 13+) into dist/workflow/
  --package                 Build dist/ClipSelect.alfredworkflow
  --install [WORKFLOW_DIR]  Build and update an installed Alfred workflow directory
                            (auto-detects existing ClipSelect workflow if omitted)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --package) MODE="package"; shift ;;
    --install)
      MODE="install"
      if [[ $# -gt 1 && "${2:-}" != --* ]]; then
        TARGET_DIR="$2"; shift 2
      else
        shift
      fi
      ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

compile_universal() {
  local src="$1"
  local out="$2"
  shift 2
  local extra=("$@")
  local tmp_arm="$DIST/$(basename "$out").arm64"
  local tmp_x86="$DIST/$(basename "$out").x86_64"

  swiftc -O -target "arm64-apple-macos${MIN_MACOS}" "$src" ${extra[@]+"${extra[@]}"} -o "$tmp_arm"
  swiftc -O -target "x86_64-apple-macos${MIN_MACOS}" "$src" ${extra[@]+"${extra[@]}"} -o "$tmp_x86"
  lipo -create -output "$out" "$tmp_arm" "$tmp_x86"
  rm -f "$tmp_arm" "$tmp_x86"
  chmod +x "$out"
}

rm -rf "$STAGE"
mkdir -p "$STAGE"

echo "Compiling clipselect (Universal: arm64 + x86_64, macOS ${MIN_MACOS}+)..."
compile_universal "$ROOT/src/clipselect.swift" "$STAGE/clipselect" -lsqlite3

echo "Compiling space-select (Universal: arm64 + x86_64, macOS ${MIN_MACOS}+)..."
compile_universal "$ROOT/src/space-select.swift" "$STAGE/space-select"

cp "$ROOT/workflow/info.plist" "$STAGE/info.plist"
cp "$ROOT/workflow/icon.png" "$STAGE/icon.png"
plutil -lint "$STAGE/info.plist" >/dev/null

if [[ "$MODE" == "package" ]]; then
  PKG="$DIST/ClipSelect.alfredworkflow"
  rm -f "$PKG"
  (cd "$STAGE" && zip -q -r "$PKG" .)
  echo "Packaged: $PKG"
elif [[ "$MODE" == "install" ]]; then
  if [[ -z "$TARGET_DIR" ]]; then
    WF_ROOT="$HOME/Library/Application Support/Alfred/Alfred.alfredpreferences/workflows"
    for d in "$WF_ROOT"/*; do
      [[ -f "$d/info.plist" ]] || continue
      bid=$(/usr/libexec/PlistBuddy -c "Print :bundleid" "$d/info.plist" 2>/dev/null || true)
      if [[ "$bid" == "com.bryantyang.alfred.clipselect" || "$bid" == "local.alfred.clipselect" ]]; then
        TARGET_DIR="$d"
        break
      fi
    done
  fi
  if [[ -z "$TARGET_DIR" ]]; then
    echo "No existing ClipSelect workflow found. Run './scripts/build.sh --package' and double-click dist/ClipSelect.alfredworkflow to install." >&2
    exit 1
  fi

  # Preserve user's existing hotkey binding if present
  OLD_HOTKEY=$(/usr/libexec/PlistBuddy -c "Print :objects:0:config:hotkey" "$TARGET_DIR/info.plist" 2>/dev/null || true)
  OLD_HOTMOD=$(/usr/libexec/PlistBuddy -c "Print :objects:0:config:hotmod" "$TARGET_DIR/info.plist" 2>/dev/null || true)
  OLD_HOTSTR=$(/usr/libexec/PlistBuddy -c "Print :objects:0:config:hotstring" "$TARGET_DIR/info.plist" 2>/dev/null || true)
  # Check if hotkey object was at index 1 in newer plist
  if [[ -z "$OLD_HOTKEY" || "$OLD_HOTKEY" == "0" ]]; then
    OLD_HOTKEY=$(/usr/libexec/PlistBuddy -c "Print :objects:1:config:hotkey" "$TARGET_DIR/info.plist" 2>/dev/null || true)
    OLD_HOTMOD=$(/usr/libexec/PlistBuddy -c "Print :objects:1:config:hotmod" "$TARGET_DIR/info.plist" 2>/dev/null || true)
    OLD_HOTSTR=$(/usr/libexec/PlistBuddy -c "Print :objects:1:config:hotstring" "$TARGET_DIR/info.plist" 2>/dev/null || true)
  fi

  cp "$STAGE/clipselect" "$TARGET_DIR/clipselect"
  cp "$STAGE/space-select" "$TARGET_DIR/space-select"
  cp "$STAGE/icon.png" "$TARGET_DIR/icon.png"
  cp "$STAGE/info.plist" "$TARGET_DIR/info.plist"

  if [[ -n "$OLD_HOTKEY" && "$OLD_HOTKEY" != "0" ]]; then
    /usr/libexec/PlistBuddy -c "Set :objects:1:config:hotkey $OLD_HOTKEY" "$TARGET_DIR/info.plist"
    /usr/libexec/PlistBuddy -c "Set :objects:1:config:hotmod $OLD_HOTMOD" "$TARGET_DIR/info.plist"
    /usr/libexec/PlistBuddy -c "Set :objects:1:config:hotstring $OLD_HOTSTR" "$TARGET_DIR/info.plist"
  fi
  plutil -lint "$TARGET_DIR/info.plist" >/dev/null
  echo "Installed to: $TARGET_DIR"
else
  echo "Built workflow stage: $STAGE"
fi
