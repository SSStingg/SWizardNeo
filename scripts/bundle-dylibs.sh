#!/bin/bash
# 把 Homebrew 的 libusb/libmtp 动态库捆进 .app，避免未装 Homebrew 的机器
# 打开应用时报「无法打开」（上游 issue #1）。主程序与预编译特权助手
# （Contents/Helpers/mtpd、mtp-install）一并扫描、改引用、加 rpath、签名。
# 用法：scripts/bundle-dylibs.sh <SWizardNeo.app 路径>
set -euo pipefail

APP_DIR="${1:?用法：bundle-dylibs.sh <SWizardNeo.app 路径>}"
EXE="$APP_DIR/Contents/MacOS/SWizardNeo"
HELPERS_DIR="$APP_DIR/Contents/Helpers"
FRAMEWORKS_DIR="$APP_DIR/Contents/Frameworks"
mkdir -p "$FRAMEWORKS_DIR"

scan_deps() {
    otool -L "$1" | awk '
        /:$/ { next }
        {
            sub(/^[[:space:]]+/, "")
            if (!sub(/ \(compatibility version .*\)$/, "") || $0 == "") exit 1
            print
            n++
        }
        END { if (!n) exit 1 }
    '
}

# 递归收集可执行文件与已捆库引用的 Homebrew 动态库
# 用下标推进不用数组切片：macOS 自带 bash 3.2 在 set -u 下
# 展开空数组（"${queue[@]:1}" 切到空）会报 unbound variable。
# 已捆库来源登记（base<TAB>源路径一行一条）：同名库来自
# 不同前缀（如默认与非默认 Homebrew 混装）时先到先得会
# 静默用错版本，必须报错让人处理。
bundled_sources=""
# 入队去重：同一库被多处引用只扫描一次。queue 在下方
# 初始化，函数调用时才解析（bash 3.2 兼容，不用关联数组）。
enqueue_once() {
    local candidate="$1"
    local queued
    for queued in "${queue[@]}"; do
        if [[ "$queued" == "$candidate" ]]; then
            return 0
        fi
    done
    queue+=("$candidate")
}
bundle_dep() {
    local dep="$1"
    local base
    base="$(basename "$dep")"
    if [[ ! -f "$dep" ]]; then
        echo "缺少动态库：$dep" >&2; exit 1
    fi
    local existing
    existing="$(printf '%s\n' "$bundled_sources" | awk -F '\t' -v b="$base" '$1 == b { print $2; exit }')"
    if [[ -n "$existing" ]]; then
        # 同一文件的不同写法（opt 链接路径 vs Cellar 真路径、
        # 库 id vs 引用路径）按 inode 认同，不误报冲突。
        if [[ "$existing" != "$dep" ]] && \
           [[ "$(stat -f '%d:%i' "$existing" 2>/dev/null)" != "$(stat -f '%d:%i' "$dep" 2>/dev/null)" ]]; then
            echo "动态库同名冲突：$base 同时来自 $existing 与 $dep，请统一 Homebrew 前缀后重试" >&2
            exit 1
        fi
        return 0
    fi
    bundled_sources="${bundled_sources}${base}"$'\t'"${dep}"$'\n'
    if [[ ! -f "$FRAMEWORKS_DIR/$base" ]]; then
        cp "$dep" "$FRAMEWORKS_DIR/$base"
        chmod u+w "$FRAMEWORKS_DIR/$base"
    fi
    # 包里预先已有的同名库同样入队查传递依赖，不能因为
    # 不是这次拷入的就跳过扫描（其依赖可能还没捆）。
    enqueue_once "$FRAMEWORKS_DIR/$base"
}

queue=("$EXE")
for helper in "$HELPERS_DIR"/*; do
    [[ -f "$helper" ]] && queue+=("$helper")
done
queue_index=0
while [[ $queue_index -lt ${#queue[@]} ]]; do
    current="${queue[$queue_index]}"
    queue_index=$((queue_index + 1))
    deps="$(scan_deps "$current")"
    while IFS= read -r dep; do
        case "$dep" in
            /System/*|/usr/lib/*) continue ;;
            @executable_path/../Frameworks/*|@loader_path/../Frameworks/*)
                # 已指向包内 Frameworks：文件必须真在，否则
                # 在别的机器上打开就报缺库，构建期就报错；
                # 且必须入递归队列查它的传递依赖（它引用的
                # Homebrew 库可能还没捆，只验存在会漏捆）。
                # 保留 Frameworks 下的子目录相对路径，
                # 拒绝 .. 逃出 Frameworks 的引用。
                rest="${dep#*/../Frameworks/}"
                case "$rest" in
                    ''|..|../*|*/..|*/../*)
                        echo "无法定位动态库引用：$dep（$current 引用）" >&2
                        exit 1
                        ;;
                esac
                if [[ ! -f "$FRAMEWORKS_DIR/$rest" ]]; then
                    echo "包内缺少动态库：$dep（Frameworks 里没有 $rest）" >&2
                    exit 1
                fi
                enqueue_once "$FRAMEWORKS_DIR/$rest"
                ;;
            @rpath/*|@loader_path/*|@executable_path/*)
                # 相对引用无法定位源文件：包里已有同名库才放行
                # 并纳入递归扫描，否则明确报错不静默放行。
                base="$(basename "$dep")"
                if [[ -f "$FRAMEWORKS_DIR/$base" ]]; then
                    enqueue_once "$FRAMEWORKS_DIR/$base"
                else
                    echo "无法定位动态库引用：$dep（$current 引用，Frameworks 里没有 $base）" >&2
                    exit 1
                fi
                ;;
            /*)
                # 任意绝对路径的非系统库都捆：默认 Homebrew
                # （/opt/homebrew、/usr/local）之外，非默认前缀
                # （~/homebrew、/opt/local 等）同样处理。
                bundle_dep "$dep"
                ;;
            *)
                echo "无法识别的动态库引用：$dep（$current 引用）" >&2
                exit 1
                ;;
        esac
    done <<< "$deps"
done

# 把所有 Homebrew 绝对路径引用改成 @rpath，并给可执行文件加 Frameworks rpath
rewrite_refs() {
    local target="$1"
    local deps
    deps="$(scan_deps "$target")"
    while IFS= read -r dep; do
        case "$dep" in
            /System/*|/usr/lib/*|@*) continue ;;
            /*)
                # 与收集阶段同一口径：任意绝对路径非系统库
                # （含非默认 Homebrew 前缀）改成 @rpath。
                install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$target"
                ;;
        esac
    done <<< "$deps"
}

rewrite_refs "$EXE"
for helper in "$HELPERS_DIR"/*; do
    [[ -f "$helper" ]] || continue
    rewrite_refs "$helper"
    # 助手在 Contents/Helpers，库在 Contents/Frameworks；
    # @executable_path 兜底助手与库同目录的布局。
    for rpath in "@executable_path/../Frameworks" "@executable_path"; do
        if ! otool -l "$helper" | grep -qF "path $rpath "; then
            install_name_tool -add_rpath "$rpath" "$helper"
        fi
    done
done
for lib in "$FRAMEWORKS_DIR"/*.dylib; do
    [[ -e "$lib" ]] || continue
    install_name_tool -id "@rpath/$(basename "$lib")" "$lib"
    rewrite_refs "$lib"
    # Homebrew 库按构建机系统版本打 minos（如 macOS 27），
    # 直接打包会让旧系统用户 dyld 拒绝加载。libusb/libmtp
    # 只用老 POSIX/IOKit 接口，把 minos 降到与主程序一致
    # 的 15.0；降完逐个核对，核对不过构建直接失败。
    xcrun vtool -set-build-version macos 15.0 15.0 \
        -replace -output "$lib.vtool" "$lib"
    mv "$lib.vtool" "$lib"
    minos="$(otool -l "$lib" | awk '/LC_BUILD_VERSION/{f=1} f && /minos/{print $2; exit}')"
    if [[ "$minos" != "15.0" ]]; then
        echo "动态库 minos 降版失败：$lib minos=$minos" >&2
        exit 1
    fi
done

if ! otool -l "$EXE" | grep -q "@executable_path/../Frameworks"; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$EXE"
fi

# 改过 install name 后必须重新签名（ad-hoc）
for lib in "$FRAMEWORKS_DIR"/*.dylib; do
    [[ -e "$lib" ]] || continue
    codesign --force --sign - "$lib"
done
for helper in "$HELPERS_DIR"/*; do
    [[ -f "$helper" ]] || continue
    codesign --force --sign - "$helper"
done
codesign --force --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

echo "已捆绑动态库："
ls "$FRAMEWORKS_DIR"
echo "已打包特权助手："
ls "$HELPERS_DIR"
