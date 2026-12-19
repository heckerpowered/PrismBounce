// The two column extensions run on opposite sides of the material rules.
// Noise coordinates use the same split precision as the terrain router.
inline float scaled_surface_noise(int stack,int2 p,Wide scale,device const PerlinOctave *oct,device const StackLayer *layers) {
    StackRef2 ref=stacks[stack];
    return stack_get(layers+ref.first,ref.count,oct,Wide(p.x)*scale,Wide(0),Wide(p.y)*scale);
}
// Only eroded mesas and frozen seas can extend the original terrain
// during surfacing. Reserve the entire build height for either. Elsewhere
// a cut entirely in air can never affect material or remove a later pillar.
// Discard both halves of its (rock,cut) marker before packing.
kernel void occupancy_sizes(device const int2 *chunks,constant ulong &zoom,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,constant uint &first,device uint *cuts,device uint2 *sizes,device const HeightMasks *volume,uint tile [[threadgroup_position_in_grid]],uint lane [[thread_index_in_simdgroup]]) {
    Region r{domain,tiles,cols,quarts,zoom};
    int2 origin=chunks[first+tile]*16;
    uint levels=0,wet=0;
    for(uint k=lane;k<256;k+=32) {
        device RegionColumn &c=cols[(first+tile)*256+k];
        c.biome=uchar(r.biome(origin+int2(k&15,k>>4),c.y+1));
        c.terrainFloor=short(c.y);
        uint need=(c.biome==eroded_badlands || frozen_sea(c.biome))?12u:uint(c.y+96)>>5;
        levels=max(levels,need);
        for(uint w=0;w<12;w++) if(volume[tile*256+k].water[w]) wet|=1u<<w;
    }
    levels=simd_max(levels);
    // The packer copies every column up to the shared tile bound.
    // A short column can have open markers next to a much taller one.
    // Clear only the levels omitted for the entire tile.
    uint keep=(1u<<levels)-1;
    for(uint k=lane;k<256;k+=32) {
        uint j=(first+tile)*256+k;
        device RegionColumn &c=cols[j];
        for(uint bits=uint(c.trunk)&~keep;bits;bits&=bits-1) clear_cuts(cuts,j,ctz(bits),~0u);
        c.trunk&=ushort(keep);
    }
    // A prefix sum of the masks is reversible by differencing adjacent
    // entries. Mask sums are bounded by 4095 times the batch size.
    wet=simd_or(wet)&keep;
    if(!lane) sizes[tile]=uint2(levels+popcount(wet),wet);
}

kernel void region_mesas(device const int2 *chunks,device const PerlinOctave *oct,device const StackLayer *layers,constant ulong &zoom,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,device Occupancy *occupancy,device uint *removed,uint j [[thread_position_in_grid]]) {
    device RegionColumn &c=cols[j];
    int2 p=chunks[j/256]*16+int2(j&15,(j>>4)&15);
    if(c.biome!=eroded_badlands || (c.wet&1)) return;
    float pillar=min(abs(region_noise(6,p,oct,layers)*8.25f),scaled_surface_noise(4,p,Wide(.2f,-2.98023224e-9f),oct,layers)*15.f);
    if(pillar<=0.f) return;
    float peak=ceil(abs(scaled_surface_noise(5,p,Wide(.75f),oct,layers))*75.f)+24.f;
    int top=min(319,int(floor(64.f+min(pillar*pillar*2.5f,peak))));
    if(top<=c.y) return;
    auto mask=column_mask(occupancy,j);
    for(int y=c.y+1;y<=top;y++) {
        // This part of the pillar started as air. Preserve any fluid
        // mask while turning a carver's open marker into a removed cell.
        set_cell(occupancy,j,y,!extension_cut(mask,ColumnCuts{removed,int(j)},y),mask.fluid(y));
    }
    int rise=top-c.y;
    c.rock=rise>=32?~0u:~((~c.rock)<<rise);
    c.wet=rise>=32?0:c.wet<<rise;
    c.soil=Stone;
    c.y=top;
}

// The three-dimensional iceberg feature later uses these exact states,
// including open cells and underwater tails, to decide which RNG draws occur.
kernel void region_ice_sheet(device const int2 *chunks,device const PerlinOctave *oct,device const StackLayer *layers,constant ulong &world,constant ulong &zoom,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,device Occupancy *occupancy,device const uint *removed,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device const uchar *perm,uint j [[thread_position_in_grid]]) {
    device RegionColumn &c=cols[j];
    if(!frozen_sea(c.biome)) {
        if(c.y!=c.terrainFloor) {
            Region r{domain,tiles,cols,quarts,zoom};
            int2 p=chunks[j/256]*16+int2(j&15,(j>>4)&15);
            c.biome=uchar(r.biome(p,c.y+1));
        }
        return;
    }
    int2 p=chunks[j/256]*16+int2(j&15,(j>>4)&15);
    float ice=min(abs(region_noise(18,p,oct,layers)*8.25f),scaled_surface_noise(16,p,Wide(1.28f,2.86102295e-8f),oct,layers)*15.f);
    if(ice<=1.8f) return;
    float peak=ceil(abs(scaled_surface_noise(17,p,Wide(1.17f,4.29153442e-8f),oct,layers))*60.f)+14.f;
    float height=min(ice*ice*1.2f,peak);
    if(c.biome==deep_frozen_ocean || frozen_temperature(perm,p,0)>.1f) height-=2.f;
    if(height<=2.f) return;
    int bottom=int(56.f-height);
    int top=min(320,int(63.f+height));
    Rng rng=DecorationRandom(world).source.fork();
    rng.a^=ulong(location_hash(p.x,0,p.y));
    Rng depthSource=rng;
    int depth=int(region_noise(47,p,oct,layers)*2.75f+3.f+float(depthSource.next()>>11)*0x1p-55f);
    int minY=max(-64,int(c.preliminary)+depth-8);
    int snow=int(rng.bounded(4))+3;
    int snowLine=int(rng.bounded(10))+81;
    int newTop=c.y;
    auto mask=column_mask(occupancy,j);
    MineralSites materials{sites,overflow,capacity};
    for(int y=top-1;y>=minY;y--) {
        if(original_solid(mask,ColumnCuts{removed,int(j)},y)) continue;
        bool water=mask.fluid(y);
        if(water && (y<=bottom || y>=63)) continue;
        ulong u=rng.next()>>11;
        if(u<=(water?1351079888211148ul:90071992547409ul)) continue;
        uchar state=y>snowLine && snow>0?SnowBlock:PackedIce;
        if(state==SnowBlock) snow--;
        // The carver sees a finished pillar. The placement and snow
        // allowance draws still happened even when this cell is cut out.
        if(extension_cut(mask,ColumnCuts{removed,int(j)},y)) continue;
        if(y>newTop) {
            // Rebase the inline material window once, on the first hit.
            int rise=y-c.y;
            for(int d=31;d>=0;d--) {
                uchar old=d?c.strata[d-1]:c.soil;
                if(c.y-d>=-64 && d+rise>=32 && old!=Stone && old!=Air && old!=Water && carved_solid(mask,ColumnCuts{removed,int(j)},c.y-d)) materials.access(j,c.y-d,deep_material_key(old),true);
                if(d+rise<32) c.strata[d+rise-1]=old;
            }
            for(int d=1;d<min(rise,32);d++) c.strata[d-1]=Stone;
            newTop=y;
        }
        set_cell(occupancy,j,y,true,false);
        int d=newTop-y;
        if(!d) c.soil=state;
        else if(d<32) c.strata[d-1]=state;
        else materials.access(j,y,deep_material_key(state),true);
    }
    if(newTop!=c.y) {
        Region r{domain,tiles,cols,quarts,zoom};
        c.y=newTop;
        c.surfaceBiome=uchar(r.biome(p,newTop));
        c.biome=uchar(r.biome(p,newTop+1));
    }
}
