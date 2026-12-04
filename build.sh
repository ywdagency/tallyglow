#!/bin/bash
set -euo pipefail

source_dir="$(cd "$(dirname "$0")" && pwd)"
destination="${1:-$source_dir/build/Tallyglow.app}"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
bundle="$scratch/Tallyglow.app"

mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp "$source_dir/Info.plist" "$bundle/Contents/Info.plist"
if [[ -n "${TALLYGLOW_BUNDLE_ID:-}" ]]; then
    plutil -replace CFBundleIdentifier -string "$TALLYGLOW_BUNDLE_ID" "$bundle/Contents/Info.plist"
fi
cp "$source_dir/LICENSE" "$source_dir/Lucide-LICENSE.txt" "$bundle/Contents/Resources/"
cp "$source_dir/assets/Tallyglow.icns" "$bundle/Contents/Resources/"
compile() {
    local architecture="$1" output="$2"
    xcrun --sdk macosx swiftc -O -warnings-as-errors -target "$architecture-apple-macos14.0" \
        "$source_dir/Status.swift" "$source_dir/Agents.swift" "$source_dir/ClaudeHooks.swift" "$source_dir/ClaudeDesktop.swift" \
        "$source_dir/MixedProgress.swift" "$source_dir/ReadyBadge.swift" "$source_dir/ChatList.swift" "$source_dir/SettingsView.swift" \
        "$source_dir/AgentNotifications.swift" "$source_dir/ChatShortcuts.swift" "$source_dir/main.swift" -lsqlite3 \
        -o "$output"
}

executable="$bundle/Contents/MacOS/Tallyglow"
architecture="${TALLYGLOW_ARCH:-$(uname -m)}"
case "$architecture" in
    arm64|x86_64)
        compile "$architecture" "$executable"
        ;;
    universal)
        compile arm64 "$scratch/Tallyglow-arm64"
        compile x86_64 "$scratch/Tallyglow-x86_64"
        xcrun lipo -create "$scratch/Tallyglow-arm64" "$scratch/Tallyglow-x86_64" -output "$executable"
        ;;
    *)
        printf 'Unsupported architecture: %s\n' "$architecture" >&2
        exit 1
        ;;
esac

codesign --force --sign "${TALLYGLOW_SIGN_IDENTITY:--}" "$bundle"
codesign --verify --strict "$bundle"
mkdir -p "$(dirname "$destination")"
ditto "$bundle" "$destination"
codesign --verify --strict "$destination"
printf '%s\n' "$destination"
