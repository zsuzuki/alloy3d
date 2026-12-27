#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
room="$here/../room_gi"
repo=$(cd "$here/../.." && pwd)
root=$(cd "$1" && pwd)
bin="$root/bin"
lib="$root/release"
mkdir -p "$bin/modules"
xcrun -sdk macosx metal -std=metal3.1 -fmodules-cache-path="$bin/modules" \
    -DALLOY3D_GI_MATCH_POINT_LIGHT -DALLOY3D_GI_SPOT_PAIR -c "$room/field.metal" -o "$bin/field.air"
xcrun -sdk macosx metallib "$bin/field.air" -o "$bin/field.metallib"
flags=(-std=c++20 -O3 -DNDEBUG -fmodules-cache-path="$bin/modules" -Wall -Wextra)
for target in bake measure; do
    xcrun clang++ "${flags[@]}" -fobjc-arc "$room/$target.mm" -framework Foundation \
        -framework Metal -framework CoreML -o "$bin/$target"
done
xcrun clang++ "${flags[@]}" -isystem "$repo/include" -I"$repo/functions/internal" -I"$repo/tests" \
    -I"$repo/third_party/cgltf" -c "$here/street.mm" -o "$bin/street.o"
for target in capture drive; do
    xcrun clang++ "${flags[@]}" -fobjc-arc -I"$room" "$here/$target.mm" "$bin/street.o" \
        "$lib/application/liballoy3d_application.a" "$lib/functions/liballoy3d_functions.a" \
        -lz -framework Foundation -framework CoreML -framework Metal -framework MetalKit \
        -framework Cocoa -framework CoreGraphics -framework CoreImage -framework CoreText \
        -framework ImageIO -framework GameController -o "$bin/$target"
done
cp "$here/lenses.metal" "$bin"
