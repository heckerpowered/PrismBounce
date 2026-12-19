inline bool lichen_state(uchar state) { return state==GlowLichen; }
inline bool aquatic_plant(uint state) {
    return (state>=Kelp && state<=SeaUpper) || (state>=CoralTop && state<=SeaPickle) || state==WetSmallDrip || state==WetBigDrip || state==WetBigStem || state==WetPointed;
}
inline bool contains_water(uint state) { return state==Water || aquatic_plant(state) || state==WetRoots || state==WetMangroveLeaves; }

// In an open cell the sparse site can encode a plant, or a lichen mask
// in [192,254]. Keep geometry variants out of the 8-bit physical palette.
inline uint plant_key(uchar state) {
    return state>=Kelp ? uint(state-Kelp+MossTip+1) : uint(state);
}
// A deep lava cell needs light storage even though it blocks skylight.
constant uint buried_lava=191;
static_assert(GlowLichen-Kelp+MossTip+1<=buried_lava,"Overlapping sparse plant and fluid codes");

inline bool stamped_kind(uchar s) { return s>GlowLichen || s==BrickStairs || s==ChiseledBrick || s==YellowClay || s==Cobweb || s==MuddyRoots; }

inline bool mine_open(uchar state) { return state>=Cobweb && state<SmoothBasalt && state!=Spawner; }
inline bool ground_plant(uchar s) {
    return (s>=ShortGrass && s<=LargeFern) || (s>=Dandelion && s<=FernUpper) ||
        s==Litter || (s>=SporeBlossom && s<=WhiteTulip) || (s>=PinkPetals && s<CherryX) || s==Pumpkin || s==Sunflower || s==SunflowerUpper || s==BerryBush || (s>=VineE && s<=VineN) || s==MossCarpet || s==MossStrand || s==MossTip || s==PaleCarpet || s==ClosedEyeblossom || s==BlueOrchid || s==BrownMushroom || s==RedMushroom || s==RedShrub || s==ShelfMushroom || s==ShortDryGrass || s==TallDryGrass || s==HangingRoots || s==VineUp || s==LilyPad || s==DeadBush || s==FireflyBush || s==SugarCane;
}
constant int missing_quart_biome=41;
struct FeatureDomain {
    uint4 volume;     // Includes features with a displaced origin.
    uint4 local;      // Biome selection within the origin chunk.
    uint cave[16];    // Possible 16-high bands for each 4x4 footprint.
};
static_assert(sizeof(FeatureDomain)==FeatureDomainBytes,"feature domain layout");
struct BiomeRule {
    uint grass, foliage, dry;
    float temp;
    uint features[4];
    uint water,environment; // bits 0..3 disks, 4..5 lakes, 6 swamp grass tint, 7..9 springs, 10..14 cave formations
};
struct StateInfo { float shade; int opacity, permeable, renderFlags; };
// Retain the top 32 density bits below a surface, plus a separate vegetation span.
// No proxy vertices or previously generated blocks are inputs to this representation.
// Keep ordinary foliage inline. Branches across a ravine can sit an
// entire world height above the receiving terrain. Such writes use sparse
// Y slots, including during speculative decoration.
constant int inline_cover=RegionCover;
struct RegionColumn {
    int y;
    uint rock;
    uchar soil, deepslate, thickness, biome;
    ushort high, motion, trunk;
    uchar surfaceBiome, cover[inline_cover];
    short preliminary; // Reused after surfacing for a relative template foundation.
    uchar strata[31];
    uchar neighborUpdates; // six tree neighbor faces, then two post-processing positions above soil
    uint wet;
    // OCEAN_FLOOR tracks features. OCEAN_FLOOR_WG stops after carving.
    short oceanFloor, terrainFloor;
};
static_assert(sizeof(RegionColumn)==ColumnBytes,"column layout");
inline bool deep_rock(device const RegionColumn &c,int y) {
    return y<0 || (y<8 && ((c.deepslate>>(y&7))&1u));
}
// region_heights needs both full vertical masks only while processing
// one lattice batch. The resident world uses a dense rock prefix and
// separate water planes only at the levels that contain fluid.
struct HeightMasks { uint rock[12],water[12]; };
static_assert(sizeof(HeightMasks)==96,"height mask layout");

// The directory precedes the mask planes. All addresses are absolute
// word offsets so growth of the backing buffer cannot invalidate them.
// Only nonempty fluid planes require a row of 256 words.
struct Occupancy {
    uint rock,levels;
    atomic_uint water[12];
    uint pool,slots;
    uchar foundation[256];
};
static_assert(sizeof(Occupancy)==OccupancyBytes && WaterPageWords==256,"tile mask directory");

struct ColumnMask {
    device const Occupancy *tiles;
    uint j;
    uint levels() const { return tiles[j>>8].levels; }
    uint rockIndex(uint w) const { return tiles[j>>8].rock+w*256+(j&255u); }
    uint wetPlane(uint w) const { return atomic_load_explicit(&tiles[j>>8].water[w],memory_order_relaxed); }
    bool bedrock(int y) const { return y>=-64 && y<=-60 && ((tiles[j>>8].foundation[j&255]>>(y+64))&1u); }
    uint rockWord(uint w) const {
        return w<levels()?reinterpret_cast<device const uint *>(tiles)[rockIndex(w)]:0;
    }
    uint fluidWord(uint w) const {
        uint first=w<levels()?wetPlane(w):0;
        return first?reinterpret_cast<device const uint *>(tiles)[first+(j&255u)]:0;
    }
    bool solid(int y) const { return ((rockWord(uint(y+64)>>5)>>(y&31))&1u)!=0; }
    bool fluid(int y) const { return ((fluidWord(uint(y+64)>>5)>>(y&31))&1u)!=0; }
    int highestY(bool water) const {
        for(int i=int(levels())-1;i>=0;i--) {
            uint word=water?fluidWord(i):rockWord(i);
            if(word) return i*32-33-int(clz(word));
        }
        return -65;
    }
    uint fromTop(int y,bool water) const {
        if(y< -64) return 0;
        int i=(y+64)>>5,shift=31-(y&31);
        uint chunk=(water?fluidWord(i):rockWord(i))<<shift;
        if(i && shift) chunk|=(water?fluidWord(i-1):rockWord(i-1))>>(32-shift);
        return reverse_bits(chunk);
    }
};
inline ColumnMask column_mask(device const Occupancy *tiles,uint j) { return {tiles,j}; }

// An initially dry level can acquire water in surface rules, a spring
// or a later template. All cells of the same layer claim the same
// pre-cleared plane, without waiting on another lane to initialize it.
__attribute__((noinline)) uint open_water_plane(device Occupancy *tiles,uint tile,uint w) {
    device Occupancy &t=tiles[tile];
    uint key=tile*12+w+1;
    uint index=uint((ulong(key*0x9e3779b9u)*t.slots)>>32);
    device atomic_uint *pool=reinterpret_cast<device atomic_uint *>(tiles)+t.pool;
    for(uint n=0;n<min(t.slots,2048u);n++) {
        device atomic_uint *slot=pool+1+index;
        uint owner=atomic_load_explicit(slot,memory_order_relaxed);
        while(!owner && !atomic_compare_exchange_weak_explicit(slot,&owner,key,memory_order_relaxed,memory_order_relaxed)) {}
        if(!owner || owner==key) {
            uint first=t.pool+t.slots+1+index*WaterPageWords;
            if(!owner) atomic_fetch_add_explicit(pool,1u,memory_order_relaxed);
            atomic_store_explicit(&t.water[w],first,memory_order_relaxed);
            return first;
        }
        if(++index==t.slots) index=0;
    }
    atomic_fetch_or_explicit(pool,0x80000000u,memory_order_relaxed);
    return 0;
}
inline void set_cell(device Occupancy *tiles,uint j,int y,bool rock,bool water) {
    auto mask=column_mask(tiles,j);
    uint w=uint(y+64)>>5;
    if(w>=mask.levels()) return;
    uint flag=1u<<(y&31);
    device uint *words=reinterpret_cast<device uint *>(tiles);
    device uint &r=words[mask.rockIndex(w)];
    r=rock?r|flag:r&~flag;
    uint at=mask.wetPlane(w);
    if(!at && water) at=open_water_plane(tiles,j>>8,w);
    if(at) {
        device uint &f=words[at+(j&255)];
        f=water?f|flag:f&~flag;
    }
}

// Each mask row covers two 16-column X runs and one 32-block Y
// interval. Caves only remove material from a fraction of the rows.
// After the tunnel union, no new cut bits can appear. An absent row
// therefore stays empty through the final exposure of carved surfaces.
struct ColumnCuts {
    device const uint *rows;
    int j;
    uint word(int w) const {
        uint base=rows[(j>>5)*12+w];
        return base?rows[base+(j&31)]:0;
    }
    bool at(int y) const { return y>=-64 && y<=319 && ((word((y+64)>>5)>>(y&31))&1u); }
    int highest() const {
        for(int i=11;i>=0;i--) {
            uint bits=word(i);
            if(bits) return i*32-33-int(clz(bits));
        }
        return -65;
    }
};
inline void clear_cuts(device uint *rows,int j,int w,uint bits) {
    uint base=rows[(j>>5)*12+w];
    if(base) rows[base+(j&31)]&=~bits;
}

kernel void pack_occupancy(device const HeightMasks *volume,device const uint2 *sizes,constant uint2 &range,device Occupancy *out,device const int2 *chunks,constant ulong &world,device uint *cuts,constant uint2 &reserve,uint i [[thread_position_in_grid]]) {
    uint tile=i>>8;
    uint j=range.x*256+i;
    uint wet=sizes[tile+1].y-sizes[tile].y;
    uint count=sizes[tile+1].x-sizes[tile].x-popcount(wet);
    uint firstRock=(range.y+sizes[tile].x)*256;
    // Vanilla applies bedrock_floor before ores and carvers. Restore
    // only cuts across original rock, never fill a natural opening.
    int2 p=chunks[j>>8]*16+int2(j&15,(j>>4)&15);
    Rng base=DecorationRandom(world).source.fork();
    Rng floorKey=Rng(base.a^0xbbf7928b7bf1d285ul,base.b^0xc4dc7cf90e1b3b94ul).fork();
    uint foundation=1;
    for(uint k=1;k<5;k++) {
        Rng draw(floorKey.a^ulong(location_hash(p.x,int(k)-64,p.y)),floorKey.b);
        if(uint(draw.next()>>40)*5u<((5u-k)<<24)) foundation|=1u<<k;
    }
    uint carved=ColumnCuts{cuts,int(j)}.word(0);
    foundation&=volume[i].rock[0]^carved;
    if(carved&foundation) clear_cuts(cuts,j,0,foundation);
    device Occupancy &t=out[j>>8];
    uint local=i&255;
    t.foundation[local]=uchar(foundation);
    if(!local) {
        t.rock=firstRock;
        t.levels=count;
        t.pool=reserve.x;
        t.slots=reserve.y;
    }
    device uint *words=reinterpret_cast<device uint *>(out);
    uint cursor=firstRock+count*256;
    for(uint w=0;w<count;w++) {
        words[firstRock+w*256+local]=volume[i].rock[w]|(w?0:foundation);
        bool active=wet&(1u<<w);
        if(!local) atomic_store_explicit(&t.water[w],active?cursor:0u,memory_order_relaxed);
        if(active) {
            words[cursor+local]=volume[i].water[w]&~(w?0:foundation);
            cursor+=256;
        }
    }
}

// Until expose_carved_surface, two bits describe the uncarved rock and
// the result of carving. (rock,cut) is 10 for solid, 01 for removed,
// 00 for open, 11 for a carver crossing an already open position.
// The last case matters when a later surface extension fills that cell.
// The water mask is independent and never changes its interpretation.
inline bool original_solid(ColumnMask mask,ColumnCuts cuts,int y) {
    return mask.solid(y)!=cuts.at(y);
}
inline bool carved_solid(ColumnMask mask,ColumnCuts cuts,int y) {
    return mask.solid(y) && !cuts.at(y);
}
inline bool extension_cut(ColumnMask mask,ColumnCuts cuts,int y) {
    return mask.solid(y) && cuts.at(y);
}

// The first non-stone replacement wins in the vanilla Z,X,feature order.
// Decorative stone variants can replace one another until a non-stone
// replacement succeeds. A site can be reached only from its 3x3 neighborhood.
struct Vein {
    int feature,count,size,low,high;
    bool triangle;
};
constant Vein deposits[]={
    {0,7,33,0,160,false}, {1,14,33,-64,319,false},
    {2,1,64,64,128,false}, {3,2,64,0,60,false},
    {4,1,64,64,128,false}, {5,2,64,0,60,false},
    {6,1,64,64,128,false}, {7,2,64,0,60,false},
    {8,2,64,-64,0,false},
    {9,30,17,136,319,false}, {11,90,9,80,384,true}, {12,10,9,-24,56,true},
    {13,10,4,-64,72,false}, {16,4,8,-64,15,false}, {17,8,8,-96,-32,true},
    {21,4,8,-144,16,true}, {22,2,7,-32,32,true}, {23,4,7,-64,64,false},
    {24,16,20,-16,112,true}, {25,16,10,-16,112,true}, {27,46,33,-64,256,false},
    {28,50,9,32,256,false}, {33,100,3,-16,480,true},
    // These veins advance the random stream on each eligible voxel.
    {10,20,17,0,192,true}, {14,4,9,-64,32,true}, {15,1,9,-64,-48,false},
    {18,7,4,-144,16,true}, {19,2,8,-64,-4,false}, {20,1,12,-144,16,true}
};
static_assert(sizeof(deposits)/sizeof(Vein)==WideDeposits+NarrowDeposits+DependentDeposits,"ore job counts");
inline uint mineral_bit(int feature) { return 1u<<(feature==33?29:feature); }
inline uint writer_rank(int2 writer,int2 target) {
    int2 d=writer-(target>>4)+1;
    return uint(d.x+3*d.y);
}
// Even the largest non-stone vein reaches less than eight blocks
// (33/8 + 1/2 + 33/16). A target can only be reached from its tile
// and three neighbors. Keep their order, freeing four bits for the ore.
inline uint first_ore_writer(uint j) { return ((j>>3)&1u)+3*((j>>7)&1u); }
inline uint ore_writer(uint j,uint owner) { return first_ore_writer(j)+owner+(owner>>1); }
inline bool placed_ore(uint key) { return key>=16 && key<80; }
inline uint ore_rank(uint j,uint key) { return ore_writer(j,(key>>4)-1u); }
inline bool later_ore(uint j,uint key,int2 chunk,int2 p) {
    return placed_ore(key) && ore_rank(j,key)>writer_rank(chunk,p);
}
inline bool ore_substrate(uchar b) {
    return b==Gravel || b==Clay || b==CoalOre || b==IronOre || b==GoldOre || b==RedstoneOre ||
           b==DiamondOre || b==LapisOre || b==CopperOre || b==EmeraldOre;
}
// Classes of first-writer-wins deposits by decoration index. Decorative
// stone (2..8), magma and disks use their own placement rules.
constant uchar deposit_class[]={0,1, 255,255,255,255,255,255,255, 2,3, 4,4,4, 5,5, 6,6, 7,7,7,7, 8,8, 9,9, 255,10,11, 255,255,255,255, 12};
inline uint mineral_key(int2 writer,int2 target,int feature,uint j) {
    uint rank=writer_rank(writer,target);
    if(feature>=2 && feature<=8) return 254u-(4*rank+uint(feature-2)/2);
    uint local=rank-first_ore_writer(j);
    uint order=local-local/3;
    return (order+1)*16+deposit_class[feature];
}
constant uchar ore_kinds[]={Dirt,Gravel,CoalOre,CoalOre,IronOre,GoldOre,RedstoneOre,DiamondOre,LapisOre,CopperOre,Clay,GoldOre,EmeraldOre};
constant uchar stone_kinds[]={Granite,Diorite,Andesite,Tuff};
// Keys 80..127 are reserved for the original deep surface, outside
// the local 32-level window. Neither veins nor growth may replace it.
constant uchar deep_materials[]={SnowBlock,Powder,Grass,Dirt,PackedIce,Ice,Gravel,Sand,Podzol,CoarseDirt,Calcite,Sandstone,RedSand,RedSandstone,Terracotta,OrangeClay,WhiteClay,YellowClay,BrownClay,RedClay,LightGrayClay,Mycelium,Mud,Sulfur,Cinnabar,BlueIce,SmoothBasalt,Amethyst,BuddingAmethyst,Crystal,CoralBlock,MossBlock,Dripstone};
inline uint deep_material_key(uchar state) {
    for(uint k=0;k<sizeof(deep_materials);k++) if(deep_materials[k]==state) return 80+k;
    return 255;
}
inline bool deep_surface(uint key) { return key>=80 && key<128; }
// Lowest priority numbers win. Vein ores use otherwise unused keys below
// the first deposit (16). Their fillers may be replaced by ordinary ores.
// Structure keys must end before the first vein filler.
constant uint raw_iron_key=1,raw_copper_key=2,vein_iron_key=4,vein_copper_key=5;
constant uint tuff_key=217,granite_key=218;
constant uchar structure_materials[]={Air,Stone,Netherrack,Obsidian,CryingObsidian,MagmaBlock,GoldBlock,StoneBrick,CrackedBrick,MossyBrick,BrickStairs,BrickWall,BrickSlab,BrickSlab+1,BrickSlab+2,MossySlab,MossySlab+1,MossySlab+2,SmoothSlab,SmoothSlab+1,SmoothSlab+2,PlainSlab,PlainSlab+1,PlainSlab+2,ChiseledBrick,IronBars,Chest,Lava,Dirt,Grass,Cobble,MossyCobble,Gravel,Sand,OakLog,OakPlanks,Prismarine,PrismarineBricks,DarkPrismarine,SeaLantern,WetSponge,Clay,Sandstone,RootedDirt,DarkLog,DarkPlanks,Spawner,Cobweb,WallTorch,Pointed,MuddyRoots,MangroveLog,MangroveRoots,Chain,OakFence,OakFence+1,OakFence+2,OakFence+3,Cactus};
static_assert(128+sizeof(structure_materials)+255-GlowLichen<=tuff_key,"overlapping template and vein identifiers");
inline uchar mineral_state(uint key) {
    if(key==raw_iron_key) return RawIron;
    if(key==raw_copper_key) return RawCopper;
    if(key==vein_iron_key) return DeepIron;
    if(key==vein_copper_key) return CopperOre;
    if(key==tuff_key) return Tuff;
    if(key==granite_key) return Granite;
    if(key>=128 && key<128+sizeof(structure_materials)) return structure_materials[key-128];
    if(key>=128+sizeof(structure_materials) && key<tuff_key) return uchar(GlowLichen+1+key-128-sizeof(structure_materials));
    if(deep_surface(key)) return deep_materials[key-80];
    if(key==255) return Stone;
    if(key>granite_key) return stone_kinds[(254-key)&3u];
    return ore_kinds[key&15u];
}

// Each 64-tile shard packs 14 column bits, a model/voxel discriminator
// and nine Y bits. A sparse model override never replaces the voxel tag.
// Order-independent min updates also allow the dependent coal pass to
// distinguish earlier exclusions from writes scheduled later in the world.
struct MineralSites {
    device atomic_uint *table;
    device atomic_uint *overflow;
    uint shardCount;

    uint access(int j,int y,uint key,bool replace=false,uint missing=255) const {
        // Stripe 32-column runs across shards. A compact vein-rich biome
        // must not exhaust a single table while neighboring ones sit idle.
        constexpr uint capacity=MineralSlots;
        uint row=uint(j)>>5;
        uint page=row/shardCount;
        uint site=((page*32+(uint(j)&31u))<<10)+uint(y+64);
        // Mapping the product's upper word to the range uses all slots,
        // including in a shard with a non-power-of-two capacity.
        uint at=uint((ulong(site*0x9e3779b9u)*capacity)>>32);
        // Rotate each group of rows by a different amount. When the
        // shard count divides the XZ stride, always routing the same
        // chunk edges into the same buckets concentrates cross-border
        // deposit records. Page is still part of the key, so this
        // permutation cannot alias any two columns within a shard.
        uint rotation=uint((ulong(page*0x9e3779b9u)*shardCount)>>32);
        uint shardIndex=row-page*shardCount+rotation;
        if(shardIndex>=shardCount) shardIndex-=shardCount;
        device atomic_uint *shard=table+shardIndex*capacity;
        // Walk short contiguous runs. The stride in runs is coprime to
        // 18,432, so a long collision chain cannot trap a search in one
        // part of a shard. Inserts and misses must visit the same slots.
        static_assert(capacity==8u*18432u,"update mineral probe stride");
        uint index=at;
        for(uint probe=0;probe<4096u;probe++) {
            device atomic_uint *slot=shard+index;
            index+=(probe&7u)==7u?8u*8191u-7u:1u;
            if(index>=capacity) index-=capacity;
            uint v=atomic_load_explicit(slot,memory_order_relaxed);
            // All 256 placement identifiers are legal above the inline
            // cover. Only an empty hash slot implies missing geometry.
            if(v==0xffffffffu && !replace && key==255) return missing;
            while(v==0xffffffffu || (v>>8)==site) {
                uint old=v&255;
                bool replaceFiller=(old==granite_key || old==tuff_key) && key>granite_key && key<255;
                if(!replace && !replaceFiller && (old<=key || (old>=80 && old<tuff_key))) return old;
                if(atomic_compare_exchange_weak_explicit(slot,&v,(site<<8)|key,memory_order_relaxed,memory_order_relaxed)) return key;
            }
        }
        atomic_store_explicit(overflow,2u,memory_order_relaxed);
        return 255;
    }
    uint find(int j,int y) const { return access(j,y,255); }
    uchar overhang(int j,int y) const {
        return uchar(access(j,y,255,false,Air));
    }
    void setOverhang(int j,int y,uchar state) const { access(j,y,uint(state),true); }
    // Codes 384..511 lie between voxel and model slots. Only [-6,7]
    // can change grade: a 64-block vein centered at 0 reaches down to -6.
    uint grade(int j,int y) const { return find(j,y+400); }
    void noteGrade(int j,int y,uint key) const { access(j,y+400,key); }
    uint variant(int j,int y) const { return find(j,y+512); }
    void setVariant(int j,int y,uint index) const { access(j,y+512,index,true); }
};
// Preserve the existing 152-byte diagnostic format even when the
// working set stores the upper part of a tree in the sparse table.
struct DumpColumn { uchar bytes[DumpBytes]; };
kernel void export_columns(device const RegionColumn *cols,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,constant uint &first,device DumpColumn *output,uint local [[thread_position_in_grid]]) {
    uint j=first+local;
    device const RegionColumn &c=cols[j];
    device const uchar *src=reinterpret_cast<device const uchar *>(&c);
    device uchar *dst=output[local].bytes;
    MineralSites minerals{sites,overflow,capacity};
    constexpr int prefix=19;
    for(int i=0;i<prefix+inline_cover;i++) dst[i]=src[i];
    dst[9]=c.strata[0]; // The diagnostic layout keeps the first subsurface material.
    for(int k=inline_cover;k<DumpCover;k++) dst[prefix+k]=k<c.high?minerals.overhang(j,c.y+1+k):uchar(Air);
    for(int i=prefix+inline_cover;i<ColumnBytes;i++) dst[i+DumpCover-inline_cover]=src[i];
}
struct Subsurface {
    device const Occupancy *cells;
    MineralSites minerals;

    __attribute__((noinline)) uchar block(int j,int y,device const RegionColumn &column) const {
        if(y< -64 || y>319) return Air;
        if(!cells) return Stone;
        if(column_mask(cells,j).solid(y)) {
            if(column_mask(cells,j).bedrock(y)) return Bedrock;
            uint key=minerals.find(j,y);
            if(key==255 && deep_rock(column,y)) return Deepslate;
            return mineral_state(key);
        }
        uint key=minerals.find(j,y);
        // Only rock cells encode mineral priority. In an opening the same
        // sparse slot stores vegetation, or a reverse-ordered lichen mask.
        if(key<=MossTip) return uchar(key);
        if(key==buried_lava) return Lava;
        if(key>=192 && key<255) return GlowLichen;
        if(key>MossTip && key<=MossTip+GlowLichen-Kelp) return uchar(Kelp+key-MossTip-1);
        return column_mask(cells,j).fluid(y)?Water:Air;
    }
};
// Only a tile crossed by a template uses these pages. The first word
// of each column is a count. The other words pack Y, the physical
// placement predicates and the full model identity in draw order.
// Each page begins with its column stride and village event index.
inline uint stamp_stride(device const uint *stamps,uint tile) {
    return stamps[stamps[tile]];
}
inline uint stamp_base(device const uint *stamps,int j) {
    uint page=stamps[j>>8];
    return page?page+StampHeaderWords+uint(j&255)*stamps[page]:0u;
}
inline bool model_face_visible(uint state,int cull,thread const uint *adj,device const uchar *sides,uint count) {
    return cull<0 || sides[6*(state*count+adj[cull])+cull]!=0;
}

struct Region {
    int4 domain;
    device const int *tiles;
    device RegionColumn *cols;
    device const uchar *quarts;
    ulong zoom;
    Subsurface subsurface;
    device const uint *stamps;
    device const uchar *climate;
    int tile(int2 chunk) const {
        int2 c=chunk-domain.xy;
        return any(c<0) || any(c>=domain.zw) ? -1 : tiles[c.y*domain.z+c.x];
    }
    int index(int2 pos) const {
        int t=tile(pos>>4);
        return t<0 ? -1 : t*256+(pos.y&15)*16+(pos.x&15);
    }
    int biome(int2 p, int y) const {
        bool tie;
        int3 q=biome_quart(zoom,int3(p.x,y,p.y),tie);
        return biomeAtQuart(q);
    }
    int biomeAtQuart(int3 q) const {
        int t=tile(q.xz>>2);
        if(t<0) return missing_quart_biome;
        return quarts[t*1536+(clamp(q.y,-16,79)+16)*16+(q.z&3)*4+(q.x&3)];
    }
    uchar block(int j,int y) const {
        if(j<0) return Air;
        return at(j,y,cols[j]);
    }
    // Both ore variants have the same feature predicates. Only material
    // and ray queries need the original grade after decorative stone.
    uint model(int j,int y,uchar state) const {
        if(y<8 && ore_substrate(state) && deep_rock(cols[j],y)) {
            if(y>=-6) {
                uint grade=subsurface.minerals.grade(j,y);
                if(grade!=255 && (y>=0 || mineral_state(grade)!=Tuff)) return state;
            }
            switch(state) {
                case CoalOre: return DeepCoalModel;
                case GoldOre: return DeepGoldModel;
                case RedstoneOre: return DeepRedstoneModel;
                case DiamondOre: return DeepDiamondModel;
                case LapisOre: return DeepLapisModel;
                case EmeraldOre: return DeepEmeraldModel;
                case IronOre: return DeepIron;
                case CopperOre: return subsurface.minerals.find(j,y)==vein_copper_key?CopperOre:DeepCopper;
            }
        }
        return placement(j,y,state);
    }
    uint placement(int j,int y,uchar state,int foundation=-1024) const {
        if(state==well_sand) return well_sand_model;
        if(state==SmoothSlab+1 && subsurface.minerals.variant(j,y)==239) return well_slab_model;
        if(state==WallTorch || state==Pointed || state==WetPointed) {
            uint variant=subsurface.minerals.variant(j,y);
            if(state==WallTorch) return variant<4?WallTorchModels+variant:uint(state);
            return variant<40?PointedModels+variant:uint(state);
        }
        if(state==Pumpkin) {
            uint variant=subsurface.minerals.variant(j,y);
            return variant>=240 && variant<244?pile_models[variant-240]:uint(state);
        }
        if((state>=Litter && state<=SeaPickle) || state==CaveVine || state==CaveVinePlant || (state>=SmallDrip && state<=WetBigStem)) {
            uint variant=subsurface.minerals.variant(j,y);
            if(variant==255) return state;
            switch(state) {
                case Litter: return LitterModels+variant;
                case CoralBlock: return CoralBlockModels+variant;
                case CoralTop: return CoralTopModels+variant;
                case CoralWall: return CoralWallModels+variant;
                case SeaPickle: return SeaPickleModels+variant;
                case CaveVine: case CaveVinePlant: return CaveVineModels+2*(state-CaveVine)+variant;
                case SmallDrip: case WetSmallDrip: return SmallDripModels+8*(state-SmallDrip)+variant;
                case BigDrip: case WetBigDrip: return BigDripModels+4*(state-BigDrip)+variant;
                default: return BigStemModels+4*(state-BigStem)+variant;
            }
        }
        if(state==Cocoa || state==RedCap || state==BrownCap || state==PinkPetals || state==Wildflowers || state==ShelfMushroom || state==PaleCarpet || state==Crystal) {
            uint variant=subsurface.minerals.variant(j,y);
            if(variant==255) return state;
            switch(state) {
                case Cocoa: return CocoaModels+variant;
                case RedCap: return RedCapModels+variant;
                case BrownCap: return BrownCapModels+variant;
                case PinkPetals: return PetalModels+variant;
                case Wildflowers: return WildflowerModels+variant;
                case PaleCarpet: return CarpetModels+variant;
                case Crystal: return CrystalModels+variant;
                default: return ShelfModels+variant;
            }
        }
        if(state!=GlowLichen && !stamped_kind(state)) return state;
        if(state!=GlowLichen) {
            uint base=stamps?stamp_base(stamps,j):0;
            for(int k=base?int(stamps[base]):0;k>0;k--) {
                uint value=stamps[base+k];
                if(uchar(value>>14)!=state) continue;
                int level=int((value>>22)&511);
                // Codes 384..397 are relative to the temple ground height
                // observed by this writer. Other templates use absolute Y.
                int at=level<384?level-64:(foundation==-1024?cols[j].preliminary:foundation)+level-388;
                if(at==y) return value&16383u;
            }
            if(state<=GlowLichen) return state;
            atomic_store_explicit(subsurface.minerals.overflow,512u+uint(state),memory_order_relaxed);
            return Air;
        }
        if(y-cols[j].y>inline_cover) return uint(GlowLichen)+subsurface.minerals.variant(j,y);
        uint key=subsurface.minerals.find(j,y);
        return key>=192 && key<255 ? uint(GlowLichen)+254-key : uint(GlowLichen);
    }
    // The resource compiler checks identical light, AO and cull data for
    // both ore grades. Lookup of the actual face or path vertex uses model().
    __attribute__((noinline)) uint neighborModel(int j,int y) const { return placement(j,y,block(j,y)); }
    uchar at(int j,int y,device const RegionColumn &c) const {
        int d=y-c.y;
        if(d>c.high) return Air;
        if(d>inline_cover) return subsurface.minerals.overhang(j,y);
        if(d>0) return c.cover[d-1];
        if(d==0) return c.soil;
        if(d<=-32) return subsurface.block(j,y,c);
        if(!(c.rock&(1u<<(-d)))) {
            uchar cover=c.strata[-d-1];
            if(ground_plant(cover) || lichen_state(cover) || aquatic_plant(cover) || mine_open(cover)) return cover;
            return (c.wet>>(-d))&1u ? Water : Air;
        }
        return c.strata[-d-1];
    }
};
// Only depth varies along a vertical line of climate queries. The two
// identical surface tables give the same horizontal minimum at every Y.
// Other leaves retain their independent depth intervals and biome IDs.
inline long depth_distance(int depth,int lo,int hi) {
    long d=max(0,max(lo-depth,depth-hi));
    return d*d;
}
kernel void region_quarts(device const int2 *chunks,device const PerlinOctave *oct,device const StackLayer *layers,device const int *tree,device uchar *quarts,device const int *profile,uint i [[thread_position_in_grid]]) {
    int2 p=chunks[i/16]*4+int2(i&3,(i>>2)&3);
    int2 block=p*4;
    RouterTables router{oct,layers};
    ClimateColumns col{router,block.x,0,block.y};
    float k[6]={col.n230(),col.n232(),col.n17(),col.n20(),col.n36(),col.n23()};
    int q[7]={int(k[0]*10000.f),int(k[1]*10000.f),int(k[2]*10000.f),int(k[3]*10000.f),profile[0],int(k[5]*10000.f),0};
    auto best=closest_climate(tree,q);
    device const int *nodes=tree+2;
    int count=profile[2];
    bool fallback=count<0 || best.tiedBiome || nodes[17*best.leaf+4]!=profile[0] || nodes[17*best.leaf+11]!=profile[0];
    long horizontal[8];
    for(int j=0;j<count;j++) {
        device const int *leaf=nodes+17*profile[3+j];
        horizontal[j]=climate_distance(leaf,q)-depth_distance(q[4],leaf[4],leaf[11]);
    }
    #pragma clang loop unroll(disable)
    for(int a=0;a<96;a++) {
        int y=a-16;
        ClimateAtSurface e{router,block.x,y*4,block.y,k};
        int depth=int(e.n38()*10000.f);
        long distance=best.minimum+min(depth_distance(depth,profile[0],profile[0]),depth_distance(depth,profile[1],profile[1]));
        int biome=best.biome;
        bool tied=false;
        for(int j=0;j<count;j++) {
            device const int *leaf=nodes+17*profile[3+j];
            long d=horizontal[j]+depth_distance(depth,leaf[4],leaf[11]);
            if(d<distance) { distance=d;biome=leaf[16];tied=false; }
            else if(d==distance && biome!=leaf[16]) tied=true;
        }
        // The original nearest-leaf search includes the previous query's
        // tie preference. It also handles arbitrary unpaired data packs.
        if(fallback || tied) biome=climate_at_quart(int3(p.x,y,p.y),oct,layers,tree);
        quarts[(i/16)*1536+16*a+(i&15)]=uchar(biome);
    }
}
// Four adjacent interpolation cells share an edge. A 16x16 tile therefore
// needs 5x5 independent noise columns instead of 4x4 copies of four corners.
// Each occupied tile needs its four lattice corners. The same set, shifted
// by (-1,-1), owns the four aquifer neighborhoods. Deduplicate by integer
// coordinates, including sparse holes and the high edge of the solve.
kernel void region_sites(device const int *tiles,constant int4 &domain,constant uint2 &batch,device int *lookup,device int2 *sites,device atomic_uint &count,uint i [[thread_position_in_grid]]) {
    int2 corner=int2(i%uint(domain.z+1),i/uint(domain.z+1));
    bool used=false;
    for(int k=0;k<4;k++) {
        int2 c=corner-int2(k&1,k>>1);
        if(any(c<0) || any(c>=domain.zw)) continue;
        uint tile=uint(tiles[c.y*domain.z+c.x]);
        used|=tile>=batch.x && tile<batch.y;
    }
    if(!used) { lookup[i]=-1;return; }
    uint site=atomic_fetch_add_explicit(&count,1u,memory_order_relaxed);
    lookup[i]=int(site);
    sites[site]=(domain.xy+corner)*16;
}

// Volume and isolated-point evaluations have different cache domains in
// the noise router. Share equal queries only within the same domain.
kernel void region_quart_sites(device const int2 *sites,device const PerlinOctave *oct,device const StackLayer *layers,device int2 *xz,device short2 *heights,uint i [[thread_position_in_grid]]) {
    int2 p=sites[i>>4]+4*int2(i&3,(i>>2)&3);
    RouterTables t{oct,layers};
    xz[i]=p;
    heights[i]=short2(short(fts_point(t,p.x,p.y)),short(fts_volume(t,p.x,p.y)));
}

kernel void region_fluid_grid(device const int2 *sites,device const PerlinOctave *oct,device const StackLayer *layers,constant int4 &domain,device const int *lookup,device const short2 *heights,device short *grid,uint i [[thread_position_in_grid]]) {
    int k=i%GRID_N;
    int2 rel=int2(k%GRID_W,k/GRID_W)-int2(12,4);
    int2 q=4*aq_origin(sites[i/GRID_N])+rel;
    int2 cell=(q>>2)-domain.xy;
    int site=any(cell<0)||any(cell>domain.zw)?-1:lookup[cell.y*(domain.z+1)+cell.x];
    bool volume=all(rel>=0) && all(rel<=6);
    if(site>=0) {
        short2 v=heights[site*16+(q.y&3)*4+(q.x&3)];
        grid[i]=volume?v.y:v.x;
        return;
    }
    // An aquifer can consult a surface just outside the current batch.
    RouterTables t{oct,layers};
    grid[i]=short(volume?fts_volume(t,4*q.x,4*q.y):fts_point(t,4*q.x,4*q.y));
}

kernel void region_graph(device const int2 *xz,device const PerlinOctave *oct,device const StackLayer *layers,device float4 *coefficients,uint i [[thread_position_in_grid]]) {
    int2 p=xz[i];
    RouterTables t{oct,layers};
    ColumnA c{t,p.x,0,p.y};
    coefficients[i]=float4(c.n36(),c.n47(),c.n54(),c.n160());
}
// A subvolume can be left unevaluated only when all contributing
// density corners are negative AND no other stage can restore a solid.
// One SIMD group covers the complete 5 x 5 horizontal corner lattice.
// Write the largest needed Y knot to each of the four shared pages.
kernel void region_roofs(device const int2 *chunks,constant uint &first,constant int4 &domain,device const int *lookup,device const PerlinOctave *oct,device const StackLayer *layers,device const float4 *coefficients,device const short *grid,device const CitySlice *structures,device uint *tops,device atomic_uint *pageTops,uint tile [[threadgroup_position_in_grid]],uint lane [[thread_index_in_simdgroup]]) {
    int2 chunk=chunks[first+tile];
    int2 local=chunk-domain.xy;
    int stride=domain.z+1,base=local.y*stride+local.x;
    uint4 pages=uint4(lookup[base],lookup[base+1],lookup[base+stride],lookup[base+stride+1]);
    // The blend factor is clamped. Each limit is a weighted sum
    // of smeared Perlin gradients with at most two unit components.
    // Include rounding and smearing slack and fail open for unknown stacks.
    StackRef2 a=blends[0].min_limit,b=blends[0].max_limit;
    float lo=lane<uint(a.count)?abs(layers[a.first+lane].amplitude):0.f;
    float hi=lane<uint(b.count)?abs(layers[b.first+lane].amplitude):0.f;
    float2 sums=simd_sum(float2(lo,hi));
    bool bounded=uint(a.count)<=32 && uint(b.count)<=32 && all(sums<=1.001f);
    int roof=62;
    if(lane<25 && bounded) {
        int2 q=int2(lane%5,lane/5);
        uint index=16*pages[(q.y>>2)*2+(q.x>>2)]+(q.y&3)*4+(q.x&3);
        float4 v=coefficients[index];
        float terms[4]={v.x,v.y,v.z,v.w};
        int2 p=chunk*16+4*q;
        RouterTables t{oct,layers};
        // The slide above 256 is strictly negative. Below this,
        // n188 is at most n62 for n62 in [-1000,0). An uncertain corner
        // still needs both its exact endpoints, including the one above.
        for(int y=248;y>=64;y-=8) {
            CornerEval c{t,p.x,y,p.y,terms};
            float trend=c.n59();
            if(!(trend>=-996.f && trend< -2.2f)) { roof=y+7; break; }
        }
    }
    int peak=-32768;
    for(uint k=lane;k<4*49;k+=32) {
        uint q=k%49;
        peak=max(peak,int(grid[pages[k/49]*GRID_N+(q/7+4)*GRID_W+q%7+12]));
    }
    int skip=(floor_div(simd_max(peak)+20,12)+1)*12+10;
    roof=max(simd_max(roof),max(skip,structures[first+tile].range.z));
    uint last=bounded?min(48u,uint(roof+64)/8+1):48u;
    if(!lane) tops[tile]=last;
    if(lane<4) atomic_fetch_max_explicit(pageTops+pages[lane],last,memory_order_relaxed);
}

inline void compute_knot(device const int2 *xz,device const PerlinOctave *oct,device const StackLayer *layers,device const float4 *coefficients,device float *knots,uint2 id) {
    int2 p=xz[id.x];
    float4 values=coefficients[id.x];
    float terms[4]={values.x,values.y,values.z,values.w};
    RouterTables t{oct,layers};
    CornerEval c{t,p.x,int(id.y)*8-64,p.y,terms};
    device float *dst=knots+(id.x*49+id.y)*5;
    dst[0]=c.n193(); dst[1]=c.n198(); dst[2]=c.n206(); dst[3]=c.n209(); dst[4]=c.n213();
}
kernel void region_knots(device const int2 *xz,device const PerlinOctave *oct,device const StackLayer *layers,device const float4 *coefficients,device float *knots,uint2 id [[thread_position_in_grid]]) {
    compute_knot(xz,oct,layers,coefficients,knots,id);
}
kernel void region_capped_knots(device const int2 *xz,device const PerlinOctave *oct,device const StackLayer *layers,device const float4 *coefficients,device float *knots,device const uint *pageTops,uint2 id [[thread_position_in_grid]]) {
    if(id.y<=pageTops[id.x>>4]) compute_knot(xz,oct,layers,coefficients,knots,id);
}
#ifdef REGION_LATTICE
kernel void region_lattice_knots(device const int2 *xz,device const PerlinOctave *oct,device const StackLayer *layers,device const float4 *coefficients,device float *knots,device const uint *pageTops,constant int4 &domain,device const LatticeAxis *axes,uint2 id [[thread_position_in_grid]]) {
    if(id.y>pageTops[id.x>>4]) return;
    int2 p=xz[id.x];
    float4 values=coefficients[id.x];
    float terms[4]={values.x,values.y,values.z,values.w};
    RouterTables t{oct,layers};
    int width=4*(domain.z+1),depth=4*(domain.w+1);
    int2 local=p/4-domain.xy*4;
    int3 site=int3(local.x,width+depth+int(id.y),width+local.y);
    LatticeSample sample{axes,site,width+depth+49};
    LatticeCorner c{t,p.x,int(id.y)*8-64,p.y,terms,sample};
    device float *dst=knots+(id.x*49+id.y)*5;
    dst[0]=c.n193(); dst[1]=c.n198(); dst[2]=c.n206(); dst[3]=c.n209(); dst[4]=c.n213();
}
#endif
inline float knot_at(device const float *v,uint4 offsets,float dx,float dz) {
    float left=mth_lerp(dz,v[offsets.x],v[offsets.z]);
    float right=mth_lerp(dz,v[offsets.y],v[offsets.w]);
    return mth_lerp(dx,left,right);
}

kernel void region_heights(device const int2 *chunks,device const PerlinOctave *oct,device const StackLayer *layers,device const float *knots,device const short *grid,device const int4 *cells,device RegionColumn *cols,constant uint &first,device HeightMasks *volume,device uint *cuts,device const CitySlice *structures,constant int4 &domain,device const int *lookup,device const uint *tops,device const CityPage *cityPages,uint i [[thread_position_in_grid]]) {
    int x=i&15,z=(i>>4)&15;
    int2 chunk=chunks[first+i/256];
    int2 pos=chunk*16+int2(x,z);
    int2 tile=chunk-domain.xy;
    int stride=domain.z+1;
    int base=tile.y*stride+tile.x;
    uint4 pages=uint4(lookup[base],lookup[base+1],lookup[base+stride],lookup[base+stride+1]);
    uint4 offsets;
    for(int k=0;k<4;k++) {
        int2 q=int2(x>>2,z>>2)+int2(k&1,k>>1);
        offsets[k]=(16*pages[(q.y>>2)*2+(q.x>>2)]+(q.y&3)*4+(q.x&3))*245;
    }
    float dx=(x&3)*.25f,dz=(z&3)*.25f;
    int a=int(pages[int(x>=5)+2*int(z>=5)]);
    int peak=-32768;
    for(int v=0;v<=6;++v) for(int u=0;u<=6;++u) peak=max(peak,int(grid[a*GRID_N+(v+4)*GRID_W+u+12]));
    int skip=(floor_div(peak+20,12)+1)*12+10;
    RouterTables t{oct,layers};
    int j=first*256+i;
    device RegionColumn &c=cols[j];
    device HeightMasks &mask=volume[i];
    device const short *origin=grid+pages.w*GRID_N+4*GRID_W+12;
    float north=mth_lerp(x/16.f,float(origin[0]),float(origin[4]));
    float south=mth_lerp(x/16.f,float(origin[4*GRID_W]),float(origin[4*GRID_W+4]));
    c.preliminary=short(floor(mth_lerp(z/16.f,north,south)));
    device const CitySlice &city=structures[j/256];
    int top=-65;
    float upper[5],lower[5];
    int last=int(tops[i>>8]);
    for(int k=0;k<5;k++) upper[k]=knot_at(knots+last*5+k,offsets,dx,dz);
    for(int word=11;word>=0;word--) {
        uint rock=0,water=0;
        uint carve=ColumnCuts{cuts,j}.word(word),keep=0,fill=0;
        for(int part=3;part>=0;part--) {
            int band=4*word+part, y0=band*8-64;
            if(band>=last) continue;
            for(int k=0;k<5;k++) lower[k]=knot_at(knots+band*5+k,offsets,dx,dz);
            bool influenced=y0+7>=city.range.y && y0<=city.range.z;
            bool outside=!influenced;
            // Use a strict margin at sign boundaries. The body is monotone
            // after squeezing. Either positive cave term suffices for rock.
            bool empty=outside && y0>max(skip,62) && max(lower[0],upper[0])< -1.e-5f;
            bool belowGate=min(lower[1],upper[1])> -999999.f && max(lower[1],upper[1])< -1.e-5f;
            bool solid=outside && min(lower[0],upper[0])>1.e-5f && (belowGate || min(lower[2],upper[2])>1.e-5f);
            uint lane=255u<<(8*part);
            if(!empty && solid && !(carve&lane)) rock|=lane;
            else if(!empty) {
                for(int dy=0;dy<8;dy++) {
                    int y=y0+dy;
                    uint bit=1u<<(8*part+dy);
                    if(solid && !(carve&bit)) { rock|=bit; continue; }
                    float v[5];
                    for(int k=0;k<5;k++) v[k]=mth_lerp(float(dy)*.125f,lower[k],upper[k]);
                    float d=min(un_squeeze(v[0]),v[1]>=-1000000.f && v[1]<0.f ? 64.f : v[2]+1.5f*max(abs(v[3]),abs(v[4])));
                    if(influenced) d+=city.density(int2(x,z),y,cityPages);
                    int kind=d>0 ? 3 : y>max(skip,62) ? 0 : resolve_fluid(t,cells+a*AQ_N,int3(pos.x,y,pos.y),d,skip);
                    if(kind==3) rock|=bit;
                    else if(kind) water|=bit;
                    if((carve&bit) && kind==3 && y<=max(skip,62)) {
                        int cut=resolve_fluid(t,cells+a*AQ_N,int3(pos.x,y,pos.y),0.f,skip);
                        if(cut==3) keep|=bit;
                        else if(cut) fill|=bit;
                    }
                }
            }
            for(int k=0;k<5;k++) upper[k]=lower[k];
        }
        // Retain the uncarved window for the surface rules. Carving acts
        // afterwards. Water at negative density may also be pressure-sealed.
        if(top==-65 && (rock|water)) {
            int shift=int(clz(rock|water));
            top=word*32-33-shift;
            c.rock=reverse_bits(rock<<shift);
            c.wet=reverse_bits(water<<shift);
        } else if(top!=-65 && word+1==((top+64)>>5)) {
            int shift=31-(top&31);
            if(shift) {
                c.rock|=reverse_bits(rock>>(32-shift));
                c.wet|=reverse_bits(water>>(32-shift));
            }
        }
        uint open=carve&~rock;
        if(open) c.trunk|=ushort(1u<<word);
        if(keep) clear_cuts(cuts,j,word,keep);
        mask.rock[word]=(rock&~carve)|keep|open;
        mask.water[word]=water|fill;
    }
    c.y=top;
    c.soil=(c.rock&1)?Stone:(c.wet&1)?Water:Air;
}
inline float region_noise(int stack,int2 p,device const PerlinOctave *oct,device const StackLayer *layers) {
    StackRef2 ref=stacks[stack];
    return stack_get(layers+ref.first,ref.count,oct,Wide(p.x),Wide(0),Wide(p.y));
}
