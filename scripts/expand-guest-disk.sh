#!/usr/bin/env bash
# 在 DGX Spark (arm64 Linux) 上扩容客体 macOS 磁盘镜像的 GPT 分区：
# 1) 停止 xnulinux.service，确认 xnu.ko 已释放 mac.img；
# 2) truncate 稀疏扩展镜像文件到 TARGET_GIB GiB；
# 3) 将第 3 分区 RecoveryOSContainer 原样搬到盘尾（保留 GUID/类型/名称与数据），
#    保持第 2 分区 Container 原大小不变，在 P2 与 P3 之间留出空闲间隙；
# 4) 启动客体后，在客体 macOS 内执行 `diskutil apfs resizeContainer disk0s2 0`，
#    由 macOS 自己吞并间隙并同步扩展 APFS 容器（直接把 P2 顶到 P3 前会让 diskutil
#    报 -69519，因为缺少分区表间隙）。
# 用法：sudo bash expand-guest-disk.sh [镜像路径，默认 /var/lib/xnulinux/mac.img]
set -euo pipefail

IMG="${1:-/var/lib/xnulinux/mac.img}"
TARGET_GIB="${TARGET_GIB:-100}"
APFS_TYPE="7C3457EF-0000-11AA-AA11-00306543ECAC"
REC_TYPE="52637672-7900-11AA-AA11-00306543ECAC"

[[ $EUID -eq 0 ]] || { echo "请用 sudo 运行" >&2; exit 1; }
systemctl stop xnulinux
if lsmod | grep -q '^xnu '; then
  echo "xnu.ko 仍未卸载，中止" >&2
  exit 1
fi
if fuser "$IMG" 2>/dev/null; then
  echo "镜像仍被占用，中止" >&2
  exit 1
fi
sgdisk -v "$IMG" >/dev/null

info() { sgdisk -i "$1" "$IMG"; }
first_sector() { info "$1" | awk -F: '/^First sector/{split($2,a," "); gsub(/[^0-9]/,"",a[1]); print a[1]}'; }
size_sectors() { info "$1" | awk -F: '/^Partition size/{split($2,a," "); print a[1]}'; }
guid() { info "$1" | awk -F: '/^Partition unique GUID/{gsub(/ /,"",$2); print $2}'; }

p2_start=$(first_sector 2); p2_guid=$(guid 2); p2_size=$(size_sectors 2)
p3_start=$(first_sector 3); p3_size=$(size_sectors 3); p3_guid=$(guid 3)
[ -n "$p2_start" ] && [ -n "$p2_size" ] && [ -n "$p3_start" ] && [ -n "$p3_size" ] || {
  echo "无法读取 P2/P3 分区表项，请先恢复原始 GPT" >&2; exit 1;
}
echo "原布局: P2 start=$p2_start size=$p2_size GUID=$p2_guid; P3 start=$p3_start size=$p3_size GUID=$p3_guid"

new_total=$((TARGET_GIB * 1024 * 1024 * 1024 / 512))
# 备份 GPT 占盘尾 33 扇区；P3 起点按 1 MiB (2048 扇区) 对齐
p3_new_start=$(( ((new_total - 34 - p3_size) / 2048) * 2048 ))
p3_new_end=$((p3_new_start + p3_size - 1))
echo "新布局(${TARGET_GIB} GiB): P2 $p2_start..$((p2_start + p2_size - 1))（保持不变，留出间隙）; P3 $p3_new_start..$p3_new_end"

truncate -s "${TARGET_GIB}G" "$IMG"
sgdisk -d 3 "$IMG" >/dev/null
sgdisk -e "$IMG" >/dev/null
sgdisk -n "3:${p3_new_start}:${p3_new_end}" -t "3:${REC_TYPE}" -u "3:${p3_guid}" -c '3:RecoveryOSContainer' "$IMG" >/dev/null
echo "搬运 RecoveryOSContainer（$((p3_size * 512 / 1024 / 1024)) MiB）..."
dd if="$IMG" of="$IMG" bs=512 skip="$p3_start" seek="$p3_new_start" count="$p3_size" conv=notrunc status=progress
sgdisk -v "$IMG"
sgdisk -p "$IMG"

echo "=== 启动客体 ==="
systemctl reset-failed xnulinux || true
systemctl start xnulinux
echo "客体启动后，在 macOS 内执行：diskutil apfs resizeContainer disk0s2 0"
