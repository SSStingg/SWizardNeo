#!/bin/bash
# SWizardNeo MTP 文件管理真机探针：检查依赖 -> 编译 -> sudo 运行
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROBE_SRC="$ROOT_DIR/probe/mtp-probe.c"
PROBE_BIN="$(mktemp -d /tmp/swizard-probe.XXXXXX)/mtp-probe"

echo "=== SWizardNeo MTP 探针 ==="
echo "前置确认：Lite 已开 DBI -> Run MTP responder，USB 数据线连 Mac，SWizardNeo 和 OpenMTP 已关闭。"
echo

missing=0
for tool in brew pkg-config cc; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "缺工具：$tool"
        missing=1
    fi
done
if [ "$missing" -ne 0 ]; then
    echo "先装依赖：brew install libusb libmtp pkg-config"
    exit 1
fi

for pkg in libmtp libusb-1.0; do
    if ! pkg-config --exists "$pkg"; then
        echo "pkg-config 找不到 $pkg，先装依赖：brew install libusb libmtp pkg-config"
        exit 1
    fi
done
echo "依赖齐全：libmtp $(pkg-config --modversion libmtp)，libusb $(pkg-config --modversion libusb-1.0)"

echo "正在编译探针…"
# shellcheck disable=SC2046
if ! cc -O1 -Wall -o "$PROBE_BIN" "$PROBE_SRC" -I"$(brew --prefix)/include" $(pkg-config --cflags --libs libmtp libusb-1.0); then
    echo "编译失败，把上面的报错截图回传。"
    exit 1
fi
echo "编译成功。接下来 sudo 运行，输一次管理员密码（分离 macOS 内核驱动需要 root）。"
echo

sudo "$PROBE_BIN"
status=$?
echo
echo "探针退出码：${status}（0=全过，2=有 FAIL，3=有 SKIP/未全跑完，1=没连上设备或依赖/编译失败）"
echo "把终端全部输出截图或复制回传。"
exit "$status"
