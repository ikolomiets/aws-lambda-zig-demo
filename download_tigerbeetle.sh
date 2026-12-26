#!/usr/bin/env bash
set -euo pipefail

repository_dir="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
install_dir="$repository_dir/tigerbeetle"
binary="$install_dir/tigerbeetle"
mkdir -p "$install_dir"
if [[ -d "$binary" ]]; then
    printf 'Expected a file but found a directory at %s\n' "$binary" >&2
    exit 1
fi

# Stage on the same filesystem so the final rename is atomic.
work_dir="$(mktemp -d "$install_dir/.download.XXXXXXXX")"
trap 'rm -rf -- "$work_dir"' EXIT

curl --fail --silent --show-error --location --proto '=https' \
    --output "$work_dir/tigerbeetle.zip" https://mac.tigerbeetle.com
if ! unzip -p "$work_dir/tigerbeetle.zip" tigerbeetle > "$work_dir/tigerbeetle" ||
    [[ ! -s "$work_dir/tigerbeetle" ]]; then
    printf 'Failed to extract the TigerBeetle executable from the macOS release.\n' >&2
    exit 1
fi
chmod 755 "$work_dir/tigerbeetle"
mv -f "$work_dir/tigerbeetle" "$binary"
printf 'Installed TigerBeetle at %s\n' "$binary"
