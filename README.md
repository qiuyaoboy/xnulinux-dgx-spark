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

- **目标机器 DGX Spark（10.23.174.238，GB10 / Ubuntu 24.04 / Linux 7.0.0-1028-nvidia）**：69 个适配补丁、XNU 与 kernel collection、GRUB 参数、`xnulinux.service`、IPSW 27.3 组件、GPU/VNC/NFS/Docker 等主机侧准备均已就绪。
- **macOS 27.3 (26C62) 客体**：由本机 Apple Silicon MacBook 协作制作原始 `mac.img` 母盘并传至 Spark，已扩容至 100 GiB、固定 1920×1080，应用与开发环境、TCC 权限、开机自启与关机回滚备份均已完成。完整步骤见 `DEPLOYMENT_FULL_ZH.md` / `DEPLOYMENT_FULL_EN.md`，简明汇报见 `xnulinux 部署测试简报/`。
- **FreeCAD 1.1.4 兼容性**：GLR 白屏五层故障已定位并通过应用内 `freecad-glr.dylib` + 启动 wrapper 修复，系统 `XnuCpuMetal.bundle` 保持原版；详见 `docs/FreeCAD_GLR_修复说明.md`，源码与验证截图在 `experiments/freecad-glr/`，手册 7.7 节含安装与回退步骤。
- **Apple ID 登录**：网络、时间同步与系统权限已满足，需在 GUI 桌面用 `xnu` / `xnulinux` 登录并准备二次验证；客体无 Secure Enclave，设备真实性验证可能被 Apple 服务端拒绝，详见手册 7.8 节。
- **再次启动复核（2027-01-01）**：`systemctl start xnulinux xnu-vnc` 后客体恢复 `1920×1080 @120Hz`、Chrome CDP 与 VLC HTTP 自启正常；AirPlay Receiver 已持久关闭，`5900` 保持空闲。
- **汇报材料定位**：`xnulinux 部署测试简报/` 仅覆盖 xnulinux 部署 macOS 的情况与客体应用兼容性，不涉及 OSWorld 评测结果；OSWorld 相关报告与 12 页 PPT 位于另一工程 `osworld-xnulinux-eval/`。
- 上游快照：main 分支，文件时间戳 2026-12-25，支持 macOS 27.2.1 / 27.3 kernelcache 路线，GPU DRM 桥接已在 krunkit 与 DGX Spark 上跑通。
- 本仓库不包含、也不分发任何苹果二进制文件；运行所需的 macOS 系统盘与苹果 kexts 需自行从正版安装获取。
