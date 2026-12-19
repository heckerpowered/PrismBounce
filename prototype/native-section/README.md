# Native chunk section meshes

`section_mesh.py` converts a `capture.json` file from the game's chunk compiler into a ray tracing scene. It preserves geometry that extends beyond block boundaries, model UVs, material layers, texture IDs, tints, block states, and per-quad emission without branching on block names. It excludes propagated light levels and vanilla ambient occlusion (AO) from the materials.

## Convert a capture

```sh
python3 -B section_mesh.py --output mesh.bin capture.json
```

The converter builds the CPU-side scene and query structures. It raises an error if it cannot reconstruct fluid face attributes. The converter does not include the in-game capture tool, texture uploads, GPU traversal, or a complete path tracer.

## PBM1 geometry

PBM1 uses little-endian byte order. Texture descriptors live in a separate materials JSON file.

| Record | Size | Fields in storage order |
| --- | ---: | --- |
| Header | 16 bytes | Four-byte magic followed by three unsigned integers for the node, triangle, and material counts |
| BVH node | 40 bytes | Six floats for the bounds, then four signed integers for the left child, right child, first triangle, and triangle count |
| Triangle | 64 bytes | Nine position floats, six UV floats, and an unsigned material index |

Node 0 is the root. Leaves have a positive triangle count. Each branch has two distinct child indices.

## GPU traversal and materials

`section_bvh.glsl` traverses the PBM1 BVH on the GPU and calls back into the material code to determine opacity. In-game render callback integration remains untested.

MTL1 stores the original RGBA8 data from the captured `SpriteContents` alongside material descriptors. The initial format uses the first frame and preserves per-layer transparency flags for materials such as fluids and glass. In-game material transfer remains untested.

Existing MTL1 scenes can use the [vanilla Java 26.3 PBR library](PBR.md). `bake_pbr.py` exports data maps for each texture and a material catalog from a local client. The native path tracer matches first-frame content at load time, so existing captures need no changes.

## Checks

Run the Python tests and compile the shader fixture from this directory.

```sh
python3 -B -m unittest discover -v
glslc shader-compile-fixture.comp -o /tmp/prismbounce-bvh.spv
```
