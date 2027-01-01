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
