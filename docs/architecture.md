# xnulinux 架构笔记

> 基于 `upstream/src/README.md`、`upstream/src/AGENTS.md`、`upstream/src/docs/production.md`（2026-12-25 快照）。

## 核心思路

把苹果发布的 XNU 源码在 arm64 上编译成 Linux 可加载模块 `xnu.ko`，加载进**未修改**的发行版 Linux 内核。托管 XNU 直接驱动 CPU 与 MMU，macOS 进程与 Linux 进程在同一批物理核上原生并排运行；中间既没有 hypervisor，也没有系统调用翻译层。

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

## 关键机制

- **许可证边界**：GPL-2.0-only 的 Linux 与 APSL-2.0 的 XNU 不兼容，因此拆成 `fki.ko` 与 `xnu.ko` 两个模块，仅在 FKI 接口相遇。`xnu.ko` 声明为非 GPL 模块（如 ZFS 一样给内核打 taint 标记），不得包含除模块 ABI 外的 Linux 头文件或调用 `fki_*` 以外的 Linux 函数；需要新服务时在 GPL 侧的 FKI 增加窄语义调用。每个源文件带 `SPDX-License-Identifier`，CI 会检查。
- **CPU**：每个托管 CPU 是一个绑核的 Linux 内核线程。XNU 在其上运行，遇到 idle、I/O、timer 等 host call 交还控制权；Linux 保留自己的异常向量，`fki.ko` 把 XNU 代码的缺页与用户异常转发给 XNU 处理函数。
- **内存**：XNU 从 Linux CMA 获得一整块物理连续内存，用自己的 pmap 管理；两侧共享用户态地址空间布局（4 KiB 页）。宿主机需预留 `mem=` / `carve_base=` / `carve_mb=` 的 carve-out，否则报 `fki: carve-out ... overlaps IORESOURCE_SYSTEM_RAM`。
- **设备**：`kexts/` 提供磁盘（Linux 侧文件）、显示（Linux 读取的 framebuffer）、键鼠、以太网、keystore 与 GPU 桥；`/dev/xnu-chan0..2` 提供字节通道（控制台输入、双向字节流、USB 直通），`/dev/xnu-shm` 提供零拷贝共享内存。
- **GPU**：Metal → `gpu/xnu-cpu-metal`（metal2vulkan over Vulkan）→ DRM 桥（`kexts/XnuDrm` → host call → `gpu/xnu-drm/xnudrmd` → Linux render node，走 Mesa Venus）；无受支持后端时回退 Mesa lavapipe CPU 软渲染。DGX Spark 上借助 `xnudrmd_virgl.c`（virglrenderer）接入 GB10。

## 启动链路（上游 6 步）

1. `scripts/vm-xnu-build.sh`：在 arm64 Linux 上准备 macOS-DroidVM 工具链，原生编译 XNU（`xnu-12377.121.6`）。
2. `scripts/vm-xnu-rebuild.sh`：应用 `xnu-patches/`，编译内核与 kexts，用 `scripts/kclink` 把苹果 kexts 链接为 `/lib/firmware/xnu/kc.bin`（来源为 macOS 27.3 kernelcache）。
3. `scripts/mk-macvm-disk.sh`：在 Mac 上把苹果安装器生成的 VM 磁盘转换为托管系统盘并拷入 Linux 环境。
4. `scripts/vm-install-fki-service.sh`（一次性，需重启）+ `scripts/xnulinux-boot.sh`：配置 `mem=` 与开机加载 `fki.ko`，针对当前内核编译 `fki.ko`/`xnu.ko`，起网络与 GPU 桥并启动托管系统。
5. `scripts/install-service.sh`：注册 `xnulinux.service`，配置集中在 `/etc/xnulinux.conf`；Mac 侧可选 `scripts/install-krun-agent.sh`。
6. 可选 GPU 组件：`gpu/venus/build-darwin.sh`、`gpu/xnu-cpu-metal/`。

## 当前主要限制

- 不能作为独立系统启动，只能由 Linux 宿主机托管。
- 4 KiB 宿主机页与 macOS 原生 16 KiB 页差异导致内存密集型与 fork 性能低于原生 VM；`vm16k=1` 可缓解缺页开销。
- 系统盘 OS cryptex 被合并进 System 卷（破坏封条）、AMFI 已打补丁、SIP 放宽；物理内存 carve-out 仍靠启动参数固定；脚本约 30 个且含固定 sleep 与主机相关默认值。
- 仓库不含任何苹果二进制；分发层面需自行解决授权与系统盘来源。
