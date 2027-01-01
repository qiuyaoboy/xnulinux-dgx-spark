#!/usr/bin/env bash
# 在 DGX Spark (arm64 Linux) 上运行：在 mac.img / mac.conf / trustcache.bin 就位后，
# 将 xnulinux 客体从 PureDarwin 切换到 macOS 27.3，并重启 xnulinux.service。
# 用法：sudo bash deploy-switch-to-macos.sh [产物目录，默认 /var/lib/xnulinux]
set -euo pipefail

DIR="${1:-/var/lib/xnulinux}"
CONF="/etc/xnulinux.conf"
TRUSTCACHE="/lib/firmware/xnu/trustcache-mac.bin"
SLOT_A="/lib/firmware/xnu/slots/A"

echo "=== 前置检查 ==="
[[ $(uname -m) == "aarch64" || $(uname -m) == "arm64" ]] || { echo "必须在 arm64 Linux 上运行" >&2; exit 1; }
[[ $EUID -eq 0 ]] || { echo "请用 sudo 运行" >&2; exit 1; }
for f in mac.img mac.conf trustcache.bin; do
  [[ -s "$DIR/$f" ]] || { echo "缺少产物: $DIR/$f" >&2; exit 1; }
done
for key in ROOT_UUID BOOT_UUID; do
  grep -q "^${key}=." "$DIR/mac.conf" || { echo "mac.conf 缺少 $key" >&2; exit 1; }
done
[[ -s "$SLOT_A/kc.bin" && -x "$SLOT_A/kernel.macho" ]] || { echo "slot A 内核集合不完整: $SLOT_A" >&2; exit 1; }

echo "=== 备份现有配置 ==="
cp -a "$CONF" "${CONF}.bak.$(date +%Y%m%d-%H%M%S)"

echo "=== 安装静态信任缓存 ==="
install -m 644 "$DIR/trustcache.bin" "$TRUSTCACHE"

echo "=== 更新 $CONF ==="
python3 - "$CONF" "$DIR" "$TRUSTCACHE" <<'PY'
import sys
from pathlib import Path

conf, directory, trustcache = map(Path, sys.argv[1:])
updates = {
    "IMAGE": "xnu/slots/A/kc.bin",
    "DISK": str(directory / "mac.img"),
    "MAC_CONF": str(directory / "mac.conf"),
    # xnu.ko 通过 request_firmware() 读取 trustcache，必须是相对 /lib/firmware 的路径
    "TRUSTCACHE": "xnu/trustcache-mac.bin",
    "GPU": "auto",
}
lines = conf.read_text().splitlines()
seen = set()
out = []
for line in lines:
    key = line.split("=", 1)[0].strip() if "=" in line else ""
    if key in updates:
        out.append(f"{key}={updates[key]}")
        seen.add(key)
    else:
        out.append(line)
for key, val in updates.items():
    if key not in seen:
        out.append(f"{key}={val}")
conf.write_text("\n".join(out) + "\n")
PY
grep -vE '^#|^$' "$CONF"

echo "=== 重启托管服务 ==="
systemctl restart xnulinux
sleep 3
systemctl --no-pager status xnulinux | head -20 || true
echo
echo "=== 复核命令 ==="
echo "sudo journalctl -u xnulinux -n 40 --no-pager"
echo "sudo journalctl -k --no-pager | grep 'darwin console:' | tail -30"
echo "VNC: <spark-ip>:5903（macOS 桌面）/ 5901（Spark Ubuntu 桌面）；5900 保留给其他应用"
