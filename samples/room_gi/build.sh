#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
bin=$(cd "$1" && pwd)/bin
mkdir -p "$bin/modules"
xcrun -sdk macosx metal -std=metal3.1 -fmodules-cache-path="$bin/modules" \
  -c "$here/field.metal" -o "$bin/field.air"
xcrun -sdk macosx metallib "$bin/field.air" -o "$bin/field.metallib"
for target in bake measure; do
  xcrun clang++ -O3 -DNDEBUG -std=c++20 -fobjc-arc -fmodules-cache-path="$bin/modules" \
    -Wall -Wextra "$here/$target.mm" -framework Foundation -framework Metal -framework CoreML \
    -o "$bin/$target"
done
if [ -d "$1/release" ]; then
  repo=$(cd "$here/../.." && pwd)
  lib="$1/release"
  xcrun clang++ -O3 -DNDEBUG -std=c++20 -fmodules-cache-path="$bin/modules" \
    -I"$repo/include" -I"$repo/functions/internal" -I"$repo/tests" -I"$repo/third_party/cgltf" \
    -c "$here/render.mm" -o "$bin/render.o"
  xcrun clang++ -O3 -DNDEBUG -std=c++20 -fobjc-arc -fmodules-cache-path="$bin/modules" \
    "$here/play.mm" "$bin/render.o" "$lib/application/liballoy3d_application.a" \
    "$lib/functions/liballoy3d_functions.a" -lz -framework Foundation -framework CoreML \
    -framework Metal -framework MetalKit -framework Cocoa -framework CoreGraphics \
    -framework CoreImage -framework CoreText -framework ImageIO -framework GameController \
    -Wall -Wextra -o "$bin/play"
fi
