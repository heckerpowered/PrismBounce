#pragma once
#include "selection.h"
#include "horizon.h"
#include <future>

static void renderHorizon(id<MTLDevice> gpu,std::future<horizon::Pipelines> &pending,NSString *root,uint64_t seed,const PackedRegion &stream,id<MTLBuffer> liveDepth,id<MTLBuffer> interiorDepth,const auto &stamp) {
    namespace t=terrain;
    t::Context context;
    t::fs::path path(root.fileSystemRepresentation);
    t::View view(path/"live-view",true);
    t::Scene scene({static_cast<const t::Range *>(stream.ranges.contents),stream.ranges.length/sizeof(t::Range)}, {static_cast<const t::Vertex *>(stream.vertices.contents),stream.vertices.length/sizeof(t::Vertex)});
    t::Mesh source(scene);
    glFinish();
    t::check("near upload");
    stamp("near-upload");
    std::cout<<"NEAR_GL_READY"<<std::endl;

    if(view.w!=960 || view.h!=540 || liveDepth.length!=size_t(view.w)*view.h*17*4) throw std::runtime_error("Horizon requires the 960 by 540 benchmark view");
    // With per-phase visibility, a freshly generated opaque volume is
    // sufficient to stop outer work. Missing cutouts only leave surplus
    // terrain. The stencil in the final draw resolves actual coverage.
    auto depth=interiorDepth ?: [gpu newBufferWithLength:liveDepth.length options:MTLResourceStorageModeShared];
    if(!depth) throw std::runtime_error("No space for the freshly rasterized depth planes");
    for(int phase=0;phase<17;phase++) {
        view.phase(phase?"canonical-s"+std::to_string(phase-1):"canonical");
        size_t offset=size_t(phase)*view.w*view.h;
        if(std::memcmp(view.fg.data(),static_cast<const uint32_t*>(liveDepth.contents)+offset,view.fg.size()*4))
            throw std::runtime_error("Stale foreground depth");
        if(interiorDepth) continue;
        view.begin(false,false,false);
        source.draw(view.stock,false,false);
        glReadPixels(0,0,view.w,view.h,GL_DEPTH_COMPONENT,GL_FLOAT,static_cast<float *>(depth.contents)+offset);
    }
    t::check("fresh near depth");
    stamp("near-depth");

    NSString *input=[root stringByAppendingPathComponent:@"horizon-view"];
    auto before=Clock::now();
    auto pipelines=pending.get();
    auto field=pipelines.generate(input,seed,depth,seconds(before));
    stamp("horizon");
    t::TrianglePages pages(scene.opaqueCount);
    for(const auto &page:field.chunks) {
        pages.append({static_cast<const t::TrianglePages::Part *>(page.ranges.contents),page.ranges.length/sizeof(t::TrianglePages::Part)},
                     {static_cast<const t::Vertex *>(page.vertices.contents),page.vertices.length/sizeof(t::Vertex)});
    }
    source.attach(pages);
    view.phase("canonical");
    glFinish();
    t::check("outer upload");
    stamp("horizon-upload");
    std::cout<<"HORIZON_READY"<<std::endl;
    auto solid=view.opaque(source,true);
    view.translucent(source,{},true);
    auto frame=view.read(true);
    stamp("first-frame");
    std::cout<<"FIRST_FRAME"<<std::endl;
    auto selection=t::reduce(view,scene,pages,source,std::move(solid),frame);
    stamp("first-reduction");
    bool exact=selection.opaque.exact() && selection.final.exact();
    std::cout<<(exact?"REDUCED_READY":"REDUCTION_REJECTED")<<std::endl;
    // Audit only after the last measured milestone. An erroneous tagged
    // pass must not leave a supposedly reusable compact stream on disk.
    view.verifySource(source,selection.witness,frame);
    stamp("first-frame-audit");
    // Nothing serialized is subsequently used to produce this view.
    field.save((path/"outer.pbc").c_str());
    std::ofstream report(path/"horizon.json");
    report << field.metrics;
    report.close();
    if(!report) throw std::runtime_error("Cannot save horizon metrics");
    if(exact) selection.geometry.save(path/"first-reduced");
    std::ofstream summary(path/"first-frame.json");
    summary<<"{\"source_triangles\":"<<scene.triangles()+pages.triangles()-scene.liveCount
        <<",\"live_triangles\":"<<scene.liveCount<<",\"reduced_triangles\":"<<selection.mesh->triangles-scene.liveCount
        <<",\"opaque_color\":"<<selection.opaque.color<<",\"opaque_depth\":"<<selection.opaque.depth
        <<",\"final_color\":"<<selection.final.color<<",\"final_depth\":"<<selection.final.depth<<"}\n";
    summary.close();
    if(!summary) throw std::runtime_error("Cannot save first-frame comparison");
}
