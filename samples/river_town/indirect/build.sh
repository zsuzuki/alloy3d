#!/bin/bash
# Inputs are a local copy of quarter/, its GRV2 pack, and an Alloy3D Release build.
set -euo pipefail
if [ "$#" != 1 ]; then
    echo "usage: bash build.sh experiment-directory" >&2
    exit 2
fi
root=$(cd "$1" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
cd "$here/../../.."
out="$root/bin"
lib="$root/release"
mkdir -p "$out"
compile() {
    xcrun clang++ -std=c++20 -O3 -DNDEBUG -fmodules-cache-path="$out/modules" -Iinclude \
        -Ifunctions/internal -Itests -Ithird_party/cgltf -I"$here/../foliage" \
        -I"$root/quarter" -I"$out" "$@" -framework Foundation
}
xcrun -sdk macosx metal -std=metal3.1 -fmodules-cache-path="$out/modules" \
    -c "$here/bake.metal" -o "$out/bake.air"
xcrun -sdk macosx metallib "$out/bake.air" -o "$out/bake.metallib"
compile -fobjc-arc "$here/bake.mm" -framework Metal -o "$out/bake"
compile "$here/measure.mm" -framework CoreML -o "$out/measure"
sed -n '/^struct View {/,/^static constexpr View views\[\]/p; /^static constexpr View views\[\]/,/^};/ { /^static constexpr View views\[\]/!p; }' \
    "$root/quarter/views.mm" > "$out/cameras.h"
link() {
    compile "$@" "$lib/application/liballoy3d_application.a" "$lib/functions/liballoy3d_functions.a" \
        -lz -framework Metal -framework MetalKit -framework Cocoa -framework CoreML \
        -framework CoreGraphics -framework CoreImage -framework CoreText -framework ImageIO -framework GameController
}
link "$here/bench.mm" -o "$out/light"
link "$here/viewer.mm" -o "$out/CrescentLight"
