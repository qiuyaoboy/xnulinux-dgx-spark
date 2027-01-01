# xnulinux 工作工程

本工程用于集中管理与 **xnulinux** 相关的代码、资料、实验记录与任务跟踪。

上游项目：<https://github.com/AFK-surf/xnulinux> —— 将苹果开源的 XNU 内核编译为 Linux 可加载内核模块（`xnu.ko`），在未修改的 arm64 Linux 内核中启动 macOS 用户态，无需 hypervisor 或指令翻译。Linux 侧通过接口模块 `fki.ko` 向 XNU 借用内存、定时器、文件、网络与 GPU。

## 工程结构

```
xnulinux/
├── README.md                   # 本文件：工程总览
├── TASKS.md                    # 任务与跟进清单（含已完成排障记录）
├── DEPLOYMENT_FULL_ZH.md       # 完整部署、macOS 部署与应用配置手册（中文版）
├── DEPLOYMENT_FULL_EN.md       # 同内容全英文版
├── docs/
│   ├── architecture.md         # 架构笔记（xnu.ko / fki.ko / FKI / 启动链路）
│   ├── requirements.md         # 硬件与软件门槛、本机核对结果
│   ├── upstream.md             # 上游源码、脚本与文档索引、快照同步方式
│   ├── deployment-spark.md     # DGX Spark 早期部署记录与最终状态补记
│   └── FreeCAD_GLR_修复说明.md  # FreeCAD 1.1.4 白屏五层根因、PoC 与回退说明
├── scripts/                    # 制盘、切换、扩容、GPU 升级与客体环境脚本（8 个）
├── patches-*.patch             # GPU 桥接层本地补丁
├── experiments/
│   └── freecad-glr/            # FreeCAD GLR 修复 PoC 源码、日志与验证截图
├── xnulinux 部署测试简报/       # 7 页中文简报（聚焦 macOS 部署与应用兼容性，不含 OSWorld 评测内容）
├── upstream/
│   ├── src/                    # 上游 main 分支源码快照（只读参考，勿直接修改）
│   └── xnulinux-main.tar.gz
└── .workbuddy/memory/          # 工程级记忆与约定
```

`upstream/src/` 为上游只读快照，更新请运行 `scripts/sync-upstream.sh`；自己的修改、补丁和实验记录放在本工程的 `docs/`、`scripts/`、`experiments/` 中，避免与上游目录混淆。

## 快速使用

```bash
# 查看本机环境与 xnulinux 要求的差距
bash scripts/check-env.sh

# 更新上游快照（需要网络）
bash scripts/sync-upstream.sh

# 阅读上游核心文档
less upstream/src/README.md
less upstream/src/AGENTS.md
less upstream/src/docs/production.md
```

## 当前状态

- **目标机器 DGX Spark（<SPARK_IP>，GB10 / Ubuntu 24.04 / Linux 7.0.0-1028-nvidia）**：69 个适配补丁、XNU 与 kernel collection、GRUB 参数、`xnulinux.service`、IPSW 27.3 组件、GPU/VNC/NFS/Docker 等主机侧准备均已就绪。
- **macOS 27.3 (26C62) 客体**：由本机 Apple Silicon MacBook 协作制作原始 `mac.img` 母盘并传至 Spark，已扩容至 100 GiB、固定 1920×1080，应用与开发环境、TCC 权限、开机自启与关机回滚备份均已完成。完整步骤见 `DEPLOYMENT_FULL_ZH.md` / `DEPLOYMENT_FULL_EN.md`，简明汇报见 `xnulinux 部署测试简报/`。
- **FreeCAD 1.1.4 兼容性**：GLR 白屏五层故障已定位并通过应用内 `freecad-glr.dylib` + 启动 wrapper 修复，系统 `XnuCpuMetal.bundle` 保持原版；详见 `docs/FreeCAD_GLR_修复说明.md`，源码与验证截图在 `experiments/freecad-glr/`，手册 7.7 节含安装与回退步骤。
- **Apple ID 登录**：网络、时间同步与系统权限已满足，且 `xnulinux-spark` 的 Apple 账户适配补丁（0007 / 0008 / 0022）已应用；需在 GUI 桌面用 `<GUEST_USER>` / `<GUEST_PASSWORD>` 登录并准备二次验证，客体无 Secure Enclave 主要影响 FaceTime / iMessage 等依赖真机证明的服务，详见手册 7.8 节。
- **再次启动复核（2027-01-01）**：`systemctl start xnulinux xnu-vnc` 后客体恢复 `1920×1080 @120Hz`、Chrome CDP 与 VLC HTTP 自启正常；AirPlay Receiver 已持久关闭，`5900` 保持空闲。
- **汇报材料定位**：`xnulinux 部署测试简报/` 仅覆盖 xnulinux 部署 macOS 的情况与客体应用兼容性，不涉及 OSWorld 评测结果；OSWorld 相关报告与 12 页 PPT 位于另一工程 `osworld-xnulinux-eval/`。
- 上游快照：main 分支，文件时间戳 2026-12-25，支持 macOS 27.2.1 / 27.3 kernelcache 路线，GPU DRM 桥接已在 krunkit 与 DGX Spark 上跑通。
- 本仓库不包含、也不分发任何苹果二进制文件；运行所需的 macOS 系统盘与苹果 kexts 需自行从正版安装获取。

## 敏感信息占位符约定

本仓库面向公开/共享发布，文档与脚本中的真实 IP、主机名、本机路径、账户名与密码均已脱敏，按下表替换；实际部署时请按本机环境自行填写，凭据仅保存在本机私有记录中。

| 占位符 | 含义 |
|---|---|
| `<SPARK_IP>` / `<OLD_SPARK_IP>` | DGX Spark 宿主当前 / 历史 IP |
| `<GUEST_IP>` / `<GUEST_GATEWAY_IP>` | macOS 客体 DHCP IP / 网关 |
| `<HOST_USER>` / `<GUEST_USER>` | Spark 宿主登录用户 / macOS 客体登录用户 |
| `<GUEST_PASSWORD>` / `<VLC_HTTP_PASSWORD>` | 客体账户与钥匙串密码 / VLC HTTP 接口密码 |
| `<LOCAL_PROJECT_DIR>` / `<LOCAL_NOTES_DIR>` | 制盘 MacBook 上的工程目录 / 私有笔记目录 |
| `<GUEST_SERIAL>` / `<GUEST_OS_LOADER>` | 客体硬件序列号 / OS Loader 标识 |

保留的 `127.0.0.1`、`0.0.0.0` 为环回/监听地址，不属于敏感信息。

## 致谢：引用的上游与相关工程

本工程是在以下开源项目的基础上完成部署、适配与记录的，谨向各位作者与维护者致谢：

| 工程 | 用途与引用范围 |
|---|---|
| [xnulinux](https://github.com/AFK-surf/xnulinux)（Heyang Zhou / losfair，AFK-surf） | 核心上游：XNU 作为 Linux 内核模块运行、`fki.ko` / `xnu.ko`、内核集合与启动链路、制盘与 GPU 桥接脚本；本工程的部署流程与多数脚本由其派生 |
| [xnulinux-spark](https://github.com/kk1987/xnulinux-spark)（kk1987） | **关键适配来源**：本部署在 Spark 上应用的 69 个补丁（基线 `e5dd545`，`spark` 分支，对应 0001–0069）即出自该工程的 `patches/`，涵盖 DGX Spark / GB10、EL1 FKI、动态 `ZONE_MOVABLE`、GPU 桥接、Blender/Safari 修复及 Apple 账户支持；`fetch-sources.sh` 与各服务模板亦参考其 `host/`、`guest/`、`docs/` |
| [macOS-DroidVM](https://github.com/Droid-VM/macOS-DroidVM) | 交叉编译工具链与部分托管 kexts 的上游来源 |
| [metal2vulkan](https://github.com/steelbrain/metal2vulkan) | Metal → Vulkan 转译桥接的基础实现（`spark` 分支 + 本地宽松 ABI 补丁） |
| [AdrenoMetal](https://github.com/UniXNU/AdrenoMetal) | arm64e PAC 重写与 Metal/Vulkan 边界代码参考 |
| [PureDarwin](https://github.com/PureDarwin/PureDarwin)、[AFK-surf/PureDarwin](https://github.com/AFK-surf/PureDarwin) | 早期基线客体与串口控制台验证参考 |
| [krunkit](https://github.com/containers/krunkit)、[tart](https://github.com/openai/tools/tart) | Apple Silicon 上的虚拟化运行与首块 macOS 系统盘制作工具 |
| Mesa Venus / virglrenderer | DGX Spark 上通过 GB10 GPU 提供 Virtio-GPU Venus 渲染后端 |
| Apple XNU 开源代码、Virtualization.framework、Homebrew | 内核源码、macOS 安装器与客体命令行工具生态（Apple 二进制未随本仓库分发） |

同时感谢 **WorkBuddy** 与 **Hy4.1-Flash** 在本工程部署、排障（GPU 桥接、VNC、TCC 权限、FreeCAD GLR 白屏定位等）、中英文手册整理、简报制作及脱敏核对全过程中提供的协助。

许可证边界：上述工程各自保留原许可证（`xnulinux-spark` 自写部分为 WTFPL，其 `patches/` 沿用上游 xnulinux 的 APSL-2.0 / GPL-2.0-only / MIT / BSD-2-Clause-Patent 等；其余工程见 `docs/upstream.md` 许可证速查表）。本仓库仅存放自行编写的部署文档、脚本、本地补丁与实验记录，不复制或分发上游源码树及苹果专有二进制；引用其成果的权利与署名归原作者所有。
