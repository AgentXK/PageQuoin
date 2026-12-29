#!/bin/bash
set -euo pipefail
umask 077
PATH=/usr/bin:/bin:/usr/sbin:/sbin

version=2.0.3
url="https://github.com/DominikPeters/texpresso-vscode/releases/download/v$version/texpresso-darwin-arm64.vsix"
sha256=75886bd88a6909c2ab5a315316a231d2d499da710b949fb4b362d87b793527fa
root="${HOME:?}/Library/Application Support/PageQuoin/TeXpresso"
destination="$root/$version"

fail() { printf '%s\n' "$1" >&2; exit 1; }

if [[ $# -gt 1 || ${1:-} == --help || ${1:-} == -h ]]; then
    printf 'Usage: %s [path/to/texpresso-darwin-arm64.vsix]\n' "$0"
    [[ $# -le 1 ]] && exit 0
    exit 2
fi

[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || fail "TeXpresso requires Apple Silicon."
macos=$(sw_vers -productVersion)
[[ ${macos%%.*} -ge 15 ]] || fail "TeXpresso requires macOS 15 or later."

if [[ -e "$destination" || -L "$destination" ]]; then
    if [[ ! -L "$destination" && -x "$destination/bin/texpresso" && -x "$destination/bin/texpresso-xetex" &&
          -d "$destination/lib" && -s "$destination/notices/README.txt" && -s "$destination/build-manifest.json" ]]; then
        printf 'TeXpresso is already installed at %s\n' "$destination"
        exit 0
    fi
    fail "Cannot overwrite the existing path $destination"
fi

mkdir -p "$root"
work=$(mktemp -d "$root/.install.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
archive="$work/texpresso.vsix"
if [[ $# == 1 ]]; then
    [[ -f "$1" ]] || fail "Cannot read $1"
    cp -- "$1" "$archive"
else
    curl --disable --fail --location --proto '=https' --retry 2 --output "$archive" "$url"
fi

digest=$(shasum -a 256 < "$archive")
[[ ${digest%% *} == "$sha256" ]] || fail "TeXpresso download failed SHA-256 verification."
unzip -q "$archive" 'extension/runtime/darwin-arm64/*' -d "$work"

# Publish the verified runtime in one rename without replacing a concurrent install.
mv "$work/extension/runtime/darwin-arm64" "$work/$version"
mv -n "$work/$version" "$root/"
[[ ! -e "$work/$version" ]] || fail "Cannot overwrite the existing path $destination"
printf 'Installed TeXpresso at %s/bin/texpresso\n' "$destination"
