# 上游资料索引

- 仓库：<https://github.com/AFK-surf/xnulinux>（作者 Heyang Zhou / losfair，AFK-surf，2026-11-20 建仓）
- 本地快照：`upstream/src/`，main 分支，文件时间戳 2026-12-25，`xnulinux-main.tar.gz` 为原始压缩包。
- 同步方式：`bash scripts/sync-upstream.sh`（通过 codeload 下载 tarball；本机 git 走代理访问 GitHub 失败，故采用 HTTP 快照方式）。

## 适配补丁来源

- 仓库：<https://github.com/kk1987/xnulinux-spark>（作者 kk1987），Spark 平台的 xnulinux 补丁与主机/客体配置集。
- 本部署使用的 Spark 主机 `/home/<HOST_USER>/xnulinux/xnulinux-spark-main/patches/` 即该工程的补丁系列：基线 `e5dd545`（`spark` 分支），应用 **69 个补丁**（对应 `0001`–`0069`）；当前上游仓库已继续演进到 96 个补丁，故编号范围以实际部署版本为准。
- 主要内容：DGX Spark / GB10、EL1 FKI、动态 `ZONE_MOVABLE`、NVMe 队列、GPU/Metal 桥接与 Blender/Safari 修复、Apple 账户支持（0007 / 0008 / 0022）、`fetch-sources.sh` 第三方源码拉取以及 `host/`、`guest/`、`docs/` 配置参考。
- 许可证：自写的 `host/`、`guest/`、`docs/` 与 README 为 WTFPL（内核模块与 KWin 补丁除外）；`patches/` 沿用上游 xnulinux 各目录许可证，见该仓库 README 的「Licenses」节。

## 目录与许可证速查

| 上游路径 | 许可证 | 内容 |
|---|---|---|
| `fki-ko/`, `linux/` | GPL-2.0-only | FKI 外树模块（与最小内树 v0 驱动） |
| `xnu-ko/` | APSL-2.0 | `xnu.ko` 加载器与运行 |
| `xnu-patches/` | APSL-2.0 | LINUX64 机器层及对 XNU 的补丁 |
| `kexts/` | APSL-2.0 / BSD-2-Clause-Patent | 托管系统 kexts（部分派生自 macOS-DroidVM） |
| `gpu/` | GPL / MIT | Metal 插件、Venus 驱动、DRM 桥（`xnudrmd`） |
| `scripts/`, `tools/`, `tests/`, `docs/` | GPL-2.0-only | 构建、磁盘、启动、调试工具与文档 |

## 重点文档（本地路径）

- `upstream/src/README.md`：总览、架构图、状态、要求、6 步构建运行流程。
- `upstream/src/AGENTS.md`：仓库开发约束与许可证边界（改动上游时必读）。
- `upstream/src/docs/production.md`：PoC 到生产的权宜之计清单与性能对比。
- `upstream/src/docs/hosted-service.md`：作为托管服务分发时的组成与 kernel kit 布局。
- `upstream/src/docs/free-kc.md`：从 Apple IPSW 获取 kernelcache 并链接 kernel collection。
- `upstream/src/docs/smp.md` / `corecrypto.md` / `display.md` / `m2.md` / `sound.md` / `usb.md`：各子系统专题。
- `upstream/src/tools/dgx-spark/README.md`：DGX Spark 的 virglrenderer / GPU 配置。

## 关键脚本索引

| 脚本 | 运行位置 | 作用 |
|---|---|---|
| `vm-xnu-build.sh` | arm64 Linux | 装工具链并原生编译 XNU |
| `vm-xnu-rebuild.sh` | arm64 Linux | 打补丁、编内核与 kexts、链接 kernel collection |
| `mk-macvm-disk.sh` | Mac | 转换 Apple 安装器制作的 macOS VM 磁盘 |
| `vm-install-fki-service.sh` | arm64 Linux | 配置 `mem=` 与开机加载 `fki.ko`（一次性，需重启） |
| `xnulinux-boot.sh` | arm64 Linux | 编译两模块、起网络/GPU 桥、启动托管系统 |
| `install-service.sh` | arm64 Linux | 注册 `xnulinux.service` |
| `xnu-console.sh`, `tools/hosted/*` | arm64 Linux | 控制台、帧缓冲截图、输入与 WebRTC 串流 |

## 上游约定（仅供阅读/贡献时参考）

提交与 PR 使用英文，标题格式 `{type}({scope}): {description}`；改动需同步更新受影响的 `AGENTS.md` / `README.md` / `docs/`；测试要求确定性（不用 sleep/重试掩盖竞态）；不提交苹果二进制、凭据或个人机器路径。
