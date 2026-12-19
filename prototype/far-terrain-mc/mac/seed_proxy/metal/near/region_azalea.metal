// RootSystemFeature starts in a cave. Its biome filter applies to the
// scanned ceiling offset, not to the eventual site of the trunk.
struct Azalea {
    thread Decoration &writer;
    thread DecorationRandom &rng;

    int3 spread(int3 p) const {
        int dx=writer.offset(rng,2);
        int dy=writer.offset(rng,1);
        int dz=writer.offset(rng,2);
        return p+int3(dx,dy,dz);
    }
    void roots(int2 p,int originY,int base) const {
        for(int y=originY;y<base-1;y++) {
            for(int i=0;i<20;i++) {
                int dx=writer.offset(rng,2);
                int dz=writer.offset(rng,2);
                int j=writer.region.index(p+int2(dx,dz));
                if(growth_flags[writer.region.block(j,y)]&4u) writer.put(j,y,RootedDirt,true);
            }
        }
        for(int i=0;i<20;i++) {
            int3 q=spread(int3(p.x,originY,p.y));
            int j=writer.region.index(q.xz);
            if(!writer.region.block(j,q.y) && trait(writer.region.block(j,q.y+1),1)) writer.put(j,q.y,HangingRoots);
        }
    }
    bool tree(int2 p,int base) const {
        int height=4+int(rng.below(3));
        rng.below(1);
        if(base+height+1>320 || vine_state(writer.region.block(writer.region.index(p),base)) || !writer.clear(p,base,1,1,height,false)) return false;
        int2 directions[4]={int2(0,-1),int2(1,0),int2(0,1),int2(-1,0)};
        int2 side=directions[rng.below(4)];
        // The azalea has an unconditional rooted dirt provider.
        writer.put(writer.region.index(p),base-1,RootedDirt,true);
        int3 attachments[6];
        int count=0;
        for(int i=0;i<height;i++) {
            if(i+1>=height-1+int(rng.below(2))) p+=side;
            writer.put(writer.region.index(p),base+i,OakLog);
            if(i>=3) attachments[count++]=int3(p.x,base+i,p.y);
        }
        int bend=1+int(rng.below(2));
        for(int i=0;i<=bend;i++) {
            writer.put(writer.region.index(p),base+height,OakLog);
            attachments[count++]=int3(p.x,base+height,p.y);
            p+=side;
        }
        for(int i=0;i<count;i++) {
            for(int k=0;k<50;k++) {
                int3 q=spread(attachments[i]);
                int j=writer.region.index(q.xz);
                if(!replaceable_by_tree(writer.region.block(j,q.y))) continue;
                writer.put(j,q.y,rng.below(4)<3?AzaleaLeaves:FloweringAzaleaLeaves);
            }
        }
        writer.finishTree();
        writer.stats.y++;
        return true;
    }
    void place(int2 p,int start) const {
        int j=writer.region.index(p);
        if(writer.region.block(j,start)) return;
        int ceiling=start+1;
        while(ceiling<=start+12 && !writer.region.block(j,ceiling)) ceiling++;
        if(ceiling>start+12 || !(growth_flags[writer.region.block(j,ceiling)]&1u)) return;
        int originY=ceiling-1;
        if(!eligible(writer.rules,writer.region.biome(p,originY),34)) return;
        device const RegionColumn &c=writer.region.read(j);
        int stop=min(originY+100,c.y+int(c.high)+1);
        for(int base=ceiling;base<=stop;base++) {
            uchar below=writer.region.block(j,base-1);
            if(!(growth_flags[below]&2u) || !replaceable_by_tree(writer.region.block(j,base))) continue;
            uchar above=writer.region.block(j,base+1);
            if((above && !contains_water(above)) || writer.region.block(j,base+2) || writer.region.block(j,base+3)) continue;
            if(!(growth_flags[below]&1u) || below==Lava) return;
            if(!tree(p,base)) continue;
            roots(p,originY,base);
            return;
        }
    }
};

__attribute__((noinline)) void rooted_azaleas(thread Decoration &writer,thread DecorationRandom &rng) {
    Azalea feature{writer,rng};
    int attempts=1+int(rng.below(2));
    for(int k=0;k<attempts;k++) {
        int u=int(rng.below(16));
        int v=int(rng.below(16));
        int y=-64+int(rng.below(321));
        feature.place(writer.origin+int2(u,v),y);
    }
}
