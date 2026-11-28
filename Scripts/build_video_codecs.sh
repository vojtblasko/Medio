#!/bin/bash
# Build the pinned LGPL-only FFmpegKitNext frameworks. No GPL codecs are enabled.
set -euo pipefail
medio_root="$(cd "$(dirname "$0")/.." && pwd)"
medio_build="${MEDIO_CODEC_BUILD_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/medio-codecs.XXXXXX")}"
medio_revision=5e51b2da4c3593c0f2f9b49f53eeb497d93e39d3
if [ ! -d "$medio_build/.git" ]; then
  git clone https://github.com/arthenica/ffmpeg-kit-next.git "$medio_build"
fi
git -C "$medio_build" checkout "$medio_revision"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export SED="${SED:-$(command -v gsed)}"
cd "$medio_build"
./ios.sh -x --spm --target=15.5 --jobs=8 \
  --disable-arch-arm64e --disable-arch-x86-64-mac-catalyst --disable-arch-arm64-mac-catalyst \
  --enable-lib-ios-videotoolbox --enable-lib-ios-audiotoolbox --enable-lib-ios-zlib
medio_bundle="$(find "$medio_build/prebuilt" -maxdepth 2 -name Package.swift -path '*xcframework-ios*' -print -quit)"
test -n "$medio_bundle"
mkdir -p "$medio_root/Vendor/FFmpegKit"
cp -R "$(dirname "$medio_bundle")/" "$medio_root/Vendor/FFmpegKit/"
