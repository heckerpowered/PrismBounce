// The three pieces share a pivot after the template offsets. A rotated
// basement can reach a neighboring chunk even when the doorway does not.
inline int3 igloo_position(int3 p,int rotation) {
    int3 pivot=int3(3,0,5);
    return pivot+city_turn(p-pivot,rotation);
}

kernel void igloo_sites(constant ulong &world,device const int2 *chunks,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,device const int4 *table,device int4 *sites,device uint *pages,device uint *claimed,device atomic_uint *count,uint tile [[thread_position_in_grid]]) {
    int2 chunk=chunks[tile];
    int4 cfg=table[0];
    int2 grid=int2(floor_div(chunk.x,cfg.x),floor_div(chunk.y,cfg.x));
    LegacyStream spread(world+ulong(long(grid.x))*341873128712ul+ulong(long(grid.y))*132897987541ul+ulong(cfg.z));
    int x=spread.below(cfg.x-cfg.y),z=spread.below(cfg.x-cfg.y);
    if(any(chunk!=grid*cfg.x+int2(x,z))) return;
    int y=clamp(cols[tile*256+136].y,-64,319);
    int biome=quarts[tile*1536+((y>>2)+16)*16+10];
    if(!(uint(table[1][biome>>5])&(1u<<(biome&31)))) return;
    LegacyStream layout=village_random(world,chunk);
    int turn=layout.below(4);
    bool basement=layout.bits(26)<(1u<<25);
    layout.bits(27);
    int depth=basement?4+layout.below(8):0;
    Region r{domain,tiles,cols,quarts,0};
    int2 origin=chunk*16;
    int entrance=r.index(origin+igloo_position(int3(3,0,0),turn).xz);
    if(entrance<0) return;
    int2 a=origin+igloo_position(int3(0,0,basement?-2:0),turn).xz;
    int2 b=origin+igloo_position(int3(6,0,7),turn).xz;
    int2 lo=min(a,b)>>4,hi=max(a,b)>>4;
    for(int v=lo.y;v<=hi.y;v++) for(int u=lo.x;u<=hi.x;u++) {
        int target=r.tile(int2(u,v));
        if(target<0) continue;
        sites[target]=int4(origin,entrance,1+turn+4*depth);
        if(claimed[target]) continue;
        claimed[target]=1;
        pages[atomic_fetch_add_explicit(count,1u,memory_order_relaxed)]=target;
    }
}

// Each receiving chunk clips the same layout to its own columns. The
// ground query uses WORLD_SURFACE_WG after surface building and carving.
kernel void igloo_cells(device const int2 *chunks,device const int4 *sites,device const int4 *table,device const uint *pages,device RegionColumn *cols,device const Occupancy *cells,device atomic_uint *minerals,device atomic_uint *overflow,constant uint &capacity,device uint *stamps,device atomic_int *emitterY,device const uchar *emission,uint page [[thread_position_in_grid]]) {
    uint tile=pages[page];
    int4 site=sites[tile];
    if(!site.w) return;
    Region r{int4(0),nullptr,cols,nullptr,0,{cells,{minerals,overflow,capacity}}};
    int rotation=(site.w-1)&3,depth=(site.w-1)>>2;
    int ground=cols[site.z].y;
    for(int piece=depth;piece>=0;piece--) {
        int4 row=table[piece==0?2:piece==depth?4:3];
        int level=ground-3*(piece==depth && depth?depth+1:piece);
        for(int i=row.x;i<row.y;i+=2) {
            int4 cell=table[i];
            int3 p=igloo_position(cell.xyz,rotation);
            int2 local=site.xy+p.xz-chunks[tile]*16;
            if(any(local<0) || any(local>=16)) continue;
            int y=level+p.y;
            if(y< -64 || y>319) continue;
            int j=256*int(tile)+16*local.y+local.x;
            uint value=table[i+1][rotation];
            if(cell.w && !depth && r.block(j,y-1)!=Air) value=table[0].w;
            uint base=stamp_base(stamps,j);
            uint n=stamps[base]+1;
            if(n>=stamp_stride(stamps,tile)) {
                atomic_store_explicit(overflow,1u,memory_order_relaxed);
                return;
            }
            stamps[base+n]=value|(uint(y+64)<<22);
            stamps[base]=n;
            if(emission[value&16383u]) atomic_fetch_max_explicit(emitterY+tile,y,memory_order_relaxed);
        }
    }
}
