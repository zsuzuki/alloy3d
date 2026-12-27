#!/bin/bash
# Compile against the local Release build and a read-only snapshot of quarter/.
set -eu
usage() {
    echo "usage: bash build.sh release quarter-snapshot bin-dir [grove-dir new.app [--mixed|--split]]" >&2
    exit 2
}
case "$#" in
    3|5) ;;
    6) [ "$6" = --mixed ] || [ "$6" = --split ] || usage ;;
    *) usage ;;
esac
lib=$1
quarter=$2
out=$3
here=$(cd "$(dirname "$0")" && pwd)
cd "$here/../../.."
if [ "$#" -ge 5 ]; then
    pack=$4
    app=$5/Contents
    case "$(head -c 4 "$pack/trees.bin")" in
        GRV2)
            if [ "${6:-}" = --mixed ]; then
                name=CrescentForks
                suffix='.forks'
                label='小枝5本＋間引き'
            else
                name=CrescentSplit
                suffix='.forks.split'
                label='小枝5本＋LOD分離'
            fi ;;
        GRV1)
            if [ "$#" = 6 ]; then
                echo "$6 requires the GRV2 five-shoot pack" >&2
                exit 2
            fi
            name=CrescentGrove
            suffix=''
            label='枝共有＋LOD' ;;
        *)
            echo "expected a GRV1 or GRV2 pack in $pack" >&2
            exit 2 ;;
    esac
fi
mkdir -p "$out"
compile() {
    xcrun clang++ -std=c++20 -O3 -DNDEBUG -fmodules-cache-path="$out/modules" \
      -Iinclude -Ifunctions/internal -Itests -Ithird_party/cgltf -I"$here" -I"$quarter" -I"$out" \
      "$@" "$lib/application/liballoy3d_application.a" "$lib/functions/liballoy3d_functions.a" \
      -lz -framework Metal -framework MetalKit -framework Cocoa -framework Foundation \
      -framework CoreGraphics -framework CoreImage -framework CoreText -framework ImageIO -framework GameController
}
sed -n '/^struct View {/,/^static constexpr View views\[\]/p; /^static constexpr View views\[\]/,/^};/ { /^static constexpr View views\[\]/!p; }' "$quarter/views.mm" > "$out/cameras.h"
compile "$here/bench.mm" -o "$out/bench"
compile "$quarter/visit.cpp" -o "$out/visit"

if [ "$#" -ge 5 ]; then
    # Keep movement, collision, lighting and controls in sync with the original viewer.
    python3 - "$quarter/town.mm" "$out/walk.mm" "$label" "$name" <<'PY'
from pathlib import Path
import sys

text = Path(sys.argv[1]).read_text()
split = sys.argv[4] == 'CrescentSplit'
groups = ', replay.separate' if split else ', false'
hooks = {
    '三日月橋の街区': '三日月橋の街区  ·  ' + sys.argv[3],
    'ApplicationContext::ModelPtr model;': '''ApplicationContext::ModelPtr model;
    foliage::Grove<ApplicationContext::ModelPtr> grove;''',
    'ctx.SetDirectionalLight3D(day.sun);': '''grove.load(
            foliage::Path(path.fileSystemRepresentation).parent_path(),
            [&](const foliage::Path &p) {
                auto part = ctx.LoadModel(p.string());
                if (!part || !part->IsLoaded() || part->TextureLoadFailed())
                    throw std::runtime_error("Cannot load " + p.string());
                return part;
            }''' + groups + ''');
        ctx.SetDirectionalLight3D(day.sun);''',
    'ctx.DrawModel3D(model, Zero, Zero, One);': '''ctx.DrawModel3D(model, Zero, Zero, One);
        grove.draw(ctx, camera);''',
}
if split:
    text = '#include "replay.h"\n' + text
    hooks.update({
        'std::unique_ptr<Streets> streets;': '''std::unique_ptr<Streets> streets;
    foliage::Replay replay;''',
        'input(dt);': 'if (!replay.active) input(dt);',
        'auto &camera = ctx.GetCamera();': '''if (replay.active)
            replay.update(*streets, eye, look, elapsed);
        auto &camera = ctx.GetCamera();''',
    })
for key, hook in hooks.items():
    if text.count(key) != 1:
        raise ValueError(f'quarter/town.mm changed at {key}')
    text = text.replace(key, hook)
Path(sys.argv[2]).write_text('#include "grove.h"\n' + text)
PY
    compile "$out/walk.mm" -o "$out/$name"
    mkdir "$5"
    mkdir -p "$app/MacOS" "$app/Resources/shaders"
    cp "$out/$name" "$app/MacOS/"
    cp "$lib/shaders/shaders.metallib" "$app/Resources/shaders/"
    cp "$pack"/*.glb "$pack"/*.png "$pack"/daylight.ibl "$pack"/trees.bin "$app/Resources/"
    cat > "$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$name</string>
    <key>CFBundleIdentifier</key><string>org.alloy3d.rivertown.foliage$suffix</string>
    <key>CFBundleExecutable</key><string>$name</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
    plutil -lint "$app/Info.plist"
fi
