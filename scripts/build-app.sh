#!/bin/bash
set -euo pipefail

# Build SWizardNeo.app — a proper macOS app bundle you can double-click

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="SWizardNeo"
BUILD_DIR="$ROOT_DIR/.build/release"
OUTPUT_APP="$ROOT_DIR/build/${APP_NAME}.app"
TARGET_APP="/Applications/${APP_NAME}.app"
ICON_SOURCE="$ROOT_DIR/Assets/${APP_NAME}.icns"
INSTALL_TO_APPLICATIONS=false
# 版本号唯一真源是代码里的 AppVersionInfo.current（界面/更新比较同源），
# 不再取 git tag；发版时改常量，或用 --version=x.y.z 覆盖。
APP_VERSION="$(sed -n 's/.*static let current = "\([0-9][0-9.]*\)".*/\1/p' "$ROOT_DIR/Sources/SWizardNeo/AppUpdate.swift" | head -n 1)"
APP_VERSION="${APP_VERSION:-1.0.7}"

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
mkdir -p "$ROOT_DIR/build"
STAGING_DIR="$(mktemp -d "$ROOT_DIR/build/.${APP_NAME}.XXXXXX")"
# 旧构建暂存必须在 staging 之外：新版 mv 落位失败时，
# trap 清 staging 绝不能把唯一的旧构建一起删掉。
PREVIOUS_HOLDER=""
PREVIOUS_APP=""
cleanup_build_staging() {
    local status=$?
    if [[ -n "$PREVIOUS_APP" && ( -e "$PREVIOUS_APP" || -L "$PREVIOUS_APP" ) ]]; then
        if [[ ! -e "$OUTPUT_APP" && ! -L "$OUTPUT_APP" ]]; then
            # 新版没落位：把旧构建移回原位；移不回也保留
            # 在 staging 外并明说路径，绝不随 trap 删除。
            if mv "$PREVIOUS_APP" "$OUTPUT_APP"; then
                echo "⚠️ 构建失败，已恢复旧构建到 $OUTPUT_APP" >&2
                rm -rf "$PREVIOUS_HOLDER" || true
            else
                echo "⚠️ 构建失败，旧构建保留在 $PREVIOUS_APP，请手动移回 $OUTPUT_APP" >&2
            fi
        elif [[ "$status" -eq 0 ]]; then
            rm -rf "$PREVIOUS_HOLDER" || true
        else
            echo "⚠️ 构建失败，旧构建保留在 $PREVIOUS_APP（新构建已在 $OUTPUT_APP），请确认后手动删除" >&2
        fi
    elif [[ -n "$PREVIOUS_HOLDER" ]]; then
        rm -rf "$PREVIOUS_HOLDER" || true
    fi
    rm -rf "$STAGING_DIR" || true
}
trap cleanup_build_staging EXIT
trap 'exit 1' HUP INT TERM
APP_DIR="$STAGING_DIR/${APP_NAME}.app"
CONTENTS_DIR="${APP_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

# Copy executable
cp "${BUILD_DIR}/${APP_NAME}" "${MACOS_DIR}/${APP_NAME}"

# 预编译特权助手（mtpd / mtp-install）进 Contents/Helpers：
# 运行时不再现编译，用户机器不需要 Homebrew / Xcode 命令行工具。
# libusb/libmtp 只在构建机上需要，dylib 由 bundle-dylibs.sh 捆进包。
HELPERS_DIR="${CONTENTS_DIR}/Helpers"
mkdir -p "${HELPERS_DIR}"
BREW_PREFIX="$(brew --prefix 2>/dev/null || echo /opt/homebrew)"
for header in libusb-1.0/libusb.h libmtp.h; do
    if [[ ! -f "${BREW_PREFIX}/include/${header}" ]]; then
        echo "构建机缺少 ${header}，请先 brew install libusb libmtp" >&2
        exit 1
    fi
done
for helper in mtpd mtp-install; do
    cc -O2 -arch arm64 -mmacosx-version-min=15.0 \
        -I"${BREW_PREFIX}/include" -L"${BREW_PREFIX}/lib" \
        "$ROOT_DIR/Helpers/${helper}.c" -o "${HELPERS_DIR}/${helper}" \
        -lmtp -lusb-1.0 -lpthread
done

if [[ -f "${ICON_SOURCE}" ]]; then
    cp "${ICON_SOURCE}" "${RESOURCES_DIR}/${APP_NAME}.icns"
fi

# 第三方库许可证（libusb/libmtp 为 LGPL，打包分发须附说明与全文）
mkdir -p "${RESOURCES_DIR}/Licenses"
cp "$ROOT_DIR"/Licenses/*.txt "${RESOURCES_DIR}/Licenses/"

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
if [[ -e "$OUTPUT_APP" || -L "$OUTPUT_APP" ]]; then
    PREVIOUS_HOLDER="$(mktemp -d "$ROOT_DIR/build/.${APP_NAME}-previous.XXXXXX")"
    PREVIOUS_APP="$PREVIOUS_HOLDER/previous.app"
    mv "$OUTPUT_APP" "$PREVIOUS_APP"
fi
mv "$APP_DIR" "$OUTPUT_APP"
APP_DIR="$OUTPUT_APP"
# 新构建已落位，旧构建才可删；删失败由 trap 保留并报路径。
if [[ -n "$PREVIOUS_HOLDER" ]]; then
    rm -rf "$PREVIOUS_HOLDER"
    PREVIOUS_HOLDER=""
    PREVIOUS_APP=""
fi

echo ""
echo "✅ ${APP_DIR} 已就绪！"
echo ""

if [[ "$INSTALL_TO_APPLICATIONS" == true ]]; then
    echo "正在安装到 /Applications…"
    # 先暂存新版并校验，再把旧版移到备份路径，最后换入新版；
    # 任一步失败回滚旧版，绝不先删旧版再祈祷新版能落位。
    INSTALL_STAGING_DIR="$(mktemp -d "/Applications/.SWizardNeo.XXXXXX")"
    BACKUP_APP=""
    INSTALL_COMMITTED=false
    rollback_install() {
        if [[ "$INSTALL_COMMITTED" != true ]]; then
            if [[ -n "$BACKUP_APP" ]] && [[ -e "$BACKUP_APP" || -L "$BACKUP_APP" ]]; then
                rm -rf "$TARGET_APP"
                mv "$BACKUP_APP" "$TARGET_APP" || true
                echo "⚠️ 安装失败，已回滚旧版到 $TARGET_APP" >&2
            fi
        fi
        rm -rf "$INSTALL_STAGING_DIR" "$STAGING_DIR"
        if [[ -n "$PREVIOUS_HOLDER" ]]; then
            rm -rf "$PREVIOUS_HOLDER"
        fi
    }
    trap rollback_install EXIT
    trap 'exit 1' HUP INT TERM
    ditto "$APP_DIR" "$INSTALL_STAGING_DIR/${APP_NAME}.app"
    codesign --verify --deep --strict "$INSTALL_STAGING_DIR/${APP_NAME}.app"
    if [[ -e "$TARGET_APP" || -L "$TARGET_APP" ]]; then
        BACKUP_CANDIDATE="/Applications/.SWizardNeo.app.backup-$(date +%Y%m%d-%H%M%S)-$$"
        mv "$TARGET_APP" "$BACKUP_CANDIDATE"
        BACKUP_APP="$BACKUP_CANDIDATE"
        echo "旧版已备份到：$BACKUP_APP"
    else
        echo "未发现旧版，无需备份。"
    fi
    mv "$INSTALL_STAGING_DIR/${APP_NAME}.app" "$TARGET_APP"
    codesign --verify --deep --strict "$TARGET_APP"
    INSTALL_COMMITTED=true
    trap - EXIT HUP INT TERM
    rm -rf "$INSTALL_STAGING_DIR" "$STAGING_DIR"
    if [[ -n "$PREVIOUS_HOLDER" ]]; then
        rm -rf "$PREVIOUS_HOLDER"
        PREVIOUS_HOLDER=""
        PREVIOUS_APP=""
    fi
    xattr -dr com.apple.quarantine "$TARGET_APP" || true
    # 强制刷新访达图标缓存（同 Bundle ID 换图标时访达会显示旧图标）
    touch "$TARGET_APP" || true
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$TARGET_APP" >/dev/null 2>&1 || true
    echo "✅ 已安装到 $TARGET_APP"
    if [[ -n "$BACKUP_APP" ]]; then
        echo "旧版备份保留在：$BACKUP_APP（确认新版正常后可自行删除）"
    fi
    open "$TARGET_APP"
else
    echo "使用方法："
    echo "  open \"$ROOT_DIR/build/${APP_NAME}.app\""
    echo "  # 或运行 scripts/build-app.sh --install"
fi
