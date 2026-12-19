inline bool eligible(device const BiomeRule *rules,int biome,int f) {
    return (rules[biome].features[f>>5]>>(f&31))&1;
}
inline float uniform01(thread DecorationRandom &random) { return float(random.bits(24))*0x1p-24f; }
// The first six bits are faces in Direction.values() order. The rest are
// per-state placement and height predicates from the stock registry.
inline bool trait(uchar state,int bit) { return (placement_flags[state] & (1u<<bit))!=0; }
inline bool replaceable_by_tree(uchar state) { return trait(state,6); }
inline bool sapling(uchar state) { return trait(state,7); }
inline bool log_state(uchar state) { return trait(state,13); }
inline bool leaf_state(uchar state) { return trait(state,14); }
inline bool vine_state(uchar state) { return (state>=VineE && state<=VineN) || state==VineUp; }
// SurfaceWaterDepthFilter(0) compares the two live heightmaps.
// The storage origin stays fixed when a lake removes the original soil.
// A dry floor several blocks below it still runs the tree selector.
inline int exposed_floor(thread const FeatureRegion &region,int j,device const RegionColumn &c) {
    if(c.high) return c.high==c.motion?c.y+c.high+1:-65;
    if(c.soil) return trait(c.soil,15)?c.y+1:-65;
    for(int y=c.y-1;y>=-64;y--) {
        uchar s=region.block(j,y);
        if(s) return trait(s,15)?y+1:-65;
    }
    return -65;
}

inline bool needs_vegetation_support(uchar s) {
    if(s>=ShortGrass && s<=LargeFern) return true;
    if(s>=Dandelion && s<=Daisy) return true;
    if(s>=Lily && s<=WhiteTulip) return true;
    if(s==Wildflowers || s==PinkPetals || s==RedShrub) return true;
    return s==Lilac || s==Rose || s==Peony || s==Sunflower || s==BerryBush || s==FireflyBush || s==ClosedEyeblossom || s==BlueOrchid;
}

inline uchar other_half(uchar state) {
    if(state==Sunflower || state==SunflowerUpper) return state==Sunflower?SunflowerUpper:Sunflower;
    if(state==TallGrass || state==LargeFern) return state==TallGrass?TallUpper:FernUpper;
    if(state==TallUpper || state==FernUpper) return state==TallUpper?TallGrass:LargeFern;
    if(state>=Lilac && state<Lily) return uchar(Lilac+((state-Lilac)^1));
    return Air;
}

// A double trunk has at most 88 log writes. Main and branch crowns
// occupy two shared layers plus the smaller top and tip.
using OakPositions=OrderedTreePositions<384,512>;
struct Decoration;
void poplar_shelves(thread Decoration &writer,thread DecorationRandom &rng,thread const int3 *logs,int count);
void dappled_tree(thread Decoration &writer,int2 p,int base,bool valid,thread DecorationRandom &rng);
void pale_decorators(thread Decoration &tree,int2 p,int base,thread OakPositions &positions,uint logs,bool heart,thread DecorationRandom &rng);
void pale_patch(thread Decoration &tree,int2 p,int base,thread DecorationRandom &rng);

struct Decoration {
    FeatureRegion region;
    device const BiomeRule *rules;
    int2 origin;
    uint4 stats;
    Flowers flowers;

    // TreeFeature updates neighbors after its decorators. A broken double
    // plant still blocks this tree's litter, but not the following tree's.
    uint pendingCount;
    uint2 broken[128];
    Rng regionRandom{1ul,1ul};

    // TreeFeature notifies adjacent cells only after placing decorations.
    // A hanging vine can survive a severed strand on a new support face.
    bool vineSupported(int j,int y,uchar state) const {
        if(state!=VineUp && region.block(j,y+1)==state) return true;
        int face=state==VineUp?1:5-int(state-VineE);
        int2 p=region.history.chunks[j>>8]*16+int2(j&15,(j>>4)&15);
        int other=region.index(p+side_offset[face].xz);
        int level=y+side_offset[face].y;
        uint support=region.model(other,level,region.block(other,level));
        return (model_flags[support]&(1u<<(state==VineUp?0:face)))!=0;
    }
    // Face updates run in Z, Y, X order. Breaking the attachment above
    // (Y) can only expose the next lower vine to a subsequent X update.
    // World generation does not issue a recursive neighbor update here.
    void noteSide(int2 p,int y) {
        for(uint k=0;k<pendingCount;k++) {
            uint2 entry=broken[k];
            if(!vine_state(uchar(entry.y))) continue;
            int j=int(entry.x);
            int2 other=region.history.chunks[j>>8]*16+int2(j&15,(j>>4)&15);
            if(p.y!=other.y || abs(p.x-other.x)!=1) continue;
            int offset=region.read(j).y+int((entry.y>>8)&511)-y;
            if(offset==0) broken[k].y|=1u<<17;
        }
    }
    void markBroken(int j,int pos,uchar state) {
        if(pendingCount>=128) { stats.z++;return; }
        broken[pendingCount++]=uint2(j,(uint(pos)<<8)|uint(state));
    }
    void finishTree() {
        for(uint k=0;k<pendingCount;k++) {
            uint2 entry=broken[k];
            int j=int(entry.x),pos=int((entry.y>>8)&511u);
            uchar old=uchar(entry.y);
            device RegionColumn &c=region.edit(j);
            if(region.cover(j,c,pos)!=old) continue;
            if(old>=Propagule && old<WetMangroveLeaves) {
                uchar above=region.cover(j,c,pos+1);
                if(above==MangroveLeaves || above==WetMangroveLeaves) continue;
            }
            if(vine_state(old) && vineSupported(j,c.y+1+pos,old)) continue;
            if(!pos && (c.neighborUpdates&64u) && !sapling(c.soil) && needs_vegetation_support(old)) {
                uchar upper=other_half(old);
                if(upper && region.cover(j,c,1)==upper) region.setCover(j,c,1,Air);
            }
            region.setCover(j,c,pos,Air);
            if(vine_state(old) && pos) {
                // TreeFeature does not recursively notify the whole
                // hanging strand. A later tree touching its new tip does.
                int tip=pos-1;
                uchar below=region.cover(j,c,tip);
                if((entry.y>>17) && vine_state(below) && !vineSupported(j,c.y+pos,below)) {
                    region.setCover(j,c,tip--,Air);
                    below=region.cover(j,c,tip);
                }
                if(vine_state(below) && !vineSupported(j,c.y+tip+1,below)) indexNeighborUpdates(j);
            }
            while(c.high && !region.cover(j,c,c.high-1)) c.high--;
        }
        pendingCount=0;
    }

    // A fallen-log mushroom or detached vine needs a survival check
    // when a later tree touches its faces. Index the six directions in
    // column history to avoid six unconditional reads for every leaf.
    __attribute__((noinline)) void indexNeighborUpdates(int j) {
        int2 p=region.history.chunks[j>>8]*16+int2(j&15,(j>>4)&15);
        region.edit(j).neighborUpdates|=3;
        for(int face=2;face<6;face++) {
            int adj=region.index(p-side_offset[face].xz);
            if(adj>=0) region.edit(adj).neighborUpdates|=uchar(1u<<face);
        }
    }
    __attribute__((noinline)) void touchNeighbors(int j,int y,uint faces) {
        int2 p=region.history.chunks[j>>8]*16+int2(j&15,(j>>4)&15);
        for(;faces;faces&=faces-1) {
            int3 d=side_offset[ctz(faces)];
            int adj=region.index(p+d.xz);
            if(adj<0) continue;
            device const RegionColumn &c=region.read(adj);
            int pos=y+d.y-c.y-1;
            uchar state=region.cover(adj,c,pos);
            if(vine_state(state)) {
                if(!vineSupported(adj,y+d.y,state)) markBroken(adj,pos,state);
                continue;
            }
            // A disk can remove the substrate while leaving the plant
            // alive until light initialization. An intervening tree edge
            // must already see and update the unsupported plant.
            if(!pos && (c.neighborUpdates&64u) && needs_vegetation_support(state) && !sapling(c.soil)) {
                markBroken(adj,pos,state);
                continue;
            }
            if(state!=RedMushroom && state!=BrownMushroom) continue;
            if(pos<=0 || !log_state(region.cover(adj,c,pos-1))) continue;
            markBroken(adj,pos,state);
        }
    }
    __attribute__((noinline)) bool put(int j,int y,uchar s,bool replace=false,bool treeDecoration=false) {
        if(j<0) return false;
        if(y< -64 || y>319) return false;
        device const RegionColumn &prior=region.read(j);
        int dy=y-prior.y;
        uchar old=dy>0?region.cover(j,prior,dy-1):region.block(j,y);
        bool wood=log_state(s), leaf=leaf_state(s);
        bool solid=s==BlueIce || s==PackedIce || s==Cactus || s==RootedDirt || s==CreakingHeart || s==PaleMoss || s==MangroveRoots || s==MuddyRoots || s==WetRoots || s==Hive || s==Pumpkin || s==Melon || s==Dirt || (s>=RedCap && s<=MushroomStem);
        bool litterOnVine=vine_state(old) && s==Litter;
        if(!replace && old && !litterOnVine && !(s==Melon && trait(old,11))) {
            if(!(wood || leaf || (s>=RedCap && s<=MushroomStem))) return false;
            if(!replaceable_by_tree(old)) return false;
        }
        device RegionColumn &c=region.edit(j);
        // Branches can cross into a hollow column underneath an overhang.
        // Keep the real column top, even when this block blocks motion.
        if(dy<=0) {
            // Submerged roots raise OCEAN_FLOOR even when the top water
            // cell and the original OCEAN_FLOOR_WG stay unchanged.
            if(trait(s,15)) c.oceanFloor=max(c.oceanFloor,short(y));
            if(dy<=-32 && s==RootedDirt) {
                if(region.history.tile>=0) region.history.store(j,y,s,true);
                else publish_structure_material(region.world.subsurface.minerals,j,y,s);
            } else if(dy<=-32) region.plantBelow(j,y,s);
            else {
                if(!dy) c.soil=s;
                else c.strata[-dy-1]=s;
                c.rock|=1u<<-dy;
                c.wet&=~(1u<<-dy);
            }
            return true;
        }
        // Only the vines placed by a tree participate in its edge updates.
        // VinesFeature sets a single block without notifying a hanging
        // strand below it. A new vine can have a different attachment.
        if((c.neighborUpdates&63u) && (leaf || wood || treeDecoration || s==Hive)) touchNeighbors(j,y,c.neighborUpdates&63u);
        if(pendingCount && treeDecoration && vine_state(s)) noteSide(region.history.chunks[j>>8]*16+int2(j&15,(j>>4)&15),y);
        // TreeFeature delivers the UP update at the end of the tree.
        // A log can sever a hanging propagule before the next attempt.
        if(dy>=2 && (old==MangroveLeaves || old==WetMangroveLeaves) && s!=MangroveLeaves && s!=WetMangroveLeaves) {
            uchar below=region.cover(j,c,dy-2);
            if(below>=Propagule && below<WetMangroveLeaves) markBroken(j,dy-2,below);
        }
        if(dy>=2 && vine_state(old)) {
            uchar below=region.cover(j,c,dy-2);
            if(vine_state(below)) markBroken(j,dy-2,below);
        }
        uchar halfState=other_half(old);
        if(halfState) {
            int pos=dy-1+(halfState>old?1:-1);
            if(region.cover(j,c,pos)==halfState) markBroken(j,pos,halfState);
        }
        region.setCover(j,c,dy-1,s);
        c.high=max(c.high,ushort(dy));
        if(wood || leaf || solid) c.motion=max(c.motion,ushort(dy));
        if(wood || solid) c.trunk=max(c.trunk,ushort(dy));
        return true;
    }
    __attribute__((noinline)) bool clear(int2 p,int y,int radius,int step,int height,bool ignoreVines=true) const {
        for(int x=-radius;x<=radius;x++) for(int z=-radius;z<=radius;z++) {
            int j=region.index(p+int2(x,z));
            if(j<0) return false;
            // Test only the trunk clearance interval. A canopy covered by
            // snow or a rock overhang can be entirely above the new tree.
            device const RegionColumn &column=region.read(j);
            int stop=min(y+height+1,column.y+int(column.high));
            for(int test=y+step;test<=stop;test++) {
                uchar block=region.block(j,test);
                if(!ignoreVines && vine_state(block)) return false;
                if(!log_state(block) && !replaceable_by_tree(block)) return false;
            }
        }
        return true;
    }
    __attribute__((noinline)) void spruce(int2 p,int base,thread DecorationRandom &rng,bool pine) {
        auto size=size_grove_tree(rng,pine);
        if(!clear(p,base,2,2,size.height)) return;
        auto crown=grow_grove_tree(rng,size);
        int center=region.index(p);
        belowTrunk(center,base-1);
        for(int y=0;y<size.height;y++) put(center,base+y,SpruceLog);
        for(int y=0;y<16;y++) {
            int r=crown.radius[y];
            for(int x=-r;x<=r;x++) for(int z=-r;z<=r;z++) {
                if(r>0 && abs(x)==r && abs(z)==r) continue;
                put(region.index(p+int2(x,z)),base+y,SpruceLeaves);
            }
        }
        stats.x++;
    }
    __attribute__((noinline)) void litter(int2 p,int base,int2 extra,thread DecorationRandom &rng) {
        // Below-trunk dirt is part of TreeDecorator.Context.logs. The lowest log
        // anchors both boxes one block below the first piece of wood on grass.
        #pragma clang loop unroll(disable)
        for(int pass=0;pass<2;pass++) {
            int radius=pass?2:4;
        #pragma clang loop unroll(disable)
            for(int t=0;t<(pass?150:96);t++) {
                int x=int(rng.below(2*radius+1+extra.x))-radius;
                int y=base+int(rng.below(5))-2;
                int z=int(rng.below(2*radius+1+extra.y))-radius;
                int j=region.index(p+int2(x,z));
                if(j<0) continue;
                device const RegionColumn &c=region.read(j);
                uchar above=region.block(j,y+1);
                if(above && !vine_state(above)) continue;
                // Powder snow can bridge an air pocket. The motion-blocking
                // height in this case is the shelf below, not the column top.
                if(!c.trunk && c.soil==Powder && y<c.y-1 && y>=c.y-31) {
                    int shelf=c.y-1;
                    for(;shelf>=y;shelf--) {
                        uchar s=region.block(j,shelf);
                        if(s && s!=Powder && s!=Litter) break;
                    }
                    if(shelf==y && region.block(j,y)!=Ice) {
                        int depth=c.y-y-2;
                        region.edit(j).strata[depth]=Litter;
                        region.setVariant(j,y+1,Litter,rng.below(pass?16:12));
                    }
                    continue;
                }
                if(y!=c.y+c.trunk || !trait(c.trunk?region.cover(j,c,c.trunk-1):c.soil,12)) continue;
                uint variant=rng.below(pass?16:12);
                if(put(j,y+1,Litter,false,true)) region.setVariant(j,y+1,Litter,variant);
            }
        }
    }
    void extendVine(int3 p,bool trunk,int k) {
        int2 around[4]={int2(-1,0),int2(1,0),int2(0,-1),int2(0,1)};
        int j=region.index(p.xz+around[k]);
        if(j<0) return;
        // A vine can only replace air. A whole free run has one
        // height update and one history lookup. Preserve the ordinary
        // path for buried cells and pending neighbor notifications.
        int last=p.y-(trunk?0:4);
        int y=p.y;
        if(!pendingCount && y<=319) {
            device const RegionColumn &prior=region.read(j);
            int top=y-prior.y;
            if(top>0 && top<=inline_cover && !(prior.neighborUpdates&63u)) {
                if(region.cover(j,prior,top-1)) return;
                device RegionColumn &c=region.edit(j);
                c.cover[top-1]=uchar(VineE+k);
                c.high=max(c.high,ushort(top));
                for(--y;y>=last && y>c.y;y--) {
                    int index=y-c.y-1;
                    if(c.cover[index]) break;
                    c.cover[index]=uchar(VineE+k);
                }
                if(y>c.y) return;
            }
        }
        for(;y>=last;y--) if(!put(j,y,uchar(VineE+k),false,true)) break;
    }
    // Trunk vines use one draw per direction. Leaves first choose
    // their face and then extend into as many as four free cells below.
    void vines(int3 p,bool trunk,float chance,thread DecorationRandom &rng) {
        for(int k=0;k<4;k++) {
            bool place=trunk?rng.below(3)>0:uniform01(rng)<chance;
            if(place) extendVine(p,trunk,k);
        }
    }
    struct HiveSites {
        OrderedTreePositions<96,128> logs;
        int3 origin;
        int lowest;
        HiveSites(int2 p,int y,bool below):origin(p.x,y,p.y),lowest(320) {
            logs.count=0;
            if(below) logs.append(int2(0),-1);
        }
    };
    __attribute__((noinline)) void blob(int2 p,int base,int height,uchar log,thread DecorationRandom &rng,thread HiveSites &sites) {
        int center=region.index(p);
        for(int y=0;y<height;y++) if(put(center,base+y,log)) sites.logs.append(int2(0),y);
        for(int dy=0;dy>=-3;dy--) {
            int r=1-dy/2;
            for(int x=-r;x<=r;x++) for(int z=-r;z<=r;z++) {
                if(abs(x)==r && abs(z)==r && (!rng.below(2) || dy==0)) continue;
                if(put(region.index(p+int2(x,z)),base+height+dy,log+1)) sites.lowest=min(sites.lowest,base+height+dy);
            }
        }
    }
    bool limb(int3 a,int3 b,bool place,thread HiveSites *sites=nullptr) {
        int3 delta=b-a;
        int steps=max(max(abs(delta.x),abs(delta.y)),abs(delta.z));
        if(!steps) return true;
        float3 dir=float3(delta)/float(steps);
        for(int k=0;k<=steps;k++) {
            int3 rel=int3(floor(.5f+float(k)*dir)), pos=a+rel;
            int col=region.index(pos.xz);
            if(place) {
                if(put(col,pos.y,any(rel.xz!=0) ? (abs(rel.x)>=abs(rel.z)?OakX:OakZ) : OakLog) && sites) sites->logs.append(pos.xz-sites->origin.xz,pos.y-sites->origin.y);
            } else {
                uchar old=region.block(col,pos.y);
                if(!log_state(old) && !replaceable_by_tree(old)) return false;
            }
        }
        return true;
    }
    __attribute__((noinline)) void fancy(int2 p,int base,int h,thread DecorationRandom &rng,thread HiveSites *sites) {
        int height=h+2, trunk=int(float(height)*.618f);
        int3 start=int3(p.x,base,p.y);
        int4 nodes[16];
        nodes[0]=int4(0,height-5,0,trunk);
        int count=1;
        for(int k=height-5;k>=height*.3f;k--) {
            float radius=.5f*sqrt(float(k*(height-k)))*(uniform01(rng)+.328f);
            float angle=uniform01(rng)*2.f*M_PI_F;
            int2 delta=int2(floor(radius*float2(sin(angle),cos(angle))+.5f));
            int3 tip=start+int3(delta.x,k-1,delta.y);
            int bend=min(trunk,int(float(tip.y)-length(float2(delta))*.381f)-base);
            if(limb(tip,tip+int3(0,5,0),false) && limb(start+int3(0,bend,0),tip,false))
                nodes[count++]=int4(tip-start,bend);
        }
        limb(start,start+int3(0,trunk,0),true,sites);
        for(int n=0;n<count;n++) {
            int4 node=nodes[n];
            if(node.w>=height*.2f) limb(start+int3(0,node.w,0),start+node.xyz,true,sites);
        }
        for(int n=0;n<count;n++) {
            int4 node=nodes[n];
            if(node.w<height*.2f) continue;
            for(int dy=0;dy<=4;dy++) {
                int r=dy==0 || dy==4 ? 2 : 3;
                for(int x=-r;x<=r;x++) for(int z=-r;z<=r;z++) {
                    int2 offset=2*int2(abs(x),abs(z))+1;
                    if(offset.x*offset.x+offset.y*offset.y>4*r*r) continue;
                    int2 at=p+node.xz+int2(x,z);
                    int y=base+node.y+dy;
                    if(!put(region.index(at),y,OakLeaves)) continue;
                    sites->lowest=min(sites->lowest,y);
                    if(pendingCount) noteSide(at,y);
                }
            }
        }
        // A limb may have reached the side of a hanging strand before
        // another branch cut it. X-face updates run after vertical ones.
        if(pendingCount) for(uint k=0;k<sites->logs.count;k++) {
            int3 at=sites->origin+sites->logs.decode(sites->logs.cells[k]);
            noteSide(at.xz,at.y);
        }
    }
    bool canFall(int j,int y) const {
        return j>=0 && replaceable_by_tree(region.block(j,y));
    }
    bool supported(int j,int y) const {
        if(j<0) return false;
        uchar s=region.block(j,y-1);
        return sturdy_top[stamped_kind(s)?region.model(j,y-1,s):uint(s)]!=0;
    }
    __attribute__((noinline)) void fallenTree(int2 p,int base,uchar log,bool tall,thread DecorationRandom &rng) {
        put(region.index(p),base,log,true);
        if(log==OakLog || log==JungleLog) {
            int2 neighbors[4]={int2(-1,0),int2(1,0),int2(0,-1),int2(0,1)};
            for(int k=0;k<4;k++) if(rng.below(3)) put(region.index(p+neighbors[k]),base,uchar(VineE+k));
        }
        int2 directions[4]={int2(0,-1),int2(1,0),int2(0,1),int2(-1,0)};
        int2 step=directions[rng.below(4)];
        int count=(log==OakLog || log==JungleLog || log==PoplarLog?2:log==SpruceLog?4:3)+int(rng.below(tall?11:log==SpruceLog?5:log==JungleLog?8:4));
        int2 start=p+step*(2+int(rng.below(2)));
        int j=region.index(start);
        int y=base+1;
        for(int dy=0;dy<6 && !(canFall(j,y) && supported(j,y));dy++) y--;
        int pieces[13],gap=0;
        for(int k=0;k<count;k++) {
            int col=region.index(start+step*k);
            if(!canFall(col,y)) return;
            gap=supported(col,y)?0:gap+1;
            if(gap>2) return;
            pieces[k]=col;
        }
        uchar sideways=uchar((log==OakLog?OakX:log==SpruceLog?SpruceX:log==JungleLog?JungleX:log==PoplarLog?PoplarX:BirchX)+int(step.x==0));
        for(int k=0;k<count;k++) put(pieces[k],y,sideways,true);
        // HashSet iteration precedes the stable Y sort in the decorator.
        // These logs have equal Y. Preserve bucket order before shuffling.
        uint buckets[13];
        for(int k=0;k<count;k++) {
            int2 q=start+step*k;
            uint hash=(uint(q.y)*31u+uint(y))*31u+uint(q.x);
            uint bucket=(hash^(hash>>16))&(count>12?31u:15u);
            int col=pieces[k],n=k;
            while(n>0 && buckets[n-1]>bucket) {
                buckets[n]=buckets[n-1];
                pieces[n]=pieces[n-1];
                n--;
            }
            buckets[n]=bucket;
            pieces[n]=col;
        }
        int3 shelfLogs[5];
        if(log==PoplarLog) for(int k=0;k<count;k++) {
            int col=pieces[k];
            int2 q=region.history.chunks[col>>8]*16+int2(col&15,(col>>4)&15);
            shelfLogs[k]=int3(q.x,y,q.y);
        }
        for(int k=count;k>1;k--) {
            int other=int(rng.below(k)),last=pieces[k-1];
            pieces[k-1]=pieces[other];pieces[other]=last;
        }
        for(int k=0;k<count;k++) {
            rng.below(1);
            if(uniform01(rng)<=.1f && !region.block(pieces[k],y+1)) {
                uchar state=log==PoplarLog || rng.below(3)==2?BrownMushroom:RedMushroom;
                if(put(pieces[k],y+1,state)) indexNeighborUpdates(pieces[k]);
            }
        }
        if(log==PoplarLog) poplar_shelves(*this,rng,shelfLogs,count);
    }
    // The decorator shuffles a flat list of three sites for *each*
    // log at the selected Y, in stable hash-bucket order. On a branching
    // cherry tree the chosen log can be several blocks from the stem.
    __attribute__((noinline)) void beehive(thread HiveSites &sites,thread DecorationRandom &rng) {
        thread auto &logs=sites.logs;
        if(!logs.count) return;
        logs.order(sites.origin,0,logs.count);
        int bottom=sites.origin.y+logs.decode(logs.cells[0]).y;
        int top=sites.origin.y+logs.decode(logs.cells[logs.count-1]).y;
        int y=sites.lowest<320?max(bottom+1,sites.lowest-1):min(top,bottom+1+int(rng.below(3)));
        ushort choices[3*96];
        int n=0;
        for(uint i=0;i<logs.count;i++) {
            int level=sites.origin.y+logs.decode(logs.cells[i]).y;
            if(level!=y) continue;
            for(int k=0;k<3;k++) choices[n++]=ushort(i*3+k);
        }
        for(int i=n-1;i>0;i--) {
            int other=int(rng.below(i+1));
            ushort tmp=choices[i];
            choices[i]=choices[other];choices[other]=tmp;
        }
        int2 offsets[3]={int2(1,0),int2(0,1),int2(-1,0)};
        for(int k=0;k<n;k++) {
            int2 q=sites.origin.xz+logs.decode(logs.cells[choices[k]/3]).xz+offsets[choices[k]%3];
            if(region.block(region.index(q+int2(0,1)),y) || !put(region.index(q),y,Hive)) continue;
            int bees=2+int(rng.below(2));
            for(int i=0;i<bees;i++) rng.below(599);
            break;
        }
    }
    __attribute__((noinline)) void broadleaf(int2 p,int base,uchar log,bool tall,bool fancyOak,float hiveChance,bool scatterLitter,thread DecorationRandom &rng) {
        int h=(fancyOak?3:log==BirchLog?5:4)+int(rng.below(fancyOak?12:3));
        h+=int(rng.below(tall?7:1));
        if(!fancyOak && !clear(p,base,1,1,h)) return;
        bool below=belowTrunk(region.index(p),base-1);
        HiveSites sites(p,base,below);
        if(fancyOak) fancy(p,base,h,rng,&sites);
        else blob(p,base,h,log,rng,sites);
        if(hiveChance>0.f && sites.logs.count && uniform01(rng)<hiveChance) beehive(sites,rng);
        if(scatterLitter) litter(p,base-int(below),0,rng);
        stats.y++;
    }
    template<bool pale>
    __attribute__((noinline)) void darkCrown(int2 p,int y,int dy,int radius,bool mainStem,thread OakPositions &positions,int2 trunk,int base) {
        for(int x=-radius;x<=radius+int(mainStem);x++) for(int z=-radius;z<=radius+int(mainStem);z++) {
            if(mainStem && dy==0 && (x==-radius || x>=radius) && (z==-radius || z>=radius)) continue;
            int dx=min(abs(x),abs(x-int(mainStem))), dz=min(abs(z),abs(z-int(mainStem)));
            if(dy==1 && dx+dz>2*radius-2) continue;
            if(!mainStem && dy==-1 && dx==radius && dz==radius) continue;
            int2 q=p+int2(x,z);
            if(!put(region.index(q),y+dy,pale?PaleLeaves:DarkLeaves)) continue;
            if constexpr(pale) positions.leaf(q-trunk,y+dy-base);
        }
    }
    // A non-empty below-trunk provider writes through the trunk setter. Only
    // those writes are part of the decorator bounds, even on a 2x2 trunk.
    __attribute__((noinline)) bool belowTrunk(int j,int y) {
        if(j<0) return false;
        uchar s=region.block(j,y);
        // cannot_replace_below_tree_trunk includes both moss and mud tags.
        if(growth_flags[s]&8u) return false;
        treeGround(j,y,Dirt);
        return true;
    }
    void treeGround(int j,int y,uchar state) {
        device RegionColumn &c=region.edit(j);
        int dy=y-c.y;
        if(dy==0) c.soil=state;
        else if(dy<0 && dy>=-31) {
            c.strata[-dy-1]=state;
            c.rock|=1u<<(-dy);
            c.wet&=~(1u<<(-dy));
        } else if(dy>0) {
            region.setCover(j,c,dy-1,state);
            c.high=max(c.high,ushort(dy));
            c.motion=max(c.motion,ushort(dy));
            c.trunk=max(c.trunk,ushort(dy));
        } else if(region.history.tile>=0) region.history.store(j,y,state,true);
        else publish_structure_material(region.world.subsurface.minerals,j,y,state);
    }
    // FoliageSetter.isSet only recognizes leaves placed by this tree. Side
    // branches reach five cells from the trunk. The lowest hanging
    // pair reaches base+2, the highest leaf base+10. Track all nine layers.
    struct CherryCanopy {
        int2 stem,axis;
        int base,lowest;
        uint leaves[63];
        int3 address(int2 p,int y) const {
            int2 d=p-stem;
            int2 local=d*axis;
            int along=local.x+local.y+8;
            int across=d.x*axis.y-d.y*axis.x+3;
            return int3(along,across,y-base-2);
        }
        void mark(int2 p,int y) {
            int3 q=address(p,y);
            leaves[q.z*7+q.y]|=1u<<q.x;
            lowest=min(y,lowest);
        }
        bool placed(int2 p,int y) const {
            int3 q=address(p,y);
            return (leaves[q.z*7+q.y]>>q.x)&1u;
        }
    };
    int3 cherryBranch(int2 p,int base,int h,int2 dir,int start,int trunk,thread DecorationRandom &rng,thread HiveSites &sites) {
        int end=h-2+int(rng.below(2));
        bool extend=start<trunk-1 || end<start;
        int length=2+int(rng.below(3))+int(extend);
        int first=1+int(extend);
        uchar side=dir.x?CherryX:CherryZ;
        for(int i=1;i<=first;i++) if(put(region.index(p+dir*i),base+start,side)) sites.logs.append(dir*i,start);
        int i=first,y=start;
        while(i<length || y!=end) {
            int dy=abs(y-end);
            bool up=uniform01(rng)<float(dy)/float(length-i+dy);
            if(up) y+=y<end?1:-1;
            else i++;
            if(put(region.index(p+dir*i),base+y,up?uchar(CherryLog):side)) sites.logs.append(dir*i,y);
        }
        int2 tip=p+dir*i;
        return int3(tip.x,base+y+1,tip.y);
    }
    void cherryCrown(int3 tip,thread CherryCanopy &canopy,thread DecorationRandom &rng) {
        for(int layer=2;layer>=-2;layer--) {
            int radius=layer>0 ? 3-layer : layer==-2?2:3;
            int y=tip.y+layer;
            for(int x=-radius;x<=radius;x++) for(int z=-radius;z<=radius;z++) {
                bool edge=abs(x)==radius || abs(z)==radius;
                if(layer==-1 && edge && uniform01(rng)<.25f) continue;
                int distance=abs(x)+abs(z);
                if(radius>2 && distance==2*radius) continue;
                if(distance>2*radius-(radius>2?2:1) && uniform01(rng)<.25f) continue;
                int2 q=tip.xz+int2(x,z);
                if(put(region.index(q),y,CherryLeaves)) canopy.mark(q,y);
            }
            if(layer>=0) continue;
            int2 directions[4]={int2(0,-1),int2(1,0),int2(0,1),int2(-1,0)};
            for(int d=0;d<4;d++) for(int k=-radius;k<radius;k++) {
                int2 q=tip.xz+directions[(d+1)&3]*radius+directions[d]*k;
                if(!canopy.placed(q,y)) continue;
                for(int down=1;down<=2;down++) {
                    if(radius+abs(k)+down-layer-1>=7) break;
                    if(uniform01(rng)>float(down)/6.f || !put(region.index(q),y-down,CherryLeaves)) break;
                    canopy.mark(q,y-down);
                }
            }
        }
    }
    void cherry(int2 p,int base,thread DecorationRandom &rng,bool bees=true) {
        int h=7+int(rng.below(2));
        rng.below(1);
        if(!clear(p,base,2,1,h)) return;
        bool below=belowTrunk(region.index(p),base-1);
        int first=h-5+int(rng.below(2));
        int second=h-5+int(rng.below(1));
        if(second>=first) second++;
        int count=1+int(rng.below(3));
        int trunk=count==3?h:count==2?max(first,second)+1:first+1;
        HiveSites sites(p,base,below);
        for(int dy=0;dy<trunk;dy++) if(put(region.index(p),base+dy,CherryLog)) sites.logs.append(int2(0),dy);
        int2 dirs[4]={int2(0,-1),int2(1,0),int2(0,1),int2(-1,0)};
        int2 dir=dirs[rng.below(4)];
        int3 tips[3];
        int n=0;
        if(count==3) tips[n++]=int3(p.x,base+h,p.y);
        tips[n++]=cherryBranch(p,base,h,dir,first,trunk,rng,sites);
        if(count>=2) tips[n++]=cherryBranch(p,base,h,-dir,second,trunk,rng,sites);
        CherryCanopy canopy{p,dir,base,320,{}};
        for(int i=0;i<n;i++) cherryCrown(tips[i],canopy,rng);
        sites.lowest=canopy.lowest;
        if(bees && sites.logs.count && uniform01(rng)<.05f) beehive(sites,rng);
        stats.y++;
    }
    template<bool pale>
    __attribute__((noinline)) void darkOak(int2 p,int base,thread DecorationRandom &rng,bool heart=false) {
        int height=6+int(rng.below(3));
        height+=int(rng.below(2));
        if(base+height+1>320 || !clear(p,base,1,1,height) || !clear(p,base,2,height-1,height)) return;
        OakPositions positions;
        positions.count=0;
        if constexpr(pale) for(int k=0;k<256;k++) positions.leaves[k]=0;
        uchar log=pale?PaleLog:DarkLog;
        int2 directions[4]={int2(0,-1),int2(1,0),int2(0,1),int2(-1,0)};
        int2 lean=directions[rng.below(4)],top=p;
        int bend=height-int(rng.below(4));
        int steps=2-int(rng.below(3));
        int2 lo=p+1,hi=p;
        bool replaced=false;
        for(int a=0;a<4;a++) {
            int2 q=p+int2(a&1,a>>1);
            if(!belowTrunk(region.index(q),base-1)) continue;
            if constexpr(pale) positions.append(q-p,-1);
            lo=min(lo,q);
            hi=max(hi,q);
            replaced=true;
        }
        int2 first=p+1,last=p;
        for(int k=0;k<height;k++) {
            if(k>=bend && steps>0) { top+=lean; steps--; }
            uchar old=region.block(region.index(top),base+k);
            if(old && !leaf_state(old)) continue;
            for(int a=0;a<4;a++) {
                int2 q=top+int2(a&1,a>>1);
                if(!put(region.index(q),base+k,log)) continue;
                if constexpr(pale) positions.append(q-p,k);
                if(!k) {
                    first=min(first,q);
                    last=max(last,q);
                }
            }
        }
        int y=base+height-1;
        int2 branches[12];
        int count=0;
        for(int x=-1;x<=2;x++) for(int z=-1;z<=2;z++) {
            if((x==0 || x==1) && (z==0 || z==1)) continue;
            if(rng.below(3)) continue;
            int2 branch=p+int2(x,z);
            int len=2+int(rng.below(3));
            for(int k=1;k<=len;k++) {
                if(!put(region.index(branch),y-k,log)) continue;
                if constexpr(pale) positions.append(branch-p,y-k-base);
            }
            branches[count++]=branch;
        }
        uint logs=positions.count;
        darkCrown<pale>(top,y,-1,2,true,positions,p,base);
        darkCrown<pale>(top,y,0,3,true,positions,p,base);
        darkCrown<pale>(top,y,1,2,true,positions,p,base);
        if(rng.bits(1)) darkCrown<pale>(top,y,2,0,true,positions,p,base);
        for(int k=0;k<count;k++) {
            darkCrown<pale>(branches[k],y,-1,2,false,positions,p,base);
            darkCrown<pale>(branches[k],y,0,1,false,positions,p,base);
        }
        if constexpr(pale) pale_decorators(*this,p,base,positions,logs,heart,rng);
        else if(replaced) litter(lo,base-1,hi-lo,rng);
        else if(all(first<=last)) litter(first,base,last-first,rng);
        stats.y++;
    }
    __attribute__((noinline)) void mushroom(int2 p,int base,bool red,thread DecorationRandom &rng) {
        int height=4+int(rng.below(3));
        if(!rng.below(12)) height*=2;
        int trunk=region.index(p);
        if(base+height+1>319 || !(growth_flags[region.block(trunk,base-1)]&(red?32u:64u))) return;
        for(int dy=0;dy<=height;dy++) {
            int r=!red && dy>3?3:0;
            for(int x=-r;x<=r;x++) for(int z=-r;z<=r;z++) {
                uchar s=region.block(region.index(p+int2(x,z)),base+dy);
                if(s && !leaf_state(s)) return;
            }
        }
        for(int dy=red?-3:0;dy<=0;dy++) {
            int r=red?(dy?2:1):3;
            for(int x=-r;x<=r;x++) for(int z=-r;z<=r;z++) {
                bool ex=abs(x)==r,ez=abs(z)==r;
                if(red ? dy<0 && ex==ez : ex && ez) continue;
                int j=region.index(p+int2(x,z)),y=base+height+dy;
                uchar cap=red?RedCap:BrownCap;
                if(!(growth_flags[region.block(j,y)]&16u) || !put(j,y,cap,true)) continue;
                uint mask=0;
                if(red) mask=(x<0?1u:x>0?2u:0u)|(z<0?4u:z>0?8u:0u)|(dy>=-1?16u:0u);
                else {
                    if(ex || (ez && abs(x)==r-1)) mask|=x<0?1u:2u;
                    if(ez || (ex && abs(z)==r-1)) mask|=z<0?4u:8u;
                }
                region.setVariant(j,y,cap,mask);
            }
        }
        for(int y=base;y<base+height;y++) if(growth_flags[region.block(trunk,y)]&16u) put(trunk,y,MushroomStem,true);
    }
    void blossom(thread DecorationRandom &rng) {
        constexpr int f=59;
        int tries=10+int(rng.below(10)>=9);
        #pragma clang loop unroll(disable)
        for(int t=0;t<tries;t++) {
            finishTree();
            int x=int(rng.below(16));
            int z=int(rng.below(16));
            int2 p=origin+int2(x,z);
            int j=region.index(p);
            device const RegionColumn &c=region.read(j);
            int base=exposed_floor(region,j,c);
            if(base<=-64 || !eligible(rules,base==c.y+1?c.biome:region.biome(p,base),f)) continue;
            uchar substrate=base==c.y+1?c.soil:region.block(j,base-1);
            bool valid=sapling(substrate);
            if(valid) cherry(p,base,rng);
        }
        finishTree();
    }
    // Both branches lean in the horizontal order N,E,S,W. Foliage is
    // placed only after the last log and uses each branch's last free Y.
    __attribute__((noinline)) void acacia(int2 p,int base,thread DecorationRandom &rng) {
        int height=5+int(rng.below(3));
        height+=int(rng.below(3));
        if(base+height+1>320 || !clear(p,base,2,1,height)) return;
        belowTrunk(region.index(p),base-1);
        const int2 directions[4]={int2(0,-1),int2(1,0),int2(0,1),int2(-1,0)};
        uint lean=rng.below(4);
        int bend=height-1-int(rng.below(4));
        int steps=3-int(rng.below(3));
        int2 tip[2]={p,p};
        int top[2]={-65,-65};
        for(int h=0;h<height;h++) {
            if(h>=bend && h<bend+steps) tip[0]+=directions[lean];
            if(put(region.index(tip[0]),base+h,AcaciaLog)) top[0]=base+h+1;
        }
        uint fork=rng.below(4);
        if(fork!=lean) {
            int start=bend-1-int(rng.below(2));
            int end=min(height,start+1+int(rng.below(3)));
            for(int h=max(1,start);h<end;h++) {
                tip[1]+=directions[fork];
                if(put(region.index(tip[1]),base+h,AcaciaLog)) top[1]=base+h+1;
            }
        }
        for(int n=0;n<2;n++) {
            if(top[n]<-64) continue;
            for(int level=0;level<2;level++) {
                int r=3-n-level;
                for(int x=-r;x<=r;x++) for(int z=-r;z<=r;z++) {
                    if(!level && abs(x)==r && abs(z)==r) continue;
                    if(level && x && z && max(abs(x),abs(z))>1) continue;
                    put(region.index(tip[n]+int2(x,z)),top[n]+level-1,AcaciaLeaves);
                }
            }
        }
        stats.y++;
    }
    // The two podzol rules in the 26.3 registry both use the
    // substrate_overworld tag, exposed as placement bit 10.
    __attribute__((noinline)) void podzolCircle(int2 center,int y) {
        for(int x=-2;x<=2;x++) for(int z=-2;z<=2;z++) {
            if(abs(x)==2 && abs(z)==2) continue;
            int j=region.index(center+int2(x,z));
            if(j<0) continue;
            for(int dy=2;dy>=-3;dy--) {
                uchar s=region.block(j,y+dy);
                if(trait(s,10)) {
                    if(s!=Podzol) treeGround(j,y+dy,Podzol);
                    break;
                }
                if(dy<0 && s) break;
            }
        }
    }
    __attribute__((noinline)) void giantConifer(int2 p,int base,bool spruceCrown,thread DecorationRandom &rng) {
        int h=13+int(rng.below(3));
        h+=int(rng.below(15));
        int depth=(spruceCrown?13:3)+int(rng.below(5));
        if(base< -63 || base+h+1>320 || !clear(p,base,1,0,0,false) || !clear(p,base,2,1,h,false)) return;
        // The decorator visits the lowest entries of the complete log
        // set, including any successful below-trunk replacements.
        OrderedTreePositions<128,256> logs;
        logs.count=0;
        for(int i=0;i<4;i++) {
            int2 d=int2(i&1,i>>1);
            if(belowTrunk(region.index(p+d),base-1)) logs.append(d,-1);
        }
        int2 offsets[4]={int2(0),int2(1,0),int2(1),int2(0,1)};
        for(int y=0;y<h;y++) for(int i=0;i<(y==h-1?1:4);i++) {
            int2 d=offsets[i];
            if(put(region.index(p+d),base+y,SpruceLog)) logs.append(d,y);
        }
        int previous=0;
        for(int k=depth;k>=0;k--) {
            int y=base+h-k;
            int radius=int(float(k)/float(depth)*3.5f);
            int r=radius+int(k>0 && previous==radius && !(y&1));
            previous=radius;
            for(int x=-r;x<=r+1;x++) for(int z=-r;z<=r+1;z++) {
                int dx=min(abs(x),abs(x-1)),dz=min(abs(z),abs(z-1));
                if(dx+dz>=7 || dx*dx+dz*dz>r*r) continue;
                put(region.index(p+int2(x,z)),y,SpruceLeaves);
            }
        }
        logs.order(int3(p.x,base,p.y),0,logs.count);
        for(uint i=0;i<logs.count;i++) {
            int3 d=logs.decode(logs.cells[i]);
            if(d.y!=logs.decode(logs.cells[0]).y) break;
            int2 q=p+d.xz;
            for(int k=0;k<4;k++) podzolCircle(q+int2(k&1,k>>1)*3-1,base+d.y);
            for(int k=0;k<5;k++) {
                int draw=int(rng.below(64));
                int2 off=int2(draw&7,draw>>3);
                if(any(off==0) || any(off==7)) podzolCircle(q+off-3,base+d.y);
            }
        }
        stats.x++;
    }
    __attribute__((noinline)) void trees(int f,thread DecorationRandom &rng) {
        int tries=10;
        if(f==40) tries=int(uniform01(rng)<.01f);
        else if(f==20 || f==16) tries=16;
        else if(f==5) tries=6;
        else if(f==42 || f==48 || f==49) tries=(f==42?3:0)+int(rng.below(10)==9);
        else if(f==55 || f==53) tries=int(rng.below(f==55?20:10)==(f==55?19:9));
        else tries=(f==22?6:f==12?1:f==1?2:f==8?5:10)+int(rng.below(10)>=9);
        #pragma clang loop unroll(disable)
        for(int t=0;t<tries;t++) {
            finishTree();
            int x=int(rng.below(16));
            int z=int(rng.below(16));
            int2 p=origin+int2(x,z);
            int j=region.index(p);
            device const RegionColumn &c=region.read(j);
            int base=exposed_floor(region,j,c);
            if(base<=-64 || !eligible(rules,base==c.y+1?c.biome:region.biome(p,base),f)) continue;
            uchar substrate=base==c.y+1?c.soil:region.block(j,base-1);
            bool valid=sapling(substrate);
            if(f==5) {
                dappled_tree(*this,p,base,valid,rng);
                continue;
            }
            // These placed features check sapling survival before the
            // selector consumes a draw. A rejected terracotta column must
            // not shift every subsequent tree in its chunk.
            if(!valid && (f==8 || f==27 || f==49 || f==55)) continue;
            if((f>=44 && f<=47) || f==49) {
                bool giantSpruce=(f==44 && uniform01(rng)<.025641026f) || (f==45 && uniform01(rng)<.33333334f);
                bool giant=giantSpruce || (f==44 && uniform01(rng)<.30769232f);
                bool pine=!giant && f!=49 && select_grove_pine(rng);
                bool fallen=!giant && !pine && f!=47 && uniform01(rng)<.0125f;
                if(f==47 ? substrate!=SnowBlock : !valid) continue;
                if(fallen) fallenTree(p,base,SpruceLog,false,rng);
                else if(giant) giantConifer(p,base,giantSpruce,rng);
                else spruce(p,base,rng,pine);
                continue;
            }
            uchar log=OakLog;
            bool tall=false, fancyOak=false, fallen=false;
            if(f==42 || f==48) {
                bool stump=uniform01(rng)<.008325f;
                if(stump || uniform01(rng)<.666f) {
                    if(!valid) continue;
                    if(stump) fallenTree(p,base,SpruceLog,false,rng);
                    else spruce(p,base,rng,false);
                    continue;
                }
                fancyOak=uniform01(rng)<.1f;
                fallen=!fancyOak && uniform01(rng)<.0125f;
            } else if(f==1 || f==12) {
                if(uniform01(rng)<.8f) {
                    if(valid) acacia(p,base,rng);
                    continue;
                }
                fallen=uniform01(rng)<.0125f;
            } else if(f==8) fallen=uniform01(rng)<.0125f;
            else if(f==28 || f==22) {
                if(uniform01(rng)<.0025f) { log=BirchLog; fallen=true; }
                else if(uniform01(rng)<.2f) log=BirchLog;
                else if(uniform01(rng)<.1f) fancyOak=true;
                else if(f==28 && uniform01(rng)<.0125f) fallen=true;
            } else if(f==26 || f==27) {
                log=BirchLog;
                if(f==26 && uniform01(rng)<.00625f) { fallen=true; tall=true; }
                else if(f==26 && uniform01(rng)<.5f) tall=true;
                else fallen=uniform01(rng)<.0125f;
            } else if(f==40) {
                fancyOak=uniform01(rng)<.5f;
                if(!fancyOak) { log=BirchLog; tall=true; }
            } else if(f==53 || f==55) {
                fancyOak=uniform01(rng)<(f==55?.33333334f:.1f);
                fallen=!fancyOak && f==55 && uniform01(rng)<.0125f;
            } else if(f==16) {
                bool heart=uniform01(rng)<.1f;
                if(!heart) uniform01(rng);
                if(valid) darkOak<true>(p,base,rng,heart);
                continue;
            }
            else if(f==20) {
                if(uniform01(rng)<.025f) { mushroom(p,base,false,rng); continue; }
                if(uniform01(rng)<.05f) { mushroom(p,base,true,rng); continue; }
                if(uniform01(rng)<.6666667f) {
                    if(valid) darkOak<false>(p,base,rng);
                    continue;
                }
                if(uniform01(rng)<.0025f) { log=BirchLog; fallen=true; }
                else if(uniform01(rng)<.2f) log=BirchLog;
                else if(uniform01(rng)<.0125f) fallen=true;
                else fancyOak=uniform01(rng)<.1f;
            }
            if(!valid) continue;
            if(fallen) { fallenTree(p,base,log,tall,rng); continue; }
            bool bees=f!=42 && f!=48 && f!=53 && f!=20 && f!=16 && f!=12 && f!=1 && f!=8;
            float chance=!bees?0.f:f==40?1.f:f==55 || f==59?.05f:f==22?.02f:.002f;
            broadleaf(p,base,log,tall,fancyOak,chance,f==28 || f==20 || f==8,rng);
        }
        finishTree();
    }
    int offset(thread DecorationRandom &rng,int n) const {
        int a=int(rng.below(n+1));
        return a-int(rng.below(n+1));
    }
    // The placement height is frozen before FEATURES. The fluid predicate
    // still observes earlier writers, including water in occupied cells.
    __attribute__((noinline)) void shore(ulong world,int2 chunk,int feature) {
        auto rng=grove_stream(world,chunk,6,feature);
        bool mud=feature==29,sand=feature==30,clay=feature==31;
        int halfHeight=clay?1:2;
        for(int k=0;k<(sand?3:1);k++) {
            int u=int(rng.below(16));
            int v=int(rng.below(16));
            int2 p=origin+int2(u,v);
            int center=region.index(p);
            int y=region.world.cols[center].terrainFloor+(mud?0:1);
            if(y<=-64 || y>319) continue;
            uchar cell=region.block(center,y);
            if(mud?cell!=Mud:!contains_water(cell)) continue;
            if(!(rules[region.biome(p,y)].environment&(1u<<(feature-29)))) continue;
            int radius=2+int(rng.below(clay?2:sand || mud?5:4));
            for(int dx=-radius;dx<=radius;dx++) for(int dz=-radius;dz<=radius;dz++) {
                if(dx*dx+dz*dz>radius*radius) continue;
                int j=region.index(p+int2(dx,dz));
                if(j<0) continue;
                int top=region.world.cols[j].y;
                for(int level=min(top,y+halfHeight);level>=max(-64,y-halfHeight);level--) {
                    uchar s=region.block(j,level);
                    if(s!=Dirt && (mud?s!=Mud:clay || s!=Grass)) continue;
                    uchar replacement=clay?Clay:Gravel;
                    if(sand) replacement=region.block(j,level-1)==Air?Sandstone:Sand;
                    if(mud) {
                        uchar above=region.block(j,level+1);
                        replacement=trait(above,15) || contains_water(above)?Dirt:Grass;
                    }
                    int depth=top-level;
                    device RegionColumn &changed=region.edit(j);
                    if(!depth) {
                        changed.soil=replacement;
                        // DiskFeature marks up to two non-air positions
                        // above the replaced top for deferred shape updates.
                        for(int i=0;i<2 && region.cover(j,changed,i);i++) changed.neighborUpdates|=uchar(64u<<i);
                        if(!sapling(replacement) && needs_vegetation_support(region.cover(j,changed,0))) indexNeighborUpdates(j);
                    }
                    else if(depth<32) changed.strata[depth-1]=replacement;
                    else if(region.history.tile>=0) region.history.store(j,level,replacement,true);
                    else publish_structure_material(region.world.subsurface.minerals,j,level,replacement);
                }
            }
        }
    }
    __attribute__((noinline)) void plants(int f, bool sparse, thread DecorationRandom &rng) {
        bool dry=f==65 || f==73 || f==75;
        bool fungi=f==6 || f==66 || f==67 || f==69 || f==70 || f==76 || f==77 || f==83 || f==84;
        bool wg=dry || f==7 || f==14 || f==15 || f==38 || f==57 || (f>=61 && f<=64) || f==68 || f==71 || f==80;
        bool smallPatch=f==23 || f==52 || f==25 || f==39 || f==41 || f==56 || f==58;
        int spread=f==54?5:smallPatch?6:7;
        int tries=1,count=32,chance=1;
        switch(f) {
            case 6: chance=2;count=96;break;
            case 7: count=8;break;
            case 11: chance=5;count=96;break;
            case 13: chance=16;count=64;break;
            case 14: tries=25;break;
            case 15: tries=20;break;
            case 18: chance=8;count=96;break;
            case 19: chance=32;count=1;break;
            case 23: tries=3;chance=2;count=96;break;
            case 21: case 24: chance=7;count=96;break;
            case 25: tries=3;chance=2;count=64;break;
            case 29: tries=sparse?0:7;chance=32;count=96;break;
            case 37: chance=3;count=96;break;
            case 38: tries=sparse?5:10;count=16;break;
            case 39: count=96;break;
            case 41: tries=sparse?5:10;count=8;break;
            case 43: chance=5;count=96;break;
            case 52: chance=32;count=64;break;
            case 54: chance=4;count=24;break;
            case 56: tries=sparse?15:4;chance=32;count=64;break;
            case 57: tries=sparse?5:10;break;
            case 58: tries=sparse?5:10;count=96;break;
            case 60: chance=32;count=64;break;
            case 61: tries=7;break;
            case 65: case 73: case 75: tries=f==65?1:f==73?2:20;count=4;break;
            case 66: tries=3;chance=4;count=96;break;
            case 67: chance=171;count=96;break;
            case 68: tries=4;count=10;break;
            case 69: tries=2;count=96;break;
            case 70: chance=64;count=96;break;
            case 72: case 74: chance=f==72?3:6;count=64;break;
            case 76: case 84: chance=256;count=96;break;
            case 77: chance=512;count=96;break;
            case 83: chance=4;count=96;break;
            case 62: case 80: tries=2;break;
            case 64: tries=5;break;
            case 85: chance=300;count=96;break;
        }
        for(int k=0;k<tries;k++) {
            if(chance>1 && uniform01(rng)>=1.f/chance) continue;
            int x=int(rng.below(16));
            int z=int(rng.below(16));
            int2 p=origin+int2(x,z);
            int center=region.index(p);
            device const RegionColumn &c=region.read(center);
            int y=wg?c.y+1:region.motionHeight(center,c,f==18);
            int patches=f==21 || f==24?max(0,int(rng.below(5))-(f==21?1:3)):1;
            if(!patches) continue;
            if(!eligible(rules,region.biome(p,y),f)) continue;
            if(f==19) {
                if(!c.motion && sapling(c.soil)) put(region.index(p),y,ClosedEyeblossom);
                continue;
            }
            int species=0;
            #pragma clang loop unroll(disable)
            for(int t=0;t<count*patches;t++) {
                if((f==21 || f==24) && t%count==0) species=int(rng.below(4));
                int dx=offset(rng,spread);
                int dy=offset(rng,smallPatch?2:3);
                int dz=offset(rng,spread);
                int2 target=p+int2(dx,dz);
                int j=region.index(target);
                if(j<0 || region.block(j,y+dy)) continue;
                device const RegionColumn &dst=region.read(j);
                if((f==80 || f==85) && (y+dy!=dst.y+1 || dst.soil!=Grass)) continue;
                if(fungi) {
                    // With all FEATURES before INITIALIZE_LIGHT, the
                    // overworld's unpublished sky sections read 15. Only
                    // the mushroom light-exemption tag can pass here.
                    uchar below=region.block(j,y+dy-1);
                    if(below==Mycelium || below==Podzol) put(j,y+dy,(f==67 || f==70 || f==77 || f==84)?RedMushroom:BrownMushroom);
                    continue;
                }
                if(dry || f==72 || f==74) {
                    uchar plant=dry?DeadBush:rng.below(2)?TallDryGrass:ShortDryGrass;
                    uchar below=region.block(j,y+dy-1);
                    if(growth_flags[below]&128u) put(j,y+dy,plant);
                    continue;
                }
                if(f==68) {
                    // Pads block later mangrove roots, even across a chunk
                    // border. The patch height is the original surface.
                    uchar below=region.block(j,y+dy-1);
                    if(below==Ice || contains_water(below)) put(j,y+dy,LilyPad);
                    continue;
                }
                if(f==14 && region.block(j,y+dy-1)==Podzol) continue;
                uchar plant=ShortGrass;
                uint variant=255;
                switch(f) {
                    case 7: plant=RedShrub;break;
                    case 11: plant=TallGrass;break;
                    case 13: plant=rng.below(3)<2?Poppy:Dandelion;break;
                    case 14: plant=rng.below(4)<3?ShortGrass:Fern;break;
                    case 18: plant=ClosedEyeblossom;break;
                    case 23: plant=flowers.forest(int3(target.x,y+dy,target.y));break;
                    case 21: case 24: plant=uchar(Lilac+species*2);break;
                    case 25: case 41: plant=Wildflowers;variant=rng.below(16);break;
                    case 29: plant=TallGrass;break;
                    case 37: plant=Sunflower;break;
                    case 39: plant=flowers.meadow(int3(target.x,y+dy,target.y));break;
                    case 43: plant=LargeFern;break;
                    case 52: plant=BlueOrchid;break;
                    case 54: plant=Bush;break;
                    case 56: plant=flowers.plains(int3(target.x,y+dy,target.y),rng);break;
                    case 58: plant=PinkPetals;variant=rng.below(16);break;
                    case 60: plant=rng.below(3)<2?Poppy:Dandelion;break;
                    case 61: case 63: plant=rng.below(5)?Fern:ShortGrass;break;
                    case 80: plant=Litter;variant=rng.below(16);break;
                    case 85: plant=Pumpkin;break;
                }
                int height=y+dy;
                if(height>dst.y+1 || !sapling(region.block(j,height-1))) continue;
                uchar upper=other_half(plant);
                if(upper) {
                    if(region.block(j,y+dy+1)) continue;
                    put(j,height+1,upper);
                }
                if(put(j,height,plant) && variant!=255) region.setVariant(j,height,plant,variant);
            }
        }
    }
};
void rooted_azaleas(thread Decoration &writer,thread DecorationRandom &rng);
// Tree positions depend on both the random stream and branch growth.
// Never reuse an old block response or a placed leaf across writer retries.
struct SpreadCandidates {
    ulong2 start,finish,afterVines;
    int3 trunk;
    uint count,unique;
    ushort buds[92];
    // Separate sequences share a slot. The low half is a scatter point
    // with its prior membership bit. The high bits encode a point in
    // decorator order and four proposed vine directions.
    uint cells[656];
};
static_assert(sizeof(SpreadCandidates)==2880,"mangrove candidate buffer layout");
// The two-word xoroshiro state transition is linear over GF(2), even
// though its output permutation is not. Matrix column i is the state
// reached from input bit i after skipping whole groups of leaf draws.
constant uint spread_batch=16;
kernel void spread_jumps(device uint4 *jumps,uint i [[thread_position_in_grid]]) {
    uint bit=i&127;
    uint4 x=0;
    x[bit>>5]=1u<<(bit&31);
    ulong2 v=as_type<ulong2>(x);
    Rng state(v.x,v.y);
    for(uint k=0;k<(i>>7)*6*spread_batch;k++) state.next();
    jumps[i]=as_type<uint4>(ulong2(state.a,state.b));
}
// Four-bit lookup per lane halves the number of dependent iterations.
// Neighboring lanes always fetch the same nibble at consecutive addresses.
kernel void spread_nibbles(device const uint4 *basis,device uint4 *values,uint i [[thread_position_in_grid]]) {
    uint lane=i&31,nibble=(i>>5)&15,first=(i>>9)*4;
    uint4 state=0;
    for(uint k=0;k<4;k++) if(nibble&(1u<<k)) state^=basis[lane*128+first+k];
    values[i]=state;
}

struct ScatterGroup {
    uint lane;
    device const uint4 *jumps;
    threadgroup ushort *offsets;

    ulong2 skip(ulong2 start) const {
        uint4 v=as_type<uint4>(start);
        uint4 result=0;
        for(uint i=0;i<4;i++) {
            for(uint k=0;k<8;k++) {
                uint nibble=(v[i]>>(k*4))&15u;
                result^=jumps[((8*i+k)*16+nibble)*32+lane];
            }
        }
        return as_type<ulong2>(result);
    }
    static ushort pack(int x,int y,int z) { return ushort((x+2)|((y+1)<<3)|((z+2)<<5)); }
    int3 delta(uint k) const {
        ushort v=offsets[k];
        return int3(int(v&7)-2,int((v>>3)&3)-1,int(v>>5)-2);
    }

    // The common path consumes exactly six draws. A rejection in Java's
    // nextInt(3) shifts all later points. In that case replay this entire
    // batch from the same input state before publishing any point.
    void generate(thread DecorationRandom &rng,uint count) const {
        uint4 start=simd_broadcast_first(as_type<uint4>(ulong2(rng.source.a,rng.source.b)));
        ulong2 seed=skip(as_type<ulong2>(start));
        Rng stream(seed.x,seed.y);
        uint first=lane*spread_batch;
        bool rejected=false;
        for(uint k=first;k<min(count,first+spread_batch);k++) {
            uint x0=uint(stream.next()>>33),x1=uint(stream.next()>>33);
            uint y0=uint(stream.next()>>63),y1=uint(stream.next()>>63);
            uint z0=uint(stream.next()>>33),z1=uint(stream.next()>>33);
            rejected|=max(max(x0,x1),max(z0,z1))>=0x7ffffffeu;
            offsets[k]=pack(int(x0%3u)-int(x1%3u),int(y0)-int(y1),int(z0%3u)-int(z1%3u));
        }
        simdgroup_barrier(mem_flags::mem_threadgroup);
        if(simd_any(rejected)) {
            if(!lane) {
                for(uint k=0;k<count;k++) {
                    int x=int(rng.below(3)),dx=x-int(rng.below(3));
                    int y=int(rng.below(2)),dy=y-int(rng.below(2));
                    int z=int(rng.below(3)),dz=z-int(rng.below(3));
                    offsets[k]=pack(dx,dy,dz);
                }
            }
        } else {
            ulong2 next=as_type<ulong2>(simd_shuffle(as_type<uint4>(ulong2(stream.a,stream.b)),ushort((count-1)/spread_batch)));
            rng.source.a=next.x;
            rng.source.b=next.y;
        }
    }
};
void place_mangroves(thread Decoration &writer,thread DecorationRandom &rng,device SpreadCandidates *cache,ScatterGroup group);
void swamp_oaks(thread Decoration &writer,thread DecorationRandom &rng);
constant int ground_order[]={60,61,62,63,64,65,66,67,68,69,70,71,72,73,74,75,76,77};
// Feature discovery uses the entire quart volume. Checking just the top
// biome misses features whose origin moves vertically during decoration.
kernel void region_feature_sets(device const uchar *quarts,device const BiomeRule *rules,device FeatureDomain *features,device uint *wet,device atomic_uint *total,constant uint &slots,device uchar *cold,uint tile [[threadgroup_position_in_grid]],uint lane [[thread_index_in_simdgroup]],uint width [[threads_per_simdgroup]]) {
    uint4 mask=0;
    uint underground=0;
    bool freezes=false, sea=false, taiga=false, spikes=false, desert=false;
    for(int i=lane;i<1536;i+=width) {
        device const BiomeRule &rule=rules[quarts[tile*1536+i]];
        for(int k=0;k<4;k++) mask[k]|=rule.features[k];
        underground|=(rule.environment>>10)&31u;
        freezes|=rule.temp<.5f;
        sea|=frozen_sea(quarts[tile*1536+i]);
        taiga|=old_growth_taiga(quarts[tile*1536+i]);
        spikes|=quarts[tile*1536+i]==spike_biome;
        desert|=quarts[tile*1536+i]==desert_biome;
    }
    uint4 combined=uint4(simd_or(mask.x),simd_or(mask.y),simd_or(mask.z),simd_or(mask.w));
    underground=simd_or(underground);
    bool anyCold=simd_any(freezes), anySea=simd_any(sea), anyTaiga=simd_any(taiga), anySpikes=simd_any(spikes), anyDesert=simd_any(desert);
    if(!lane) {
        cold[tile]=uchar(anyCold)+2*uchar(anySea)+4*uchar(anyTaiga)+8*uchar(anySpikes)+16*uchar(anyDesert);
        if(underground&3u) cold[tile]|=32u;
        if(underground&12u) cold[tile]|=64u;
        if(underground&16u) cold[tile]|=128u;
        features[tile].volume=combined;
        uint k=(combined.y&(1u<<18))?atomic_fetch_add_explicit(total,1u,memory_order_relaxed):slots;
        wet[tile]=k<slots?k+1u:0u;
    }
}

// For a block at p, the zoomed quart is ((p-2)>>2) or its next
// neighbor on each axis. The entire chunk therefore needs only the
// local 4x4 columns and one quart of halo on each side. Keep every Y.
kernel void canopy_origins(device const int2 *chunks,constant int4 &domain,device const int *tiles,device const uchar *quarts,device const BiomeRule *rules,device FeatureDomain *features,uint tile [[threadgroup_position_in_grid]],uint lane [[thread_index_in_simdgroup]]) {
    threadgroup uint cave[36];
    uint4 local=0;
    for(int q=lane;q<36;q+=32) {
        int2 point=chunks[tile]*4+int2(q%6,q/6)-1;
        int2 at=(point>>2)-domain.xy;
        int t=any(at<0)||any(at>=domain.zw)?-1:tiles[at.y*domain.z+at.x];
        uint levels=0;
        for(int y=0;y<96;y++) {
            int b=t<0?missing_quart_biome:int(quarts[t*1536+y*16+(point.y&3)*4+(point.x&3)]);
            device const BiomeRule &rule=rules[b];
            for(int k=0;k<4;k++) local[k]|=rule.features[k];
            if((rule.features[0]>>30) || (rule.features[1]&31u)) levels|=1u<<(y>>2);
        }
        // A scan tries a support at most 12 cells away, then moves
        // back one. Including zoom, the selected quart is at most
        // one 16-block band above or below the attempted origin.
        cave[q]=levels|(levels<<1)|(levels>>1);
    }
    uint4 mask=uint4(simd_or(local.x),simd_or(local.y),simd_or(local.z),simd_or(local.w));
    if(!lane) features[tile].local=mask;
    simdgroup_barrier(mem_flags::mem_threadgroup);
    if(lane>=16) return;
    uint possible=0;
    int index=int(lane&3)+int(lane>>2)*6;
    for(int z=0;z<3;z++) for(int x=0;x<3;x++) possible|=cave[index+x+6*z];
    features[tile].cave[lane]=possible;
}

// A fallen trunk can reach 15 blocks outside its chunk. Interacting
// writers therefore differ by at most two chunks per axis. The key
// x+3z is strictly increasing for all such pairs in Z,X order.
// Independent writers on the same diagonal have disjoint read/write regions.
void tropical_trees(thread Decoration &writer,ulong world,int2 chunk,device const uchar *perm,thread uint4 &mask);
void cave_vegetation(thread Decoration &writer,int feature,thread DecorationRandom &rng,device Occupancy *cells,device atomic_int *emitters,uint lane,threadgroup ushort *levels,device const uint *bands);
__attribute__((noinline)) void other_trees(thread Decoration &writer,ulong world,int2 chunk,device const uchar *perm,thread uint4 &mask,device Occupancy *cells,device atomic_int *emitters,int first,int last,device const uint *bands) {
    if(mask.x&((1u<<16)|(1u<<17))) {
        // WorldGenRegion has a separate, persistent stream per generation
        // step and chunk. These two words hash minecraft:worldgen_region_random.
        Rng root=DecorationRandom(world).source.fork();
        Rng named(root.a^0x801bc97bf768dab0ul,root.b^0x48c569aa46fb5065ul);
        writer.regionRandom=named.fork();
        writer.regionRandom.a^=ulong(location_hash(chunk.x*16,0,chunk.y*16));
    }
    bool sparse=placement_simplex(perm+256,2*chunk,25)<=-.8f;
    #pragma clang loop unroll(disable)
    for(int f=first;f<=last;f++) {
        if(!(mask[f>>5]&(1u<<(f&31)))) continue;
        mask[f>>5]&=~(1u<<(f&31));
        auto rng=grove_stream(world,chunk,9,f);
        if(f==17) {
            int u=int(rng.below(16));
            int v=int(rng.below(16));
            int2 p=chunk*16+int2(u,v);
            int j=writer.region.index(p);
            int y=writer.region.motionHeight(j,writer.region.read(j),true);
            if(eligible(writer.rules,writer.region.biome(p,y),f)) pale_patch(writer,p,y,rng);
        }
        else if(f==34) rooted_azaleas(writer,rng);
        else if(f==35 || f==36) cave_vegetation(writer,f,rng,cells,emitters,0,nullptr,bands);
        else if(f==11 || (f>=13 && f<=15) || f==18 || f==19 || f==21 || f==23 || f==24 || f==25 || f==29 || f==37 || f==38 || f==39 || f==41 || f==43) writer.plants(f,sparse,rng);
        else writer.trees(f,rng);
    }
}

__attribute__((noinline)) void undergrowth(thread Decoration &writer,ulong world,int2 chunk,device const uchar *perm,thread uint4 &mask) {
    uint pending=mask.y&(255u<<20);
    bool sparse=placement_simplex(perm+256,2*chunk,25)<=-.8f;
    for(int f=52;f<=59;f++) {
        if(!(pending&(1u<<(f-32)))) continue;
        auto rng=grove_stream(world,chunk,9,f);
        if(f==59) writer.blossom(rng);
        else if(f==53 || f==55) writer.trees(f,rng);
        else writer.plants(f,sparse,rng);
    }
    mask.y&=~pending;
    writer.pendingCount=0;
    for(uint n=0;n<sizeof(ground_order)/sizeof(int);n++) {
        int f=ground_order[n];
        if(!(mask[f>>5]&(1u<<(f&31)))) continue;
        mask[f>>5]&=~(1u<<(f&31));
        auto rng=grove_stream(world,chunk,9,f);
        writer.plants(f,sparse,rng);
    }
}
void riverside_plants(thread Decoration &writer,ulong world,int2 chunk,device const uchar *perm,thread uint4 &mask,device Occupancy *cells,device atomic_int *emitters);

// A writer only consumes its own in-flight changes and immutable snapshots
// from earlier writers. Execute the feature chain within that job, so an
// unrelated jungle does not stall an entire round of mangroves.
kernel void region_canopy(constant ulong &world, constant ulong &zoom, constant int4 &domain, device const int *tiles, device RegionColumn *cols, device const uchar *quarts, device const BiomeRule *rules, device const uchar *perm, device uint4 *stats, device const PerlinOctave *flowerOct, device const StackLayer *flowerLayers, device const FeatureDomain *features, device const uchar *writers, device uint4 *unhandled, device Occupancy *occupancy, device atomic_uint *sites, device atomic_uint *overflow, constant uint &capacity, constant int &wave, device const int2 *chunks, device const uint *stamps, device ColumnAccess *log, device ColumnVersion *pages, device DeepEdits *deep, device atomic_uint *counters, constant WriterLimits &limits, device const uint *jobs, device const uint *wetSlots,device SpreadCandidates *spread,device const uint4 *jumps,device atomic_int *emitters,uint row [[threadgroup_position_in_grid]],uint lane [[thread_index_in_simdgroup]]) {
    threadgroup ushort offsets[32*spread_batch];
    int tile=wave< -1?int(jobs[row]):int(row);
    if(wave>=0) {
        int x=wave-3*int(row);
        if(x<0 || x>=domain.z) return;
        tile=tiles[row*domain.z+x];
    }
    if(tile<0 || !writers[tile]) return;
    int2 chunk=chunks[tile];
    Region r{domain,tiles,cols,quarts,zoom,{occupancy,{sites,overflow,capacity}},stamps};
    FeatureRegion view{r,{log,pages,deep,counters,chunks,limits,wave<0?tile:-1}};
    Decoration writer{view,rules,chunk*16,uint4(0),{flowerOct,flowerLayers}};
    uint4 mask=0;
    if(!lane) {
        // A zoomed query can select a quart in a neighboring chunk. Keep the
        // origin biome predicate on every attempt after this conservative union.
        for(int dx=-1;dx<=1;dx++) for(int dz=-1;dz<=1;dz++) {
            int neighbor=r.tile(chunk+int2(dx,dz));
            if(neighbor>=0) mask|=features[neighbor].volume;
        }
        // Aquatic patches can shift horizontally before the biome test.
        // Bound only selectors whose biome is checked on the local column.
        mask&=features[tile].local|uint4(0,0,0xffffc000u,~0u);
        mask.x&=~1u; // glow lichen is resolved before tree decoration
        writer.pendingCount=0;
        if(mask.x&0x7feu) {
            tropical_trees(writer,world,chunk,perm,mask);
            writer.pendingCount=0;
        }
        other_trees(writer,world,chunk,perm,mask,occupancy,emitters,11,29,features[tile].cave);
    }
    // Ground columns in a cave patch are independent until the pool
    // and plant passes. Reuse the later mangrove scatter scratch here.
    uint caves=simd_broadcast_first((mask.x>>30)|((mask.y&3u)<<2));
    for(int f=30;f<=33;f++) {
        if(!(caves&(1u<<(f-30)))) continue;
        mask[f>>5]&=~(1u<<(f&31));
        auto rng=grove_stream(world,chunk,9,f);
        cave_vegetation(writer,f,rng,occupancy,emitters,lane,offsets,features[tile].cave);
    }
    if(!lane) {
        other_trees(writer,world,chunk,perm,mask,occupancy,emitters,34,49,features[tile].cave);
        writer.pendingCount=0;
    }
    mask.y=simd_broadcast_first(mask.y);
    uint wet=mask.y&((1u<<18)|(1u<<19));
    for(int f=50;f<=51;f++) {
        if(!(wet&(1u<<(f-32)))) continue;
        auto rng=grove_stream(world,chunk,9,f);
        if(f==50) {
            uint slot=wave<0?wetSlots[tile]:0;
            place_mangroves(writer,rng,slot?spread+(slot-1)*25:nullptr,{lane,jumps,offsets});
        }
        else if(!lane) swamp_oaks(writer,rng);
    }
    if(lane) return;
    mask.y&=~wet;
    writer.pendingCount=0;
    undergrowth(writer,world,chunk,perm,mask);
    writer.pendingCount=0;
    riverside_plants(writer,world,chunk,perm,mask,occupancy,emitters);
    unhandled[tile]=mask;
    stats[tile]=writer.stats;
}

kernel void region_freeze(constant ulong &world, constant ulong &zoom, constant int4 &domain, device const int *tiles, device RegionColumn *cols, device const uchar *quarts, device const BiomeRule *rules, device const uchar *perm, device uint4 *stats, device const PerlinOctave *flowerOct, device const StackLayer *flowerLayers, device const FeatureDomain *features, device const uchar *writers, device uint4 *unhandled, device const Occupancy *occupancy, device atomic_uint *sites, device atomic_uint *overflow, constant uint &capacity, constant int &wave, device const int2 *chunks, device const uint *stamps, device ColumnAccess *log, device ColumnVersion *pages, device DeepEdits *deep, device atomic_uint *counters, constant WriterLimits &limits, device const uint *jobs, device const uchar *cold, uint row [[thread_position_in_grid]]) {
    uint stride=wave< -1?uint(-1-wave):1;
    if(row&(stride-1)) return;
    int tile=wave< -1?int(jobs[row/stride]):int(row);
    if(wave>=0) {
        int x=wave-3*int(row);
        if(x<0 || x>=domain.z) return;
        tile=tiles[row*domain.z+x];
    }
    if(tile<0 || !writers[tile]) return;
    int2 chunk=chunks[tile];
    Region r{domain,tiles,cols,quarts,zoom,{occupancy,{sites,overflow,capacity}},stamps};
    FeatureRegion view{r,{log,pages,deep,counters,chunks,limits,wave<0?tile:-1}};
    Decoration writer{view,rules,chunk*16,uint4(0),{flowerOct,flowerLayers}};
    // The temperature adjustment below never applies to a biome at or
    // above 0.5. A zoomed sample can only use a quart in the 3x3 halo.
    // Reading all 256 heights here would turn every incoming canopy edit
    // into a false dependency for an entirely warm chunk.
    bool possible=(cold[tile]&3)!=0;
    for(int dz=-1;dz<=1 && !possible;dz++) for(int dx=-1;dx<=1;dx++) {
        int t=r.tile(chunk+int2(dx,dz));
        if(t<0 || (cold[t]&3)) { possible=true;break; }
    }
    if(!possible) return;
    for(int k=0;k<256;k++) {
        int j=tile*256+k;
        device const RegionColumn &c=view.read(j);
        int2 p=chunk*16+int2(k&15,k>>4);
        int y=c.y+c.motion+1;
        int b=c.motion?r.biome(p,y):c.biome;
        float temp=climate_temperature(perm,p,y,b,rules[b].temp);
        if(temp>=.15f || c.high>c.motion) continue;
        if(!c.motion && c.soil==Water) { view.edit(j).soil=Ice;continue; }
        // The original column top and the current support disagree on
        // ice spikes, roofs and trees. Resolve the placed model at y-1
        // before testing the exact upward collision face.
        uchar below=c.motion?view.cover(j,c,c.motion-1):c.soil;
        uint model=stamped_kind(below)?view.model(j,y-1,below):uint(below);
        if(!supports_snow[model]) continue;
        if(!c.motion && below==Grass) view.edit(j).soil=SnowGrass;
        writer.put(j,y,Snow);
    }
    stats[tile]+=writer.stats;
}

// Only the lower half of a double plant checks the substrate. The
// upper half depends on its partner and is visited immediately after it.
// Apply scheduled support updates once all neighboring feature writers
// have finished, before the skylight and geometry passes see the plant.
kernel void plant_neighbors(device RegionColumn *cols,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,uint j [[thread_position_in_grid]]) {
    device RegionColumn &c=cols[j];
    MineralSites minerals{sites,overflow,capacity};
    uchar below=c.soil;
    int last=0;
    for(int k=0;k<c.high;k++) {
        int y=c.y+1+k;
        uchar state=k<inline_cover?c.cover[k]:minerals.overhang(j,y);
        if(!state) { below=Air;continue; }
        // Ordinary structure blocks (including netherrack) leave earlier
        // plants alone. Magma schedules a shape update one position up,
        // including on overhangs outside the first two disk slots.
        bool marked=below==MagmaBlock || (k<2 && (c.neighborUpdates&(64u<<k)));
        bool remove=marked && needs_vegetation_support(state) && !sapling(below);
        uchar other=other_half(state);
        if(other && other<state) remove|=below!=other;
        if(other>state) {
            uchar above=k+1>=c.high?uchar(Air):k+1<inline_cover?c.cover[k+1]:minerals.overhang(j,y+1);
            remove|=above!=other;
        }
        if(remove) {
            if(k<inline_cover) c.cover[k]=Air;
            else minerals.setOverhang(j,y,Air);
            state=Air;
        }
        if(state) last=k+1;
        below=state;
    }
    c.high=ushort(last);
}
