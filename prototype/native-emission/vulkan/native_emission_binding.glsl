// Match NativeEmissionSceneBuffer and original Vulkan scene SSBO at binding 1.
// Define PRISM_SCENE_WORD(i) to index that SSBO, then include this file.
// The scene's existing BVH and material readers use the first two macros.
#ifndef PRISM_SCENE_WORD
#error PRISM_SCENE_WORD must index Vulkan terrain storage
#endif
#define PRISM_MESH_WORD(i) PRISM_SCENE_WORD(2u+(i))
#define PRISM_MATERIAL_WORD(i) PRISM_SCENE_WORD(2u+PRISM_SCENE_WORD(0u)+(i))
uint prismEmissionStart(){
    return 2u+PRISM_SCENE_WORD(0u)+PRISM_SCENE_WORD(1u);
}
#define PRISM_EMITTER_WORD(i) PRISM_SCENE_WORD(prismEmissionStart()+(i))
uint prismOpaqueTrailerStart(){
    return prismEmissionStart()+PRISM_EMITTER_WORD(4u)+4u*PRISM_EMITTER_WORD(5u);
}
