# DGX Spark 部署记录（承接另一台电脑的工作）

> 来源：`xnulinux-deployment-notes.md` 与 `make-first-macos-disk.sh`（2026-12-27 从另一台工作电脑迁移整理）。
> 本工程不保存明文密码；SSH / VNC 凭据请查阅原始记录文件，文中以 `<...>` 占位。
> 目标：在 NVIDIA DGX Spark 上通过 xnulinux 运行完整 macOS 27.3 客体，并部署桌面、应用与开发环境。
> **最终状态（2027-01-01）**：本记录保留早期部署过程；完整、权威的最终操作流程与全部脚本请以根目录 `DEPLOYMENT_FULL_ZH.md` / `DEPLOYMENT_FULL_EN.md` 为准。原始母盘已在本机 Apple Silicon MacBook 协作制作完成，客体运行 macOS 27.3 (26C62)、100 GiB、1920×1080，FreeCAD 1.1.4 亦已完成 GLR 适配，Apple ID 登录限制见手册 7.8 节。

## 1. 主机信息与状态总览

| 项目 | 值 |
|---|---|
| DGX Spark IP | `<SPARK_IP>`（2026-12-27 更新的新地址；旧地址 `<OLD_SPARK_IP>` 已失效，更早记录的 `<OLD_SPARK_IP>` 为笔误） |
| 硬件 | NVIDIA DGX Spark GB10，20 核 CPU / 128 GB RAM，NVIDIA GPU |
| 系统 | Ubuntu 24.04 aarch64，内核 `7.0.0-1028-nvidia` |
| 参考目录（Spark 上） | `/home/<HOST_USER>/xnulinux/` 下的 `xnulinux-main`（上游）、`xnulinux-spark-main`（适配补丁集，源自 <https://github.com/kk1987/xnulinux-spark>）、`xnulinux`（实际工作树） |
| 当前客体 | **macOS 27.3（26C62）完整桌面**（2026-12-28 已切换成功），客体 IP `<GUEST_IP>`，SSH 已开启 |
| 最新核验 | 2027-01-01 通过 `<SPARK_IP>` 复核：`xnulinux` / `xnu-vnc` / `spark-desktop-vnc` 均为 active，客体 `<GUEST_IP>` 运行 macOS 27.3 (26C62)、`1920×1080 @120Hz`；`/etc/xnulinux.conf` 已指向 `xnu/slots/A/kc.bin` 与 `/var/lib/xnulinux/mac.img`；`5900` 空闲、AirPlay Receiver 已关闭；关机回滚备份 `/var/lib/xnulinux/backups/rollback-20261230-145607/` 逐字节校验一致 |

## 2. 已完成工作

### 2.1 源码、补丁与 XNU 内核构建

在 `/home/<HOST_USER>/xnulinux/xnulinux` 建立打过补丁的源码树（基线 `e5dd545`，`spark` 分支），应用 `xnulinux-spark-main/patches/` 中 **69 个补丁**（DGX Spark / GB10、EL1 FKI、动态 ZONE_MOVABLE、NVMe 队列等）。

- 执行 `scripts/vm-xnu-build.sh` 编译 `kernel.macho` 与全部原生 kext；安装 `hfsprogs`、`lzfse` 等依赖。
- 生成两套 Kernel Collection 到 `/lib/firmware/xnu/`：`kc-free.bin`（71 MB，PureDarwin 无 Apple 组件）与 `kc.bin`（87 MB，链接 Apple 官方 macOS 27.3 内核缓存 kext）。
- 构建 macOS 27.3 slot A：`/lib/firmware/xnu/slots/A/{kc.bin,kernel.macho}`，由 `scripts/build-slot.sh --kc /var/cache/xnulinux/ipsw/26C62/kernelcache.bin --amfi-platform 27` 生成。

### 2.2 主机内核参数与自启服务

GRUB 片段 `/etc/default/grub.d/99-xnulinux.cfg`：

```bash
GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT kvm-arm.mode=nvhe nokaslr log_buf_len=128M movablecore=48G"
```

已 `update-grub` 并重启生效；`ZONE_MOVABLE` 可用 48 GB，`fki.ko` 与 `xnu.ko` 由 `xnulinux.service` 自动加载。

| 路径 | 作用 |
|---|---|
| `/etc/xnulinux.conf` | 客体配置：FKI 动态 ZONE_MOVABLE、8 客体 CPU、16 GB RAM |
| `/etc/systemd/system/xnulinux.service` + `.d/lan-route.conf` | 托管服务，开机自启 |
| `/etc/sudoers.d/xnulinux` | `<HOST_USER>` 免密 sudo（服务需要） |
| `/etc/udev/rules.d/70-xnu-fb.rules` | framebuffer 设备权限 |
| `/etc/NetworkManager/conf.d/99-xnulinux.conf` | `xnu0` 网桥不接管 |
| `/usr/local/sbin/xnulinux-lan-route` | LAN 路由辅助 |

### 2.3 PureDarwin 客体（历史基线，已被 macOS 27.3 取代）

- 下载 PureDarwin `v2026.12.1` `puredarwin-arm64-virt-minimal`，经 `scripts/puredarwin-root.sh` 与 `scripts/mk-puredarwin-disk.sh` 制作 `/var/lib/xnulinux/pd.img`（4 GB HFS+）。
- 已验证串口控制台：`Darwin puredarwin 25.5.0`、`ProductVersion: 26.5`、`/bin/sh`、`uname -a` / `sw_vers` / `ifconfig -a` / `id` / `echo XNULINUX_GUEST_OK` 正常；`/dev/xnu-fb` 可截图，`xnu0`/dnsmasq 正常。

### 2.4 macOS 27.3 完整桌面的主机侧准备（100% 就绪）

Apple 官方 IPSW 组件（`scripts/ipsw-tool.py fetch --version 27.3` 解密到 `/var/cache/xnulinux/ipsw/26C62/`）：

| 文件 | 大小 | 说明 |
|---|---|---|
| `kernelcache.bin` | 79 MB | Apple 27.3 (26C62) 内核缓存 |
| `os_root.dmg` | 14 GB | 完整 APFS 系统容器 |
| `cryptex_os.dmg` | 2.8 GB | OS cryptex |
| `cryptex_app.dmg` | 52 MB | App cryptex |
| `trustcache-apple.bin` | 436 KB | 静态信任缓存 |

另装 `blacktop/ipsw` v3.1.763 到 `/usr/local/bin/ipsw`。

图形 / GPU / 集成工具：

| 组件 | 路径 / 状态 |
|---|---|
| Metal GPU 插件 | `/opt/xnulinux/dist/XnuCpuMetal.bundle`（273 MB） |
| virglrenderer | 1.3.0 编译成功（GitLab 429 限流后重试成功），提供 GB10 GPU 桥 / Venus |
| `xnu-vnc` | `/usr/local/bin/xnu-vnc` + `xnu-vnc.service`，监听 `0.0.0.0:5903` 读客体 framebuffer，密码文件 `/etc/xnulinux/vnc-password`（5900 已腾出给其他应用） |
| `xnu-nfsd` | `~/.local/bin/xnu-nfsd`（Go 1.27.5，`GOPROXY=https://goproxy.cn,direct` 编译） |
| `xnu-docker` | `~/.local/bin/xnu-docker`（客体直连主机 Docker + GB10 GPU） |
| `mac-gui` / `xnu-sdl-viewer` / `mac-key` | `~/.local/bin/` |
| `xnu-clipd.py` / `xnu-trashd.py` / `xnu-brightnessd.py` | `~/.local/bin/` + `~/.config/systemd/user/` |
| SSH 公钥 | `~/.ssh/id_ed25519`（供客体 Remote Login 使用） |

**客体内部署脚本**：`/home/<HOST_USER>/xnulinux/deploy-guest-env.sh`，待 macOS 27.3 起来后在客体中执行，包含 Xcode CLT、Homebrew、核心开发运行时（git/gh/ripgrep/fzf/python@3.12/node@22/go/rust/gradle/maven/openjdk@21/cmake/postgresql@17/redis/nginx/docker 等）、桌面应用（VS Code、Chrome、Firefox、iTerm2、Rectangle、The Unarchiver、VLC）、包管理器（uv/poetry/pnpm/yarn）以及指向主机 `tcp://<GUEST_GATEWAY_IP>:2375` 的 Docker context。

**后续补充的桌面应用（2026-12-29）**：GIMP 2.10.38（按要求由官方 DMG 安装，已卸载 Homebrew 3.2.8）、LibreOffice 26.8.4、Thunderbird 162.0（另见 Blender 5.3.1）。LibreOffice 因 Homebrew Cask API 缓存的 SHA-256 陈旧，改用官方 DMG 校验后直接安装；Thunderbird 在虚拟 Metal 下需于 profile `user.js` 关闭硬件合成（`layers.acceleration.disabled=true`、`gfx.webrender.all=false`、`gfx.webrender.software=true`）；三款应用均已清除 `com.apple.quarantine`。细节见 `TASKS.md`。

**Python 3 与自动化/数据科学包（2026-12-29）**：统一集成在 OS 自带 `/usr/bin/python3` 3.9.6（CLT），用 `/usr/bin/python3 -m pip install --user` 装到 `~/Library/Python/3.9`：`flask 3.1.3`、`lxml 6.2.1`、`pillow 11.3.0`、`pyautogui 0.9.54`、`pyobjc 11.1`、`pygetwindow 0.0.9`、`oa_atomacos 3.2.0`、`numpy 2.0.2`、`opencv-python 5.1.0.95`。`~/bin/python3` 软链 + `~/.zprofile` PATH 让登录 shell 默认 `python3`/`pip3`/`flask` 均指向 3.9.6。`oa_atomacos` 单独 `--no-deps` 安装以避开其与 macOS 版 `pygetwindow 0.0.9` 的陈旧版本锁冲突（0.0.4 在 macOS 上 import 即失败）。后追加 `pygame 2.6.1`（arm64 wheel，Cocoa 视频驱动实测可用）。细节见 `TASKS.md`。

**Homebrew 命令行工具（2026-12-29）**：`/opt/homebrew/bin/ffmpeg`（9.1_1，含 11 个依赖 bottle）与 `/opt/homebrew/bin/cliclick`（5.1）已安装验证。经 SSH 运行 `cliclick` 的点击/键入动作需先在客体「系统设置 → 隐私与安全性 → 辅助功能」授权对应远程登录/终端进程（SIP 开启，无法直接改 TCC.db）。全局 PATH 已通过 `/etc/paths.d/homebrew`（bin + sbin，覆盖全部用户 login shell）与新增 `/etc/zshenv`（覆盖非登录/SSH 非交互 zsh）打通。另在 `/usr/local/bin`（新建，`root:wheel 755`）提供 5 个全局命令 wrapper：`google-chrome`、`code`、`soffice`、`gimp`、`gimp-console`，转发到对应 `.app` 内可执行文件，`/etc/zshenv` 中 `/usr/local/bin` 优先于 `/opt/homebrew/bin`。OS Python 3.9.6 另装 `pygame 2.6.1`，并已在系统 TCC.db 为 `/usr/bin/python3`（含实际运行的 `com.apple.python3` Python.app bundle）及 SSH 负责进程 `sshd-keygen-wrapper` / `sshd-session` 授予辅助功能、屏幕录制、完全磁盘访问、自动化四项权限（带真实 csreq，重启 tccd 生效；备份 `TCC.db.bak.python3-1798610496`）；同样为 `/opt/homebrew/bin/code`（及 `/usr/local/bin/code`、`com.microsoft.VSCode`、bundle 内 CLI 与主可执行文件）和 `com.apple.Terminal` 授予四项权限（备份 `TCC.db.bak.code-1798613308`）。客体 AirPlay Receiver（`com.apple.AirPlayReceiverLaunchAgent`，原监听 `*:5000`）已通过 launchctl disable + bootout 与 `AirPlayReceiverEnabled=false` 持久关闭。另配置：Chrome CDP（`google-chrome` wrapper 自动加 `--remote-debugging-port=9222` 与独立 `--user-data-dir`，LaunchAgent 自启）、VLC HTTP（`org.videolan.vlc/vlcrc` 配 `extraintf=http` / `http-password=<VLC_HTTP_PASSWORD>` / 8080，LaunchAgent `KeepAlive=true` 自启）、VS Code 关闭 Workspace Trust 并安装 `eval-0.0.1.vsix`（`undefined_publisher.eval@0.0.1`，来自 HuggingFace `xlangai/ubuntu_osworld_file_cache` 的 `vscodeEvalExtension.zip`）、LibreOffice 默认保存为 `.docx/.xlsx/.pptx`、从同一数据集安装 `fonts_20250608_fixed.zip`（505 个 ttf/otf 解压至 `~/Library/Fonts` 并扁平化，CoreText 与 fontconfig 均验证可用）。细节见 `TASKS.md`。

### 2.5 交互式客体 shell（VNC 可见）

`xnu-vnc`（当时 5900，现 5903）空白是因为当时客体是 PureDarwin 最小控制台（无 WindowServer，`/dev/xnu-fb` 无画面）。为此部署了图形化交互 shell：

- `~/.local/bin/xnu-shell`：过滤 `journalctl -k -f` 中的 `fki: darwin console:` 输出到屏幕，键盘输入写入 `/dev/xnu-chan0`，带本地回显与 `puredarwin# ` 提示符。
- `xnu-shell-vnc.service`：用户级 systemd，`Xvfb :99` + `xterm`（运行 `xnu-shell`）+ `x11vnc` 前台托管，监听 `127.0.0.1:5902`（5903/5901 已分配给两个正式桌面）。
- 关键坑：`x11vnc` 用 `-rfbport`（**不支持 `-port`**），且 IPv6 默认仍监听 5900，需配 `-rfbportv6 5902 -no6` 才能避开 5900；密码文件权限需对运行用户可读。

## 3. 当前访问方式

| 入口 | 地址 / 命令 | 说明 |
|---|---|---|
| 主机 SSH | `ssh -i ~/.ssh/id_ed25519_xnulinux <HOST_USER>@<SPARK_IP>` | Ubuntu 宿主（已配免密） |
| **xnulinux macOS 桌面 VNC** | `<SPARK_IP>:5903` | `xnu-vnc.service` 监听 `0.0.0.0:5903`，直读 `/dev/xnu-fb` 并注入输入；密码文件 `/etc/xnulinux/vnc-password`。5900 已保留给其他应用 |
| **Spark Ubuntu 桌面 VNC** | `<SPARK_IP>:5901` | `spark-desktop-vnc.service` 通过 `/usr/local/bin/spark-desktop-vnc` 动态发现 `<HOST_USER>` 用户的 Xorg 显示并共享 GNOME 桌面，密码文件 `/etc/xnulinux/vnc-ubuntu-pass` |
| 客体 shell（命令行） | 登录后执行 `xnu-shell`，或 `ssh -i ~/.ssh/id_ed25519 <GUEST_USER>@<GUEST_IP>` | 经 `/dev/xnu-chan0` 控制台或客体 sshd |
| 客体 shell（图形） | `127.0.0.1:5902`（仅 Spark 本机） | Xvfb `:99` 的 `xnu-shell-vnc`，不是 macOS 桌面 |
| Spark 本机图形 | `mac-gui`（直读 `/dev/xnu-fb`，比 VNC 更流畅）；`MAC_GUI_VNC=1 mac-gui` 走 VNC | `~/.local/bin/mac-gui` |

### 从外部 Mac 用 VNC 访问两个桌面

两个端口均使用经典 VNC Authentication（RFB 安全类型 2，无 TLS），密码同为 `/etc/xnulinux/vnc-password` 中的明文（8 字符，DES 截断）。

- **macOS 客体**：VNC 客户端连 `<SPARK_IP>:5903`，或 `open vnc://<SPARK_IP>:5903`（5900 已留给其他应用）
- **Spark Ubuntu 桌面**：VNC 客户端连 `<SPARK_IP>::5901`（RealVNC Viewer 单冒号 `:1` 亦可，等价 5901）
- RealVNC Viewer 7.x 需在 **File → Preferences → Expert** 将 `Encryption` 设为 `Server` 或 `PreferOff`，否则默认 `AlwaysMaximum` 会报 `No matching security types`；出现未加密提示选继续。
- 更安全的可选方式：只把 `xnu-vnc.service` 改回 `-listen 127.0.0.1` 并走 SSH 隧道 `ssh -N -L 5903:127.0.0.1:5903 -i ~/.ssh/id_ed25519_xnulinux <HOST_USER>@<SPARK_IP>`。

**开机自启保障**：`xnulinux.service`（拉起 `WantedBy=xnulinux.service` 的 `xnu-vnc.service`）与 `spark-desktop-vnc.service` 均在 `multi-user.target` 中 enabled；`/etc/gdm3/custom.conf` 已开启 `AutomaticLoginEnable=true` / `AutomaticLogin=<HOST_USER>`（原文件备份 `custom.conf.bak.xnulinux-autologin`），确保开机后 GNOME 的 Xorg 会话自动就绪。`/usr/local/bin/spark-desktop-vnc` 动态查找 `<HOST_USER>` 用户拥有的 X11 socket 并用 `xdpyinfo` 探活，不依赖固定的 `:1` 显示号；实测重启后 GDM 分配 `:0`，VNC 端口自动恢复且认证通过（2026-12-29 起 macOS 桌面由 5900 调整为 5903，Ubuntu 桌面仍为 5901）。

注意：`xnu-vnc` 启动参数含 `-swap-alt-cmd`（Option/Command 互换）；若黑屏，检查 `systemctl is-active xnulinux xnu-vnc spark-desktop-vnc` 并按需重启对应服务。

### 显示分辨率（1920×1080）

`xnu.ko` 默认 `fb_width=1280 fb_height=800`，且 `fb_max_width/height` 默认不超过启动分辨率，所以运行时写 `/sys/module/xnu/parameters/fb_mode` 也会被上限拦住。已在 `/etc/xnulinux.conf` 追加（原配置备份为 `/etc/xnulinux.conf.bak.1920x1080`）：

```
XNU_ARGS="fb_width=1920 fb_height=1080 fb_max_width=1920 fb_max_height=1080"
```

`sudo systemctl restart xnulinux` 后，`xnu-vnc` 重启即报告 `1920x1080 on 127.0.0.1:5900`，客体 `system_profiler SPDisplaysDataType` 显示 `1920 x 1080 @ 120.00Hz`，framebuffer dump 为 8,294,416 字节（1920×1080×4 + 16）。后续如需其他分辨率，改 `fb_width`/`fb_height` 与 `fb_max_width`/`fb_max_height` 后重启 `xnulinux`；若只需在已预留上限内切换，可直接 `echo 1920x1080 | sudo tee /sys/module/xnu/parameters/fb_mode`（详见上游 `docs/display.md`）。

## 4. 首块 macOS 27.3 系统盘（已在本机 MacBook 制作完成）

xnulinux 不含任何 Apple 二进制。完整 macOS 客体所需的第一块 APFS 系统盘（`mac.img` / `mac.conf` / `trustcache.bin`）必须由 **Apple 安装器在 Apple Silicon Mac 上通过 Virtualization.framework（`tart`）** 安装生成，再由 `scripts/mk-macvm-disk.sh` 合并 OS cryptex、创建 Data 卷与自动登录用户、提取静态信任缓存。

- 一旦拿到第一块盘，之后所有新盘都可由 `xnulinux-mkimage` 在这台 Linux 主机上从 IPSW 全自动产出，**不再需要任何 Mac**。
- DGX Spark（ARM Linux）无法运行 Apple 安装器；此前那台 Intel Mac（`MacBookPro15,2`）也不支持 Apple Silicon 客体。
- 宿主 macOS 版本坑：26.5.1/26.6 + Xcode 27 beta 时期 `VZMacOSInstaller` 从 27 IPSW 恢复会卡在 77–78%；**26.7 + Xcode 27.0 或 macOS 27 宿主已修复**。
- 首盘制作不走云上通道，统一在**当前这台 Apple Silicon MacBook** 上交互完成，再由本机 `scp` 上传至 Spark；后续新盘才可在 Linux 侧由 `xnulinux-mkimage` 从 IPSW 自动生成。

### 本机（当前工作 Mac）已完成首盘制作

当前 Mac 为 **Apple Silicon arm64 / macOS 26.7.4 / 24 GB 内存 / 859 GB 可用磁盘**，属于已修复 `VZMacOSInstaller` 77–78% 卡死的版本。Xcode / CLT、Homebrew 与 `tart` 已安装，已在本地交互终端执行 `XNU_SRC="$PWD/upstream/src" bash scripts/make-first-macos-disk.sh` 产出 `mac.img`（47 GB）、`mac.conf`、`trustcache.bin`（18577 条）并传至 Spark；详见 `docs/requirements.md`、`TASKS.md` 与 `DEPLOYMENT_FULL_ZH.md` 第 4 章。

## 5. 首块系统盘制作脚本

工程内副本：`scripts/make-first-macos-disk.sh`（从另一台电脑原样迁移，已过 `bash -n`）。在 Apple Silicon Mac 上运行：

```bash
XNU_SRC="$PWD/upstream/src" bash scripts/make-first-macos-disk.sh
```

流程：
1. 前置检查：普通用户运行、arm64、sudo 凭据（`sudo -v` 交互输入一次密码后后台定时续期）、可用磁盘 ≥ 100 GB（建议 150 GB）、headless `login.keychain` 解锁
2. 安装 Homebrew 与 `tart`
3. 克隆 xnulinux 上游源码、下载 `XnuCpuMetal.bundle`（`v2026.12.8` release）
4. 下载官方 `UniversalMac_27.3_26C62_Restore.ipsw`（约 15 GB，支持 `IPSW=<本地路径>` 复用）
5. `tart create xnumac-27.3 --from-ipsw "$IPSW"` 用 Apple 安装器安装 macOS 27.3
6. 调用 `scripts/mk-macvm-disk.sh` 产出 `mac.img` / `mac.conf` / `trustcache.bin`
7. 输出 `scp` 命令（默认目标 `<HOST_USER>@<SPARK_IP>:/var/lib/xnulinux/`）

可选环境变量：`W`（工作目录，默认 `$HOME/xnulinux-first-disk`）、`OUT`（产物目录）、`IPSW`（本地 IPSW 路径）、`SUDO_PASS`、`XNU_SRC`（指定已有的上游源码树，可设为工程内 `upstream/src` 以跳过 `git clone`）。
注意：macOS 默认不引入 `/etc/sudoers.d`，脚本不再写免密 sudoers 文件；非交互环境可用 `SUDO_PASS` 通过 `sudo -S -v` 获取凭据。若此前生成过 `/etc/sudoers.d/xnulinux-mkdisk`，可删除。

## 6. 拿到首块盘后的切换步骤

本机已配置到 Spark 的免密 SSH（私钥 `~/.ssh/id_ed25519_xnulinux`），可直接：

```bash
scp -i ~/.ssh/id_ed25519_xnulinux mac.img mac.conf trustcache.bin <HOST_USER>@<SPARK_IP>:/var/lib/xnulinux/
```

在 DGX Spark 上运行本工程提供的切换脚本（自动备份 `/etc/xnulinux.conf`、安装 `trustcache-mac.bin`、更新 `IMAGE`/`DISK`/`MAC_CONF`/`TRUSTCACHE`/`GPU` 并重启服务）：

```bash
sudo bash scripts/deploy-switch-to-macos.sh
```

手工步骤等价说明：
1. `mac.conf` 中的 `ROOT_UUID` / `BOOT_UUID` 由 `mk-macvm-disk.sh` 写入，直接由 `MAC_CONF` 指向即可，无需手填到 `/etc/xnulinux.conf`。
2. 内核集合切到 slot A 的 Apple 27.3 版本（`IMAGE=xnu/slots/A/kc.bin`）。
3. `sudo systemctl restart xnulinux`
4. 验证：`systemctl status xnulinux`、`sudo journalctl -u xnulinux -n 30 --no-pager`、`sudo journalctl -k --no-pager | grep "darwin console:" | tail -20`；VNC 连 `<SPARK_IP>:5903` 应出现 macOS 27.3 桌面。
5. 确认桌面与 SSH 可用后，在客体执行 `bash /home/<HOST_USER>/xnulinux/deploy-guest-env.sh`。
6. 如需 GB10 GPU 加速，确认 `virglrenderer` 与 `XnuCpuMetal.bundle` 已就位，在 `/etc/xnulinux.conf` 设 `GPU=auto` 后重启 `xnulinux`。

### 实际切换记录（2026-12-28）

1. 首盘在 Apple Silicon Mac（macOS 26.7.5 + Xcode 27.3 + tart 2.43.0）上制作；`mac.img` 47 GB，`mac.conf` 的 `ROOT_UUID=5230803D-A078-4430-A3B7-9963AC144538`、`BOOT_UUID=EB420AFC-39AD-4CA9-B9AB-226DAED7CC43`。
2. 三份产物传到 `/var/lib/xnulinux/`；在 Spark 编译 `gpu/xnu-drm/xnudrmd`（virglrenderer 1.3.0），运行 `scripts/deploy-switch-to-macos.sh`。
3. 关键修正：`TRUSTCACHE` 必须写 `xnu/trustcache-mac.bin`（内核走 `request_firmware()`，绝对路径会 `-ENOENT`）；slot A 用 `XNU_ASSERTIONS=0` 重建（旧断言 `cpu_signal_handler_internal` 中 `cpu_flags & 0x3000` 竞态），原带断言版本备份在 `/lib/firmware/xnu/slots/A.assert`。
4. 客体从 `Macintosh HD` 引导至登录桌面，DHCP 分配 `<GUEST_IP>`。通过 `/dev/xnu-chan0` 控制台执行 `launchctl bootstrap system /System/Library/LaunchDaemons/ssh.plist` 开启 sshd，并把 Spark 的 `~/.ssh/id_ed25519.pub` 写入 `/Users/<GUEST_USER>/.ssh/authorized_keys`。
5. 桌面画面：`xnu-vnc` 当时监听 `0.0.0.0:5900`，后于 2026-12-29 迁至 `0.0.0.0:5903` 以腾出 5900，外部 Mac 现应连 `<SPARK_IP>:5903`；也可用 `fb2png.py /var/tmp/xnu-fb.raw out.png` 抓帧。
6. 客体 APFS 容器最初 44.1 GB、仅 10.8 GB 可用；已用 `scripts/expand-guest-disk.sh` 把 `mac.img` 扩到 100 GiB、把 P3 RecoveryOSContainer 搬到盘尾留出间隙，再在客体执行 `diskutil apfs resizeContainer disk0s2 0`，现容器 101.5 GB、可用 64 GiB。
7. 客体开发环境前置与结果：客体的 `/etc/sudoers` 含 `#includedir /private/etc/sudoers.d`，通过 `/dev/xnu-chan0` root 控制台写入 `/etc/sudoers.d/xnu-nopasswd`（`<GUEST_USER> ALL=(ALL) NOPASSWD:ALL`，`visudo -cf` 校验）以支持 Homebrew 安装；CLT 用 `sudo softwareupdate --install "Command Line Tools for Xcode 27.3-27.3" --agree-to-license` 非交互安装（clang 21 / 27.3）。注意 `/dev/xnu-chan0` 单行命令长度有限，长命令应先写成脚本再由控制台短命令执行。工程内 `scripts/deploy-guest-env.sh` 已修正 `rust-up`→`rustup`、自动安装 CLT/Rust stable 并写 `~/.zprofile` PATH；最终客体安装 90 个 formula、7 个 cask（VS Code / Chrome / Firefox / iTerm2 / Rectangle / The Unarchiver / VLC），Docker context 切到 `linux-host`（`tcp://<GUEST_GATEWAY_IP>:2375`），根卷剩余 54 GiB。

## 7. 排错与复核速查

主机恢复可达后一键复核：

```bash
ssh <HOST_USER>@<SPARK_IP> 'cat /proc/cmdline; systemctl is-active xnulinux xnu-vnc spark-desktop-vnc; \
  systemctl --user is-active xnu-shell-vnc.service; \
  ss -ltnp | grep -E "5901|5902|5903"; \
  lsmod | grep -E "^(fki|xnu) "; \
  ls -lh /lib/firmware/xnu/ /lib/firmware/xnu/slots/A/ /var/cache/xnulinux/ipsw/26C62/'
```

| 现象 | 原因 / 处理 |
|---|---|
| `xnu-vnc`（5903）空白 | 客体无 WindowServer（PureDarwin 阶段正常）；待 macOS 桌面启动后 5903 才有画面，或用 Spark 本机 `127.0.0.1:5902` 的 `xnu-shell-vnc` 看内核控制台 |
| `x11vnc` 反复退出 | 使用了不支持的 `-port`；应写 `-rfbport <v4> -rfbportv6 <v6>`；检查密码文件权限与 MIT-SHM（必要时 `-noshm`） |
| IPSW 下载到根目录 | `make-first-macos-disk.sh` 中 `$W` 必须在 `$IPSW` 之前定义（已修正） |
| `Error: startupizer: Cask 'startupizer' has been disabled because it is discontinued upstream! It was disabled on 2026-01-05.` | `startupizer` 是已停产的登录项管理工具，与 xnulinux 无关；来自个人 Brewfile / dotfiles 或旧 `brew install` 列表。用 `grep -rni startupizer ~/.Brewfile ~/Brewfile ~/.zshrc ~/.zprofile` 找到并删除对应行，必要时 `brew uninstall --cask startupizer` 后重跑 |
| `Volume Preboot on diskNs2 failed to unmount: dissented by PID ... (/Applications/Microsoft Defender.app/.../dlp_agent)` | Defender 的 DLP 代理持有 Preboot 卷，普通 `diskutil unmount` 失败触发上游脚本退出并删除 stage 目录（含刚生成的 `mac.img`）。所有写入已 `sync`，`make-first-macos-disk.sh` 现在复制脚本到临时目录并将 4 处卸载改为 `diskutil unmount force`，不改上游只读快照；重跑会复用已装好的 `~/.tart/vms/xnumac-27.3/disk.img`，无需重装 macOS |
| `Installing OS... 0%` 后报 `A software update is required to complete the installation. Installation requires a software update.`（`VZError.Code.installationRequiresUpdate`） | 宿主虽装了 Xcode 27.x 但未首次启动、未完成组件安装，Virtualization.framework 缺少 macOS 27 恢复支持。执行 `open -a Xcode` 完成首次启动/附加组件安装（必要时 `sudo xcodebuild -runFirstLaunch`），重启后再用同一份 IPSW 重跑；脚本已加入前置检查 |
| `tart` 装 27 IPSW 卡在 77–78% | 宿主需 macOS 26.7 + Xcode 27.0 或 macOS 27 |
| `brew install tart` 报找不到公式 / `depends_on :macos is disabled` / 要求 tap trust | tart 已迁出 homebrew-core，改用 `brew install openai/tools/tart`；Homebrew 6.0+ 先 `brew trust --formula openai/tools/tart openai/tools/softnet`，并设 `HOMEBREW_NO_ASK=1` 关闭交互确认（脚本已处理） |
| `SecKeychainUnlock login.keychain: The user name or passphrase you entered is not correct` | 原脚本用空密码解锁真实登录钥匙串；交互式登录 Mac 上钥匙串已解锁，现改为先检测解锁状态，仅 headless 时创建空密码专用 `xnulinux-headless.keychain-db` |
| Homebrew 报 `Don't run this as root!` | 脚本不能以 `sudo` 启动；必须以普通用户运行，需要提权时由脚本内部 `sudo -v` 交互输入一次密码 |
| `sudo -n true` / `免密 sudo 配置失败` | 先确认 `sudo -v` 后 `sudo -n true` 是否成功；若 macOS 设置了 `timestamp_timeout=0`（sudo 凭据不缓存），需临时 `sudo visudo` 添加 `<user> ALL=(ALL) NOPASSWD:ALL`，验证 `sudo -n true` 后重跑，制盘完成后删除该行 |
| `allocate-hosts` 报 Insufficient capacity | 物理库存不足；`describe-instance-type-offerings` 不代表实时库存 |
| 客体串口无回显 | `/dev/xnu-chan0` 无 tty echo；用 `xnu-shell`（自带本地回显）或从 `journalctl -k` 读 `darwin console:` |
| 客体 Homebrew 报 `Insufficient permissions to install Homebrew to "/opt/homebrew"` | 客体 `<GUEST_USER>` 用户无免密 sudo；经 `/dev/xnu-chan0` root 控制台写 `/etc/sudoers.d/xnu-nopasswd` 并 `visudo -cf` 校验；单行命令过长会被控制台截断，先写脚本再 `sh /Users/<GUEST_USER>/<script>.sh` |
| 客体 `xcode-select --install` 只弹窗不安装 | 用 `softwareupdate --list --all` 找到 `Command Line Tools for Xcode 27.3-27.3`，执行 `sudo softwareupdate --install "Command Line Tools for Xcode 27.3-27.3" --agree-to-license` 非交互安装 |
| `brew install` 报 `No available formula with the name "rust-up"` | 公式名笔误，应为 `rustup`；脚本中的 `|| true` 会静默吞掉整批安装失败，已改为显式 WARNING。Homebrew 的 rustup 只链接 `rustup`，需补 `~/.cargo/bin` 代理与 `rustup default stable` |

## 8. 关键文件索引

**DGX Spark（`<SPARK_IP>`）**
- `/home/<HOST_USER>/xnulinux/xnulinux` —— 69 个补丁的源码树（`spark` 分支，基线 `e5dd545`）
- `/home/<HOST_USER>/xnulinux/xnulinux-spark-main` —— DGX Spark 适配补丁与主机配置参考，上游 <https://github.com/kk1987/xnulinux-spark>（致谢见根目录 `README.md`）
- `/home/<HOST_USER>/xnulinux/xnulinux-main` —— 上游原始项目参考
- `/home/<HOST_USER>/xnulinux/deploy-guest-env.sh` —— 客体开发环境一键脚本
- `/home/<HOST_USER>/xnulinux/prepare*.log`、`build*.log` —— 各阶段构建日志
- `/home/<HOST_USER>/.local/bin/xnu-shell`、`xnu-shell-vnc` —— 客体交互 shell 与 VNC 启动器
- `/etc/xnulinux.conf`、`/etc/default/grub.d/99-xnulinux.cfg`
- `/lib/firmware/xnu/`、`/lib/firmware/xnu/slots/A/`
- `/var/cache/xnulinux/ipsw/26C62/`、`/var/lib/xnulinux/pd.img`（历史 PureDarwin 基线盘，不再作为当前客体；当前客体盘为 `/var/lib/xnulinux/mac.img`）

**本机新增**
- `~/.ssh/id_ed25519_xnulinux`（本机到 Spark 的免密 SSH 私钥，公钥已写入 Spark 的 `~/.ssh/authorized_keys`）

**原始记录（另一台电脑）**
- `<LOCAL_NOTES_DIR>/xnulinux-deployment-notes.md`（含访问凭据，未在本工程复制明文）
- `<LOCAL_NOTES_DIR>/make-first-macos-disk.sh`（已复制到本工程 `scripts/`）

## 9. 2027-01-01 再次启动复核与开放问题

- **再次启动复核**：关机备份之后执行 `sudo systemctl start xnulinux xnu-vnc`，`xnulinux` / `xnu-vnc` / `spark-desktop-vnc` 均为 active；客体 DHCP `<GUEST_IP>`、macOS 27.3 (26C62)、`1920 × 1080 @ 120 Hz`、`com.apple.WindowServer` 运行中；Chrome CDP 与 VLC HTTP LaunchAgent 自启正常；AirPlay Receiver 未启动，`5900` 无监听。
- **端口最终分配**：`5900` 空闲、`5901` Ubuntu 桌面、`5902` 仅本机回环控制台、`5903` macOS 桌面；`5900` 释放与 AirPlay 关闭均已通过 `DEPLOYMENT_FULL_ZH.md` 第 8 章及服务配置持久化。
- **FreeCAD 1.1.4**：已完成应用内 GLR 渲染适配，详见 `docs/FreeCAD_GLR_修复说明.md`；系统 `XnuCpuMetal.bundle` 保持原版。
- **Apple ID 登录（开放问题）**：网络、时间同步、GUI 自动登录与钥匙串已就绪；SSH 会话下 `login.keychain-db` 未解锁，必须在 `5903` 桌面图形会话中登录并准备二次验证。客体硬件身份为 `VirtualMac2,1` / 序列号 `<GUEST_SERIAL>` / `Cortex-X925` / OS Loader `<GUEST_OS_LOADER>`，`ioreg` 无 Secure Enclave，设备真实性验证可能被 Apple 服务端拒绝；邮件可用 Thunderbird IMAP/SMTP 替代。详见 `DEPLOYMENT_FULL_ZH.md` 7.8 节。
- **汇报材料边界**：`xnulinux 部署测试简报/` 仅讲 macOS 部署与客体应用兼容性；OSWorld 测试报告与 PPT 属于 `osworld-xnulinux-eval` 工程，两者不要混用口径。
