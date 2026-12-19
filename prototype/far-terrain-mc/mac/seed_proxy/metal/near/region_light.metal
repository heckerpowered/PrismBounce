// Each column stores lighting for its local surface, vegetation and all
// open intervals below it. Deep solid voxels consume no light storage.
// Pack skylight in the low nibble, block light in the high nibble.
struct LightIndex {
    uint first;
    ushort range;
    short lastY;
    // The floor is always a whole 32-block plane. Base is the first
    // uncompressed height. A base of 320 needs nine bits including bias.
    int baseY() const device { return int(range&511u)-64; }
    int floorY() const device { return int(range>>9)*32-64; }
};
static_assert(sizeof(LightIndex)==LightIndexBytes,"Light index layout");
inline uint below_bit(int y) { return (1u<<(y&31))-1; }

struct LightGrid {
    device const LightIndex *index;
    device const Occupancy *occupancy;
    device uchar2 *values; // packed light and occlusion class

    // Empty saved skylight sections read the same XZ at the bottom
    // of the next section with data. This is a lookup rule only. Never
    // propagate those reconstructed values back into the sky solver.
    device const uint *skySections;

    // The ordered scan maps world tiles to a dense light domain. A
    // missing tile is beyond the two-chunk propagation halo. A face
    // cannot sample it, even via an empty skylight section.
    device const uint2 *pages;
    int localColumn(int j) const {
        if(j<0) return -1;
        uint tile=uint(j)>>8;
        uint slot=pages[tile].x;
        return slot==pages[tile+1].x?-1:int(slot*256+(j&255));
    }
    int address(int j,int y,int local) const {
        if(local<0) return -1;
        device const LightIndex &s=index[local];
        if(y>s.lastY) return -1;
        if(y<s.floorY()) return -2;
        if(y>=s.baseY()) return int(s.first)+y-s.baseY();
        int w=(y+64)>>5;
        uint air=~column_mask(occupancy,j).rockWord(w);
        if(!(air&(1u<<(y&31)))) return -2;
        // Count open slots from the requested cell back to the surface.
        // The first and last word may be the same.
        int top=(s.baseY()+64)>>5;
        uint n=0;
        for(int k=w;k<=top;k++) {
            uint open=k==w?air&~below_bit(y):~column_mask(occupancy,j).rockWord(k);
            n+=popcount(k==top?open&below_bit(s.baseY()):open);
        }
        return int(s.first-n);
    }
    uchar2 sample(int j,int y,int local) const {
        int at=address(j,y,local);
        if(at>=0) return values[at];
        return at==-1 ? uchar2(15,0) : uchar2(0,15);
    }
    int2 levels(int j,int y) const {
        int local=localColumn(j);
        int v=sample(j,y,local).x;
        if(skySections && local>=0 && y>=-64 && y<=319 && !(v&15)) {
            uint sections=skySections[j/256]>>((y+64)>>4);
            if(!(sections&1u)) {
                int above=(y&~15)+16*int(ctz(sections));
                v=(v&240)|(sample(j,above,local).x&15);
            }
        }
        return int2(v&15,v>>4);
    }
};

// A rendered face samples its adjacent sections. Empty skylight sections
// consult every section above. Each lateral propagation edge attenuates
// at least one unit, so 14 more edges cover both light channels. Round
// down to a whole mask word to keep the compact cave index unchanged.
kernel void light_domain(device const int2 *chunks,constant int4 &domain,device const int *tiles,device const uint *active,device int *minimum,constant uint &filtered,device uint2 *counts,uint tile [[thread_position_in_grid]]) {
    if(!filtered) { minimum[tile]=-64;counts[tile]=1u;return; }
    uint mask=0;
    int2 p=chunks[tile]-domain.xy;
    for(int dz=-2;dz<=2;dz++) for(int dx=-2;dx<=2;dx++) {
        int2 a=p+int2(dx,dz);
        if(any(a<0)||any(a>=domain.zw)) continue;
        int i=tiles[a.y*domain.z+a.x];
        if(i>=0) mask|=active[i];
    }
    counts[tile]=uint2(mask!=0,active[tile]!=0);
    minimum[tile]=mask?max(-64,(int(ctz(mask))*16-64-16-14)&~31):320;
}

// The same exclusive scan builds two monotonically increasing lists.
// Mesh work is a subset of lighting work, so it can reuse its offsets.
kernel void light_tiles(device const uint2 *pages,device uint *lightTiles,device uint *meshTiles,uint tile [[thread_position_in_grid]]) {
    uint2 start=pages[tile],end=pages[tile+1];
    if(end.x!=start.x) lightTiles[start.x]=tile;
    if(end.y!=start.y) meshTiles[start.y]=tile;
}

inline uint world_column(device const uint *list,uint slot) {
    return list[slot>>8]*256+(slot&255);
}

kernel void light_sizes(device RegionColumn *cols,device const Occupancy *occupancy,device LightIndex *index,device uint2 *counts,device const int2 *chunks,constant int4 &domain,device const int *tiles,device const int *emitterY,device const int *minimum,device const uchar *shapes,device const uchar *emission,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device const uint *stamps,device const uint *lightTiles,uint slot [[thread_position_in_grid]]) {
    uint j=world_column(lightTiles,slot);
    device const RegionColumn &c=cols[j];
    device LightIndex &s=index[slot];
    int floorY=minimum[j/256];
    int base=max(c.y-31,floorY),last=c.y+c.high;
    // Rock with shape class 15 and zero emission is indistinguishable
    // from LightGrid's implicit dark solid. Keep air, translucent blocks,
    // nontrivial shapes and all emitters even in a completely buried seam.
    if(base<=c.y) {
        Region r{int4(0),nullptr,cols,nullptr,0,{occupancy,{sites,overflow,capacity}},stamps};
        for(;base<=c.y;base++) {
            if(!column_mask(occupancy,j).solid(base)) continue;
            uint model=r.neighborModel(j,base);
            if(shapes[256+256*256+model]!=15 || emission[model]) break;
        }
    }
    // Sky above the highest block is implicit. Only an emitter within 14
    // horizontal steps can require storage for that otherwise empty air.
    int2 tile=chunks[j/256]-domain.xy;
    for(int z=-1;z<=1;z++) for(int x=-1;x<=1;x++) {
        int2 a=tile+int2(x,z);
        if(any(a<0) || any(a>=domain.zw)) continue;
        int i=tiles[a.y*domain.z+a.x];
        if(i>=0) last=max(last,emitterY[i]+14);
    }
    last=min(last,319);
    int n=0;
    s.range=ushort((base+64)|(((floorY+64)>>5)<<9));
    s.lastY=short(last);
    if(last<floorY) { counts[slot]=uint2(0); return; }
    int w=(base+64)>>5;
    for(int k=w;k>=(floorY+64)>>5;k--) {
        uint air=~column_mask(occupancy,j).rockWord(k);
        n+=popcount(k==w?air&below_bit(base):air);
    }
    // Split each count before the uint2 scan. A dense world could need
    // more than 2^32 slots even when its column indices fit in one word.
    uint slots=uint(n+last-base+1);
    counts[slot]=uint2(slots>>3,slots&7u);
}

// Classes 0..15 have empty light shapes and store dampening directly.
// For other pairs, a bit means their two contact faces cover the whole
// square. The same edge test applies to direct sky and propagated light.
inline bool light_blocked(device const uchar *shapes,uint a,uint b,int face) {
    if((a|b)<16) return false;
    return (shapes[256+256*a+b]&(1u<<face))!=0;
}

kernel void vertical_light(device RegionColumn *cols,device const Occupancy *occupancy,device const uchar *shapes,device const uchar *emission,device LightIndex *index,device const uint2 *offsets,device uchar2 *light,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device const uint *stamps,device const uint *lightTiles,uint slot [[thread_position_in_grid]]) {
    uint j=world_column(lightTiles,slot);
    Region r{int4(0),nullptr,cols,nullptr,0,{occupancy,{sites,overflow,capacity}},stamps};
    device LightIndex &s=index[slot];
    if(s.lastY<s.floorY()) return;
    uint end=(offsets[slot+1].x<<3)+offsets[slot+1].y;
    s.first=end-uint(s.lastY-s.baseY()+1);
    int sky=15;
    uint above=0;
    uint at=end-1;
    for(int y=s.lastY;y>=s.floorY();y--) {
        if(y<s.baseY() && column_mask(occupancy,j).solid(y)) { sky=0;continue; }
        uint b=r.neighborModel(j,y);
        uint code=shapes[256+256*256+b];
        int opacity=shapes[code];
        if(light_blocked(shapes,above,code,0)) sky=0;
        if(opacity || sky!=15) sky=max(0,sky-max(1,opacity));
        light[at--]=uchar2(sky|(int(emission[b])<<4),code);
        above=code;
    }
}
inline int2 light_pair(uchar2 value) { return int2(value.x&15,value.x>>4); }

// The six-neighbor graph is bipartite. One color reads only the other,
// so alternating colors need no full copy of the volume. Fifteen passes
// cover either starting parity of a maximum 14-edge propagation path.
kernel void spread_light(device const int2 *chunks,constant int4 &domain,device const int *tiles,device const LightIndex *index,device const Occupancy *occupancy,device uchar2 *light,constant uint &step,device const uchar *shapes,device uint *changes,device const uint2 *pages,device const uint *lightTiles,uint slot [[thread_position_in_grid]],uint columns [[threads_per_grid]]) {
    uint j=world_column(lightTiles,slot);
    LightGrid field{index,occupancy,light,nullptr,pages};
    uint parity=step&1;
    device uint *current=changes+parity*columns;
    device const uint *previous=changes+(parity^1)*columns;
    if(index[slot].lastY<index[slot].floorY()) { current[slot]=0;return; }
    int2 p=chunks[j/256]*16+int2(j&15,(j>>4)&15);
    int adjacent[4],neighborSlot[4];
    for(int f=0;f<4;f++) {
        int2 q=p+side_offset[f+2].xz;
        int2 a=(q>>4)-domain.xy;
        int t=any(a<0) || any(a>=domain.zw)?-1:tiles[a.y*domain.z+a.x];
        adjacent[f]=t<0?-1:t*256+(q.y&15)*16+(q.x&15);
        neighborSlot[f]=field.localColumn(adjacent[f]);
    }
    // Each parity needs one full update. On its next turn the local
    // equation can change only where an opposite-parity neighbor changed.
    // Heights 32 apart alias deliberately. Aliases add work but never
    // suppress a real update, including across a 32-level boundary.
    uint affected=~0u;
    if(step>=2) {
        uint mask=previous[slot];
        affected=(mask<<1)|(mask>>31)|(mask>>1)|(mask<<31);
        for(int f=0;f<4;f++) if(neighborSlot[f]>=0) affected|=previous[neighborSlot[f]];
        if(!affected) { current[slot]=0;return; }
    }
    uint changed=0;
    device const LightIndex &s=index[slot];
    uint alternate=((p.x+p.y+int(parity))&1)?0xaaaaaaaau:0x55555555u;
    int baseWord=(int(s.baseY())+64)>>5;
    for(int w=(int(s.lastY)+64)>>5;w>=(s.floorY()+64)>>5;w--) {
        uint air=w>baseWord?0xffffffffu:~column_mask(occupancy,j).rockWord(w);
        if(w==baseWord) air|=~below_bit(s.baseY());
        uint selected=air&alternate&affected;
        while(selected) {
            int y=w*32-64+int(ctz(selected));
            selected&=selected-1;
            if(y>s.lastY) break;
            int at=field.address(j,y,slot);
            uchar2 self=light[at];
            int attenuation=max(int(shapes[self.y]),1);
            if(attenuation>=15) continue;
            int2 value=light_pair(self);
            int2 best=int2(0);
            #pragma clang loop unroll(full)
            for(int f=0;f<6;f++) {
                uchar2 other=field.sample(f<2?int(j):adjacent[f-2],y+side_offset[f].y,f<2?int(slot):neighborSlot[f-2]);
                if(!light_blocked(shapes,self.y,other.y,f)) best=max(best,light_pair(other));
            }
            value=max(value,best-attenuation);
            uchar result=uchar(value.x|(value.y<<4));
            if(result!=self.x) {
                changed|=1u<<(y&31);
                light[at].x=result;
            }
        }
    }
    current[slot]=changed;
}

// Each workgroup covers a tile. Bits 0..23 correspond to section Y -4..19.
// The first section beyond the world always supplies full sky.
kernel void sky_sections(device const LightIndex *index,device const Occupancy *occupancy,device uchar2 *values,device uint *masks,device const uint *lightTiles,uint id [[thread_position_in_grid]],uint lane [[thread_index_in_simdgroup]],uint width [[threads_per_simdgroup]]) {
    uint page=id/width,tile=lightTiles[page];
    uint sections=1u<<24;
    LightGrid field{index,occupancy,values,nullptr,nullptr};
    for(uint u=lane;u<256;u+=width) {
        int j=int(tile*256+u);
        uint slot=page*256+u;
        device const LightIndex &s=index[slot];
        if(s.lastY<s.floorY()) { sections=0x1ffffffu;break; }
        uint first=uint(s.lastY+64)>>4;
        sections|=0x1ffffffu&~((1u<<(first+1))-1u);
        for(int k=int(first);k>=(s.floorY()+64)>>4;k--) {
            uint bit=1u<<k;
            if(sections&bit) continue;
            int y=k*16-64;
            if(y+15<s.baseY() && ((column_mask(occupancy,j).rockWord(k>>1)>>(16*(k&1)))&65535u)==65535u) continue;
            for(int h=15;h>=0;h--) {
                if(field.sample(j,y+h,slot).x&15) { sections|=bit; break; }
            }
        }
    }
    uint active=simd_or(sections);
    if(!lane) masks[tile]=active;
}
