# 环境要求与本机核对

## 上游要求（2026-12-25 快照）

### 宿主机（arm64 Linux）

| 项 | 要求 |
|---|---|
| 架构 | arm64，EL1（不支持 x86_64） |
| CPU 特性 | 硬件指针认证 PAC（`FEAT_PAuth`）；禁止 EL2/VHE 下的 host |
| 页大小 / 地址 | 4 KiB 页、48-bit 虚拟地址；关闭 52-bit 寻址（`TCR_EL1.DS` / `FEAT_LPA2`）与 stage 1 permission indirection（`TCR2_EL1.PIE`） |
| 内存 | ≥ 16 GB，其中约 8 GB 预留给托管 XNU |
| 内核 | 发行版原生 arm64 内核，4 KiB 页；需针对运行中的内核编译 `fki.ko` 与 `xnu.ko` |
| 已验证平台 | Apple Silicon Mac（M1+）上的 arm64 Linux VM（krunkit / tart，1–6 托管 CPU）；裸机 NVIDIA DGX Spark（Ubuntu 24.04.5 LTS aarch64, Linux 7.0.0-1025-nvidia，4 CPU / 8 GiB） |

### 首盘制作机（Apple Silicon Mac）与自有材料

- Apple Silicon（arm64）Mac，安装 Xcode / Command Line Tools、Homebrew、`tart`，可用磁盘 ≥ 100 GB（建议 150 GB）。
- 宿主 macOS 版本：26.5.1/26.6 + Xcode 27 beta 时期 `VZMacOSInstaller` 恢复 27 IPSW 会卡在 77–78%；**26.7 + Xcode 27.0 或 macOS 27 已修复**。
- 自备 macOS 27.3 官方 IPSW（`UniversalMac_27.3_26C62_Restore.ipsw`）、Apple Virtualization VM 磁盘（以及 macOS 27.3 kernelcache / IPSW 用于链接 kernel collection）。仓库与 release 均不含苹果二进制。
- 首块盘一旦由 Apple 安装器生成，后续新盘可在 Linux 主机上从 IPSW 自动产出，无需再用 Mac。

## 本机初始核对（2026-12-27，历史状态）

- 主机：macOS 26.7.4（arm64，Apple Silicon），24 GB 内存，859 GB 可用磁盘，**非 arm64 Linux 宿主机**。
- 命令行工具：当时 `xcode-select` 提示未安装 Xcode Command Line Tools；Homebrew 与 `tart` 未安装。
- 结论：
  - **可作为首盘制作机**：macOS 26.7.4 属于已修复 `VZMacOSInstaller` 77–78% 卡死的版本，磁盘空间充足；装好 CLT + Homebrew + `tart` 后即可运行 `scripts/make-first-macos-disk.sh`。
  - **不可作为托管宿主机**：实际构建 `fki.ko`/`xnu.ko` 与启动托管 macOS 需 arm64 Linux 环境（目标为 DGX Spark `10.23.174.238`，或本机上用 krunkit 跑 arm64 Linux VM）。

## 本机最终核对（2027-01-01）

- 已在当前 Apple Silicon MacBook 上完成 Xcode / CLT、Homebrew 与 `tart` 安装，并通过 `scripts/make-first-macos-disk.sh` 协作制作原始 `mac.img` 母盘（47 GB，后扩容至 100 GiB）传至 Spark；详见 `DEPLOYMENT_FULL_ZH.md` 第 4 章。
- 母盘制作过程中排障要点：交互式登录钥匙串已解锁、管理员凭据通过 `SUDO_PASS` 缓存、禁用 `startupizer`、Xcode 首次启动、Defender `dlp_agent` 持有 Preboot 卷需 `diskutil unmount force`、宿主需 26.7 + Xcode 27.0 或 macOS 27 以避免 77–78% 卡死。
- 本机当前角色：SSH / RealVNC 客户端与传盘机，不再承担内核模块编译；`bash scripts/check-env.sh` 可用于复核环境。

运行 `bash scripts/check-env.sh` 可随时重新核对。
