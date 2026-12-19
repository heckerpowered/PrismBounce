// The biome filter covers the full quart volume around (9,sea level,9).
// Reuse unzoomed climate values. At a sparse domain edge query the same
// density router directly rather than inventing a neighboring biome.
kernel void monument_sites(constant ulong &world,device const int2 *chunks,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,device const Occupancy *cells,device const uint *removed,device const int4 *table,device int4 *sites,device const PerlinOctave *oct,device const StackLayer *layers,device const int *tree,device atomic_uint *found,uint tile [[thread_position_in_grid]]) {
    int2 chunk=chunks[tile];
    int4 config=table[0];
    int2 grid=int2(floor_div(chunk.x,config.x),floor_div(chunk.y,config.x));
    LegacyStream spread(world+ulong(long(grid.x))*341873128712ul+ulong(long(grid.y))*132897987541ul+ulong(config.z));
    uint range=uint(config.x-config.y);
    int x=spread.below(range);
    x+=spread.below(range);
    int z=spread.below(range);
    z+=spread.below(range);
    if(any(grid*config.x+int2(x,z)/2!=chunk)) return;
    int j=int(tile)*256+8*16+8;
    int y=cols[j].y;
    while(y>=-64 && !original_solid(column_mask(cells,j),ColumnCuts{removed,int(j)},y)) y--;
    int center=quarts[tile*1536+(min(79,(y+1)>>2)+16)*16+10];
    if(!(uint(table[1][center>>5])&(1u<<(center&31)))) return;
    Region region{domain,tiles,cols,quarts,0};
    for(int v=-5;v<=9;v++) for(int u=-5;u<=9;u++) {
        int2 q=chunk*4+int2(u,v);
        int t=region.tile(q>>2);
        for(int k=8;k<=23;k++) {
            int b=t<0?climate_at_quart(int3(q.x,k,q.y),oct,layers,tree):int(quarts[t*1536+(k+16)*16+(q.y&3)*4+(q.x&3)]);
            if(!(uint(table[2][b>>5])&(1u<<(b&31)))) return;
        }
    }
    LegacyStream rng=village_random(world,chunk);
    int4 site=int4(chunk*16-29,rng.below(4),1);
    // The random-spread separation guarantees disjoint 4x4 tile footprints.
    for(int v=-2;v<=1;v++) for(int u=-2;u<=1;u++) {
        int t=region.tile(chunk+int2(u,v));
        if(t>=0) sites[t]=site;
    }
    atomic_fetch_add_explicit(found,1u,memory_order_relaxed);
}

inline int2 monument_coordinates(int2 p,int dir) {
    if(dir==0) return int2(p.x,57-p.y);
    if(dir==1) return p.yx;
    if(dir==2) return p;
    return int2(p.y,57-p.x);
}

// Only write the tile that is currently entitled to run. This preserves
// neighboring reads of OCEAN_FLOOR before and after the structure step.
kernel void place_monuments(constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const int4 *starts,device const uchar *table,device Occupancy *cells,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device atomic_int *emitterY,device const uchar *writers,constant int &wave,device const int2 *chunks,device ColumnAccess *log,device ColumnVersion *pages,device DeepEdits *deep,device atomic_uint *counters,constant WriterLimits &limits,device const uint *jobs,uint row [[threadgroup_position_in_grid]],uint lane [[thread_index_in_simdgroup]]) {
    int tile=wave< -1?int(jobs[row]):int(row);
    if(wave>=0) {
        int x=wave-3*int(row);
        if(x<0 || x>=domain.z) return;
        tile=tiles[row*domain.z+x];
    }
    if(tile<0 || !writers[tile] || !starts[tile].w) return;
    int4 site=starts[tile];
    Region r{domain,tiles,cols,nullptr,0,{cells,{sites,overflow,capacity}}};
    FeatureRegion view{r,{log,pages,deep,counters,chunks,limits,wave<0?tile:-1}};
    // Foundations, shells and the new ocean floor read only the column
    // being written. Keep Y ordered and give each lane disjoint columns.
    view.history.lane=lane;
    PortalWriter writer{view,cells,emitterY,false,false};
    for(int i=int(lane);i<256;i+=LakeLanes) {
        int j=tile*256+i;
        int2 p=monument_coordinates(chunks[tile]*16+int2(i&15,i>>4)-site.xy,site.z);
        device const uchar *column=table+48+((p.y+5)*68+p.x+5)*27;
        if(column[0]!=255) for(int y=38;y> -63;y--) {
            uchar state=view.block(j,y);
            if(state && state!=Water && state!=Lava) break;
            writer.set(j,y,column[0]);
        }
        for(int k=1;k<27;k++) {
            uchar state=column[k];
            if(state==255) continue;
            int y=k+38;
            uchar old=view.block(j,y);
            if(state==old) continue;
            if((state==Air || state==Water) && (old==Water || old==Ice || old==PackedIce || old==BlueIce)) continue;
            writer.set(j,y,state);
        }
        device RegionColumn &c=view.edit(j);
        int top=max(64,int(c.oceanFloor));
        while(top>=-64) {
            uchar state=view.block(j,top);
            if(state && !contains_water(state) && !lichen_state(state)) break;
            top--;
        }
        c.oceanFloor=top;
    }
}
