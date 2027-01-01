# xnulinux 任务跟踪

> 2026-12-27 已承接另一台电脑的 DGX Spark 部署记录，详见 `docs/deployment-spark.md`。

## 当前主线：打通 macOS 27.3 完整桌面

- [x] **复核 DGX Spark 可达性（2026-12-27 初始状态）**：新地址 `<SPARK_IP>`（SSH 22 开放），`xnulinux`、`xnu-vnc`、`xnu-shell-vnc` 均 active，`xnu`/`fki` 已加载；固件与 IPSW 26C62 组件完整，当时配置仍指向 PureDarwin，无旧 IP 残留（现已切换到 macOS 27.3）
- [x] **配置本机到 Spark 的 SSH 免密**：已安装专用公钥 `~/.ssh/id_ed25519_xnulinux.pub` 到 `<HOST_USER>@<SPARK_IP>`
- [x] **准备切换脚本**：`scripts/deploy-switch-to-macos.sh`（校验产物/备份 conf/安装 trustcache/更新配置/重启服务）
- [x] **在本机终端制作首块 macOS 27.3 系统盘**：产出 `mac.img`（47 GB）、`mac.conf`、`trustcache.bin`（18577 条）；ROOT_UUID=`5230803D-A078-4430-A3B7-9963AC144538`，BOOT_UUID=`EB420AFC-39AD-4CA9-B9AB-226DAED7CC43`
- [x] **传盘到 DGX Spark**：三份产物已位于 `/var/lib/xnulinux/`
- [x] **切换客体配置**：`/etc/xnulinux.conf` 已切到 `IMAGE=xnu/slots/A/kc.bin`、`TRUSTCACHE=xnu/trustcache-mac.bin`、`DISK=/var/lib/xnulinux/mac.img`、`MAC_CONF=/var/lib/xnulinux/mac.conf`、`GPU=auto`
- [x] **重启并验证**：slot A 以 `XNU_ASSERTIONS=0` 重建以规避 `cpu_signal_handler_internal` 断言竞态；客体从 `Macintosh HD` 引导，DHCP `<GUEST_IP>`，SSH 已开启（Spark 公钥已授权），framebuffer 截图确认 **macOS 27.3（26C62）完整桌面运行中**
- [x] **扩容客体磁盘**：`scripts/expand-guest-disk.sh` 将 `mac.img` 扩到 100 GiB，Recovery 分区搬到盘尾，客体执行 `diskutil apfs resizeContainer disk0s2 0` 后 APFS 容器 101.5 GB、可用 64 GiB
- [x] **客体内部署开发环境**：已补客体免密 sudo、非交互安装 CLT 27.3、`scripts/deploy-guest-env.sh` 修正 `rust-up`→`rustup` 并补齐 Rust/PATH；客体共装 90 个 formula + 7 个 cask（VS Code、Chrome、Firefox、iTerm2、Rectangle、The Unarchiver、VLC），Docker context 指向 `linux-host`，剩余 54 GiB
- [ ] **长期项**：梳理上游 `docs/production.md` 中的权宜之计（cryptex 合并、AMFI/SIP 放宽、4K 页、carve-out 固定）

### 已修复：Safari 启动崩溃 / GPU 插件更新（2026-12-28）

客体 Safari 27.3 启动即 `EXC_CRASH / SIGABRT`（4 份崩溃日志栈完全相同）：
`abort → MTLReleaseAssertionFailure → GLDDeviceRec::initWithDisplayMask + 2484 → gldCreateDevice → CGLQueryRendererInfo → WebCore::collectScreenPropertiesExceptForHDRState`。
统一日志给出关键行 `(AppleMetalOpenGLRenderer) Unknown GPU!!`，对应 `initWithDisplayMask` 第 405 行断言。

根因：`XnuCpuMetal.bundle` 的 `XcmBackendDevice` 动态继承自 `_MTLDevice`，未覆盖 `-vendorName`，默认返回 `Apple`；
`AppleMetalOpenGLRenderer` 只在 vendorName 含 AMD/ATI/NVIDIA/Intel 时走已知 GPU 表，否则检查 `supportsFamily:1007/1005`（均为 NO）后 abort。

修复：给 `XcmBackendDevice` 增加 `vendorName` 方法（按设备名返回宿主 GPU 厂商，此处为 `NVIDIA`），
在客体用 `build-plugin-guest.sh` 重新编译 arm64+arm64e 插件并替换 `/Library/GPUBundles/XnuCpuMetal.bundle/Contents/MacOS/XnuCpuMetal`，
旧 bundle 备份在客体 `/var/root/metal-20261228-vendor3`。补丁 `patches-xnucpumetal-vendorname.patch`，复现脚本 `scripts/update-gpu-driver-guest.sh`。
验证：`vendorName=NVIDIA`；Safari 启动并成功加载 `https://example.com`，Web 页面渲染正常，无新崩溃；Chrome 不受影响。

### 已完成：GPU 桥接层完整升级 + Blender GUI 修复（2026-12-28 晚）

上述 vendorName 修复只覆盖插件；随后完成了整条用户态 GPU 栈的升级，Safari 与 Blender GUI 均已可用：

- 从 `spark` 分支 `fetch-sources.sh` 取得 `metal2vulkan e57bd01c` + 17 个本地补丁，在客体重建 `libxnu_m2v.dylib`（arm64 + arm64e 通用二进制，205 个 `xm2v_*` 符号，arm64e 经 `rust-pac-rewrite.py` PAC 重写），并据此重建 `XnuCpuMetal` 插件（同时含 vendorName 补丁）
- 附加 `patches-metal2vulkan-xnulinux-lenient.patch`：放宽两处对 macOS 27.3 GPUCompiler AIR 的严格校验（`air.arg_type_size` 与 `VertexDescriptor::check_layouts`），使 Blender 的 437 个 PSO 创建失败降为 0
- Blender 5.3.1 侧：`Info.plist` 的 `LSEnvironment` 预载系统 `libLLVM.dylib` 以避开 `liboslexec.dylib` 的 LLVM 符号冲突；将 `supports_barycentric_whitelist` 改为恒真以接受 `Virtio-GPU Venus (NVIDIA GB10)`；清除 `com.apple.quarantine` 后重签名。原始二进制与 Info.plist 备份在客体 `/Users/<GUEST_USER>/blender-orig-backup/`
- 复现脚本：`scripts/upgrade-gpu-bridge-guest.sh`；旧驱动备份在客体 `/var/root/metal-20261228-final` 等目录
- 验证：`open -a Safari https://example.com` 与 `open -a Blender` 均可正常渲染（VNC 截图确认 Blender 3D 视口/侧栏完整显示），无新增崩溃；无需重启 macOS，替换文件后重新启动对应 App 即可生效（已运行进程仍持有旧映射）

### 已完成：分配两个独立 VNC 端口（2026-12-28 晚）

- `<SPARK_IP>:5900` → **xnulinux macOS 客体桌面**：`xnu-vnc.service` 改为 `-listen 0.0.0.0 -port 5900`，密码 `/etc/xnulinux/vnc-password`
- `<SPARK_IP>:5901` → **Spark Ubuntu GNOME 桌面**：新增 `spark-desktop-vnc.service`（x11vnc 共享 Xorg `:1`，`-rfbport 5901 -rfbportv6 5901 -rfbauth /etc/xnulinux/vnc-ubuntu-pass -noshm`，以 `<HOST_USER>` 用户运行）
- 原占 5901 的客体内核控制台 `xnu-shell-vnc.service`（Xvfb `:99`）移到仅本机 `127.0.0.1:5902`（`-rfbportv6 5902 -no6`），避免与 5900/5901 冲突
- 开机自启加固：开启 GDM 自动登录 `<HOST_USER>`（`/etc/gdm3/custom.conf`，备份 `custom.conf.bak.xnulinux-autologin`）以保证开机后 GNOME Xorg 会话就绪；`spark-desktop-vnc.service` 改用 `/usr/local/bin/spark-desktop-vnc` 动态发现 `<HOST_USER>` 用户的 X11 显示号（不硬编码 `:1`），等待 `xdpyinfo` 成功后启动 x11vnc
- **完整重启验证通过**：重启 Spark 后 5900/5901/5902 均自动恢复，GDM 这次分配 `:0`（验证动态发现生效），客体 macOS 27.3 1920×1080 正常、SSH 可达；两端口 RFB 003.008 + VNC Authentication 密码均通过。RealVNC Viewer 7.x 需将 Expert `Encryption` 设为 `Server` / `PreferOff`。详见 `docs/deployment-spark.md` 第 3 节

### 已完成：腾出 5900 端口（2026-12-29 晚）

- 核查结果：客体 macOS 内部 TCP/UDP 5900 均无监听；占用 5900 的是 Spark 宿主侧的 `xnu-vnc.service`（`0.0.0.0:5900`，直读客体 `/dev/xnu-fb` 提供 macOS 桌面 VNC）。
- 将 `xnu-vnc.service` 的 `-port 5900` 调整为 `-port 5903`（备份 `/etc/systemd/system/xnu-vnc.service.bak.5900`），`daemon-reload` + `restart` 后立即生效；`enabled` 状态与 `WantedBy=xnulinux.service` 不变，开机自启仍沿用 5903。
- 当前 Spark 端口分配：`5900` 空闲保留给其他应用、`5901` Ubuntu GNOME 桌面、`5902` 仅本机 `127.0.0.1` 内核控制台、`5903` xnulinux macOS 桌面（密码仍为 `/etc/xnulinux/vnc-password`）。`5900` 的 IPv4/IPv6 均无监听（外部连接返回 Connection refused），`5903` 返回 `RFB 003.008`。
- 外部 RealVNC Viewer 访问 macOS 桌面需改连 `<SPARK_IP>:5903`（Expert `Encryption=Server/PreferOff` 不变）；已同步更新 `docs/deployment-spark.md` 与 `scripts/deploy-switch-to-macos.sh`。

### 已完成：关闭客体 AirPlay Receiver 释放 5000 端口（2026-12-29 晚）

- 占用者：`/System/Library/CoreServices/AirPlay Receiver.app/Contents/MacOS/AirPlay Receiver --launchd`（PID 676，launchd 标签 `com.apple.AirPlayReceiverLaunchAgent`，GUI 用户 `<GUEST_USER>`），监听 IPv4/IPv6 `*:5000`。
- 关闭方式（开机持久）：
  - `defaults write com.apple.airplay AirPlayReceiverEnabled -bool false` 与 `sudo defaults write /Library/Preferences/com.apple.AirPlayXPCHelper AirPlayReceiverEnabled -bool false`
  - `sudo launchctl disable gui/501/com.apple.AirPlayReceiverLaunchAgent`（写入 `/var/db/com.apple.xpc.launchd/disabled.plist`：`"com.apple.AirPlayReceiverLaunchAgent" => true`）
  - `launchctl bootout gui/501/com.apple.AirPlayReceiverLaunchAgent` 立即停止当前进程
- 验证：PID 676 消失，`lsof -nP -iTCP:5000/-iUDP:5000` 与 `netstat` 均无监听，`launchctl print` 显示服务已从 `gui/501` 移除；`AirPlayUIAgent` / `fairplayd` / `fairplaydeviceidentityd` 与接收端口无关，保留不动。若日后要恢复 AirPlay，需先 `sudo launchctl enable gui/501/com.apple.AirPlayReceiverLaunchAgent` 再开启系统设置中的 AirPlay 接收器。

### 已完成：Chrome CDP / VLC HTTP / VS Code Trust / LibreOffice OOXML 默认格式（2026-12-29 晚）

- **Chrome `--remote-debugging-port=9222`**：Chrome 159 要求非默认 `--user-data-dir` 才允许远程调试（实测 `DevTools remote debugging requires a non-default data directory`），因此在全局 `/usr/local/bin/google-chrome` wrapper 中自动补 `--user-data-dir="$HOME/Library/Application Support/Google/Chrome-CDP"` 与 `--remote-debugging-port=9222`（若用户已显式传入则不重复）；Chrome 的 `Preferences` 中 `devtools` 仍为 None 属正常，CDP 只能由启动参数开启。新增登录自启 `~/Library/LaunchAgents/com.xnulinux.chrome-cdp.plist` 调用 wrapper；验证 `http://127.0.0.1:9222/json/version` 返回 Chrome 159.0.8154.113 CDP 1.3，监听 `127.0.0.1:9222`。
- **VLC HTTP 接口（8080）**：VLC 3.0.24 macOS 实际读取 `~/Library/Preferences/org.videolan.vlc/vlcrc`（非 `~/Library/Application Support/vlc/vlcrc`）。已设 `extraintf=http`、`http-host=0.0.0.0`、`http-port=8080`、`http-password=<VLC_HTTP_PASSWORD>`（原文件备份 `vlcrc.bak.xnulinux-http`），并把 `~/Library/Application Support/vlc/vlcrc` 做成指向该文件的软链以兼顾两种路径。新增 `~/Library/LaunchAgents/com.xnulinux.vlc-http.plist` 登录自启 VLC；验证 `curl -u :<VLC_HTTP_PASSWORD> http://127.0.0.1:8080/requests/status.xml` 返回 `<apiversion>3</apiversion>`，监听 `*:8080`。
- **VS Code Workspace Trust**：创建 `~/Library/Application Support/Code/User/settings.json`，设 `security.workspace.trust.enabled=false`、`startupPrompt=never`、`emptyWindow=false`。
- **LibreOffice 默认保存格式**：在 `~/Library/Application Support/LibreOffice/4/user/registrymodifications.xcu`（备份 `registrymodifications.xcu.bak.xnulinux-ooxml`）写入 3 项 `ooSetupFactoryDefaultFilter`：Writer→`MS Word 2007 XML`（.docx）、Calc→`Calc MS Excel 2007 XML`（.xlsx）、Impress→`Impress MS PowerPoint 2007 XML`（.pptx），并设 `/org.openoffice.Office.Common/Save/Document` 的 `WarnAlienFormat=false` 关闭另存 ODF 告警。XML 已校验合法。
- **VS Code `eval-0.0.1.vsix` 扩展**：文件来自用户给出的 HuggingFace 数据集 `xlangai/ubuntu_osworld_file_cache`（revision `5299cebfeab1a61d5e877877aa7383595f37a512`）中的 `vs_code/53ad5833-3455-407b-bbc6-45b4c79ab8fb/vscodeEvalExtension.zip` 内 `vscodeEvalExtension/eval-0.0.1.vsix`（60906 字节，扩展 ID `eval` v0.0.1，提供 `eval.OpenProject` / `eval.GetColorTheme` / `eval.GetBreakPoint` 命令）。用 `code --install-extension /tmp/eval-0.0.1.vsix --force` 安装，`code --list-extensions --show-versions` 返回 `undefined_publisher.eval@0.0.1`，目录 `~/.vscode/extensions/undefined_publisher.eval-0.0.1/`。
- **LibreOffice 字体 `fonts_20250608_fixed.zip`**：同数据集根目录文件（82301614 字节，SHA-256 `3c6c9d4cea35bc755f6e2bc20078c035db3ecefa4ece8f16c58e06566014875c`），客体可直接 `curl` 下载。含 505 个 `.ttf/.otf`（42 个子目录，忽略 `__MACOSX` 元数据）。既按原目录树解压到 `~/Library/Fonts/fonts_20250608_fixed/`，又把 505 个字体文件扁平复制到 `~/Library/Fonts/` 根目录（10 个同名冲突中内容相同的去重），并保留原 zip 于 `~/Library/Fonts/fonts_20250608_fixed.zip`；`sudo atsutil databases -remove` 清理旧缓存（macOS 14+ 由 CoreText/fontworker 自动注册，ATS 命令提示已不支持）。验证：`CTFontCreateWithName` 可正确解析 Paytone One、Cambria、Poppins、Inter、Open Sans、Lato、Roboto、Montserrat、Microsoft JhengHei 等；`/opt/homebrew/bin/fc-cache -f ~/Library/Fonts` 后 `fc-match "Paytone One"` 命中 `~/Library/Fonts/PaytoneOne-Regular.ttf`。
- **VLC LaunchAgent 加固**：`com.xnulinux.vlc-http.plist` 的 `KeepAlive` 改为 `true`，避免 VLC 退出后 8080 接口消失；重启后验证 `curl -u :<VLC_HTTP_PASSWORD> http://127.0.0.1:8080/requests/status.xml` 返回 `<apiversion>3`。
- **`/opt/homebrew/bin/code` TCC 授权**：该路径是指向 `.../Visual Studio Code.app/Contents/Resources/app/bin/code`（未签名脚本）的软链，实际运行进程为已签名 `com.microsoft.VSCode`（`/Applications/Visual Studio Code.app/Contents/MacOS/Code`）。在系统 TCC.db（备份 `TCC.db.bak.code-1798613308`）为 5 个身份（`/opt/homebrew/bin/code`、`/usr/local/bin/code`、bundle 内 CLI 脚本、`.../MacOS/Code`、`com.microsoft.VSCode`）写入辅助功能 / 屏幕录制 / 完全磁盘访问 / 开发者工具四项 `auth_value=2, auth_reason=4` 与 Automation/AppleEvents（12 个目标）；`com.microsoft.VSCode` 与 `.../MacOS/Code` 附真实 160 字节 `csreq`（`UBF8T346G9`）。另补 `com.apple.Terminal` 的辅助功能/屏幕录制/完全磁盘访问，覆盖从 GUI 终端启动 `code` 时 tccd 归因到 Terminal 的场景。重启 `system/com.apple.tccd.system` 与 `gui/501/com.apple.tccd` 后，经 `/opt/homebrew/bin/code --new-window` 拉起 VS Code，`tccd` 日志对 `subject=com.microsoft.VSCode` 的 ScreenCapture 等检查返回 `AUTHREQ_RESULT authValue=2, authReason=4`。

### 已完成：中英文全套部署文档与 mac.img 回滚备份（2026-12-29 晚）

- **两套全量文档**：根目录新增 `DEPLOYMENT_FULL_EN.md`（全英文，0 个中文字符）与 `DEPLOYMENT_FULL_ZH.md`（全中文），一一对应，覆盖 xnulinux 架构/主机准备、在当前 MacBook 上制作原始母盘、切换与扩容、GPU 桥接升级、客体应用与环境配置、访问/端口/回滚、排错表；附录 A 完整收录 `scripts/` 下全部 8 个脚本（英文版仅翻译注释与提示文案，代码逻辑完全一致），附录 B 收录 3 个补丁，附录 C 收录 wrapper、LaunchAgent、vlcrc、settings.json、registrymodifications.xcu 与 TCC 授权模板。
- **母盘制作机统一为当前 MacBook**：原始 `mac.img` 在当前这台 Apple Silicon MacBook 上交互制作完成，并由本机 `scp` 传至 DGX Spark，本机后续继续承担 SSH/VNC 客户端。
- **macOS 关机 + 回滚备份**：客体执行 `sudo shutdown -h now` 正常关机，停止 `xnulinux.service` / `xnu-vnc.service`，确认 `xnu.ko` 卸载、`fuser` 无占用后，在 Spark 创建 `/var/lib/xnulinux/backups/rollback-20261230-145607/`（权限 700），含 `mac.img`（100 GiB 稀疏，实占 61 GiB）、`mac.conf`、`trustcache.bin`、`SHA256SUMS`；`sha256 2abd16f9...6344bf3` 与 `cmp -s` 逐字节一致。当时客体保持关机；恢复启动 `sudo systemctl start xnulinux xnu-vnc`（已于 2027-01-01 复核成功），回滚命令见 `DEPLOYMENT_FULL_ZH.md` 第 8.2 节 / `DEPLOYMENT_FULL_EN.md` §8.2。

### 已完成：客体安装 GIMP、LibreOffice、Thunderbird（2026-12-29 晚）

- **GIMP 后改为 2.10.38**：按用户要求卸载 Homebrew cask `gimp` 3.2.8，改用 `https://download.gimp.org/gimp/v2.10/macos/gimp-2.10.38-arm64-1.dmg`（重定向至 mirror.twds.com.tw），对照同目录 `SHA256SUMS` 校验 `dc1aa78a40695f9f4580ce710960ff411eeef48af45b659b03b51e4cd6cdf4e8` 后安装到 `/Applications/GIMP.app`，清除 quarantine。启动后 About 启屏与主窗口（工具箱/画笔/图层）均正常渲染，无崩溃。注意：不再由 Homebrew 管理，勿执行 `brew install --cask gimp` 以免回退到 3.x；`/opt/homebrew/bin/gimp` 包装也已随卸载移除。
- `/Applications/Thunderbird.app`（Thunderbird 162.0）由 Homebrew cask 安装
- **LibreOffice 26.8.4 绕开 Homebrew 陈旧校验**：上游 12-28 重发了 aarch64 DMG，公式库 API 仍缓存旧 SHA-256 `f12ba7fd...`，而官方 `.dmg.sha256` 与实际下载均为 `1629464e...`；刷新 Cask API 缓存无效，最终直接下载官方 DMG、按官方 SHA-256 校验通过后 `hdiutil attach` + 拷贝 `LibreOffice.app` 到 `/Applications`
- 三个 App 均清除 `com.apple.quarantine` 以跳过 Gatekeeper 弹窗；VNC 帧缓冲截图确认 GIMP 2.10.38 主窗口与 LibreOffice Start Center 正常渲染
- **Thunderbird 黑屏修复**：Gecko 硬件合成在虚拟 Metal 下把内容画成黑色；在 `~/Library/Thunderbird/Profiles/ll4mfhfa.default-release/user.js` 配置 `layers.acceleration.disabled=true`、`gfx.webrender.all=false`、`gfx.webrender.software=true`、`gfx.canvas.accelerated=false` 后，欢迎/账号设置界面正常渲染
- **客体 DNS/启动注意事项**：GIMP 3.2.8（GTK3）曾因 `-[NSHost name]` 对 awdl0/utun0-3 link-local 地址做 mDNS 反查而首启耗时约 90 秒；客体 `/etc/hosts` 已补 `<GUEST_IP> xnulinux`（备份 `/etc/hosts.bak.xnulinux-mdns`）。从 SSH 执行 `open -a` 可能挂起并对 App 进程产生 `T` 状态，需 `kill -CONT` 或等待 `open` 超时（App 仍会启动）；2.10.38 首启约 50 秒完成（含字体缓存），正常显示 About 启屏与主窗口

### 已完成：客体 Python3 + GUI/数据科学包（2026-12-29 晚）

- **最终统一到 OS 自带 `/usr/bin/python3` 3.9.6（CLT）**：用户要求以 OS 3.9.6 集成并尽量使用 pip，故移除先前建的 Homebrew venv（`/Users/<GUEST_USER>/.venvs/xnulinux`），通过 `/usr/bin/python3 -m pip install --user` 把 9 个包装到 `~/Library/Python/3.9`：`flask 3.1.3`、`lxml 6.2.1`、`pillow 11.3.0`、`pyautogui 0.9.54`、`pyobjc 11.1`（含全量 framework）、`pygetwindow 0.0.9`、`oa_atomacos 3.2.0`、`numpy 2.0.2`、`opencv-python 5.1.0.95`；`pyscreeze 1.0.1`。
- **默认解释器切换**：`~/bin/python3` 软链到 `/usr/bin/python3`，`~/.zprofile` 中 `export PATH="$HOME/bin:$HOME/Library/Python/3.9/bin:$PATH"`，使登录 shell 下 `python3`/`pip3`/`flask` 均为 OS 3.9.6，且不遮蔽其他 Homebrew 命令；`/opt/homebrew/bin/python3` 保留给 Homebrew 自身。
- **关键坑**：`oa_atomacos 3.2.0` 声明 `pyautogui<0.9.42`、`pygetwindow<0.0.5`、`pyscreeze<0.1.20`；若让 pip 一次性解析全部 9 个包，会降到 `pygetwindow 0.0.4`，而 0.0.4 在 macOS 上 `import pygetwindow` 直接 `NotImplementedError: PyGetWindow currently does not support macOS`（0.0.9 才加入 macOS 支持）。因此 8 个包正常 pip 安装，`oa_atomacos` 单独 `pip install --user --no-deps`（其源码只 import pyautogui 与 PyObjC 框架，不 import pygetwindow/pyscreeze）；`pip check` 会提示 3 条 oa_atomacos 陈旧版本锁告警，属预期且不影响运行。
- 验证：`python3` 默认 3.9.6，全部 9 个包导入与功能正常（`pyautogui.size()=1920x1080`、`pygetwindow.getAllTitles()`、`oa_atomacos.getAppRefByBundleId('com.apple.finder')` 返回 NativeUIElement、Flask/lxml/PIL/numpy/cv2 均 OK）。

### 已完成：客体 Homebrew 安装 ffmpeg、cliclick（2026-12-29 晚）

- 在客体执行 `brew install ffmpeg cliclick`（Homebrew 7.0.24，均为官方 arm64 bottle，无需源码编译）：`ffmpeg 9.1_1`（含 11 个依赖：dav1d、mpg123、lame、libvmaf、libvpx、opus、sdl3、sdl2-compat、svt-av1、x264、x265）、`cliclick 5.1`，均装在 `/opt/homebrew/bin/`，登录 shell 由 `~/.zprofile` 的 `brew shellenv zsh` 自动加载。
- 验证：`ffmpeg -version` 返回 9.1（启用 libx264/libx265/videotoolbox 等），`cliclick -V` 返回 5.1，`cliclick p` 返回鼠标坐标 `925,0`。
- 注意：通过 SSH 运行 `cliclick` 时提示 `Accessibility privileges not enabled`（客体 SIP 启用、系统 TCC.db 暂无辅助功能授权）；只读查询可用，鼠标点击/键盘模拟需在「系统设置 → 隐私与安全性 → 辅助功能」为对应终端/远程登录进程勾选授权。

### 已完成：客体全局 PATH 纳入 /opt/homebrew/bin（2026-12-29 晚）

- `/etc/paths.d/homebrew`（root:wheel 644）补全为 `/opt/homebrew/bin` + `/opt/homebrew/sbin`，由 `/etc/zprofile`、`/etc/profile` 的 `path_helper` 对所有用户的登录 shell（zsh/bash/sh）生效，原先已存在但仅含 bin。
- 新增 `/etc/zshenv`（root:wheel 644），带幂等 guard 把 `/opt/homebrew/bin:/opt/homebrew/sbin` 前置到 PATH，覆盖非登录/非交互 zsh（如 `ssh <GUEST_USER>@<GUEST_IP> 'ffmpeg -version'`、脚本、cron 类调用），这是原先唯一缺失的场景。
- 验证：`xnu` 登录 zsh/bash、非登录 zsh、`root` 干净环境登录/非登录 zsh、以及直连 SSH 的非交互命令，均可直接找到 `ffmpeg` 和 `cliclick`。注意 macOS GUI 应用仍使用 launchd 的 PATH，不受 `/etc/paths.d` / `/etc/zshenv` 影响。

### 已完成：全局 PATH wrapper（google-chrome / code / soffice / gimp / gimp-console，2026-12-29 晚）

- 客体内原本不存在 `/usr/local/bin`（虽在 `/etc/paths` 首位）；已创建 `root:wheel 755` 目录并放入 5 个 `root:wheel 755` 的 `#!/bin/sh` wrapper，统一 `exec` .app 内真实可执行文件并转发 `"$@"`：
  - `google-chrome` → `/Applications/Google Chrome.app/Contents/MacOS/Google Chrome`
  - `code` → `/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code`
  - `soffice` → `/Applications/LibreOffice.app/Contents/MacOS/soffice`
  - `gimp` → `/Applications/GIMP.app/Contents/MacOS/gimp`
  - `gimp-console` → `/Applications/GIMP.app/Contents/MacOS/gimp-console`（bundle 内软链到 `gimp-console-2.10`）
- `/etc/zshenv` 同步加入 `/usr/local/bin` 前置（在 `/opt/homebrew/bin` 之前），使非登录 zsh / SSH 非交互命令也优先命中 wrapper；登录 shell 由 `/etc/paths` 首位 + `path_helper` 覆盖。
- 验证：`--version` 分别返回 Chrome 159.0.8154.113、VS Code 1.151.1、LibreOffice 26.8.4.1、GIMP 2.10.38；`google-chrome --headless --dump-dom about:blank` 正常输出 DOM；`gimp-console -i -b '(gimp-quit 0)'` 可批处理；`root` 干净环境与直连 SSH 非交互命令 5 个名字全部解析到 `/usr/local/bin/*`。`xnu` 登录 shell 中 `code` 仍可能先命中 `/opt/homebrew/bin/code`，但它是指向同一 VS Code CLI 的软链，行为一致。
- 注意：从 SSH（launchd Background 会话）直接 `exec` GUI 应用可正常拉起窗口，但会报 Keychain `errSecInteractionNotAllowed` 等警告；`gimp`/`gimp-console` 首次运行会提示 gimprc 中 `last-known-release` 非 UTF-8 及缺少 gradients 目录，属既有配置问题，与 wrapper 无关。

### 已完成：OS Python 3.9.6 安装 pygame（2026-12-29 晚）

- `/usr/bin/python3 -m pip install --user --upgrade pygame` 装入官方 arm64 wheel `pygame 2.6.1`（SDL 2.28.4，cp39-macosx_11_0_arm64），位于 `~/Library/Python/3.9/lib/python/site-packages`，未引入新依赖。
- 验证：`pygame.display.init()` + `set_mode((320,240))` + `flip()` 在真实 Cocoa 视频驱动下成功（`display OK: cocoa (320, 240)`），`SDL_VIDEODRIVER=dummy` 亦正常；flask/lxml/PIL/pyautogui/pygetwindow/oa_atomacos/numpy/cv2 全部导入正常，`pip check` 仍只有预期的 3 条 `oa_atomacos` 陈旧版本锁告警。

### 已完成：为 /usr/bin/python3 授予四项 TCC 权限（2026-12-29 晚）

- 虽然客体 `csrutil status` 为 enabled，但 root 可直接写系统 TCC.db（`/Library/Application Support/com.apple.TCC/TCC.db`）；改前备份为同目录 `TCC.db.bak.python3-1798610496`。
- 授予四项服务：`kTCCServiceAccessibility`（辅助功能）、`kTCCServiceScreenCapture`（屏幕录制）、`kTCCServiceSystemPolicyAllFiles`（完全磁盘访问）、`kTCCServiceAutomation` + `kTCCServiceAppleEvents`（自动化，含 `UNUSED` 通配及 11 个常用目标 bundle ID：Finder、System Events、Terminal、iTerm2、Safari、Chrome、VS Code、GIMP、LibreOffice、Thunderbird、Mail）；另附授 `kTCCServiceDeveloperTool`。均 `auth_value=2, auth_reason=4, auth_version=1` 并写入经 PyObjC `SecRequirementCopyData` 生成的真实 `csreq` blob（否则辅助功能仍判 Unknown）。
- **关键身份识别**：`/usr/bin/python3` 是 Xcode CLT shim（`com.apple.dt.xcode_select.tool-shim-public`），实际运行进程为 `.../Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python`（bundle ID `com.apple.python3`）。因此同时为三种身份写条目：`/usr/bin/python3`（client_type=1）、`com.apple.python3`（0）、Python.app 可执行文件绝对路径（1）。
- **SSH 场景的负责进程**：通过 SSH 执行时，tccd  attribution 中 `responsible` 是 `/usr/libexec/sshd-keygen-wrapper`（`com.apple.sshd-keygen-wrapper`），Accessibility/ScreenCapture 按负责进程鉴权；只给 python3 授权时 `AXIsProcessTrusted()` 仍为 False。因此也为 `/usr/libexec/sshd-keygen-wrapper`、`com.apple.sshd-keygen-wrapper`、`/usr/libexec/sshd-session`、`com.apple.sshd-session` 授予四项权限（带各自真实 csreq）。
- `tccd` 会忽略 SIGTERM 且缓存旧库，必须用 `sudo launchctl kickstart -k system/com.apple.tccd.system` 和 `sudo launchctl kickstart -k gui/501/com.apple.tccd` 重启后才能生效。
- 验证（经 `/usr/bin/python3`）：`AXIsProcessTrusted()=True`；`pyautogui.screenshot()` 返回 `(1920, 1080)` 且 `CGWindowListCopyWindowInfo` 可见窗口名；可读取 `~/Library/Group Containers/group.com.apple.notes/NoteStore.sqlite`；`osascript` 控制 Finder / System Events 成功；`cliclick` 的 `Accessibility privileges not enabled` 警告亦消失。

### 历史排查：Blender GUI（2026-12-28 早，已由上述升级解决）

客体 `/Applications/Blender.app`（Blender 5.3.1）双击/命令行启动即 `SIGSEGV`，原因链已定位：

1. XnuCpuMetal 暴露的 Metal 设备名为 `Virtio-GPU Venus (NVIDIA GB10)`，`supportsShaderBarycentricCoordinates=0` 且不在 Blender `supports_barycentric_whitelist`（AMD/Apple/Intel）中，Blender 因此回退到 `DummyBackend`；其 `storagebuf_alloc` 返回 `NULL`，`GPU_storagebuf_create_ex()` → `GPU_storagebuf_update(NULL, ...)` 空指针崩溃。
2. 加 `--gpu-backend metal --debug-gpu-backend-no-fallback` 强制 Metal 后，Blender 自带 `liboslexec.dylib` 导出约 1.9 万个 `_ZN4llvm` 符号，污染 Apple `GPUCompiler` 的 LLVM 符号解析，导致 `MTLCompiler`/`libGPUCompilerImplLazy.dylib` 崩溃。预载系统 `libLLVM.dylib`（`DYLD_INSERT_LIBRARIES=/System/Library/PrivateFrameworks/GPUCompiler.framework/Versions/32023/Libraries/libLLVM.dylib`）可绕过此崩溃并打开窗口。
3. 但窗口全黑：macOS 27.3 的 GPUCompiler 产出的 AIR 元数据（`air.arg_type_size`、`air.function_constant`）不被当前 XnuCpuMetal 0.1.0 的 metal2vulkan 翻译层接受，所有 `gpu_shader_*` PSO 创建失败（437 处 `Failed to create PSO`）。Blender 4.5.18 LTS 绕过白名单后同样失败，已清理测试安装。

**解决状态**：见上一节「GPU 桥接层完整升级 + Blender GUI 修复」。后台模式始终可用（`Blender -b --factory-startup --python script.py`）；GUI 现已通过升级后的桥接层与 Blender 侧补丁恢复。

### 已完成：FreeCAD 1.1.4 白屏修复（2027-01-01）

- 现象：客体 `/Applications/FreeCAD.app` 原生启动出现窗口框架但内容区全白并可能崩溃；首轮 PoC 消除崩溃后仍白屏，镜像版初期出现工具栏按钮「没出来」与画面错位。
- 五层根因：`XcmBackendDevice -newGLDrawable` 被 stub；`gfxIODataBindSurface`（`GLDLibrary +0x28` 间接跳板）对 WindowServer surface ID 返回 `0xE00002BC`；GLR 缓存键 `oldSid` 与新建 IOSurface ID 不一致且 metal2vulkan 要求 BGRA、256B 对齐 BPR；`IOSurfaceLookup` 包装对象 UAF 触发 `CFRetain` PAC `autda` 崩溃；替换 surface 仅进程内可见且存在 X 偏移与源 Y=112 黑带。
- 最终修复：单个应用内动态库 `freecad-glr.dylib` + 146 字节 `Contents/MacOS/FreeCAD` wrapper，通过 `DYLD_INSERT_LIBRARIES` 注入 `freecad`（含 `getprogname()` 守卫）；自动对齐 `contentLayoutScreen` 与首个非黑行，10 Hz 透明镜像 1:1 绘制。系统 `/Library/GPUBundles/XnuCpuMetal.bundle` 已恢复原版。
- 验证：`open -a /Applications/FreeCAD.app` 后进程持续存活，三行工具栏、Start Page、Model 树与状态栏完整显示；日志 `GLFIX24 ... detected source Y offset = 112 (surface 3497x1080)`；经 AX 按下 Start Page `Done` 可正常切换页面，鼠标交互正常。
- 归档：`docs/FreeCAD_GLR_修复说明.md`（完整五层分析与 24 轮实验表）、`experiments/freecad-glr/`（PoC 源码 `gldrawable24.m`、对照版本、日志与截图）、`DEPLOYMENT_FULL_ZH.md` / `DEPLOYMENT_FULL_EN.md` 7.7 节（含安装、验证与回退命令）、`xnulinux 部署测试简报` 应用兼容性页。
- 已知限制：每 100 ms CPU 拷贝 3497×1080 surface，高帧率 3D 有额外开销；全屏与多显示器待验证。正式修法应解决 WindowServer → 客户端 IOSurface mach port 握手或补齐 `GLDLibrary` 跳板表，并将逻辑并入 GPU bridge。

### 已完成：再次启动复核、Apple ID 条件核查与文档口径收敛（2027-01-01）

- **再次启动复核**：`sudo systemctl start xnulinux xnu-vnc` 后 `xnulinux` / `xnu-vnc` / `spark-desktop-vnc` 均为 active；客体 DHCP `<GUEST_IP>`、macOS 27.3 (26C62)、`1920 × 1080 @ 120 Hz`、`com.apple.WindowServer` running；`/var/tmp/xnu-fb.raw` 8.0 MB 持续刷新；Chrome CDP（`127.0.0.1:9222`）与 VLC HTTP（`127.0.0.1:8080`）自启正常，AirPlay Receiver 未启动。
- **Apple ID 登录核查（开放问题）**：网络与 Apple 端点可达（`idmsa.apple.com` 200、`buy.itunes.apple.com` 200、`itunes.apple.com` 301），网络时间开启且时间一致（`US/Pacific`），自动登录用户 `<GUEST_USER>`、`/etc/kcpassword` 与 `login.keychain-db` 均在。SSH 下 `security show-keychain-info` 报 `User interaction is not allowed`，因此必须在 `<SPARK_IP>:5903` 的 GUI 桌面登录，确认钥匙串密码与账户密码 `<GUEST_PASSWORD>` 一致并准备 6 位二次验证与「信任此电脑」。客体硬件身份 `VirtualMac2,1` / `<GUEST_SERIAL>` / `Cortex-X925` / OS Loader `<GUEST_OS_LOADER>`，`ioreg` 中无 Secure Enclave，设备真实性验证可能被 Apple 服务端拒绝；邮件可用 Thunderbird IMAP/SMTP 替代。已写入 `DEPLOYMENT_FULL_ZH.md` / `DEPLOYMENT_FULL_EN.md` 7.8 节与排错表。
- **文档与汇报口径收敛**：修正 `TASKS.md`、`README.md`、`docs/requirements.md`、`docs/deployment-spark.md` 中残留的云上制盘与「尚未安装 CLT/Homebrew/tart」「客体保持关机」「6 页简报」等过时描述；明确《xnulinux 部署测试简报》聚焦 macOS 部署与客体应用兼容性、不含 OSWorld 评测内容，现为 7 页（新增「应用兼容性：适配方式与已知限制」）。
- **FreeCAD 修复全工程同步**：新增 `docs/FreeCAD_GLR_修复说明.md` 与 `experiments/freecad-glr/`，手册 7.7 节、两份中英文完整部署手册、应用兼容性页与 OSWorld 工程材料同步。

## 交给本机终端的命令（制盘，历史参考）

> 以下命令已于 2026-12-28 在本机执行完成，产出与传盘记录见本文件「当前主线」及 `docs/deployment-spark.md`，此处仅留作复现参考。

```bash
# 1. 安装 Xcode Command Line Tools（若尚未安装；弹窗确认）
xcode-select --install
# 完成后验证：xcode-select -p

# 2. 制作首块 macOS 27.3 系统盘（约 20-60 分钟，需 ≥100 GB 可用空间）
#    注意：不要加 sudo；脚本会按需通过 sudo -v 请求一次管理员密码
cd <LOCAL_PROJECT_DIR>
XNU_SRC="$PWD/upstream/src" bash scripts/make-first-macos-disk.sh
```

如之前生成过无效的 `/etc/sudoers.d/xnulinux-mkdisk`，可清理：`sudo rm -f /etc/sudoers.d/xnulinux-mkdisk`。
产物目录 `$HOME/xnulinux-first-disk/out` 里的 `mac.img`、`mac.conf`、`trustcache.bin` 已通过 `scp -i ~/.ssh/id_ed25519_xnulinux ... <HOST_USER>@<SPARK_IP>:/var/lib/xnulinux/` 上传并由 `scripts/deploy-switch-to-macos.sh` 完成切换。

## 已完成（承接记录）

- [x] DGX Spark 侧建立 69 补丁源码树（`spark` 分支，基线 `e5dd545`），编译 kernel.macho、kexts 与两套 kernel collection
- [x] 主机 GRUB 参数（`kvm-arm.mode=nvhe nokaslr log_buf_len=128M movablecore=48G`）、`xnulinux.service`、`/etc/xnulinux.conf` 就位
- [x] 下载并解密 Apple macOS 27.3 (26C62) IPSW 组件到 `/var/cache/xnulinux/ipsw/26C62/`
- [x] Metal GPU 插件、virglrenderer 1.3.0、`xnu-vnc`、`xnu-nfsd`、`xnu-docker`、`xnu-shell` 等主机侧工具就绪
- [x] PureDarwin 26.5 客体成功启动并验证串口控制台与 framebuffer
- [x] 建立本工程骨架，迁移部署记录（脱敏）与制盘脚本，拉取上游源码快照

## 记录规范

- 实验步骤、命令与结果写入 `experiments/`，注明宿主机内核版本、内存与 CPU 配置。
- 不在工程内提交苹果二进制、系统盘镜像、kernelcache、kexts、凭据或本机私有路径配置；密码类信息只保留在原始本地记录中。
- 涉及上游修改时，先记录问题现象与复现条件，再考虑向上游提 issue/PR。
