#!/usr/bin/env bash
# 拉取 AFK-surf/xnulinux main 分支源码快照到 upstream/src
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UPSTREAM_DIR="$ROOT/upstream"
URL="https://codeload.github.com/AFK-surf/xnulinux/tar.gz/refs/heads/main"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "==> 下载上游源码快照: $URL"
curl -fL --retry 2 --connect-timeout 15 -o "$TMP/src.tar.gz" "$URL"

echo "==> 校验并解压"
tar -tzf "$TMP/src.tar.gz" >/dev/null
tar -xzf "$TMP/src.tar.gz" -C "$TMP"

if [ ! -d "$TMP/xnulinux-main" ]; then
  echo "错误：解压后未找到 xnulinux-main 目录" >&2
  exit 1
fi

echo "==> 更新 upstream/src 与压缩包"
rm -rf "$UPSTREAM_DIR/src"
mv "$TMP/xnulinux-main" "$UPSTREAM_DIR/src"
cp "$TMP/src.tar.gz" "$UPSTREAM_DIR/xnulinux-main.tar.gz"

echo "完成：上游快照已更新到 $UPSTREAM_DIR/src"
echo "文件时间戳：$(stat -f '%Sm' "$UPSTREAM_DIR/src/README.md" 2>/dev/null || stat -c '%y' "$UPSTREAM_DIR/src/README.md")"
