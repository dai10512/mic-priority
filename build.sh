#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

build_dir="$PWD/build"
mkdir -p "$build_dir"
stage="$(mktemp -d "${TMPDIR:-/tmp}/mic-priority.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/Mic Priority.app"
mkdir -p "$app/Contents/MacOS"
cp -X Info.plist "$app/Contents/Info.plist"
mkdir -p "$app/Contents/Resources"
cp -X Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"

xcrun swiftc -O -warnings-as-errors -module-cache-path "$build_dir/ModuleCache" -target "$(uname -m)-apple-macosx13.0" \
    Sources/*.swift -o "$app/Contents/MacOS/MicPriority"
xattr -cr "$app"

codesign --force --options runtime --entitlements MicPriority.entitlements --sign - "$app"
codesign --verify --strict "$app"
destination="$build_dir/Mic Priority.app"
if [[ -e "$destination" ]]; then
    mv "$destination" "$stage/Previous.app"
fi
if ! mv "$app" "$destination"; then
    if [[ -e "$stage/Previous.app" ]]; then
        mv "$stage/Previous.app" "$destination"
    fi
    exit 1
fi
printf '%s\n' "$destination"
