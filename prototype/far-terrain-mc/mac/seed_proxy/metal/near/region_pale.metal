// A vegetation patch visits a HashSet directly, unlike the height-sorted
// log and leaf lists. Its 11 x 11 footprint excludes the four corners.
using MossPositions=OrderedTreePositions<128,256>;

inline bool moss_replaceable(uchar block) {
    return block==Stone || block==Diorite || block==Granite || block==Andesite || block==Tuff || block==Deepslate ||
           block==Dirt || block==CoarseDirt || block==RootedDirt || block==Mud || block==MuddyRoots ||
           block==Grass || block==SnowGrass || block==Podzol || block==Mycelium || block==MossBlock || block==PaleMoss;
}

// Only sides supported on both levels participate in the topper draw.
// Skipping the draw for an unsupported side preserves all later carpets.
inline void moss_carpet(thread Decoration &tree,int2 p,int j,int y) {
    if(!tree.put(j,y,PaleCarpet)) return;
    uchar above=tree.region.block(j,y+1);
    bool replaceable=above!=PaleCarpet && trait(above,11);
    uint bottom=0,topper=0,scale=1;
    int sides[]={2,5,3,4};
    for(int k=0;k<4;k++,scale*=3) {
        int face=sides[k];
        int other=tree.region.index(p+side_offset[face].xz);
        if(other<0) continue;
        uint low=tree.region.model(other,y,tree.region.block(other,y));
        if(!(model_flags[low]&(1u<<face))) continue;
        bottom+=scale;
        if(!replaceable) continue;
        uint high=tree.region.model(other,y+1,tree.region.block(other,y+1));
        if((model_flags[high]&(1u<<face)) && (tree.regionRandom.next()&1ul)) {
            topper|=1u<<k;
            bottom+=scale;
        }
    }
    if(bottom) tree.region.setVariant(j,y,PaleCarpet,bottom);
    if(topper && tree.put(j,y+1,PaleCarpet,true)) tree.region.setVariant(j,y+1,PaleCarpet,80+topper);
}

__attribute__((noinline)) void pale_patch(thread Decoration &tree,int2 p,int base,thread DecorationRandom &rng) {
    int rx=3+int(rng.below(3));
    int rz=3+int(rng.below(3));
    MossPositions ground;
    ground.count=0;
    int3 origin=int3(p.x,base-6,p.y);
    for(int x=-rx;x<=rx;x++) for(int z=-rz;z<=rz;z++) {
        bool outerX=abs(x)==rx,outerZ=abs(z)==rz;
        if(outerX && outerZ) continue;
        if((outerX || outerZ) && uniform01(rng)>.75f) continue;
        int j=tree.region.index(p+int2(x,z));
        if(j<0) continue;
        int y=base;
        for(int k=0;k<5 && !tree.region.block(j,y);k++) y--;
        for(int k=0;k<5 && tree.region.block(j,y);k++) y++;
        uchar b=tree.region.block(j,y-1);
        // A later chunk's ore attempt sees this patch and fails the
        // stone predicate. Its precomputed gravel must not block the moss.
        if(ore_substrate(b)) {
            uint key=tree.region.world.subsurface.minerals.find(j,y-1);
            if(later_ore(j,key,tree.origin>>4,p+int2(x,z)) && mineral_state(key)==b) b=Stone;
        }
        if(tree.region.block(j,y) || !moss_replaceable(b) || !sturdy_top[tree.region.model(j,y-1,b)]) continue;
        if(b!=PaleMoss) tree.put(j,y-1,PaleMoss,true);
        ground.append(int2(x,z),y-1-origin.y);
    }
    ground.order(origin,0,ground.count,false);
    for(uint k=0;k<ground.count;k++) {
        if(uniform01(rng)>=.3f) continue;
        int3 at=origin+MossPositions::decode(ground.cells[k]);
        int j=tree.region.index(at.xz);
        uint choice=rng.below(60);
        if(choice<25) moss_carpet(tree,at.xz,j,at.y+1);
        else if(choice<50) tree.put(j,at.y+1,ShortGrass);
        else if(!tree.region.block(j,at.y+2) && tree.put(j,at.y+1,TallGrass)) tree.put(j,at.y+2,TallUpper);
    }
}

// The shuffled copy chooses a patch origin. The hanger passes still use
// the unshuffled context. A failed placement must consume the same draws.
__attribute__((noinline)) void pale_decorators(thread Decoration &tree,int2 p,int base,thread OakPositions &positions,uint logs,bool heart,thread DecorationRandom &rng) {
    if(!logs) return;
    int3 origin=int3(p.x,base,p.y);
    positions.order(origin,0,logs);
    positions.order(origin,logs,positions.count);
    ushort shuffled[88];
    for(uint k=0;k<logs;k++) shuffled[k]=positions.cells[k];
    for(uint n=logs;n>1;n--) {
        uint k=rng.below(n);
        ushort v=shuffled[n-1];
        shuffled[n-1]=shuffled[k];
        shuffled[k]=v;
    }
    int3 lowest=OakPositions::decode(shuffled[0]);
    for(uint k=1;k<logs;k++) {
        int3 q=OakPositions::decode(shuffled[k]);
        if(q.y<lowest.y) lowest=q;
    }
    if(uniform01(rng)<.8f) pale_patch(tree,p+lowest.xz,base+lowest.y+1,rng);
    for(uint k=0;k<positions.count;k++) {
        if(uniform01(rng)>=(k<logs?.4f:.15f)) continue;
        int3 at=origin+OakPositions::decode(positions.cells[k]);
        int j=tree.region.index(at.xz),y=at.y-1;
        if(tree.region.block(j,y)) continue;
        while(y> -64 && !tree.region.block(j,y-1) && uniform01(rng)>=.5f) {
            tree.put(j,y,MossStrand);
            y--;
        }
        tree.put(j,y,MossTip);
    }
    if(!heart) return;
    uniform01(rng);
    for(uint n=logs;n>1;n--) {
        uint k=rng.below(n);
        ushort value=positions.cells[n-1];
        positions.cells[n-1]=positions.cells[k];
        positions.cells[k]=value;
    }
    for(uint k=0;k<logs;k++) {
        int3 q=origin+OakPositions::decode(positions.cells[k]);
        bool surrounded=true;
        for(int face=0;face<6;face++) {
            int3 neighbor=q+side_offset[face];
            if(!log_state(tree.region.block(tree.region.index(neighbor.xz),neighbor.y))) {
                surrounded=false;
                break;
            }
        }
        if(surrounded) {
            tree.put(tree.region.index(q.xz),q.y,CreakingHeart,true);
            break;
        }
    }
}
