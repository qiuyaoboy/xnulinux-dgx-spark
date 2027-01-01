#!/bin/bash
# 在客体 macOS 内完整重建并升级 XnuCpuMetal GPU 驱动（arm64 + arm64e 通用二进制）。
#
# 解决的问题：
#   1. Safari 启动即 SIGABRT："(AppleMetalOpenGLRenderer) Unknown GPU!!"
#      -> 给 XcmBackendDevice 增加 -vendorName，返回宿主 GPU 厂商（NVIDIA）。
#   2. Blender GUI 所有 shader PSO 失败（437 个 air.arg_type_size / VertexLayout 错误）
#      -> 从 spark 分支 metal2vulkan e57bd01c + 17 个补丁重建桥接层（205 个 xm2v_* 符号），
#         并应用 patches-metal2vulkan-xnulinux-lenient.patch 放宽两处 macOS 27.3 AIR 严格检查。
#   3. Blender 自带 liboslexec.dylib 的 LLVM 符号污染 Apple GPUCompiler
#      -> 在 Blender Info.plist 的 LSEnvironment 中预载系统 libLLVM.dylib；
#         同时把 supports_barycentric_whitelist 改为恒真以接受 Virtio-GPU Venus 设备。
#
# 前置条件（客体）：Xcode CLT、Homebrew llvm@22/bison/flex、rustup nightly-2026-11-03 + rust-src，
# 以及从 spark 分支 fetch-sources.sh 取得的 metal2vulkan / Vulkan-Headers / AdrenoMetal 源码。
# 旧驱动备份在客体 /var/root/metal-YYYYMMDD-*，Blender 原始二进制备份在
# /Users/<GUEST_USER>/blender-orig-backup/。
set -euo pipefail
R="${1:-/Users/<GUEST_USER>/xnulinux-gpu/bridge-new}"
B=/Library/GPUBundles/XnuCpuMetal.bundle
export PATH=/opt/homebrew/bin:$HOME/.cargo/bin:$PATH
OBJCOPY=/opt/homebrew/opt/llvm@22/bin/llvm-objcopy
VK_HDR="$R/build/vk-deps/vulkan-headers/1.4.363.0/include"
BRIDGE="$R/src/xnu-m2v-bridge"
WORK="$R/build/m2v-arm64e-link"
SDK=$(xcrun --show-sdk-path)

echo "=== 1. arm64 桥接层 ==="
(cd "$BRIDGE" && cargo build --release --target aarch64-apple-darwin)
cp "$BRIDGE/target/aarch64-apple-darwin/release/libxnu_m2v.dylib" "$R/out/libxnu_m2v.arm64.dylib"
install_name_tool -id "@rpath/libxnu_m2v.dylib" "$R/out/libxnu_m2v.arm64.dylib"
codesign -s - --force "$R/out/libxnu_m2v.arm64.dylib" 2>/dev/null

echo "=== 2. arm64e 桥接层（PAC 安全）==="
export RUSTUP_TOOLCHAIN=nightly-2026-11-03-aarch64-apple-darwin
(cd "$BRIDGE" && cargo build -Zbuild-std=std,panic_unwind --target arm64e-apple-darwin --release)
mkdir -p "$WORK/objs"
/usr/bin/clang -arch arm64e -O2 -I"$VK_HDR" -c "$R/src/AdrenoMetal/bridge/RustPacBoundary.c" -o "$WORK/RustPacBoundary.o"
(cd "$WORK/objs" && rm -f *.o && ar x "$BRIDGE/target/arm64e-apple-darwin/release/libxnu_m2v.a")
for obj in "$WORK/objs"/*.o; do
  "$OBJCOPY" \
    --redefine-sym _pthread_create=_nmb_pac_pthread_create \
    --redefine-sym __tlv_atexit=_nmb_pac_tlv_atexit \
    --redefine-sym _atexit=_nmb_pac_atexit \
    --redefine-sym ___cxa_atexit=_nmb_pac_cxa_atexit \
    --redefine-sym __dyld_register_func_for_add_image=_nmb_pac_dyld_register_func_for_add_image \
    --redefine-sym __Unwind_Backtrace=_nmb_pac_Unwind_Backtrace \
    --redefine-sym _dlsym=_nmb_pac_dlsym \
    "$obj" "$obj.tmp"
  mv "$obj.tmp" "$obj"
done
ar rcs "$WORK/libxnu_m2v_pac.a" "$WORK/objs"/*.o
/usr/bin/clang -arch arm64e -dynamiclib -Wl,-force_load,"$WORK/libxnu_m2v_pac.a" \
  "$WORK/RustPacBoundary.o" -liconv -lSystem \
  -install_name "@rpath/libxnu_m2v.dylib" -o "$R/out/libxnu_m2v.arm64e.dylib"
python3 "$R/scripts/rust-pac-rewrite.py" "$R/out/libxnu_m2v.arm64e.dylib"
codesign -s - --force "$R/out/libxnu_m2v.arm64e.dylib" 2>/dev/null
lipo -create "$R/out/libxnu_m2v.arm64.dylib" "$R/out/libxnu_m2v.arm64e.dylib" -output "$R/out/libxnu_m2v.dylib"
codesign -s - --force "$R/out/libxnu_m2v.dylib" 2>/dev/null
cp "$R/out/libxnu_m2v.dylib" "$R/out/libxnu_m2v.link.dylib"

echo "=== 3. 插件（arm64 + arm64e）==="
for a in arm64 arm64e; do
  clang++ -arch "$a" -bundle -O2 -Wno-deprecated-declarations -std=c++20 -fobjc-arc \
    -isysroot "$SDK" -F"$SDK/System/Library/PrivateFrameworks" \
    -I"$R/src/xnu-m2v-bridge/include" -I"$R/src/xnu-cpu-metal-bundle" \
    "$R/src/xnu-cpu-metal-bundle/XnuCpuMetalPlugin.mm" \
    -L"$R/out" -lxnu_m2v -Wl,-rpath,@loader_path/../Frameworks \
    -framework Foundation -framework Metal -framework IOKit -framework IOSurface -framework IOGPU \
    -o "$R/out/XnuCpuMetal.$a" &
  pids="${pids:-} $!"
done
for p in $pids; do wait "$p"; done
lipo -create "$R/out/XnuCpuMetal.arm64" "$R/out/XnuCpuMetal.arm64e" -output "$R/out/XnuCpuMetal"
codesign -s - --force "$R/out/XnuCpuMetal" 2>/dev/null

echo "=== 4. 安装（保留备份）==="
LABEL="$(date +%Y%m%d-%H%M)"
K="/var/root/metal-$LABEL"
sudo cp -R "$B" "$K"
sudo cp "$R/out/libxnu_m2v.dylib" "$B/Contents/Frameworks/libxnu_m2v.dylib.new"
sudo mv -f "$B/Contents/Frameworks/libxnu_m2v.dylib.new" "$B/Contents/Frameworks/libxnu_m2v.dylib"
sudo cp "$R/out/XnuCpuMetal" "$B/Contents/MacOS/XnuCpuMetal.new"
sudo mv -f "$B/Contents/MacOS/XnuCpuMetal.new" "$B/Contents/MacOS/XnuCpuMetal"
sudo codesign -s - --force "$B"
echo "已安装，旧驱动备份：$K"
echo "验证：/tmp/metal_vendor 应输出 vendorName=NVIDIA；open -a Safari、open -a Blender 均应正常渲染。"
