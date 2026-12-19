// SinglePieceStructure queries the unmodified noise surface at four
// corners, then the biome at the occupied block in the chunk center.
// Only the decoration pass uses MOTION_BLOCKING_NO_LEAVES for elevation.
kernel void temple_sites(constant ulong &world,device const int2 *chunks,device const RegionColumn *cols,device const uchar *quarts,device const int4 *table,device uint *temples,device uint *pages,device uint *claimed,device atomic_uint *count,device atomic_uint *found,uint tile [[thread_position_in_grid]]) {
    int2 chunk=chunks[tile];
    int4 cfg=table[0];
    int2 grid=int2(floor_div(chunk.x,cfg.x),floor_div(chunk.y,cfg.x));
    LegacyStream spread(world+ulong(long(grid.x))*341873128712ul+ulong(long(grid.y))*132897987541ul+ulong(cfg.z));
    int x=spread.below(cfg.x-cfg.y),z=spread.below(cfg.x-cfg.y);
    if(any(chunk!=grid*cfg.x+int2(x,z))) return;
    int j=int(tile)*256;
    if(min(min(cols[j].y,cols[j+12].y),min(cols[j+240].y,cols[j+252].y))<63) return;
    int y=clamp(cols[j+136].y,-64,319);
    int biome=quarts[tile*1536+((y>>2)+16)*16+10];
    if(!(uint(table[1][biome>>5])&(1u<<(biome&31)))) return;
    LegacyStream layout=village_random(world,chunk);
    temples[tile]=1+layout.below(4);
    atomic_fetch_add_explicit(found,1u,memory_order_relaxed);
    if(claimed[tile]) return;
    claimed[tile]=1;
    pages[atomic_fetch_add_explicit(count,1u,memory_order_relaxed)]=tile;
}

// Reserve relative addresses so retries can change the elevation without
// mutating the model table read by the other writers in the same pass.
kernel void temple_cells(constant ulong &world,device const int2 *chunks,device const uint *temples,device const uint4 *table,device const uint *pages,device uint *stamps,device atomic_uint *overflow,uint page [[thread_position_in_grid]]) {
    uint tile=pages[page];
    if(!temples[tile]) return;
    uint4 row=table[2+temples[tile]];
    auto rng=grove_stream(world,chunks[tile],0,table[0].w);
    uint draws=0;
    for(uint k=0;k<row.y;k++) {
        uint4 cell=table[row.x+k];
        uint value=cell.w;
        for(;draws<cell.x;draws++) if(uniform01(rng)>=.4f && draws+1==cell.x) value=table[2].x;
        uint base=stamp_base(stamps,tile*256+cell.y);
        uint count=stamps[base]+1;
        if(count>=stamp_stride(stamps,tile)) {
            atomic_store_explicit(overflow,1u,memory_order_relaxed);
            return;
        }
        stamps[base+count]=value|(cell.z<<22);
        stamps[base]=count;
    }
}

kernel void place_temples(constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uint *stamps,device Occupancy *cells,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device atomic_int *emitterY,device const uchar *writers,constant int &wave,device const int2 *chunks,device const uint *temples,device const uint4 *table,device ColumnAccess *log,device ColumnVersion *pages,device DeepEdits *deep,device atomic_uint *counters,constant WriterLimits &limits,device const uint *jobs,uint row [[thread_position_in_grid]]) {
    uint stride=wave< -1?uint(-1-wave):1;
    if(row&(stride-1)) return;
    int tile=wave< -1?int(jobs[row/stride]):int(row);
    if(wave>=0) {
        int x=wave-3*int(row);
        if(x<0 || x>=domain.z) return;
        tile=tiles[row*domain.z+x];
    }
    if(tile<0 || !writers[tile] || !temples[tile] || !stamps[tile]) return;
    Region r{domain,tiles,cols,nullptr,0,{cells,{sites,overflow,capacity}},stamps};
    FeatureRegion view{r,{log,pages,deep,counters,chunks,limits,wave<0?tile:-1}};
    PortalWriter writer{view,cells,emitterY,false,false};
    uint4 rowInfo=table[2+temples[tile]];
    int sum=0;
    for(uint z=0;z<rowInfo.w;z++) for(uint x=0;x<rowInfo.z;x++) {
        int j=256*tile+int(z*16+x);
        sum+=view.motionHeight(j,view.read(j),true);
    }
    int ground=sum/int(rowInfo.w*rowInfo.z);
    for(uint z=0;z<rowInfo.w;z++) for(uint x=0;x<rowInfo.z;x++) {
        int j=256*tile+int(z*16+x);
        uint base=stamp_base(stamps,j);
        for(uint k=1;k<=stamps[base];k++) {
            uint entry=stamps[base+k];
            int level=int(entry>>22);
            if(level<384 || level>=512) continue;
            view.edit(j).preliminary=short(ground);
            writer.set(j,ground+level-388,uchar(entry>>14));
        }
    }
}
