#!/bin/bash
set -euo pipefail

# Rebuild the two static shader tools for the app's macOS 15 deployment target.
# No Homebrew dylibs are copied into the product.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/WallpaperExtractor/ShaderCompiler/bin"
WORK="${TMPDIR:-/tmp}/wallpaper-silicon-shader-tools"
GLSLANG_VERSION="16.3.0"
SPIRV_CROSS_VERSION="vulkan-sdk-1.4.350.0"

rm -rf "$WORK"
mkdir -p "$WORK/src" "$WORK/build" "$DEST"

git clone --depth 1 --branch "$GLSLANG_VERSION" \
  https://github.com/KhronosGroup/glslang.git "$WORK/src/glslang"
python3 "$WORK/src/glslang/update_glslang_sources.py"
git clone --depth 1 --branch "$SPIRV_CROSS_VERSION" \
  https://github.com/KhronosGroup/SPIRV-Cross.git "$WORK/src/SPIRV-Cross"

cmake -S "$WORK/src/glslang" -B "$WORK/build/glslang" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
  -DBUILD_SHARED_LIBS=OFF \
  -DENABLE_GLSLANG_BINARIES=ON \
  -DENABLE_OPT=ON \
  -DGLSLANG_TESTS=OFF
cmake --build "$WORK/build/glslang" --target glslang-standalone -j "$(sysctl -n hw.ncpu)"

cmake -S "$WORK/src/SPIRV-Cross" -B "$WORK/build/spirv-cross" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
  -DSPIRV_CROSS_SHARED=OFF \
  -DSPIRV_CROSS_STATIC=ON \
  -DSPIRV_CROSS_CLI=ON \
  -DSPIRV_CROSS_ENABLE_TESTS=OFF
cmake --build "$WORK/build/spirv-cross" --target spirv-cross -j "$(sysctl -n hw.ncpu)"

cp "$WORK/build/glslang/StandAlone/glslang" "$DEST/glslang"
cp "$WORK/build/spirv-cross/spirv-cross" "$DEST/spirv-cross"
rm -f "$DEST"/*.dylib

for tool in "$DEST/glslang" "$DEST/spirv-cross"; do
  xcrun vtool -show-build "$tool" | grep -E 'platform|minos|sdk'
done
