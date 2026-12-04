#!/bin/bash
set -euo pipefail

source_dir="$(cd "$(dirname "$0")" && pwd)"
packager="$source_dir/build/.packaging/bin/python"
if [[ ! -x "$packager" ]]; then
    packager="python3"
fi
if ! "$packager" -c 'import dmgbuild' 2>/dev/null; then
    printf 'Install dmgbuild using the packaging steps in README.md.\n' >&2
    exit 1
fi
version="$(plutil -extract CFBundleShortVersionString raw "$source_dir/Info.plist")"
destination="${1:-$source_dir/build/Tallyglow-$version.dmg}"
if [[ "$destination" != *.dmg || -d "$destination" ]]; then
    printf 'Choose a destination filename ending in .dmg.\n' >&2
    exit 1
fi

destination_dir="$(dirname "$destination")"
mkdir -p "$destination_dir"
scratch="$(mktemp -d "$destination_dir/.tallyglow-package.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
app="$scratch/Tallyglow.app"
image="$scratch/Tallyglow.dmg"

TALLYGLOW_ARCH=universal "$source_dir/build.sh" "$app"
"$packager" -m dmgbuild -s "$source_dir/installer/dmg_settings.py" \
    -D "app=$app" -D "background=$source_dir/installer/background.png" Tallyglow "$image"
hdiutil verify -quiet "$image"
mv -f "$image" "$destination"
printf '%s\n' "$destination"
