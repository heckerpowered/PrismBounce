// The placement height is measured across the unrotated template at the
// start chunk. Rotation instead determines which chunks receive its blocks.
struct Shipwreck {
    int4 origin; // XYZ, template row
    int4 style;  // rotation, palette, beached, reserved
};

kernel void shipwreck_sites(constant ulong &world,device const int2 *chunks,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,device const uint *cuts,device const int4 *table,device Shipwreck *sites,device uint *pages,device uint *claimed,device atomic_uint *count,uint tile [[thread_position_in_grid]]) {
    int2 chunk=chunks[tile];
    int4 cfg=table[0];
    int2 grid=int2(floor_div(chunk.x,cfg.x),floor_div(chunk.y,cfg.x));
    LegacyStream spread(world+ulong(long(grid.x))*341873128712ul+ulong(long(grid.y))*132897987541ul+ulong(cfg.z));
    int x=spread.below(cfg.x-cfg.y);
    int z=spread.below(cfg.x-cfg.y);
    if(any(chunk!=grid*cfg.x+int2(x,z))) return;
    int j=int(tile)*256+136;
    int original=ColumnCuts{cuts,j}.highest();
    int style=-1;
    for(int t=0;t<2;t++) {
        int at=max(original,t?cols[j].y:cols[j].oceanFloor)+1;
        int b=quarts[tile*1536+(min(at>>2,79)+16)*16+10];
        if(uint(table[1+t][b>>5])&(1u<<(b&31))) {
            style=t;
            break;
        }
    }
    if(style<0) return;
    LegacyStream layout=village_random(world,chunk);
    int turn=layout.below(4);
    int index=layout.below(table[3][style]);
    int row=table[4+(style?table[3].x:0)+index].x;
    int4 size=table[row];
    int2 pos=chunk*16;
    int3 pivot=int3(4,0,15);
    int2 lo=pos+(pivot+city_turn(-pivot,turn)).xz;
    int2 hi=lo+city_turn(size.xyz-1,turn).xz;
    int2 first=min(lo,hi)>>4;
    int2 last=max(lo,hi)>>4;
    int sum=0,low=320;
    Region r{domain,tiles,cols,quarts,0};
    for(int v=0;v<size.z;v++) for(int u=0;u<size.x;u++) {
        int at=r.index(pos+int2(u,v));
        if(at<0) return;
        int h=1+(style?cols[at].y:cols[at].oceanFloor);
        sum+=h;
        low=min(low,h);
    }
    int y=sum/(size.x*size.z);
    if(style) {
        auto beach=grove_stream(world,first,0,cfg.w);
        y=low-size.y/2-int(beach.below(3));
    }
    LegacyStream palette(ulong(location_hash(pos.x,y,pos.y)));
    int choice=palette.below(size.w);
    // Candidate separation is larger than the largest projected footprint.
    for(int v=first.y;v<=last.y;v++) for(int u=first.x;u<=last.x;u++) {
        int k=r.tile(int2(u,v));
        if(k<0) continue;
        sites[k]={int4(pos.x,y,pos.y,row),int4(turn,choice,style,0)};
        if(!claimed[k]) {
            claimed[k]=1;
            pages[atomic_fetch_add_explicit(count,1u,memory_order_relaxed)]=k;
        }
    }
}

kernel void shipwreck_cells(device const int2 *chunks,device const Shipwreck *sites,device const int4 *table,device const uint *pages,device uint *stamps,device const Occupancy *cells,device atomic_uint *overflow,uint i [[thread_position_in_grid]]) {
    uint tile=pages[i>>8],lane=i&255u,j=tile*256+lane;
    Shipwreck site=sites[tile];
    int row=site.origin.w;
    if(!row) return;
    int3 pivot=int3(4,0,15);
    int2 pos=chunks[tile]*16+int2(lane&15,lane>>4);
    int2 d=pos-site.origin.xz;
    int2 uv=(pivot+city_turn(int3(d.x,0,d.y)-pivot,(-site.style.x)&3)).xz;
    int4 size=table[row];
    if(any(uv<0) || any(uv>=size.xz)) return;
    int4 column=table[row+1+uv.y*size.x+uv.x];
    uint base=stamp_base(stamps,j);
    uint count=stamps[base];
    for(int k=0;k<column.y;k++) {
        int4 block=table[column.x+k];
        int y=site.origin.y+block.x;
        if(y< -64 || y>319) continue;
        int wet=int(column_mask(cells,j).fluid(y));
        uint state=uint(table[block.y+site.style.y*2+wet][site.style.x]);
        if(!state) continue;
        if(count+1>=stamp_stride(stamps,tile)) {
            atomic_store_explicit(overflow,1u,memory_order_relaxed);
            return;
        }
        stamps[base+(++count)]=state|(uint(y+64)<<22);
    }
    stamps[base]=count;
}
