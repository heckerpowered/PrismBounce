// The input is column-major (one contiguous run per column). The native
// terrain stream is layer, camera order, section-local Z, Y, X, model face.
// Only the water layer reverses camera order and sorts individual quads.
struct RegionDraw { int x,y,z; uint layer,count,first; };
struct QuadOrder { uint source,first,end; float distance; };
static_assert(sizeof(RegionDraw)==24 && sizeof(RegionVertex)==28,"Native draw layout");

inline uint draw_bucket(uint rank,uint layer,uint sections) {
    return layer==2 ? 3*sections-1-rank : layer*sections+rank;
}
inline uint row_key(uint section,uint layer,uint z) { return (section*3+layer)*16+z; }

kernel void draw_rows(device const MeshFace *quads,device const uint2 *offsets,device atomic_uint *rows,uint j [[thread_position_in_grid]]) {
    uint z=(j>>4)&15;
    uint previous=0xffffffffu,n=0;
    for(uint i=offsets[j].x;i<offsets[j+1].x;i++) {
        device const MeshFace &q=quads[i];
        uint section=(j>>8)*24+uint(q.y+64)/16;
        uint key=row_key(section,uint(q.layer),z);
        if(key!=previous && n) {
            atomic_fetch_add_explicit(rows+previous,n,memory_order_relaxed);
            n=0;
        }
        previous=key;
        n++;
    }
    if(n) atomic_fetch_add_explicit(rows+previous,n,memory_order_relaxed);
}

// The ranks cover the complete camera domain, including empty sections and
// live water. Scanning (quad count, nonempty) gives both offsets in one pass.
kernel void draw_counts(device uint *rows,device const uint *ranks,device const RegionDraw *live,device uint2 *counts,constant uint2 &size,device const uint2 *pages,uint i [[thread_position_in_grid]]) {
    uint section=i/3,layer=i%3;
    uint total=0;
    if(section<size.x) {
        // Ranks retain their original indices, even for empty sections.
        // Row storage exists only for mesh tiles in the compact stream.
        uint tile=section/24,page=pages[tile].y;
        uint first=row_key(page*24+section%24,layer,0);
        if(page!=pages[tile+1].y) for(uint z=0;z<16;z++) {
            device uint &row=rows[first+z];
            uint n=row;
            row=total;
            total+=n;
        }
    } else if(layer==2) total=live[section-size.x].count;
    counts[draw_bucket(ranks[section],layer,size.y)]=uint2(total,uint(total!=0));
}

kernel void draw_ranges(device const int2 *chunks,device const uint *ranks,device const RegionDraw *live,device const uint2 *bases,device RegionDraw *draws,device QuadOrder *order,constant uint2 &size,uint i [[thread_position_in_grid]]) {
    uint section=i/3,layer=i%3;
    uint b=draw_bucket(ranks[section],layer,size.y);
    uint2 start=bases[b];
    uint count=bases[b+1].x-start.x;
    if(!count) return;
    if(section<size.x) {
        int2 origin=chunks[section/24]*16;
        draws[start.y]={origin.x,int(section%24)*16-64,origin.y,layer,count,start.x};
    } else {
        RegionDraw part=live[section-size.x];
        draws[start.y]={part.x,part.y,part.z,3u,count,start.x};
        for(uint k=0;k<count;k++) order[start.x+k]={0x80000000u|(part.first+k),0,0,0};
    }
}

inline int draw_y(device const MeshFace &q) { return int(q.y)+64; }

// One SIMD group merges the 16 X columns of a Z row. Advance only the
// columns at the lowest pending Y. This avoids sorting all faces, preserves
// native ties and does not allocate a dense per-block mesh.
kernel void draw_order(device const MeshFace *quads,device const uint2 *offsets,device const uint *ranks,device const uint *rows,device const uint2 *bases,device QuadOrder *order,constant ProjectionView &view,constant uint &sections,device const int2 *chunks,device const LocalBlockQuad *models,device const float4 *atlas,device const uint *meshTiles,uint id [[thread_position_in_grid]],uint lane [[thread_index_in_simdgroup]]) {
    uint row=id/32;
    uint j=row*16+(lane&15);
    uint first=offsets[j].x,end=lane<16?offsets[j+1].x:first;
    uint last=~0u;
    uint3 used=0;
    for(;;) {
        int y=first==end?1024:draw_y(quads[first]);
        int next=simd_min(y);
        if(next==1024) break;
        uint section=(row>>4)*24+uint(next>>4);
        if(section!=last) { last=section;used=0; }
        uint3 n=0;
        uint k=first;
        if(y==next) {
            while(k<end && draw_y(quads[k])==next) {
                n[quads[k].layer]++;
                k++;
            }
        }
        uint3 preceding=used+simd_prefix_exclusive_sum(n);
        used+=simd_sum(n);
        for(;first<k;first++) {
            device const MeshFace &q=quads[first];
            uint layer=uint(q.layer);
            uint tile=meshTiles[row>>4];
            uint bucket=draw_bucket(ranks[tile*24+uint(next>>4)],layer,sections);
            uint start=bases[bucket].x;
            uint pos=start+rows[row_key(section,layer,row&15)]+preceding[layer]++;
            QuadOrder item={first,0,0,0};
            if(layer==2) {
                RegionQuad surface=expand_face(q,chunks,models,atlas);
                float3 a=float3(surface.corners[0].x,surface.corners[0].y,surface.corners[0].z);
                float3 b=float3(surface.corners[2].x,surface.corners[2].y,surface.corners[2].z);
                float3 eye=(view.eyeFloor.xyz-float3(surface.x,surface.y,surface.z))-view.negativeFraction.xyz;
                float3 delta=eye-(a+b)*.5f;
                item={first,start,bases[bucket+1].x,delta.x*delta.x+delta.y*delta.y+delta.z*delta.z};
            }
            order[pos]=item;
        }
    }
}

kernel void draw_vertices(device const MeshFace *quads,device const RegionVertex *live,device const QuadOrder *order,device RegionVertex *vertices,device const int2 *chunks,device const LocalBlockQuad *models,device const float4 *atlas,uint i [[thread_position_in_grid]]) {
    QuadOrder item=order[i];
    uint out=i;
    if(item.end) {
        // Stable descending squared distance, only among the fluid quads
        // in this section. Nearby live fluid draws are already ordered.
        out=item.first;
        for(uint j=item.first;j<item.end;j++) {
            float d=order[j].distance;
            out+=uint(d>item.distance || (d==item.distance && j<i));
        }
    }
    if(item.source&0x80000000u) {
        device const RegionVertex *in=live+4*(item.source&0x7fffffffu);
        for(int k=0;k<4;k++) vertices[4*out+k]=in[k];
        return;
    }
    RegionQuad q=expand_face(quads[item.source],chunks,models,atlas);
    for(int k=0;k<4;k++) vertices[4*out+k]=q.corners[k];
}
