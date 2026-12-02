#!/bin/sh
# Install sleepmaxxing from GitHub Releases and set up the claude/codex/pi shims.
#
#   curl -fsSL https://raw.githubusercontent.com/xFlaviews/sleepmaxxing/main/install.sh | sh
#   curl -fsSL .../install.sh | sh -s -- --yes      # skip the confirmation
#
# The binary goes to ~/.local/bin (or $SLEEPMAXXING_INSTALL_DIR), then
# `sleepmaxxing install --write-rc` creates the shims and the PATH line.
set -eu

REPO="xFlaviews/sleepmaxxing"

die() { echo "sleepmaxxing: $*" >&2; exit 1; }

YES=0
for arg in "$@"; do
  case "$arg" in
    -y|--yes) YES=1 ;;
    *) die "unknown option: $arg" ;;
  esac
done

case "$(uname -s)" in
  Darwin) os=apple-darwin ;;
  Linux) os=unknown-linux-musl ;;
  *) die "unsupported OS $(uname -s); sleepmaxxing runs on macOS and Linux" ;;
esac
case "$(uname -m)" in
  arm64|aarch64) arch=aarch64 ;;
  x86_64|amd64) arch=x86_64 ;;
  *) die "unsupported CPU $(uname -m)" ;;
esac
target="$arch-$os"

dir="${SLEEPMAXXING_INSTALL_DIR:-$HOME/.local/bin}"
shim_dir="$HOME/.local/share/sleepmaxxing/bin"
case "${SHELL:-}" in
  *zsh) rc="$HOME/.zshrc" ;;
  *bash) rc="$HOME/.bashrc" ;;
  *fish) rc="" ;;
  *) rc="$HOME/.profile" ;;
esac

# Single quotes on purpose: the line goes into the rc file literally.
# shellcheck disable=SC2016
path_line='export PATH="$HOME/.local/share/sleepmaxxing/bin:$PATH"'
if [ -n "$rc" ]; then
  rc_step="append to $rc:"
else
  rc_step="print the PATH line to add yourself (fish):"
fi
cat <<EOF
sleepmaxxing setup will:

  1. download             sleepmaxxing-$target from github.com/$REPO
  2. install it to        $dir/sleepmaxxing
  3. create the shims     $shim_dir/ for claude, codex, pi (those installed)
  4. write a config       ${XDG_CONFIG_HOME:-$HOME/.config}/sleepmaxxing/config.toml (if missing)
  5. $rc_step
         # sleepmaxxing
         $path_line

EOF

# Under `curl | sh` stdin is the script, so ask on the terminal itself.
if [ "$YES" -eq 0 ]; then
  if ! { : </dev/tty; } 2>/dev/null; then
    die "no terminal to confirm on: rerun with \`sh -s -- --yes\` to accept the changes above"
  fi
  printf "Press Enter to continue, Ctrl-C to cancel. " >/dev/tty
  read -r _ </dev/tty || die "cancelled, nothing changed"
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
asset="sleepmaxxing-$target.tar.gz"
url="https://github.com/$REPO/releases/latest/download/$asset"
if command -v curl >/dev/null 2>&1; then
  curl -fsSL -o "$tmp/$asset" "$url" && curl -fsSL -o "$tmp/$asset.sha256" "$url.sha256"
elif command -v wget >/dev/null 2>&1; then
  wget -qO "$tmp/$asset" "$url" && wget -qO "$tmp/$asset.sha256" "$url.sha256"
else
  die "need curl or wget"
fi || die "download failed: $url"

if command -v sha256sum >/dev/null 2>&1; then
  actual="$(sha256sum "$tmp/$asset" | cut -d' ' -f1)"
else
  actual="$(shasum -a 256 "$tmp/$asset" | cut -d' ' -f1)"
fi
[ "$actual" = "$(cut -d' ' -f1 <"$tmp/$asset.sha256")" ] || die "checksum mismatch for $asset"

tar -xzf "$tmp/$asset" -C "$tmp"
mkdir -p "$dir"
# Install under a temp name and rename, so a running sleepmaxxing keeps its file.
cp "$tmp/sleepmaxxing" "$dir/sleepmaxxing.tmp"
chmod 755 "$dir/sleepmaxxing.tmp"
mv -f "$dir/sleepmaxxing.tmp" "$dir/sleepmaxxing"

if [ -n "$rc" ]; then
  "$dir/sleepmaxxing" install --write-rc
else
  "$dir/sleepmaxxing" install
fi

case ":$PATH:" in
  *":$dir:"*) cli=sleepmaxxing ;;
  *) cli="$dir/sleepmaxxing" ;;
esac
echo
if [ -n "$rc" ]; then
  echo "To undo: $cli uninstall, then delete the sleepmaxxing PATH line from $rc,"
else
  echo "To undo: $cli uninstall,"
fi
echo "and remove $dir/sleepmaxxing."
