#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>

struct FarHitData {
    int32_t block[4];
    float point[4], normal[4], texel[4], uv[2];
    uint32_t face, model, status, nodes, columns, tests;
};
static_assert(sizeof(FarHitData)==96);

struct FarTrace {
    id<MTLCommandQueue> queue;
    id<MTLComputePipelineState> trace;
    NSArray<id<MTLBuffer>> *scene;
    id<MTLBuffer> mode[2];

    void encode(id<MTLCommandBuffer> pass,id<MTLBuffer> rays,id<MTLBuffer> hits,bool linear=false) const {
        auto buffers=[NSMutableArray arrayWithObjects:rays,hits,nil];
        [buffers addObjectsFromArray:scene];
        [buffers addObject:mode[linear]];
        dispatch(pass,trace,buffers,rays.length/48);
    }
};

static void rayStats(std::ofstream &out,const char *name,id<MTLBuffer> hits,id<MTLBuffer> domain,id<MTLBuffer> tiles,id<MTLBuffer> flags) {
    auto *table=static_cast<const int32_t *>(tiles.contents);
    auto *d=static_cast<const int32_t *>(domain.contents);
    auto *owner=static_cast<const uint8_t *>(flags.contents);
    uint64_t far=0,near=0;
    auto *h=static_cast<const FarHitData *>(hits.contents);
    uint64_t count=hits.length/sizeof(*h),nodes=0,columns=0,tests=0,states[4]={};
    for(size_t i=0;i<count;i++) {
        if(h[i].status>3 || !std::isfinite(h[i].point[3])) throw std::runtime_error("Invalid ray result");
        states[h[i].status]++;
        if(h[i].status==1) {
            int x=(h[i].block[0]>>4)-d[0], z=(h[i].block[2]>>4)-d[1];
            if(x<0 || z<0 || x>=d[2] || z>=d[3] || table[z*d[2]+x]<0) throw std::runtime_error("Hit outside the generated domain");
            uint8_t kind=owner[table[z*d[2]+x]];
            if(kind==1) far++;
            else if(kind==2) near++;
            else throw std::runtime_error("Invisible ray tile");
        }
        nodes+=h[i].nodes;
        columns+=h[i].columns;
        tests+=h[i].tests;
    }
    out<<name<<','<<(count-states[3])<<','<<states[1]<<','<<states[0]<<','<<states[2]<<','<<nodes<<','<<columns<<','<<tests<<','<<far<<','<<near<<'\n';
}

// Geometry stays on the generation device. Only the optional diagnostics
// and the final query result arrays cross the CPU boundary.
static void renderFarRays(id<MTLCommandQueue> queue,NSString *root,NSString *assets,NSString *input,id<MTLBuffer> projection,id<MTLBuffer> domain,id<MTLBuffer> tiles,id<MTLBuffer> chunks,id<MTLBuffer> cols,id<MTLBuffer> occupancy,id<MTLBuffer> veins,id<MTLBuffer> overflow,id<MTLBuffer> capacity,id<MTLBuffer> farFlag,id<MTLBuffer> info,id<MTLBuffer> models,id<MTLBuffer> ranges,id<MTLBuffer> sides,id<MTLBuffer> sprites,id<MTLBuffer> quarts,id<MTLBuffer> zoom,id<MTLBuffer> rules,id<MTLBuffer> stamps,id<MTLBuffer> perm,const auto &pipe,const auto &mem,const auto &val,const auto &data,const auto &write,const auto &stamp) {
    auto size=static_cast<const int *>(domain.contents);
    auto layout=static_cast<const uint32_t *>(projection.contents)+40;
    if(projection.length!=176 || !layout[0] || !layout[1] || uint64_t(layout[0])*layout[1]>UINT32_MAX) throw std::runtime_error("Invalid ray viewport");
    uint32_t side=2,width=layout[0],height=layout[1],count=width*height;
    while(side<uint64_t(std::max(size[2],size[3]))*16) {
        if(side>=65536) throw std::runtime_error("Split the ray domain into regions");
        side*=2;
    }
    auto atlasSize=data(input,@"dimensions.bin");
    if(atlasSize.length!=8) throw std::runtime_error("Invalid atlas dimensions");
    auto dim=static_cast<const uint32_t *>(atlasSize.contents);
    auto pixels=data(input,@"texels.bin");
    if(!dim[0] || !dim[1] || size_t(dim[0])*dim[1]!=pixels.length/4 || pixels.length%4) throw std::runtime_error("Expected RGBA8 atlas");
    auto emission=data(assets,@"region-emission.bin");
    if(emission.length!=info.length/16) throw std::runtime_error("Incompatible emission table");
    auto grid=val(std::array<uint32_t,8>{width,height,side,count,dim[0],dim[1],0x41ba32du,0});
    auto bands=mem(((size_t(side)*side-1)/3)*4);
    auto build=[queue commandBuffer];
    for(uint32_t k=side/2;k>0;k>>=1) {
        if(k==side/2) dispatch(build,pipe(@"far_bound"),@[cols,domain,tiles,farFlag,bands,val(k)],k*k);
        else dispatch(build,pipe(@"far_merge"),@[bands,val(k)],k*k);
    }
    stamp("ray-build",build);
    FarTrace tracer{queue,pipe(@"far_trace"),@[domain,tiles,cols,occupancy,farFlag,info,models,ranges,sides,bands,pixels,sprites,grid,veins,overflow,capacity,stamps],{val(0u),val(1u)}};
    std::ofstream out([root stringByAppendingPathComponent:@"rays.csv"].fileSystemRepresentation);
    out<<"pass,rays,hits,misses,unresolved,nodes,columns,triangles_tested,far_hits,context_hits\n";
    if([[NSFileManager defaultManager] fileExistsAtPath:[input stringByAppendingPathComponent:@"queries.bin"]]) {
        auto queries=data(input,@"queries.bin");
        if(!queries.length || queries.length%48 || queries.length/48>UINT32_MAX) throw std::runtime_error("Invalid FarRay array");
        auto hits=mem(queries.length*2);
        auto query=[queue commandBuffer];
        tracer.encode(query,queries,hits);
        stamp("ray-query",query);
        rayStats(out,"custom",hits,domain,tiles,farFlag);
        write(@"answers.bin",hits);
    }
    size_t rayBytes=size_t(count)*48,hitBytes=size_t(count)*96;
    auto camera=mem(rayBytes),shadow=mem(rayBytes),bounce=mem(rayBytes),sun2=mem(rayBytes);
    auto h0=mem(hitBytes),s0=mem(hitBytes),h1=mem(hitBytes),s1=mem(hitBytes);
    auto direct=mem(size_t(count)*16),lit=mem(size_t(count)*16);
    auto p=[queue commandBuffer];
    // The finite scene owns only farFlag tiles. This distance spans its full diagonal.
    dispatch(p,pipe(@"far_primary"),@[projection,camera,val(float(side*2+768))],count);
    tracer.encode(p,camera,h0);
    stamp("ray-primary",p);
    auto secondary=[queue commandBuffer];
    dispatch(secondary,pipe(@"far_scatter"),@[camera,h0,shadow,bounce,val(0x636bb921u)],count);
    tracer.encode(secondary,shadow,s0);
    tracer.encode(secondary,bounce,h1);
    dispatch(secondary,pipe(@"far_scatter"),@[bounce,h1,sun2,shadow,val(0x429604ddu)],count);
    tracer.encode(secondary,sun2,s1);
    dispatch(secondary,pipe(@"far_integrate"),@[camera,h0,s0,bounce,h1,s1,domain,tiles,cols,quarts,zoom,rules,models,emission,direct,lit,perm],count);
    stamp("ray-indirect",secondary);
    for(auto pair:std::array<std::pair<const char *,id<MTLBuffer>>,4>{{{"primary",h0},{"shadow",s0},{"bounce",h1},{"second-shadow",s1}}}) rayStats(out,pair.first,pair.second,domain,tiles,farFlag);
    // Use the same fixed-view bounce stream for a finite reconnection
    // audit. These revisions identify the immutable resources of this run.
    auto revision=val(std::array<uint32_t,2>{1,1});
    auto options=val(std::array<float,4>{.12f,16.f,.035f,0.f});
    auto anchors=mem(size_t(count)*64), pdf=mem(size_t(count)*4);
    auto connection=[queue commandBuffer];
    dispatch(connection,pipe(@"far_anchors"),@[h1,anchors,revision],count);
    auto reconnect=pipe(@"far_reconnect");
    auto evaluate=[&](id<MTLCommandBuffer> command,id<MTLBuffer> version) {
        dispatch(command,reconnect,@[h0,anchors,shadow,pdf,version,options,domain,tiles,cols,occupancy,farFlag,veins,overflow,capacity,models,ranges,sides,stamps],count);
        tracer.encode(command,shadow,s0);
    };
    evaluate(connection,revision);
    stamp("ray-reconnect",connection);
    rayStats(out,"reconnect",s0,domain,tiles,farFlag);
    auto probability=static_cast<const float *>(pdf.contents);
    auto visibility=static_cast<const FarHitData *>(s0.contents);
    uint32_t proposed=0,incomplete=0;
    for(uint32_t i=0;i<count;i++) {
        if(!std::isfinite(probability[i]) || (probability[i]>0.f)!=(visibility[i].status!=3))
            throw std::runtime_error("Invalid connection density");
        proposed+=probability[i]>0.f;
        incomplete+=probability[i]<0.f || visibility[i].status==2;
    }
    auto stale=[queue commandBuffer];
    evaluate(stale,val(std::array<uint32_t,2>{1,2}));
    stamp("ray-reconnect-expired",stale);
    for(uint32_t i=0;i<count;i++) if(probability[i]!=0.f || visibility[i].status!=3)
        throw std::runtime_error("Reused an expired path anchor");
    std::cout<<"connections "<<proposed<<" incomplete "<<incomplete<<" stale 0"<<std::endl;
    constexpr uint32_t probes=4096;
    auto rays=mem(size_t(probes)*48),fast=mem(size_t(probes)*96),slow=mem(size_t(probes)*96);
    auto audit=[queue commandBuffer];
    dispatch(audit,pipe(@"far_scatter"),@[camera,h0,shadow,bounce,val(0x636bb921u)],count);
    dispatch(audit,pipe(@"far_audit_rays"),@[camera,shadow,bounce,chunks,cols,val(uint32_t(chunks.length/8)),grid,rays],probes);
    stamp("ray-audit-setup",audit);
    audit=[queue commandBuffer];
    tracer.encode(audit,rays,fast);
    stamp("ray-audit-tree",audit);
    auto scan=[queue commandBuffer];
    tracer.encode(scan,rays,slow,true);
    stamp("ray-audit-linear",scan);
    rayStats(out,"tree",fast,domain,tiles,farFlag);
    rayStats(out,"linear",slow,domain,tiles,farFlag);
    out.close();
    if(!out) throw std::runtime_error("Ray report write failed");
    write(@"direct.bin",direct);
    write(@"indirect.bin",lit);
    write(@"audit-rays.bin",rays);
    write(@"audit-tree.bin",fast);
    write(@"audit-linear.bin",slow);
    auto tree=static_cast<const FarHitData *>(fast.contents),linear=static_cast<const FarHitData *>(slow.contents);
    uint32_t wrong=0;
    for(size_t i=0;i<probes;i++) {
        if(tree[i].status!=linear[i].status || tree[i].point[3]!=linear[i].point[3]) wrong++;
        else if(tree[i].status==1 && std::memcmp(&tree[i],&linear[i],offsetof(FarHitData,nodes))) wrong++;
    }
    std::cout<<"ray audit "<<wrong<<" differences / "<<probes<<std::endl;
    if(wrong) throw std::runtime_error("Far tree does not match the linear control");
}
