#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
root=$(cd "$1" && pwd)
bin="$root/bin"
lib="$root/release"
mkdir -p "$bin/modules"
xcrun -sdk macosx metal -std=metal3.1 -fmodules-cache-path="$bin/modules" \
    -DALLOY3D_GI_MATCH_POINT_LIGHT -c "$here/../room_gi/field.metal" -o "$bin/field.air"
xcrun -sdk macosx metallib "$bin/field.air" -o "$bin/field.metallib"
for target in bake measure; do
    xcrun clang++ -O3 -DNDEBUG -std=c++20 -fobjc-arc -fmodules-cache-path="$bin/modules" \
      -Wall -Wextra "$here/../room_gi/$target.mm" -framework Foundation -framework Metal \
      -framework CoreML -o "$bin/$target"
done
xcrun clang++ -std=c++20 -O3 -DNDEBUG -Wall -Wextra -fmodules-cache-path="$bin/modules" \
    -isystem "$repo/include" -I"$repo/functions/internal" -I"$repo/tests" -I"$repo/third_party/cgltf" \
    "$here/avenue.mm" "$lib/application/liballoy3d_application.a" \
    "$lib/functions/liballoy3d_functions.a" -lz -framework Foundation -framework Metal \
    -framework MetalKit -framework Cocoa -framework CoreGraphics -framework CoreImage \
    -framework CoreText -framework ImageIO -framework GameController -o "$bin/avenue"
cp "$here/signs.metal" "$bin"
