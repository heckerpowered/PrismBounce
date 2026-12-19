#pragma once
#include "terrain_gl.h"

namespace terrain {
struct Selection {
    Coverage coverage;
    Geometry geometry;
    std::unique_ptr<Mesh> mesh;
    Errors opaque, final;
    Frame witness;
};

// Multiple nonwinning water layers may reach the same sample. Try
// dropping the earlier layers first, retaining a deletion only when
// stock blending reproduces the full target. Cap work on deep stacks.
// Keep winners and live water in the same order throughout.
inline void trimWater(View &view,const Scene &scene,const TrianglePages &outer,const Frame &opaque,const Frame &target,const vector<uint32_t> &winners,vector<uint32_t> &water) {
    if(water.size()<=winners.size()+1 || water.size()>winners.size()+8) return;
    SurfaceSelection trial;
    for(size_t i=0;i<water.size();) {
        if(std::binary_search(winners.begin(),winners.end(),water[i])) {
            ++i;
            continue;
        }
        trial.water=water;
        trial.water.erase(trial.water.begin()+i);
        Mesh mesh(trial.assemble(scene,view.camera,outer));
        if(Errors(target,view.blendOver(mesh,opaque)).exact()) water.swap(trial.water);
        else ++i;
    }
}

// Supply the tagged opaque and blended samples of the same full draw,
// including foreground. The returned witness owns the opaque ID plane.
// Verify the ordinary shaders independently before accepting saved data.
inline Selection reduce(View &view,const Scene &scene,const TrianglePages &outer,const Mesh &source,Frame original,const Frame &composite) {
    Coverage coverage(original, scene.opaqueCount + outer.triangles());
    SurfaceSelection chosen;
    chosen.singles = coverage.winners;
    chosen.water = view.fluids(scene,composite);
    std::unique_ptr<Mesh> result;
    Geometry geometry;
    Frame front, final;
    for (int iteration = 0; iteration < 3; ++iteration) {
        geometry = chosen.assemble(scene, view.camera, outer);
        // The angular range retained for just this phase usually has no
        // competing samples left. Drop the stencil only if a real draw
        // reproduces the protected source. Keep this choice in draws.bin.
        auto angular = std::find_if(geometry.draws.begin(),geometry.draws.end(),[](const Draw &d){return d.layer==Horizon;});
        if(angular!=geometry.draws.end()) angular->layer=Solid;
        result = std::make_unique<Mesh>(geometry);
        front = view.opaque(*result, false, false, true);
        if(angular!=geometry.draws.end() && !Errors(original,front).exact()) {
            angular->layer=Horizon;
            result = std::make_unique<Mesh>(geometry);
            front = view.opaque(*result, false, false, true);
        }
        if (Errors(original, front).exact()) break;
        size_t before = chosen.paired.size();
        chosen.select(coverage, original, front, scene.opaqueCount);
        if (chosen.paired.size() == before) break;
    }
    view.translucent(*result);
    final = view.read(false);
    // An earlier translucent fragment can still contribute to the
    // blend. First recover just those that reach a changed sample. A
    // recovered triangle can also cover an originally correct sample,
    // so check the entire frame before dropping the restriction.
    const auto winners=chosen.water;
    for(int pass=0;pass<3 && Errors(original,front).exact() && !Errors(composite,final).exact();++pass) {
        if(pass<2) {
            if(!view.recoverFluids(source,scene,original,chosen.water,composite,pass?nullptr:&final)) continue;
            if(!pass) trimWater(view,scene,outer,original,composite,winners,chosen.water);
        } else if(!chosen.restoreFluidPairs()) break;
        bool stencil=result->needsStencil();
        geometry=chosen.assemble(scene,view.camera,outer);
        if(!stencil) for(auto &draw:geometry.draws) if(draw.layer==Horizon) draw.layer=Solid;
        result=std::make_unique<Mesh>(geometry);
        front=view.opaque(*result,false,false,true);
        view.translucent(*result);
        final=view.read(false);
    }
    return {std::move(coverage),std::move(geometry),std::move(result),Errors(original,front),Errors(composite,final),std::move(original)};
}
} // namespace terrain
