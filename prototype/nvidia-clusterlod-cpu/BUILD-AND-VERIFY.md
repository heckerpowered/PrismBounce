# PrismBounce NVIDIA cluster candidates, isolated CPU adapter
Source-only reproducer. No renderer/default change, GPU, assets or private native scene included.
Third-party license/provenance is in THIRD_PARTY_NOTICES.md.

Build, without upstream scripts:

    shasum -a 256 -c VENDOR_SHA256SUMS.txt
    clang++ -std=c++20 -O2 -Ivendor/nvidia -Ivendor/meshopt/src nvc_adapter.cpp vendor/nvidia/meshopt_clusterlod.cpp vendor/meshopt/src/*.cpp -o nvc_adapter

Run:

    ./nvc_adapter owned-input.nvc generated-only.json raw 128
    ./nvc_adapter owned-input.nvc generated-only-repeat.json repeat 128

NVC1 little-endian 48 B header: magic NVC1, u32 triangle count, three i32
SectionCompiler owner XYZ, u32 uniform material, i8 normal axis (0=x,1=y,2=z),
i8 normal sign, 2 B reserved, four i32 repeating UV matrix entries per physical
non-normal axis, u32 tint. Framed triangles 72 B: 9 f32 absolute xyz in
original order, 6 f32 original UV, u32 material, u32 original primitive, u32
original draw rank. Each input is one material/state, owner and hard normal.
Producer must reject non-opaque, fluid, cutout, emissive and refractive sources;
a numeric material is not provenance.

Raw preserves per-corner UV exactly. Repeat lifts each triangle UV by a
validated integer offset per triangle; this is not a seam or appearance
guarantee. Keep all exact original input for cross-boundary/rank tests.

Output group id/depth/terminal/upstream sphere/error, cluster index lists with
generating group (refined, -1 original), actual input-vertex AABB. Output
candidate pair for group G is its clusters versus all clusters with
refined==G. FLT_MAX terminal is not a usable error certificate. SDK mesh-unit
errors are scheduling hints only. renderer_admitted=false unconditionally.
Caller must prove native-vs-candidate geometry/attribute/optics and atomic
closure before any renderer publication. The private verifier validates only
an authorized source manifest and corresponding scratch inputs/outputs.

## Strict coplanar research profile

First split one authorized opaque mesh source into connected true-coplanar
components with Stage-Guarded-Coplanar-Inputs.py. Pass one component at a
time to strict-repeat, never carrying original unexamined outside geometries:

    ./nvc_adapter owned-plane.nvc guarded-candidate.json strict-repeat 128

Strict variant uses original NVIDIA clodBuild, with all exposed outer/inner
edges locked, permissive and sloppy fallback off, and no border dilation.
Default 128 and diagnostic 32 are separate test scopes. Independent
Verify-Guarded-Plane-Union.py checks the finite oriented planar area and
boundary chain for each whole generating-family replacement. No asset is
approved even when its plane union passes: qualified texture source tile and
original priority/UV, current material behavior and independently matched
reference rendering remain separate gates. Incomplete coverage retains native
geometry and is not converted to special sky. No private inputs or outputs
belong in the worktree.
