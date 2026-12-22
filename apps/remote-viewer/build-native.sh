#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
core="$here/../mac/Sources/TesseraCore"
target=()
if [[ -n "${TESSERA_NATIVE_TARGET:-}" ]]; then
  target=(-target "$TESSERA_NATIVE_TARGET")
fi
swiftc -O -swift-version 6 ${target[@]+"${target[@]}"} "$here/native.swift" \
  "$core/PhotoKind.swift" "$core/MountedSourcePhotos.swift" "$core/MountedSourceLocation.swift" \
  -o "${1:?Pass a path for the companion executable}"
