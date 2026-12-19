#!/bin/bash
# bash run.sh PINNED_UPSTREAM VANILLA_SERVER_BUNDLE OUTPUT_DIRECTORY
set -euo pipefail
if [[ $# != 3 ]]; then
    echo "usage: bash run.sh UPSTREAM_CHECKOUT MINECRAFT_26.3_SERVER_BUNDLE OUTPUT_DIRECTORY" >&2
    exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
upstream=$(cd "$1" && pwd)
bundle=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
mkdir -p "$3"
out=$(cd "$3" && pwd)
work="$out/work"
mkdir -p "$work/lib" "$work/classes" "$work/generated"
py=${PYTHON:-python3}
java=${JAVA_HOME:+$JAVA_HOME/bin/}java
javac=${JAVA_HOME:+$JAVA_HOME/bin/}javac
"$py" - "$bundle" "$work" <<'PY'
from pathlib import Path
import sys, zipfile
root = Path(sys.argv[2])
with zipfile.ZipFile(sys.argv[1]) as archive:
    for name in archive.namelist():
        if name.startswith("META-INF/libraries/") and name.endswith(".jar"):
            (root/"lib"/Path(name).name).write_bytes(archive.read(name))
    [[_, version, jar]] = [s.split("\t") for s in archive.read("META-INF/versions.list").decode().splitlines()]
    if version != "26.3":
        raise ValueError(f"Expected Minecraft 26.3, found {version}")
    (root/"server.jar").write_bytes(archive.read("META-INF/versions/"+jar))
PY
cd "$work"
cp_arg="$work/classes:$work/server.jar:$work/lib/*"
"$javac" -cp "$cp_arg" -d classes "$upstream"/oracle/src/main/java/mccuda/oracle/*.java
: "${KOTLIN_HOME:?Set KOTLIN_HOME to a Kotlin compiler distribution with JVM 25 support}"
libraries=$(printf ':%s' "$work"/lib/*.jar)
"$KOTLIN_HOME/bin/kotlinc" -jvm-target 25 -Xno-param-assertions -Xno-call-assertions \
    -cp "$work/classes:$work/server.jar$libraries" -include-runtime -no-reflect \
    -d "$work/density-reference.jar" "$here/DensityReference.kt"
"$java" --enable-native-access=ALL-UNNAMED -cp "$cp_arg" mccuda.oracle.Main export-ir --data "$work/data"
data="$work/data/gamedata/26.3"
"$py" "$here/../generate.py" "$upstream/cuda/codegen" "$data/overworld_ir.json" "$data/overworld_terrain.json" \
    generated/mccuda_router.cuh generated/density_bounds.cuh
xcrun clang++ -std=c++20 -O2 -ffp-contract=off -fblocks -Igenerated -I"$upstream/cpu/include" \
    -I"$upstream/cuda/include" -I"$upstream/third_party" "$here/mac_proxy.cpp" \
    "$upstream"/cpu/src/{ir,rng,seed_tables}.cpp -framework OpenCL -o mac_proxy
xcrun clang++ -std=c++20 -O2 "$here/project.cpp" -o project
for region in a b; do
    if [[ $region == a ]]; then x=0; z=100352; else x=-1024; z=-1024; fi
    "$java" -Xmx2g --enable-native-access=ALL-UNNAMED -cp "$work/density-reference.jar:$cp_arg" mccuda.oracle.DensityReference \
        123456789 "$x" "$z" 1024 "ref-$region.mask"
    for pitch in 1 2 4 8 16 32; do
        ./mac_proxy "$data/overworld_ir.json" "$here/proxy.cl" 123456789 "$x" "$z" 1024 "$pitch" \
            "$region-$pitch.mask" | tee gpu-device.txt
    done
done
device=$(awk -F ' pitch=' 'NR==1 {print $1}' gpu-device.txt)
"$py" "$here/measure.py" ./project "$work" "$out" --device "$device OpenCL"
"$py" "$here/preview.py" ./project "$work" "$out"
