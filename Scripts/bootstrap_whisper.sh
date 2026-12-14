#!/bin/bash
# Clone + build whisper.cpp as a static library with Metal, embedded metallib.
# Embedded metallib matters: it means the .app bundle does not need a loose
# ggml-metal.metal / default.metallib sitting next to the binary.
set -euo pipefail

ROOT="$HOME/Developer/Kulak"
VENDOR="$ROOT/vendor"
WHISPER="$VENDOR/whisper.cpp"
PREFIX="$ROOT/vendor/install"

echo "=== [1/4] fetching whisper.cpp ==="
if [ -d "$WHISPER/.git" ]; then
  git -C "$WHISPER" fetch --tags --depth 1 origin || true
else
  git clone --depth 1 https://github.com/ggml-org/whisper.cpp.git "$WHISPER"
fi
echo "whisper.cpp at commit: $(git -C "$WHISPER" rev-parse --short HEAD)"
echo "describe: $(git -C "$WHISPER" describe --tags 2>/dev/null || echo '(no tags on shallow clone)')"

echo
echo "=== [2/4] configuring (Metal ON, embedded metallib, CoreML OFF) ==="
rm -rf "$WHISPER/build-static"
cmake -S "$WHISPER" -B "$WHISPER/build-static" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=14.2 \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" \
  -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
  -DBUILD_SHARED_LIBS=OFF \
  -DGGML_METAL=ON \
  -DGGML_METAL_EMBED_LIBRARY=ON \
  -DGGML_ACCELERATE=ON \
  -DGGML_BLAS=OFF \
  -DGGML_OPENMP=OFF \
  -DWHISPER_COREML=OFF \
  -DWHISPER_BUILD_TESTS=OFF \
  -DWHISPER_BUILD_EXAMPLES=ON \
  -DWHISPER_BUILD_SERVER=OFF

echo
echo "=== [3/4] building ==="
cmake --build "$WHISPER/build-static" -j"$(sysctl -n hw.ncpu)" --config Release

echo
echo "=== [4/4] installing to $PREFIX ==="
cmake --install "$WHISPER/build-static"

echo
echo "=== result ==="
echo "-- headers:"
find "$PREFIX/include" -name '*.h' | sort
echo "-- libs:"
find "$PREFIX/lib" -name '*.a' -o -name '*.dylib' | sort
echo "-- cli binary:"
ls -la "$WHISPER/build-static/bin/" 2>/dev/null | head -20
echo
echo "BOOTSTRAP_WHISPER_OK"
