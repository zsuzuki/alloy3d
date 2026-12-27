#!/bin/bash
# Always keep image inspection separate from latency measurements.
set -euo pipefail
if [ "$#" != 2 ]; then
    echo "usage: bash run.sh experiment-directory check|walk|stress" >&2
    exit 2
fi
root=$(cd "$1" && pwd)
action=$2

if [ "$action" = check ]; then
    mkdir "$root/check"
    for mode in base keys dense ane reference; do
        MTL_DEBUG_LAYER=1 "$root/bin/light" "$root" "$mode" check "$root/check/$mode"
    done
elif [ "$action" = walk ] || [ "$action" = stress ]; then
    mkdir "$root/$action"
    i=0
    for mode in base keys ane dense gpu cpu cpu gpu dense ane keys base; do
        MTL_DEBUG_LAYER=0 "$root/bin/light" "$root" "$mode" "$action" "$root/$action/$i-$mode"
        i=$((i + 1))
    done
else
    echo "usage: bash run.sh experiment-directory check|walk|stress" >&2
    exit 2
fi
