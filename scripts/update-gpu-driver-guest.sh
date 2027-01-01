#!/bin/bash
# 在客体 macOS 内重建并安装 XnuCpuMetal GPU 插件，修复 Safari 启动崩溃。
#
# 背景：AppleMetalOpenGLRenderer 通过 -vendorName 识别 GPU（AMD/ATI/NVIDIA/Intel）；
# 插件动态创建的 XcmBackendDevice 继承 _MTLDevice，默认 vendorName="Apple"，
# 于是走 supportsFamily:1007/1005 分支均失败，打印 "Unknown GPU!!" 并触发
# MTLReleaseAssertionFailure (line 405) -> SIGABRT。补丁让 vendorName 返回宿主 GPU 厂商。
#
# 用法（客体 root）：
#   SRC_TREE=/Users/<GUEST_USER>/xnulinux-gpu   # 内含 src/、scripts/build-plugin-guest.sh、out/libxnu_m2v.dylib
#   sudo bash scripts/update-gpu-driver-guest.sh "$SRC_TREE" [备份标签]
set -euo pipefail
TREE="${1:-/Users/<GUEST_USER>/xnulinux-gpu}"
LABEL="${2:-$(date +%Y%m%d-%H%M)}"
PATCH="${3:-/Users/<GUEST_USER>/xnulinux-gpu/patches-xnucpumetal-vendorname.patch}"
B=/Library/GPUBundles/XnuCpuMetal.bundle

if [ ! -f "$TREE/out/libxnu_m2v.dylib" ]; then
  mkdir -p "$TREE/out"
  cp "$B/Contents/Frameworks/libxnu_m2v.dylib" "$TREE/out/libxnu_m2v.dylib"
fi
if ! grep -q 'xcmDev_vendorName' "$TREE/src/xnu-cpu-metal-bundle/XnuCpuMetalPlugin.mm"; then
  patch -p1 -d "$TREE" < "$PATCH"
fi
bash "$TREE/scripts/build-plugin-guest.sh" "$TREE"
bash "$TREE/scripts/build-plugin-guest.sh" "$TREE" --install "$LABEL"
echo "验证：/tmp/metal_vendor 应输出 vendorName=NVIDIA，Safari 应能正常启动。"
