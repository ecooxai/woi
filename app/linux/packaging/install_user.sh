#!/usr/bin/env bash
# Install a Linux release bundle for the current user, with an app-menu entry.
# Usage: install_user.sh [BUNDLE_DIR]   (default: this checkout's release build)
# Each install is a new folder in ~/.local/opt/woi-releases; older ones stay for rollback.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
BUNDLE=$(cd "${1:-$HERE/../../build/linux/x64/release/bundle}" && pwd)
[ -x "$BUNDLE/woi" ] || { echo "no woi binary in $BUNDLE" >&2; exit 1; }
VERSION=$(sed -n 's/^version: *\([^+]*\).*/\1/p' "$HERE/../../pubspec.yaml")
COMMIT=$(git -C "$BUNDLE" rev-parse HEAD)
HASH=$(cd "$BUNDLE" && find . -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -c1-12)
DEST=$HOME/.local/opt/woi-releases/$(date +%Y%m%d)-v$VERSION-$HASH
DATA=${XDG_DATA_HOME:-$HOME/.local/share}
BIN=$HOME/.local/bin/woi
if [ ! -d "$DEST" ]; then
  mkdir -p "$DEST.tmp"
  cp -a "$BUNDLE" "$DEST.tmp/bundle"
  printf '{"version":"%s","source_commit":"%s","previous_launcher_target":"%s"}\n' \
    "$VERSION" "$COMMIT" "$(readlink -f "$BIN" || true)" > "$DEST.tmp/provenance.json"
  mv "$DEST.tmp" "$DEST"
  chmod -R a-w "$DEST"
fi
mkdir -p "$HOME/.local/bin" "$DATA/applications" "$DATA/icons/hicolor/scalable/apps"
if [ -e "$BIN" ] && [ ! -L "$BIN" ]; then echo "$BIN is not a link; left alone" >&2; exit 1; fi
ln -sfn "$DEST/bundle/woi" "$BIN"
install -m644 "$HERE/woi.svg" "$DATA/icons/hicolor/scalable/apps/dev.woi.woi.svg"
for s in 48 128 256; do
  install -Dm644 "$HERE/woi-$s.png" "$DATA/icons/hicolor/${s}x$s/apps/dev.woi.woi.png"
done
cat > "$DATA/applications/dev.woi.woi.desktop" <<D
[Desktop Entry]
Version=1.0
Type=Application
Name=Woi
Comment=Voice assistant that can see and control the desktop
Exec=$BIN
Icon=dev.woi.woi
Terminal=false
Categories=Utility;
Keywords=voice;assistant;chat;
StartupWMClass=dev.woi.woi
D
desktop-file-validate "$DATA/applications/dev.woi.woi.desktop" 2>&1 || true
update-desktop-database "$DATA/applications" 2>/dev/null || true
gtk-update-icon-cache -q -t -f "$DATA/icons/hicolor" 2>/dev/null || true
echo "installed $DEST"
