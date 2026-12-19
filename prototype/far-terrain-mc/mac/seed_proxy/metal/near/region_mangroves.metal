// The spread crown reaches seven blocks along a horizontal axis and two
// along the other. A trunk of height <=14 makes at most 13 branches.
// The 15x5 + 5x15 - 5x5 cross spans at most 21 layers, including the logs.
using MangroveCrown = OrderedTreePositions<3072,4096>;
constant int2 root_directions[]={int2(0,-1),int2(1,0),int2(0,1),int2(-1,0)};

struct Mangrove {
    thread Decoration &writer;
    thread DecorationRandom &rng;
    int3 trunk;
    int height;
    bool tall;

    uchar block(int3 p) const {
        return writer.region.block(writer.region.index(p.xz),p.y);
    }
    static bool rootSpace(uchar state) {
        return replaceable_by_tree(state) || state==Mud || state==MuddyRoots || state==MangroveRoots || state==WetRoots || state==MossCarpet || (state>=Propagule && state<WetMangroveLeaves) || state==Snow;
    }
    static bool trunkSpace(uchar state) {
        return (state!=Snow && rootSpace(state)) || state==MangroveLog || replaceable_by_tree(state);
    }
    static int3 step(int index) {
        int2 v=root_directions[index];
        return int3(v.x,0,v.y);
    }
    bool clear() const {
        int step=tall?3:2;
        for(int x=-2;x<=2;x++) for(int z=-2;z<=2;z++) {
            int j=writer.region.index(trunk.xz+int2(x,z));
            if(j<0) continue;
            device const RegionColumn &c=writer.region.read(j);
            int first=trunk.y+((x || z)?step:0);
            int stop=min(trunk.y+height+1,c.y+int(c.high));
            for(int y=first;y<=stop;y++) {
                uchar state=y>c.y?writer.region.cover(j,c,y-c.y-1):writer.region.block(j,y);
                if(!log_state(state) && !trunkSpace(state)) return false;
            }
        }
        return true;
    }
    // Depth-first traversal. Only widths 6..8 can produce a deferred
    // sibling. Do not publish any root until all four directions succeed.
    bool simulate(int3 side,thread short3 *roots,thread int &n) {
        int3 down=int3(0,-1,0);
        int4 pending[4];
        int depth=0;
        int count=0;
        int first=n;
        int3 d=side;
        for(;;) {
            int width=abs(d.x)+abs(d.z)-d.y;
            if(width>=6 && width<=8) {
                if(uniform01(rng)<.2f) pending[count++]=int4(d+side+down,depth);
                d+=down;
            } else if(width>8 || uniform01(rng)<.2f) d+=down;
            else d+=rng.bits(1)?side:down;
            while(!rootSpace(block(trunk+d))) {
                if(!count) {
                    roots[n++]=short3(side);
                    return true;
                }
                d=pending[--count].xyz;
                depth=pending[count].w;
            }
            if(n-first>=15 || ++depth==15) return false;
            roots[n++]=short3(d);
        }
    }
    bool roots(int base) {
        for(int y=base;y<trunk.y;y++) if(!rootSpace(block(int3(trunk.x,y,trunk.z)))) return false;
        short3 cells[65];
        cells[0]=short3(0,-1,0);
        int n=1;
        for(int dir=0;dir<4;dir++) if(!simulate(step(dir),cells,n)) return false;
        for(int i=0;i<n;i++) {
            int3 p=trunk+int3(cells[i]);
            int j=writer.region.index(p.xz);
            uchar old=writer.region.block(j,p.y);
            if(old==Mud || old==MuddyRoots) {
                writer.put(j,p.y,MuddyRoots,true);
            } else if(rootSpace(old)) {
                writer.put(j,p.y,contains_water(old)?WetRoots:MangroveRoots,true);
                if(uniform01(rng)<.5f && writer.region.block(j,p.y+1)==Air) writer.put(j,p.y+1,MossCarpet);
            }
        }
        return true;
    }

    // Shift the encoding origin by one so the signed reach is [-7,7].
    static ushort encode(int3 p) { return MangroveCrown::encode(p.xz+1,p.y+1); }
    static int3 delta(ushort p) { return MangroveCrown::decode(p)-1; }

    bool logAt(int3 d,thread MangroveCrown &crown) {
        if(!trunkSpace(block(trunk+d))) return false;
        if(!writer.put(writer.region.index(trunk.xz+d.xz),trunk.y+d.y,MangroveLog,true)) return false;
        ushort cell=encode(d);
        for(uint i=0;i<crown.count;i++) if(crown.cells[i]==cell) return true;
        crown.cells[crown.count++]=cell;
        return true;
    }
    int branches(thread MangroveCrown &crown,thread ushort *buds) {
        int count=0;
        for(int y=0;y<height;y++) {
            if(!logAt(int3(0,y,0),crown) || y==height-1 || uniform01(rng)>=.5f) continue;
            int3 side=step(rng.below(4));
            // Two uniform [0,1] length draws precede the step count.
            // Both branches have max(0,a-b-1) == 0.
            rng.below(2);
            rng.below(2);
            int countSteps=min(height,1+int(rng.below(tall?6:4)));
            int3 d=int3(0,y,0);
            for(int k=1;k<countSteps;k++) {
                d=side*k+int3(0,y+k,0);
                buds[count++]=encode(d);
                if(logAt(d,crown)) d.y++;
            }
            if(d.y-y>1) {
                buds[count++]=encode(d);
                buds[count++]=encode(d-int3(0,2,0));
            }
        }
        buds[count++]=encode(int3(0,height,0));
        return count;
    }
    bool placeLeaf(int j,int y) {
        if(j<0 || y< -64 || y>319) return false;
        device const RegionColumn &prior=writer.region.read(j);
        int d=y-prior.y;
        uchar old=d>0?writer.region.cover(j,prior,d-1):writer.region.block(j,y);
        if(!replaceable_by_tree(old)) return false;
        uchar leaf=contains_water(old)?WetMangroveLeaves:MangroveLeaves;
        // The leaf cannot break the propagule below. Replacing a vine or
        // one half of a tall plant still requires the tree's update queue.
        if(d<=0 || d>inline_cover || (prior.neighborUpdates&63u) || vine_state(old) || other_half(old)) return writer.put(j,y,leaf,true);
        device RegionColumn &c=writer.region.edit(j);
        c.cover[d-1]=leaf;
        c.high=max(c.high,ushort(d));
        c.motion=max(c.motion,ushort(d));
        return true;
    }
    // Cache only pure scatter positions, in their first occurrence order.
    // Every encounter still observes the current predecessor's block and
    // records any neighbor notifications in this writer's own snapshot.
    bool scatter(thread MangroveCrown &crown,thread const ushort *buds,int count,device SpreadCandidates *cache,ScatterGroup group) {
        ulong2 start=ulong2(rng.source.a,rng.source.b);
        uint unique=0;
        bool match=false;
        if(!group.lane && cache) {
            match=cache->unique && cache->count==uint(count) && all(cache->start==start);
            for(int k=0;match && k<count;k++) match=cache->buds[k]==buds[k];
        }
        if(simd_broadcast_first(uint(match))) {
            if(group.lane) return false;
            bool sameOrder=all(trunk==cache->trunk);
            for(uint k=0;k<cache->unique;k++) {
                uint entry=cache->cells[k];
                ushort code=ushort(entry&8191u);
                int3 p=trunk+delta(code);
                bool placed=placeLeaf(writer.region.index(p.xz),p.y);
                if(placed) crown.cells[crown.count++]=code;
                if(bool(entry&8192u)!=placed) {
                    sameOrder=false;
                    cache->cells[k]=entry^8192u;
                }
            }
            rng.source.a=cache->finish.x;
            rng.source.b=cache->finish.y;
            return sameOrder;
        }
        if(!group.lane && cache) {
            cache->start=start;
            cache->count=count;
            for(int k=0;k<count;k++) cache->buds[k]=buds[k];
        }
        if(!group.lane) for(int k=0;k<256;k++) crown.leaves[k]=0;
        uint size=70u*uint(count);
        for(uint first=0;first<size;first+=32*spread_batch) {
            uint batch=min(size-first,32*spread_batch);
            group.generate(rng,batch);
            if(!group.lane) for(uint k=0;k<batch;k++) {
                int3 d=delta(buds[(first+k)/70])+group.delta(k);
                // A spread attempt consumes its six coordinate draws even
                // when it repeats. Between logs and decorators only leaves
                // are written. A cell cannot change eligibility in that span.
                ushort code=encode(d);
                uint bit=1u<<(code>>8);
                if(crown.leaves[code&255]&bit) continue;
                crown.leaves[code&255]|=bit;
                int j=writer.region.index(trunk.xz+d.xz);
                int level=trunk.y+d.y;
                bool placed=placeLeaf(j,level);
                if(cache && unique<656) cache->cells[unique]=code|(placed?8192u:0u);
                ++unique;
                if(placed) crown.cells[crown.count++]=code;
            }
            simdgroup_barrier(mem_flags::mem_threadgroup);
        }
        if(group.lane) return false;
        if(cache) {
            cache->unique=unique<=656?unique:0;
            cache->finish=ulong2(rng.source.a,rng.source.b);
        }
        return false;
    }
    void decorate(thread MangroveCrown &crown,uint logs,device SpreadCandidates *cache,bool sameOrder) {
        // HashSet order depends on all accepted positions (not their
        // count) and the absolute trunk. No vine draw depends on a block
        // response. Re-evaluate its full run against the current world.
        if(!sameOrder) crown.order(trunk-1,logs,crown.count);
        bool record=cache && cache->unique;
        for(uint k=logs;k<crown.count;k++) {
            uint directions=0;
            if(sameOrder) {
                uint point=cache->cells[k-logs]>>14;
                crown.cells[k]=ushort(point&8191u);
                directions=point>>13;
            } else {
                for(uint d=0;d<4;d++) if(uniform01(rng)<.125f) directions|=1u<<d;
                if(record) {
                    uint point=crown.cells[k]|(directions<<13);
                    cache->cells[k-logs]=(cache->cells[k-logs]&16383u)|(point<<14);
                }
            }
            while(directions) {
                writer.extendVine(trunk+delta(crown.cells[k]),false,ctz(directions));
                directions&=directions-1;
            }
        }
        if(sameOrder) {
            rng.source.a=cache->afterVines.x;
            rng.source.b=cache->afterVines.y;
        } else if(record) {
            cache->trunk=trunk;
            cache->afterVines=ulong2(rng.source.a,rng.source.b);
        }
    }
    void growLeaves(thread MangroveCrown &crown,device SpreadCandidates *cache,ScatterGroup group) {
        ushort buds[92];
        int count=!group.lane?branches(crown,buds):0;
        count=simd_broadcast_first(count);
        uint logs=crown.count;
        bool sameOrder=scatter(crown,buds,count,cache,group);
        if(group.lane) return;
        decorate(crown,logs,cache,sameOrder);
        if(!crown.count) return;
        int minY=crown.count>logs?delta(crown.cells[logs]).y:-1;
        // Shuffle leaves alone. The crown occupancy array now serves as a
        // per-height blacklist for propagules within one neighboring column.
        for(uint i=crown.count;i>logs+1;i--) {
            uint k=logs+rng.below(i-logs);
            ushort v=crown.cells[k];
            crown.cells[k]=crown.cells[i-1];
            crown.cells[i-1]=v;
        }
        for(int k=0;k<256;k++) crown.leaves[k]=0;
        for(uint k=logs;k<crown.count;k++) {
            ushort code=crown.cells[k];
            rng.below(1);
            uint bit=1u<<(code>>8);
            if((crown.leaves[code&255]&bit) || uniform01(rng)>=.14f) continue;
            int3 p=trunk+delta(code);
            int j=writer.region.index(p.xz);
            if(writer.region.block(j,p.y-1) || writer.region.block(j,p.y-2)) continue;
            int2 center=int2(code&15,(code>>4)&15);
            for(int z=max(0,center.y-1);z<=min(15,center.y+1);z++)
                for(int x=max(0,center.x-1);x<=min(15,center.x+1);x++) crown.leaves[z*16+x]|=bit;
            writer.put(j,p.y-1,uchar(Propagule+rng.below(5)));
        }
        if(!logs || uniform01(rng)>=.01f) return;
        crown.order(trunk-1,0,logs);
        int first=delta(crown.cells[0]).y;
        int level=logs==crown.count?min(first+1+int(rng.below(3)),delta(crown.cells[logs-1]).y):max(first+1,minY-1);
        short2 choices[42];
        int n=0;
        for(uint k=0;k<logs;k++) {
            int3 d=delta(crown.cells[k]);
            if(d.y!=level) continue;
            for(int i=1;i<4;i++) choices[n++]=short2(d.xz+root_directions[i]);
        }
        for(int i=n;i>1;i--) {
            int k=int(rng.below(i));
            short2 v=choices[k];
            choices[k]=choices[i-1];
            choices[i-1]=v;
        }
        for(int i=0;i<n;i++) {
            int2 p=trunk.xz+int2(choices[i]);
            int y=trunk.y+level;
            int j=writer.region.index(p);
            if(writer.region.block(j,y) || writer.region.block(writer.region.index(p+int2(0,1)),y)) continue;
            writer.put(j,y,Hive);
            int bees=2+int(rng.below(2));
            for(int k=0;k<bees;k++) rng.below(599);
            break;
        }
    }
};

inline bool begin_mangrove(thread Mangrove &tree) {
    thread Decoration &writer=tree.writer;
    thread DecorationRandom &rng=tree.rng;
    int u=int(rng.below(16));
    int v=int(rng.below(16));
    int2 p=writer.origin+int2(u,v);
    int j=writer.region.index(p);
    device const RegionColumn &c=writer.region.read(j);
    int base=1+(c.motion?c.y+c.motion:c.oceanFloor);
    if(c.y+c.high+1-base>5 || !eligible(writer.rules,writer.region.biome(p,base),50)) return false;
    bool tall=uniform01(rng)<.85f;
    uchar substrate=writer.region.block(j,base-1);
    if(!sapling(substrate) && substrate!=Clay) return false;
    int height=(tall?4:2)+int(rng.below(2));
    height+=int(rng.below(tall?10:5));
    int level=base+(tall?3:1)+int(rng.below(tall?5:3));
    if(level+height+1>320) return false;
    tree.trunk=int3(p.x,level,p.y);
    tree.height=height;
    tree.tall=tall;
    return tree.clear() && tree.roots(base);
}

__attribute__((noinline)) void place_mangroves(thread Decoration &writer,thread DecorationRandom &rng,device SpreadCandidates *cache,ScatterGroup group) {
    for(int attempt=0;attempt<25;attempt++) {
        Mangrove tree{writer,rng,int3(0),0,false};
        bool placed=!group.lane && begin_mangrove(tree);
        if(!simd_broadcast_first(uint(placed))) continue;
        MangroveCrown crown;
        crown.count=0;
        tree.growLeaves(crown,cache?cache+attempt:nullptr,group);
        if(!group.lane) {
            writer.finishTree();
            writer.stats.y++;
        }
    }
}

// An oak can start two blocks below the current water surface. Its
// trailing vines can reach into the next mangrove writer and change
// the result of that writer's surface water depth filter.
__attribute__((noinline)) void swamp_oaks(thread Decoration &writer,thread DecorationRandom &rng) {
    int tries=2+int(rng.below(10)==9);
    for(int attempt=0;attempt<tries;attempt++) {
        int u=int(rng.below(16));
        int v=int(rng.below(16));
        int2 p=writer.origin+int2(u,v);
        int j=writer.region.index(p);
        device const RegionColumn &c=writer.region.read(j);
        int base=1+(c.motion?c.y+c.motion:c.oceanFloor);
        if(c.y+c.high+1-base>2 || !eligible(writer.rules,writer.region.biome(p,base),51)) continue;
        if(!sapling(writer.region.block(j,base-1))) continue;
        int h=5+int(rng.below(4));
        rng.below(1);
        if(base+h+1>320 || !writer.clear(p,base,0,0,h,false) || !writer.clear(p,base,1,1,h,false)) continue;
        writer.belowTrunk(j,base-1);
        for(int dy=0;dy<h;dy++) writer.put(j,base+dy,OakLog);
        // Four distinct rows of 5,5,7,7 blocks. Each cell is visited once.
        OrderedTreePositions<160,256> leaves;
        leaves.count=0;
        for(int dy=0;dy>=-3;dy--) {
            int r=2-dy/2;
            for(int x=-r;x<=r;x++) for(int z=-r;z<=r;z++) {
                if(abs(x)==r && abs(z)==r && (!rng.below(2) || dy==0)) continue;
                int2 d=int2(x,z);
                if(writer.put(writer.region.index(p+d),base+h+dy,OakLeaves)) leaves.append(d,h+dy);
            }
        }
        int3 origin=int3(p.x,base,p.y);
        leaves.order(origin,0,leaves.count);
        for(uint k=0;k<leaves.count;k++) writer.vines(origin+leaves.decode(leaves.cells[k]),false,.25f,rng);
        writer.finishTree();
        writer.stats.y++;
    }
}
