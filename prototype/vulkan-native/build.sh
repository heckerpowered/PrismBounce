#!/usr/bin/env bash
set -euo pipefail
: "${PRISM_CLASSPATH:?Use the named 26.3 runtime classpath (include patched mc-dlss and Streamline for the full client)}"
cd -- "$(dirname -- "$0")"
mkdir -p build
work=$(mktemp -d build/native.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
: "${KOTLIN_HOME:?Set KOTLIN_HOME to a Kotlin compiler distribution with JVM 25 support}"
compiler=("$KOTLIN_HOME/bin/kotlinc" -jvm-target 25 -Xno-param-assertions -Xno-call-assertions)
sources=(../native-emission/vulkan/NativeEmissionSceneBuffer.kt)
case "${1:-}" in
    --standalone)
        artifact=prismbounce-native-standalone.jar
        for source in src/*.kt; do
            if ! grep -Fxq "${source##*/}" standalone/exclude.txt; then
                sources+=("$source")
            fi
        done
        compiler+=(-include-runtime -no-reflect)
        resources=(-C standalone fabric.mod.json -C resources prism-primary.mixins.json
            -C resources prism-primary.comp -C resources transport -C resources sharc
            -C "$KOTLIN_HOME" license/LICENSE.txt -C "$KOTLIN_HOME" license/NOTICE.txt
            -C "$KOTLIN_HOME" license/COPYRIGHT.txt)
        ;;
    "")
        artifact=prismbounce-native.jar
        sources+=(src/*.kt)
        resources=(-C resources .)
        ;;
    *)
        echo "Usage: bash build.sh [--standalone]" >&2
        exit 2
        ;;
esac
mkdir -p "$work/classes"
"${compiler[@]}" -cp "$PRISM_CLASSPATH" -d "$work/$artifact" "${sources[@]}"
javac --release 25 -encoding UTF-8 -proc:none -cp "$work/$artifact:$PRISM_CLASSPATH" \
    -d "$work/classes" src/RayQueryFeatures.java src/SharcFeatures.java
jar --update --file "$work/$artifact" -C "$work/classes" . "${resources[@]}"
mv -f -- "$work/$artifact" "build/$artifact"
echo "build/$artifact"
