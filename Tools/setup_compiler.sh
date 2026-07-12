#!/bin/bash
set -e

# setup_compiler.sh
# Copies glslang and spirv-cross from Homebrew and rewrites rpaths to bundle them together.

SRC_GLSLANG="/opt/homebrew/Cellar/glslang/16.3.0"
SRC_SPIRV_TOOLS="/opt/homebrew/Cellar/spirv-tools/1.4.350.1"
SRC_SPIRV_CROSS="/opt/homebrew/Cellar/spirv-cross/1.4.350.1"
DEST="WallpaperExtractor/ShaderCompiler/bin"

echo "Copying glslang and dependencies..."
cp "$SRC_GLSLANG/bin/glslang" "$DEST/"
cp "$SRC_GLSLANG/lib/libglslang.16.3.0.dylib" "$DEST/libglslang.16.dylib"
cp "$SRC_GLSLANG/lib/libglslang-default-resource-limits.16.3.0.dylib" "$DEST/libglslang-default-resource-limits.16.dylib"

echo "Copying spirv-tools dylibs..."
cp "$SRC_SPIRV_TOOLS/lib/libSPIRV-Tools-opt.dylib" "$DEST/"
cp "$SRC_SPIRV_TOOLS/lib/libSPIRV-Tools.dylib" "$DEST/"

echo "Copying spirv-cross..."
cp "$SRC_SPIRV_CROSS/bin/spirv-cross" "$DEST/"

echo "Relocating and updating rpaths..."
cd "$DEST"

# Rewrite glslang dependencies
install_name_tool -change "@rpath/libglslang.16.dylib" "@loader_path/libglslang.16.dylib" glslang
install_name_tool -change "@rpath/libglslang-default-resource-limits.16.dylib" "@loader_path/libglslang-default-resource-limits.16.dylib" glslang
install_name_tool -change "/opt/homebrew/opt/spirv-tools/lib/libSPIRV-Tools-opt.dylib" "@loader_path/libSPIRV-Tools-opt.dylib" glslang
install_name_tool -change "/opt/homebrew/opt/spirv-tools/lib/libSPIRV-Tools.dylib" "@loader_path/libSPIRV-Tools.dylib" glslang

# Rewrite libglslang.16.dylib
install_name_tool -id "@loader_path/libglslang.16.dylib" libglslang.16.dylib
install_name_tool -change "/opt/homebrew/opt/spirv-tools/lib/libSPIRV-Tools-opt.dylib" "@loader_path/libSPIRV-Tools-opt.dylib" libglslang.16.dylib
install_name_tool -change "/opt/homebrew/opt/spirv-tools/lib/libSPIRV-Tools.dylib" "@loader_path/libSPIRV-Tools.dylib" libglslang.16.dylib

# Rewrite libglslang-default-resource-limits.16.dylib
install_name_tool -id "@loader_path/libglslang-default-resource-limits.16.dylib" libglslang-default-resource-limits.16.dylib

# Rewrite libSPIRV-Tools-opt.dylib
install_name_tool -id "@loader_path/libSPIRV-Tools-opt.dylib" libSPIRV-Tools-opt.dylib
install_name_tool -change "@rpath/libSPIRV-Tools.dylib" "@loader_path/libSPIRV-Tools.dylib" libSPIRV-Tools-opt.dylib

# Rewrite libSPIRV-Tools.dylib
install_name_tool -id "@loader_path/libSPIRV-Tools.dylib" libSPIRV-Tools.dylib

echo "Testing relocated glslang..."
./glslang --version

echo "Testing relocated spirv-cross..."
./spirv-cross --help 2>&1 | head -n 1

echo "Setup completed successfully!"
