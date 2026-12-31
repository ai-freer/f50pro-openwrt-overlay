#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [ $# -ge 1 ] && [ -n "$1" ]; then
    app="$1"
else
    cache_dir="$HOME/Library/Caches/com.f50pro.companion/build"
    mkdir -p "$cache_dir"
    if [ ! -L "$PWD/build" ] || [ "$(readlink "$PWD/build")" != "$cache_dir" ]; then
        rm -rf "$PWD/build"
        ln -s "$cache_dir" "$PWD/build"
    fi
    app="$cache_dir/F50 Pro.app"
fi
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
sapp="$stage/F50 Pro.app"
mkdir -p "$sapp/Contents/"{MacOS,Resources}
cp Info.plist "$sapp/Contents/"
cp AppIcon.icns "$sapp/Contents/Resources/"
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" -parse-as-library -O -o "$sapp/Contents/MacOS/F50Pro" App.swift Placement.swift Model.swift ClashTun.swift Lifecycle.swift Monitor.swift Transport.swift WebPanel.swift Dashboard.swift
xattr -cr "$sapp" 2>/dev/null || true
codesign --force --sign - "$sapp"
codesign --verify --strict "$sapp"
mkdir -p "$(dirname "$app")"
rm -rf "$app"
ditto --noextattr "$sapp" "$app"
xattr -cr "$app" 2>/dev/null || true
codesign --verify --strict "$app"
