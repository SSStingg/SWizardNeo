#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
SOURCE_APP="$ROOT_DIR/build/SWizardNeo.app"
TARGET_APP="/Applications/SWizardNeo.app"

if [[ ! -d "$SOURCE_APP" || ! -f "$SOURCE_APP/Contents/Info.plist" ||
      ! -f "$SOURCE_APP/Contents/MacOS/SWizardNeo" || ! -x "$SOURCE_APP/Contents/MacOS/SWizardNeo" ]] ||
   ! codesign --verify --deep --strict "$SOURCE_APP"; then
  osascript -e 'display dialog "在 build/ 中未找到 SWizardNeo.app。请先运行 Build-SWizardNeo.command。" buttons {"好"} default button "好" with icon caution'
  exit 1
fi

STAGING_DIR="$(mktemp -d "/Applications/.SWizardNeo.XXXXXX")"
rollback() {
  if [[ -e "$STAGING_DIR/previous.app" || -L "$STAGING_DIR/previous.app" ]]; then
    [[ ! -e "$TARGET_APP" && ! -L "$TARGET_APP" ]] || return 1
    mv "$STAGING_DIR/previous.app" "$TARGET_APP" || return 1
  fi
  rm -rf "$STAGING_DIR"
}
trap rollback EXIT
trap 'exit 1' HUP INT TERM
ditto "$SOURCE_APP" "$STAGING_DIR/SWizardNeo.app"
if [[ -e "$TARGET_APP" || -L "$TARGET_APP" ]]; then
  mv "$TARGET_APP" "$STAGING_DIR/previous.app"
fi
mv "$STAGING_DIR/SWizardNeo.app" "$TARGET_APP"
trap - EXIT HUP INT TERM
rm -rf "$STAGING_DIR"
xattr -dr com.apple.quarantine "$TARGET_APP" || true

open "$TARGET_APP"
