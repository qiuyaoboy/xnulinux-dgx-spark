# FreeCAD 在 xnuLinux macOS 上白屏问题的定位与修复

> 目标环境：DGX Spark（ARM64 Ubuntu 宿主）+ xnuLinux macOS 27.3 arm64 guest（`<GUEST_IP>`，VNC `5903`，1920×1080）
> 目标应用：FreeCAD 1.1.4（`/Applications/FreeCAD.app`）
> 文档日期：2027-01-01
> 结论：**已修复**。无需手工注入，`open -a FreeCAD` 或双击 `FreeCAD.app` 即可显示完整界面，工具栏全部按钮可见且可交互；系统 `XnuCpuMetal.bundle` 已恢复原版。

---

## 目录

1. [现象与影响](#1-现象与影响)
2. [环境背景与 GPU 渲染链路](#2-环境背景与-gpu-渲染链路)
3. [根因分析：五层叠加故障](#3-根因分析五层叠加故障)
4. [排查过程与关键实验](#4-排查过程与关键实验)
5. [最终修复方案](#5-最终修复方案)
6. [安装、验证与回退](#6-安装验证与回退)
7. [证据与归档文件](#7-证据与归档文件)
8. [已知限制与正式修法方向](#8-已知限制与正式修法方向)

---

## 1. 现象与影响

| 项目 | 表现 |
|---|---|
| 原生启动 | 窗口框架出现，但内容区全白/空白；随后可能崩溃 |
| 首轮 PoC 后 | 进程不再崩溃，但仍是空白窗口 |
| 第二轮 PoC 初期（r13） | 渲染进入 Qt/GLR 路径后崩溃于 `CFRetain` |
| 镜像版初期（r21） | 画面出现但部分工具栏按钮「没出来」、画面错位 |
| 最终状态（r24 / 自动注入） | 三行工具栏全部按钮、Start Page、Model 树、状态栏完整渲染；AX 与鼠标交互正常 |

崩溃报告关键栈（r13，`freecad-2027-01-01-011354.ips`）：

```text
CFRetain
-[XcmTexture xcmViewWithPixelFormat:textureType:levels:slices:swizzle:]
-[XcmTexture newTextureViewWithPixelFormat:textureType:levels:slices:swizzle:]
makeTextureViewRscIfNeeded(...)
GLRTextureResource::getGLViewResource(...)
GLDContextRec::addRenderPassResources()
gldClearFramebufferData
glClear_Exec
QRhiGles2::executeCommandBuffer(...)
```

异常：`EXC_BREAKPOINT` / `SIGTRAP`，`esr = (Breakpoint) pointer authentication trap DA`，`CFRetain+84` 为 `brk #0xc472`（`autda` 校验 `isa` 的 DA 签名失败）。

---

## 2. 环境背景与 GPU 渲染链路

xnuLinux 的 macOS guest 通过 Virtio-GPU Venus 把 Metal 调用转发到宿主 GB10 GPU：

```text
FreeCAD (Qt 6 / QRhi / OpenGL)
  → AppleMetalOpenGLRenderer.bundle (GLR: GLRDeviceDrawable / GLRDrawable::attachDrawable)
  → Metal / XnuCpuMetal.bundle (XcmBackendDevice / XcmTexture)
  → libxnu_m2v.dylib (metal2vulkan)
  → xnudrmd / virglrenderer (Venus) → NVIDIA GB10
```

关键系统组件与源码位置：

- `/System/Library/Extensions/AppleMetalOpenGLRenderer.bundle/Contents/MacOS/AppleMetalOpenGLRenderer`
  - 反汇编：`/System/Volumes/Data/private/tmp/glr.asm`
  - `GLDLibrary` 全局：`image base + 0x68ec8`；`+0x20 = gfxIODataFlush`，`+0x28 = gfxIODataBindSurface`
- `/System/Volumes/Data/Users/<GUEST_USER>/xnulinux-gpu/bridge-new/src/xnu-cpu-metal-bundle/`
  - `XnuCpuMetalShim.h`：`resolveStub` 打印 `XnuCpuMetal: <prog>: stubbed <Class> <selector>`
  - `XnuCpuMetalPlugin.mm`：`xcmNewTextureOverIOSurface`（约 5285 行）、`xcmDev_newTextureIOSurface`（约 5380 行）、`-[XcmTexture xcmViewWithPixelFormat:...]`（约 1245 行）
- `/System/Library/Frameworks/OpenGL.framework/Versions/A/Libraries/libGFXShared.dylib`：`gfxIODataBindSurface`

原生启动时的第一条日志：

```text
XnuCpuMetal: freecad: stubbed XcmBackendDevice newGLDrawable
```

---

## 3. 根因分析：五层叠加故障

### 3.1 第一层：`XcmBackendDevice newGLDrawable` 被 stub

`XnuCpuMetal` 对未实现的 Metal 类方法插入 `stub`，返回空/无效对象。GLR 调用 `-newGLDrawable` 拿到空 drawable，导致后续 `setDrawableSurface:` 无法建立。

协议契约（Objective-C runtime 自省得到）：

```text
MTLGLDrawable:
  width / height / surfaceWidth / surfaceHeight / windowMode / clearDrawable
  lookupIOSurfaceAtIndex:
  setDrawableSurface:mode:colorDepthMode:face:level:volatile:fixedSource:scaleOptions:scaledWidth:scaledHeight:
  setSwapInterval:limit:
  setSwapRectX:y:w:h:
  signalSharedEvent:value:operation:

IOGPUMetalDevice:
  -newGLDrawable                         @16@0:8
  -getSurfaceMode:width:height:forId:    i44@0:8^Q16^I24^I32I40
```

### 3.2 第二层：`gfxIODataBindSurface` 返回 `0xE00002BC`

即使补齐 `newGLDrawable` 与 `getSurfaceMode:width:height:forId:`，`GLRDrawable::attachDrawable` 仍只调用 `setSwapRectX:` / `setSwapInterval:`，从不进入 `setDrawableSurface:`。

追到 `GLDLibrary +0x28`（`gfxIODataBindSurface`）后确认：对 WindowServer 传来的 surface ID（如 292/293、354/355），原函数返回 `-536870212`（`0xE00002BC`，`kIOReturnError`），且 `IOSurfaceLookup(sid)` 失败。原因是 WindowServer 的 IOSurface 没有通过正确的 mach port/权限握手传递到客户端进程。

反汇编还显示 `libGFXShared` 中 `GLDLibrary +0x28` 实际是**间接跳板**：从全局表加载函数指针再 `braaz`，表为空则直接返回 0。

### 3.3 第三层：GLR 缓存键 `oldSid` 与替换 surface ID 不一致

用本地创建的 global IOSurface 替换 `gfxIODataBindSurface` 后，虽然能进入 `setDrawableSurface:`，但 `GLDTextureRec::load` 崩溃于 `os_unfair_lock_lock`（`x0=0x3c`）。

原因：`*a2` 指向的 `oldSid`（如 313/318/354）是 GLR `GLRDeviceDrawable` 的缓存键；而新创建的 surface 得到的是较小的 ID（如 44），缓存查不到对应 drawable，纹理加载一步错乱。

同时 `metal2vulkan` 对 IOSurface 布局有硬性要求：

- `kIOSurfaceBytesPerElement = 4`，BGRA（`0x42475241`）
- `kIOSurfaceBytesPerRow` 必须 **256 字节对齐**（如 3497×1080 → 14080 字节；未对齐的 3008 会触发 `Refused(BufferTextureLayout ...)`）
- 显式提供 `kIOSurfaceAllocSize = bpr * height`
- `kIOSurfaceIsGlobal = true`

`id_test.m` 证实 IOSurface ID 单调递增，因此可以通过「保留 1×1 微小 surface 把计数器推进到 `firstId-1`，再连续分配 12 个全局大 surface」的方式，精确命中 `targetSid`。

### 3.4 第四层：`IOSurfaceLookup` 包装对象 use-after-free → `CFRetain` PAC trap

精确 sid 匹配后（r13），FreeCAD 进入 `glClear_Exec` / `QRhiGles2::executeCommandBuffer`，但在 `-[XcmTexture xcmViewWithPixelFormat:...]` 的 `CFRetain(_iosurface)` 处触发 `autda` DA 签名失败。

最初误判为 PAC 密钥问题（r14 尝试全局 interpose `CFRetain`/`CFRelease`，导致 FreeCAD 立即崩溃，方案废弃）。在 `XnuCpuMetalPlugin.mm` 临时插入只读诊断后抓到决定性证据：

```text
XCMVIEW n=1/n=2  ios=0x7b8d2f5ea0  isa=0x01000002085fd7f1  pac_cf=1  w1=0x00000079538bea00
XCMVIEW n=3      ios=0x7b8d2f5ea0  isa=0xc0fbe3953177e17c  pac_cf=0  w1=0x00000000000001f1
```

同一个指针的 `isa` 与后续字段被 free-list 覆写，是典型的 **CFType 包装对象 use-after-free**。`IOSurfaceLookup(sid)` 每次返回不同的包装对象；`lookupIOSurfaceAtIndex:` 在 ARC 下的 +0 返回语义使外部多释放一次，导致 `XcmTexture->_iosurface` 悬垂（底层 IOSurface 仍存活，但包装对象已释放）。

修复：按 sid 永久缓存唯一的 `IOSurfaceLookup` 包装对象（`gLookupCache`），`lookupIOSurfaceAtIndex:` 返回经 `CFRetain` 的 +1 引用，drawable 的 `dealloc` 不再 `CFRelease`。修复后 `XCMVIEW n=1..6` 全部 `pac_cf=1`。

### 3.5 第五层：镜像窗口错位导致「按钮没出来」

r19 导出的本地 surface 原始像素已包含完整 FreeCAD 界面，证明渲染管线全通；但因为替换后的 surface 是 FreeCAD 本地对象、WindowServer 不可见，屏幕仍显示原生空白窗口。r20 起加入透明覆盖窗口把本地 surface 实时镜像到桌面。

r21 用户反馈「还有一些按钮没有出来」，AX 树枚举证实全部按钮实际存在。定量测量发现两处错位：

- 镜像窗口硬编码 `(66,34 1850×1030)`，而原生窗口 `contentLayoutScreen` 为 `(119,20 1800×968)`，X 方向偏约 53px；
- 本地 IOSurface 前 **112 行是未渲染黑带**，镜像一并绘制后工具栏整体下推 112px，与真实按钮位置错开，视觉上表现为按钮缺失。

r24 通过「自动对齐 `contentLayoutScreen` + 运行时检测首个非黑行作为源 Y 偏移（实测 112）」彻底消除错位，1:1 绘制。

---

## 4. 排查过程与关键实验

| 轮次 | 实验内容 | 关键发现 / 结果 |
|---|---|---|
| r1 | interpose `class_addMethod`，替换 `XcmBackendDevice newGLDrawable` | 消除 stub 崩溃；不进入 `setDrawableSurface:`，仍白屏 |
| r2 | 补齐 `MTLGLDrawable` 11 个 selector 与 `getSurfaceMode:` | 调用到 `setSwapRectX:` / `setSwapInterval:`，仍未绑定 surface |
| r3b/3c | 定位 `GLDLibrary +0x68ec8`，跟踪 `+0x28` | 确认 `gfxIODataBindSurface` 返回 `0xE00002BC` |
| r5–r7 | 替换 `gfxIODataBindSurface`，本地创建 global IOSurface | 到达 `setDrawableSurface:`，但 `GLDTextureRec::load` 崩溃 |
| r8–r13 | 发现 `oldSid` 缓存键；实现精确 sid 连续池 + 256B BPR 对齐 | 进入 `glClear_Exec`；r13 崩在 `CFRetain` PAC trap |
| r14 | 全局 interpose `CFRetain`/`CFRelease` | 立即 destabilize，废弃 |
| r15–r16 | 修改 `XnuCpuMetalPlugin.mm` 插入只读 PAC 诊断 | 抓到同一 `ios` 指针 `isa` 变化，确认为 UAF |
| r18 | `gLookupCache` 永久缓存包装对象 + `CFRetain` +1 返回 | FreeCAD 持续存活，5 次 `XCMVIEW` 全部 `pac_cf=1` |
| r19 | 导出本地 surface 原始像素 | 得到完整 FreeCAD Start Page 与工具栏证据图 |
| r20–r21 | 透明覆盖窗口实时镜像 | 桌面可见 FreeCAD；仍有 Y=112 黑带与窗口偏移 |
| r22 | 反汇编 `libGFXShared` 跳板 + AX 树枚举 | 证实 `+0x28` 为间接跳板、全部按钮在 AX 树中存在 |
| r23–r24 | 对齐 `contentLayoutScreen` + 自动探测源 Y=112 + 进程名守卫 | 黑带消失、按钮全部对齐、原生 `open -a FreeCAD` 成功 |

---

## 5. 最终修复方案

最终 PoC 为单个动态库 `gldrawable24.m`，通过 `DYLD_INSERT_LIBRARIES` 注入 FreeCAD 内部二进制（含 `getprogname() == "freecad"` 守卫，避免在启动器进程中误激活）。

### 5.1 Drawable 协议握手

- `class_addMethod` / 替换 `XcmBackendDevice -newGLDrawable`，返回实现完整 `MTLGLDrawable` 协议的 `XcmPoCGLDrawable24`；
- 补齐 `IOGPUMetalDevice -getSurfaceMode:width:height:forId:`，用 `IOSurfaceLookup` 返回真实宽高；
- 实现 `setSwapRectX:y:w:h:`、`setSwapInterval:limit:`、`setDrawableSurface:...`、`lookupIOSurfaceAtIndex:`、`clearDrawable`、`width/height/surfaceWidth/surfaceHeight/windowMode`。

### 5.2 精确 sid 池与 `gfxIODataBindSurface` 替换

- 遍历 `_dyld_image_count()` 找到 `AppleMetalOpenGLRenderer` 的 mach header，以 `hdr + 0x68ec8` 定位 `GLDLibrary` 全局，把 `+0x28` 替换为 `glfix_bindSurface`；
- 从 `gfxIODataBindSurface` 的参数 `a2 + 0x54` 解出 `winRec`，取 `winRec[6]`/`winRec[7]` 作为宽高（缺省回退到 `a1`），`*a2` 即 `targetSid`；
- 用保留的 1×1 微小 surface 把 IOSurface ID 计数器推进到 `targetSid - 1`，再连续分配 12 个 BGRA global IOSurface（BPR 256 字节对齐、显式 `kIOSurfaceAllocSize`），保证 `targetSid` 精确命中 GLR 缓存键。

### 5.3 包装对象生命周期修复

```objc
static IOSurfaceRef cachedLookup(uint32_t sid) {
    // 按 sid 永久缓存唯一的 IOSurfaceLookup 包装对象
    // gLookupCache[key] = CFBridgingRelease(CFRetain(s));
}
// lookupIOSurfaceAtIndex: 返回 CFRetain(_surface) 后的 +1 引用
// drawable dealloc 不再 CFRelease(_surface)
```

### 5.4 透明镜像与像素对齐

- 启动后 3 秒扫描 `[NSApp windows]`，按标题 `FreeCAD` 与宽度 > 800 找到主窗口，取 `convertRectToScreen:[w contentLayoutRect]`（实测 `{{119,20},{1800,968}}`）作为透明无边框覆盖窗口的 frame；
- `drawRect:` 中 `IOSurfaceLock(..., kIOSurfaceLockReadOnly, ...)` 读取本地 surface，首次调用时通过 `detectSourceY` 找出首个非黑行（实测 **112**），按 `src + (y + gSourceY) * bpr` 逐行拷贝并交换 R/B 通道，1:1 绘制，`setIgnoresMouseEvents:YES`；
- 10 Hz `NSTimer` 刷新。

### 5.5 自动注入（开机即用）

| 文件 | 作用 |
|---|---|
| `/Applications/FreeCAD.app/Contents/Frameworks/freecad-glr.dylib` | 编译后的最终 PoC |
| `/Applications/FreeCAD.app/Contents/MacOS/FreeCAD` | 146 字节 POSIX sh wrapper，导出 `DYLD_INSERT_LIBRARIES` 后 `exec` 原启动器 |
| `/Applications/FreeCAD.app/Contents/MacOS/FreeCAD.orig` | 原启动器备份 |
| app 签名 | `codesign -s - --force --preserve-metadata=entitlements /Applications/FreeCAD.app` |

wrapper 内容：

```sh
#!/bin/sh
export DYLD_INSERT_LIBRARIES="/Applications/FreeCAD.app/Contents/Frameworks/freecad-glr.dylib"
exec "$(dirname "$0")/FreeCAD.orig" "$@"
```

系统 `/Library/GPUBundles/XnuCpuMetal.bundle` 已恢复原版（原备份位于 `/var/root/metal-poc15`），最终 PoC **不依赖**任何系统插件改动。

---

## 6. 安装、验证与回退

### 安装（已在 guest 完成）

```bash
APP=/Applications/FreeCAD.app
sudo cp /tmp/glfix/gldrawable24.dylib "$APP/Contents/Frameworks/freecad-glr.dylib"
sudo cp -p "$APP/Contents/MacOS/FreeCAD" "$APP/Contents/MacOS/FreeCAD.orig"   # 仅首次
sudo bash -c 'cat > "$1" <<"W"
#!/bin/sh
export DYLD_INSERT_LIBRARIES="/Applications/FreeCAD.app/Contents/Frameworks/freecad-glr.dylib"
exec "$(dirname "$0")/FreeCAD.orig" "$@"
W
' _ "$APP/Contents/MacOS/FreeCAD"
sudo chmod 755 "$APP/Contents/MacOS/FreeCAD"
sudo codesign -s - --force --preserve-metadata=entitlements "$APP"
```

编译命令：

```bash
clang -fobjc-arc -framework Foundation -framework AppKit \
      -framework CoreGraphics -framework IOSurface \
      -o /tmp/glfix/gldrawable24.dylib -dynamiclib /tmp/glfix/gldrawable24.m
```

### 验证结果

1. **原生启动**：`pkill -f 'Resources/bin/freecad'; open -a /Applications/FreeCAD.app`，14 秒后进程存活且完整界面显示（`native24_os.png`）。
2. **日志确认**：
   ```text
   GLFIX24 NSWindow 'FreeCAD 1.1.4' frame={{119, 20}, {1800, 1000}} contentLayoutScreen={{119, 20}, {1800, 968}}
   GLFIX24 mirror window started frame={{119, 20}, {1800, 968}}
   GLFIX24 detected source Y offset = 112 (surface 3497x1080)
   ```
   `setDrawableSurface sid=354/355`、`lookupIOSurfaceAtIndex:0/1` 均正常，无 `CFRetain` 崩溃。
3. **交互验证**：通过 AX 查找并按下 Start Page 的 `Done` 按钮，正常切换到 New File / Examples 页面，缩略图与按钮完整可见（`after_axdone.png`）。

### 回退

```bash
sudo cp -f /Applications/FreeCAD.app/Contents/MacOS/FreeCAD.orig \
           /Applications/FreeCAD.app/Contents/MacOS/FreeCAD
sudo codesign -s - --force /Applications/FreeCAD.app
```

---

## 7. 证据与归档文件

全部位于 `osworld-xnulinux-eval/poc/freecad-glr/`：

| 文件 | 说明 |
|---|---|
| `gldrawable24.m` | 最终 PoC 完整源码（16 KB） |
| `gldrawable21.m` | 对齐前的对照版本 |
| `native24_os.png` | `open -a FreeCAD` 原生启动后的完整界面 |
| `after_axdone.png` | 通过 AX 按下 `Done` 后的界面，验证按钮交互 |
| `r24_os.png` | r24 直接运行截图 |
| `r24_err.log` | 最终运行日志（`GLFIX24 ... detected source Y offset = 112`） |
| `s19_true.png` | r19 从本地 IOSurface 导出的原始 FreeCAD 画面（未走镜像） |
| `r21_vnc.png` / `r21_err.log` | 对齐前对照证据 |

---

## 8. 已知限制与正式修法方向

当前方案是**「影子 surface + 透明镜像」的 PoC 绕过**，已满足在 xnuLinux 上正常显示与交互 FreeCAD 的需求，但并非最终架构修复：

1. **镜像开销**：每 100 ms 对 3497×1080 surface 做一次 CPU 逐像素拷贝与 R/B 交换；高帧率 3D 操作会有额外开销。
2. **事件路径**：镜像窗口 `setIgnoresMouseEvents:YES`，鼠标/键盘事件直接落在原生 FreeCAD 窗口上，因此交互可用；但窗口层级、全屏、多显示器等场景仍需逐一验证。
3. **根因仍在 WindowServer 一侧**：`gfxIODataBindSurface` 对 WindowServer 的 surface ID 返回 `0xE00002BC`，且 `GLDLibrary +0x28` 是间接跳板（全局函数指针表，空表返回 0）。正式修法应解决 WindowServer → 客户端的 IOSurface mach port / 权限握手，或补齐该全局跳板表，使 GLR 直接渲染到 WindowServer 的真实 surface，从而彻底去掉覆盖镜像窗口。
4. **正式实现建议**：把 drawable + 精确 sid 池 + 包装对象缓存逻辑合并进 `XnuCpuMetal` 插件或 xnuLinux GPU bridge，而不是依赖 `DYLD_INSERT_LIBRARIES` 与应用包 wrapper。

---

## 附：环境恢复记录

排查期间 Spark SSH 密码认证一度卡死，通过宿主机 VNC（`5901`）写入 ed25519 公钥恢复；guest OSWorld server 重新加载，并为 `/screenshot` 增加 `CGDisplayCreateImage` 回退（`/tmp/cgcap`，因 `screencapture -C` 在崩溃后一度报 `could not create image from display`）。当前 `/execute` 与 `/screenshot` 均为 HTTP 200。
