# Third-party licenses and assets

The [MIT License](LICENSE) in the repository root covers PrismBounce's own code and documentation. Third-party code, dependencies, and assets retain their original terms and notices.

- **Lethal.** The FFT bloom and local exposure ports retain the [bloom MIT notice](prototype/vulkan-native/resources/bloom/LICENSE-Lethal.txt) and the [local exposure MIT notice](prototype/vulkan-native/resources/licenses/lethal-local-exposure.txt). Include the corresponding notice when distributing either implementation.
- **Minecraft, Unreal Engine, NVIDIA runtimes, and other dependencies.** The respective providers' terms apply to the Minecraft software, original block assets, private saves, the default Unreal Engine convolution kernel, DLSS and Streamline binaries, and drivers. Tests may read from installed software or saves the user has authorized. That access does not grant permission to include extracted assets, runtimes, or personal worlds in source distributions.
- **Papers and open-source samples.** A citation alone does not imply a port. Pull requests that incorporate an external implementation should record the upstream URL, pinned revision, imported files, and original license and attribution. If the license is unverified, the distribution terms are incompatible, or the origin is unclear, use the work for reference only. Keep the original license for standalone dependencies distributed unchanged.

Before a release, review the actual contents of the source tree, assets, JARs, and reproduction packages individually. This document grants no blanket permission to redistribute third-party dependencies.
