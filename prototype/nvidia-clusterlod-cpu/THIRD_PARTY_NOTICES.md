# Pinned third-party source notices

The project-owned adapter and verification code is MIT (see adjacent LICENSE).
No production/runtime default is modified by this private scratch integration.

- NVIDIA vk_lod_clusters, git commit 5da505b45074243de8656f8f05ae63b64cec2211.
  The two source files under vendor/nvidia are unmodified Git blobs. Preserve all
  per-file notices. The header has upstream meshoptimizer MIT notice and states
  NVIDIA modification; the sample compilation TU includes NVIDIA Apache-2.0
  terms. The repository Apache-2.0 text is kept as vendor/nvidia/LICENSE.
  Header records its origin as zeux/meshoptimizer/demo/clusterlod.h at
  9443e0cbd49eb82d7672714faa476e158af11366.
- nvpro_core2 git commit 97ba61d7d9671dcb8ed97c26a151211a09c9cde9, selected
  explicitly because the sample points to floating main by default. Its
  third_party/meshoptimizer Git tree 15478437866cfcfa3409369a3f897848c17d8521
  is vendored source-only as supplied by NVIDIA. Meshoptimizer 1.3 (1030), MIT,
  source notices and vendor/meshopt/LICENSE.md preserved. Core2 license text is
  retained for provenance; no other framework source is compiled.
- No upstream scripts, close-source SDK binaries, textures, assets, or GPU
  dependencies are used. Project commands explicitly compile only listed C++.
- The local derived original estate fixtures/output are private and must not
  be redistributed with project code. Their receipt binds only numeric mesh
  inputs, not world archives, textures, or production attribution.
