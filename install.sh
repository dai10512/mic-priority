#!/bin/bash
# ビルドして /Applications の Mic Priority.app を入れ替え、再起動する
set -euo pipefail
cd "$(dirname "$0")"

built="$(./build.sh | tail -n 1)"
dest="/Applications/Mic Priority.app"

# コピーと検証に成功してから、旧アプリと入れ替える
stage="$(mktemp -d /Applications/.mic-priority.XXXXXX)"
trap 'rm -rf "$stage"' EXIT
cp -R "$built" "$stage/new.app"
codesign --verify --strict "$stage/new.app"

pkill -x MicPriority || true
sleep 1
if [[ -e "$dest" ]]; then
    mv "$dest" "$stage/old.app"
fi
if ! mv "$stage/new.app" "$dest"; then
    [[ -e "$stage/old.app" ]] && mv "$stage/old.app" "$dest"
    exit 1
fi
open "$dest"
echo "更新しました: $dest ($(git rev-parse --short HEAD))"
