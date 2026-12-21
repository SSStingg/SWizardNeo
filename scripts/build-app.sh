#!/bin/bash
set -euo pipefail

# Build SWizardNeo.app — a proper macOS app bundle you can double-click

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="SWizardNeo"
BUILD_DIR="$ROOT_DIR/.build/release"
APP_DIR="$ROOT_DIR/build/${APP_NAME}.app"
TARGET_APP="/Applications/${APP_NAME}.app"
CONTENTS_DIR="${APP_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
ICON_SOURCE="$ROOT_DIR/Assets/${APP_NAME}.icns"
INSTALL_TO_APPLICATIONS=false
# 版本号唯一真源是代码里的 AppVersionInfo.current（界面/更新比较同源），
# 不再取 git tag；发版时改常量，或用 --version=x.y.z 覆盖。
APP_VERSION="$(sed -n 's/.*static let current = "\([0-9][0-9.]*\)".*/\1/p' "$ROOT_DIR/Sources/SWizardNeo/AppUpdate.swift" | head -n 1)"
APP_VERSION="${APP_VERSION:-1.0.2}"

for arg in "$@"; do
    case "$arg" in
        --install)
            INSTALL_TO_APPLICATIONS=true
            ;;
        --version=*)
            APP_VERSION="${arg#*=}"
            ;;
        *)
            echo "未知参数： $arg"
            echo "用法： scripts/build-app.sh [--install] [--version=x.y.z]"
            exit 1
            ;;
    esac
done

# 版本号剥掉前导 v（--version=v1.2.3 带 v，
# Info.plist 的 CFBundleVersion 只写 1.2.3）
APP_VERSION="${APP_VERSION#v}"

echo "正在构建 ${APP_NAME}（release）…"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift build --package-path "$ROOT_DIR" -c release --quiet

echo "正在创建应用包…"
rm -rf "${APP_DIR}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

# Copy executable
cp "${BUILD_DIR}/${APP_NAME}" "${MACOS_DIR}/${APP_NAME}"

if [[ -f "${ICON_SOURCE}" ]]; then
    cp "${ICON_SOURCE}" "${RESOURCES_DIR}/${APP_NAME}.icns"
fi

# 本地化资源（系统标准面板/菜单按所选语言显示）
for lproj in "$ROOT_DIR"/Assets/*.lproj; do
    [[ -d "$lproj" ]] && cp -R "$lproj" "${RESOURCES_DIR}/"
done

# Create Info.plist
cat > "${CONTENTS_DIR}/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>SWizardNeo</string>
    <key>CFBundleIdentifier</key>
    <string>com.swizardneo.app</string>
    <key>CFBundleName</key>
    <string>SWizardNeo</string>
    <key>CFBundleDisplayName</key>
    <string>SWizardNeo</string>
    <key>CFBundleIconFile</key>
    <string>SWizardNeo.icns</string>
    <key>CFBundleVersion</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>zh-Hans</string>
        <string>zh-Hant</string>
        <string>en</string>
        <string>ja</string>
        <string>ko</string>
        <string>fr</string>
        <string>es</string>
        <string>hi</string>
        <string>ar</string>
        <string>de</string>
        <string>it</string>
        <string>pt</string>
        <string>nl</string>
        <string>ru</string>
    </array>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>CFBundleSupportedPlatforms</key>
    <array>
        <string>MacOSX</string>
    </array>
    <key>NSLocalNetworkUsageDescription</key>
    <string>SWizardNeo connects to your Nintendo Switch on the local network for FTP file transfer.</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
</dict>
</plist>
PLIST

"$ROOT_DIR/scripts/bundle-dylibs.sh" "$APP_DIR"

echo ""
echo "✅ ${APP_DIR} 已就绪！"
echo ""

if [[ "$INSTALL_TO_APPLICATIONS" == true ]]; then
    echo "正在安装到 /Applications…"
    STAGING_APP="/Applications/.SWizardNeo.app.staging-$$"
    rm -rf "$STAGING_APP"
    ditto "$APP_DIR" "$STAGING_APP"
    rm -rf "$TARGET_APP"
    mv "$STAGING_APP" "$TARGET_APP"
    xattr -dr com.apple.quarantine "$TARGET_APP" || true
    # 强制刷新访达图标缓存（同 Bundle ID 换图标时访达会显示旧图标）
    touch "$TARGET_APP"
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$TARGET_APP" >/dev/null 2>&1 || true
    echo "✅ 已安装到 $TARGET_APP"
    open "$TARGET_APP"
else
    echo "使用方法："
    echo "  open \"$ROOT_DIR/build/${APP_NAME}.app\""
    echo "  # 或运行 scripts/build-app.sh --install"
fi
