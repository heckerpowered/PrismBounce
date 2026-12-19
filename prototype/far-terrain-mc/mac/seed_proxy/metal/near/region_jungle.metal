// Three crown layers, up to eight branches and a double trunk.
using TreePositions = OrderedTreePositions<832,2048>;

inline bool bamboo_state(uchar s) { return s>=Bamboo && s<=BambooLarge; }
struct Jungle {
    Decoration writer;

    void stalk(int j,int y,uchar state) {
        device RegionColumn &c=writer.region.edit(j);
        int d=y-c.y;
        if(d<1 || y>319) { writer.stats.z++;return; }
        writer.region.setCover(j,c,d-1,state);
        c.high=max(c.high,ushort(d));
        c.motion=max(c.motion,ushort(d));
        c.trunk=max(c.trunk,ushort(d));
    }
    void plantBamboo(int2 p,int j,int y,float podzolChance,thread DecorationRandom &rng) {
        uchar b=writer.region.block(j,y-1);
        if(!trait(b,9)) return;
        int height=int(rng.below(12))+5;
        if(uniform01(rng)<podzolChance) {
            int r=1+int(rng.below(4));
            for(int dx=-r;dx<=r;dx++) for(int dz=-r;dz<=r;dz++) {
                if(dx*dx+dz*dz>r*r) continue;
                int t=writer.region.index(p+int2(dx,dz));
                if(t<0) continue;
                device const RegionColumn &below=writer.region.read(t);
                if(!below.high && trait(below.soil,10)) writer.region.edit(t).soil=Podzol;
            }
        }
        int top=y;
        for(int i=0;i<height && !writer.region.block(j,top);i++) stalk(j,top++,Bamboo);
        if(top-y>=3) {
            stalk(j,top,BambooLarge);
            stalk(j,top-1,BambooLarge);
            stalk(j,top-2,BambooSmall);
        }
    }
    __attribute__((noinline)) void bamboo(int f,float noise,thread DecorationRandom &rng) {
        int count=f==2?48+placement_count(noise,160):int(uniform01(rng)<.25f);
        for(int k=0;k<count;k++) {
            int x=int(rng.below(16));
            int z=int(rng.below(16));
            int2 p=writer.origin+int2(x,z);
            int j=writer.region.index(p);
            device const RegionColumn &c=writer.region.read(j);
            int y=f==2?c.y+1:writer.region.motionHeight(j,c);
            if(!eligible(writer.rules,writer.region.biome(p,y),f) || writer.region.block(j,y)) continue;
            plantBamboo(p,j,y,f==2?.2f:0.f,rng);
        }
    }
    int clearance(int2 p,int base,int height,int radius,bool ignoreVines) const {
        for(int k=0;k<=height+1;k++) {
            int r=k==0?max(0,radius-1):radius;
            for(int x=-r;x<=r;x++) for(int z=-r;z<=r;z++) {
                int j=writer.region.index(p+int2(x,z));
                if(j<0) return k-2;
                uchar b=writer.region.block(j,base+k);
                if(!ignoreVines && vine_state(b)) return k-2;
                if(!log_state(b) && !replaceable_by_tree(b)) return k-2;
            }
        }
        return height;
    }
    void bush(int2 p,int y,thread DecorationRandom &rng) {
        int j=writer.region.index(p);
        writer.belowTrunk(j,y-1);
        writer.put(j,y,JungleLog);
        for(int r=0;r<=2;r++) {
            for(int dx=-r;dx<=r;dx++) for(int dz=-r;dz<=r;dz++) {
                if(abs(dx)==r && abs(dz)==r && !rng.below(2)) continue;
                writer.put(writer.region.index(p+int2(dx,dz)),y+2-r,OakLeaves);
            }
        }
    }
    __attribute__((noinline)) void vines(int3 origin,thread TreePositions &positions,uint logs,bool mega,thread DecorationRandom &rng) {
        positions.order(origin,0,logs);
        positions.order(origin,logs,positions.count);
        if(!mega && uniform01(rng)<.2f && logs) {
            int2 around[4]={int2(0,1),int2(-1,0),int2(0,-1),int2(1,0)};
            int lowest=TreePositions::decode(positions.cells[0]).y;
            for(uint n=0;n<logs;n++) {
                int3 d=TreePositions::decode(positions.cells[n]);
                if(d.y-lowest>2) break;
                int3 p=origin+d;
                for(int k=0;k<4;k++) if(uniform01(rng)<=.25f) {
                    int j=writer.region.index(p.xz+around[k]);
                    if(j>=0 && !writer.region.block(j,p.y)) {
                        uint variant=4*rng.below(3)+k;
                        if(writer.put(j,p.y,Cocoa,false,true)) writer.region.setVariant(j,p.y,Cocoa,variant);
                    }
                }
            }
        }
        for(uint n=0;n<positions.count;n++) {
            int3 p=origin+TreePositions::decode(positions.cells[n]);
            // A trunk may already have been placed before a later leaf
            // severs the vine next to it. Replay the original edge set.
            if(writer.pendingCount) writer.noteSide(p.xz,p.y);
            writer.vines(p,n<logs,.25f,rng);
        }
    }
    __attribute__((noinline)) void tree(int2 p,int base,int height,bool mega,thread DecorationRandom &rng) {
        TreePositions positions;
        positions.count=0;
        for(int k=0;k<256;k++) positions.leaves[k]=0;
        int2 stem[4]={int2(0),int2(1,0),int2(1,1),int2(0,1)};
        for(int k=0;k<(mega?4:1);k++) {
            int2 d=int2(k&1,k>>1);
            if(writer.belowTrunk(writer.region.index(p+d),base-1)) positions.append(d,-1);
        }
        for(int h=0;h<height;h++) for(int k=0;k<(mega && h<height-1?4:1);k++)
            if(writer.put(writer.region.index(p+stem[k]),base+h,JungleLog)) positions.append(stem[k],h);
        int3 nodes[9];
        int count=1;
        nodes[0]=int3(0,height,0);
        if(mega) {
            for(int h=height-2-int(rng.below(4));h>height/2;h-=2+int(rng.below(4))) {
                float a=uniform01(rng)*(2.f*M_PI_F);
                float2 dir=float2(carve_sin(a,16384),carve_sin(a));
                int2 offset=0;
                for(int i=0;i<5;i++) {
                    offset=int2(1.5f+dir*float(i));
                    int y=h-3+i/2;
                    if(writer.put(writer.region.index(p+offset),base+y,JungleLog)) positions.append(offset,y);
                }
                nodes[count++]=int3(offset.x,h,offset.y);
            }
        }
        uint logs=positions.count;
        for(int k=0;k<count;k++) {
            bool wide=mega && k==0;
            int depth=!mega?3:wide?2:1+int(rng.below(2));
            for(int d=0;d<=depth;d++) {
                int r=mega?(wide?3:1)+d:1+d/2;
                for(int x=-r;x<=r+int(wide);x++) for(int z=-r;z<=r+int(wide);z++) {
                    int dx=min(abs(x),abs(x-int(wide))),dz=min(abs(z),abs(z-int(wide)));
                    if(mega) {
                        if(dx+dz>=7 || dx*dx+dz*dz>r*r) continue;
                    } else if(dx==r && dz==r && (!rng.below(2) || !d)) continue;
                    int2 off=nodes[k].xz+int2(x,z);
                    int y=nodes[k].y-d;
                    if(writer.put(writer.region.index(p+off),base+y,JungleLeaves)) positions.leaf(off,y);
                }
            }
        }
        vines(int3(p.x,base,p.y),positions,logs,mega,rng);
    }
    void grass(int2 p,int base,thread DecorationRandom &rng) {
        for(int k=0;k<32;k++) {
            int dx=writer.offset(rng,7),dy=writer.offset(rng,3),dz=writer.offset(rng,7);
            int j=writer.region.index(p+int2(dx,dz));
            if(j<0 || writer.region.block(j,base+dy)) continue;
            uchar ground=writer.region.block(j,base+dy-1);
            if(ground==Podzol) continue;
            uchar s=rng.below(4)<3?ShortGrass:Fern;
            if(sapling(ground)) writer.put(j,base+dy,s);
        }
    }
    __attribute__((noinline)) void trees(int f,thread DecorationRandom &rng) {
        bool bambooGrove=f==3;
        int count=(bambooGrove?30:f==4?2:50)+int(rng.below(10)==9);
        for(int k=0;k<count;k++) {
            int x=int(rng.below(16));
            int z=int(rng.below(16));
            int2 p=writer.origin+int2(x,z);
            int j=writer.region.index(p);
            device const RegionColumn &c=writer.region.read(j);
            int base=exposed_floor(writer.region,j,c);
            if(base<=-64 || !eligible(writer.rules,writer.region.biome(p,base),f)) continue;
            bool valid=sapling(base==c.y+1?c.soil:writer.region.block(j,base-1));
            bool fancy=uniform01(rng)<(bambooGrove?.05f:.1f);
            bool shrub=!fancy && uniform01(rng)<(bambooGrove?.15f:.5f);
            bool mega=!fancy && !shrub && f!=4 && uniform01(rng)<(bambooGrove?.7f:.33333334f);
            if(!fancy && !shrub && !mega) {
                if(bambooGrove) { grass(p,base,rng);continue; }
                if(uniform01(rng)<.0125f) {
                    if(valid) writer.fallenTree(p,base,JungleLog,false,rng);
                    continue;
                }
            }
            if(!valid) continue;
            int h=(fancy?3:shrub?1:mega?10:4)+int(rng.below(fancy?12:shrub?1:mega?3:9));
            h+=int(rng.below(mega?20:1));
            if(base+h+1>320) continue;
            int clipped=clearance(p,base,h,mega?2:shrub || fancy?0:1,fancy || !(shrub || mega));
            if(clipped<h && (!fancy || clipped<4)) continue;
            if(fancy) {
                Decoration::HiveSites sites(p,base,writer.belowTrunk(j,base-1));
                writer.fancy(p,base,clipped,rng,&sites);
            } else if(shrub) bush(p,base,rng);
            else tree(p,base,h,mega,rng);
            writer.finishTree();
            writer.stats.y++;
        }
    }
};

constant int jungle_order[]={1,2,3,4,5,6,7,8,9,10};
__attribute__((noinline)) void tropical_trees(thread Decoration &writer,ulong world,int2 chunk,device const uchar *perm,thread uint4 &mask) {
    Jungle jungle{writer};
    for(uint n=0;n<sizeof(jungle_order)/sizeof(int);n++) {
        int f=jungle_order[n];
        if(!(mask.x&(1u<<f))) continue;
        auto rng=grove_stream(world,chunk,9,f);
        if(f==2 || f==9) jungle.bamboo(f,placement_simplex(perm+256,chunk,5),rng);
        else if(f==6 || f==7) jungle.writer.plants(f,false,rng);
        else if(f==1 || f==5 || f==8) jungle.writer.trees(f,rng);
        else jungle.trees(f,rng);
        mask.x&=~(1u<<f);
    }
    writer.stats=jungle.writer.stats;
}

// Structure selection has already chosen the species. The position and
// stream belong to the jigsaw piece, so omit biome and selector draws.
__attribute__((noinline)) void camp_jungle(thread Decoration &writer,int3 p,int kind,thread DecorationRandom &rng) {
    Jungle jungle{writer};
    if(kind==CampBamboo) {
        int j=writer.region.index(p.xz);
        if(!writer.region.block(j,p.y)) jungle.plantBamboo(p.xz,j,p.y,0.f,rng);
    } else {
        bool mega=kind==MegaJungleTree;
        int height=(mega?10:4)+int(rng.below(mega?3:9));
        height+=int(rng.below(mega?20:1));
        if(p.y+height+1>320 || jungle.clearance(p.xz,p.y,height,mega?2:1,!mega)<height) return;
        jungle.tree(p.xz,p.y,height,mega,rng);
        jungle.writer.finishTree();
    }
    writer.stats=jungle.writer.stats;
}
