#!/usr/bin/env bash
set -euo pipefail
: "${PRISM_CLASSPATH:?Use the named 26.3 fixture classpath including mc-dlss and Streamline}"
cd -- "$(dirname -- "$0")"
mkdir -p build/classes
javac -proc:none -cp "$PRISM_CLASSPATH" -d build/classes src/*.java ../far-terrain-mc/src/main/java/prism/ultrafar/TerrainField.java ../native-emission/vulkan/NativeEmissionSceneBuffer.java
jar --create --file build/prismbounce-native.jar -C build/classes . -C resources . -C ../far-terrain-mc/src/main/resources assets/prism_ultrafar/shaders/include/terrain.glsl
