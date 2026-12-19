// An iceberg consumes random numbers conditionally on the blocks already
// in the column. Keep one sequential stream per origin, and run different
// origins against the same versioned predecessors as trees and structures.
struct IceFormation {
    PortalWriter writer;
    int2 center;
    bool snowy,oval;
    uchar ice;
    float2 rotation;
    int along,across,width;

    static ulong fraction(thread DecorationRandom &rng) {
        uint high=rng.bits(26);
        return (ulong(high)<<27)|rng.bits(27);
    }
    static float2 direction(thread DecorationRandom &rng) {
        float radians=float(fraction(rng))*0x1.921fb6p-51f;
        return float2(cos(radians),sin(radians));
    }
    static bool frozen(uchar block) { return block==SnowBlock || block==PackedIce || block==BlueIce; }
    static float ellipse(int2 d,int a,int c,float2 axis) {
        if(!a || !c) return INFINITY;
        float2 p=float2(d);
        float2 scaled=float2(p.x*axis.x-p.y*axis.y,p.x*axis.y+p.y*axis.x)/float2(a,c);
        return dot(scaled,scaled)-1.f;
    }
    static int radial(int k,int height,int width,thread DecorationRandom &rng) {
        float scale=(3.5f-uniform01(rng))*height;
        float r=1.f-float(k*k)/scale;
        if(height>15+int(rng.below(5))) {
            int y=k<3+int(rng.below(6))?k/2:k;
            r=1.f-y/(scale*.4f);
        }
        return int(ceil(r*width*.5f));
    }
    static int submerged(int depth,int height,int width,thread DecorationRandom &rng) {
        float scale=(1.f+uniform01(rng)*.5f)*height;
        return int(ceil((1.f-depth/scale)*width*.5f));
    }
    void set(int j,int y,uchar state) {
        writer.set(j,y,state);
        if(state!=Air) return;
        // Smoothing and carving can expose a new surface below the tip.
        device RegionColumn &c=writer.region.edit(j);
        if(y!=c.y+c.high || !c.high) return;
        while(c.high && writer.region.cover(j,c,c.high-1)==Air) c.high--;
        c.motion=min(c.motion,c.high);
        c.trunk=min(c.trunk,c.high);
    }
    void deposit(int j,int2 d,int k,int height,int a,int radius,thread DecorationRandom &rng) {
        float dist;
        if(oval) {
            int c=across-(k>0?max(0,k+4-height):0);
            dist=ellipse(d,a,c,rotation);
        } else {
            float edge=10.f*clamp(uniform01(rng),.2f,.8f)/float(radius);
            dist=edge+float(d.x*d.x+d.y*d.y-radius*radius);
        }
        if(!(dist<0.f)) return;
        float threshold=oval?-.5f:-6.f-float(rng.below(3));
        if(dist>threshold && fraction(rng)>8106479329266893ul) return;
        int y=63+k;
        uchar old=writer.region.block(j,y);
        if(old!=Air && old!=Water && old!=Ice && old!=SnowBlock) return;
        bool cap=!oval || fraction(rng)>450359962737049ul;
        uchar material=ice;
        if(snowy && old!=Water) {
            int depth=int(rng.below(max(1,height/(oval?3:2))));
            if((height-k)*5<=depth*5+height*3 && cap) material=SnowBlock;
        }
        set(j,y,material);
    }
    void smooth(int height) {
        int span=oval?along:width/2;
        int2 offsets[4]={int2(-1,0),int2(1,0),int2(0,-1),int2(0,1)};
        for(int dx=-span;dx<=span;dx++) for(int dz=-span;dz<=span;dz++) {
            int2 p=center+int2(dx,dz);
            int j=writer.region.index(p);
            for(int y=63;y<=63+height;y++) {
                uchar state=writer.region.block(j,y);
                if(!frozen(state) && state!=Snow) continue;
                if(!writer.region.block(j,y-1)) {
                    set(j,y,Air);
                    set(j,y+1,Air);
                } else if(state!=Snow) {
                    int sides=0;
                    for(int i=0;i<4;i++) sides+=int(frozen(writer.region.block(writer.region.index(p+offsets[i]),y)));
                    if(sides<2) set(j,y,Air);
                }
            }
        }
    }
    void cut(int2 offset,float2 axis,int y,int r) {
        int a=r+1+along/3,c=min(r-3,3)+across/2-1;
        for(int x=-a;x<a;x++) for(int z=-a;z<a;z++) {
            int2 delta=int2(x,z);
            if(!(ellipse(delta-offset,a,c,axis)<0.f)) continue;
            int j=writer.region.index(center+delta);
            if(!frozen(writer.region.block(j,y))) continue;
            set(j,y,y<63?Water:Air);
            if(y>=63 && writer.region.block(j,y+1)==Snow) set(j,y+1,Air);
        }
    }
    void hollow(int height,thread DecorationRandom &rng) {
        int2 sign;
        sign.x=rng.bits(1)?-1:1;
        sign.y=rng.bits(1)?-1:1;
        int2 offset;
        for(int i=0;i<2;i++) {
            offset[i]=int(rng.below(max(1,width/2-2)));
            if(rng.bits(1)) offset[i]=width/2+1-int(rng.below(max(1,width-width/2-1)));
        }
        if(oval) offset=int2(rng.below(max(1,along-5)));
        float2 axis=oval?float2(-rotation.y,rotation.x):direction(rng);
        for(int k=0;k<height-3;k++) cut(offset*sign,axis,63+k,radial(k,height,width,rng));
        // The stop test draws a fresh random value on every iteration.
        for(int k=1;k<height-int(rng.below(5));k++) cut(offset*sign,axis,63-k,submerged(k,height,width,rng));
    }
    void iceberg(ulong seed,int2 chunk,int feature) {
        auto rng=grove_stream(seed,chunk,2,feature);
        if(uniform01(rng)>=1.f/(feature?200.f:16.f)) return;
        int x=int(rng.below(16));
        center=chunk*16+int2(x,rng.below(16));
        if(!frozen_sea(writer.region.biome(center,-64))) return;
        ice=feature?BlueIce:PackedIce;
        snowy=fraction(rng)>6305039478318694ul;
        rotation=direction(rng);
        along=11-int(rng.below(5));
        across=3+int(rng.below(3));
        oval=fraction(rng)>6305039478318694ul;
        int height=oval?6+int(rng.below(6)):3+int(rng.below(15));
        if(!oval && fraction(rng)>8106479329266893ul) height+=7+int(rng.below(19));
        int draft=min(18,height+int(rng.below(11)));
        width=height+int(rng.below(7));
        width=min(11,width-int(rng.below(5)));
        int span=oval?along:11;
        for(int dx=-span;dx<span;dx++) for(int dz=-span;dz<span;dz++) {
            int2 d=int2(dx,dz);
            int j=writer.region.index(center+d);
            for(int k=0;k<height;k++) {
                int r=oval?0:radial(k,height,width,rng);
                if(oval || dx<r) deposit(j,d,k,height,span,r,rng);
            }
        }
        smooth(height);
        for(int dx=-span;dx<span;dx++) for(int dz=-span;dz<span;dz++) {
            int2 d=int2(dx,dz);
            int j=writer.region.index(center+d);
            for(int depth=1;depth<draft;depth++) {
                int r=submerged(depth,draft,width,rng);
                if(dx<r) {
                    int a=oval?int(ceil(span*(1.f-float(depth*depth)/float(draft*8)))):span;
                    deposit(j,d,-depth,draft,a,r,rng);
                }
            }
        }
        if(fraction(rng)>(oval?900719925474099ul:6305039478318694ul)) hollow(height,rng);
    }
    bool adjacent(int2 p,int y,uchar block) const {
        int2 d[4]={int2(-1,0),int2(1,0),int2(0,-1),int2(0,1)};
        int j=writer.region.index(p);
        if(writer.region.block(j,y+1)==block || (block==BlueIce && writer.region.block(j,y-1)==block)) return true;
        for(int i=0;i<4;i++) if(writer.region.block(writer.region.index(p+d[i]),y)==block) return true;
        return false;
    }
    static int offset(thread DecorationRandom &rng,int a,int b) {
        int x=int(rng.below(a));
        return x-int(rng.below(b));
    }
    // Ice spikes use the substrate_overworld tag plus snow block and
    // ordinary ice. The disk's explicit target set is narrower.
    static bool patchMaterial(uchar state) {
        return state==Dirt || state==Grass || state==CoarseDirt || state==Podzol || state==Mycelium || state==SnowBlock || state==Ice;
    }
    static bool spikeSpace(uchar state) {
        return !state || patchMaterial(state) || state==RootedDirt || state==MossBlock || state==PaleMoss || state==Mud || state==MuddyRoots;
    }
    void tip(int j,int y) {
        if(j>=0 && spikeSpace(writer.region.block(j,y))) set(j,y,PackedIce);
    }
    void spike(int2 p,int y,thread DecorationRandom &rng) {
        y+=int(rng.below(4));
        int height=7+int(rng.below(4));
        int width=height/4+int(rng.below(2));
        if(width>1 && !rng.below(60)) y+=10+int(rng.below(30));
        // Only rim positions inside the disk consume randomness. Both
        // reflected halves share the same draw and test their own block.
        for(int dy=0;dy<height;dy++) {
            float radius=(1.f-float(dy)/float(height))*float(width);
            int edge=int(ceil(radius));
            for(int x=-edge;x<=edge;x++) for(int z=-edge;z<=edge;z++) {
                float2 d=float2(abs(int2(x,z)))-.25f;
                if((x || z) && dot(d,d)>radius*radius) continue;
                if((abs(x)==edge || abs(z)==edge) && uniform01(rng)>.75f) continue;
                int j=writer.region.index(p+int2(x,z));
                tip(j,y+dy);
                if(dy && edge>1) tip(j,y-dy);
            }
        }
        int base=clamp(width-1,0,1);
        for(int x=-base;x<=base;x++) for(int z=-base;z<=base;z++) {
            int run=x && z?int(rng.below(5)):50;
            int j=writer.region.index(p+int2(x,z));
            for(int level=y-1;level>50 && j>=0;level--) {
                uchar state=writer.region.block(j,level);
                if(state!=PackedIce && !spikeSpace(state)) break;
                set(j,level,PackedIce);
                if(--run<=0) {
                    level-=1+int(rng.below(5));
                    run=int(rng.below(5));
                }
            }
        }
    }
    void patch(int2 p,int y,thread DecorationRandom &rng) {
        int radius=2+int(rng.below(2));
        for(int z=-radius;z<=radius;z++) for(int x=-radius;x<=radius;x++) {
            if(x*x+z*z>radius*radius) continue;
            int j=writer.region.index(p+int2(x,z));
            if(j<0) continue;
            for(int level=y+1;level>=y-1;level--) {
                if(!patchMaterial(writer.region.block(j,level))) continue;
                set(j,level,PackedIce);
                device RegionColumn &c=writer.region.edit(j);
                if(c.y==level) for(int k=0;k<2 && writer.region.cover(j,c,k);k++) c.neighborUpdates|=uchar(64u<<k);
            }
        }
    }
    void spikes(ulong seed,int2 chunk) {
        for(int f=0;f<2;f++) {
            auto rng=grove_stream(seed,chunk,4,f);
            for(int k=0;k<3-f;k++) {
                int x=int(rng.below(16));
                int2 p=chunk*16+int2(x,rng.below(16));
                int j=writer.region.index(p);
                int y=writer.region.motionHeight(j,writer.region.read(j))-f;
                if(writer.region.biome(p,y)!=spike_biome) continue;
                if(!f) while(y> -62 && !writer.region.block(j,y)) y--;
                if(writer.region.block(j,y)!=SnowBlock) continue;
                if(f) patch(p,y,rng);
                else spike(p,y,rng);
            }
        }
    }
    void well(ulong seed,int2 chunk) {
        auto rng=grove_stream(seed,chunk,4,2);
        if(uniform01(rng)>=1.f/1000.f) return;
        int x=int(rng.below(16));
        int2 p=chunk*16+int2(x,rng.below(16));
        int j=writer.region.index(p);
        int y=writer.region.motionHeight(j,writer.region.read(j))-1;
        if(writer.region.block(j,y)!=Sand || writer.region.biome(p,y)!=desert_biome) return;
        for(int z=-2;z<=2;z++) for(int x=-2;x<=2;x++) {
            int col=writer.region.index(p+int2(x,z));
            if(!writer.region.block(col,y-1) || !writer.region.block(col,y-2)) return;
        }
        // TemplateFeature picks a template and a rotation before each
        // placement. The exported box is invariant under the four turns.
        rng.below(1);
        rng.below(4);
        for(int k=0;k<175;k++) {
            uchar state=well_cells[k];
            if(state==255) continue;
            int col=writer.region.index(p+int2(k%5-2,k/5%5-2));
            int level=y-2+k/25;
            set(col,level,state);
            if(state==SmoothSlab+1) writer.region.setVariant(col,level,state,239);
        }
        int2 offsets[5]={int2(0),int2(-1,0),int2(0,1),int2(1,0),int2(0,-1)};
        for(int d=1;d<=2;d++) {
            int col=writer.region.index(p+offsets[rng.below(5)]);
            set(col,y-d,well_sand);
            rng.below(1);
            rng.below(4);
            rng.javaLong();
        }
    }
    void blue(ulong seed,int2 chunk) {
        auto rng=grove_stream(seed,chunk,4,3);
        int count=int(rng.below(20));
        for(int k=0;k<count;k++) {
            int x=int(rng.below(16));
            int2 p=chunk*16+int2(x,rng.below(16));
            int y=30+int(rng.below(32));
            if(!frozen_sea(writer.region.biome(p,y))) continue;
            int j=writer.region.index(p);
            if(writer.region.block(j,y)!=Water && writer.region.block(j,y-1)!=Water) continue;
            if(!adjacent(p,y,PackedIce)) continue;
            set(j,y,BlueIce);
            for(int i=0;i<200;i++) {
                int dy=offset(rng,5,6);
                int spread=3+(dy<2?dy/2:0);
                int dx=offset(rng,spread,spread);
                int2 q=p+int2(dx,offset(rng,spread,spread));
                int target=writer.region.index(q);
                uchar old=writer.region.block(target,y+dy);
                if(old!=Air && old!=Water && old!=PackedIce && old!=Ice) continue;
                if(adjacent(q,y+dy,BlueIce)) set(target,y+dy,BlueIce);
            }
        }
    }
};
// Old-growth boulders run in the same decoration step as icebergs.
// Their changed heights and soil affect both clearance and the later
// conditional tree stream, even when the boulder itself is invisible.
static void forest_rocks(thread PortalWriter &writer,ulong seed,int2 chunk) {
    auto rng=grove_stream(seed,chunk,2,4);
    for(int attempt=0;attempt<2;attempt++) {
        int x=int(rng.below(16));
        int2 p=chunk*16+int2(x,rng.below(16));
        int j=writer.region.index(p);
        int y=writer.region.motionHeight(j,writer.region.read(j));
        if(!old_growth_taiga(writer.region.biome(p,y))) continue;
        while(y> -61) {
            uchar b=writer.region.block(j,y-1);
            if((placement_flags[b]&(1u<<10)) || b==Stone || b==Granite || b==Diorite || b==Andesite || b==Tuff || b==Deepslate) break;
            y--;
        }
        if(y<=-61) continue;
        for(int part=0;part<3;part++) {
            int a=int(rng.below(2));
            int b=int(rng.below(2));
            int c=int(rng.below(2));
            // floor((0.333*(a+b+c)+0.5)^2), for sums 0 through 3.
            int limit=max(0,a+b+c-1);
            for(int dz=-c;dz<=c;dz++) for(int dy=-b;dy<=b;dy++) for(int dx=-a;dx<=a;dx++) {
                if(dx*dx+dy*dy+dz*dz<=limit) writer.set(writer.region.index(p+int2(dx,dz)),y+dy,MossyCobble);
            }
            p.x+=int(rng.below(2))-1;
            y-=int(rng.below(2));
            p.y+=int(rng.below(2))-1;
        }
    }
}

kernel void place_outcrops(constant ulong &seed,constant ulong &zoom,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,device const uchar *cold,device const uint *stamps,device Occupancy *cells,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device atomic_int *emitterY,device const uchar *writers,constant int &wave,device const int2 *chunks,device ColumnAccess *log,device ColumnVersion *pages,device DeepEdits *deep,device atomic_uint *counters,constant WriterLimits &limits,device const uint *jobs,constant uint &stage,uint row [[thread_position_in_grid]]) {
    uint stride=wave< -1?uint(-1-wave):1;
    if(row&(stride-1)) return;
    int tile=wave< -1?int(jobs[row/stride]):int(row);
    if(wave>=0) {
        int x=wave-3*int(row);
        if(x<0 || x>=domain.z) return;
        tile=tiles[row*domain.z+x];
    }
    if(tile<0 || !writers[tile]) return;
    Region r{domain,tiles,cols,quarts,zoom,{cells,{sites,overflow,capacity}},stamps};
    int2 chunk=chunks[tile];
    uint flags=0;
    for(int x=-1;x<=1;x++) for(int z=-1;z<=1;z++) {
        int t=r.tile(chunk+int2(x,z));
        if(t>=0) flags|=cold[t];
    }
    if(!(flags&30)) return;
    FeatureRegion view{r,{log,pages,deep,counters,chunks,limits,wave<0?tile:-1}};
    IceFormation formation{{view,cells,emitterY,false,false}};
    if(!stage) {
        if(!(flags&2)) return;
        formation.iceberg(seed,chunk,0);
        formation.iceberg(seed,chunk,1);
        return;
    }
    if(stage==1) {
        if(flags&4) forest_rocks(formation.writer,seed,chunk);
        return;
    }
    if(flags&8) formation.spikes(seed,chunk);
    if(flags&16) formation.well(seed,chunk);
    if(flags&2) formation.blue(seed,chunk);
}
