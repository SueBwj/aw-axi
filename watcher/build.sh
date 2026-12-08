#!/bin/bash
# SPDX-License-Identifier: MPL-2.0
set -euo pipefail
export LC_ALL=C

if [[ $(uname -sm) != 'Darwin arm64' || $# -lt 1 || $# -gt 2 || ( $# -eq 2 && $2 != --fixture ) ]]; then
  echo 'Usage on arm64 macOS: bash watcher/build.sh <output-directory> [--fixture]' >&2
  exit 2
fi

root=$(cd -- "$(dirname -- "$0")" && pwd)
mkdir -p -- "$1"
output=$(cd -- "$1" && pwd)
release=aw-watcher-window-screen-activity-v1
for name in "$release" "$release-fixture"; do
  if [[ -e "$output/$name" || -L "$output/$name" ]]; then
    echo 'Use an output directory without existing watcher binaries' >&2
    exit 2
  fi
done
workspace=$(mktemp -d "$output/.watcher-build.XXXXXXXX")
trap 'rm -rf -- "$workspace"' EXIT
revision=12000f58d16b8fc1376af42755c688b3d7157280
sha=9f2979b39debee12be5e6b459a713ec2a28544f55d950c2e829aaeb7e83d9385
curl --proto '=https' --tlsv1.2 -fsSL --max-time 90 \
  "https://codeload.github.com/ActivityWatch/aw-watcher-window/tar.gz/$revision" -o "$workspace/source.tar.gz"
printf '%s  %s\n' "$sha" "$workspace/source.tar.gz" | shasum -a 256 -c -
tar -xzf "$workspace/source.tar.gz" --strip-components=1 -C "$workspace"
(cd "$workspace" && patch -F 0 -p1 < "$root/activitywatch-0.14.2.patch")
swiftc --version
xcrun --sdk macosx --show-sdk-version
sources=("$workspace/aw_watcher_window/macos.swift" "$workspace/aw_watcher_window/macos_state.swift" "$root/ScreenActivityStore.swift")
swiftc -target arm64-apple-macosx12.0 "${sources[@]}" -o "$workspace/aw_watcher_window/aw-watcher-window-macos"
make -C "$workspace" MACOSX_DEPLOYMENT_TARGET=12.0 test-swift
if [[ ${2:-} == --fixture ]]; then
  swiftc -target arm64-apple-macosx12.0 -D SCREEN_ACTIVITY_FIXTURE \
    "${sources[@]}" "$root/synthetic.swift" -o "$workspace/$release-fixture"
  mv -- "$workspace/$release-fixture" "$output/$release-fixture"
fi
mv -- "$workspace/aw_watcher_window/aw-watcher-window-macos" "$output/$release"
(cd "$output" && shasum -a 256 "$release")
