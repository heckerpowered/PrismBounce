#!/bin/bash
# Build from stock 26.3 data and the pinned minecraft-terrain-cuda checkout.
set -euo pipefail
if [[ $# != 4 ]]; then
    echo 'usage: build_mac.sh upstream generated-router-directory 26.3-data-directory minecraft-client.jar' >&2
    exit 2
fi
here="$(cd "$(dirname "$0")" && pwd)"
up="$1"; router="$2"; data="$3"; client="$4"
py="${PYTHON:-python3}"
metal="$here/metal"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
flags=(-std=c++20 -O2 -isysroot "$sdk" -mmacosx-version-min=15)
"$py" "$metal/compile_graph.py" "$up" "$router/mccuda_router.cuh" "$data/overworld_ir.json" "$metal/generated"
xcrun clang++ "${flags[@]}" -I"$up/cpu/include" -I"$up/third_party" "$metal/biome_tree.cpp" "$up/cpu/src/biome.cpp" "$up/cpu/src/terrain_model.cpp" "$up/cpu/src/rng.cpp" -o "$metal/biome-tree"
"$metal/biome-tree" "$data/overworld_terrain.json" "$metal/generated/tree.bin"
"$py" "$metal/materials.py" "$client" "$data/overworld_terrain.json" "$metal/generated/materials.bin"
for pair in grid:grid-metal run:sparse-metal cold:cold-metal; do
    xcrun clang++ "${flags[@]}" -fobjc-arc -fno-objc-msgsend-selector-stubs "$metal/${pair%%:*}.mm" -framework Metal -framework Foundation -framework OpenGL -o "$metal/${pair##*:}"
done
xcrun clang++ "${flags[@]}" "$here/raster.cpp" -framework OpenGL -o "$here/raster"
