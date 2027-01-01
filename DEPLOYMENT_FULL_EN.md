# Complete xnulinux Deployment, macOS Deployment, and Application Configuration Guide (English Edition)

> Scope: an end-to-end, self-contained runbook for running a full macOS 27.3 (26C62) guest via xnulinux on NVIDIA DGX Spark (arm64 Linux), including desktop, development environment, applications, and service configuration.
> This document is the **all-English** edition, corresponding one-to-one with `DEPLOYMENT_FULL_ZH.md` (all-Chinese edition). Every script, patch, and configuration file is reproduced in full in the appendices and can be copied and executed directly.
> The master disk (the original `mac.img`) was created collaboratively on **this Apple Silicon MacBook**; the same MacBook then serves as the SSH/VNC client and file-transfer host for the rest of the deployment.
> This guide contains no Apple binaries and no plaintext credentials. Obtain the IPSW, disk image, and keys from legitimate sources and store them securely.

## Table of Contents

- [1. Architecture and Principles](#1-architecture-and-principles)
- [2. Requirements](#2-requirements)
- [3. Phase 1: DGX Spark Host Preparation](#3-phase-1-dgx-spark-host-preparation)
- [4. Phase 2: Creating the Original macOS 27.3 Master Disk (`mac.img`) on This MacBook](#4-phase-2-creating-the-original-macos-273-master-disk-macimg-on-this-macbook)
- [5. Phase 3: Switching the Guest to macOS 27.3 and Expanding the Disk](#5-phase-3-switching-the-guest-to-macos-273-and-expanding-the-disk)
- [6. Phase 4: GPU Bridge Upgrade (Safari / Blender Fixes)](#6-phase-4-gpu-bridge-upgrade-safari--blender-fixes)
- [7. Phase 5: Guest Development Environment, Applications, and System Configuration](#7-phase-5-guest-development-environment-applications-and-system-configuration)
  - [7.7 FreeCAD 1.1.4 Blank-Screen Fix (GLR Rendering Adaptation)](#s77)
  - [7.8 Apple ID Sign-In Prerequisites and Known Limitations](#s78)
- [8. Phase 6: Access Endpoints, Ports, and Rollback Backup](#8-phase-6-access-endpoints-ports-and-rollback-backup)
- [9. Troubleshooting Quick Reference](#9-troubleshooting-quick-reference)
- [Appendix A: All Deployment Scripts (Complete Source)](#appendix-a-all-deployment-scripts-complete-source)
- [Appendix B: All Patches (Complete Content)](#appendix-b-all-patches-complete-content)
- [Appendix C: Auxiliary Configuration and Reproduction Snippets](#appendix-c-auxiliary-configuration-and-reproduction-snippets)

---

## 1. Architecture and Principles

Upstream project: <https://github.com/AFK-surf/xnulinux>. The core idea is to compile Apple's open-source XNU into a Linux loadable kernel module `xnu.ko` for arm64 and load it into an **unmodified** distribution arm64 Linux kernel. The hosted XNU drives the CPU and MMU directly; macOS and Linux processes run natively side by side on the same physical cores, with no hypervisor and no system-call translation layer.

```
 macOS userland (launchd, WindowServer, Dock, Finder, Safari...)
 ─────────────────────────────────────────────────────────────
 XNU (xnu-12377.121.6 + LINUX64 machine layer + kexts)   [APSL-2.0]
   ↕ linux64 host calls (xnu-patches/include/linux64_abi.h)
 xnu.ko  loads and runs the kernel collection; Linux access only via fki_*  [APSL-2.0]
   ↕ FKI (foreign kernel interface, fki.h)
 fki.ko  CPU/memory/faults/IPI/files/network/host calls, GPL side       [GPL-2.0-only]
 ─────────────────────────────────────────────────────────────
 Linux kernel (stock arm64, 4 KiB pages, PAC, 48-bit VA)
```

Key mechanisms:

- **License boundary**: GPL-2.0-only Linux and APSL-2.0 XNU are incompatible, so the implementation is split into `fki.ko` (GPL) and `xnu.ko` (non-GPL, taints the kernel), meeting only at the narrow FKI interface. `xnu.ko` must not include Linux headers beyond the module ABI or call Linux functions other than `fki_*`.
- **CPU**: Each hosted CPU is a pinned Linux kernel thread. XNU yields control on idle / I/O / timer host calls; Linux keeps its exception vectors and `fki.ko` forwards page faults and user exceptions to XNU handlers.
- **Memory**: XNU obtains a contiguous physical range from Linux CMA and manages it with its own pmap; the host reserves a carve-out via `mem=` / `carve_base=` / `carve_mb=`.
- **Devices**: `kexts/` provides disk (host file), display (`/dev/xnu-fb`), keyboard/mouse, Ethernet, keystore, and the GPU bridge; `/dev/xnu-chan0..2` are byte channels and `/dev/xnu-shm` is zero-copy shared memory.
- **GPU**: Metal → `gpu/xnu-cpu-metal` (metal2vulkan over Vulkan) → DRM bridge (`kexts/XnuDrm` → host call → `gpu/xnu-drm/xnudrmd` → Linux render node, Mesa Venus / GB10 virglrenderer).

Upstream six-step build chain:

1. `scripts/vm-xnu-build.sh`: prepare the toolchain on arm64 Linux and natively compile XNU (`xnu-12377.121.6`).
2. `scripts/vm-xnu-rebuild.sh`: apply `xnu-patches/`, build kernel and kexts, link the kernel collection with `scripts/kclink`.
3. `scripts/mk-macvm-disk.sh`: on an Apple Silicon Mac, convert the Apple installer's VM disk into a hosted system disk.
4. `scripts/vm-install-fki-service.sh` (one-time, requires reboot) + `scripts/xnulinux-boot.sh`: configure `mem=` and loading `fki.ko` at boot, build both modules, start network/GPU bridges and launch the guest.
5. `scripts/install-service.sh`: register `xnulinux.service`; configuration lives in `/etc/xnulinux.conf`.
6. Optional GPU components: `gpu/venus/build-darwin.sh`, `gpu/xnu-cpu-metal/`.

## 2. Requirements

### 2.1 Hosted Host (arm64 Linux; DGX Spark in this guide)

| Item | Requirement / Actual Value |
|---|---|
| Architecture | arm64 / EL1 (no x86_64; no EL2/VHE host) |
| CPU features | Hardware Pointer Authentication PAC (`FEAT_PAuth`); 52-bit addressing and stage 1 permission indirection disabled |
| Page size / addressing | 4 KiB pages, 48-bit virtual addresses |
| Memory | >= 16 GB, ~8 GB reserved for hosted XNU; DGX Spark has 128 GB with 16 GB reserved |
| Kernel | Stock distribution arm64 4 KiB-page kernel; `fki.ko` / `xnu.ko` built for the running kernel |
| Target machine | NVIDIA DGX Spark GB10, 20-core CPU / 128 GB RAM, Ubuntu 24.04 aarch64, kernel `7.0.0-1028-nvidia`, IP `<SPARK_IP>` |

### 2.2 Master-Disk Builder (This Apple Silicon MacBook, Physical Local Machine)

- The original master disk `mac.img` was created **on this very MacBook**, collaboratively and interactively in a local terminal via `scripts/make-first-macos-disk.sh`.
- Local requirements: Apple Silicon (arm64), at least 100 GB free disk (150 GB recommended), >= 16 GB RAM, Xcode 27 installed with first launch and additional components completed (`open -a Xcode`, and `sudo xcodebuild -runFirstLaunch` if needed), plus Homebrew and `tart` ready.
- The local host macOS must be 26.7 + Xcode 27.0 or macOS 27; on 26.5.1/26.6 + Xcode 27 beta, `VZMacOSInstaller` restoring a 27 IPSW stalls at 77-78% (this MacBook ran macOS 26.7.4, a fixed version).
- Provide the official `UniversalMac_27.3_26C62_Restore.ipsw`; the repository and releases contain no Apple binaries.
- The same MacBook also acts as the SSH / RealVNC client and transfer host for all subsequent steps (target Spark `<SPARK_IP>`).

### 2.3 Environment Check Scripts

Run the read-only check from the project root (full source in Appendix A.1):

```bash
bash scripts/check-env.sh
bash scripts/sync-upstream.sh      # only when updating the upstream snapshot
less upstream/src/README.md
less upstream/src/AGENTS.md
less upstream/src/docs/production.md
```

`upstream/src/` is a read-only upstream snapshot (main branch, timestamp 2026-12-25). Keep local patches, scripts, and notes in this project's `scripts/`, `docs/`, and `experiments/`.

---

## 3. Phase 1: DGX Spark Host Preparation

Run all commands on Spark: `ssh -i ~/.ssh/id_ed25519_xnulinux <HOST_USER>@<SPARK_IP>`. Reference directories under `/home/<HOST_USER>/xnulinux/`: `xnulinux-main` (upstream), `xnulinux-spark-main` (adaptation patches from <https://github.com/kk1987/xnulinux-spark>), `xnulinux` (active working tree).

### 3.1 Source Tree, 69 Patches, and Kernel Build

Create the `spark` branch working tree based on `e5dd545` at `/home/<HOST_USER>/xnulinux/xnulinux`, apply the **69 patches** from `xnulinux-spark-main/patches/` (DGX Spark / GB10, EL1 FKI, dynamic `ZONE_MOVABLE`, NVMe queues, etc.), install dependencies such as `hfsprogs` and `lzfse`, then run:

```bash
./scripts/vm-xnu-build.sh          # build kernel.macho and all native kexts
./scripts/vm-xnu-rebuild.sh        # patch, build kernel/kexts, link kernel collection
./scripts/build-slot.sh --kc /var/cache/xnulinux/ipsw/26C62/kernelcache.bin --amfi-platform 27
```

Two kernel collections are produced under `/lib/firmware/xnu/`: `kc-free.bin` (71 MB, no Apple components) and `kc.bin` (87 MB, linking Apple's official macOS 27.3 kernelcache kexts). The macOS 27.3 slot A is at `/lib/firmware/xnu/slots/A/{kc.bin,kernel.macho}`.

### 3.2 Kernel Parameters, systemd Services, and Networking

GRUB snippet `/etc/default/grub.d/99-xnulinux.cfg`:

```bash
GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT kvm-arm.mode=nvhe nokaslr log_buf_len=128M movablecore=48G"
```

Run `sudo update-grub` and reboot; 48 GB is available as `ZONE_MOVABLE`. Key host files:

| Path | Purpose |
|---|---|
| `/etc/xnulinux.conf` | Guest configuration: FKI dynamic ZONE_MOVABLE, 8 guest CPUs, 16 GB RAM, 1920x1080 framebuffer |
| `/etc/systemd/system/xnulinux.service` + `.d/lan-route.conf` | Hosted service, enabled at boot, pulls in `xnu-vnc.service` |
| `/etc/sudoers.d/xnulinux` | Passwordless sudo for `<HOST_USER>` (required by services) |
| `/etc/udev/rules.d/70-xnu-fb.rules` | Framebuffer device permissions |
| `/etc/NetworkManager/conf.d/99-xnulinux.conf` | Prevent NetworkManager from managing the `xnu0` bridge |
| `/usr/local/sbin/xnulinux-lan-route` | LAN routing helper |

### 3.3 Apple IPSW Components and Host Tools

`scripts/ipsw-tool.py fetch --version 27.3` decrypts components into `/var/cache/xnulinux/ipsw/26C62/`:

| File | Size | Description |
|---|---|---|
| `kernelcache.bin` | 79 MB | Apple 27.3 (26C62) kernelcache |
| `os_root.dmg` | 14 GB | Full APFS system container |
| `cryptex_os.dmg` | 2.8 GB | OS cryptex |
| `cryptex_app.dmg` | 52 MB | App cryptex |
| `trustcache-apple.bin` | 436 KB | Static trustcache |

Also install `blacktop/ipsw` v3.1.763 to `/usr/local/bin/ipsw`. Host graphics/integration components:

- `/opt/xnulinux/dist/XnuCpuMetal.bundle` (273 MB, Metal GPU plugin); `virglrenderer` 1.3.0 (GB10 GPU bridge / Venus).
- `/usr/local/bin/xnu-vnc` + `xnu-vnc.service`: listens on `0.0.0.0:5903`, reads `/dev/xnu-fb` directly and injects input; password file `/etc/xnulinux/vnc-password`; starts with `-swap-alt-cmd`.
- `spark-desktop-vnc.service` + `/usr/local/bin/spark-desktop-vnc`: dynamically discovers the `<HOST_USER>` user's Xorg display, probes it with `xdpyinfo`, then starts x11vnc on `5901`; `/etc/gdm3/custom.conf` enables `AutomaticLoginEnable=true` / `AutomaticLogin=<HOST_USER>` so the GNOME session is ready at boot.
- `~/.local/bin/`: `xnu-nfsd`, `xnu-docker`, `mac-gui`, `xnu-sdl-viewer`, `mac-key`, `xnu-shell`, `xnu-shell-vnc`, `xnu-clipd.py`, `xnu-trashd.py`, `xnu-brightnessd.py`, etc.
- `xnu-shell-vnc.service`: user-level systemd unit running `Xvfb :99` + `xterm` (running `xnu-shell`) + `x11vnc` in the foreground, listening on `127.0.0.1:5902` only (`-rfbportv6 5902 -no6`), used for interactive serial-console access during the PureDarwin stage.

### 3.4 PureDarwin Baseline (Optional Historical Stage)

Download PureDarwin `v2026.12.1` `puredarwin-arm64-virt-minimal`, create `/var/lib/xnulinux/pd.img` (4 GB HFS+) via `scripts/puredarwin-root.sh` and `scripts/mk-puredarwin-disk.sh`. Verify the serial console reports `Darwin puredarwin 25.5.0`, `ProductVersion: 26.5`, `/dev/xnu-fb` can be captured, and `xnu0`/dnsmasq works. After switching to macOS 27.3 this disk is retained only as a baseline.

---

## 4. Phase 2: Creating the Original macOS 27.3 Master Disk (`mac.img`) on This MacBook

> **Local collaborative disk creation**: this entire phase ran on this Apple Silicon MacBook -- download the IPSW, install the macOS 27.3 VM with `tart`, run `mk-macvm-disk.sh` to produce the original `mac.img` master disk, and upload the artifacts from this MacBook to DGX Spark.

### 4.1 Preparing This MacBook

Open an interactive terminal in the project root on this MacBook, ensure Xcode first launch is complete, then work through the disk creation script together (full source in Appendix A.3):

```bash
cd <LOCAL_PROJECT_DIR>

# One-time Xcode component setup (only if Xcode has not completed first launch locally)
open -a Xcode
sudo xcodebuild -runFirstLaunch

# Enter the local administrator password once; the script renews sudo in the background (do NOT prefix the script with sudo)
read -s -p 'Mac admin password: ' SUDO_PASS; echo; export SUDO_PASS
XNU_SRC="$PWD/upstream/src" bash scripts/make-first-macos-disk.sh
```

For non-interactive execution, set `SUDO_PASS=<password>` so the script can cache sudo via `sudo -S -v`; `IPSW=<local path>` reuses an existing IPSW, while `W=<workdir>` and `OUT=<output dir>` customize paths. The script installs Homebrew and `tart` automatically (`brew install openai/tools/tart`, with `brew trust` first on Homebrew 6.0+).

Notable built-in handling (all resulting from real troubleshooting on this MacBook):

1. Checks for normal user, arm64, background sudo credential renewal (`sudo -n true` every 30 s), and >= 100 GB free disk (150 GB recommended).
2. Keychain: checks whether `login.keychain-db` is already unlocked; an interactively logged-in MacBook normally skips this, and only when locked does it create a dedicated empty-password `xnulinux-headless.keychain-db` as the login keychain instead of changing the real keychain password.
3. Detects the discontinued `startupizer` cask and checks Xcode first-launch completion (avoiding `installationRequiresUpdate` at 0%).
4. `tart create xnumac-27.3 --from-ipsw "$IPSW"` installs macOS 27.3 with the Apple installer, reusing `~/.tart/vms/xnumac-27.3/disk.img` (`REINSTALL=1` forces reinstall).
5. Copies upstream `scripts/mk-macvm-disk.sh` to a temporary directory and changes 4 `diskutil unmount "$W/..."` calls to `diskutil unmount force "$W/..."` (avoiding `dissented by PID` failures when Defender's `dlp_agent` holds the Preboot volume), leaving the read-only upstream snapshot untouched.
6. Runs `SRC="$VM_DISK" GPU="$W/gpu/XnuCpuMetal.bundle" OUT_DIR="$OUT" bash "$PATCHED"` to emit the original master disk `mac.img` / `mac.conf` / `trustcache.bin` (default output directory `$HOME/xnulinux-first-disk/out`).

Actual first-disk reference values: original `mac.img` 47 GB (later expanded to 100 GiB on Spark); `ROOT_UUID=5230803D-A078-4430-A3B7-9963AC144538`, `BOOT_UUID=EB420AFC-39AD-4CA9-B9AB-226DAED7CC43`; 18,577 static trustcache entries.

### 4.2 Uploading Artifacts from This MacBook to DGX Spark

After configuring passwordless SSH from this MacBook to Spark, transfer the master disk directly:

```bash
scp -i ~/.ssh/id_ed25519_xnulinux "$OUT/mac.img" "$OUT/mac.conf" "$OUT/trustcache.bin" \
  <HOST_USER>@<SPARK_IP>:/var/lib/xnulinux/
```

Once the original master disk exists, all subsequent disks can be produced fully automatically from the IPSW on the Linux side via `xnulinux-mkimage`, **requiring no Mac at all**; the original `mac.img` produced here and the rollback backup on Spark serve as the recovery baseline.

---

## 5. Phase 3: Switching the Guest to macOS 27.3 and Expanding the Disk

### 5.1 One-Command Switch

Run the script in Appendix A.3 on Spark (backs up `/etc/xnulinux.conf`, installs `trustcache-mac.bin`, updates `IMAGE`/`DISK`/`MAC_CONF`/`TRUSTCACHE`/`GPU`, and restarts the service):

```bash
sudo bash scripts/deploy-switch-to-macos.sh
```

Critical fixes:

- `TRUSTCACHE` must be `xnu/trustcache-mac.bin`, relative to `/lib/firmware`; `xnu.ko` reads it via `request_firmware()` and an absolute path fails with `-ENOENT`.
- Slot A previously hit an assertion race on `cpu_flags & 0x3000` in `cpu_signal_handler_internal`; rebuild it with `XNU_ASSERTIONS=0`. The original asserted version is backed up at `/lib/firmware/xnu/slots/A.assert`.

Verify after switching:

```bash
systemctl status xnulinux
sudo journalctl -u xnulinux -n 30 --no-pager
sudo journalctl -k --no-pager | grep "darwin console:" | tail -20
```

The guest boots from `Macintosh HD` to the login desktop and receives DHCP `<GUEST_IP>`. Over the `/dev/xnu-chan0` console, enable sshd with `launchctl bootstrap system /System/Library/LaunchDaemons/ssh.plist` and add Spark's `~/.ssh/id_ed25519.pub` to `/Users/<GUEST_USER>/.ssh/authorized_keys`.

### 5.2 Guest Prerequisites: Passwordless sudo and CLT

The guest's `/etc/sudoers` includes `#includedir /private/etc/sudoers.d`; write `/etc/sudoers.d/xnu-nopasswd` (`<GUEST_USER> ALL=(ALL) NOPASSWD:ALL`) from the `/dev/xnu-chan0` root console and validate with `visudo -cf`. Note that `/dev/xnu-chan0` limits single-line command length, so write long commands to a script first and invoke it with a short console command.

Non-interactive Xcode Command Line Tools installation:

```bash
softwareupdate --list --all
sudo softwareupdate --install "Command Line Tools for Xcode 27.3-27.3" --agree-to-license
```

### 5.3 Expanding mac.img to 100 GiB

Run the script in Appendix A.4 on Spark, then expand the APFS container inside the guest:

```bash
sudo bash scripts/expand-guest-disk.sh      # stop service, sparse-extend to 100G, move P3 RecoveryOSContainer to disk tail leaving a gap, start guest
diskutil apfs resizeContainer disk0s2 0     # run inside guest macOS to absorb the gap
```

Do not move P2 directly against P3; `diskutil` fails with `-69519` without a GPT gap. Result: a 101.5 GB APFS container with ~64 GiB free.

### 5.4 Setting 1920x1080 Resolution

`xnu.ko` defaults to `fb_width=1280 fb_height=800` and `fb_max_width/height` follows the boot resolution, so writing `fb_mode` at runtime is blocked by the cap. Append to `/etc/xnulinux.conf` (backup `/etc/xnulinux.conf.bak.1920x1080`):

```
XNU_ARGS="fb_width=1920 fb_height=1080 fb_max_width=1920 fb_max_height=1080"
```

After `sudo systemctl restart xnulinux`, `xnu-vnc` reports `1920x1080`, the guest's `system_profiler SPDisplaysDataType` shows `1920 x 1080 @ 120.00Hz`, and the framebuffer dump is 8,294,416 bytes (1920x1080x4 + 16).

---

## 6. Phase 4: GPU Bridge Upgrade (Safari / Blender Fixes)

### 6.1 Root Causes

- **Safari startup crash**: `EXC_CRASH / SIGABRT`, `MTLReleaseAssertionFailure -> GLDDeviceRec::initWithDisplayMask`, with `(AppleMetalOpenGLRenderer) Unknown GPU!!` in the unified log. `XcmBackendDevice` in `XnuCpuMetal.bundle` is dynamically created inheriting `_MTLDevice` without overriding `-vendorName`, so it returns `Apple`; `AppleMetalOpenGLRenderer` only recognizes AMD/ATI/NVIDIA/Intel and aborts after `supportsFamily:1007/1005` both fail.
- **Blender GUI black screen / PSO failures**: `liboslexec.dylib` exports many `_ZN4llvm` symbols that pollute Apple `GPUCompiler`; macOS 27.3 AIR metadata (`air.arg_type_size`, `VertexDescriptor::check_layouts`) conflicts with strict checks in the old metal2vulkan bridge, causing 437 PSO creation failures; `supports_barycentric_whitelist` excludes `Virtio-GPU Venus (NVIDIA GB10)`, causing fallback to DummyBackend and a NULL-pointer crash.

### 6.2 Fix Procedure

1. Apply `patches-xnucpumetal-vendorname.patch` (Appendix B.2) to add `-vendorName` to `XcmBackendDevice`, returning `NVIDIA` based on the device name; `scripts/update-gpu-driver-guest.sh` (Appendix A.6) rebuilds and installs the plugin with `build-plugin-guest.sh`. Old driver backup: `/var/root/metal-20261228-vendor3` in the guest.
2. Fetch `metal2vulkan e57bd01c` + 17 local patches via `fetch-sources.sh` from the `spark` branch and rebuild `libxnu_m2v.dylib` as a universal binary (arm64 + arm64e, 205 `xm2v_*` symbols, arm64e PAC-rewritten with `rust-pac-rewrite.py`).
3. Apply `patches-metal2vulkan-xnulinux-lenient.patch` (Appendix B.1) to relax the strict `air.arg_type_size` and `VertexDescriptor::check_layouts` checks; PSO failures drop to 0.
4. Use `scripts/upgrade-gpu-bridge-guest.sh` (Appendix A.7) to rebuild and install both the bridge and plugin in one pass (keeping a backup at `/var/root/metal-<timestamp>`).
5. Blender side: preload `/System/Library/PrivateFrameworks/GPUCompiler.framework/Versions/32023/Libraries/libLLVM.dylib` via `LSEnvironment` in `Info.plist`; make `supports_barycentric_whitelist` always true; clear `com.apple.quarantine` and re-sign. Original binary and Info.plist backup: `/Users/<GUEST_USER>/blender-orig-backup/` in the guest.

Verify: `/tmp/metal_vendor` prints `vendorName=NVIDIA`; both `open -a Safari https://example.com` and `open -a Blender` render normally (VNC screenshot confirms the full Blender 3D viewport and sidebar). **No macOS reboot is required**: restart the affected apps only (running processes still hold the old mapping).

---

## 7. Phase 5: Guest Development Environment, Applications, and System Configuration

### 7.1 Base Development Environment (Appendix A.2)

Run `deploy-guest-env.sh` inside the guest as the auto-login admin user `<GUEST_USER>`. It installs Xcode CLT, Homebrew, core toolchains (git/gh/ripgrep/fzf/python@3.12/node@22/go/rustup/gradle/maven/openjdk@21/cmake/postgresql@17/redis/nginx/docker, etc.), 7 desktop casks (VS Code, Chrome, Firefox, iTerm2, Rectangle, The Unarchiver, VLC), package managers (uv/poetry/pnpm/yarn), and a Docker context `linux-host` pointing at `tcp://<GUEST_GATEWAY_IP>:2375`. Verified result: 90 formulas + 7 casks.

### 7.2 Global PATH and Command Wrappers

- `/etc/paths.d/homebrew` (`root:wheel 644`): `/opt/homebrew/bin` + `/opt/homebrew/sbin`, loaded by `path_helper` for all users' login shells (zsh/bash/sh).
- `/etc/zshenv` (`root:wheel 644`): idempotently prepends `/opt/homebrew/bin:/opt/homebrew/sbin` and `/usr/local/bin` (`/usr/local/bin` first), covering non-login/non-interactive zsh and `ssh <GUEST_USER>@<GUEST_IP> '...'` invocations.
- Created `/usr/local/bin` (`root:wheel 755`) with five `#!/bin/sh` wrappers (`root:wheel 755`, `exec` the real binary with `"$@"`): `google-chrome`, `code`, `soffice`, `gimp`, `gimp-console`. `gimp-console` resolves to the bundle's `gimp-console-2.10` symlink.
- The `google-chrome` wrapper also injects `--remote-debugging-port=9222` and a dedicated `--user-data-dir="$HOME/Library/Application Support/Google/Chrome-CDP"` (Chrome 159 refuses remote debugging on the default profile; explicitly passed flags are not duplicated).

Full wrapper and `/etc/zshenv` content appears in Appendix C.1.

### 7.3 OS Python 3.9.6 + pip Packages

Standardize on the OS-bundled `/usr/bin/python3` 3.9.6 (CLT) and remove the earlier Homebrew venv:

```bash
mkdir -p ~/bin
ln -sf /usr/bin/python3 ~/bin/python3
echo 'export PATH="$HOME/bin:$HOME/Library/Python/3.9/bin:$PATH"' >> ~/.zprofile

/usr/bin/python3 -m pip install --user --upgrade \
  flask lxml pillow pyautogui pyobjc pygetwindow numpy opencv-python
/usr/bin/python3 -m pip install --user --no-deps --upgrade oa_atomacos
/usr/bin/python3 -m pip install --user --upgrade pygame
```

Versions: `flask 3.1.3`, `lxml 6.2.1`, `pillow 11.3.0`, `pyautogui 0.9.54`, `pyobjc 11.1`, `pygetwindow 0.0.9`, `oa_atomacos 3.2.0`, `numpy 2.0.2`, `opencv-python 5.1.0.95`, `pygame 2.6.1` (SDL 2.28.4, official arm64 wheel).

**Critical pitfall**: `oa_atomacos` pins `pygetwindow<0.0.5`, while `pygetwindow 0.0.4` raises `NotImplementedError` on `import` under macOS. Install the 8 packages normally and `oa_atomacos` separately with `--no-deps` (its source only imports pyautogui and PyObjC frameworks). The 3 `pip check` version-lock warnings are expected. pygame's `set_mode((320,240))` + `flip()` succeeds on the real Cocoa video driver.

### 7.4 Desktop Applications and Special Cases

| Application | Version / Source | Key Configuration |
|---|---|---|
| GIMP | 2.10.38 official arm64 DMG (`https://download.gimp.org/gimp/v2.10/macos/gimp-2.10.38-arm64-1.dmg`, SHA-256 `dc1aa78a...cdf4e8` checked against `SHA256SUMS`) | Uninstalled Homebrew 3.2.8 first, installed manually to `/Applications/GIMP.app`, quarantine cleared; **do not reinstall 3.x via brew** |
| LibreOffice | 26.8.4 official DMG (SHA-256 `1629464e...`; Homebrew Cask API cached a stale SHA, so verified download directly) | Default formats and fonts below |
| Thunderbird | 162.0 (Homebrew cask) | Software compositing required under virtual Metal: set `layers.acceleration.disabled=true`, `gfx.webrender.all=false`, `gfx.webrender.software=true`, `gfx.canvas.accelerated=false` in `~/Library/Thunderbird/Profiles/ll4mfhfa.default-release/user.js` |
| Blender | 5.3.1 | See Section 6 GPU/LLVM patches |
| FreeCAD | 1.1.4 (`/Applications/FreeCAD.app`) | GLR blank-screen issue fixed by an app-local dylib plus launcher wrapper; system GPU bundle stays untouched, see Section 7.7 |
| Chrome / VS Code / Firefox / iTerm2 / Rectangle / The Unarchiver / VLC | Homebrew casks | See automation interfaces below |

- **DNS / startup notes**: add `<GUEST_IP> xnulinux` to `/etc/hosts` (backup `/etc/hosts.bak.xnulinux-mdns`) to avoid GTK3 mDNS reverse lookups on awdl0/utun link-local addresses that delayed first launch ~90 s; `open -a` over SSH may hang and leave the app in `T` state, requiring `kill -CONT` or waiting for `open` to time out. Quarantine attributes were cleared for all three large apps.

### 7.5 Automation Interfaces, Configuration, Fonts, and Extensions

1. **Chrome CDP (9222)**: wrapper injects `--remote-debugging-port=9222` with a dedicated profile; added login LaunchAgent `~/Library/LaunchAgents/com.xnulinux.chrome-cdp.plist`; `http://127.0.0.1:9222/json/version` returns Chrome 159.0.8154.113 CDP 1.3 on `127.0.0.1:9222` only.
2. **VLC HTTP (8080)**: macOS VLC 3.0.24 reads `~/Library/Preferences/org.videolan.vlc/vlcrc` (not `~/Library/Application Support/vlc/vlcrc`, which is symlinked to it). Set `extraintf=http`, `http-host=0.0.0.0`, `http-port=8080`, `http-password=<VLC_HTTP_PASSWORD>`; added `com.xnulinux.vlc-http.plist` with `KeepAlive=true`; `curl -u :<VLC_HTTP_PASSWORD> http://127.0.0.1:8080/requests/status.xml` returns `<apiversion>3</apiversion>`.
3. **VS Code**: `~/Library/Application Support/Code/User/settings.json` disables Workspace Trust (`security.workspace.trust.enabled=false`, `startupPrompt=never`, `emptyWindow=false`); installed `eval-0.0.1.vsix` from inside `vs_code/.../vscodeEvalExtension.zip` in the HuggingFace dataset `xlangai/ubuntu_osworld_file_cache` (revision `5299cebfeab1a61d5e877877aa7383595f37a512`). `code --list-extensions --show-versions` returns `undefined_publisher.eval@0.0.1`.
4. **LibreOffice default OOXML formats**: in `~/Library/Application Support/LibreOffice/4/user/registrymodifications.xcu` (backup `registrymodifications.xcu.bak.xnulinux-ooxml`), write 3 `ooSetupFactoryDefaultFilter` items: Writer -> `MS Word 2007 XML`, Calc -> `Calc MS Excel 2007 XML`, Impress -> `Impress MS PowerPoint 2007 XML`, plus `WarnAlienFormat=false`. XML validated.
5. **Fonts**: download `fonts_20250608_fixed.zip` (82,301,614 bytes, SHA-256 `3c6c9d4c...14875c`) from the root of the same HuggingFace dataset; contains 505 `.ttf/.otf` files in 42 subdirectories. Extract the original tree to `~/Library/Fonts/fonts_20250608_fixed/` and flatten all 505 font files into `~/Library/Fonts/` (deduplicating identical-content name collisions among 10 duplicates), keeping the original zip at `~/Library/Fonts/fonts_20250608_fixed.zip`. After `/opt/homebrew/bin/fc-cache -f ~/Library/Fonts`, `fc-match "Paytone One"` resolves to `~/Library/Fonts/PaytoneOne-Regular.ttf`, and `CTFontCreateWithName` resolves Paytone One, Cambria, Poppins, Inter, Open Sans, Lato, Roboto, Montserrat, Microsoft JhengHei, etc.

Appendix C.2-C.5 provide the LaunchAgent plists, `vlcrc`, `settings.json`, and registrymodifications.xcu snippets.

### 7.6 TCC Permissions and Service Hardening

The guest has `csrutil status` enabled, but root can write the system TCC.db (`/Library/Application Support/com.apple.TCC/TCC.db`). Generate real `csreq` blobs with PyObjC `SecRequirementCopyData` and grant four services (`kTCCServiceAccessibility`, `kTCCServiceScreenCapture`, `kTCCServiceSystemPolicyAllFiles`, `kTCCServiceAutomation` + `kTCCServiceAppleEvents`, plus `kTCCServiceDeveloperTool`) with `auth_value=2, auth_reason=4, auth_version=1`:

- `/usr/bin/python3`: an Xcode CLT shim whose actual running process is `.../Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python` (`com.apple.python3`); grant all three identities. Backup: `TCC.db.bak.python3-1798610496`.
- `/opt/homebrew/bin/code`: an unsigned symlink to `.../Visual Studio Code.app/Contents/Resources/app/bin/code`, whose signed runtime is `com.microsoft.VSCode` (`.../MacOS/Code`, team `UBF8T346G9`). Grant all five identities (including `/usr/local/bin/code`) with the real 160-byte `csreq`. Backup: `TCC.db.bak.code-1798613308`.
- **SSH responsible processes**: over SSH, tccd attributes checks to `/usr/libexec/sshd-keygen-wrapper` / `sshd-session` (and their bundle IDs); grant them too or `AXIsProcessTrusted()` stays False.
- **GUI Terminal responsible process**: launching `code` from a GUI Terminal attributes to `com.apple.Terminal`; grant Accessibility, Screen Recording, and Full Disk Access there.
- Automation targets: 12 bundle IDs pre-authorized (Finder, System Events, Terminal, iTerm2, Safari, Chrome, VS Code, GIMP, LibreOffice, Thunderbird, Mail, plus `UNUSED` wildcard).
- After edits, run `sudo launchctl kickstart -k system/com.apple.tccd.system` and `sudo launchctl kickstart -k gui/501/com.apple.tccd` (tccd ignores SIGTERM and caches the old database).

**Disabling AirPlay Receiver to free port 5000**:

```bash
defaults write com.apple.airplay AirPlayReceiverEnabled -bool false
sudo defaults write /Library/Preferences/com.apple.AirPlayXPCHelper AirPlayReceiverEnabled -bool false
sudo launchctl disable gui/501/com.apple.AirPlayReceiverLaunchAgent
launchctl bootout gui/501/com.apple.AirPlayReceiverLaunchAgent
```

To re-enable later: `sudo launchctl enable gui/501/com.apple.AirPlayReceiverLaunchAgent`, then turn on AirPlay Receiver in System Settings.

<a id="s77"></a>
### 7.7 FreeCAD 1.1.4 Blank-Screen Fix (GLR Rendering Adaptation)

FreeCAD 1.1.4 (`/Applications/FreeCAD.app`) originally showed a window frame with a blank white content area and could then crash. Qt 6 / QRhi OpenGL rendering goes through `AppleMetalOpenGLRenderer` (GLR) into the virtual Metal device, where five layered faults stacked up:

1. `XcmBackendDevice -newGLDrawable` was stubbed by `XnuCpuMetal`, so GLR received a null drawable.
2. `gfxIODataBindSurface` (indirect trampoline at `GLDLibrary +0x28`) returned `0xE00002BC` for WindowServer surface IDs, so `setDrawableSurface:` was never reached.
3. The GLR cache key `oldSid` did not match newly allocated IOSurface IDs; `metal2vulkan` also requires BGRA, 256-byte-aligned `kIOSurfaceBytesPerRow`, and explicit `kIOSurfaceAllocSize`.
4. The `IOSurfaceLookup` wrapper object suffered a use-after-free under ARC; `CFRetain` then hit a PAC `autda` signature trap.
5. The replacement surface is only visible inside the process, so a transparent overlay window mirrors it 1:1 back onto the desktop, aligned with `contentLayoutScreen` and the first non-black source row (measured at 112).

**Final approach**: a single app-local dylib `freecad-glr.dylib` plus a 146-byte POSIX sh wrapper at `Contents/MacOS/FreeCAD`, injecting via `DYLD_INSERT_LIBRARIES` into the `freecad` process (guarded by `getprogname()`). System `/Library/GPUBundles/XnuCpuMetal.bundle` was restored to stock; no system plugin changes are required. The full five-layer root-cause analysis, 24 experiment rounds, PoC source, and screenshots are in [docs/FreeCAD_GLR_%E4%BF%AE%E5%A4%8D%E8%AF%B4%E6%98%8E.md](docs/FreeCAD_GLR_%E4%BF%AE%E5%A4%8D%E8%AF%B4%E6%98%8E.md) and `experiments/freecad-glr/`.

Build and install (already applied in the guest; `gldrawable24.m` is in `experiments/freecad-glr/`):

```bash
clang -fobjc-arc -framework Foundation -framework AppKit \
      -framework CoreGraphics -framework IOSurface \
      -o /tmp/glfix/gldrawable24.dylib -dynamiclib /tmp/glfix/gldrawable24.m

APP=/Applications/FreeCAD.app
sudo cp /tmp/glfix/gldrawable24.dylib "$APP/Contents/Frameworks/freecad-glr.dylib"
sudo cp -p "$APP/Contents/MacOS/FreeCAD" "$APP/Contents/MacOS/FreeCAD.orig"   # first time only
sudo bash -c 'cat > "$1" <<"W"
#!/bin/sh
export DYLD_INSERT_LIBRARIES="/Applications/FreeCAD.app/Contents/Frameworks/freecad-glr.dylib"
exec "$(dirname "$0")/FreeCAD.orig" "$@"
W
' _ "$APP/Contents/MacOS/FreeCAD"
sudo chmod 755 "$APP/Contents/MacOS/FreeCAD"
sudo codesign -s - --force --preserve-metadata=entitlements "$APP"
```

Verification: `pkill -f 'Resources/bin/freecad'; open -a /Applications/FreeCAD.app` keeps the process alive with all three toolbar rows, Start Page, Model tree, and status bar fully rendered. The log shows `GLFIX24 ... detected source Y offset = 112 (surface 3497x1080)`; `setDrawableSurface sid=354/355` and `lookupIOSurfaceAtIndex:0/1` behave normally without `CFRetain` crashes. Pressing the Start Page `Done` button via AX switches pages and mouse interaction works.

Rollback:

```bash
sudo cp -f /Applications/FreeCAD.app/Contents/MacOS/FreeCAD.orig \
           /Applications/FreeCAD.app/Contents/MacOS/FreeCAD
sudo codesign -s - --force /Applications/FreeCAD.app
```

**Known limitations**: this is a "shadow surface + transparent mirror" PoC workaround that CPU-copies and R/B-swaps a 3497x1080 surface every 100 ms, adding overhead during high-frame-rate 3D work; full-screen and multi-display scenarios still need validation. The proper fix is to resolve the WindowServer-to-client IOSurface mach port / permission handshake or populate the `GLDLibrary` trampoline table, and fold the drawable, exact-sid pool, and wrapper-cache logic into the GPU bridge.

<a id="s78"></a>

### 7.8 Apple ID Sign-In Prerequisites and Known Limitations (Verified 2027-01-01)

> This section records the verified prerequisites and hardware-level limitations for signing in to Apple ID / iCloud in the guest. Basic sign-in can be attempted, but server-side device verification is outside local configuration control.

**Verified prerequisites**

| Item | Result |
|---|---|
| Network and Apple endpoints | DHCP `<GUEST_IP>`, gateway `<GUEST_GATEWAY_IP>`; `idmsa.apple.com` 200, `buy.itunes.apple.com` 200, `itunes.apple.com` 301 (HTTP 403 on the `appleid.apple.com` root path is normal) |
| Time synchronization | Network time enabled, guest clock matches current time, time zone `US/Pacific`; Apple ID sign-in is sensitive to clock drift, and this check passes |
| GUI session and keychain | Auto-login user `<GUEST_USER>`, both `/etc/kcpassword` and `~/Library/Keychains/login.keychain-db` present, `com.apple.loginwindow` running |
| System permissions | The four TCC permissions configured in Section 7.6 are active and are not a blocker for Apple ID sign-in |

**Sign-in procedure**

1. Connect to `<SPARK_IP>:5903` with RealVNC to open the macOS desktop, then sign in under **System Settings -> Apple Account / iCloud / App Store**. **Do not attempt this over SSH**: under SSH, `security show-keychain-info` reports `User interaction is not allowed` and `login.keychain-db` stays locked, so the sign-in, two-factor code, and "Trust this computer" dialogs cannot appear.
2. Ensure the login keychain password matches the account password (both `<GUEST_PASSWORD>` by default). If the keychain password was changed separately, sync it first via **Keychain Access -> Change Keychain Password**, otherwise Apple ID credentials cannot be stored and sign-in will be requested repeatedly.
3. Enter the Apple ID password, supply the 6-digit verification code from a trusted device, and when prompted "Trust this computer", choose Trust and enter `<GUEST_PASSWORD>` to store the device credential in the keychain.

**Apple Account adaptation patches already applied**

Among the 69 patches from `xnulinux-spark` (<https://github.com/kk1987/xnulinux-spark>) used by this deployment, `0007` keeps FairPlayIOKit and improves the kernel collection plus Wi-Fi/USB drivers, `0008` writes a Wi-Fi MAC into `/chosen` for Absinthe signing to enable Apple Account sign-in, and `0022` removes the 60 s `mobileactivationd` and 600 s two-factor waits from `mk-macvm-disk.sh`. **Apple Account / iCloud / App Store sign-in therefore has a concrete adaptation path**; if the UI stalls at activation or two-factor verification, follow that project's `guest/LaunchDaemons/local.xnulinux.bootout-mobileactivation.plist` and `AKDisablePiggy` approach, and confirm the guest's `/chosen` Wi-Fi MAC and wireless driver are present.

**Hardware trust-chain limitation (important)**

The guest reports hardware identity `VirtualMac2,1`, serial `<GUEST_SERIAL>`, chip `Cortex-X925`, and OS Loader `<GUEST_OS_LOADER>`, with **no Secure Enclave** (`AppleSEP` / `SecureEnclave` counts are both 0 in `ioreg`). This mainly affects services requiring proof from a real Mac's Secure Enclave (such as FaceTime and iMessage server registration, plus Find My and Apple Pay), which is a hardware trust-chain and Apple server-policy limitation that cannot be enabled by a local switch or legitimately bypassed. For mail, use Thunderbird with IMAP/SMTP instead; if a specific GUI error appears, use it to distinguish network/keychain problems from a rejected device attestation.

---

## 8. Phase 6: Access Endpoints, Ports, and Rollback Backup

### 8.1 Port Allocation

| Port | Purpose |
|---|---|
| `5900` | **Free**, reserved for other applications (no IPv4/IPv6 listener) |
| `5901` | Spark Ubuntu GNOME desktop (`spark-desktop-vnc.service`, password `/etc/xnulinux/vnc-ubuntu-pass`) |
| `5902` | Loopback-only `127.0.0.1` kernel console (`xnu-shell-vnc.service`) |
| `5903` | xnulinux macOS desktop (`xnu-vnc.service`, password `/etc/xnulinux/vnc-password`) |
| `5000` | Freed (AirPlay Receiver persistently disabled) |
| `8080` | VLC HTTP (`<apiversion>3</apiversion>`) |
| `9222` | Chrome CDP (`127.0.0.1` only) |

Both desktops use classic VNC Authentication (RFB 003.008, security type 2, no TLS). RealVNC Viewer 7.x requires setting **File -> Preferences -> Expert -> Encryption** to `Server` or `PreferOff`; the default `AlwaysMaximum` produces `No matching security types`. A more secure alternative is to change `xnu-vnc.service` back to `-listen 127.0.0.1` and use an SSH tunnel: `ssh -N -L 5903:127.0.0.1:5903 -i ~/.ssh/id_ed25519_xnulinux <HOST_USER>@<SPARK_IP>`.

Access commands:

```bash
ssh -i ~/.ssh/id_ed25519_xnulinux <HOST_USER>@<SPARK_IP>                    # Spark host
ssh -i ~/.ssh/id_ed25519 <GUEST_USER>@<GUEST_IP>                               # macOS guest
open vnc://<SPARK_IP>:5903                                            # macOS desktop
# Ubuntu desktop: connect VNC client to <SPARK_IP>::5901 (or single colon :1)
```

Boot persistence: `xnulinux.service` (which pulls in `xnu-vnc.service` via `WantedBy=xnulinux.service`) and `spark-desktop-vnc.service` are enabled in `multi-user.target`; GDM autologin for `<HOST_USER>` is enabled; `/usr/local/bin/spark-desktop-vnc` discovers the X11 socket dynamically rather than assuming `:0` or `:1`. A full Spark reboot was verified to restore all ports automatically.

### 8.2 Rollback Backup Created in This Run

On 2026-12-29 (Spark local time 2026-12-30 14:56), after a clean guest shutdown, stopping `xnulinux.service` and `xnu-vnc.service`, and confirming `xnu.ko` was unloaded and `fuser` reported no holders, a byte-identical rollback backup was created:

- Backup directory: `/var/lib/xnulinux/backups/rollback-20261230-145607/` (mode 700)
- Contents: `mac.img` (100 GiB sparse image, 61 GiB allocated), `mac.conf`, `trustcache.bin`, `SHA256SUMS`
- SHA-256: `2abd16f941955cdf9208f47af76cb53cda0cbf6f09a1ede5eb8b36b6b6344bf3  mac.img` (`cmp -s` byte comparison passed)
- Current state: macOS guest is **shut down** with `xnulinux.service` and `xnu-vnc.service` inactive; `spark-desktop-vnc.service` remains active.

**Resume normal boot**:

```bash
sudo systemctl start xnulinux xnu-vnc
```

**Roll back to the backup** (stop, verify, overwrite, start):

```bash
ssh -i ~/.ssh/id_ed25519_xnulinux <HOST_USER>@<SPARK_IP> "ssh -i ~/.ssh/id_ed25519 <GUEST_USER>@<GUEST_IP> 'sudo shutdown -h now'" || true
sudo systemctl stop xnulinux xnu-vnc
cd /var/lib/xnulinux/backups/rollback-20261230-145607 && sha256sum -c SHA256SUMS
sudo cp --sparse=always -p mac.img /var/lib/xnulinux/mac.img
sudo cp -p mac.conf trustcache.bin /var/lib/xnulinux/
sudo install -m 644 trustcache.bin /lib/firmware/xnu/trustcache-mac.bin
sudo systemctl start xnulinux xnu-vnc
```

### 8.3 Verification Command

```bash
ssh <HOST_USER>@<SPARK_IP> 'cat /proc/cmdline; systemctl is-active xnulinux xnu-vnc spark-desktop-vnc; \
  systemctl --user is-active xnu-shell-vnc.service; \
  ss -ltnp | grep -E "5901|5902|5903"; \
  lsmod | grep -E "^(fki|xnu) "; \
  ls -lh /lib/firmware/xnu/ /lib/firmware/xnu/slots/A/ /var/cache/xnulinux/ipsw/26C62/'
```

---

## 9. Troubleshooting Quick Reference

| Symptom | Cause / Fix |
|---|---|
| `xnu-vnc` (5903) blank | Guest has no WindowServer (normal in PureDarwin stage); macOS desktop provides a picture once booted, or use the `127.0.0.1:5902` kernel console |
| `x11vnc` exits repeatedly | Unsupported `-port`; use `-rfbport <v4> -rfbportv6 <v6>`; check password file permissions and MIT-SHM (add `-noshm` if needed) |
| `RealVNC: No matching security types` | Set Expert `Encryption` to `Server` / `PreferOff` |
| IPSW downloaded into `/` | In `make-first-macos-disk.sh`, `$W` must be defined before `$IPSW` (already fixed) |
| `startupizer` cask discontinued | Remove its line from Brewfile/dotfiles, run `brew uninstall --cask startupizer`, then rerun |
| `Volume Preboot ... failed to unmount: dissented by PID ... dlp_agent` | Defender DLP holds the volume; the script force-unmounts all 4 spots and reuses `~/.tart/vms/xnumac-27.3/disk.img` on rerun |
| `Installing OS... 0%` reports `A software update is required` | Xcode has not completed first launch; run `open -a Xcode` / `sudo xcodebuild -runFirstLaunch`, reboot, and rerun |
| `tart` stalls at 77-78% on a 27 IPSW | Host requires macOS 26.7 + Xcode 27.0 or macOS 27 |
| `brew install tart` cannot find formula | `brew install openai/tools/tart`; on Homebrew 6.0+ run `brew trust --formula openai/tools/tart openai/tools/softnet` and set `HOMEBREW_NO_ASK=1` |
| `SecKeychainUnlock login.keychain: ... not correct` | Script checks the unlocked state first; an interactive MacBook session normally skips this and only creates a dedicated empty-password keychain when locked |
| Homebrew says `Don't run this as root!` | Run as a normal user; the script requests sudo internally via `sudo -v` |
| `sudo -n true` fails | With `timestamp_timeout=0`, temporarily add `<user> ALL=(ALL) NOPASSWD:ALL` via `sudo visudo` and remove it after disk creation |
| Absolute `TRUSTCACHE` path gives `-ENOENT` | Use `xnu/trustcache-mac.bin` (relative to `/lib/firmware`) |
| Guest serial console has no echo | `/dev/xnu-chan0` has no tty echo; use `xnu-shell` or read `darwin console:` from `journalctl -k` |
| Guest Homebrew cannot write `/opt/homebrew` | Write `/etc/sudoers.d/xnu-nopasswd` from `/dev/xnu-chan0` and validate with `visudo -cf` |
| `xcode-select --install` only shows a dialog | `sudo softwareupdate --install "Command Line Tools for Xcode 27.3-27.3" --agree-to-license` |
| `No available formula "rust-up"` | The formula is `rustup`; also populate `~/.cargo/bin` and run `rustup default stable` |
| `diskutil apfs resizeContainer` fails with `-69519` | A GPT gap between P2 and P3 is required; move P3 to the disk tail as in `expand-guest-disk.sh` |
| Chrome refuses to open port 9222 | Chrome 159+ requires a non-default `--user-data-dir` (handled by the wrapper) |
| VLC 8080 unresponsive | Real config is `~/Library/Preferences/org.videolan.vlc/vlcrc`; LaunchAgent uses `KeepAlive=true` |
| `cliclick` / Python reports missing Accessibility | Grant TCC to the relevant identity and SSH responsible process per Section 7.6, then restart tccd |
| Thunderbird black content | Disable hardware compositing in `user.js` (Section 7.4) |
| Safari / Blender GPU crash or black screen | Apply the Section 6 GPU bridge upgrade and Blender patches; restart apps, no macOS reboot needed |
| FreeCAD 1.1.4 blank screen or missing toolbar buttons | Install `freecad-glr.dylib` and the launcher wrapper per Section 7.7; check for `GLFIX24 ... detected source Y offset = 112` in the log; leave system `XnuCpuMetal.bundle` untouched |
| Apple ID sign-in fails / "This device cannot be verified" | Follow Section 7.8: sign in on the `5903` GUI desktop, sync the keychain password, and complete two-factor verification; if device attestation is rejected because there is no Secure Enclave, this is a hardware trust-chain limitation, and mail can be handled with Thunderbird IMAP/SMTP |

---

## Appendix A: All Deployment Scripts (Complete Source)

Below are the complete contents of all 8 scripts in the project's `scripts/` directory, matching the repository files verbatim apart from English translation of comments and status strings in this English edition.

### A.1 `scripts/sync-upstream.sh`

```bash
#!/usr/bin/env bash
# Fetch AFK-surf/xnulinux main branch source snapshot into upstream/src
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UPSTREAM_DIR="$ROOT/upstream"
URL="https://codeload.github.com/AFK-surf/xnulinux/tar.gz/refs/heads/main"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "==> Downloading Upstream source snapshot: $URL"
curl -fL --retry 2 --connect-timeout 15 -o "$TMP/src.tar.gz" "$URL"

echo "==> Verifying and extracting"
tar -tzf "$TMP/src.tar.gz" >/dev/null
tar -xzf "$TMP/src.tar.gz" -C "$TMP"

if [ ! -d "$TMP/xnulinux-main" ]; then
  echo "ERROR: xnulinux-main directory not found after extraction" >&2
  exit 1
fi

echo "==> Updating upstream/src and archive"
rm -rf "$UPSTREAM_DIR/src"
mv "$TMP/xnulinux-main" "$UPSTREAM_DIR/src"
cp "$TMP/src.tar.gz" "$UPSTREAM_DIR/xnulinux-main.tar.gz"

echo "Done: upstream snapshot updated at $UPSTREAM_DIR/src"
echo "File timestamp：$(stat -f '%Sm' "$UPSTREAM_DIR/src/README.md" 2>/dev/null || stat -c '%y' "$UPSTREAM_DIR/src/README.md")"
```

### A.2 `scripts/check-env.sh`

```bash
#!/usr/bin/env bash
# Check local host against xnulinux requirements (read-only, no system changes)
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARCH="$(uname -m)"
OS="$(uname -s)"
WARN=0

line() { printf '%-34s %s\n' "$1" "$2"; }
warn() { WARN=$((WARN + 1)); printf '  [!] %s\n' "$1"; }

echo "== xnulinux environment check =="
line "Architecture (requires arm64)" "$ARCH"
if [ "$ARCH" != "arm64" ] && [ "$ARCH" != "aarch64" ]; then
  warn "xnulinux only supports arm64, got $ARCH"
fi

line "Operating system" "$OS"
case "$OS" in
  Linux)
    KVER="$(uname -r)"
    line "Linux kernel" "$KVER"
    PAGESIZE="$(getconf PAGESIZE 2>/dev/null || echo unknown)"
    line "Page size (requires 4096)" "$PAGESIZE"
    [ "$PAGESIZE" = "4096" ] || warn "Page size is not 4 KiB; fki.ko is incompatible"
    MEM_KB="$(awk '/MemTotal/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
    line "Total memory (requires >= 16 GB)" "$((MEM_KB / 1024 / 1024)) GB"
    [ "$MEM_KB" -ge 16777216 ] || warn "Less than 16 GB of memory"
    if [ -r /proc/cpuinfo ]; then
      if grep -qi 'pauth' /proc/cpuinfo; then
        line "PAC (FEAT_PAuth)" "detected"
      else
        line "PAC (FEAT_PAuth)" "not confirmed in /proc/cpuinfo"
        warn "Confirm CPU supports PAC or fki.ko will refuse to load"
      fi
    fi
    ;;
  Darwin)
    SWVER="$(sw_vers -productVersion 2>/dev/null || echo unknown)"
    line "macOS version" "$SWVER"
    MEM_BYTES="$(sysctl -n hw.memsize 2>/dev/null || echo 0)"
    line "Total memory" "$((MEM_BYTES / 1024 / 1024 / 1024)) GB"
    warn "This is macOS, not an arm64 Linux host; compiling/loading xnu.ko requires arm64 Linux"
    ;;
  *) warn "Unknown OS $OS; verify requirements manually" ;;
esac

if command -v xcode-select >/dev/null 2>&1; then
  XCODE_PATH="$(xcode-select -p 2>/dev/null)" || XCODE_PATH=""
  if [ -n "$XCODE_PATH" ] && [ -d "$XCODE_PATH" ]; then
    line "Xcode / CLT" "$XCODE_PATH"
  else
    line "Xcode / CLT" "not installed"
    warn "Creating the system disk and building GPU components requires a Mac with Xcode"
  fi
fi

line "Upstream source snapshot" "$([ -f "$ROOT/upstream/src/README.md" ] && echo "ready" || echo "missing; run scripts/sync-upstream.sh")"
[ -f "$ROOT/upstream/src/README.md" ] || WARN=$((WARN + 1))

echo
if [ "$WARN" -eq 0 ]; then
  echo "Result: environment meets requirements (still verify EL1 / TCR details per docs/requirements.md)."
else
  echo "Result: $WARN items need attention; see docs/requirements.md."
fi
```

### A.3 `scripts/make-first-macos-disk.sh`

```bash
#!/bin/bash
# Run once on an Apple Silicon Mac (macOS 26.7 + Xcode 27.0 or macOS 27 host) to create the first macOS 27.3 system disk for xnulinux.
# Target: this Apple Silicon MacBook (local interactive disk creation).
# Outputs: mac.img / mac.conf / trustcache.bin, then transfer to DGX Spark (<SPARK_IP>).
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

echo "=== Pre-flight checks ==="
if [ "$(id -u)" -eq 0 ]; then
  echo "Run as a normal user (without sudo): Homebrew refuses to run as root" >&2
  exit 1
fi
[[ $(uname -m) == "arm64" ]] || { echo "Must run on an Apple Silicon (arm64) Mac" >&2; exit 1; }
# macOS does not include /etc/sudoers.d by default; do not rely on writing a passwordless sudoers file.
# Instead cache sudo credentials after one password entry and refresh them in the background during the long run.
if ! sudo -n true 2>/dev/null; then
  if [ -t 0 ]; then
    echo "Administrator privileges required: enter the local login password once below (auto-renewed throughout)"
    sudo -v || { echo "Failed to obtain sudo privileges" >&2; exit 1; }
  elif [ -n "${SUDO_PASS:-}" ]; then
    echo "$SUDO_PASS" | sudo -S -v -p '' || { echo "Invalid SUDO_PASS" >&2; exit 1; }
  else
    echo "Administrator privileges required: run this script in an interactive terminal or set SUDO_PASS=<password>" >&2
    exit 1
  fi
  ( while true; do sudo -n true 2>/dev/null || break; sleep 30; done ) &
  SUDO_KEEPALIVE_PID=$!
  trap 'kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true' EXIT
  if ! sudo -n true 2>/dev/null; then
    echo "sudo credential timestamp did not take effect (timestamp_timeout=0?); temporarily add via 'sudo visudo':" >&2
    echo "  $(whoami) ALL=(ALL) NOPASSWD:ALL" >&2
    echo "Save, verify 'sudo -n true && echo OK', then rerun; remove that line after disk creation." >&2
    exit 1
  fi
fi
# On macOS 26.5.1/26.6 + Xcode 27 beta, VZMacOSInstaller restoring a 27 IPSW stalls at 77-78%;
# fixed on hosts running 26.7 + Xcode 27.0 or macOS 27.
sw_vers
host_major=$(sw_vers -productVersion | cut -d. -f1)
host_minor=$(sw_vers -productVersion | cut -d. -f2)
if [ "$host_major" -lt 26 ] || { [ "$host_major" -eq 26 ] && [ "$host_minor" -lt 7 ]; }; then
  echo "NOTE: Host is macOS ${host_major}.${host_minor}; if installation stalls at 77-78%, upgrade to 26.7+/Xcode 27.0 or macOS 27"
fi
avail=$(df -g "$HOME" | awk 'NR==2{print $4}')
echo "Free disk space: ${avail} GB (150 GB or more recommended)"
[ "$avail" -ge 100 ] || { echo "Insufficient disk space (need >= 100 GB); expand or clean up and retry" >&2; exit 1; }
# On macOS 15+ Virtualization.framework needs an unlocked login.keychain
# On an interactively logged-in MacBook login.keychain-db is usually unlocked, so skip;
# If still locked (for example in an SSH-only session), create a dedicated empty-password
# keychain instead of changing the real login keychain password.
echo "=== Preparing headless login.keychain ==="
if security dump-keychain "$HOME/Library/Keychains/login.keychain-db" >/dev/null 2>&1; then
  echo "login.keychain already unlocked, skipping"
else
  HC="$HOME/Library/Keychains/xnulinux-headless.keychain-db"
  if [ ! -f "$HC" ]; then
    security create-keychain -p '' "$HC" || { echo "Failed to create headless keychain" >&2; exit 1; }
  fi
  security unlock-keychain -p '' "$HC" || { echo "Failed to unlock headless keychain" >&2; exit 1; }
  security list-keychains -d user -s "$HC" "$(security list-keychains -d user | tr -d ' "')" >/dev/null
  security login-keychain -s "$HC" || { echo "Failed to set login keychain" >&2; exit 1; }
  echo "Enabled headless keychain: $HC"
fi

# Homebrew 6.0+ enables interactive ask mode by default; disable it in scripts
export HOMEBREW_NO_ASK=1

if ! command -v brew >/dev/null 2>&1; then
  echo "=== Installing Homebrew ==="
  NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  eval "$(/opt/homebrew/bin/brew shellenv)"
fi

# Check for disabled casks (e.g. startupizer, disabled by Homebrew on 2026-01-05),
# often left over from personal Brewfile/dotfiles and breaking any brew install run.
if grep -rni "startupizer" "$HOME/.Brewfile" "$HOME/Brewfile" "$HOME/.config/homebrew/Brewfile" "$HOME/.zshrc" "$HOME/.zprofile" 2>/dev/null; then
  echo "WARNING: disabled cask 'startupizer' found in the above config; remove those lines and rerun" >&2
fi

if ! command -v tart >/dev/null 2>&1; then
  echo "=== Installing tart ==="
  # tart has moved out of homebrew-core and is now provided by the official openai/tools tap;
  # Homebrew 6.0+ requires trusting formulas from third-party taps first.
  if brew --version | grep -qE '^Homebrew 6\.'; then
    brew trust --formula openai/tools/tart openai/tools/softnet 2>/dev/null || true
  fi
  if ! brew install openai/tools/tart; then
    echo "openai/tools/tart install failed; trying legacy formula name tart ..." >&2
    brew install tart
  fi
fi

echo "=== Preparing xnulinux upstream source ==="
mkdir -p "$W"
if [ ! -d "$XNU_SRC/scripts" ]; then
  git clone --depth 1 "$XNU_REPO" "$XNU_SRC"
fi

echo "=== Downloading Metal GPU plugin ==="
mkdir -p "$W/gpu"
[ -d "$W/gpu/XnuCpuMetal.bundle" ] || {
  curl -fSL "$BUNDLE" -o "$W/XnuCpuMetal.bundle.tar.gz"
  tar -xzf "$W/XnuCpuMetal.bundle.tar.gz" -C "$W/gpu"
}

# Installing a guest from a macOS 27 IPSW requires Xcode 27 on the host with first-launch components installed;
# otherwise VZMacOSInstaller fails at 0% with VZError.Code.installationRequiresUpdate
# ("A software update is required to complete the installation").
if [ "${XNU_SKIP_XCODE_CHECK:-0}" != "1" ] && [ -d /Applications/Xcode.app ] && [ ! -d "$HOME/Library/Developer/Xcode" ]; then
  echo "Detected /Applications/Xcode.app has not completed first launch (missing ~/Library/Developer/Xcode)" >&2
  echo "Run 'open -a Xcode' first to complete first launch and additional component installation (or 'sudo xcodebuild -runFirstLaunch')," >&2
  echo "then rerun; otherwise tart installation from the 27 IPSW reports 'A software update is required' at 0%." >&2
  echo "(If components are confirmed complete, set XNU_SKIP_XCODE_CHECK=1 to skip this check)" >&2
  exit 1
fi

VM_DISK="$HOME/.tart/vms/$VM/disk.img"
if [ "${REINSTALL:-0}" = "1" ] || [ ! -s "$VM_DISK" ]; then
  echo "=== Installing macOS 27.3 with the Apple installer via Virtualization.framework ==="
  echo "(~24 GB IPSW download + install, about 20-60 minutes)"
  if [ ! -f "$IPSW" ]; then
    curl -fSL --retry 5 -o "$IPSW" "$IPSW_URL"
  fi
  tart delete "$VM" 2>/dev/null || true
  tart create "$VM" --from-ipsw "$IPSW"
else
  echo "=== Reusing installed macOS 27.3 VM disk：$VM_DISK ==="
  echo "(Set REINSTALL=1 and rerun to reinstall)"
fi

echo "=== Generating xnulinux disk, config, and static trustcache ==="
[ -e "$OUT" ] && { echo "$OUT already exists; move it away first" >&2; exit 1; }
# Security agents such as Microsoft Defender can hold the Preboot volume, causing plain diskutil unmount to fail
# ("dissented by PID ... dlp_agent"), making the upstream script exit before writing outputs and delete its staging directory.
# All writes and sync have completed; force-unmount allows normal output without modifying the read-only upstream snapshot.
PATCH_ROOT="$W/xnulinux-patched"
case "$(cd "$XNU_SRC" && pwd -P)" in
  "$PATCH_ROOT"/*) echo "XNU_SRC is inside the temporary patch directory and cannot be copied" >&2; exit 1;;
esac
rm -rf "$PATCH_ROOT"
mkdir -p "$PATCH_ROOT"
cp -R "$XNU_SRC/." "$PATCH_ROOT/"
PATCHED="$PATCH_ROOT/scripts/mk-macvm-disk.sh"
sed -i '' 's/diskutil unmount "\$W\//diskutil unmount force "\$W\//g' "$PATCHED"
patched_n=$(grep -c 'diskutil unmount force "\$W/' "$PATCHED" || true)
[ "$patched_n" -eq 4 ] || { echo "Unexpected number of unmount patch replacements：$patched_n(expected 4)" >&2; exit 1; }
echo "Added force to $patched_n unmount calls"
SRC="$VM_DISK" \
GPU="$W/gpu/XnuCpuMetal.bundle" \
OUT_DIR="$OUT" \
bash "$PATCHED"

echo "=== Done; outputs are ==="
ls -lh "$OUT"
echo
echo "Transfer these three files to DGX Spark (<SPARK_IP>):"
echo "  scp -i ~/.ssh/id_ed25519_xnulinux $OUT/mac.img $OUT/mac.conf $OUT/trustcache.bin <HOST_USER>@<SPARK_IP>:/var/lib/xnulinux/"
echo "(After creating the master disk on this MacBook, continue the transfer and deployment from this same machine)"
```

### A.4 `scripts/deploy-switch-to-macos.sh`

```bash
#!/usr/bin/env bash
# Run on DGX Spark (arm64 Linux) once mac.img / mac.conf / trustcache.bin are in place
# to switch the xnulinux guest from PureDarwin to macOS 27.3 and restart xnulinux.service.
# Usage: sudo bash deploy-switch-to-macos.sh [artifact dir, default /var/lib/xnulinux]
set -euo pipefail

DIR="${1:-/var/lib/xnulinux}"
CONF="/etc/xnulinux.conf"
TRUSTCACHE="/lib/firmware/xnu/trustcache-mac.bin"
SLOT_A="/lib/firmware/xnu/slots/A"

echo "=== Pre-flight checks ==="
[[ $(uname -m) == "aarch64" || $(uname -m) == "arm64" ]] || { echo "Must run on arm64 Linux" >&2; exit 1; }
[[ $EUID -eq 0 ]] || { echo "Please run with sudo" >&2; exit 1; }
for f in mac.img mac.conf trustcache.bin; do
  [[ -s "$DIR/$f" ]] || { echo "Missing artifact: $DIR/$f" >&2; exit 1; }
done
for key in ROOT_UUID BOOT_UUID; do
  grep -q "^${key}=." "$DIR/mac.conf" || { echo "mac.conf missing $key" >&2; exit 1; }
done
[[ -s "$SLOT_A/kc.bin" && -x "$SLOT_A/kernel.macho" ]] || { echo "Incomplete slot A kernel collection: $SLOT_A" >&2; exit 1; }

echo "=== Backing up current config ==="
cp -a "$CONF" "${CONF}.bak.$(date +%Y%m%d-%H%M%S)"

echo "=== Installing static trustcache ==="
install -m 644 "$DIR/trustcache.bin" "$TRUSTCACHE"

echo "=== Updating $CONF ==="
python3 - "$CONF" "$DIR" "$TRUSTCACHE" <<'PY'
import sys
from pathlib import Path

conf, directory, trustcache = map(Path, sys.argv[1:])
updates = {
    "IMAGE": "xnu/slots/A/kc.bin",
    "DISK": str(directory / "mac.img"),
    "MAC_CONF": str(directory / "mac.conf"),
    # xnu.ko reads trustcache via request_firmware(); path must be relative to /lib/firmware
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

echo "=== Restarting hosted service ==="
systemctl restart xnulinux
sleep 3
systemctl --no-pager status xnulinux | head -20 || true
echo
echo "=== Verification commands ==="
echo "sudo journalctl -u xnulinux -n 40 --no-pager"
echo "sudo journalctl -k --no-pager | grep 'darwin console:' | tail -30"
echo "VNC: <spark-ip>:5903(macOS desktop)/ 5901(Spark Ubuntu desktop); port 5900 reserved for other apps"
```

### A.5 `scripts/expand-guest-disk.sh`

```bash
#!/usr/bin/env bash
# Expand the GPT partitions of the guest macOS disk image on DGX Spark (arm64 Linux):
# 1) Stop xnulinux.service and confirm xnu.ko has released mac.img;
# 2) Sparse-extend the image file with truncate to TARGET_GIB GiB;
# 3) Move partition 3 (RecoveryOSContainer) verbatim to the end of the disk (preserving GUID/type/name/data),
#    keep partition 2 (Container) at its original size, leaving a free gap between P2 and P3;
# 4) After booting the guest, run `diskutil apfs resizeContainer disk0s2 0` inside macOS,
#    let macOS absorb the gap and expand the APFS container (moving P2 right up against P3 makes diskutil
#    fail with -69519 due to the missing GPT gap).
# Usage: sudo bash expand-guest-disk.sh [image path, default /var/lib/xnulinux/mac.img]
set -euo pipefail

IMG="${1:-/var/lib/xnulinux/mac.img}"
TARGET_GIB="${TARGET_GIB:-100}"
APFS_TYPE="7C3457EF-0000-11AA-AA11-00306543ECAC"
REC_TYPE="52637672-7900-11AA-AA11-00306543ECAC"

[[ $EUID -eq 0 ]] || { echo "Please run with sudo" >&2; exit 1; }
systemctl stop xnulinux
if lsmod | grep -q '^xnu '; then
  echo "xnu.ko still loaded; aborting" >&2
  exit 1
fi
if fuser "$IMG" 2>/dev/null; then
  echo "Image still in use; aborting" >&2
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
  echo "Cannot read P2/P3 GPT entries; restore the original GPT first" >&2; exit 1;
}
echo "Original layout: P2 start=$p2_start size=$p2_size GUID=$p2_guid; P3 start=$p3_start size=$p3_size GUID=$p3_guid"

new_total=$((TARGET_GIB * 1024 * 1024 * 1024 / 512))
# Backup GPT uses the last 33 sectors; align P3 start to 1 MiB (2048 sectors)
p3_new_start=$(( ((new_total - 34 - p3_size) / 2048) * 2048 ))
p3_new_end=$((p3_new_start + p3_size - 1))
echo "New layout(${TARGET_GIB} GiB): P2 $p2_start..$((p2_start + p2_size - 1))(unchanged, leaving a gap); P3 $p3_new_start..$p3_new_end"

truncate -s "${TARGET_GIB}G" "$IMG"
sgdisk -d 3 "$IMG" >/dev/null
sgdisk -e "$IMG" >/dev/null
sgdisk -n "3:${p3_new_start}:${p3_new_end}" -t "3:${REC_TYPE}" -u "3:${p3_guid}" -c '3:RecoveryOSContainer' "$IMG" >/dev/null
echo "Moving RecoveryOSContainer（$((p3_size * 512 / 1024 / 1024)) MiB）..."
dd if="$IMG" of="$IMG" bs=512 skip="$p3_start" seek="$p3_new_start" count="$p3_size" conv=notrunc status=progress
sgdisk -v "$IMG"
sgdisk -p "$IMG"

echo "=== Starting guest ==="
systemctl reset-failed xnulinux || true
systemctl start xnulinux
echo "After the guest boots, run inside macOS: diskutil apfs resizeContainer disk0s2 0"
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
# The Homebrew rustup formula only links rustup; populate ~/.cargo/bin shims and default toolchain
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
# Rebuild and install the XnuCpuMetal GPU plugin inside the guest macOS to fix Safari startup crashes.
#
# Background：AppleMetalOpenGLRenderer identifies GPUs via -vendorName (AMD/ATI/NVIDIA/Intel);
# the dynamically created XcmBackendDevice inherits _MTLDevice with default vendorName="Apple",
# so the supportsFamily:1007/1005 branches both fail, printing "Unknown GPU!!" and triggering
# MTLReleaseAssertionFailure (line 405) -> SIGABRT。The patch makes vendorName return the host GPU vendor.
#
# Usage (guest root)：
#   SRC_TREE=/Users/<GUEST_USER>/xnulinux-gpu   # containing src/, scripts/build-plugin-guest.sh, out/libxnu_m2v.dylib
#   sudo bash scripts/update-gpu-driver-guest.sh "$SRC_TREE" [backup label]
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
echo "Verify: /tmp/metal_vendor should print vendorName=NVIDIA and Safari should launch normally."
```

### A.8 `scripts/upgrade-gpu-bridge-guest.sh`

```bash
#!/bin/bash
# Fully rebuild and upgrade the XnuCpuMetal GPU driver inside the guest macOS (arm64 + arm64e universal binary).
#
# Issues resolved：
#   1. Safari SIGABRT at launch："(AppleMetalOpenGLRenderer) Unknown GPU!!"
#      -> Add -vendorName to XcmBackendDevice returning the host GPU vendor (NVIDIA).
#   2. All Blender GUI shader PSOs failed (437 air.arg_type_size / VertexLayout errors)
#      -> Rebuild the bridge from spark branch metal2vulkan e57bd01c + 17 patches (205 xm2v_* symbols),
#         and apply patches-metal2vulkan-xnulinux-lenient.patch to relax two strict macOS 27.3 AIR checks.
#   3. Blender's bundled liboslexec.dylib LLVM symbols pollute Apple GPUCompiler
#      -> Preload the system libLLVM.dylib in Blender Info.plist LSEnvironment;
#         and make supports_barycentric_whitelist always true to accept the Virtio-GPU Venus device.
#
# Prerequisites (guest)：Xcode CLT、Homebrew llvm@22/bison/flex、rustup nightly-2026-11-03 + rust-src，
# plus metal2vulkan / Vulkan-Headers / AdrenoMetal sources fetched by spark branch fetch-sources.sh.
# Old drivers are backed up in guest /var/root/metal-YYYYMMDD-*, original Blender binary in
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

echo "=== 1. arm64 bridge ==="
(cd "$BRIDGE" && cargo build --release --target aarch64-apple-darwin)
cp "$BRIDGE/target/aarch64-apple-darwin/release/libxnu_m2v.dylib" "$R/out/libxnu_m2v.arm64.dylib"
install_name_tool -id "@rpath/libxnu_m2v.dylib" "$R/out/libxnu_m2v.arm64.dylib"
codesign -s - --force "$R/out/libxnu_m2v.arm64.dylib" 2>/dev/null

echo "=== 2. arm64e bridge (PAC-safe)==="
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

echo "=== 3. Plugin (arm64 + arm64e)==="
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

echo "=== 4. Install (keep backup)==="
LABEL="$(date +%Y%m%d-%H%M)"
K="/var/root/metal-$LABEL"
sudo cp -R "$B" "$K"
sudo cp "$R/out/libxnu_m2v.dylib" "$B/Contents/Frameworks/libxnu_m2v.dylib.new"
sudo mv -f "$B/Contents/Frameworks/libxnu_m2v.dylib.new" "$B/Contents/Frameworks/libxnu_m2v.dylib"
sudo cp "$R/out/XnuCpuMetal" "$B/Contents/MacOS/XnuCpuMetal.new"
sudo mv -f "$B/Contents/MacOS/XnuCpuMetal.new" "$B/Contents/MacOS/XnuCpuMetal"
sudo codesign -s - --force "$B"
echo "Installed; old driver backup：$K"
echo "Verify: /tmp/metal_vendor should print vendorName=NVIDIA; both Safari and Blender should render normally."
```

---

## Appendix B: All Patches (Complete Content)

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

## Appendix C: Auxiliary Configuration and Reproduction Snippets

### C.1 Global PATH and Five Command Wrappers

`/etc/paths.d/homebrew`:

```
/opt/homebrew/bin
/opt/homebrew/sbin
```

`/etc/zshenv` (`root:wheel 644`):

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

`/usr/local/bin/google-chrome` (with CDP flags):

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

The other four wrappers (all `root:wheel 755`):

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

`~/Library/LaunchAgents/com.xnulinux.chrome-cdp.plist`:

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

### C.3 VLC HTTP Configuration and LaunchAgent

Key lines in `~/Library/Preferences/org.videolan.vlc/vlcrc` (`~/Library/Application Support/vlc/vlcrc` is a symlink to it):

```ini
extraintf=http
http-host=0.0.0.0
http-port=8080
http-password=<VLC_HTTP_PASSWORD>
```

`~/Library/LaunchAgents/com.xnulinux.vlc-http.plist` (`KeepAlive=true` keeps port 8080 available):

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

### C.4 VS Code Settings and Thunderbird Software Rendering

`~/Library/Application Support/Code/User/settings.json`:

```json
{
    "security.workspace.trust.enabled": false,
    "security.workspace.trust.startupPrompt": "never",
    "security.workspace.trust.emptyWindow": false
}
```

`~/Library/Thunderbird/Profiles/ll4mfhfa.default-release/user.js`:

```js
user_pref("layers.acceleration.disabled", true);
user_pref("gfx.webrender.all", false);
user_pref("gfx.webrender.software", true);
user_pref("gfx.canvas.accelerated", false);
```

### C.5 LibreOffice Default OOXML Save Formats

Insert before `</oor:items>` in `~/Library/Application Support/LibreOffice/4/user/registrymodifications.xcu`:

```xml
<item oor:path="/org.openoffice.Setup/Office/Factories/org.openoffice.Setup:Factory['com.sun.star.text.TextDocument']"><prop oor:name="ooSetupFactoryDefaultFilter" oor:op="fuse"><value>MS Word 2007 XML</value></prop></item>
<item oor:path="/org.openoffice.Setup/Office/Factories/org.openoffice.Setup:Factory['com.sun.star.sheet.SpreadsheetDocument']"><prop oor:name="ooSetupFactoryDefaultFilter" oor:op="fuse"><value>Calc MS Excel 2007 XML</value></prop></item>
<item oor:path="/org.openoffice.Setup/Office/Factories/org.openoffice.Setup:Factory['com.sun.star.presentation.PresentationDocument']"><prop oor:name="ooSetupFactoryDefaultFilter" oor:op="fuse"><value>Impress MS PowerPoint 2007 XML</value></prop></item>
<item oor:path="/org.openoffice.Office.Common/Save/Document"><prop oor:name="WarnAlienFormat" oor:op="fuse"><value>false</value></prop></item>
```

### C.6 TCC Grant Template Script (Run as Guest Root)

The following script summarizes the Section 7.6 grant logic. In the actual run, the system TCC.db was backed up first and a real `csreq` blob was generated for every signed identity using PyObjC `SecRequirementCopyData`:

```bash
#!/bin/bash
# Grant four TCC services plus automation targets to the specified identities (guest root).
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

# Reference command to generate a real csreq via PyObjC:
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

> In the actual deployment, `/usr/libexec/sshd-keygen-wrapper`, `/usr/libexec/sshd-session` (plus their bundle ID forms), and `com.apple.Terminal` were also granted, and real `csreq` blobs were filled in for every signed identity; see Section 7.6 and `TASKS.md`.
