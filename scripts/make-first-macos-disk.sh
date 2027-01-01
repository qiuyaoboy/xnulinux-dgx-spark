#!/bin/bash
# 在 Apple Silicon Mac（macOS 26.7 + Xcode 27.0 或 macOS 27 宿主）上运行一次，制作 xnulinux 所需的第一块 macOS 27.3 系统盘。
# 适用：当前这台 Apple Silicon MacBook（本机交互式制盘）。
# 产物：mac.img / mac.conf / trustcache.bin，随后传到 DGX Spark (10.23.174.238)。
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
echo "把下面三个文件传到 DGX Spark (10.23.174.238)："
echo "  scp -i ~/.ssh/id_ed25519_xnulinux $OUT/mac.img $OUT/mac.conf $OUT/trustcache.bin spark@10.23.174.238:/var/lib/xnulinux/"
echo "（在当前 MacBook 上完成制盘后，由本机继续传盘并接管后续部署）"
