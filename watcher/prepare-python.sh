#!/bin/bash
# SPDX-License-Identifier: MPL-2.0
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")" && pwd)
mkdir -p -- "${1:?Usage: bash watcher/prepare-python.sh <output-directory>}"
output=$(cd -- "$1" && pwd)
if [[ -e "$output/python" || -L "$output/python" ]]; then
  echo 'Use an output directory without an existing python environment' >&2
  exit 2
fi
scratch=$(mktemp -d "$output/.python-source.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
export UV_CACHE_DIR="$scratch/cache" UV_PYTHON_DOWNLOADS=never

fetch_source() {
  local repo=$1 revision=$2 checksum=$3
  mkdir -p "$scratch/$repo"
  curl --proto '=https' --tlsv1.2 -fsSL --max-time 90 \
    "https://codeload.github.com/ActivityWatch/$repo/tar.gz/$revision" -o "$scratch/archive.tar.gz"
  printf '%s  %s\n' "$checksum" "$scratch/archive.tar.gz" | shasum -a 256 -c -
  tar -xzf "$scratch/archive.tar.gz" --strip-components=1 -C "$scratch/$repo"
}
fetch_source aw-core 14dd37ccbfc026836fca592b96b82b85fbda7322 b5d596d45941b6bb6cf4598419dc586b0ec8f71fc5609771d03298f97ceab694
fetch_source aw-server d3c97e41a0d170b992383a66857ba29b2e292907 489ebb72b93870662dc8ccd91791bee73c245af3598edf4710e1c99d02572cb3
uv venv --python 3.12 "$output/python"
uv pip install --python "$output/python/bin/python" --constraint "$root/python-constraints.txt" \
  "$scratch/aw-core" "$scratch/aw-server"
