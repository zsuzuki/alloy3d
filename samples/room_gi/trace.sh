#!/bin/bash
# Local Instruments traces are diagnostic only. Never combine these timings with the benchmark.
set -euo pipefail
root=$(cd "$1" && pwd)
res=$(cd "$2" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
python=$3
dest="$root/traces"
mkdir "$dest"
record_room_profile() {
    local tag=$1
    shift
    MTL_DEBUG_LAYER=0 xcrun xctrace record --template 'Core ML' --no-prompt \
        --output "$dest/$tag.trace" --launch -- "$@"
    for table in time-profile ane-hw-intervals; do
        xcrun xctrace export --input "$dest/$tag.trace" \
            --xpath "/trace-toc/run[@number='1']/data/table[@schema='$table']" \
            --output "$dest/$tag-$table.xml"
    done
    "$python" -B "$here/../river_town/indirect/devices.py" "$root" stacks "$dest/$tag-time-profile.xml"
}
for kind in direct hybrid; do
    record_room_profile "$kind" "$root/bin/play" "$root" "$res" court202 "$kind" "$dest/$kind" 900 1
done
record_room_profile cpu "$root/bin/measure" "$root/test/court202" "$root/models" hybrid cpu trace 800 "$dest/cpu"
