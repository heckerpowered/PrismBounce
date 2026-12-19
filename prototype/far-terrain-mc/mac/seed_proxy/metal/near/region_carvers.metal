// Carver candidates are independent of density. Resolve aquifers where they intersect rock.
// A source tunnel writes to all affected columns once. Atomic OR gives the same
// union as constructing one bitset per target chunk.
inline int carve_index(float theta,int phase=0) {
    // Mth uses a binary64 table index and truncates toward zero.
    Wide index=Wide(theta)*Wide(10430.3779296875f,.00042078295337f)+Wide(phase);
    return (index.hi<0 ? -mth_floor(-index) : mth_floor(index))&65535;
}
inline float carve_sin(float theta,int phase=0) {
    int slot=carve_index(theta,phase);
    int reduced=slot&16383;
    if(slot&16384) reduced=16384-reduced;
    float angle=float(reduced)*.0000958738019107841f;
    float correction=fma(float(reduced),.0000958738019107841f,-angle)-float(reduced)*2.6679315224e-12f;
    float value=fma(cos(angle),correction,sin(angle));
    return slot&32768?-value:value;
}
// Vanilla stops a tunnel independently for each destination chunk as
// soon as that chunk fails a reachability test. Subsequent steps can
// approach the chunk again. Keep the intersection of all earlier disks,
// as an interval of surviving chunk centers on each of the 17 rows.
struct ReachableChunks {
    int2 first;
    int2 span;

    explicit ReachableChunks(int2 block):first((block>>4)-8),span(0,16) {}
    void constrain(int2 origin,float2 offset,int remaining,float thickness,int row) {
        float2 center=float2(origin-16*first-8)+offset;
        float radius=(thickness+2.f)+16.f;
        float dz=center.y-16.f*float(row);
        float width=float(remaining*remaining)+radius*radius-dz*dz;
        if(width<0) { span=int2(1,0); return; }
        float dx=sqrt(width);
        span.x=max(span.x,int(ceil((center.x-dx)*.0625f)));
        span.y=min(span.y,int(floor((center.x+dx)*.0625f)));
    }
    bool contains(int2 pos) const {
        int2 cell=(pos>>4)-first;
        int2 limits=simd_shuffle(span,ushort(clamp(cell.y,0,16)));
        return uint(cell.y)<17u && cell.x>=limits.x && cell.x<=limits.y;
    }
};
// Step products are binary32, but the tunnel accumulates the displacements
// in binary64. Retain the discarded low parts, even across a branch.
struct CarveCenter {
    float3 hi,lo;
    void advance(float3 step) {
        float3 sum=hi+step,part=sum-hi;
        float3 error=(hi-(sum-part))+(step-part)+lo;
        hi=sum+error;
        lo=error-(hi-sum);
    }
    bool inside(int3 relative,Wide radius,Wide height,float floorY,float width) const {
        Wide x=(Wide(float(relative.x)+.5f)-Wide(hi.x,lo.x))/radius;
        Wide y=(Wide(float(relative.y)-.5f)-Wide(hi.y,lo.y))/height;
        Wide z=(Wide(float(relative.z)+.5f)-Wide(hi.z,lo.z))/radius;
        if(width>0.f) return (x*x+z*z)*Wide(width)+(y*y)/Wide(6.f)<Wide(1.f);
        return Wide(floorY)<y && x*x+y*y+z*z<Wide(1.f);
    }
};
struct Carving {
    Region r;
    device atomic_uint *mask;
    device const float *sines;
    int lane;
    float sample(float angle,int phase=0) const { return sines[carve_index(angle,phase)]; }
    void cut(int3 origin,CarveCenter center,Wide rx,Wide ry,float floorY,thread float *width,thread const ReachableChunks &reach) {
        float3 pos=center.hi;
        float radius=rx.hi,height=ry.hi;
        int2 lo=origin.xz+int2(floor(pos.xz-radius)),hi=origin.xz+int2(floor(pos.xz+radius));
        int bottom=max(-62,origin.y+mth_floor(Wide(pos.y,center.lo.y)-ry));
        int top=min(312,origin.y+mth_floor(Wide(pos.y,center.lo.y)+ry)+1);
        // One SIMD group advances a tunnel. Each lane maintains one row
        // of its reachable chunks, then handles a separate XZ column.
        int stride=hi.x-lo.x+1,area=stride*(hi.y-lo.y+1);
        for(int m=0;m<area;m+=LakeLanes) {
            int x=lo.x+(m+lane)%stride,z=lo.y+(m+lane)/stride;
            bool valid=reach.contains(int2(x,z));
            if(!valid || m+lane>=area) continue;
            int j=r.index(int2(x,z));
            if(j<0) continue;
            float2 v=(float2(int2(x,z)-origin.xz)+.5f-pos.xz-center.lo.xz)/radius;
            float h=dot(v,v);
            if(h>1.000004f) continue;
            for(int word=(bottom+64)>>5;word<=(top+64)>>5;word++) {
                uint bits=0;
                int start=word*32-64;
                for(int y=max(start,bottom);y<=min(start+31,top);y++) {
                    float f=(float(y-origin.y)-.5f-pos.y-center.lo.y)/height;
                    float d=width ? h*width[y+63]+f*f/6.f : h+f*f;
                    bool inside=d<1.f && (width || f>floorY);
                    if(abs(d-1.f)<.000004f || (!width && abs(f-floorY)<.000004f))
                        inside=center.inside(int3(x,y,z)-origin,rx,ry,floorY,width?width[y+63]:0.f);
                    if(inside) bits|=1u<<(y&31);
                }
                if(bits) atomic_fetch_or_explicit(mask+j*12+word,bits,memory_order_relaxed);
            }
        }
    }
    void tunnel(ulong seed,int3 start,float yaw,float pitch,float thickness,int distance,float horizontal,float vertical,float floorY,thread float *width) {
        bool canyon=width!=nullptr;
        // Accumulate offsets relative to the integer start. Rounding each
        // step in world space can move the cave across a block center.
        int3 origin=start;
        CarveCenter splitPos={float3(0),float3(0)};
        float splitYaw=yaw,splitPitch=pitch;
        int first=0, paths=1;
        LegacyStream fork(0);
        ReachableChunks prefix(origin.xz);
        for(int path=0;path<paths;path++) {
            if(path) {
                seed=fork.nextLong();
                thickness=.5f+fork.unit()*.5f;
                yaw=splitYaw+(path==1?-1:1)*1.57079632679f;
                pitch=splitPitch/3.f;
            }
            ReachableChunks active=prefix;
            LegacyStream rng(seed);
            if(canyon) {
                // Width table draws precede the first orientation change.
                float value=1;
                for(int k=0;k<384;k++) {
                    if(!k || !rng.below(3)) { float a=rng.unit(); value=1+a*rng.unit(); }
                    width[k]=value*value;
                }
            }
            int split=canyon?-1:rng.below(distance/2)+distance/4;
            bool steep=!canyon && !rng.below(6);
            CarveCenter pos=splitPos;
            float dx=0,dy=0;
            for(int k=first;k<distance;k++) {
                Wide radius=Wide(1.5f)+Wide(sample(M_PI_F*k/distance)*thickness);
                Wide rx=radius*Wide(canyon?.75f+.25f*rng.unit():horizontal);
                Wide ry=canyon?radius*Wide(3.f)*Wide(.75f+.25f*rng.unit()):radius*Wide(vertical);
                float step=sample(pitch,16384);
                pos.advance(float3(sample(yaw,16384)*step,sample(pitch),sample(yaw)*step));
                pitch=pitch*(steep?.92f:.7f)+dx*(canyon?.05f:.1f);
                yaw+=dy*(canyon?.05f:.1f);
                dx=dx*(canyon?.8f:.9f)+rng.drift()*2;
                dy=dy*(canyon?.5f:.75f)+rng.drift()*4;
                if(k==split && thickness>1.f) {
                    splitYaw=yaw;splitPitch=pitch;splitPos=pos;prefix=active;fork=rng;first=k;paths=3;
                    break;
                }
                if(!rng.below(4)) continue;
                active.constrain(origin.xz,pos.hi.xz,distance-k,thickness,lane);
                cut(origin,pos,rx,ry,floorY,width,active);
            }
        }
    }
};
kernel void carve_sources(constant ulong &world,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device atomic_uint *cuts,device const float *sines,uint2 id [[threadgroup_position_in_grid]],uint lane [[thread_index_in_simdgroup]]) {
    int2 source=domain.xy+int2(id.x%(domain.z+16),id.x/(domain.z+16))-8;
    ulong seed=world+id.y;
    LegacyStream scales(seed);
    ulong mx=scales.nextLong(),mz=scales.nextLong();
    LegacyStream rng(seed^(ulong(long(source.x))*mx)^(ulong(long(source.y))*mz));
    if(rng.unit()>(id.y==0?.15f:id.y==1?.07f:.01f)) return;
    Carving out{{domain,tiles,cols,nullptr,0},cuts,sines,int(lane)};
    bool canyon=id.y==2;
    int systems=canyon?1:rng.below(1+rng.below(1+rng.below(15)));
    for(int i=0;i<systems;i++) {
        int x=source.x*16+rng.below(16);
        int y=canyon?10+rng.below(58):-56+rng.below(id.y?104:237);
        int z=source.y*16+rng.below(16);
        int3 start=int3(x,y,z);
        if(canyon) {
            float width[384];
            float yaw=rng.unit()*(2*M_PI_F), pitch=-.125f+.25f*rng.unit();
            float t=rng.unit()*4.f; t+=rng.unit()*2.f;
            int length=int(112*(.75f+.25f*rng.unit()));
            out.tunnel(rng.nextLong(),start,yaw,pitch,t,length,1,1,0,width);
            continue;
        }
        float rx=.7f+.7f*rng.unit(),ry=.8f+(1.3f-.8f)*rng.unit();
        float floorY=-1.f+.6f*rng.unit();
        int paths=1;
        if(!rng.below(4)) {
            float scale=.1f+(.9f-.1f)*rng.unit();
            Wide radius=Wide(1.5f)+Wide(1.f+6.f*rng.unit());
            out.cut(start,CarveCenter{float3(1,0,0),float3(0)},radius,radius*Wide(scale),floorY,nullptr,ReachableChunks(int2(x,z)));
            paths+=rng.below(4);
        }
        for(int path=0;path<paths;path++) {
            float yaw=rng.unit()*(2*M_PI_F),pitch=(rng.unit()-.5f)*.25f;
            float t=rng.unit()*2.f; t+=rng.unit();
            if(!rng.below(10)) { float a=rng.unit(); t*=a*rng.unit()*3.f+1.f; }
            int length=112-rng.below(28);
            out.tunnel(rng.nextLong(),start,yaw,pitch,t,length,rx,ry,floorY,nullptr);
        }
    }
}
// A 32-lane group counts present rows before producing its compact
// slice. The prefix sum is in rows, the published offsets are in words.
kernel void count_cuts(device const uint *volume,device uint2 *sizes,uint g [[threadgroup_position_in_grid]],uint i [[thread_position_in_grid]],uint lane [[thread_index_in_simdgroup]]) {
    uint count=0;
    for(int w=0;w<12;w++) count+=simd_or(volume[i*12+w])!=0;
    if(!lane) sizes[g]=uint2(count,0);
}

kernel void pack_cuts(device const uint *volume,device const uint2 *sizes,device uint *out,constant uint &header,uint g [[threadgroup_position_in_grid]],uint i [[thread_position_in_grid]],uint lane [[thread_index_in_simdgroup]]) {
    uint offset=header+sizes[g].x*32;
    for(int w=0;w<12;w++) {
        uint bits=volume[i*12+w];
        bool present=simd_or(bits)!=0;
        if(!lane) out[g*12+w]=present?offset:0;
        if(present) {
            out[offset+lane]=bits;
            offset+=32;
        }
    }
}

kernel void expose_carved_surface(device RegionColumn *cols,device Occupancy *occupancy,device const int2 *chunks,constant int4 &domain,device const int *tiles,device const uchar *quarts,constant ulong &zoom,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device uint *cuts,uint j [[thread_position_in_grid]]) {
    device RegionColumn &c=cols[j];
    auto mask=column_mask(occupancy,j);
    for(uint bits=c.trunk;bits;bits&=bits-1) {
        int word=int(ctz(bits));
        device uint &rock=reinterpret_cast<device uint *>(occupancy)[mask.rockIndex(word)];
        uint overlap=rock&ColumnCuts{cuts,int(j)}.word(word);
        rock^=overlap;
        if(overlap) clear_cuts(cuts,j,word,overlap);
    }
    c.trunk=0;
    int floorY=mask.highestY(false);
    int top=max(floorY,mask.highestY(true));
    c.oceanFloor=c.terrainFloor=short(floorY);
    c.rock=mask.fromTop(top,false);
    c.wet=mask.fromTop(top,true);
    int drop=c.y-top;
    bool flooded=(c.wet&1u)!=0;
    if(!drop && (!flooded || c.soil==Water)) return;
    MineralSites materials{sites,overflow,capacity};
    if(flooded) c.soil=Water;
    else c.soil=drop>0 && drop<=31 ? c.strata[drop-1] : top>=-64 ? mineral_state(materials.find(j,top)) : uchar(Air);
    c.y-=drop;
    for(int d=0;d<31;d++) {
        int y=top-d-1;
        c.strata[d]=d+drop<31 ? c.strata[d+drop] : y>=-64 ? mineral_state(materials.find(j,y)) : uchar(Stone);
    }
    c.thickness=uchar(max(0,int(c.thickness)-drop));
    Region r{domain,tiles,cols,quarts,zoom};
    int2 p=chunks[j/256]*16+int2(j&15,(j>>4)&15);
    c.biome=uchar(r.biome(p,c.y+1));
}
