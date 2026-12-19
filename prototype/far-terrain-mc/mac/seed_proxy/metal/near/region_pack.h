#pragma once

// These are the only inputs needed after the last mesh emission. Drop the
// column field, occupancy, simulation workspaces and light grid before
// reserving the full draw stream.
struct MeshStream {
    id<MTLBuffer> chunks, projection, quads, offsets, models, atlas, pages, meshTiles;
    uint32_t meshColumns,faces;
};

// sectionCount includes the live fluid sections. All active counts, initial
// offsets and the final vertex order are produced on the device. Only the
// two tail counts are read by the host to allocate the draw table exactly.
struct PackedRegion {
    id<MTLBuffer> ranges, vertices;
};

template<class Pipe,class Mem,class Val,class Data,class Scan,class Stamp>
PackedRegion packRegion(id<MTLCommandQueue> queue,NSString *root,const MeshStream &mesh,Pipe &pipe,Mem &mem,Val &val,Data &data,Scan &scan,Stamp &stamp) {
    const auto &[chunks,projection,quads,offsets,models,atlas,pages,meshTiles,meshColumns,faces]=mesh;
    uint32_t n=chunks.length/8;
    auto ranks=data(root,@"draw-ranks.bin");
    if(ranks.length%4 || ranks.length/4<n*24 || ranks.length/4>UINT32_MAX/3) throw std::runtime_error("Invalid camera ranks");
    uint32_t sectionCount=ranks.length/4;
    uint32_t liveCount=sectionCount-24*n;
    auto liveRanges=liveCount?data(root,@"live.tbl"):mem(24);
    auto liveVertices=liveCount?data(root,@"live.vbo"):mem(112);
    if(liveCount && (liveRanges.length!=liveCount*24ull || liveVertices.length%112)) throw std::runtime_error("Invalid live fluid range");
    size_t total=size_t(faces)+(liveCount?liveVertices.length/112:0);
    if(total>UINT32_MAX/4 || n>UINT32_MAX/(24*3*16)) throw std::runtime_error("Terrain stream exceeds the 32-bit vertex domain");
    auto size=val(std::array<uint32_t,2>{24*n,sectionCount});
    uint32_t buckets=sectionCount*3;
    auto rows=mem(size_t(meshColumns/256)*24*3*16*4);
    auto bases=mem(size_t(buckets+1)*8);
    auto init=[queue commandBuffer];
    auto clear=[init blitCommandEncoder];
    [clear fillBuffer:rows range:NSMakeRange(0,rows.length) value:0];
    [clear endEncoding];
    dispatch(init,pipe(@"draw_rows"),@[quads,offsets,rows],meshColumns);
    dispatch(init,pipe(@"draw_counts"),@[rows,ranks,liveRanges,bases,size,pages],buckets);
    scan(scan,init,bases,buckets);
    stamp("draw-counts",init);
    auto tail=static_cast<const uint32_t *>(bases.contents)+2*buckets;
    if(tail[0]!=total || !tail[1] || tail[1]>buckets) throw std::runtime_error("Terrain face count changed during packing");
    auto ranges=mem(size_t(tail[1])*24),vertices=mem(total*112),order=mem(total*16);
    auto merge=pipe(@"draw_order");
    if(merge.threadExecutionWidth!=32) throw std::runtime_error("Draw ordering requires 32-lane Metal SIMD groups");
    auto build=[queue commandBuffer];
    dispatch(build,pipe(@"draw_ranges"),@[chunks,ranks,liveRanges,bases,ranges,order,size],buckets);
    dispatch(build,merge,@[quads,offsets,ranks,rows,bases,order,projection,val(sectionCount),chunks,models,atlas,meshTiles],meshColumns*2);
    dispatch(build,pipe(@"draw_vertices"),@[quads,liveVertices,order,vertices,chunks,models,atlas],total);
    stamp("draw-stream",build);
    return {ranges,vertices};
}
