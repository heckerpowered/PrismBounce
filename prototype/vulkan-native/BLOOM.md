# Optional Vulkan Bloom for native PrismBounce

Source overlay for PrismBounce commit **257b2b8**. Apply into the repository root without replacing the primary tracer, world, hardware acceleration, mixins, or build script. The only existing files edited are `prototype/vulkan-native/src/RrDisplay.java` and `prototype/vulkan-native/resources/fabric.mod.json`. If another feature changes either one, merge those two hooks rather than replacing the revised file.

## In game

- `/prismbloom` reports both requested mode and active render state.
- `/prismbloom off`, `/prismbloom standard`, `/prismbloom convolution` select the mode and persist it in the Fabric config directory, `prismbounce-bloom.properties`. Default is **OFF**, including invalid or unreadable saved values. Valid file values are `off`, `standard`, `convolution`; manual file edits apply after restart.
- The native RR path picks up the in-game switch on the next rendered frame. It does not change lighting, emission gain, exposure, or camera. The stock or non-RR renderer is not modified.
- If the requested graph cannot run at the selected extent/device/budget, the renderer displays the normal bloom-off result, logs the reason and shows it in the command status. The saved request is not discarded. Allocation retry is throttled. A 1024² or 2048² FFT is selected with a 60-pixel padded gap; Convolution has a maximum input axis of 1988 (so 1920×1080 fits). 1440p/4K Convolution is not part of this overlay; use Standard or OFF. The aggregate live scratch cap is 512 MiB, including in-flight old extents.
- A mode/extent change retires the old graph once the canonical per-frame fence has completed; the existing `PrimaryWorld.release()` device-idle/drain hook covers world close and input resize. No extra device-idle wait is imposed per frame or per mode change. Temporarily rotating RR image views use separate per-frame descriptor sets, never updating a set in flight. Preflight is completed before optional compute commands are emitted.

## Build

Use the native prototype's `build.sh` with JDK 25, [the Kotlin compiler](README.md#build), and your semicolon/colon-separated **named** Minecraft 26.3 classpath, including the patched mc-dlss and Streamline API, Fabric command API v2 and Fabric API base (nested in the Fabric API distribution), alongside Fabric Loader, Minecraft, JOML and LWJGL Vulkan/shaderc. This overlay bundles none of those dependencies. Runtime GLSL is compiled through shaderc.

The simple CPU test at `test/BloomSettingsTest.java` takes a fresh temporary directory. It verifies the actual Brigadier literals, persistence/defaults and FFT bounds, and exports all three tone-map shader variants for compile validation. Named-classpath javac for the exact base plus overlay and 19 shaderc modules was verified without launching Minecraft. The earlier 1080p hardware fixture proved its graph and mode change, not this refactor's fresh resize/lifecycle. Re-test this particular overlay in game before claiming live resizing or merging to production.

The Standard graph and convolution FFT derive from Lethal's MIT-licensed compute path; attribution is included under `resources/bloom/LICENSE-Lethal.txt`. The convolution kernel is an original, normalized smooth QA optical model (finite padded support at the stated tolerance), not the original Lethal lens. Bloom samples the linear RR output and adds only its signed contribution before the existing SDR tone map. Never include the optional graph output in GI or RR history.
