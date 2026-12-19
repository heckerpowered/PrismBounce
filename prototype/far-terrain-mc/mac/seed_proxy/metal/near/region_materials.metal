// One palette per world. Draw order matters even for bands that overlap.
kernel void clay_bands(constant ulong &world,device uchar *bands,uint i [[thread_position_in_grid]]) {
    Rng source=DecorationRandom(world).source.fork();
    Rng rng(source.a^0x16568f44636e3bc9ul,source.b^0xc1fdd67395e0296cul);
    for(int y=0;y<192;y++) bands[y]=Terracotta;
    for(int y=0;y<192;y++) {
        y+=rng.bounded(5)+1;
        if(y<192) bands[y]=OrangeClay;
    }
    for(int layer=0;layer<3;layer++) {
        int count=rng.bounded(10)+6;
        for(int k=0;k<count;k++) {
            int width=rng.bounded(3)+(layer==1?2:1);
            int start=rng.bounded(192);
            for(int y=start;y<min(start+width,192);y++) bands[y]=layer==0?YellowClay:layer==1?BrownClay:RedClay;
        }
    }
    int count=rng.bounded(7)+9;
    for(int y=0;y<192 && count>0;y+=rng.bounded(16)+4,count--) {
        bands[y]=WhiteClay;
        if(y>1 && (rng.next()&1)) bands[y-1]=LightGrayClay;
        if(y<191 && (rng.next()&1)) bands[y+1]=LightGrayClay;
    }
}

struct SurfaceRules {
    device const int4 *code;
    device const uchar *bands;
    device const PerlinOctave *oct;
    device const StackLayer *layers;
    int2 pos;
    int depth;
    float surface;
    bool steep;

    uchar state(int biome,int y,int above,bool ceiling,int water,uchar fallback=Stone) const {
        int2 span=code[biome].xy;
        for(int pc=span.x;pc<span.y;) {
            int4 ins=code[pc];
            bool test;
            switch(ins.x&255) {
                case 0: return uchar(ins.y);
                case 1: {
                    int offset=int(floor(region_noise(11,pos,oct,layers)*4.f+.5f));
                    return bands[(y+192+offset)%192];
                }
                case 2: test=water==-65 || y+above*ins.w>=water+ins.y+depth*ins.z; break;
                case 3: test=y+above*ins.w>=ins.y+depth*ins.z; break;
                case 4: test=ceiling; break;
                case 5: {
                    int extra=ins.w ? int((region_noise(48,pos,oct,layers)+1.f)*.5f*float(ins.w)) : 0;
                    test=above<=1+ins.y+depth*ins.z+extra;
                    break;
                }
                case 6: test=steep; break;
                case 7: test=depth<=0; break;
                default: {
                    float v=ins.y==47?surface:region_noise(ins.y,pos,oct,layers);
                    test=v>=as_type<float>(ins.z) && v<=as_type<float>(ins.w);
                }
            }
            pc+=(test!=bool(ins.x&256))?1:(ins.x>>16);
        }
        return fallback;
    }
};

kernel void region_soil(device const int2 *chunks,device const PerlinOctave *oct,device const StackLayer *layers,constant ulong &world,constant ulong &zoom,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,device const int4 *code,device const uchar *bands,device Occupancy *occupancy,device const uint *removed,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,uint j [[thread_position_in_grid]]) {
    Region r{domain,tiles,cols,quarts,zoom};
    MineralSites replacements{sites,overflow,capacity};
    int x=j&15,z=(j>>4)&15;
    int2 p=chunks[j/256]*16+int2(x,z);
    device RegionColumn &c=cols[j];
    auto mask=column_mask(occupancy,j);
    ColumnCuts cuts{removed,int(j)};
    c.surfaceBiome=uchar(r.biome(p,c.y));
    // The biome just above the original terrain was resolved before the
    // pillars. Decoration will use the final post-carving height.
    for(int d=0;d<31;d++) c.strata[d]=Stone;
    c.neighborUpdates=0;
    // The material traversal processes negative X and negative Z first.
    int east=x<15?cols[j+1].terrainFloor:c.y;
    int south=z<15?cols[j+16].terrainFloor:c.y;
    bool steep=east-cols[j-(x>0)].y<=-4 || south-cols[j-16*(z>0)].y>=4;
    Rng random=DecorationRandom(world).source.fork();
    // minecraft:deepslate is a separate positional stream. Only
    // heights 1..7 need a draw. Height zero is always below the gradient.
    Rng key=Rng(random.a^0x907ddbc8bae95dcful,random.b^0xcfada31a09f26a63ul).fork();
    uint deep=1;
    for(int y=1;y<8;y++) {
        Rng draw(key.a^ulong(location_hash(p.x,y,p.y)),key.b);
        if(uint(draw.next()>>61)<uint(8-y)) deep|=1u<<y;
    }
    c.deepslate=uchar(deep);
    random.a^=ulong(location_hash(p.x,0,p.y));
    float surface=region_noise(47,p,oct,layers);
    int depth=int(surface*2.75f+3.f+float(random.next()>>11)*0x1p-55f);
    int minY=max(-64,int(c.preliminary)+depth-8);
    if(c.y<minY) return;
    c.thickness=uchar(clamp(depth,0,min(c.y-minY,31)));
    SurfaceRules rules{code,bands,oct,layers,p,depth,surface,steep};
    int above=0,water=-65;
    bool carvedGrass=false;
    for(int y=c.y;y>=minY;y--) {
        if(!original_solid(mask,cuts,y)) {
            carvedGrass=false;
            if(mask.fluid(y)) {
                if(water==-65) water=y+1;
            } else {
                water=-65;
                above=0;
            }
            continue;
        }
        above++;

        int d=c.y-y;
        int biome=d==0 ? c.surfaceBiome : r.biome(p,y);
        uchar state=rules.state(biome,y,above,!original_solid(mask,cuts,y-1),water);
        // Surface rules replace the default block only. The earlier noise
        // pass has already assigned vein ore or filler in these locations.
        // Leave the base rock here so deposit_material resolves it once.
        if(state!=Stone && y>=-60 && y<50 && carved_solid(mask,cuts,y) && replacements.find(j,y)!=255) state=Stone;
        // CarvingMask visits each vertical run from the top down. A
        // removed grass or mycelium cell resurfaces the exposed dirt,
        // including shelves far below WORLD_SURFACE. MaterialSystem asks
        // for depth one on both sides of that cell.
        if(!carved_solid(mask,cuts,y)) {
            carvedGrass|=state==Grass || state==Mycelium;
        } else {
            if(carvedGrass && state==Dirt)
                state=rules.state(biome,y,1,true,mask.fluid(y+1)?y+1:-65,Dirt);
            carvedGrass=false;
        }
        if(carved_solid(mask,cuts,y) && (state==Air || state==Water)) {
            set_cell(occupancy,j,y,false,state==Water || mask.fluid(y));
        }
        if(d==0) c.soil=state;
        else if(d<32) c.strata[d-1]=state;
        else if(carved_solid(mask,cuts,y) && state!=Stone && state!=Air && state!=Water) replacements.access(j,y,deep_material_key(state));
    }
}

// A zoomed biome is selected among eight jittered quart centers. The
// centers that can serve a 4x4 footprint lie in its 3x3 quart neighborhood.
// Only visit vertical sections touched by the +/- boundary of such centers.
kernel void sulfur_sections(device const int2 *chunks,constant int4 &domain,device const int *tiles,device const uchar *quarts,device uint *masks,uint id [[thread_position_in_grid]]) {
    int2 q=chunks[id>>4]*4+int2(id&3,(id>>2)&3);
    uint bits=0;
    for(int dx=-1;dx<=1;dx++) for(int dz=-1;dz<=1;dz++) {
        int2 at=q+int2(dx,dz);
        int2 local=(at>>2)-domain.xy;
        if(any(local<0) || any(local>=domain.zw)) continue;
        int t=tiles[local.y*domain.z+local.x];
        if(t<0) continue;
        device const uchar *column=quarts+t*1536+(at.y&3)*4+(at.x&3);
        for(int k=0;k<96;k++) if(column[k*16]==54) {
            bits|=1u<<(max(0,k-1)>>2);
            bits|=1u<<(min(95,k+1)>>2);
        }
    }
    masks[id]=bits;
}

// Worldgen uses underground material as a fallback after veins and the
// surface rules. Even a hidden exclusion changes the subsequent coal draws.
kernel void sulfur_bands(device const int2 *chunks,device const PerlinOctave *oct,device const StackLayer *layers,constant ulong &zoom,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,device const uint *masks,device const Occupancy *cells,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device const uint *cuts,uint j [[thread_position_in_grid]]) {
    uint bits=masks[(j>>8)*16+((j>>4)&12)+((j>>2)&3)];
    if(!bits) return;
    Region r{domain,tiles,cols,quarts,zoom};
    MineralSites materials{sites,overflow,capacity};
    int2 p=chunks[j/256]*16+int2(j&15,(j>>4)&15);
    device RegionColumn &c=cols[j];
    StackRef2 ref=stacks[46];
    for(;bits;bits&=bits-1) {
        int first=int(ctz(bits))*16-64;
        for(int y=first;y<=min(first+15,c.y);y++) {
            if(column_mask(cells,j).bedrock(y) || !carved_solid(column_mask(cells,j),ColumnCuts{cuts,int(j)},y)) continue;
            int d=c.y-y;
            if(d<32 && (d?c.strata[d-1]:c.soil)!=Stone) continue;
            if(r.biome(p,y)!=54) continue;
            if(materials.find(j,y)!=255) continue;
            float v=stack_get(layers+ref.first,ref.count,oct,Wide(p.x),Wide(y),Wide(p.y));
            uchar state=(v>=-.4f && v<=-.1f) || v>.4f?Cinnabar:v>=0?Sulfur:Stone;
            if(state==Stone) continue;
            if(!d) c.soil=state;
            else if(d<32) c.strata[d-1]=state;
            else materials.access(j,y,deep_material_key(state));
        }
    }
}
