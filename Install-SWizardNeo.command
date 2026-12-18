#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
SOURCE_APP="$ROOT_DIR/build/SWizardNeo.app"
TARGET_APP="/Applications/SWizardNeo.app"

if [[ ! -d "$SOURCE_APP" ]]; then
  osascript -e 'display dialog "在 build/ 中未找到 SWizardNeo.app。请先运行 Build-SWizardNeo.command。" buttons {"好"} default button "好" with icon caution'
  exit 1
fi

rm -rf "$TARGET_APP"
ditto "$SOURCE_APP" "$TARGET_APP"
xattr -dr com.apple.quarantine "$TARGET_APP" || true

open "$TARGET_APP"
