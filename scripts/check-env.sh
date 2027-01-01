#!/usr/bin/env bash
# 检查本机与 xnulinux 要求的差距（只读，不修改系统）
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARCH="$(uname -m)"
OS="$(uname -s)"
WARN=0

line() { printf '%-34s %s\n' "$1" "$2"; }
warn() { WARN=$((WARN + 1)); printf '  [!] %s\n' "$1"; }

echo "== xnulinux 环境检查 =="
line "架构 (要求 arm64)" "$ARCH"
if [ "$ARCH" != "arm64" ] && [ "$ARCH" != "aarch64" ]; then
  warn "xnulinux 仅支持 arm64，不支持 $ARCH"
fi

line "操作系统" "$OS"
case "$OS" in
  Linux)
    KVER="$(uname -r)"
    line "Linux 内核" "$KVER"
    PAGESIZE="$(getconf PAGESIZE 2>/dev/null || echo unknown)"
    line "页大小 (要求 4096)" "$PAGESIZE"
    [ "$PAGESIZE" = "4096" ] || warn "页大小非 4 KiB，fki.ko 不兼容"
    MEM_KB="$(awk '/MemTotal/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
    line "内存总量 (要求 >= 16GB)" "$((MEM_KB / 1024 / 1024)) GB"
    [ "$MEM_KB" -ge 16777216 ] || warn "内存不足 16 GB"
    if [ -r /proc/cpuinfo ]; then
      if grep -qi 'pauth' /proc/cpuinfo; then
        line "PAC (FEAT_PAuth)" "已检测到"
      else
        line "PAC (FEAT_PAuth)" "未在 /proc/cpuinfo 中确认"
        warn "需确认 CPU 支持 PAC，否则 fki.ko 会拒绝加载"
      fi
    fi
    ;;
  Darwin)
    SWVER="$(sw_vers -productVersion 2>/dev/null || echo unknown)"
    line "macOS 版本" "$SWVER"
    MEM_BYTES="$(sysctl -n hw.memsize 2>/dev/null || echo 0)"
    line "内存总量" "$((MEM_BYTES / 1024 / 1024 / 1024)) GB"
    warn "当前是 macOS，不是 arm64 Linux 宿主机；编译/加载 xnu.ko 需在 arm64 Linux 环境进行"
    ;;
  *) warn "未知系统 $OS，请人工核对要求" ;;
esac

if command -v xcode-select >/dev/null 2>&1; then
  XCODE_PATH="$(xcode-select -p 2>/dev/null)" || XCODE_PATH=""
  if [ -n "$XCODE_PATH" ] && [ -d "$XCODE_PATH" ]; then
    line "Xcode / CLT" "$XCODE_PATH"
  else
    line "Xcode / CLT" "未安装"
    warn "制作系统盘与构建 GPU 组件需要带 Xcode 的 Mac"
  fi
fi

line "上游源码快照" "$([ -f "$ROOT/upstream/src/README.md" ] && echo "已就绪" || echo "缺失，请运行 scripts/sync-upstream.sh")"
[ -f "$ROOT/upstream/src/README.md" ] || WARN=$((WARN + 1))

echo
if [ "$WARN" -eq 0 ]; then
  echo "结论：环境满足要求（仍建议按 docs/requirements.md 核对 EL1 / TCR 等细节）。"
else
  echo "结论：有 $WARN 项需要注意，详见 docs/requirements.md。"
fi
