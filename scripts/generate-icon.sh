#!/bin/bash
# 重新生成应用图标：Assets/logo.png 生成 AppIcon-1024.png 与 SWizardNeo.icns
# 前置条件：macOS（sips/iconutil 系统自带）加 ImageMagick 的 magick
# （brew install imagemagick）；缺任一工具直接报错，不生成半成品。
set -euo pipefail
# 注意：16/32/64 小尺寸直缩 logo 会糊成一团，仓库 icns 小尺寸为简化版（放大蓝红手柄、去按钮）。
# 重新生成时小尺寸须用简化图替换 icon_16x16/icon_32x32/icon_32x32@2x 后再 iconutil。

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ASSETS_DIR="$ROOT_DIR/Assets"
SOURCE_LOGO="$ASSETS_DIR/logo.png"
BASE_PNG="$ASSETS_DIR/AppIcon-1024.png"
ICONSET_DIR="$ASSETS_DIR/SWizardNeo.iconset"
ICNS_FILE="$ASSETS_DIR/SWizardNeo.icns"

for tool in magick sips iconutil; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "缺少前置工具： $tool"
    echo "magick 来自 ImageMagick（brew install imagemagick）；sips/iconutil 为 macOS 自带，本脚本只能在 Mac 上跑。"
    exit 1
  fi
done

mkdir -p "$ASSETS_DIR"

if [[ ! -f "$SOURCE_LOGO" ]]; then
  echo "缺少源标志图： $SOURCE_LOGO"
  echo "把图片放到 Assets/logo.png 后重新运行本脚本。"
  exit 1
fi

magick "$SOURCE_LOGO" -resize 1024x1024\! "$BASE_PNG"

rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"

sips -z 16 16 "$BASE_PNG" --out "$ICONSET_DIR/icon_16x16.png" >/dev/null
sips -z 32 32 "$BASE_PNG" --out "$ICONSET_DIR/icon_16x16@2x.png" >/dev/null
sips -z 32 32 "$BASE_PNG" --out "$ICONSET_DIR/icon_32x32.png" >/dev/null
sips -z 64 64 "$BASE_PNG" --out "$ICONSET_DIR/icon_32x32@2x.png" >/dev/null
sips -z 128 128 "$BASE_PNG" --out "$ICONSET_DIR/icon_128x128.png" >/dev/null
sips -z 256 256 "$BASE_PNG" --out "$ICONSET_DIR/icon_128x128@2x.png" >/dev/null
sips -z 256 256 "$BASE_PNG" --out "$ICONSET_DIR/icon_256x256.png" >/dev/null
sips -z 512 512 "$BASE_PNG" --out "$ICONSET_DIR/icon_256x256@2x.png" >/dev/null
sips -z 512 512 "$BASE_PNG" --out "$ICONSET_DIR/icon_512x512.png" >/dev/null
cp "$BASE_PNG" "$ICONSET_DIR/icon_512x512@2x.png"

iconutil -c icns "$ICONSET_DIR" -o "$ICNS_FILE"
rm -rf "$ICONSET_DIR"

echo "图标已生成： $ICNS_FILE"
