// VegetationPatchFeature inserts at most 17*17-4 ground positions.
// The pool pass creates a second HashSet from the first set's traversal.
using CavePatchPositions=OrderedTreePositions<285,512,true>;

struct LushCaves {
    thread PortalWriter &land;
    thread DecorationRandom &rng;

    void variant(int j,int y,uchar state,uint index) {
        land.set(j,y,state);
        land.region.setVariant(j,y,state,index);
    }
    uint model(int j,int y) const {
        uchar state=land.region.block(j,y);
        return land.region.model(j,y,state);
    }
    // BlockColumnFeature probes the cell *after* each prospective block.
    // A short column loses its body first and retains the tip.
    int length(int j,int y,int direction,int body) const {
        for(int i=1;i<=body+1;i++) {
            int level=y+i*direction;
            uchar state=land.region.block(j,level);
            if(level< -64 || level>319 || (state && !(direction>0 && state==Water))) return i-1;
        }
        return body+1;
    }
    void hangingVine(int j,int y,bool moss) {
        int body;
        if(moss) body=rng.below(6)<5 ? int(rng.below(4)) : 1+int(rng.below(7));
        else {
            uint choice=rng.below(15);
            body=int(rng.below(choice<2?20:choice<5?3:7));
        }
        int n=length(j,y,-1,body);
        for(int i=0;i<n;i++) {
            bool tip=i+1==n;
            bool berries=rng.below(5)==4;
            if(tip) rng.below(3); // Age 23..25 has the same model.
            variant(j,y-i,tip?CaveVine:CaveVinePlant,uint(berries));
        }
    }
    void dripleaf(int j,int y,bool pool) {
        uint choice=rng.below(5);
        if(!choice) {
            const uint smallFacing[4]={1,3,0,2};
            uint face=smallFacing[rng.below(4)];
            uint support=feature_support[model(j,y-1)];
            if(!(support&16u) && !(pool && (support&32u))) return;
            if(land.region.block(j,y+1)) return;
            variant(j,y,pool?WetSmallDrip:SmallDrip,face);
            variant(j,y+1,SmallDrip,face+4);
            return;
        }
        const uint bigFacing[4]={1,3,2,0};
        int body=rng.below(3)<2?int(rng.below(5)):0;
        int n=length(j,y,1,body);
        for(int i=0;i<n;i++) {
            bool wet=pool && !i;
            uchar state=i+1==n?(wet?WetBigDrip:BigDrip):(wet?WetBigStem:BigStem);
            variant(j,y+i,state,bigFacing[choice-1]);
        }
    }
    void mossPlant(int j,int y) {
        uint type=rng.below(96);
        if(type<86) {
            land.set(j,y,type<4?FloweringAzaleaPlant:type<11?AzaleaPlant:type<36?MossCarpet:ShortGrass);
        } else if(!land.region.block(j,y+1)) {
            land.set(j,y,TallGrass);
            land.set(j,y+1,TallUpper);
        }
    }
    // Deposits of later chunks have not yet run in the original writer
    // order. Moss or clay occupying such a cell blocks the future ore.
    uchar substrate(int j,int y,int2 p,int2 chunk) const {
        uchar b=land.region.block(j,y);
        if(!ore_substrate(b)) return b;
        uint key=land.region.world.subsurface.minerals.find(j,y);
        if(!later_ore(j,key,chunk,p) || mineral_state(key)!=b) return b;
        if(land.region.history.tile>=0) {
            int slot=land.region.history.key(j);
            uint v=slot<0?0:land.region.history.observe(slot);
            if(v) {
                device const ColumnVersion &col=land.region.history.pages[v];
                int d=col.data.y-y;
                if(d>=32?bool(edit_at(land.region.history.deep,col.extra,y+64)):d>=0 && (col.portal&(1u<<d))) return b;
            }
        }
        return Stone;
    }
    bool ground(int j,int y,int step,bool clay,int2 p,int2 chunk,int depth) {
        uchar target=clay?Clay:MossBlock;
        for(int k=0;k<depth;k++) {
            uchar current=substrate(j,y,p,chunk);
            // Matching material does not advance the mutable position.
            if(current==target) break;
            if(!(feature_support[land.region.model(j,y,current)]&(clay?8u:4u))) return k!=0;
            land.set(j,y,target);
            y+=step;
        }
        return true;
    }
    bool enclosed(int3 p) const {
        if(!sturdy_top[model(land.region.index(p.xz),p.y-1)]) return false;
        for(int d=2;d<6;d++) {
            int j=land.region.index(p.xz+side_offset[d].xz);
            if(!(structure_support[model(j,p.y)]&(1u<<d))) return false;
        }
        return true;
    }
    __attribute__((noinline)) void patch(int2 p,int y,int feature,uint lane,threadgroup ushort *levels) {
        static_assert(32*spread_batch>=17*17,"patch capacity");
        bool clay=feature==32;
        bool pool=clay && !rng.bits(1);
        int step=feature==30?1:-1;
        int rx=5+int(rng.below(4));
        int rz=5+int(rng.below(4));
        int3 config=simd_broadcast_first(int3(rx,rz,int(pool)));
        rx=config.x;rz=config.y;pool=config.z!=0;
        int range=clay && !pool?2:5;
        float border=clay?.7f:.3f;
        float chance=clay?(pool?.1f:.05f):step==1?.08f:.8f;
        int3 origin=int3(p.x,y-6,p.y);
        int width=2*rz+1,columns=(2*rx+1)*width;
        land.region.history.lane=lane;
        // Search distinct columns before consuming conditional draws.
        // Position zero is a sentinel. All real levels have a positive
        // bias and the high bits later hold the replacement depth.
        for(int i=int(lane);i<columns;i+=32) {
            levels[i]=0;
            int2 offset=int2(i/width-rx,i%width-rz);
            if(all(abs(offset)==int2(rx,rz))) continue;
            int j=land.region.index(p+offset);
            if(j<0) continue;
            int at=y;
            for(int a=0;a<range && !land.region.block(j,at);a++) at+=step;
            for(int a=0;a<range && land.region.block(j,at);a++) at-=step;
            if(land.region.block(j,at)) continue;
            uint support=model(j,at+step);
            if(step==1?!(feature_support[support]&64u):!sturdy_top[support]) continue;
            levels[i]=ushort(at+step-origin.y+1);
        }
        simdgroup_barrier(mem_flags::mem_threadgroup|mem_flags::mem_device);
        if(!lane) {
            // Edge rejection precedes the first ground draw, including
            // rejected supports. Keep both interleaved in X,Z order.
            for(int i=0;i<columns;i++) {
                bool edgeX=i<width || i>=columns-width,edgeZ=i%width==0 || i%width==width-1;
                if((edgeX!=edgeZ) && uniform01(rng)>border) levels[i]=0;
                if(!levels[i]) continue;
                int depth=clay?3+int(uniform01(rng)<.8f):step==1?1+int(rng.below(2)):1;
                levels[i]|=ushort(depth<<8);
            }
        }
        simdgroup_barrier(mem_flags::mem_threadgroup);
        for(int i=int(lane);i<columns;i+=32) {
            ushort entry=levels[i];
            if(!entry) continue;
            int2 offset=int2(i/width-rx,i%width-rz);
            int j=land.region.index(p+offset);
            int level=int(entry&255)-1;
            bool ok=ground(j,origin.y+level,step,clay,p+offset,p>>4,entry>>8);
            levels[i]=ok?CavePatchPositions::encode(offset,level):0;
        }
        simdgroup_barrier(mem_flags::mem_threadgroup|mem_flags::mem_device);
        if(lane) return;
        CavePatchPositions positions;
        positions.count=0;
        for(int i=0;i<columns;i++) if(levels[i]) positions.cells[positions.count++]=levels[i];
        positions.order(origin,0,positions.count,false);
        if(pool) {
            uint kept=0;
            for(uint k=0;k<positions.count;k++) {
                if(enclosed(origin+CavePatchPositions::decode(positions.cells[k]))) positions.cells[kept++]=positions.cells[k];
            }
            positions.count=kept;
            positions.order(origin,0,kept,false);
            for(uint k=0;k<kept;k++) {
                int3 at=origin+CavePatchPositions::decode(positions.cells[k]);
                land.set(land.region.index(at.xz),at.y,Water);
            }
        }
        for(uint k=0;k<positions.count;k++) {
            if(uniform01(rng)>=chance) continue;
            int3 at=origin+CavePatchPositions::decode(positions.cells[k]);
            int j=land.region.index(at.xz);
            if(step==1) hangingVine(j,at.y-1,true);
            else if(clay) dripleaf(j,at.y+int(!pool),pool);
            else mossPlant(j,at.y+1);
        }
    }
    void vine(int2 p,int j,int y) {
        const uchar faces[6]={Air,VineUp,VineN,VineS,VineW,VineE};
        for(int d=1;d<=5;d++) {
            int other=land.region.index(p+side_offset[d].xz);
            uint support=model(other,y+side_offset[d].y);
            if(!(model_flags[support]&(1u<<d))) continue;
            land.set(j,y,faces[d]);
            return;
        }
    }
};

__attribute__((noinline)) void cave_vegetation(thread Decoration &writer,int feature,thread DecorationRandom &rng,device Occupancy *cells,device atomic_int *emitters,uint lane,threadgroup ushort *levels,device const uint *bands) {
    PortalWriter land{writer.region,cells,emitters,false,false};
    LushCaves cave{land,rng};
    const int counts[7]={125,188,62,125,0,25,256};
    int step=feature==32 || feature==33?-1:1;
    int trial=0;
    for(;;) {
        int3 site=int3(0,-1024,0);
        if(!lane) while(trial<counts[feature-30]) {
            trial++;
            int x=int(rng.below(16));
            int z=int(rng.below(16));
            int y=int(rng.below(321))-64;
            if(!(bands[(x>>2)+(z&12)]&(1u<<((y+64)>>4)))) continue;
            int2 p=writer.origin+int2(x,z);
            int j=land.region.index(p);
            device const RegionColumn &source=land.region.read(j);
            int top=source.y+int(source.high);
            if(feature!=36 && y>top+(step<0?12:0)) continue;
            if(land.region.block(j,y)) continue;
            if(feature==36) {
                if(eligible(writer.rules,land.region.biome(p,y),feature)) cave.vine(p,j,y);
                continue;
            }
            // Only air is traversable. The first non-air cell, including the
            // twelfth step, must satisfy the feature's own target predicate.
            int level=y+step;
            uchar support=Air;
            for(int k=0;k<12;k++,level+=step) {
                support=land.region.block(j,level);
                if(support) break;
            }
            if(!support) continue;
            uint m=land.region.model(j,level,support);
            if(feature==31?!(feature_support[m]&64u):!(growth_flags[support]&1u)) continue;
            y=level-step;
            if(!eligible(writer.rules,land.region.biome(p,y),feature)) continue;
            if(feature==31) cave.hangingVine(j,y,false);
            else if(feature==35) {
                if(feature_support[m]&2u) land.set(j,y,SporeBlossom);
            } else {
                site=int3(p.x,y,p.y);
                break;
            }
        }
        if(feature==31 || feature>=35) return;
        site=simd_broadcast_first(site);
        if(site.y== -1024) return;
        cave.patch(site.xz,site.y,feature,lane,levels);
        simdgroup_barrier(mem_flags::mem_threadgroup|mem_flags::mem_device);
    }
}
