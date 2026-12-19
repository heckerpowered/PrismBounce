// Underground rooms can change a later ore attempt even when they never
// contribute a primitive. Keep one layout per successful frequency draw.
// Directions in the layout are N, S, W, E. Low.w is the kind, high.w packs
// orientation, generation depth, rails and the cave-spider flag.
enum MineKind { MineRoom, MineGallery, MineCross, MineStairs };
struct MinePiece { int4 low,high; };
struct MineStart {
    int4 info; // source chunk, piece count, active style (-1 if rejected)
    ulong state;
    int2 vertical;
    MinePiece pieces[512];
};
constant int2 mine_axis[]={int2(0,-1),int2(0,1),int2(-1,0),int2(1,0)};

kernel void mine_candidates(constant ulong &world,constant int4 &domain,device const uint4 *config,device int *lookup,device int2 *sources,device atomic_uint &count,uint i [[thread_position_in_grid]]) {
    int width=domain.z+16;
    int2 chunk=domain.xy-8+int2(int(i)%width,int(i)/width);
    LegacyStream rng=village_random(world,chunk);
    ulong chance=ulong(rng.bits(26))<<27;
    chance|=rng.bits(27);
    lookup[i]=-1;
    if(chance>=(ulong(config[0].y)<<32|ulong(config[0].x))) return;
    uint slot=atomic_fetch_add_explicit(&count,1u,memory_order_relaxed);
    lookup[i]=int(slot);
    sources[slot]=chunk;
}

struct MineLayout {
    device MinePiece *pieces;
    thread LegacyStream &rng;
    int count;

    bool free(int3 lo,int3 hi) const {
        for(int k=0;k<count;k++) if(all(pieces[k].low.xyz<=hi) && all(pieces[k].high.xyz>=lo)) return false;
        return true;
    }
    bool add(int3 foot,int dir,int depth) {
        if(depth>8 || any(abs(foot.xz-pieces[0].low.xz)>80)) return false;
        int pick=rng.below(100);
        int kind=pick>=80?MineCross:pick>=70?MineStairs:MineGallery;
        int height=kind==MineCross && !rng.below(4)?6:2;
        int sections=kind==MineGallery?2+rng.below(3):1;
        int2 axis=mine_axis[dir];
        int2 side=abs(axis.yx);
        for(;sections;sections--) {
            int length=kind==MineGallery?sections*5:kind==MineCross?5:9;
            int2 advance=axis*(length-1);
            int3 lo=foot,hi=foot;
            lo.xz+=min(advance,0)-(kind==MineCross?side:int2(0));
            hi.xz+=max(advance,0)+side*(kind==MineCross?3:2);
            hi.y+=height;
            if(kind==MineStairs) lo.y-=5;
            if(!free(lo,hi)) continue;
            int flags=dir|((depth+1)<<2);
            if(kind==MineGallery) {
                if(!rng.below(3)) flags|=64;
                else if(!rng.below(23)) flags|=128;
            }
            pieces[count++]={int4(lo,kind),int4(hi,flags)};
            return true;
        }
        return false;
    }
    // Explicit continuation for the depth-first generator. A child
    // consumes its entire stream before the next door is considered.
    bool advance(thread int3 &frame) {
        MinePiece p=pieces[frame.x];
        int3 lo=p.low.xyz,hi=p.high.xyz;
        int kind=p.low.w,dir=p.high.w&3,depth=(p.high.w>>2)&15;
        int2 span=hi.xz-lo.xz+1;
        if(kind==MineRoom) {
            while(frame.y<4) {
                int d=frame.y,len=span[d>>1];
                if(frame.z<len) frame.z+=rng.below(len);
                if(frame.z+3>len) { frame.y++;frame.z=0;continue; }
                int2 q=lo.xz+abs(mine_axis[d].yx)*frame.z+mine_axis[d]*((d&1)?span[1-(d>>1)]:1);
                frame.z+=4;
                int y=lo.y+1+rng.below(hi.y-lo.y-3);
                if(add(int3(q.x,y,q.y),d,0)) return true;
            }
            return false;
        }
        if(kind==MineCross) {
            constexpr int upstairs[]={0,2,3,1};
            while(frame.y<(hi.y-lo.y>2?8:4)) {
                int k=frame.y++;
                if(k<4?k==(dir^1):rng.bits(1)==0) continue;
                int d=k<4?k:upstairs[k-4];
                int2 q=lo.xz+abs(mine_axis[d].yx)+mine_axis[d]*((d&1)?5:1);
                if(add(int3(q.x,lo.y+(k<4?0:4),q.y),d,depth)) return true;
            }
            return false;
        }
        int2 axis=mine_axis[dir];
        int length=span[1-(dir>>1)];
        if(!frame.y) {
            frame.y=1;frame.z=3;
            int end=kind==MineGallery?rng.below(4):0;
            int y=lo.y+(kind==MineGallery?rng.below(3)-1:0);
            int d=end<2?dir:(dir<2?2:0)+(end-2);
            int2 q=lo.xz+mine_axis[d]*((d&1)?(end<2?length:3):1);
            if(end>=2 && (dir&1)) q+=axis*(length-4);
            if(add(int3(q.x,y,q.y),d,depth)) return true;
        }
        if(kind==MineGallery && depth<8) while(frame.z+3<length) {
            int k=frame.z;frame.z+=5;
            int side=rng.below(5);
            if(side>=2) continue;
            int d=(dir<2?2:0)+side;
            int2 q=lo.xz+abs(axis)*k+mine_axis[d]*(side?3:1);
            if(add(int3(q.x,lo.y,q.y),d,depth+1)) return true;
        }
        return false;
    }
};

kernel void mine_layout(constant ulong &world,device const int2 *sources,device MineStart *starts,device int2 *centers,device atomic_uint &overflow,uint i [[thread_position_in_grid]]) {
    int2 chunk=sources[i];
    device MineStart &site=starts[i];
    LegacyStream rng=village_random(world,chunk);
    rng.bits(26);rng.bits(27);
    int3 lo=int3(chunk.x*16+2,50,chunk.y*16+2);
    int3 hi=lo;
    hi.x+=7+rng.below(6);
    hi.y+=4+rng.below(6);
    hi.z+=7+rng.below(6);
    site.pieces[0]={int4(lo,MineRoom),int4(hi,0)};
    MineLayout builder{site.pieces,rng,1};
    int3 frames[10];
    int top=0;
    frames[0]=0;
    while(top>=0) {
        if(builder.count>=512) {
            atomic_store_explicit(&overflow,1u,memory_order_relaxed);
            return;
        }
        if(!builder.advance(frames[top])) { top--;continue; }
        int k=builder.count-1;
        frames[++top]=int3(k,0,0);
        lo=min(lo,site.pieces[k].low.xyz);
        hi=max(hi,site.pieces[k].high.xyz);
    }
    centers[i]=lo.xz+((hi.xz-lo.xz+1)>>1);
    site.info=int4(chunk,builder.count,-1);
    site.state=rng.state;
    site.vertical=int2(lo.y,hi.y);
}

inline bool mine_tag(uint4 mask,int biome) { return (mask[biome>>5]&(1u<<(biome&31)))!=0; }
kernel void mine_height(constant ulong &world,device const uint4 *config,device MineStart *starts,device const int *solid,device const PerlinOctave *oct,device const StackLayer *layers,device const int *tree,uint i [[thread_position_in_grid]]) {
    device MineStart &site=starts[i];
    int2 chunk=site.info.xy;
    LegacyStream styles=village_random(world,chunk);
    int first=styles.below(2);
    int span=site.vertical.y-site.vertical.x+1;
    for(int k=0;k<2;k++) {
        int style=first^k;
        LegacyStream rng(0);
        rng.state=site.state;
        int shift;
        if(style) {
            int target=solid[i]<63?63:63+rng.below(solid[i]+2-63);
            shift=target-site.vertical.x-span/2;
        } else {
            int ceiling=span-63;
            if(ceiling<53) ceiling+=rng.below(53-ceiling);
            shift=ceiling-site.vertical.y;
        }
        int biome=climate_at_quart(int3(chunk.x*16+8,50+shift,chunk.y*16)>>2,oct,layers,tree);
        if(!mine_tag(config[1+style],biome)) continue;
        site.info.w=style;
        for(int j=0;j<site.info.z;j++) {
            site.pieces[j].low.y+=shift;
            site.pieces[j].high.y+=shift;
        }
        break;
    }
}

// Layout is shared across chunks. Post-processing has its own decoration
// stream per destination chunk, including draws for clipped ceiling cells.
struct MineWriter {
    Region r;
    device Occupancy *cells;
    int tile;
    int2 chunk;
    uchar boards,wood,fence;
    int highestLight;

    bool inside(int3 p) const { return all((p.xz>>4)==chunk) && p.y>=-64 && p.y<=319; }
    int column(int3 p) const { return tile*256+(p.z&15)*16+(p.x&15); }
    uchar get(int3 p) const { return inside(p)?r.block(column(p),p.y):uchar(Air); }
    bool interior(int3 p) const { return inside(p) && p.y<r.cols[column(p)].terrainFloor; }

    __attribute__((noinline)) void place(int3 p,uchar state,uint facing=0) {
        if(!inside(p)) return;
        int j=column(p);
        device RegionColumn &c=r.cols[j];
        uchar old=r.at(j,p.y,c);
        if(old==state || old==boards || old==wood || old==Chain || (old>=fence && old<fence+4)) return;
        if(state==WallTorch) {
            r.subsurface.minerals.setVariant(j,p.y,facing);
            highestLight=max(highestLight,p.y);
        }
        int dy=p.y-c.y;
        if(dy>0) {
            if(dy<=inline_cover) c.cover[dy-1]=state;
            else r.subsurface.minerals.setOverhang(j,p.y,state);
            if(state) c.high=max(c.high,ushort(dy));
            if(trait(state,15)) c.motion=c.trunk=max(c.trunk,ushort(dy));
        } else {
            bool solid=state && !mine_open(state);
            set_cell(cells,j,p.y,solid,false);
            if(dy<=-32) {
                if(solid) publish_structure_material(r.subsurface.minerals,j,p.y,state);
                else r.subsurface.minerals.access(j,p.y,state?plant_key(state):255u,true);
            } else {
                if(solid) c.rock|=1u<<(-dy);
                else c.rock&=~(1u<<(-dy));
                c.wet&=~(1u<<(-dy));
                if(!dy) c.soil=state;
                else c.strata[-dy-1]=state;
            }
        }
        if(trait(state,15)) c.oceanFloor=max(c.oceanFloor,short(p.y));
        else if(c.oceanFloor==p.y) {
            int y=p.y-1;
            while(y>=-64 && !trait(r.block(j,y),15)) --y;
            c.oceanFloor=short(y);
        }
    }
    // Reject a piece only within this chunk. Liquids in a neighboring
    // chunk can suppress that half without suppressing this one.
    __attribute__((noinline)) bool valid(int3 lo,int3 hi,uint4 blocked) const {
        int3 a=max(lo-1,int3(chunk.x*16,-64,chunk.y*16));
        int3 b=min(hi+1,int3(chunk.x*16+15,319,chunk.y*16+15));
        int3 center=(a+b)/2;
        if(mine_tag(blocked,r.biome(center.xz,center.y))) return false;
        for(int x=a.x;x<=b.x;x++) for(int z=a.z;z<=b.z;z++) {
            int j=column(int3(x,0,z));
            auto mask=column_mask(cells,j);
            if(mask.fluid(a.y) || mask.fluid(b.y)) return false;
            if(x==a.x || x==b.x || z==a.z || z==b.z)
                for(int y=a.y+1;y<b.y;y++) if(mask.fluid(y)) return false;
        }
        return true;
    }
    void plank(int3 p) {
        if(interior(p) && !sturdy_top[get(p)]) place(p,boards);
    }
    __attribute__((noinline)) void room(device const MineStart &site) {
        int3 lo=site.pieces[0].low.xyz,hi=site.pieces[0].high.xyz;
        float3 span=float3(hi-lo+1-int3(0,4,0));
        float2 center=float2(lo.xz)+.5f*span.xz;
        for(int x=lo.x;x<=hi.x;x++) for(int z=lo.z;z<=hi.z;z++) {
            float2 v=(float2(x,z)-center)*2.f/span.xz;
            for(int y=lo.y+1;y<=hi.y;y++) {
                float t=float(y-lo.y-4)/span.y;
                if(y<lo.y+4 || dot(v,v)+t*t<=1.05f) place(int3(x,y,z),Air);
            }
        }
        for(int i=1;i<site.info.z;i++) {
            MinePiece p=site.pieces[i];
            if(((p.high.w>>2)&15)!=1) continue;
            int dir=p.high.w&3;
            int2 a=p.low.xz,b=p.high.xz;
            int axis=1-(dir>>1);
            b[axis]=(dir&1)?hi.xz[axis]:lo.xz[axis]+1;
            a[axis]=b[axis]-1;
            for(int x=a.x;x<=b.x;x++) for(int z=a.y;z<=b.y;z++) for(int y=p.high.y-2;y<=p.high.y;y++)
                place(int3(x,y,z),Air);
        }
    }
    __attribute__((noinline)) void crossing(int3 lo,int3 hi) {
        for(int x=lo.x;x<=hi.x;x++) for(int z=lo.z;z<=hi.z;z++) {
            bool outerX=x==lo.x || x==hi.x,outerZ=z==lo.z || z==hi.z;
            if(!(outerX && outerZ)) {
                for(int y=lo.y;y<=hi.y;y++) if(y!=lo.y+3 || !(outerX || outerZ)) place(int3(x,y,z),Air);
            }
            if(abs(x-lo.x-2)==1 && abs(z-lo.z-2)==1 && get(int3(x,hi.y+1,z)))
                for(int y=lo.y;y<=hi.y;y++) place(int3(x,y,z),boards);
            plank(int3(x,lo.y-1,z));
        }
    }
    __attribute__((noinline)) void pillar(int3 p) {
        if(get(p)!=boards) return;
        bool down=true,up=true;
        for(int i=1;down || up;i++) {
            if(down) {
                int3 q=p-int3(0,i,0);
                uchar s=get(q);
                bool empty=!s || s==Water;
                if(!empty && sturdy_top[s]) {
                    for(int j=1;j<i;j++) place(p-int3(0,j,0),wood);
                    return;
                }
                down=i<=20 && empty && q.y> -63;
            }
            if(up) {
                int3 q=p+int3(0,i,0);
                uchar s=get(q);
                bool empty=!s || s==Water || s==Lava;
                if(!empty && trait(s,1) && s!=Sand && s!=RedSand && s!=Gravel) {
                    place(p+int3(0,1,0),fence);
                    for(int j=2;j<i;j++) place(p+int3(0,j,0),Chain);
                    return;
                }
                up=i<=50 && empty && q.y<319;
            }
        }
    }
    struct Local {
        int3 base;
        int2 front,right;
        int3 at(int x,int y,int z) const {
            int2 p=base.xz+x*right+z*front;
            return int3(p.x,base.y+y,p.y);
        }
    };
    void stairs(Local frame) {
        for(int z=0;z<9;z++) {
            int bottom=z<2?5:z>=7?0:max(1,6-z);
            int top=z<2?7:z>=7?2:9-z;
            for(int x=0;x<3;x++) for(int y=bottom;y<=top;y++) place(frame.at(x,y,z),Air);
        }
    }
    void web(int3 p,float chance,thread DecorationRandom &rng) {
        if(!interior(p) || uniform01(rng)>=chance) return;
        int n=0;
        for(int face=0;face<6;face++) {
            uchar s=get(p+side_offset[face]);
            if(trait(s,face) && ++n>=2) { place(p,Cobweb);return; }
        }
    }
    void chest(int3 p,bool alongZ,thread DecorationRandom &rng) {
        if(rng.below(100) || !inside(p) || get(p) || !get(p-int3(0,1,0))) return;
        place(p,bool(rng.bits(1))==alongZ?RailZ:RailX);
        rng.javaLong();
    }
    __attribute__((noinline)) void gallery(Local frame,int flags,int length,thread DecorationRandom &rng) {
        bool alongZ=(flags&3)<2;
        for(int y=0;y<=1;y++) for(int x=0;x<3;x++) for(int z=0;z<length;z++) place(frame.at(x,y,z),Air);
        for(int x=0;x<3;x++) for(int z=0;z<length;z++)
            if(uniform01(rng)<=.8f) place(frame.at(x,2,z),Air);
        bool spider=flags&128;
        if(spider) for(int y=0;y<=1;y++) for(int x=0;x<3;x++) for(int z=0;z<length;z++) {
            int3 p=frame.at(x,y,z);
            if(uniform01(rng)<=.6f && interior(p)) place(p,Cobweb);
        }
        constexpr int facing[]={0,2,3,1};
        for(int z=2;z<length;z+=5) {
            bool supported=true;
            for(int x=0;x<3;x++) if(!get(frame.at(x,3,z))) supported=false;
            if(supported) {
                for(int y=0;y<=1;y++) {
                    place(frame.at(0,y,z),fence+(alongZ?3:0));
                    place(frame.at(2,y,z),fence+(alongZ?1:2));
                }
                bool beam=rng.below(4)!=0;
                for(int x=0;x<3;x++) if(beam || x!=1) place(frame.at(x,2,z),boards);
                if(beam) {
                    int forward=facing[flags&3];
                    if(uniform01(rng)<.05f) place(frame.at(1,2,z-1),WallTorch,forward^2);
                    if(uniform01(rng)<.05f) place(frame.at(1,2,z+1),WallTorch,forward);
                }
            }
            for(int step=1;step<=2;step++) for(int sign=-1;sign<=1;sign+=2) for(int x=0;x<=2;x+=2)
                web(frame.at(x,2,z+step*sign),step==1?.1f:.05f,rng);
            chest(frame.at(2,0,z-1),alongZ,rng);
            chest(frame.at(0,0,z+1),alongZ,rng);
            if(spider) {
                int3 p=frame.at(1,0,z-1+rng.below(3));
                if(interior(p)) { place(p,Spawner);spider=false; }
            }
        }
        for(int x=0;x<3;x++) for(int z=0;z<length;z++) plank(frame.at(x,-1,z));
        for(int z=2;z<length;z+=max(length-5,5)) {
            pillar(frame.at(0,-1,z));
            pillar(frame.at(2,-1,z));
        }
        if(flags&64) for(int z=0;z<length;z++) {
            if(!trait(get(frame.at(1,-1,z)),12)) continue;
            int3 p=frame.at(1,0,z);
            if(uniform01(rng)<(interior(p)?.7f:.9f)) place(p,alongZ?RailZ:RailX);
        }
    }
    __attribute__((noinline)) void build(device const MineStart &site,uint4 blocked,thread DecorationRandom &rng) {
        boards=site.info.w?DarkPlanks:OakPlanks;
        wood=site.info.w?DarkLog:OakLog;
        fence=site.info.w?DarkFence:OakFence;
        for(int k=0;k<site.info.z;k++) {
            MinePiece p=site.pieces[k];
            int3 lo=p.low.xyz,hi=p.high.xyz;
            if(any(lo.xz>chunk*16+15) || any(hi.xz<chunk*16) || !valid(lo,hi,blocked)) continue;
            if(p.low.w==MineRoom) room(site);
            else if(p.low.w==MineCross) crossing(lo,hi);
            else {
                int dir=p.high.w&3;
                int2 axis=mine_axis[dir];
                int3 base=lo;
                if(dir==0) base.z=hi.z;
                if(dir==2) base.x=hi.x;
                Local frame{base,axis,abs(axis.yx)};
                if(p.low.w==MineStairs) stairs(frame);
                else gallery(frame,p.high.w,dir<2?hi.z-lo.z+1:hi.x-lo.x+1,rng);
            }
        }
    }
};

kernel void mine_cells(constant ulong &world,constant ulong &zoom,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,device const int2 *chunks,device const uchar *writers,device Occupancy *cells,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device const uint4 *config,device const int *lookup,device const MineStart *mines,device int *emitterY,uint tile [[thread_position_in_grid]]) {
    if(!writers[tile]) return;
    int2 chunk=chunks[tile];
    Region r{domain,tiles,cols,quarts,zoom,{cells,{sites,overflow,capacity}}};
    MineWriter writer{r,cells,int(tile),chunk,0,0,0,-80};
    uint2 steps=config[0].zw;
    auto regular=grove_stream(world,chunk,steps.x/10000u,steps.x%10000u);
    auto mesa=grove_stream(world,chunk,steps.y/10000u,steps.y%10000u);
    for(int z=0;z<=16;z++) for(int x=0;x<=16;x++) {
        int slot=lookup[(chunk.y-domain.y+z)*(domain.z+16)+chunk.x-domain.x+x];
        if(slot<0) continue;
        device const MineStart &site=mines[slot];
        if(site.info.w==0) writer.build(site,config[3],regular);
        if(site.info.w==1) writer.build(site,config[3],mesa);
    }
    emitterY[tile]=writer.highestLight;
}
