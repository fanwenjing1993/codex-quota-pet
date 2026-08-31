#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
app_dir="$script_dir/dist/CodexQuotaPet.app"
cache_dir="${TMPDIR:-/tmp}/codex-quota-pet-swift-cache"

mkdir -p "$app_dir/Contents/MacOS" "$cache_dir"
cp "$script_dir/Resources/Info.plist" "$app_dir/Contents/Info.plist"

swiftc \
  -parse-as-library \
  -module-cache-path "$cache_dir" \
  "$script_dir/Sources/main.swift" \
  -o "$app_dir/Contents/MacOS/CodexQuotaPet" \
  -framework AppKit

xattr -cr "$app_dir"
xattr -d com.apple.FinderInfo "$app_dir" 2>/dev/null || true
codesign --force --sign - "$app_dir"
codesign --verify --deep --strict "$app_dir"

echo "Built $app_dir"
