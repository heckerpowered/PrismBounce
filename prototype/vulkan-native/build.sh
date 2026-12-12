#!/usr/bin/env bash
set -euo pipefail
: "${PRISM_CLASSPATH:?Use the named 26.3 runtime classpath (include patched mc-dlss and Streamline for the full client)}"
cd -- "$(dirname -- "$0")"
mkdir -p build
work=$(mktemp -d build/native.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
sources=(../native-emission/vulkan/NativeEmissionSceneBuffer.java)
case "${1:-}" in
    --standalone)
        artifact=prismbounce-native-standalone.jar
        for source in src/*.java; do
            if ! grep -Fxq "${source##*/}" standalone/exclude.txt; then
                sources+=("$source")
            fi
        done
        resources=(-C standalone fabric.mod.json -C resources prism-primary.mixins.json
            -C resources prism-primary.comp -C resources transport -C resources sharc)
        ;;
    "")
        artifact=prismbounce-native.jar
        sources+=(src/*.java)
        resources=(-C resources .)
        ;;
    *)
        echo "Usage: bash build.sh [--standalone]" >&2
        exit 2
        ;;
esac
mkdir -p "$work/classes"
javac --release 25 -encoding UTF-8 -proc:none -cp "$PRISM_CLASSPATH" -d "$work/classes" "${sources[@]}"
jar --create --file "$work/$artifact" -C "$work/classes" . "${resources[@]}"
mv -f -- "$work/$artifact" "build/$artifact"
echo "build/$artifact"
