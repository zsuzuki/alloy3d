#!/bin/bash
# Optional sensitivity check. Keep the fitted weights, both baked tables and all
# candidate images untouched. Only replace the target with a denser reference.
set -euo pipefail
root=$(cd "$1" && pwd)
work="$root/confirm"
mkdir "$work"
mkdir "$work/check"
for source in baseline release pack check/base check/keys check/dense check/ane; do
    ln -s "$root/$source" "$work/$source"
done
"$root/bin/bake" "$root/bin/bake.metallib" "$root/scene.bin" "$work/reference.f32" 16384
"$root/bin/measure" "$work" tables
MTL_DEBUG_LAYER=1 "$root/bin/light" "$work" reference check "$work/check/reference"
