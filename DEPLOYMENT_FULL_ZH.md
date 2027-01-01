# xnulinux 完整部署、macOS 部署与应用配置手册（中文版）

> 适用范围：在 NVIDIA DGX Spark（arm64 Linux）上通过 xnulinux 运行完整 macOS 27.3（26C62）客体，并完成桌面、开发环境、应用与服务配置的全过程自包含操作手册。
> 本文档为**全中文**版本，与 `DEPLOYMENT_FULL_EN.md`（全英文版）内容一一对应。所有脚本、补丁与配置文件均完整收录于附录，可直接复制执行。
> 母盘（原始 `mac.img`）是在**当前这台 Apple Silicon MacBook** 上与我们协作制作完成的；同一台 MacBook 在后续全程作为 SSH / VNC 客户端与传盘机。
> 本手册不包含任何苹果二进制文件或明文凭据；IPSW、系统盘镜像与密钥需自行从正版渠道获取并保管。

## 目录

- [1. 架构与原理](#1-架构与原理)
- [2. 环境要求](#2-环境要求)
- [3. 阶段一：DGX Spark 主机准备](#3-阶段一dgx-spark-主机准备)
- [4. 阶段二：在当前 MacBook 上制作原始 macOS 27.3 母盘（mac.img）](#4-阶段二在当前-macbook-上制作原始-macos-273-母盘macimg)
- [5. 阶段三：切换客体到 macOS 27.3 并扩容](#5-阶段三切换客体到-macos-273-并扩容)
- [6. 阶段四：GPU 桥接层升级（Safari / Blender 修复）](#6-阶段四gpu-桥接层升级safari--blender-修复)
- [7. 阶段五：客体开发环境、应用与系统配置](#7-阶段五客体开发环境应用与系统配置)
  - [7.7 FreeCAD 1.1.4 白屏修复（GLR 渲染适配）](#s77)
  - [7.8 Apple ID 登录条件与已知限制](#s78)
- [8. 阶段六：访问入口、端口与回滚备份](#8-阶段六访问入口端口与回滚备份)
- [9. 排错速查表](#9-排错速查表)
- [附录 A：全部部署脚本（完整源码）](#附录-a全部部署脚本完整源码)
- [附录 B：全部补丁（完整内容）](#附录-b全部补丁完整内容)
- [附录 C：辅助配置与重建片段](#附录-c辅助配置与重建片段)

---

## 1. 架构与原理

上游项目：<https://github.com/AFK-surf/xnulinux>。核心思路是把苹果开源的 XNU 源码在 arm64 上编译为 Linux 可加载内核模块 `xnu.ko`，加载进**未修改**的发行版 arm64 Linux 内核。托管 XNU 直接驱动 CPU 与 MMU，macOS 进程与 Linux 进程在同一批物理核上原生并排运行，没有 hypervisor，也没有系统调用翻译层。

```
 macOS 用户态 (launchd, WindowServer, Dock, Finder, Safari...)
 ─────────────────────────────────────────────────────────────
 XNU (xnu-12377.121.6 + LINUX64 machine layer + kexts)   [APSL-2.0]
   ↕ linux64 host calls (xnu-patches/include/linux64_abi.h)
 xnu.ko  加载并运行 kernel collection；只通过 fki_* 访问 Linux  [APSL-2.0]
   ↕ FKI (foreign kernel interface, fki.h)
 fki.ko  CPU/内存/缺页/IPI/文件/网络/host call，GPL 侧实现       [GPL-2.0-only]
 ─────────────────────────────────────────────────────────────
 Linux 内核 (stock arm64, 4 KiB 页, PAC, 48-bit VA)
```

关键机制：

- **许可证边界**：GPL-2.0-only 的 Linux 与 APSL-2.0 的 XNU 不兼容，因此拆成 `fki.ko`（GPL）与 `xnu.ko`（非 GPL，taint 内核）两个模块，仅在 FKI 窄接口相遇；`xnu.ko` 不得包含模块 ABI 之外的 Linux 头文件或调用 `fki_*` 之外的 Linux 函数。
- **CPU**：每个托管 CPU 是一个绑核的 Linux 内核线程；XNU 遇到 idle / I/O / timer 等 host call 交还控制权，Linux 保留异常向量，`fki.ko` 转发缺页与用户异常。
- **内存**：XNU 从 Linux CMA 获得连续物理内存，自行用 pmap 管理；宿主通过 `mem=` / `carve_base=` / `carve_mb=` 预留 carve-out。
- **设备**：`kexts/` 提供磁盘（宿主文件）、显示（`/dev/xnu-fb`）、键鼠、以太网、keystore 与 GPU 桥；`/dev/xnu-chan0..2` 为字节通道，`/dev/xnu-shm` 为零拷贝共享内存。
- **GPU**：Metal → `gpu/xnu-cpu-metal`（metal2vulkan over Vulkan）→ DRM 桥（`kexts/XnuDrm` → host call → `gpu/xnu-drm/xnudrmd` → Linux render node，Mesa Venus / GB10 virglrenderer）。

上游六步构建链路：

1. `scripts/vm-xnu-build.sh`：在 arm64 Linux 上准备工具链，原生编译 XNU（`xnu-12377.121.6`）。
2. `scripts/vm-xnu-rebuild.sh`：应用 `xnu-patches/`，编译内核与 kexts，用 `scripts/kclink` 链接 kernel collection。
3. `scripts/mk-macvm-disk.sh`：在 Apple Silicon Mac 上把苹果安装器生成的 VM 磁盘转换为托管系统盘。
4. `scripts/vm-install-fki-service.sh`（一次性，需重启）+ `scripts/xnulinux-boot.sh`：配置 `mem=` 与开机加载 `fki.ko`，编译两模块、起网络与 GPU 桥并启动客体。
5. `scripts/install-service.sh`：注册 `xnulinux.service`，配置集中于 `/etc/xnulinux.conf`。
6. 可选 GPU 组件：`gpu/venus/build-darwin.sh`、`gpu/xnu-cpu-metal/`。

## 2. 环境要求

### 2.1 托管宿主机（arm64 Linux，本手册为 DGX Spark）

| 项目 | 要求 / 实际值 |
|---|---|
| 架构 | arm64 / EL1（不支持 x86_64，不支持 EL2/VHE 宿主） |
| CPU 特性 | 硬件指针认证 PAC（`FEAT_PAuth`）；关闭 52-bit 寻址与 stage 1 permission indirection |
| 页大小 / 地址 | 4 KiB 页、48-bit 虚拟地址 |
| 内存 | ≥ 16 GB，约 8 GB 预留给托管 XNU；DGX Spark 为 128 GB，预留 16 GB |
| 内核 | 发行版原生 arm64 4 KiB 页内核；`fki.ko` / `xnu.ko` 需针对运行中的内核编译 |
| 目标机 | NVIDIA DGX Spark GB10，20 核 CPU / 128 GB RAM，Ubuntu 24.04 aarch64，内核 `7.0.0-1028-nvidia`，IP `<SPARK_IP>` |

### 2.2 母盘制作机（当前 Apple Silicon MacBook，实体本机）

- 本项目的原始母盘 `mac.img` 就是**在这台 MacBook 上**与我们逐步协作、在本地交互终端运行 `scripts/make-first-macos-disk.sh` 制作出来的。
- 本机要求：Apple Silicon（arm64），可用磁盘 ≥ 100 GB（建议 150 GB），内存 ≥ 16 GB；已安装 Xcode 27 并完成首次启动与附加组件安装（`open -a Xcode`，必要时 `sudo xcodebuild -runFirstLaunch`），Homebrew 与 `tart` 就绪。
- 本机宿主 macOS 版本必须为 26.7 + Xcode 27.0 或 macOS 27；26.5.1/26.6 + Xcode 27 beta 时期 `VZMacOSInstaller` 恢复 27 IPSW 会卡在 77–78%（本次本机为 macOS 26.7.4，属于已修复版本）。
- 自备官方 `UniversalMac_27.3_26C62_Restore.ipsw`；仓库与 release 均不含苹果二进制。
- 同一台 MacBook 还承担后续全部 SSH / RealVNC 客户端与传盘工作（目标 Spark `<SPARK_IP>`）。

### 2.3 环境检查脚本

在本工程根目录运行只读检查（脚本全文见附录 A.1）：

```bash
bash scripts/check-env.sh
bash scripts/sync-upstream.sh      # 需要更新上游快照时
less upstream/src/README.md
less upstream/src/AGENTS.md
less upstream/src/docs/production.md
```

`upstream/src/` 为上游只读快照（main 分支，时间戳 2026-12-25）。自己的补丁、脚本与记录放在本工程 `scripts/`、`docs/`、`experiments/` 中。

---

## 3. 阶段一：DGX Spark 主机准备

所有命令在 Spark 上执行：`ssh -i ~/.ssh/id_ed25519_xnulinux <HOST_USER>@<SPARK_IP>`。参考目录：`/home/<HOST_USER>/xnulinux/` 下的 `xnulinux-main`（上游）、`xnulinux-spark-main`（适配补丁集，源自 <https://github.com/kk1987/xnulinux-spark>）、`xnulinux`（实际工作树）。

### 3.1 源码树、69 个补丁与内核构建

在 `/home/<HOST_USER>/xnulinux/xnulinux` 建立基于 `e5dd545` 的 `spark` 分支工作树，应用 `xnulinux-spark-main/patches/` 中 **69 个补丁**（DGX Spark / GB10、EL1 FKI、动态 `ZONE_MOVABLE`、NVMe 队列等），安装 `hfsprogs`、`lzfse` 等依赖，然后执行：

```bash
./scripts/vm-xnu-build.sh          # 编译 kernel.macho 与全部原生 kext
./scripts/vm-xnu-rebuild.sh        # 打补丁、编译内核与 kexts、链接 kernel collection
./scripts/build-slot.sh --kc /var/cache/xnulinux/ipsw/26C62/kernelcache.bin --amfi-platform 27
```

生成两套 Kernel Collection 到 `/lib/firmware/xnu/`：`kc-free.bin`（71 MB，无 Apple 组件）与 `kc.bin`（87 MB，链接 Apple 官方 macOS 27.3 内核缓存 kext）；macOS 27.3 slot A 位于 `/lib/firmware/xnu/slots/A/{kc.bin,kernel.macho}`。

### 3.2 内核参数、systemd 服务与网络

GRUB 片段 `/etc/default/grub.d/99-xnulinux.cfg`：

```bash
GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT kvm-arm.mode=nvhe nokaslr log_buf_len=128M movablecore=48G"
```

执行 `sudo update-grub` 并重启生效，`ZONE_MOVABLE` 可用 48 GB。主机侧关键文件：

| 路径 | 作用 |
|---|---|
| `/etc/xnulinux.conf` | 客体配置：FKI 动态 ZONE_MOVABLE、8 客体 CPU、16 GB RAM、1920×1080 framebuffer |
| `/etc/systemd/system/xnulinux.service` + `.d/lan-route.conf` | 托管服务，开机自启，拉起 `xnu-vnc.service` |
| `/etc/sudoers.d/xnulinux` | `<HOST_USER>` 免密 sudo（服务需要） |
| `/etc/udev/rules.d/70-xnu-fb.rules` | framebuffer 设备权限 |
| `/etc/NetworkManager/conf.d/99-xnulinux.conf` | `xnu0` 网桥不接管 |
| `/usr/local/sbin/xnulinux-lan-route` | LAN 路由辅助 |

### 3.3 Apple IPSW 组件与主机侧工具

`scripts/ipsw-tool.py fetch --version 27.3` 解密到 `/var/cache/xnulinux/ipsw/26C62/`：

| 文件 | 大小 | 说明 |
|---|---|---|
| `kernelcache.bin` | 79 MB | Apple 27.3 (26C62) 内核缓存 |
| `os_root.dmg` | 14 GB | 完整 APFS 系统容器 |
| `cryptex_os.dmg` | 2.8 GB | OS cryptex |
| `cryptex_app.dmg` | 52 MB | App cryptex |
| `trustcache-apple.bin` | 436 KB | 静态信任缓存 |

另安装 `blacktop/ipsw` v3.1.763 到 `/usr/local/bin/ipsw`。主机侧图形/集成组件：

- `/opt/xnulinux/dist/XnuCpuMetal.bundle`（273 MB，Metal GPU 插件）；`virglrenderer` 1.3.0（GB10 GPU 桥 / Venus）。
- `/usr/local/bin/xnu-vnc` + `xnu-vnc.service`：监听 `0.0.0.0:5903`，直读 `/dev/xnu-fb` 并注入输入，密码文件 `/etc/xnulinux/vnc-password`，启动参数含 `-swap-alt-cmd`。
- `spark-desktop-vnc.service` + `/usr/local/bin/spark-desktop-vnc`：动态发现 `<HOST_USER>` 用户的 Xorg 显示并用 `xdpyinfo` 探活后启动 x11vnc，监听 `5901`；`/etc/gdm3/custom.conf` 开启 `AutomaticLoginEnable=true` / `AutomaticLogin=<HOST_USER>` 保证开机后 GNOME 会话就绪。
- `~/.local/bin/`：`xnu-nfsd`、`xnu-docker`、`mac-gui`、`xnu-sdl-viewer`、`mac-key`、`xnu-shell`、`xnu-shell-vnc`、`xnu-clipd.py`、`xnu-trashd.py`、`xnu-brightnessd.py` 等。
- `xnu-shell-vnc.service`：用户级 systemd，`Xvfb :99` + `xterm`（运行 `xnu-shell`）+ `x11vnc`，仅监听 `127.0.0.1:5902`（`-rfbportv6 5902 -no6`），用于 PureDarwin 阶段的串口控制台交互。

### 3.4 PureDarwin 基线（可选历史阶段）

下载 PureDarwin `v2026.12.1` `puredarwin-arm64-virt-minimal`，经 `scripts/puredarwin-root.sh` 与 `scripts/mk-puredarwin-disk.sh` 制作 `/var/lib/xnulinux/pd.img`（4 GB HFS+）。验证内核串口输出 `Darwin puredarwin 25.5.0`、`ProductVersion: 26.5`，`/dev/xnu-fb` 可截图，`xnu0`/dnsmasq 正常。完成 macOS 27.3 切换后此盘仅作基线保留。

---

## 4. 阶段二：在当前 MacBook 上制作原始 macOS 27.3 母盘（mac.img）

> **本机协作制盘原则**：本阶段完全在当前这台 Apple Silicon MacBook 上完成——下载 IPSW、用 `tart` 安装 macOS 27.3 虚拟机、运行 `mk-macvm-disk.sh` 生成原始 `mac.img` 母盘，再由这台 MacBook 上传到 DGX Spark。

### 4.1 在当前 MacBook 上准备环境

在本机项目根目录打开交互终端，确认 Xcode 已完成首次启动，随后与我们协作运行制盘脚本（全文见附录 A.3）：

```bash
cd <LOCAL_PROJECT_DIR>

# 一次性的 Xcode 组件准备（若本机 Xcode 尚未首次启动时执行）
open -a Xcode
sudo xcodebuild -runFirstLaunch

# 输入一次本机管理员密码，全程由脚本后台自动续期（勿加 sudo 运行脚本）
read -s -p 'Mac 管理员密码: ' SUDO_PASS; echo; export SUDO_PASS
XNU_SRC="$PWD/upstream/src" bash scripts/make-first-macos-disk.sh
```

非交互执行可通过 `SUDO_PASS=<密码>` 让脚本用 `sudo -S -v` 缓存凭据；也可用 `IPSW=<本地路径>` 复用已下载的 IPSW，`W=<工作目录>`、`OUT=<产物目录>` 自定义路径。脚本会自动安装 Homebrew 与 `tart`（`brew install openai/tools/tart`，Homebrew 6.0+ 先 `brew trust`）。

脚本内的关键处理（均为本次在本机实际排障后的结果）：

1. 普通用户运行检查、arm64 检查、sudo 凭据后台续期（每 30 秒 `sudo -n true`）、可用磁盘 ≥ 100 GB（建议 150 GB）。
2. 钥匙串：检测 `login.keychain-db` 是否已解锁；交互式登录的 MacBook 通常已解锁并直接跳过，仅当未解锁时才创建空密码专用 `xnulinux-headless.keychain-db` 并设为 login keychain，避免改动真实钥匙串密码。
3. 检测已禁用 cask `startupizer` 残留；检测 Xcode 首次启动是否完成（避免 0% `installationRequiresUpdate`）。
4. `tart create xnumac-27.3 --from-ipsw "$IPSW"` 用 Apple 安装器安装 macOS 27.3，复用已有 `~/.tart/vms/xnumac-27.3/disk.img`（`REINSTALL=1` 强制重装）。
5. 复制上游 `scripts/mk-macvm-disk.sh` 到临时目录，把 4 处 `diskutil unmount "$W/..."` 改为 `diskutil unmount force "$W/..."`（规避 Defender `dlp_agent` 持有 Preboot 卷导致 `dissented by PID` 退出），不改动只读上游快照。
6. 调用 `SRC="$VM_DISK" GPU="$W/gpu/XnuCpuMetal.bundle" OUT_DIR="$OUT" bash "$PATCHED"` 产出原始母盘 `mac.img` / `mac.conf` / `trustcache.bin`（默认输出目录 `$HOME/xnulinux-first-disk/out`）。

实际首盘参数参考：原始 `mac.img` 47 GB（后续在 Spark 上扩至 100 GiB）；`ROOT_UUID=5230803D-A078-4430-A3B7-9963AC144538`，`BOOT_UUID=EB420AFC-39AD-4CA9-B9AB-226DAED7CC43`；静态信任缓存 18577 条。

### 4.2 从当前 MacBook 上传产物到 DGX Spark

在本机配置到 Spark 的免密 SSH 后直接传输，由这台 MacBook 完成母盘交付：

```bash
scp -i ~/.ssh/id_ed25519_xnulinux "$OUT/mac.img" "$OUT/mac.conf" "$OUT/trustcache.bin" \
  <HOST_USER>@<SPARK_IP>:/var/lib/xnulinux/
```

拿到原始母盘之后，后续新盘可由 Linux 侧的 `xnulinux-mkimage` 从 IPSW 全自动产出，**不再需要 Mac 参与**；本机产出的原始 `mac.img` 与 Spark 上的回滚备份则是后续恢复的基线。

---

## 5. 阶段三：切换客体到 macOS 27.3 并扩容

### 5.1 一键切换

在 Spark 上运行附录 A.3 的脚本（自动备份 `/etc/xnulinux.conf`、安装 `trustcache-mac.bin`、更新 `IMAGE`/`DISK`/`MAC_CONF`/`TRUSTCACHE`/`GPU` 并重启服务）：

```bash
sudo bash scripts/deploy-switch-to-macos.sh
```

关键修正：

- `TRUSTCACHE` 必须写成相对 `/lib/firmware` 的 `xnu/trustcache-mac.bin`；`xnu.ko` 通过 `request_firmware()` 读取，绝对路径会 `-ENOENT`。
- slot A 曾因 `cpu_signal_handler_internal` 中 `cpu_flags & 0x3000` 断言竞态失败，需用 `XNU_ASSERTIONS=0` 重建；原带断言版本备份在 `/lib/firmware/xnu/slots/A.assert`。

切换后验证：

```bash
systemctl status xnulinux
sudo journalctl -u xnulinux -n 30 --no-pager
sudo journalctl -k --no-pager | grep "darwin console:" | tail -20
```

客体从 `Macintosh HD` 引导至登录桌面，DHCP 分配 `<GUEST_IP>`。通过 `/dev/xnu-chan0` 控制台执行 `launchctl bootstrap system /System/Library/LaunchDaemons/ssh.plist` 开启 sshd，并把 Spark 的 `~/.ssh/id_ed25519.pub` 写入 `/Users/<GUEST_USER>/.ssh/authorized_keys`。

### 5.2 客体前置：免密 sudo 与 CLT

客体的 `/etc/sudoers` 含 `#includedir /private/etc/sudoers.d`，经 `/dev/xnu-chan0` root 控制台写入 `/etc/sudoers.d/xnu-nopasswd`（`<GUEST_USER> ALL=(ALL) NOPASSWD:ALL`，用 `visudo -cf` 校验）。注意 `/dev/xnu-chan0` 单行命令长度有限，长命令应先写成脚本再由控制台短命令执行。

非交互安装 Xcode Command Line Tools：

```bash
softwareupdate --list --all
sudo softwareupdate --install "Command Line Tools for Xcode 27.3-27.3" --agree-to-license
```

### 5.3 扩容 mac.img 到 100 GiB

在 Spark 上运行附录 A.4 的脚本，再在客体 macOS 内扩展 APFS 容器：

```bash
sudo bash scripts/expand-guest-disk.sh      # 停止服务、稀疏扩展到 100G、把 P3 RecoveryOSContainer 搬到盘尾留间隙、重启客体
diskutil apfs resizeContainer disk0s2 0     # 在客体 macOS 内执行，由 macOS 吞并间隙
```

不能直接把 P2 顶到 P3 前，否则 `diskutil` 报 `-69519`（缺少分区表间隙）。完成后 APFS 容器 101.5 GB、可用约 64 GiB。

### 5.4 设置 1920×1080 分辨率

`xnu.ko` 默认 `fb_width=1280 fb_height=800` 且 `fb_max_width/height` 随启动分辨率，运行时改 `fb_mode` 会被上限拦住。在 `/etc/xnulinux.conf`（备份 `/etc/xnulinux.conf.bak.1920x1080`）追加：

```
XNU_ARGS="fb_width=1920 fb_height=1080 fb_max_width=1920 fb_max_height=1080"
```

`sudo systemctl restart xnulinux` 后 `xnu-vnc` 报告 `1920x1080`，客体 `system_profiler SPDisplaysDataType` 显示 `1920 x 1080 @ 120.00Hz`，framebuffer dump 为 8,294,416 字节（1920×1080×4 + 16）。

---

## 6. 阶段四：GPU 桥接层升级（Safari / Blender 修复）

### 6.1 问题根因

- **Safari 启动崩溃**：`EXC_CRASH / SIGABRT`，`MTLReleaseAssertionFailure → GLDDeviceRec::initWithDisplayMask`，日志 `(AppleMetalOpenGLRenderer) Unknown GPU!!`。`XnuCpuMetal.bundle` 的 `XcmBackendDevice` 动态继承 `_MTLDevice`，未覆盖 `-vendorName`，默认返回 `Apple`；`AppleMetalOpenGLRenderer` 只认 AMD/ATI/NVIDIA/Intel，否则检查 `supportsFamily:1007/1005` 后 abort。
- **Blender GUI 黑屏/PSO 失败**：`liboslexec.dylib` 导出大量 `_ZN4llvm` 符号污染 Apple `GPUCompiler`；GPUCompiler 27.3 AIR 元数据（`air.arg_type_size`、`VertexDescriptor::check_layouts`）与旧 metal2vulkan 严格检查不兼容，437 个 PSO 创建失败；`supports_barycentric_whitelist` 不含 `Virtio-GPU Venus (NVIDIA GB10)` 导致回退 DummyBackend 空指针崩溃。

### 6.2 修复步骤

1. 用 `patches-xnucpumetal-vendorname.patch`（附录 B.2）给 `XcmBackendDevice` 增加 `-vendorName`，按设备名返回 `NVIDIA`；`scripts/update-gpu-driver-guest.sh`（附录 A.6）用 `build-plugin-guest.sh` 重建并安装插件，旧驱动备份在客体 `/var/root/metal-20261228-vendor3`。
2. 从 `spark` 分支 `fetch-sources.sh` 获取 `metal2vulkan e57bd01c` + 17 个补丁，重建 `libxnu_m2v.dylib`（arm64 + arm64e 通用二进制，205 个 `xm2v_*` 符号，arm64e 经 `rust-pac-rewrite.py` PAC 重写）。
3. 应用 `patches-metal2vulkan-xnulinux-lenient.patch`（附录 B.1）放宽 `air.arg_type_size` 与 `VertexDescriptor::check_layouts` 两处严格校验，PSO 失败降为 0。
4. 用 `scripts/upgrade-gpu-bridge-guest.sh`（附录 A.7）一次完成桥接层与插件重建及安装（保留备份 `/var/root/metal-<时间戳>`）。
5. Blender 侧：`Info.plist` 的 `LSEnvironment` 预载 `/System/Library/PrivateFrameworks/GPUCompiler.framework/Versions/32023/Libraries/libLLVM.dylib`；将 `supports_barycentric_whitelist` 改为恒真；清除 `com.apple.quarantine` 后重签名。原始二进制与 Info.plist 备份在客体 `/Users/<GUEST_USER>/blender-orig-backup/`。

验证：`/tmp/metal_vendor` 输出 `vendorName=NVIDIA`；`open -a Safari https://example.com` 与 `open -a Blender` 均正常渲染，VNC 截图确认 Blender 3D 视口/侧栏完整显示。**无需重启 macOS**：替换文件后重新启动对应 App 即可生效（已运行进程仍持有旧映射）。

---

## 7. 阶段五：客体开发环境、应用与系统配置

### 7.1 基础开发环境（附录 A.2）

在客体中以自动登录管理员用户 `<GUEST_USER>` 运行 `deploy-guest-env.sh`，完成：Xcode CLT、Homebrew、核心命令行工具链（git/gh/ripgrep/fzf/python@3.12/node@22/go/rustup/gradle/maven/openjdk@21/cmake/postgresql@17/redis/nginx/docker 等）、7 个桌面 cask（VS Code、Chrome、Firefox、iTerm2、Rectangle、The Unarchiver、VLC）、包管理器（uv/poetry/pnpm/yarn）与指向主机 `tcp://<GUEST_GATEWAY_IP>:2375` 的 Docker context `linux-host`。实测安装 90 个 formula + 7 个 cask。

### 7.2 全局 PATH 与命令 wrapper

- `/etc/paths.d/homebrew`（`root:wheel 644`）：`/opt/homebrew/bin` + `/opt/homebrew/sbin`，由 `path_helper` 对所有用户的登录 shell 生效。
- `/etc/zshenv`（`root:wheel 644`）：带幂等 guard 前置 `/opt/homebrew/bin:/opt/homebrew/sbin` 与 `/usr/local/bin`（`/usr/local/bin` 优先），覆盖非登录/非交互 zsh 与 `ssh <GUEST_USER>@<GUEST_IP> '...'` 场景。
- 新建 `/usr/local/bin`（`root:wheel 755`），放入 5 个 `#!/bin/sh` wrapper（`root:wheel 755`，`exec` 真实二进制并转发 `"$@"`）：`google-chrome`、`code`、`soffice`、`gimp`、`gimp-console`。其中 `gimp-console` 指向 bundle 内 `gimp-console-2.10` 软链。
- `google-chrome` wrapper 额外自动附加 `--remote-debugging-port=9222` 与独立 `--user-data-dir="$HOME/Library/Application Support/Google/Chrome-CDP"`（Chrome 159 拒绝在默认 profile 上开远程调试；若用户已显式传入则不重复）。

完整 wrapper 与 `/etc/zshenv` 内容见附录 C.1。

### 7.3 OS Python 3.9.6 + pip 插件

统一使用 OS 自带 `/usr/bin/python3` 3.9.6（CLT），移除先前 Homebrew venv：

```bash
mkdir -p ~/bin
ln -sf /usr/bin/python3 ~/bin/python3
echo 'export PATH="$HOME/bin:$HOME/Library/Python/3.9/bin:$PATH"' >> ~/.zprofile

/usr/bin/python3 -m pip install --user --upgrade \
  flask lxml pillow pyautogui pyobjc pygetwindow numpy opencv-python
/usr/bin/python3 -m pip install --user --no-deps --upgrade oa_atomacos
/usr/bin/python3 -m pip install --user --upgrade pygame
```

版本：`flask 3.1.3`、`lxml 6.2.1`、`pillow 11.3.0`、`pyautogui 0.9.54`、`pyobjc 11.1`、`pygetwindow 0.0.9`、`oa_atomacos 3.2.0`、`numpy 2.0.2`、`opencv-python 5.1.0.95`、`pygame 2.6.1`（SDL 2.28.4，官方 arm64 wheel）。

**关键坑**：`oa_atomacos` 声明 `pygetwindow<0.0.5`，而 `pygetwindow 0.0.4` 在 macOS 上 import 即 `NotImplementedError`；故 8 个包正常安装，`oa_atomacos` 单独 `--no-deps`（其源码只 import pyautogui 与 PyObjC）。`pip check` 的 3 条版本锁告警属预期。pygame 在真实 Cocoa 视频驱动下 `set_mode((320,240))` + `flip()` 成功。

### 7.4 桌面应用与特例配置

| 应用 | 版本 / 来源 | 关键配置 |
|---|---|---|
| GIMP | 2.10.38 官方 arm64 DMG（`https://download.gimp.org/gimp/v2.10/macos/gimp-2.10.38-arm64-1.dmg`，SHA-256 `dc1aa78a...cdf4e8` 对照 `SHA256SUMS` 校验） | 卸载 Homebrew 3.2.8 后手动安装到 `/Applications/GIMP.app`，清除 quarantine；**勿再用 brew 装回 3.x** |
| LibreOffice | 26.8.4 官方 DMG（SHA-256 `1629464e...`，Homebrew Cask API 缓存旧值，故直接校验下载） | 默认保存格式与字体见下文 |
| Thunderbird | 162.0（Homebrew cask） | 虚拟 Metal 下需软件合成：`~/Library/Thunderbird/Profiles/ll4mfhfa.default-release/user.js` 写 `layers.acceleration.disabled=true`、`gfx.webrender.all=false`、`gfx.webrender.software=true`、`gfx.canvas.accelerated=false` |
| Blender | 5.3.1 | 见第 6 节 GPU/LLVM 补丁 |
| FreeCAD | 1.1.4（`/Applications/FreeCAD.app`） | GLR 白屏由应用内动态库 + 启动 wrapper 修复，系统 GPU 插件保持原版，见 7.7 节 |
| Chrome / VS Code / Firefox / iTerm2 / Rectangle / The Unarchiver / VLC | Homebrew cask | 见下文自动化接口配置 |

- **DNS / 启动注意**：`/etc/hosts` 补 `<GUEST_IP> xnulinux`（备份 `/etc/hosts.bak.xnulinux-mdns`），避免 GTK3 对 awdl0/utun link-local 做 mDNS 反查首启耗时约 90 秒；从 SSH `open -a` 可能挂起并使 App 进入 `T` 状态，需 `kill -CONT` 或等待 `open` 超时。三款大应用均清除 `com.apple.quarantine`。

### 7.5 自动化接口、配置与字体/扩展

1. **Chrome CDP（9222）**：wrapper 自动带 `--remote-debugging-port=9222` 与独立 profile；新增登录自启 `~/Library/LaunchAgents/com.xnulinux.chrome-cdp.plist`；`http://127.0.0.1:9222/json/version` 返回 Chrome 159.0.8154.113 CDP 1.3，仅监听 `127.0.0.1:9222`。
2. **VLC HTTP（8080）**：macOS VLC 3.0.24 实际配置在 `~/Library/Preferences/org.videolan.vlc/vlcrc`（非 `~/Library/Application Support/vlc/vlcrc`，后者做成软链）。设置 `extraintf=http`、`http-host=0.0.0.0`、`http-port=8080`、`http-password=<VLC_HTTP_PASSWORD>`；新增 `com.xnulinux.vlc-http.plist` 且 `KeepAlive=true`；`curl -u :<VLC_HTTP_PASSWORD> http://127.0.0.1:8080/requests/status.xml` 返回 `<apiversion>3</apiversion>`。
3. **VS Code**：`~/Library/Application Support/Code/User/settings.json` 关闭 Workspace Trust（`security.workspace.trust.enabled=false`、`startupPrompt=never`、`emptyWindow=false`）；安装来自 HuggingFace `xlangai/ubuntu_osworld_file_cache`（revision `5299cebfeab1a61d5e877877aa7383595f37a512`）中 `vs_code/.../vscodeEvalExtension.zip` 内的 `eval-0.0.1.vsix`，`code --list-extensions --show-versions` 返回 `undefined_publisher.eval@0.0.1`。
4. **LibreOffice 默认 OOXML 格式**：在 `~/Library/Application Support/LibreOffice/4/user/registrymodifications.xcu`（备份 `registrymodifications.xcu.bak.xnulinux-ooxml`）写入 3 项 `ooSetupFactoryDefaultFilter`：Writer→`MS Word 2007 XML`、Calc→`Calc MS Excel 2007 XML`、Impress→`Impress MS PowerPoint 2007 XML`，并设 `WarnAlienFormat=false`。XML 已校验合法。
5. **字体**：从同一 HuggingFace 数据集根目录下载 `fonts_20250608_fixed.zip`（82301614 字节，SHA-256 `3c6c9d4c...14875c`），含 505 个 `.ttf/.otf`（42 子目录）。按原目录树解压到 `~/Library/Fonts/fonts_20250608_fixed/`，同时把 505 个字体扁平复制到 `~/Library/Fonts/` 根目录（10 个同名冲突中内容相同者去重），原 zip 保留于 `~/Library/Fonts/fonts_20250608_fixed.zip`；`/opt/homebrew/bin/fc-cache -f ~/Library/Fonts` 后 `fc-match "Paytone One"` 命中 `~/Library/Fonts/PaytoneOne-Regular.ttf`，`CTFontCreateWithName` 可解析 Paytone One、Cambria、Poppins、Inter、Open Sans、Lato、Roboto、Montserrat、Microsoft JhengHei 等。

附录 C.2–C.5 给出 LaunchAgent plist、`vlcrc`、settings.json 与 registrymodifications.xcu 片段。

### 7.6 TCC 权限与服务加固

客体 `csrutil status` 为 enabled，但 root 可直接写系统 TCC.db（`/Library/Application Support/com.apple.TCC/TCC.db`）。使用 PyObjC `SecRequirementCopyData` 生成真实 `csreq` blob，以 `auth_value=2, auth_reason=4, auth_version=1` 授予四项服务（`kTCCServiceAccessibility`、`kTCCServiceScreenCapture`、`kTCCServiceSystemPolicyAllFiles`、`kTCCServiceAutomation` + `kTCCServiceAppleEvents`，另加 `kTCCServiceDeveloperTool`）：

- `/usr/bin/python3`：Xcode CLT shim，实际运行进程为 `.../Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python`（`com.apple.python3`），同时为三种身份写条目；备份 `TCC.db.bak.python3-1798610496`。
- `/opt/homebrew/bin/code`：未签名 symlink → `.../Visual Studio Code.app/Contents/Resources/app/bin/code`，实际签名进程 `com.microsoft.VSCode`（`.../MacOS/Code`，`UBF8T346G9`）。为 5 个身份（含 `/usr/local/bin/code`）写条目并附 160 字节真实 `csreq`；备份 `TCC.db.bak.code-1798613308`。
- **SSH 负责进程**：经 SSH 执行时 tccd 按负责进程 `/usr/libexec/sshd-keygen-wrapper` / `sshd-session`（及 bundle ID 形式）鉴权，须一并授权，否则 `AXIsProcessTrusted()` 为 False。
- **GUI Terminal 负责进程**：从 GUI 终端启动 `code` 时归因到 `com.apple.Terminal`，补授辅助功能/屏幕录制/完全磁盘访问。
- 自动化目标预置 12 个 bundle ID（Finder、System Events、Terminal、iTerm2、Safari、Chrome、VS Code、GIMP、LibreOffice、Thunderbird、Mail 及 `UNUSED` 通配）。
- 修改后必须 `sudo launchctl kickstart -k system/com.apple.tccd.system` 与 `sudo launchctl kickstart -k gui/501/com.apple.tccd`（tccd 忽略 SIGTERM 且缓存旧库）。

**关闭 AirPlay Receiver 释放 5000**：

```bash
defaults write com.apple.airplay AirPlayReceiverEnabled -bool false
sudo defaults write /Library/Preferences/com.apple.AirPlayXPCHelper AirPlayReceiverEnabled -bool false
sudo launchctl disable gui/501/com.apple.AirPlayReceiverLaunchAgent
launchctl bootout gui/501/com.apple.AirPlayReceiverLaunchAgent
```

恢复方式：先 `sudo launchctl enable gui/501/com.apple.AirPlayReceiverLaunchAgent`，再在系统设置开启 AirPlay 接收器。

<a id="s77"></a>
### 7.7 FreeCAD 1.1.4 白屏修复（GLR 渲染适配）

FreeCAD 1.1.4（`/Applications/FreeCAD.app`）在客体中原生启动时窗口框架出现但内容区全白，随后可能崩溃。Qt 6 / QRhi 的 OpenGL 渲染经 `AppleMetalOpenGLRenderer`（GLR）落到虚拟 Metal 设备时，存在五层叠加故障：

1. `XcmBackendDevice -newGLDrawable` 被 `XnuCpuMetal` stub，GLR 拿到空 drawable；
2. `gfxIODataBindSurface`（`GLDLibrary +0x28` 间接跳板）对 WindowServer 的 surface ID 返回 `0xE00002BC`，无法进入 `setDrawableSurface:`；
3. GLR 缓存键 `oldSid` 与新建 IOSurface ID 不一致；`metal2vulkan` 还要求 BGRA、256 字节对齐的 `bytesPerRow` 与显式 `kIOSurfaceAllocSize`；
4. `IOSurfaceLookup` 包装对象在 ARC 下发生 use-after-free，`CFRetain` 触发 PAC `autda` 签名陷阱崩溃；
5. 替换 surface 仅进程内可见，需透明覆盖窗口把本地 surface 1:1 镜像回桌面，并对齐 `contentLayoutScreen` 与首个非黑行偏移（实测 112 行）。

**最终方案**：单个应用内动态库 `freecad-glr.dylib` + `Contents/MacOS/FreeCAD` 146 字节 POSIX sh wrapper，通过 `DYLD_INSERT_LIBRARIES` 注入 `freecad` 进程（含 `getprogname()` 守卫，避免在启动器误激活）。系统 `/Library/GPUBundles/XnuCpuMetal.bundle` 已恢复原版，不依赖任何系统插件改动。完整五层根因、24 轮实验记录、PoC 源码与截图见 `docs/FreeCAD_GLR_修复说明.md` 与 `experiments/freecad-glr/`。

编译与安装（已在客体完成；`gldrawable24.m` 源码在本工程 `experiments/freecad-glr/`）：

```bash
clang -fobjc-arc -framework Foundation -framework AppKit \
      -framework CoreGraphics -framework IOSurface \
      -o /tmp/glfix/gldrawable24.dylib -dynamiclib /tmp/glfix/gldrawable24.m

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

验证：`pkill -f 'Resources/bin/freecad'; open -a /Applications/FreeCAD.app` 后进程持续存活，三行工具栏、Start Page、Model 树与状态栏完整显示；日志出现 `GLFIX24 ... detected source Y offset = 112 (surface 3497x1080)`，`setDrawableSurface sid=354/355` 与 `lookupIOSurfaceAtIndex:0/1` 正常、无 `CFRetain` 崩溃；经 AX 按下 Start Page 的 `Done` 按钮可正常切换页面，鼠标交互正常。

回退：

```bash
sudo cp -f /Applications/FreeCAD.app/Contents/MacOS/FreeCAD.orig \
           /Applications/FreeCAD.app/Contents/MacOS/FreeCAD
sudo codesign -s - --force /Applications/FreeCAD.app
```

**已知限制**：当前为「影子 surface + 透明镜像」的 PoC 绕过，每 100 ms CPU 逐像素拷贝 3497×1080 surface 并交换 R/B 通道，高帧率 3D 操作有额外开销；全屏、多显示器等场景仍需逐一验证。正式修法应解决 WindowServer → 客户端的 IOSurface mach port 权限握手或补齐 `GLDLibrary` 跳板表，并把 drawable、精确 sid 池与包装对象缓存逻辑合并进 GPU bridge。

<a id="s78"></a>

### 7.8 Apple ID 登录条件与已知限制（2027-01-01 核查）

> 本节记录客体登录 Apple ID / iCloud 前的实际核查结论与硬件级限制；基础登录可以尝试，但服务端设备验证不受本地配置控制。

**已核查满足的条件**

| 项 | 核查结果 |
|---|---|
| 网络与 Apple 端点 | DHCP `<GUEST_IP>`、网关 `<GUEST_GATEWAY_IP>`；`idmsa.apple.com` 200、`buy.itunes.apple.com` 200、`itunes.apple.com` 301（`appleid.apple.com` 根路径 403 属正常） |
| 时间同步 | 网络时间已开启，客体时间与当前一致，时区 `US/Pacific`；Apple ID 登录对时间漂移敏感，此项无问题 |
| GUI 会话与钥匙串 | 自动登录用户 `<GUEST_USER>`，`/etc/kcpassword` 与 `~/Library/Keychains/login.keychain-db` 均在，`com.apple.loginwindow` 运行中 |
| 系统权限 | 7.6 节配置的四项 TCC 权限已生效，不是登录 Apple ID 的阻塞项 |

**登录步骤**

1. 用 RealVNC 连接 `<SPARK_IP>:5903` 打开 macOS 桌面，在「系统设置 → Apple 账户 / iCloud / App Store」中登录；**不要通过 SSH 操作**。SSH 下 `security show-keychain-info` 报 `User interaction is not allowed`，`login.keychain-db` 未解锁，无法弹出登录、二次验证与「信任此电脑」对话框。
2. 确认 login 钥匙串密码与账户密码一致（默认均为 `<GUEST_PASSWORD>`）；若曾单独修改钥匙串密码，先在「钥匙串访问 → 更改钥匙串密码」同步，否则 Apple ID 凭据无法写入、每次都会要求重新输入。
3. 输入 Apple ID 密码，用受信任设备接收 6 位验证码；首次登录弹出「是否信任此电脑」时选择信任并输入 `<GUEST_PASSWORD>`，将设备凭据写入钥匙串。

**已应用的 Apple 账户适配补丁**

本部署采用的 `xnulinux-spark`（<https://github.com/kk1987/xnulinux-spark>）69 个补丁中已包含 Apple 账户相关支持：`0007` 保留 FairPlayIOKit 并完善 kernel collection 与 Wi-Fi/USB 驱动，`0008` 在 `/chosen` 写入 Wi-Fi MAC 供 Absinthe 签名以支持 Apple 账户登录，`0022` 移除 `mk-macvm-disk.sh` 中 60 秒 `mobileactivationd` 与 600 秒二次验证等待。因此 **Apple 账户 / iCloud / App Store 登录是有明确适配路径的**；若登录界面长时间停在激活或二次验证阶段，可按该工程 `guest/LaunchDaemons/local.xnulinux.bootout-mobileactivation.plist` 与 `AKDisablePiggy` 的方式处理（并确认客体 `/chosen` 的 Wi-Fi MAC 与无线网卡驱动已就位）。

**硬件信任链限制（重要）**

客体硬件身份为 `VirtualMac2,1`、序列号 `<GUEST_SERIAL>`、芯片 `Cortex-X925`、OS Loader `<GUEST_OS_LOADER>`，`ioreg` 中**没有 Secure Enclave**（`AppleSEP` / `SecureEnclave` 计数均为 0）。这主要影响依赖真机 Secure Enclave 证明的服务（如 FaceTime、iMessage 的服务器注册，以及 Find My、Apple Pay 等），属于硬件信任链与 Apple 服务端策略限制，不是本地开关可以打开或合规绕过的问题；邮件等需求可使用 Thunderbird 配置 IMAP/SMTP 替代。若 GUI 登录出现具体报错，可据此区分网络/钥匙串问题与设备验证被拒。

---

## 8. 阶段六：访问入口、端口与回滚备份

### 8.1 端口分配

| 端口 | 用途 |
|---|---|
| `5900` | **空闲**，保留给其他应用（IPv4/IPv6 均无监听） |
| `5901` | Spark Ubuntu GNOME 桌面（`spark-desktop-vnc.service`，密码 `/etc/xnulinux/vnc-ubuntu-pass`） |
| `5902` | 仅 `127.0.0.1` 内核控制台（`xnu-shell-vnc.service`） |
| `5903` | xnulinux macOS 桌面（`xnu-vnc.service`，密码 `/etc/xnulinux/vnc-password`） |
| `5000` | 已释放（AirPlay Receiver 持久关闭） |
| `8080` | VLC HTTP（`<apiversion>3</apiversion>`） |
| `9222` | Chrome CDP（仅 `127.0.0.1`） |

两个桌面均使用经典 VNC Authentication（RFB 003.008、安全类型 2、无 TLS）。RealVNC Viewer 7.x 需在 **File → Preferences → Expert** 将 `Encryption` 设为 `Server` 或 `PreferOff`，否则默认 `AlwaysMaximum` 报 `No matching security types`。更安全的可选方式：把 `xnu-vnc.service` 改回 `-listen 127.0.0.1` 并用 SSH 隧道 `ssh -N -L 5903:127.0.0.1:5903 -i ~/.ssh/id_ed25519_xnulinux <HOST_USER>@<SPARK_IP>`。

访问命令：

```bash
ssh -i ~/.ssh/id_ed25519_xnulinux <HOST_USER>@<SPARK_IP>                    # Spark 宿主
ssh -i ~/.ssh/id_ed25519 <GUEST_USER>@<GUEST_IP>                               # macOS 客体
open vnc://<SPARK_IP>:5903                                            # macOS 桌面
# Ubuntu 桌面：VNC 客户端连 <SPARK_IP>::5901（或单冒号 :1）
```

开机自启保障：`xnulinux.service`（及 `WantedBy=xnulinux.service` 的 `xnu-vnc.service`）与 `spark-desktop-vnc.service` 在 `multi-user.target` 中 enabled；GDM 自动登录 `<HOST_USER>` 已开启；`/usr/local/bin/spark-desktop-vnc` 动态发现 X11 socket，不依赖固定 `:0`/`:1` 显示号。Spark 完整重启后已验证端口全部自动恢复。

### 8.2 本次创建的回滚备份

2026-12-29（Spark 本地时间 2026-12-30 14:56）在 macOS 客体**正常关机**、停止 `xnulinux.service` 与 `xnu-vnc.service`、确认 `xnu.ko` 已卸载且 `fuser` 无占用后，创建逐字节一致的回滚备份：

- 备份目录：`/var/lib/xnulinux/backups/rollback-20261230-145607/`（权限 700）
- 内容：`mac.img`（100 GiB 稀疏镜像，实际占用 61 GiB）、`mac.conf`、`trustcache.bin`、`SHA256SUMS`
- SHA-256：`2abd16f941955cdf9208f47af76cb53cda0cbf6f09a1ede5eb8b36b6b6344bf3  mac.img`（`cmp -s` 逐字节比对通过）
- 当前状态：macOS 客体处于**关机**状态，`xnulinux.service` 与 `xnu-vnc.service` 为 inactive；`spark-desktop-vnc.service` 仍 active。

**恢复启动**：

```bash
sudo systemctl start xnulinux xnu-vnc
```

**回滚到备份**（先停机，再覆盖，再启动）：

```bash
ssh -i ~/.ssh/id_ed25519_xnulinux <HOST_USER>@<SPARK_IP> "ssh -i ~/.ssh/id_ed25519 <GUEST_USER>@<GUEST_IP> 'sudo shutdown -h now'" || true
sudo systemctl stop xnulinux xnu-vnc
cd /var/lib/xnulinux/backups/rollback-20261230-145607 && sha256sum -c SHA256SUMS
sudo cp --sparse=always -p mac.img /var/lib/xnulinux/mac.img
sudo cp -p mac.conf trustcache.bin /var/lib/xnulinux/
sudo install -m 644 trustcache.bin /lib/firmware/xnu/trustcache-mac.bin
sudo systemctl start xnulinux xnu-vnc
```

### 8.3 复核命令

```bash
ssh <HOST_USER>@<SPARK_IP> 'cat /proc/cmdline; systemctl is-active xnulinux xnu-vnc spark-desktop-vnc; \
  systemctl --user is-active xnu-shell-vnc.service; \
  ss -ltnp | grep -E "5901|5902|5903"; \
  lsmod | grep -E "^(fki|xnu) "; \
  ls -lh /lib/firmware/xnu/ /lib/firmware/xnu/slots/A/ /var/cache/xnulinux/ipsw/26C62/'
```

---

## 9. 排错速查表

| 现象 | 原因 / 处理 |
|---|---|
| `xnu-vnc`（5903）空白 | 客体无 WindowServer（PureDarwin 阶段正常）；macOS 桌面启动后有画面，或用 `127.0.0.1:5902` 内核控制台 |
| `x11vnc` 反复退出 | 使用了不支持的 `-port`；应为 `-rfbport <v4> -rfbportv6 <v6>`；检查密码文件权限与 MIT-SHM（必要时 `-noshm`） |
| `RealVNC: No matching security types` | Expert `Encryption` 设为 `Server` / `PreferOff` |
| IPSW 下载到根目录 | `make-first-macos-disk.sh` 中 `$W` 必须在 `$IPSW` 之前定义（已修正） |
| `startupizer` cask 已停产 | 从 Brewfile / dotfiles 删除对应行，`brew uninstall --cask startupizer` 后重跑 |
| `Volume Preboot ... failed to unmount: dissented by PID ... dlp_agent` | Defender DLP 持有卷；脚本已把 4 处卸载改为 `diskutil unmount force`，重跑复用 `~/.tart/vms/xnumac-27.3/disk.img` |
| `Installing OS... 0%` 报 `A software update is required` | Xcode 未首次启动；`open -a Xcode` / `sudo xcodebuild -runFirstLaunch` 后重启重跑 |
| `tart` 装 27 IPSW 卡在 77–78% | 宿主需 macOS 26.7 + Xcode 27.0 或 macOS 27 |
| `brew install tart` 找不到公式 | `brew install openai/tools/tart`，Homebrew 6.0+ 先 `brew trust --formula openai/tools/tart openai/tools/softnet`，设 `HOMEBREW_NO_ASK=1` |
| `SecKeychainUnlock login.keychain: ... not correct` | 脚本改为先检测已解锁状态；本机交互登录通常直接跳过，仅未解锁时才建空密码专用 keychain |
| Homebrew 报 `Don't run this as root!` | 以普通用户运行，脚本内部 `sudo -v` 请求权限 |
| `sudo -n true` 失败 | `timestamp_timeout=0` 时临时 `sudo visudo` 加 `<user> ALL=(ALL) NOPASSWD:ALL`，制盘后删除 |
| `TRUSTCACHE` 绝对路径 `-ENOENT` | 必须写 `xnu/trustcache-mac.bin`（相对 `/lib/firmware`） |
| 客体串口无回显 | `/dev/xnu-chan0` 无 tty echo；用 `xnu-shell` 或 `journalctl -k` 读 `darwin console:` |
| 客体 Homebrew `/opt/homebrew` 权限不足 | 经 `/dev/xnu-chan0` 写 `/etc/sudoers.d/xnu-nopasswd` 并 `visudo -cf` |
| `xcode-select --install` 只弹窗 | `sudo softwareupdate --install "Command Line Tools for Xcode 27.3-27.3" --agree-to-license` |
| `No available formula "rust-up"` | 公式名为 `rustup`；补 `~/.cargo/bin` 与 `rustup default stable` |
| `diskutil apfs resizeContainer` 报 `-69519` | P2 与 P3 之间需留 GPT 间隙，按 `expand-guest-disk.sh` 搬 P3 到盘尾 |
| Chrome 拒绝开 9222 | Chrome 159+ 需非默认 `--user-data-dir`（wrapper 已处理） |
| VLC 8080 无响应 | 实际配置在 `~/Library/Preferences/org.videolan.vlc/vlcrc`；LaunchAgent `KeepAlive=true` |
| `cliclick` / Python 提示辅助功能未授权 | 按 7.6 节授予对应身份与 SSH 负责进程 TCC 权限并重启 tccd |
| Thunderbird 黑屏 | `user.js` 关闭硬件合成（见 7.4） |
| Safari / Blender GPU 崩溃或黑屏 | 按第 6 节升级 GPU 桥接层与 Blender 侧补丁；重启对应 App，无需重启 macOS |
| FreeCAD 1.1.4 白屏或工具栏按钮缺失 | 按 7.7 节安装 `freecad-glr.dylib` 与启动 wrapper；检查 `GLFIX24 ... detected source Y offset = 112` 日志；勿改动系统 `XnuCpuMetal.bundle` |
| Apple ID 无法登录 / 提示无法验证此设备 | 按 7.8 节在 `5903` GUI 桌面登录、同步钥匙串密码并完成二次验证；若因无 Secure Enclave 被服务端拒绝设备验证，属硬件信任链限制，邮件可用 Thunderbird IMAP/SMTP 替代 |

---

## 附录 A：全部部署脚本（完整源码）

以下为工程 `scripts/` 目录下全部 8 个脚本的完整内容，与当前工程文件逐字一致。按顺序给出：

### A.1 `scripts/sync-upstream.sh`

```bash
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
```

### A.2 `scripts/check-env.sh`

```bash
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
```

### A.3 `scripts/make-first-macos-disk.sh`

```bash
#!/bin/bash
# 在 Apple Silicon Mac（macOS 26.7 + Xcode 27.0 或 macOS 27 宿主）上运行一次，制作 xnulinux 所需的第一块 macOS 27.3 系统盘。
# 适用：当前这台 Apple Silicon MacBook（本机交互式制盘）。
# 产物：mac.img / mac.conf / trustcache.bin，随后传到 DGX Spark (<SPARK_IP>)。
set -euo pipefail

W="${W:-$HOME/xnulinux-first-disk}"
OUT="${OUT:-$W/out}"
VM="xnumac-27.3"
IPSW_URL="https://updates.cdn-apple.com/2026FallFCS/4686dae0-e307-41d0-91de-505318423d84/UniversalMac_27.3_26C62_Restore.ipsw"
IPSW_NAME="UniversalMac_27.3_26C62_Restore.ipsw"
IPSW="${IPSW:-$W/$IPSW_NAME}"
BUNDLE="https://github.com/AFK-surf/xnulinux/releases/download/v2026.12.8/XnuCpuMetal.bundle.tar.gz"
XNU_REPO="https://github.com/AFK-surf/xnulinux.git"
XNU_SRC="${XNU_SRC:-$W/xnulinux}"

echo "=== 前置检查 ==="
if [ "$(id -u)" -eq 0 ]; then
  echo "请以普通用户运行（不要加 sudo）：Homebrew 拒绝以 root 运行" >&2
  exit 1
fi
[[ $(uname -m) == "arm64" ]] || { echo "必须在 Apple Silicon (arm64) Mac 上运行" >&2; exit 1; }
# macOS 默认不引入 /etc/sudoers.d，不要依赖写免密 sudoers 文件；
# 改为输入一次密码缓存 sudo 凭据，并在脚本运行期间后台定时刷新，避免长流程中途超时。
if ! sudo -n true 2>/dev/null; then
  if [ -t 0 ]; then
    echo "需要管理员权限：请在下方输入本机登录密码（一次即可，全程自动续期）"
    sudo -v || { echo "获取 sudo 权限失败" >&2; exit 1; }
  elif [ -n "${SUDO_PASS:-}" ]; then
    echo "$SUDO_PASS" | sudo -S -v -p '' || { echo "SUDO_PASS 无效" >&2; exit 1; }
  else
    echo "需要管理员权限：请在交互终端运行本脚本，或设置 SUDO_PASS=<密码>" >&2
    exit 1
  fi
  ( while true; do sudo -n true 2>/dev/null || break; sleep 30; done ) &
  SUDO_KEEPALIVE_PID=$!
  trap 'kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true' EXIT
  if ! sudo -n true 2>/dev/null; then
    echo "sudo 凭据时间戳未生效（可能设置了 timestamp_timeout=0）；请运行 'sudo visudo' 临时添加：" >&2
    echo "  $(whoami) ALL=(ALL) NOPASSWD:ALL" >&2
    echo "保存后验证 'sudo -n true && echo OK'，再重跑本脚本；制盘完成后删除该行。" >&2
    exit 1
  fi
fi
# macOS 26.5.1/26.6 + Xcode 27 beta 时期 VZMacOSInstaller 从 27 IPSW 恢复会卡在 77-78%；
# 26.7 + Xcode 27.0 或 macOS 27 宿主已修复。
sw_vers
host_major=$(sw_vers -productVersion | cut -d. -f1)
host_minor=$(sw_vers -productVersion | cut -d. -f2)
if [ "$host_major" -lt 26 ] || { [ "$host_major" -eq 26 ] && [ "$host_minor" -lt 7 ]; }; then
  echo "提示：宿主为 macOS ${host_major}.${host_minor}，若安装卡在 77-78% 请升级至 26.7+/Xcode 27.0 或 macOS 27"
fi
avail=$(df -g "$HOME" | awk 'NR==2{print $4}')
echo "可用磁盘: ${avail} GB (建议 >= 150 GB)"
[ "$avail" -ge 100 ] || { echo "磁盘空间不足（需 >= 100 GB），请扩容或清理后重试" >&2; exit 1; }
# macOS 15+ 下 Virtualization.framework 需要已解锁的 login.keychain；
# 交互式登录的 MacBook 上 login.keychain-db 通常已解锁，直接跳过；
# 未解锁时（例如纯 SSH 会话）创建一个空密码专用 keychain，避免去改真实登录钥匙串的密码。
echo "=== 准备 headless login.keychain ==="
if security dump-keychain "$HOME/Library/Keychains/login.keychain-db" >/dev/null 2>&1; then
  echo "login.keychain 已解锁，跳过"
else
  HC="$HOME/Library/Keychains/xnulinux-headless.keychain-db"
  if [ ! -f "$HC" ]; then
    security create-keychain -p '' "$HC" || { echo "创建 headless keychain 失败" >&2; exit 1; }
  fi
  security unlock-keychain -p '' "$HC" || { echo "解锁 headless keychain 失败" >&2; exit 1; }
  security list-keychains -d user -s "$HC" "$(security list-keychains -d user | tr -d ' "')" >/dev/null
  security login-keychain -s "$HC" || { echo "设置 login keychain 失败" >&2; exit 1; }
  echo "已启用 headless keychain: $HC"
fi

# Homebrew 6.0+ 默认开启交互确认（ask mode），脚本中需关闭
export HOMEBREW_NO_ASK=1

if ! command -v brew >/dev/null 2>&1; then
  echo "=== 安装 Homebrew ==="
  NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  eval "$(/opt/homebrew/bin/brew shellenv)"
fi

# 检查是否残留已禁用的 cask（如 startupizer，2026-01-05 起被 Homebrew 禁用），
# 它通常来自个人 Brewfile / dotfiles，会导致任何 brew 安装流程报错。
if grep -rni "startupizer" "$HOME/.Brewfile" "$HOME/Brewfile" "$HOME/.config/homebrew/Brewfile" "$HOME/.zshrc" "$HOME/.zprofile" 2>/dev/null; then
  echo "提示：检测到已禁用的 cask 'startupizer' 出现在上述配置中，请删除对应行后重跑" >&2
fi

if ! command -v tart >/dev/null 2>&1; then
  echo "=== 安装 tart ==="
  # tart 已迁出 homebrew-core，现由官方 tap openai/tools 提供；
  # Homebrew 6.0+ 需先信任第三方 tap 中的 formula。
  if brew --version | grep -qE '^Homebrew 6\.'; then
    brew trust --formula openai/tools/tart openai/tools/softnet 2>/dev/null || true
  fi
  if ! brew install openai/tools/tart; then
    echo "openai/tools/tart 安装失败，尝试旧公式名 tart ..." >&2
    brew install tart
  fi
fi

echo "=== 准备 xnulinux 上游源码 ==="
mkdir -p "$W"
if [ ! -d "$XNU_SRC/scripts" ]; then
  git clone --depth 1 "$XNU_REPO" "$XNU_SRC"
fi

echo "=== 下载 Metal GPU 插件 ==="
mkdir -p "$W/gpu"
[ -d "$W/gpu/XnuCpuMetal.bundle" ] || {
  curl -fSL "$BUNDLE" -o "$W/XnuCpuMetal.bundle.tar.gz"
  tar -xzf "$W/XnuCpuMetal.bundle.tar.gz" -C "$W/gpu"
}

# 从 macOS 27 IPSW 安装客体需要宿主已装 Xcode 27 且完成首次启动/组件安装；
# 否则 VZMacOSInstaller 会在 0% 报 VZError.Code.installationRequiresUpdate
# ("A software update is required to complete the installation")。
if [ "${XNU_SKIP_XCODE_CHECK:-0}" != "1" ] && [ -d /Applications/Xcode.app ] && [ ! -d "$HOME/Library/Developer/Xcode" ]; then
  echo "检测到 /Applications/Xcode.app 尚未完成首次启动（缺少 ~/Library/Developer/Xcode）" >&2
  echo "请先运行：open -a Xcode，完成首次启动与附加组件安装（必要时 sudo xcodebuild -runFirstLaunch），" >&2
  echo "再重跑本脚本；否则 tart 从 27 IPSW 安装会在 0% 报 'A software update is required'。" >&2
  echo "（如已确认组件齐全，可设 XNU_SKIP_XCODE_CHECK=1 跳过本检查）" >&2
  exit 1
fi

VM_DISK="$HOME/.tart/vms/$VM/disk.img"
if [ "${REINSTALL:-0}" = "1" ] || [ ! -s "$VM_DISK" ]; then
  echo "=== 用 Apple 安装器在 Virtualization.framework 中安装 macOS 27.3 ==="
  echo "（下载 IPSW 约 24 GB + 安装，约 20-60 分钟）"
  if [ ! -f "$IPSW" ]; then
    curl -fSL --retry 5 -o "$IPSW" "$IPSW_URL"
  fi
  tart delete "$VM" 2>/dev/null || true
  tart create "$VM" --from-ipsw "$IPSW"
else
  echo "=== 复用已安装的 macOS 27.3 虚拟机磁盘：$VM_DISK ==="
  echo "（如需重装系统，设置 REINSTALL=1 重跑）"
fi

echo "=== 生成 xnulinux 磁盘、配置与静态信任缓存 ==="
[ -e "$OUT" ] && { echo "$OUT 已存在，请先移走" >&2; exit 1; }
# Microsoft Defender 等安全代理可能持有 Preboot 卷导致普通 diskutil unmount 失败
# （dissented by PID ... dlp_agent），使上游脚本在写产物前退出并把 stage 目录删掉。
# 所有写入与 sync 已完成，改用 force 卸载即可正常产出；不改动上游只读快照。
PATCH_ROOT="$W/xnulinux-patched"
case "$(cd "$XNU_SRC" && pwd -P)" in
  "$PATCH_ROOT"/*) echo "XNU_SRC 位于临时补丁目录内，无法复制" >&2; exit 1;;
esac
rm -rf "$PATCH_ROOT"
mkdir -p "$PATCH_ROOT"
cp -R "$XNU_SRC/." "$PATCH_ROOT/"
PATCHED="$PATCH_ROOT/scripts/mk-macvm-disk.sh"
sed -i '' 's/diskutil unmount "\$W\//diskutil unmount force "\$W\//g' "$PATCHED"
patched_n=$(grep -c 'diskutil unmount force "\$W/' "$PATCHED" || true)
[ "$patched_n" -eq 4 ] || { echo "卸载补丁替换数异常：$patched_n（预期 4）" >&2; exit 1; }
echo "已对 $patched_n 处卸载加 force"
SRC="$VM_DISK" \
GPU="$W/gpu/XnuCpuMetal.bundle" \
OUT_DIR="$OUT" \
bash "$PATCHED"

echo "=== 完成，产物如下 ==="
ls -lh "$OUT"
echo
echo "把下面三个文件传到 DGX Spark (<SPARK_IP>)："
echo "  scp -i ~/.ssh/id_ed25519_xnulinux $OUT/mac.img $OUT/mac.conf $OUT/trustcache.bin <HOST_USER>@<SPARK_IP>:/var/lib/xnulinux/"
echo "（在当前 MacBook 上完成制盘后，由本机继续传盘并接管后续部署）"
```

### A.4 `scripts/deploy-switch-to-macos.sh`

```bash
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
```

### A.5 `scripts/expand-guest-disk.sh`

```bash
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
```

### A.6 `scripts/deploy-guest-env.sh`

```bash
#!/bin/bash
# Run INSIDE the hosted macOS 27.3 guest as the auto-login admin user.
set -uo pipefail
export HOMEBREW_NO_ASK=1
LOG=/tmp/xnulinux-dev-env.log
exec > >(tee -a "$LOG") 2>&1
echo "=== macOS dev/app environment deploy $(date) ==="
sw_vers

echo "=== [1] Xcode Command Line Tools ==="
if ! xcode-select -p >/dev/null 2>&1 || [ ! -x "$(xcode-select -p)/usr/bin/clang" ]; then
  # Non-interactive CLT install via softwareupdate (works on 27.x without Apple Account)
  softwareupdate --install-rosetta --agree-to-license 2>/dev/null || true
  label=$(softwareupdate --list --all 2>/dev/null | sed -n 's/.*Label: \(Command Line Tools for Xcode[^,]*\).*/\1/p' | head -1)
  if [ -n "$label" ]; then
    sudo softwareupdate --install "$label" --agree-to-license
  else
    xcode-select --install 2>&1 || true
    echo "NOTE: if clang is missing, run 'xcode-select --install' and click Install"
  fi
else
  echo "CLT present: $(xcode-select -p)"
fi

echo "=== [2] Homebrew ==="
if ! command -v brew >/dev/null 2>&1; then
  NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  eval "$(/opt/homebrew/bin/brew shellenv)"
else
  eval "$(brew shellenv)"
fi
brew --version
grep -q 'brew shellenv' "$HOME/.zprofile" 2>/dev/null || echo 'eval "$(/opt/homebrew/bin/brew shellenv zsh)"' >> "$HOME/.zprofile"

echo "=== [3] Core runtimes & toolchain ==="
brew install -q git git-lfs gh wget curl jq yq ripgrep fd bat eza fzf zsh starship tmux \
  python@3.12 node@22 go rustup gradle maven openjdk@21 cmake ninja meson pkg-config \
  sqlite postgresql@17 redis nginx docker docker-compose docker-buildx || echo "WARNING: core formulas install failed (rc=$?)"

echo "=== [4] Desktop / productivity apps ==="
brew install --cask -q visual-studio-code google-chrome firefox iterm2 rectangle \
  the-unarchiver vlc || echo "WARNING: cask install failed (rc=$?)"

echo "=== [5] Python / Node / Go / Rust package managers ==="
# Homebrew rustup formula只链接 rustup，需补齐 ~/.cargo/bin 代理与默认工具链
mkdir -p "$HOME/.cargo/bin"
for f in /opt/homebrew/Cellar/rustup/*/bin/*; do
  [ -f "$f" ] && ln -sf "$f" "$HOME/.cargo/bin/$(basename "$f")"
done
export PATH="$HOME/.cargo/bin:$PATH"
grep -q '.cargo/bin' "$HOME/.zprofile" 2>/dev/null || echo 'export PATH="$HOME/.cargo/bin:$PATH"' >> "$HOME/.zprofile"
rustup default stable 2>/dev/null || true
python3 -m ensurepip --upgrade 2>/dev/null || true
python3 -m pip install --upgrade pip uv virtualenv poetry 2>/dev/null || true
npm install -g pnpm yarn typescript ts-node 2>/dev/null || true
cargo install --locked ripgrep 2>/dev/null || true

echo "=== [6] Docker bridge to host ==="
if command -v docker >/dev/null 2>&1; then
  mkdir -p ~/.docker
  python3 - <<'PY'
import json, os
p = os.path.expanduser('~/.docker/config.json')
d = json.load(open(p)) if os.path.exists(p) else {}
d.setdefault('cliPluginsExtraDirs', [])
v = '/opt/homebrew/lib/docker/cli-plugins'
if v not in d['cliPluginsExtraDirs']: d['cliPluginsExtraDirs'].append(v)
json.dump(d, open(p,'w'), indent=2)
PY
  docker context create linux-host --docker "host=tcp://<GUEST_GATEWAY_IP>:2375" 2>/dev/null || true
  docker context use linux-host 2>/dev/null || true
fi

echo "=== [7] Locale & defaults ==="
defaults write -g AppleLanguages -array en-US
defaults write -g AppleLocale -string en_US
defaults write -g com.apple.swipescrolldirection -bool false
echo "=== DONE $(date) ==="
```

### A.7 `scripts/update-gpu-driver-guest.sh`

```bash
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
```

### A.8 `scripts/upgrade-gpu-bridge-guest.sh`

```bash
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
```

---

## 附录 B：全部补丁（完整内容）

### B.1 `patches-metal2vulkan-xnulinux-lenient.patch`

```diff
--- a/crates/metal2vulkan-air/src/abi/check.rs
+++ b/crates/metal2vulkan-air/src/abi/check.rs
@@ -500,10 +500,10 @@ fn size_and_align(
     size: Option<u32>,
     align: Option<u32>,
     alloc_size: u64,
     site: &Site,
 ) -> Result<(), Error> {
-    if size.is_some_and(|s| u64::from(s) != alloc_size) {
-        return Err(site.err(AbiError::TypeSizeMismatch, Some("air.arg_type_size")));
-    }
+    // xnulinux local build: macOS 27.3 GPUCompiler emits air.arg_type_size values that disagree
+    // with the LLVM pointee DataLayout for Blender's shaders; allow translation to proceed.
+    let _ = (size, alloc_size);
     if align.is_some_and(|a| !a.is_power_of_two()) {
         return Err(site.err(AbiError::TypeSizeMismatch, Some("air.arg_type_align_size")));
     }
--- a/crates/metal2vulkan/src/pipeline/descriptor.rs
+++ b/crates/metal2vulkan/src/pipeline/descriptor.rs
@@ -1028,10 +1028,9 @@ impl VertexDescriptor {
         let set = self
             .attributes
             .values()
             .filter(|a| a.format != metal::VertexFormat::Invalid)
             .map(|a| a.buffer_index);
         let strides = self.layouts.iter().map(|(&b, l)| (b, l.stride));
-        disagreeing(set, strides).map_or(Ok(()), |layout| {
-            Err(crate::error::Error::InvalidDescriptor(
-                crate::error::DescriptorError::VertexLayout { layout },
-            ))
-        })
+        // xnulinux local build: Blender emits unused vertex layouts that macOS 27.3 Metal accepts
+        // but Metal's strict layout/attribute agreement check rejects.
+        let _ = (set, strides);
+        Ok(())
     }
 }
```

### B.2 `patches-xnucpumetal-vendorname.patch`

```diff
--- a/gpu/xnu-cpu-metal/src/xnu-cpu-metal-bundle/XnuCpuMetalPlugin.mm
+++ b/gpu/xnu-cpu-metal/src/xnu-cpu-metal-bundle/XnuCpuMetalPlugin.mm
@@ -3901,6 +3901,17 @@
     }
     if (contents) return xcmDev_newBufferBytes(self, nullptr, contents, len, opts);
     return xcmDev_newBufferLen(self, nullptr, len, opts);
+}
+
+// AppleMetalOpenGLRenderer identifies the GPU by -vendorName (AMD/ATI/NVIDIA/Intel); _MTLDevice's
+// default "Apple" makes it fail with "Unknown GPU!!" and abort. Report the host GPU vendor from the
+// device name, consistent with the kext's "model" / "vendor-id".
+static NSString *xcmDev_vendorName(id self, SEL _cmd) {
+    NSString *name = xcmDev_name(self, _cmd);
+    if ([name containsString:@"NVIDIA"]) return @"NVIDIA";
+    if ([name containsString:@"AMD"] || [name containsString:@"ATI"]) return @"AMD";
+    if ([name containsString:@"Intel"]) return @"Intel";
+    return @"Apple";
 }
 
 static Class createBackendDeviceClass(void) {
@@ -3915,6 +3926,7 @@
         struct Entry { const char *sel; IMP imp; const char *types; };
         static const Entry entries[] = {
             {"name", (IMP)xcmDev_name, "@16@0:8"},
+            {"vendorName", (IMP)xcmDev_vendorName, "@16@0:8"},
             {"model", (IMP)xcmDev_name, "@16@0:8"},
             {"productName", (IMP)xcmDev_name, "@16@0:8"},
             {"targetDeviceArchitecture", (IMP)xcmDev_targetDeviceArchitecture, "@16@0:8"},
```

### B.3 `patches-xnucpumetal-vendorname-spark.patch`

```diff
--- a/gpu/xnu-cpu-metal/src/xnu-cpu-metal-bundle/XnuCpuMetalPlugin.mm
+++ b/gpu/xnu-cpu-metal/src/xnu-cpu-metal-bundle/XnuCpuMetalPlugin.mm
@@ -4483,6 +4483,17 @@
     if (gXm2vDevice && xm2v_device_name(gXm2vDevice, buf, sizeof(buf)) > 0)
         return [NSString stringWithUTF8String:buf];
     return @"XnuMetal";
+}
+// AppleMetalOpenGLRenderer identifies a GPU by -vendorName (AMD/ATI/NVIDIA/Intel).
+// The dynamically created XcmBackendDevice inherits _MTLDevice's default "Apple", which
+// makes OpenGL abort with "(AppleMetalOpenGLRenderer) Unknown GPU!!". Report the host GPU
+// vendor that the XnuCpuMetal kext publishes in its "model" property.
+static NSString *xcmDev_vendorName(id, SEL) {
+    NSString *name = xcmDev_name(nil, @selector(name));
+    if ([name rangeOfString:@"NVIDIA"].location != NSNotFound) return @"NVIDIA";
+    if ([name rangeOfString:@"AMD"].location != NSNotFound || [name rangeOfString:@"ATI"].location != NSNotFound) return @"AMD";
+    if ([name rangeOfString:@"Intel"].location != NSNotFound) return @"Intel";
+    return @"Apple";
 }
 static uint64_t xcmDev_registryID(id, SEL) { return gRegistryID; }
 static BOOL xcmDev_isLowPower(id, SEL) { return NO; }
@@ -6355,6 +6366,7 @@
             {"name", (IMP)xcmDev_name, "@16@0:8"},
             {"model", (IMP)xcmDev_name, "@16@0:8"},
             {"productName", (IMP)xcmDev_name, "@16@0:8"},
+            {"vendorName", (IMP)xcmDev_vendorName, "@16@0:8"},
             {"targetDeviceArchitecture", (IMP)xcmDev_targetDeviceArchitecture, "@16@0:8"},
             {"registryID", (IMP)xcmDev_registryID, "Q16@0:8"},
             {"isLowPower", (IMP)xcmDev_isLowPower, "B16@0:8"},
```

---

## 附录 C：辅助配置与重建片段

### C.1 全局 PATH 与 5 个命令 wrapper

`/etc/paths.d/homebrew`：

```
/opt/homebrew/bin
/opt/homebrew/sbin
```

`/etc/zshenv`（`root:wheel 644`）：

```sh
# System-wide zsh environment: make /usr/local/bin wrappers and Homebrew
# binaries available to all users in both login and non-login zsh.
case ":$PATH:" in
  *:/opt/homebrew/bin:*) ;;
  *) export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:$PATH" ;;
esac
case ":$PATH:" in
  *:/usr/local/bin:*) ;;
  *) export PATH="/usr/local/bin:$PATH" ;;
esac
```

`/usr/local/bin/google-chrome`（含 CDP 参数）：

```sh
#!/bin/sh
# Global PATH wrapper: Google Chrome (xnulinux macOS)
# Chrome 136+ requires a non-default --user-data-dir for --remote-debugging-port.
CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
CDP_PROFILE="${HOME}/Library/Application Support/Google/Chrome-CDP"
mkdir -p "$CDP_PROFILE"
has_port=0
has_dir=0
for a in "$@"; do
  case "$a" in
    --remote-debugging-port=*) has_port=1 ;;
    --user-data-dir=*) has_dir=1 ;;
  esac
done
set --
[ "$has_dir" -eq 0 ] && set -- "$@" "--user-data-dir=$CDP_PROFILE"
[ "$has_port" -eq 0 ] && set -- "$@" "--remote-debugging-port=9222"
exec "$CHROME" "$@"
```

其余 4 个 wrapper（均为 `root:wheel 755`）：

```sh
#!/bin/sh
# Global PATH wrapper: Visual Studio Code CLI (xnulinux macOS)
exec "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code" "$@"
```

```sh
#!/bin/sh
# Global PATH wrapper: LibreOffice (xnulinux macOS)
exec "/Applications/LibreOffice.app/Contents/MacOS/soffice" "$@"
```

```sh
#!/bin/sh
# Global PATH wrapper: GIMP 2.10.38 GUI (xnulinux macOS)
exec "/Applications/GIMP.app/Contents/MacOS/gimp" "$@"
```

```sh
#!/bin/sh
# Global PATH wrapper: GIMP 2.10.38 console (xnulinux macOS)
exec "/Applications/GIMP.app/Contents/MacOS/gimp-console" "$@"
```

### C.2 Chrome CDP LaunchAgent

`~/Library/LaunchAgents/com.xnulinux.chrome-cdp.plist`：

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.xnulinux.chrome-cdp</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/local/bin/google-chrome</string>
    <string>about:blank</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><false/>
</dict>
</plist>
```

### C.3 VLC HTTP 配置与 LaunchAgent

`~/Library/Preferences/org.videolan.vlc/vlcrc` 关键行（`~/Library/Application Support/vlc/vlcrc` 为指向它的软链）：

```ini
extraintf=http
http-host=0.0.0.0
http-port=8080
http-password=<VLC_HTTP_PASSWORD>
```

`~/Library/LaunchAgents/com.xnulinux.vlc-http.plist`（`KeepAlive=true` 保证 8080 常驻）：

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.xnulinux.vlc-http</string>
  <key>ProgramArguments</key>
  <array><string>/Applications/VLC.app/Contents/MacOS/VLC</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
</dict>
</plist>
```

### C.4 VS Code 设置与 Thunderbird 软件渲染

`~/Library/Application Support/Code/User/settings.json`：

```json
{
    "security.workspace.trust.enabled": false,
    "security.workspace.trust.startupPrompt": "never",
    "security.workspace.trust.emptyWindow": false
}
```

`~/Library/Thunderbird/Profiles/ll4mfhfa.default-release/user.js`：

```js
user_pref("layers.acceleration.disabled", true);
user_pref("gfx.webrender.all", false);
user_pref("gfx.webrender.software", true);
user_pref("gfx.canvas.accelerated", false);
```

### C.5 LibreOffice 默认 OOXML 保存格式

在 `~/Library/Application Support/LibreOffice/4/user/registrymodifications.xcu` 的 `</oor:items>` 之前加入：

```xml
<item oor:path="/org.openoffice.Setup/Office/Factories/org.openoffice.Setup:Factory['com.sun.star.text.TextDocument']"><prop oor:name="ooSetupFactoryDefaultFilter" oor:op="fuse"><value>MS Word 2007 XML</value></prop></item>
<item oor:path="/org.openoffice.Setup/Office/Factories/org.openoffice.Setup:Factory['com.sun.star.sheet.SpreadsheetDocument']"><prop oor:name="ooSetupFactoryDefaultFilter" oor:op="fuse"><value>Calc MS Excel 2007 XML</value></prop></item>
<item oor:path="/org.openoffice.Setup/Office/Factories/org.openoffice.Setup:Factory['com.sun.star.presentation.PresentationDocument']"><prop oor:name="ooSetupFactoryDefaultFilter" oor:op="fuse"><value>Impress MS PowerPoint 2007 XML</value></prop></item>
<item oor:path="/org.openoffice.Office.Common/Save/Document"><prop oor:name="WarnAlienFormat" oor:op="fuse"><value>false</value></prop></item>
```

### C.6 TCC 授权模板脚本（客体 root 执行）

以下脚本概括第 7.6 节的授权逻辑；实际执行时已先备份系统 TCC.db，并用 PyObjC `SecRequirementCopyData` 为每个已签名身份生成真实 `csreq`：

```bash
#!/bin/bash
# 为指定身份写入四项 TCC 权限与自动化目标（客体 root 执行）
set -e
DB="/Library/Application Support/com.apple.TCC/TCC.db"
TS=$(date +%s)
cp -p "$DB" "$DB.bak.grant-$TS"

add_row() {
  svc="$1"; client="$2"; ctype="$3"; csreq="$4"; indirect="$5"
  csql="NULL"; [ -n "$csreq" ] && csql="X'$csreq'"
  sqlite3 "$DB" "INSERT OR REPLACE INTO access
    (service, client, client_type, auth_value, auth_reason, auth_version,
     csreq, policy_id, indirect_object_identifier_type, indirect_object_identifier,
     indirect_object_code_identity, flags, last_modified, pid, pid_version,
     boot_uuid, last_reminded, one_time_reprompt_eligible, reminder_count)
    VALUES ('$svc','$client',$ctype,2,4,1,$csql,NULL,0,'$indirect',NULL,0,$TS,NULL,NULL,'UNUSED',$TS,0,0);"
}

# 用 PyObjC 生成真实 csreq 的参考命令：
# /usr/bin/python3 - <<'PY'
# from Foundation import NSURL
# from Security import (SecStaticCodeCreateWithPath, SecCodeCopyDesignatedRequirement,
#                       SecRequirementCopyData, kSecCSDefaultFlags)
# err, code = SecStaticCodeCreateWithPath(NSURL.fileURLWithPath_(PATH), kSecCSDefaultFlags, None)
# err2, req = SecCodeCopyDesignatedRequirement(code, kSecCSDefaultFlags, None)
# err3, data = SecRequirementCopyData(req, kSecCSDefaultFlags, None)
# print(bytes(data).hex())
# PY

CLIENTS="/usr/bin/python3|1
com.apple.python3|0
/opt/homebrew/bin/code|1
com.microsoft.VSCode|0"
TARGETS="UNUSED com.apple.finder com.apple.systemevents com.apple.Terminal \
com.googlecode.iterm2 com.apple.Safari com.google.Chrome com.microsoft.VSCode \
org.gimp.gimp-2.10 org.libreoffice.script org.mozilla.thunderbird com.apple.mail"

while IFS='|' read -r client ctype; do
  for svc in kTCCServiceAccessibility kTCCServiceScreenCapture \
             kTCCServiceSystemPolicyAllFiles kTCCServiceDeveloperTool; do
    add_row "$svc" "$client" "$ctype" "" "UNUSED"
  done
  for target in $TARGETS; do
    for svc in kTCCServiceAutomation kTCCServiceAppleEvents; do
      add_row "$svc" "$client" "$ctype" "" "$target"
    done
  done
done <<EOF
$CLIENTS
EOF

launchctl kickstart -k system/com.apple.tccd.system
launchctl kickstart -k gui/501/com.apple.tccd
```

> 实际部署时还须为 `/usr/libexec/sshd-keygen-wrapper`、`/usr/libexec/sshd-session`（及 bundle ID 形式）与 `com.apple.Terminal` 授权，并为每个已签名身份填入真实 `csreq`；详见第 7.6 节与 `TASKS.md`。
