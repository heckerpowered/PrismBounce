// Dappled forest. Placement rolls are local to this writer, but the
// substrate, neighboring logs and mushroom exclusions are world queries.
constant int2 poplar_sides[]={int2(0,-1),int2(1,0),int2(0,1),int2(-1,0)};

inline bool shelf_neighbor(thread const FeatureRegion &r,int2 p,int y,uchar block) {
    for(int d=0;d<4;d++) if(r.block(r.index(p+poplar_sides[d]),y)==block) return true;
    return false;
}

__attribute__((noinline)) void poplar_shelves(thread Decoration &writer,thread DecorationRandom &rng,thread const int3 *logs,int count) {
    bool fallen=logs[0].y==logs[count-1].y;
    if(uniform01(rng)>=(fallen?.8f:.4f)) return;
    int first=fallen?int(logs[0].x==logs[count-1].x):int(rng.below(4));
    for(int i=0;i<count;i++) {
        int3 log=logs[i];
        int dy=log.y-logs[0].y;
        if(!fallen && (dy<1 || dy>4)) continue;
        for(int k=0;k<2;k++) {
            if(uniform01(rng)>.25f) continue;
            int dir=(first+k*(fallen?2:1))&3;
            int2 p=log.xz+poplar_sides[dir];
            int j=writer.region.index(p);
            if(j<0) continue;
            uchar old=writer.region.block(j,log.y);
            if(!trait(old,11) || old==Water || shelf_neighbor(writer.region,p,log.y,Water)) continue;
            if(fallen) {
                if(shelf_neighbor(writer.region,p,log.y,ShelfMushroom) || shelf_neighbor(writer.region,log.xz,log.y,ShelfMushroom)) continue;
            } else if(writer.region.block(j,log.y-1)==ShelfMushroom) continue;
            uint model=rng.below(2)*4+uint(dir);
            if(writer.put(j,log.y,ShelfMushroom,true)) writer.region.setVariant(j,log.y,ShelfMushroom,model);
            if(!fallen) break;
        }
    }
}

__attribute__((noinline)) void poplar_crown(thread Decoration &writer,thread DecorationRandom &rng,int2 p,int base,int height,int radius,uchar leaves) {
    bool flip=rng.bits(1);
    for(int dy=height-1;dy>=-1;dy--) {
        bool partial=dy>=height-2;
        int r=dy<0?clamp(radius-2,1,2):dy==0?radius-1:dy==height-1?radius-2:dy>=height-3?radius-1:radius;
        int reach=partial?r-1:r;
        for(int x=-reach;x<=reach;x++) for(int z=-reach;z<=reach;z++) {
            bool narrow=flip?x*z>0:x*z<0;
            int limit=r+(narrow?1:-int(partial));
            // Even cells outside the diamond consume the side-hole roll.
            if(abs(x)+abs(z)>limit-int(uniform01(rng)<=.15f)) continue;
            writer.put(writer.region.index(p+int2(x,z)),base+dy,leaves);
        }
        if(dy!=1) continue;
        // After the upper canopy, replace only matching foliage along
        // its two inner axes. The two bottom layers are generated last.
        int y=base+height-4;
        for(int d=0;d<4;d++) for(int k=1;k<=radius-4;k++) {
            int j=writer.region.index(p+poplar_sides[d]*k);
            if(writer.region.block(j,y)==leaves) writer.put(j,y,(d&1)?PoplarX:PoplarZ,true);
        }
    }
}

__attribute__((noinline)) void poplar_tree(thread Decoration &writer,int2 p,int base,uchar leaves,bool scatterLitter,thread DecorationRandom &rng) {
    int h=7+int(rng.below(5));
    rng.below(1);
    int depth=5+int(rng.below(2));
    int width=int(rng.below(12));
    int radius=width<5?4:width<10?5:width-4;
    if(base< -63 || base+h+1>320 || !writer.clear(p,base,0,0,0) || !writer.clear(p,base,2,1,h)) return;
    OrderedTreePositions<16,64> trunk;
    trunk.count=0;
    int center=writer.region.index(p);
    if(writer.belowTrunk(center,base-1)) trunk.append(int2(0),-1);
    for(int y=0;y<h;y++) {
        if(writer.put(center,base+y,PoplarLog)) trunk.append(int2(0),y);
        // The vanilla trunk shuffles all six directions at every height,
        // before deciding whether this is the branch level.
        int directions[6]={0,1,2,3,4,5};
        for(int n=5;n>=1;n--) {
            int k=int(rng.below(n+1)),old=directions[k];
            directions[k]=directions[n];
            directions[n]=old;
        }
        if(y!=h-5) continue;
        int branches=1+int(rng.below(4));
        for(int i=0;i<6 && branches;i++) {
            if(directions[i]<2) continue;
            int2 side=side_offset[directions[i]].xz;
            if(writer.put(writer.region.index(p+side),base+y,side.x?PoplarX:PoplarZ)) trunk.append(side,y);
            --branches;
        }
    }
    poplar_crown(writer,rng,p,base+h-4,depth,radius,leaves);
    if(trunk.count) {
        int3 origin=int3(p.x,base,p.y);
        trunk.order(origin,0,trunk.count);
        int3 positions[16];
        for(uint k=0;k<trunk.count;k++) positions[k]=origin+trunk.decode(trunk.cells[k]);
        if(scatterLitter) writer.litter(p,positions[0].y,0,rng);
        poplar_shelves(writer,rng,positions,int(trunk.count));
    }
    writer.stats.y++;
}

__attribute__((noinline)) void dappled_tree(thread Decoration &writer,int2 p,int base,bool valid,thread DecorationRandom &rng) {
    int kind=int(rng.below(677));
    if(!valid) return;
    if(kind>=557) {
        writer.fallenTree(p,base,PoplarLog,false,rng);
        return;
    }
    if(kind>=530) {
        writer.spruce(p,base,rng,false);
        return;
    }
    uchar leaves=kind<200?RedPoplar:kind<440?OrangePoplar:YellowPoplar;
    poplar_tree(writer,p,base,leaves,true,rng);
}
