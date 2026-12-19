// These plants keep the fluid volume. OCEAN_FLOOR is the last motion-blocking
// solid, whereas the replacement predicate requires the actual water block.
// Repeated draws of a candidate can therefore change the random stream.
struct AquaticPlants {
    FeatureRegion region;
    device const BiomeRule *rules;
    int2 origin;

    int start(int2 p,int j,int feature) const {
        if(j<0) return -65;
        device const RegionColumn &c=region.read(j);
        int y=(c.trunk ? c.y+c.trunk : c.oceanFloor)+1;
        if(y<=-64 || y>c.y || region.block(j,y)!=Water) return -65;
        return eligible(rules,region.biome(p,y),feature) ? y : -65;
    }
    bool support(int j,int y) const {
        uchar floor=region.block(j,y-1);
        if(!floor || floor==MagmaBlock) return false;
        // A waterlogged top slab and a fence have different support shapes.
        return sturdy_top[region.model(j,y-1,floor)]!=0;
    }
    void replace(int j,int y,uchar state) const {
        device RegionColumn &c=region.edit(j);
        int depth=c.y-y;
        if(!depth) c.soil=state;
        else if(depth<32) c.strata[depth-1]=state;
        else region.plantBelow(j,y,state);
    }
    int2 patchPosition(int2 center,thread DecorationRandom &rng) const {
        // A zero-width trapezoid also consumes two nextInt(1) calls.
        int x=int(rng.below(8));
        x-=int(rng.below(8));
        rng.below(1);rng.below(1);
        int z=int(rng.below(8));
        z-=int(rng.below(8));
        return center+int2(x,z);
    }
    void pickles(thread PortalWriter &writer,thread DecorationRandom &rng) const {
        if(uniform01(rng)>=1.f/16.f) return;
        int u=int(rng.below(16));
        int v=int(rng.below(16));
        int2 center=origin+int2(u,v);
        for(int n=0;n<20;n++) {
            int2 p=patchPosition(center,rng);
            int j=region.index(p);
            int y=start(p,j,101);
            if(y< -64) continue;
            uint variant=rng.below(4);
            uchar below=region.block(j,y-1);
            if(!(feature_support[region.model(j,y-1,below)]&1)) continue;
            writer.set(j,y,SeaPickle);
            region.setVariant(j,y,SeaPickle,variant);
        }
    }
    void grass(int feature,thread DecorationRandom &rng) const {
        int count=feature==90?64:feature==100 || feature==102?80:feature==106?32:feature==107?40:48;
        uint chance=feature==90?60:feature==93?40:feature==102 || feature==105 || feature==107?80:30;
        int u=int(rng.below(16));
        int v=int(rng.below(16));
        int2 center=origin+int2(u,v);
        for(int k=0;k<count;k++) {
            int2 p=patchPosition(center,rng);
            int j=region.index(p);
            int y=start(p,j,feature);
            if(y< -64) continue;
            bool tall=rng.below(100)<chance;
            if((tall && region.block(j,y+1)!=Water) || !support(j,y)) continue;
            replace(j,y,tall?TallSeagrass:Seagrass);
            if(tall) replace(j,y+1,SeaUpper);
        }
    }
    void kelp(int feature,float noise,thread DecorationRandom &rng) const {
        int count=placement_count(noise,feature==103?80:120);
        for(int k=0;k<count;k++) {
            int x=int(rng.below(16));
            int z=int(rng.below(16));
            int2 p=origin+int2(x,z);
            int j=region.index(p);
            int y=start(p,j,feature);
            if(y< -64 || region.block(j,y+1)!=Water || !support(j,y)) continue;
            int length=1+int(rng.below(10));
            // BlockColumn checks the next position, starting one above
            // the origin. Truncating the stalk preserves the single tip.
            int n=0;
            while(n<length && region.block(j,y+n+1)==Water && region.block(j,y+n+2)==Water) n++;
            if(!n) continue;
            for(int h=0;h<n-1;h++) replace(j,y+h,KelpPlant);
            rng.below(4); // age 20..23
            replace(j,y+n-1,Kelp);
        }
    }
    bool waterfront(int2 p,int y) const {
        for(int side=0;side<4;side++) {
            int2 step=side<2?int2(1-2*side,0):int2(0,5-2*side);
            if(contains_water(region.block(region.index(p+step),y))) return true;
        }
        return false;
    }

    __attribute__((noinline)) void riverside(thread Decoration &writer,int f,thread DecorationRandom &rng) const {
        bool cane=f==78 || f==79 || f==81 || f==91;
        int count=f==89?3:f==92?2:1;
        int chance=f==79?5:f==81?3:f==88?8:f==91?6:1;
        for(int k=0;k<count;k++) {
            if(chance>1 && uniform01(rng)>=1.f/chance) continue;
            int x=int(rng.below(16));
            int z=int(rng.below(16));
            int2 p=origin+int2(x,z);
            int j=region.index(p);
            device const RegionColumn &c=region.read(j);
            int y=region.motionHeight(j,c,f==92);
            if(!eligible(rules,region.biome(p,y),f)) continue;
            if((f==89 || f==92) && (region.block(j,y) || !sapling(region.block(j,y-1)) || !waterfront(p,y-1))) continue;
            for(int n=0;n<20;n++) {
                int dx=writer.offset(rng,4);
                int dy=writer.offset(rng,cane?0:3);
                int dz=writer.offset(rng,4);
                int2 q=p+int2(dx,dz);
                int t=region.index(q);
                if(t<0 || region.block(t,y+dy)) continue;
                uchar below=region.block(t,y+dy-1);
                if(!cane) {
                    if(sapling(below)) writer.put(t,y+dy,FireflyBush);
                    continue;
                }
                if((below!=SugarCane && !trait(below,8)) || !waterfront(q,y-1)) continue;
                int height=2+int(rng.below(1+rng.below(3)));
                for(int i=0;i<height && !region.block(t,y+1+i);i++) writer.put(t,y+i,SugarCane);
            }
        }
    }

    __attribute__((noinline)) void vines(thread Decoration &writer,thread DecorationRandom &rng) const {
        // The first supporting neighbor wins, in Direction.values() order.
        const int3 delta[5]={int3(0,1,0),int3(0,0,-1),int3(0,0,1),int3(-1,0,0),int3(1,0,0)};
        const uchar state[5]={VineUp,VineN,VineS,VineW,VineE};
        for(int k=0;k<127;k++) {
            int x=int(rng.below(16));
            int z=int(rng.below(16));
            int y=64+int(rng.below(37));
            int2 p=origin+int2(x,z);
            int j=region.index(p);
            if(!eligible(rules,region.biome(p,y),94) || region.block(j,y)) continue;
            for(int i=0;i<5;i++) {
                int t=region.index(p+delta[i].xz);
                int supportY=y+delta[i].y;
                uint support=region.model(t,supportY,region.block(t,supportY));
                if(!(model_flags[support]&(1u<<(i+1)))) continue;
                writer.put(j,y,state[i]);
                break;
            }
        }
    }

    void fruit(thread Decoration &writer,int f,thread DecorationRandom &rng) const {
        bool berry=f>=97;
        int chance=f==95?64:f==96?6:f==97?32:384;
        if(uniform01(rng)>=1.f/chance) return;
        int x=int(rng.below(16));
        int z=int(rng.below(16));
        int2 p=origin+int2(x,z);
        int j=region.index(p);
        device const RegionColumn &c=region.read(j);
        int y=berry?c.y+1:region.motionHeight(j,c);
        if(!eligible(rules,region.biome(p,y),f)) return;
        for(int k=0;k<(berry?96:64);k++) {
            int dx=writer.offset(rng,7);
            int dy=writer.offset(rng,3);
            int dz=writer.offset(rng,7);
            int t=region.index(p+int2(dx,dz));
            if(t<0 || region.block(t,y+dy-1)!=Grass) continue;
            uchar old=region.block(t,y+dy);
            if(berry?old!=Air:(!trait(old,11) || contains_water(old) || old==Lava)) continue;
            writer.put(t,y+dy,berry?BerryBush:Melon);
        }
    }
};
constant int aquatic_order[]={78,79,80,81,82,83,84,85,86,87,88,89,90,91,92,93,94,95,96,97,98,99,100,101,102,103,104,105,106,107,108};

__attribute__((noinline)) void riverside_plants(thread Decoration &writer,ulong world,int2 chunk,device const uchar *perm,thread uint4 &mask,device Occupancy *cells,device atomic_int *emitters) {
    FeatureRegion view=writer.region;
    device const BiomeRule *rules=writer.rules;
    AquaticPlants plants{view,rules,chunk*16};
    for(uint k=0;k<sizeof(aquatic_order)/sizeof(int);k++) {
        int f=aquatic_order[k];
        if(!(mask[f>>5]&(1u<<(f&31)))) continue;
        mask[f>>5]&=~(1u<<(f&31));
        auto rng=grove_stream(world,chunk,9,f);
        if(f==82) {
            int x=int(rng.below(16)),z=int(rng.below(16));
            int2 p=chunk*16+int2(x,z);
            int j=view.index(p);
            int y=view.motionHeight(j,view.read(j));
            if(eligible(rules,view.biome(p,y),f)) writer.mushroom(p,y,rng.bits(1),rng);
        } else if(f==86 || f==87) {
            if(uniform01(rng)>=1.f/(f==86?6.f:13.f)) continue;
            int x=int(rng.below(16)),z=int(rng.below(16));
            int2 p=chunk*16+int2(x,z);
            int j=view.index(p);
            int y=view.motionHeight(j,view.read(j));
            if(eligible(rules,view.biome(p,y),f)) cactus_patch(writer,int3(p.x,y,p.y),rng);
        } else if(f==80 || (f>=83 && f<=85)) writer.plants(f,false,rng);
        else if(f<90 || f==91 || f==92) plants.riverside(writer,f,rng);
        else if(f==94) plants.vines(writer,rng);
        else if(f>=95 && f<=98) plants.fruit(writer,f,rng);
        else if(f==99 || f==101) {
            PortalWriter reef{view,cells,emitters,false,false};
            if(f==99) warm_reefs(reef,rules,plants.origin,placement_simplex(perm+256,chunk,25),rng);
            else plants.pickles(reef,rng);
        }
        else if(f==103 || f==108) plants.kelp(f,placement_simplex(perm+256,chunk,5),rng);
        else plants.grass(f,rng);
    }
    writer.finishTree();
}
