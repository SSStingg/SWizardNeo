#!/bin/bash
# 把 Homebrew 的 libusb/libmtp 动态库捆进 .app，避免未装 Homebrew 的机器
# 打开应用时报「无法打开」（上游 issue #1）。
# 用法：scripts/bundle-dylibs.sh <SWizardNeo.app 路径>
set -euo pipefail

APP_DIR="${1:?用法：bundle-dylibs.sh <SWizardNeo.app 路径>}"
EXE="$APP_DIR/Contents/MacOS/SWizardNeo"
FRAMEWORKS_DIR="$APP_DIR/Contents/Frameworks"
mkdir -p "$FRAMEWORKS_DIR"

# 递归收集可执行文件与已捆库引用的 Homebrew 动态库
# 用下标推进不用数组切片：macOS 自带 bash 3.2 在 set -u 下
# 展开空数组（"${queue[@]:1}" 切到空）会报 unbound variable。
queue=("$EXE")
queue_index=0
while [[ $queue_index -lt ${#queue[@]} ]]; do
    current="${queue[$queue_index]}"
    queue_index=$((queue_index + 1))
    while IFS= read -r dep; do
        case "$dep" in
            /opt/homebrew/*|/usr/local/*)
                base="$(basename "$dep")"
                if [[ ! -f "$dep" ]]; then
                    echo "缺少动态库：$dep" >&2; exit 1
                fi
                if [[ ! -f "$FRAMEWORKS_DIR/$base" ]]; then
                    cp "$dep" "$FRAMEWORKS_DIR/$base"
                    chmod u+w "$FRAMEWORKS_DIR/$base"
                    queue+=("$FRAMEWORKS_DIR/$base")
                fi
                ;;
        esac
    done < <(otool -L "$current" | tail -n +2 | awk '{print $1}')
done

# 把所有 Homebrew 绝对路径引用改成 @rpath，并给可执行文件加 Frameworks rpath
rewrite_refs() {
    local target="$1"
    while IFS= read -r dep; do
        case "$dep" in
            /opt/homebrew/*|/usr/local/*)
                install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$target"
                ;;
        esac
    done < <(otool -L "$target" | tail -n +2 | awk '{print $1}')
}

rewrite_refs "$EXE"
for lib in "$FRAMEWORKS_DIR"/*.dylib; do
    [[ -e "$lib" ]] || continue
    install_name_tool -id "@rpath/$(basename "$lib")" "$lib"
    rewrite_refs "$lib"
done

if ! otool -l "$EXE" | grep -q "@executable_path/../Frameworks"; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$EXE"
fi

# 改过 install name 后必须重新签名（ad-hoc）
for lib in "$FRAMEWORKS_DIR"/*.dylib; do
    [[ -e "$lib" ]] || continue
    codesign --force --sign - "$lib"
done
codesign --force --sign - "$APP_DIR"

echo "已捆绑动态库："
ls "$FRAMEWORKS_DIR"
