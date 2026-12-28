#!/bin/bash
set -euo pipefail

# One-command macOS Apple Silicon installer for 2vlad/FluidVoice.
# Downloads the latest signed release (or installs from --zip), verifies SHA-256
# and code signature, clears quarantine so Gatekeeper does not block an
# Apple-Distribution-signed personal build, installs to /Applications, and links
# the bundled `fluidvoice` CLI into ~/.local/bin.

REPO="${FLUIDVOICE_REPO:-2vlad/FluidVoice}"
TAG="${FLUIDVOICE_TAG:-latest}"
LOCAL_ZIP=""
INSTALL_DIR="/Applications"
NO_LAUNCH=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)
      TAG="$2"
      shift 2
      ;;
    --zip)
      LOCAL_ZIP="$2"
      shift 2
      ;;
    --install-dir)
      INSTALL_DIR="$2"
      shift 2
      ;;
    --no-launch)
      NO_LAUNCH=1
      shift
      ;;
    -h|--help)
      cat <<'USAGE'
Usage: install-macos.sh [--tag vX.Y.Z] [--zip /path/to/FluidVoice-arm64.app.zip] [--install-dir /Applications] [--no-launch]
USAGE
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "This installer runs on macOS only." >&2
  exit 1
fi

if [[ "$(uname -m)" != "arm64" ]]; then
  echo "This build requires an Apple Silicon Mac (arm64)." >&2
  exit 1
fi

MACOS_MAJOR="$(sw_vers -productVersion | awk -F. '{print $1}')"
if [[ "${MACOS_MAJOR:-0}" -lt 15 ]]; then
  echo "FluidVoice FluidMeet requires macOS 15 or later (detected $(sw_vers -productVersion))." >&2
  exit 1
fi

WORK_DIR="$(mktemp -d -t fluidvoice-install)"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

ZIP_PATH="$WORK_DIR/FluidVoice-arm64.app.zip"
if [[ -n "$LOCAL_ZIP" ]]; then
  cp "$LOCAL_ZIP" "$ZIP_PATH"
else
  if [[ "$TAG" == "latest" ]]; then
    BASE_URL="https://github.com/${REPO}/releases/latest/download"
  else
    BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"
  fi
  echo "Downloading FluidVoice ($TAG) from ${REPO}..."
  curl -fsSL --retry 3 "${BASE_URL}/FluidVoice-arm64.app.zip" -o "$ZIP_PATH"
  curl -fsSL --retry 3 "${BASE_URL}/SHA256SUMS.txt" -o "$WORK_DIR/SHA256SUMS.txt"

  EXPECTED_SHA="$(awk '$2 == "FluidVoice-arm64.app.zip" { print $1; exit }' "$WORK_DIR/SHA256SUMS.txt")"
  if [[ -z "$EXPECTED_SHA" ]]; then
    echo "Could not find FluidVoice-arm64.app.zip checksum in SHA256SUMS.txt." >&2
    exit 1
  fi
  ACTUAL_SHA="$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"
  if [[ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]]; then
    echo "SHA-256 mismatch: expected $EXPECTED_SHA, got $ACTUAL_SHA" >&2
    exit 1
  fi
  echo "SHA-256 verified."
fi

echo "Extracting FluidVoice.app..."
ditto -x -k "$ZIP_PATH" "$WORK_DIR/extracted"
SRC_APP="$WORK_DIR/extracted/FluidVoice.app"
if [[ ! -d "$SRC_APP" ]]; then
  echo "Archive did not contain FluidVoice.app." >&2
  exit 1
fi

# Strip quarantine so Gatekeeper allows our Apple-Distribution-signed personal build.
xattr -dr com.apple.quarantine "$SRC_APP" 2>/dev/null || true

echo "Verifying code signature and audio-input entitlement..."
codesign --verify --deep --strict "$SRC_APP"
ENT_FILE="$WORK_DIR/entitlements.plist"
codesign -d --entitlements - --xml "$SRC_APP" > "$ENT_FILE" 2>/dev/null
if [[ "$(plutil -extract 'com\.apple\.security\.device\.audio-input' raw -o - "$ENT_FILE" 2>/dev/null || true)" != "true" ]]; then
  echo "Warning: app bundle is missing com.apple.security.device.audio-input entitlement." >&2
  exit 1
fi

if [[ ! -w "$INSTALL_DIR" ]]; then
  INSTALL_DIR="$HOME/Applications"
  mkdir -p "$INSTALL_DIR"
fi

DEST_APP="${INSTALL_DIR}/FluidVoice.app"
STAGE_APP="${INSTALL_DIR}/.FluidVoice.app.staging.$$"
BACKUP_APP="${INSTALL_DIR}/.FluidVoice.app.backup.$$"

if pgrep -x FluidVoice >/dev/null 2>&1; then
  echo "Stopping running FluidVoice..."
  osascript -e 'tell application id "uk.vladisdoing.fluidvoice" to quit' 2>/dev/null || true
  sleep 1
  pkill -x FluidVoice 2>/dev/null || true
fi

rm -rf "$STAGE_APP" "$BACKUP_APP"
ditto "$SRC_APP" "$STAGE_APP"
xattr -dr com.apple.quarantine "$STAGE_APP" 2>/dev/null || true

if [[ -d "$DEST_APP" ]]; then
  mv "$DEST_APP" "$BACKUP_APP"
fi
if mv "$STAGE_APP" "$DEST_APP"; then
  rm -rf "$BACKUP_APP"
else
  if [[ -d "$BACKUP_APP" ]]; then
    mv "$BACKUP_APP" "$DEST_APP"
  fi
  echo "Failed to install FluidVoice.app into ${INSTALL_DIR}." >&2
  exit 1
fi

mkdir -p "$HOME/.local/bin"
ln -sf "${DEST_APP}/Contents/Helpers/fluidvoice" "$HOME/.local/bin/fluidvoice"

echo "Installed: ${DEST_APP}"
echo "CLI linked: $HOME/.local/bin/fluidvoice"

if [[ "$NO_LAUNCH" -eq 0 ]]; then
  open -a "$DEST_APP"
  sleep 2
  if pgrep -x FluidVoice >/dev/null 2>&1; then
    echo "FluidVoice is running."
  else
    echo "FluidVoice was launched; if macOS prompts for permissions, allow Microphone and Screen Recording."
  fi
fi

cat <<'NEXT'

Готово! Что сделать один раз после первого запуска:
1. Выдать разрешения macOS: Микрофон + Запись экрана и системного аудио (и Универсальный доступ для диктовки).
2. В FluidMeet дождаться скачивания локальной модели (Fluid Speech Pro + Nemotron 3 Diarization).
3. Проверить CLI: ~/.local/bin/fluidvoice status
   Готовые Markdown-расшифровки встреч автоматически сохраняются в ~/FluidVoice Meetings/
NEXT
