struct RegionVertex { float x,y,z; uint color; float u,v; uint light; };
struct RegionQuad { int x,y,z,layer; RegionVertex corners[4]; };

// Native sections visit X fastest, then Y, then Z. Pack the traversal key
// below the layer so a stable sort also preserves each model's face order.
inline int section_order(int3 pos,int layer) {
    return (layer<<12)|((pos.z&15)<<8)|((pos.y&15)<<4)|(pos.x&15);
}
static_assert(sizeof(RegionQuad)==128 && sizeof(RegionColumn)==ColumnBytes, "Region buffer layout");

inline uint3 region_rgb(uint rgb) { return uint3(rgb>>16,(rgb>>8)&255,rgb&255); }
// Resource colors are 24-bit. Swamp grass selects between two
// colors using the climate at the individual block position.
constant uint sample_climate=0xffffffffu;
inline uint tint_color(device const BiomeRule &rule,uint state) {
    if(state==Water) return rule.water;
    if(state==Litter || (state>=LitterModels && state<CoralBlockModels)) return rule.dry;
    if((model_flags[state]&(1u<<14)) || (state<=GlowLichen && vine_state(uchar(state)))) return rule.foliage;
    return (rule.environment&64u)?sample_climate:rule.grass;
}
inline uint3 biome_tint(thread const Region &r,device const BiomeRule *rules,int3 pos,uint state) {
    if(state==CherryLeaves || state==PaleLeaves || (state>=Bamboo && state<=BambooLarge)) return uint3(255);
    if(state==SpruceLeaves) return region_rgb(0x619961);
    if(state==LilyPad) return region_rgb(0x208030);
    if(state==BirchLeaves) return region_rgb(0x80a755);
    if(state==FernUpper || state==TallUpper) pos.y--;
    // The 5x5 blend spans exactly two adjacent quart cells on
    // either horizontal axis, hence at most 3x2x3 distinct corners.
    int3 low=int3((pos.x>>2)-1,(pos.y-2)>>2,(pos.z>>2)-1);
    uint color=tint_color(rules[r.biomeAtQuart(low)],state);
    bool same=true;
    for(int k=1;k<18;k++) {
        int3 q=low+int3(k/6,(k/3)&1,k%3);
        same&=color==tint_color(rules[r.biomeAtQuart(q)],state);
    }
    if(same && color!=sample_climate) return region_rgb(color);
    uint3 sum=0;
    for(int x=-2;x<=2;x++) for(int z=-2;z<=2;z++) {
        uint rgb=tint_color(rules[r.biome(pos.xz+int2(x,z),pos.y)],state);
        if(rgb==sample_climate) {
            float2 at=float2(pos.x+x,pos.z+z)*.0225f;
            rgb=climate_simplex(r.climate+256,at)<-.1f?0x4c763cu:0x6a7039u;
        }
        sum+=region_rgb(rgb);
    }
    return sum/25u;
}
inline int model_variant(int3 pos) {
    ulong seed=ulong(location_hash(pos.x,pos.y,pos.z))^25214903917ul;
    return legacy_step(seed)>>29;
}
inline float3 plant_shift(int3 pos,uchar s) {
    if(!(s==Pointed || s==WetPointed || bamboo_state(s) || s==ShortDryGrass || s==TallDryGrass || s==ClosedEyeblossom || s==BlueOrchid || (s>=Propagule && s<WetMangroveLeaves) || s==ShortGrass || s==Fern || s==TallGrass || s==LargeFern || s==Sunflower || s==SunflowerUpper || s==Seagrass || s==TallSeagrass || s==SeaUpper || (s>=Dandelion && s<=FernUpper) || (s>=Lilac && s<=WhiteTulip))) return 0;
    ulong seed=ulong(location_hash(pos.x,0,pos.z));
    float3 offset=float3(uint(seed&15),uint((seed>>4)&15),uint((seed>>8)&15))/15.f;
    offset.xz=(offset.xz-.5f)*.5f;
    if(s==Pointed || s==WetPointed) offset.xz=clamp(offset.xz,-.125f,.125f);
    offset.y=s==ShortGrass || s==Fern || s==ShortDryGrass || s==TallDryGrass?(offset.y-1.f)*.2f:0;
    return offset;
}
struct LightSample { float shade; int2 level; };
// Smooth blending replaces an entirely dark sample with both channels of
// the center, but a sample lit only by blocks inherits just the missing sky.
inline int2 smooth_neighbor(int2 neighbor,int2 center) {
    if(all(neighbor==0)) return center;
    if(!neighbor.x) neighbor.x=center.x;
    return neighbor;
}
struct RegionLighting {
    Region r;
    device const StateInfo *info;
    LightGrid field;
    LightSample sample(int3 pos) const {
        int j=r.index(pos.xz);
        return {info[r.neighborModel(j,pos.y)].shade,field.levels(j,pos.y)};
    }
    bool permeable(int3 pos) const { return info[r.neighborModel(r.index(pos.xz),pos.y)].permeable; }
    float3 corner(LightSample center,LightSample u,LightSample v,LightSample diagonal) const {
        float shade=(v.shade+u.shade+diagonal.shade+center.shade)*.25f;
        if(any(center.level>2)) {
            u.level=smooth_neighbor(u.level,center.level);
            v.level=smooth_neighbor(v.level,center.level);
            diagonal.level=smooth_neighbor(diagonal.level,center.level);
        }
        return float3(shade,float2(4*(center.level+u.level+v.level+diagonal.level)));
    }
    // Each model face has a fixed first corner and orientation in the
    // stock AO table. Crossed plants have interior planes even when all
    // their tangential coordinates extend to the sides of the block.
    float4x3 lighting(int3 p,uint state,device const LocalBlockQuad &q) const {
        int face=q.face;
        int3 normal=side_offset[face];
        bool inset=(q.state&(1<<19))!=0;
        int3 base=inset?p:p+normal;
        LightSample center=sample(base);
        if(!(info[state].renderFlags&1)) {
            float3 level=float3(1,float2(16*center.level));
            return float4x3(level,level,level,level);
        }
        // Inset models use in-block AO, but may take light across the face.
        if(inset) {
            int3 next=base+normal;
            if(!(info[r.neighborModel(r.index(next.xz),next.y)].renderFlags&2)) center.level=sample(next).level;
        }
        const int rotation[6]={0,2,3,0,3,1};
        const int axisA[6]={4,5,1,4,1,0};
        const int axisB[6]={3,3,4,1,3,3};
        int3 a=side_offset[axisA[face]],b=side_offset[axisB[face]];
        // One 3x3 light stencil per face. BlockModelLighter substitutes
        // the first tangential sample (+A for every orientation), including
        // for the two opposite corners where both outward cells occlude.
        LightSample ap=sample(base+a),am=sample(base-a),bp=sample(base+b),bm=sample(base-b);
        bool openAp=permeable(base+normal+a),openAm=permeable(base+normal-a);
        bool openBp=permeable(base+normal+b),openBm=permeable(base+normal-b);
        float4x3 values;
        values[0]=corner(center,ap,bp,openAp||openBp?sample(base+a+b):ap);
        values[1]=corner(center,ap,bm,openAp||openBm?sample(base+a-b):ap);
        values[2]=corner(center,am,bm,openAm||openBm?sample(base-a-b):ap);
        values[3]=corner(center,am,bp,openAm||openBp?sample(base-a+b):ap);
        float4x3 out;
        if(!(q.state&(1<<20))) {
            for(int k=0;k<4;k++) out[(k+rotation[face])&3]=values[k];
            return out;
        }
        // Interpolate with the extrema of the whole face. An oblique or
        // rotated quad need not put a vertex at its bounding corner.
        float2 lo=32.f,hi=-32.f;
        for(int i=0;i<4;i++) {
            float3 point=float3(as_type<float>(q.attributes[i][0]),as_type<float>(q.attributes[i][1]),as_type<float>(q.attributes[i][2]));
            float2 uv=float2(dot(point,float3(abs(a))),dot(point,float3(abs(b))));
            lo=min(lo,uv);
            hi=max(hi,uv);
        }
        bool negA=any(a<0),negB=any(b<0);
        for(int k=0;k<4;k++) {
            bool hiA=k==0 || k==1,hiB=k==0 || k==3;
            float u=hiA!=negA?hi.x:lo.x,v=hiB!=negB?hi.y:lo.y;
            float2 x=negA?float2(1.f-u,u):float2(u,1.f-u);
            float2 z=negB?float2(1.f-v,v):float2(v,1.f-v);
            float3 sum=values[0]*(x.x*z.x);
            sum+=values[1]*(x.x*z.y);
            sum+=values[2]*(x.y*z.y);
            sum+=values[3]*(x.y*z.x);
            sum.x=clamp(sum.x,0.f,1.f);
            out[(k+rotation[face])&3]=sum;
        }
        return out;
    }
};
// Still water uses the fluid renderer's weighted corner height and its own
// atlas rectangle. A solid neighbor contributes no weight. Air pulls the
// height toward zero. The upper face sits 0.001 block below the fluid height.
inline bool water_model(device const StateInfo *info,uint state) {
    return (uint(info[state].renderFlags)&0x80000000u)!=0;
}
__attribute__((noinline)) float water_height(thread const Region &r,device const StateInfo *info,int3 p) {
    int j=r.index(p.xz);
    uint s=r.neighborModel(j,p.y);
    if(water_model(info,s)) return water_model(info,r.neighborModel(j,p.y+1))?1.f:8.f/9.f;
    return (info[s].renderFlags&4)?-1.f:0.f;
}
// Four bits encode an exact corner recipe. Water above wins (15).
// Otherwise count the extra still sources and the zero-height neighbors.
// Solids are omitted. This is enough to repeat all floating point adds
// in order, even for a rejected face whose vertices have not been built.
inline uint water_corner(thread const Region &r,device const StateInfo *info,int3 pos,int2 dir) {
    float a=water_height(r,info,pos+int3(dir.x,0,0));
    float b=water_height(r,info,pos+int3(0,0,dir.y));
    float diag=a>0 || b>0 ? water_height(r,info,pos+int3(dir.x,0,dir.y)) : -1.f;
    if(max(diag,max(a,b))>=1.f) return 15;
    uint extra=uint(a>0)+uint(b>0)+uint(diag>0);
    uint air=uint(a==0)+uint(b==0)+uint(diag==0);
    return (extra<<2)|air;
}
inline float corner_height(uint code) {
    if(code==15) return 1.f;
    float value=8.f/9.f*10.f;
    float total=value;
    for(uint k=0;k<(code>>2);k++) total+=value;
    return total/float((1u+(code>>2))*10+(code&3u));
}
// One source cell in NW, SW, SE, NE order. Rasterization and world-space
// intersection use these same corners, face offsets and atlas coordinates.
struct WaterSurface {
    float heights[4];
    uint visible,overlay,corners;
    bool reverseTop;
    bool open(int face) const { return (visible>>face)&1u; }
    bool backed(int face) const { return face==1?reverseTop:face>=2 && !(overlay&(1u<<face)); }

    // The stock fluid renderer only emits a reverse top when the space
    // above this 3x3 footprint contains an opening to another medium.
    bool exposedAbove(thread const Region &r,device const StateInfo *info,int3 pos,uint above) const {
        if(!(info[above].renderFlags&2)) return true;
        for(int z=-1;z<=1;z++) for(int x=-1;x<=1;x++) {
            if(!x && !z) continue;
            int j=r.index(pos.xz+int2(x,z));
            uint model=r.neighborModel(j,pos.y+1);
            if(!water_model(info,model) && !(info[model].renderFlags&2)) return true;
        }
        return false;
    }
    int start(int face) const { return face==2?0:face==3?2:face==4?1:3; }
    void restoreHeights() {
        for(int i=0;i<4;i++) heights[i]=corner_height((corners>>(4*i))&15u)-(open(1)?.001f:0.f);
    }
    bool build(thread const Region &r,device const StateInfo *info,int3 pos,thread const uint *adj) {
        visible=overlay=0;
        for(int f=0;f<6;f++) {
            if(water_model(info,adj[f])) continue;
            int flags=info[adj[f]].renderFlags;
            if(f!=1 && (flags&(16<<f))) continue;
            visible|=1u<<f;
            if(f>=2 && (flags&8)) overlay|=1u<<f;
        }
        if(!visible) return false;
        corners=0;
        for(int i=0;i<4;i++) {
            int2 offset=int2(i>=2,i==1 || i==2);
            uint code=water_model(info,adj[1])?15u:water_corner(r,info,pos,offset*2-1);
            corners|=code<<(4*i);
        }
        if(open(1) && (info[adj[1]].renderFlags&32) && corners==65535u) visible&=~2u;
        reverseTop=open(1) && exposedAbove(r,info,pos,adj[1]);
        restoreHeights();
        for(int f=2;f<6;f++) {
            int h=(info[adj[f]].renderFlags>>(10+5*(f-2)))&31;
            int i=start(f);
            if(max(heights[i],heights[(i+3)&3])<=float(h)/16.f) visible&=~(1u<<f);
        }
        return visible!=0;
    }
    float3 point(int f,int k) const {
        int i=f==1?k:f==0?((4-k)&3):(start(f)-int(k==1 || k==2)+4)&3;
        float h=f==0 || (f>=2 && k>=2) ? (open(0)?.001f:0.f) : heights[i];
        float3 p=float3(int(i>=2),h,int(i==1 || i==2));
        return f<2?p:p-float3(side_offset[f])*.001f;
    }
    void face(int f,device const float4 *sprites,thread float3 *points,thread float2 *uv) const {
        float4 bounds=sprites[f<2?0:(overlay&(1u<<f))?2:1];
        for(int k=0;k<4;k++) {
            float3 p=point(f,k);
            points[k]=p;
            if(f<2) uv[k]=float2(p.x?bounds.z:bounds.x,p.z?bounds.w:bounds.y);
            else {
                float2 t=float2(k==1 || k==2,k<2?1.f-p.y:1.f)*.5f;
                uv[k]=bounds.xy+(bounds.zw-bounds.xy)*t;
            }
        }
    }
};
// Keep only data that cannot be recovered from the model and column.
// Both RGBA and the two 16-bit light channels are already the exact bits
// the native draw stream will consume. No position or UV is quantized.
struct BlockAttributes { uint colors[4], lights[4]; };
struct FluidAttributes { float heights[4]; uint color, light; };
struct MeshFace {
    uint column;
    short y;
    uchar layer,state;
    uint model;
    union {
        BlockAttributes block;
        FluidAttributes fluid;
    };
};
static_assert(sizeof(MeshFace)==44,"mesh working set");
constant uint fluid_model=0x80000000u;

inline int3 mesh_position(device const int2 *chunks,uint column,short y) {
    int j=int(column);
    int2 xz=chunks[j>>8]*16+int2(j&15,(j>>4)&15);
    return int3(xz.x,y,xz.y);
}
inline float3 model_vertex(device const LocalBlockQuad &q,int k) {
    return float3(as_type<float>(q.attributes[k][0]),as_type<float>(q.attributes[k][1]),as_type<float>(q.attributes[k][2]));
}

kernel void expand_rejected(device const RejectedFace *faces,device const int2 *chunks,device const LocalBlockQuad *models,constant uint2 &range,device RejectedVertex *vertices,device atomic_uint *counts,device uint *order,uint lane [[thread_index_in_simdgroup]],uint i [[thread_position_in_grid]]) {
    device const RejectedFace &record=faces[range.x+i];
    // All fragments are tested with depth writes off. Their order is
    // immaterial, but the two halves must use the original diagonal.
    uint mask=record.phases();
    for(uint bits=simd_or(mask);bits;bits&=bits-1) {
        uint phase=ctz(bits);
        uint present=(mask>>phase)&1u;
        uint first=simd_prefix_exclusive_sum(present);
        uint size=simd_sum(present);
        uint start=0;
        if(!lane) start=atomic_fetch_add_explicit(counts+phase,size,memory_order_relaxed);
        first+=simd_broadcast_first(start);
        if(present) {
            device uint *out=order+6*(phase*range.y+first);
            out[0]=out[5]=4*i;
            out[1]=4*i+1;
            out[2]=out[3]=4*i+2;
            out[4]=4*i+3;
        }
    }
    int3 pos=mesh_position(chunks,record.column(),record.y());
    int3 origin=(pos>>4)*16;
    if(record.model&fluid_model) {
        WaterSurface surface;
        surface.visible=(record.model>>4)&3u;
        surface.corners=(record.model>>8)&65535u;
        surface.restoreHeights();
        for(int k=0;k<4;k++) {
            int v=(record.model&8u)?(4-k)&3:k;
            float3 p=float3(pos-origin)+surface.point(int(record.model&7u),v);
            vertices[4*i+k]={packed_float3(p),packed_int3(origin)};
        }
        return;
    }
    float3 base=float3(pos-origin)+plant_shift(pos,record.state());
    for(int k=0;k<4;k++) vertices[4*i+k]={packed_float3(base+model_vertex(models[record.model],k)),packed_int3(origin)};
}

inline RegionQuad expand_face(device const MeshFace &record,device const int2 *chunks,device const LocalBlockQuad *models,device const float4 *atlas) {
    int3 pos=mesh_position(chunks,record.column,record.y);
    int3 origin=(pos>>4)*16;
    RegionQuad out;
    out.x=origin.x;out.y=origin.y;out.z=origin.z;out.layer=section_order(pos,record.layer);
    if(record.model&fluid_model) {
        int face=int(record.model&7u);
        WaterSurface surface;
        surface.visible=(record.model>>4)&1u;
        surface.overlay=(record.model>>5)&63u;
        for(int k=0;k<4;k++) surface.heights[k]=record.fluid.heights[k];
        float3 points[4];
        float2 uv[4];
        surface.face(face,atlas,points,uv);
        for(int k=0;k<4;k++) {
            int v=(record.model&8u)?(4-k)&3:k;
            float3 p=float3(pos-origin)+points[v];
            out.corners[k]={p.x,p.y,p.z,record.fluid.color,uv[v].x,uv[v].y,record.fluid.light};
        }
    } else {
        device const LocalBlockQuad &q=models[record.model];
        float3 base=float3(pos-origin)+plant_shift(pos,record.state);
        for(int k=0;k<4;k++) {
            float3 p=base+model_vertex(q,k);
            out.corners[k]={p.x,p.y,p.z,record.block.colors[k],as_type<float>(q.attributes[k][3]),as_type<float>(q.attributes[k][4]),record.block.lights[k]};
        }
    }
    return out;
}

// Only the standalone unbatched path and diagnostic exports need the
// original column-major 128-byte records.
kernel void expand_columns(device const MeshFace *faces,device const int2 *chunks,device const LocalBlockQuad *models,device const float4 *atlas,device RegionQuad *out,uint i [[thread_position_in_grid]]) {
    out[i]=expand_face(faces[i],chunks,models,atlas);
}
inline uint2 water_faces(thread const Region &r,device const StateInfo *info,thread const uint *adj,device const BiomeRule *rules,thread const LightGrid &field,int j,int3 pos,device MeshFace *out,device RejectedFace *rejected,bool emit,constant ProjectionView &view,device const float *foreground,bool subpixel,float2 grid) {
    WaterSurface surface;
    if(!surface.build(r,info,pos,adj)) return uint2(0);
    uint2 count=0;
    int3 origin=(pos>>4)*16;
    bool tinted=false;
    uint3 tint=0;
    // Keep the native diagonal and face order for non-planar tops.
    int order[6]={1,0,2,5,3,4};
    for(int i=0;i<6;i++) {
        int f=order[i];
        if(!surface.open(f)) continue;
        int copies=surface.backed(f)?2:1;
        SampleBounds box={float2(INFINITY),float2(-INFINITY),0,true};
        float2 p[4];
        float e=0;
        if(subpixel) for(int k=0;k<4;k++) {
            float3 local=float3(pos-origin)+surface.point(f,k);
            float3 projected=box.include(view,origin,local,grid.x);
            p[k]=projected.xy;
            e=max(e,projected.z);
        }
        for(int back=0;back<copies;back++) {
            uint model=fluid_model|uint(f)|(uint(back)<<3);
            if(subpixel) {
                if(back) { float2 t=p[1];p[1]=p[3];p[3]=t; }
                uint phases=0;
                auto visible=projected_face(view,foreground,box,p,e,grid,true,phases);
                if(visible==OutsideFace) continue;
                if(visible==CheckCoverage) {
                    if(emit) rejected[count.y]=rejected_face(j,pos.y,Water,model|((surface.visible&3u)<<4)|(surface.corners<<8),phases);
                    count.y++;
                    continue;
                }
            }
            if(emit) {
                if(!tinted) { tint=biome_tint(r,rules,pos,Water);tinted=true; }
                float shade=f==0?.5f:f==1?1.f:f>=4?.6f:.8f;
                uint3 rgb=uint3(float3(tint)*shade);
                int y=pos.y-int(f==0);
                int2 levels=max(field.levels(j,y),field.levels(j,y+1));
                device MeshFace &q=out[count.x];
                q.column=uint(j);q.y=short(pos.y);q.layer=2;q.state=Water;
                q.model=model|((surface.visible&1u)<<4)|(surface.overlay<<5);
                for(int k=0;k<4;k++) q.fluid.heights[k]=surface.heights[k];
                q.fluid.color=rgb.x|(rgb.y<<8)|(rgb.z<<16)|0xff000000u;
                q.fluid.light=(uint(levels.x)<<20)|(uint(levels.y)<<4);
            }
            count.x++;
        }
    }
    return count;
}
kernel void region_mesh(device const int2 *chunks, constant int4 &domain, device const int *tiles, device RegionColumn *cols, device const uchar *quarts, constant ulong &zoom, device const BiomeRule *rules, device const StateInfo *info, device uchar2 *lightValues, device const uchar *farFlag, constant ProjectionView &view, device const float *foreground, device const LocalBlockQuad *models, device const uchar *sides, device const uint *ranges, device uint2 *offsets, device MeshFace *output, device RejectedFace *rejected, constant uint &emit, constant float2 &grid, device const LightIndex *lightIndex, device const Occupancy *occupancy, device atomic_uint *sites, device atomic_uint *overflow, constant uint &capacity, device const uint *skySections, device const uint *active, device const uint *stamps, device const uchar *perm, device const uint2 *pages, device const uint *meshTiles, uint slot [[thread_position_in_grid]]) {
    uint j=world_column(meshTiles,slot);
    if(!emit) offsets[slot]=0;
    if(!farFlag[j/256]) return;
    uint levels=0xffffffu;
    uint3 cells=~0u;
    bool subpixel=false;
    if(view.layout.w&4u) {
        uint group=(j>>8)*16+((j>>4)&12)+((j>>2)&3);
        uint4 mask=reinterpret_cast<device const uint4 *>(active)[group];
        // Preserve whole solid sections while a block can span a pixel.
        // Implicit texture gradients on adjacent faces are sensitive to
        // primitive grouping. At smaller scales use the 4x4x4 test.
        subpixel=subpixel_blocks(view,chunks[j/256]);
        uint sections=simd_or(active[4*((group&~15u)+(j&15u))]);
        levels=subpixel?mask.x:sections;
        cells=mask.yzw;
    } else if(view.layout.w) levels=active[j/256];
    // The SIMD union above needs every lane, including columns that
    // contribute only to another lane's section mask.
    if(!levels || (emit && all(offsets[slot]==offsets[slot+1]))) return;
    Region r{domain,tiles,cols,quarts,zoom,{occupancy,{sites,overflow,capacity}},stamps,perm};
    LightGrid field{lightIndex,occupancy,lightValues,skySections,pages};
    int2 xz=chunks[j/256]*16+int2(j&15,(j>>4)&15);
    int neighbors[6];
    for(int f=0;f<6;f++) neighbors[f]=r.index(xz+side_offset[f].xz);
    device const RegionColumn &c=cols[j];
    uint n=0,dropped=0;
    for(int y=int(ctz(levels))*16-64;y<=c.y+c.high;y++) {
        if(!((levels>>((y+64)>>4))&1u)) { y|=15;continue; }
        uint cell=uint(y+64)>>2;
        bool detailed=(cells[cell>>5]&(1u<<(cell&31)))!=0;
        if(subpixel && !detailed) { y|=3;continue; }
        // A buried rock with all six adjacent cells occupied has no face.
        if(y<c.y-32 && column_mask(occupancy,j).solid(y) && column_mask(occupancy,j).solid(y-1) && column_mask(occupancy,j).solid(y+1)) {
            bool enclosed=true;
            for(int f=2;f<6;f++) if(neighbors[f]<0 || !column_mask(occupancy,neighbors[f]).solid(y)) enclosed=false;
            if(enclosed) continue;
        }
        uchar s=r.block(j,y);
        if(!s || (!detailed && (s==Water || leaf_state(s) || vine_state(s)))) continue;
        uint material=r.model(j,y,s);
        uint adj[6];
        bool buried=true;
        for(int f=0;f<6;f++) {
            adj[f]=r.neighborModel(neighbors[f],y+side_offset[f].y);
            if(info[adj[f]].permeable) buried=false;
        }
        if(buried && info[material].opacity==15) continue;
        int3 pos=int3(xz.x,y,xz.y),origin=(pos>>4)*16;
        if(detailed && water_model(info,material)) {
            uint2 water=water_faces(r,info,adj,rules,field,j,pos,emit?output+offsets[slot].x+n:output,emit?rejected+offsets[slot].y+dropped:rejected,emit,view,foreground,subpixel,grid);
            n+=water.x;dropped+=water.y;
            if(s==Water) continue;
        }
        int key=int(material)*4+model_variant(pos);
        float3 shift=plant_shift(pos,s);
        for(uint k=ranges[key];k<ranges[key+1];k++) {
            device const LocalBlockQuad &q=models[k];
            if((q.layer!=0 && !detailed) || !model_face_visible(material,q.cull,adj,sides,StateCount)) continue;
            float3 base=float3(pos-origin)+shift;
            uint phases=0;
            FaceVisibility visibility=(q.layer!=0 || subpixel)?face_visibility(view,foreground,origin,base,q,grid,phases):KeepFace;
            if(visibility==OutsideFace) continue;
            if(visibility==CheckCoverage) {
                if(emit) rejected[offsets[slot].y+dropped]=rejected_face(j,y,s,k,phases);
                dropped++;
                continue;
            }
            if(emit) {
                device MeshFace &out=output[offsets[slot].x+n];
                out.column=j;out.y=short(y);out.layer=uchar(q.layer);out.state=s;out.model=k;
            }
            n++;
        }
    }
    if(!emit) offsets[slot]=uint2(n,dropped);
}

// Work per emitted face here is independent of how many potential
// faces precede it in a column. Keep the original submission order.
kernel void shade_blocks(device const int2 *chunks,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,constant ulong &zoom,device const BiomeRule *rules,device const StateInfo *info,device uchar2 *lightValues,device const LocalBlockQuad *models,device MeshFace *output,device const LightIndex *lightIndex,device const Occupancy *occupancy,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device const uint *skySections,device const uint *stamps,device const uchar *perm,device const uint2 *pages,uint i [[thread_position_in_grid]]) {
    device MeshFace &out=output[i];
    if(out.model&fluid_model) return;
    Region r{domain,tiles,cols,quarts,zoom,{occupancy,{sites,overflow,capacity}},stamps,perm};
    LightGrid field{lightIndex,occupancy,lightValues,skySections,pages};
    RegionLighting lighter{r,info,field};
    device const LocalBlockQuad &q=models[out.model];
    // The low 16 bits are the RegionModels key, including two variant bits.
    uint material=uint(q.state&65535)>>2;
    int3 pos=mesh_position(chunks,out.column,out.y);
    uint3 tint=q.tint>=0?biome_tint(r,rules,pos,material):uint3(255);
    int direction=(q.state>>16)&7;
    float shade=direction==0?.5f:direction==1?1.f:direction>=4?.6f:.8f;
    float4x3 lightField=lighter.lighting(pos,material,q);
    for(int a=0;a<4;a++) {
        float3 light=lightField[a];
        uint brightness=uint(float(uint(light.x*255.f))*shade);
        uint3 rgb=tint*brightness/255u;
        uint color=rgb.x|(rgb.y<<8)|(rgb.z<<16)|0xff000000u;
        out.block.colors[a]=color;
        out.block.lights[a]=(uint(light.y)<<16)|uint(light.z);
    }
}
