#!/bin/bash
# Diagnostic runs only. Compare the same asynchronous path with and without access to ANE.
set -euo pipefail
out=$(cd "$1" && pwd)
res=$(cd "$2" && pwd)
models=$(cd "$3" && pwd)
py=$4
here=$(cd "$(dirname "$0")" && pwd)
dest="$out/traces"
mkdir "$dest"
for device in ane cpu; do
    MTL_DEBUG_LAYER=0 xcrun xctrace record --template 'Core ML' --no-prompt \
        --output "$dest/$device.trace" --launch -- "$out/bin/drive" "$out" "$res" "$models" \
        "$dest/$device" "$device" 1 lead 3 van
    xcrun xctrace export --input "$dest/$device.trace" \
        --xpath "/trace-toc/run[@number='1']/data/table[@schema='time-profile']" \
        --output "$dest/$device.xml"
    "$py" -B "$here/../river_town/indirect/devices.py" "$out" stacks "$dest/$device.xml"
done
