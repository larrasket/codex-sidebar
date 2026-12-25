#!/bin/sh
# Build a user-local notification sender using only macOS tools.
set -eu
umask 077
cd "$(dirname "$0")"
dest="${1:-$HOME/Applications}/Codex Sidebar.app"
if [ -e "$dest" ] || [ -L "$dest" ]; then
    echo "Already exists at $dest" >&2
    exit 1
fi
mkdir -p "$(dirname "$dest")"
build=$(mktemp -d "${TMPDIR:-/tmp}/codex-sidebar.XXXXXXXX")
trap 'rm -rf "$build"' EXIT
app="$build/Codex Sidebar.app"
icons="$build/Sidebar.iconset"
mkdir "$icons"
for size in 16 32 128 256 512; do
    double=$((size * 2))
    sips -s format png -z "$size" "$size" icon.svg --out "$icons/icon_${size}x${size}.png" >/dev/null
    sips -s format png -z "$double" "$double" icon.svg --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
osacompile -o "$app" notify.applescript
resources="$app/Contents/Resources"
iconutil -c icns "$icons" -o "$resources/Sidebar.icns"
rm -f "$resources/applet.icns" "$resources/Assets.car"
plist="$app/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string org.emacs.codex-sidebar.notifications "$plist"
plutil -replace CFBundleIconFile -string Sidebar.icns "$plist"
plutil -remove CFBundleIconName "$plist" 2>/dev/null || :
plutil -replace LSUIElement -bool YES "$plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
mv "$app" "$dest"
echo "Installed $dest"
