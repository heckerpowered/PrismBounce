// A column can be changed by writers in the surrounding 3x3 chunks.
// Source and result are one-based version indices. Zero denotes the
// immutable terrain after minerals, springs and lichen. Bit 31 records
// whether a writer consulted (source) or changed (result) this column.
constant uint used_version=0x80000000u;
struct ColumnAccess { uint source,result; };
struct ColumnVersion {
    RegionColumn data;
    uint extra,portal;
};
// Most underground edits touch only a few heights. A column with two
// edits used to allocate and clear 384 slots at every writer retry.
// Keep occupied 16-level sections in ascending Y order. The high five
// bits below the two tag bits identify the section. The low 25 bits
// address its page. Only set bits in the mask refer to initialized data.
struct DeepEdits { uint next,mask; ushort state[16]; };
constant uint page_index=DeepPageLimit;
constant uint single_edit=0x40000000u;
inline int edit_height(uint extra) { return int((extra>>16)&511u); }
inline ushort edit_at(device const DeepEdits *deep,uint extra,int level) {
    if(extra&single_edit) return edit_height(extra)==level ? ushort(extra) : 0;
    uint target=uint(level)>>4;
    for(uint link=extra&~used_version;link;link=deep[link&page_index].next) {
        if((link>>DeepPageBits)>target) break;
        if((link>>DeepPageBits)!=target) continue;
        device const DeepEdits &part=deep[link&page_index];
        return (part.mask&(1u<<(level&15)))?part.state[level&15]:0;
    }
    return 0;
}
static_assert(sizeof(ColumnVersion)==VersionBytes && sizeof(DeepEdits)==DeepPageBytes,"decoration history layout");

// A result page stays immutable until all readers have validated against it.
// Only the free interval frozen before this round may supply replacements.
struct WriteHistory {
    device ColumnAccess *log;
    device ColumnVersion *pages;
    device DeepEdits *deep;
    device atomic_uint *counters;
    device const int2 *chunks;
    WriterLimits capacity;
    int tile;
    uint lane=0;

    int key(int j) const {
        if((j>>8)==tile) return (j-int(capacity.firstColumn))*9+4;
        int2 delta=chunks[tile]-chunks[j>>8];
        if(any(abs(delta)>1)) {
            atomic_fetch_or_explicit(counters+WriterErrors,1u,memory_order_relaxed);
            return -1;
        }
        return (j-int(capacity.firstColumn))*9+(delta.y+1)*3+delta.x+1;
    }
    uint observe(int slot) const {
        device ColumnAccess &a=log[slot];
        // A materialized page already observed its predecessor. Neither
        // repeated canopy reads nor its other writes need to touch the log.
        uint dst=a.result;
        if(dst&used_version) return dst&~used_version;
        uint src=a.source;
        if(!(src&used_version)) a.source=src|used_version;
        return src&~used_version;
    }
    // A failed pass is discarded. Reserve per-lane scratch so later
    // reads in the same dispatch never reach an uninitialized version.
    uint scratch(device const RegionColumn *base,int j) const {
        uint page=(uint(tile)-capacity.firstWriter)*LakeLanes+lane+1;
        pages[page].data=base[j];
        pages[page].extra=pages[page].portal=0;
        return page;
    }
    uint writable(int slot,device const RegionColumn *base,int j) const {
        if(slot>=0) {
            uint dst=log[slot].result;
            if(dst&used_version) return dst&~used_version;
        }
        return copyPredecessor(slot,base,j);
    }
    __attribute__((noinline)) uint copyPredecessor(int slot,device const RegionColumn *base,int j) const {
        if(slot<0) return scratch(base,j);
        device ColumnAccess &a=log[slot];
        uint src=observe(slot);
        uint ticket=atomic_fetch_add_explicit(counters+WriterLive,1u,memory_order_relaxed);
        if(ticket>=capacity.pages) {
            atomic_fetch_or_explicit(counters+WriterErrors,2u,memory_order_relaxed);
            return scratch(base,j);
        }
        uint dst=ticket+1;
        if(ticket<atomic_load_explicit(counters+WriterHighWater,memory_order_relaxed)) {
            uint head=atomic_load_explicit(counters+WriterHead,memory_order_relaxed);
            uint first=atomic_load_explicit(counters+WriterPriorLive,memory_order_relaxed);
            uint index=(head+ticket-first)%capacity.pages;
            dst=atomic_load_explicit(counters+WriterRing+index,memory_order_relaxed);
        }
        device ColumnVersion &out=pages[dst];
        if(src) {
            out=pages[src];
            out.extra&=~used_version;
        } else {
            out.data=base[j];
            out.extra=out.portal=0;
        }
        a.result=dst|used_version;
        return dst;
    }
    uint allocateSection() const {
        uint index=atomic_fetch_add_explicit(counters+WriterDeep,1u,memory_order_relaxed)+1;
        if(index<=capacity.deep) return index;
        atomic_fetch_or_explicit(counters+WriterErrors,4u,memory_order_relaxed);
        return 0;
    }
    // Predecessors stay immutable until validation. The first deep
    // mutation copies only sections that actually contain changes.
    __attribute__((noinline)) uint ownSections(uint extra) const {
        if(extra&single_edit) {
            uint index=allocateSection();
            if(!index) return 0;
            uint h=uint(edit_height(extra));
            device DeepEdits &part=deep[index];
            part.mask=1u<<(h&15);
            part.state[h&15]=ushort(extra);
            part.next=0;
            return index|((h>>4)<<DeepPageBits);
        }
        uint head=0,prior=0;
        for(uint link=extra;link;link=deep[link&page_index].next) {
            uint index=allocateSection();
            if(!index) return 0;
            uint handle=index|(link&~page_index);
            device const DeepEdits &original=deep[link&page_index];
            device DeepEdits &part=deep[index];
            part.next=0;
            part.mask=original.mask;
            for(uint bits=part.mask;bits;bits&=bits-1) part.state[ctz(bits)]=original.state[ctz(bits)];
            if(prior) deep[prior].next=handle;
            else head=handle;
            prior=index;
        }
        return head;
    }
    __attribute__((noinline)) void store(int j,int y,uchar state,bool structure,uint variant=255) const {
        int slot=key(j);
        if(slot<0 || !(log[slot].result&used_version)) return;
        device ColumnVersion &v=pages[log[slot].result&~used_version];
        uint tag=variant!=255?variant+3u:structure?2u:1u;
        ushort value=ushort((tag<<8)|state);
        if(!v.extra || ((v.extra&single_edit) && edit_height(v.extra)==y+64)) {
            v.extra=single_edit|(uint(y+64)<<16)|value;
            return;
        }
        if(!(v.extra&used_version)) {
            uint head=ownSections(v.extra);
            if(!head) return;
            v.extra=head|used_version;
        }
        uint h=uint(y+64),target=h>>4;
        uint link=v.extra&~used_version,prior=0;
        while(link && (link>>DeepPageBits)<target) {
            prior=link&page_index;
            link=deep[prior].next;
        }
        uint index=link&page_index;
        if(!link || (link>>DeepPageBits)!=target) {
            index=allocateSection();
            if(!index) return;
            deep[index].next=link;
            deep[index].mask=0;
            uint handle=index|(target<<DeepPageBits);
            if(prior) deep[prior].next=handle;
            else v.extra=handle|used_version;
        }
        deep[index].state[h&15]=value;
        deep[index].mask|=1u<<(h&15);
    }
};

struct FeatureRegion {
    Region world;
    WriteHistory history;
    int index(int2 pos) const { return world.index(pos); }
    int biome(int2 pos,int y) const { return world.biome(pos,y); }
    device const RegionColumn &read(int j) const {
        if(history.tile>=0) {
            int slot=history.key(j);
            uint v=slot<0?0:history.observe(slot);
            if(v) return history.pages[v].data;
        }
        return world.cols[j];
    }
    device RegionColumn &edit(int j) const {
        if(history.tile<0) return world.cols[j];
        return history.pages[history.writable(history.key(j),world.cols,j)].data;
    }
    __attribute__((noinline)) uchar block(int j,int y) const {
        if(j<0 || y< -64 || y>319) return Air;
        if(history.tile<0) return world.block(j,y);
        int slot=history.key(j);
        uint v=slot<0?0:history.observe(slot);
        if(!v) return world.block(j,y);
        device const ColumnVersion &copy=history.pages[v];
        if((y<=copy.data.y-32 || y>copy.data.y+inline_cover) && copy.extra) {
            ushort change=edit_at(history.deep,copy.extra,y+64);
            if(change) return uchar(change);
        }
        return world.at(j,y,copy.data);
    }
    uint model(int j,int y,uchar s) const {
        return world.placement(j,y,s,stamped_kind(s)?int(read(j).preliminary):-1024);
    }
    // MOTION_BLOCKING counts fluids. The top material can be powder
    // snow or a plant, with a hollow shelf above the real motion height.
    // Keep the unmodified worldgen height for WORLD_SURFACE_WG callers.
    int motionHeight(int j,device const RegionColumn &c,bool noLeaves=false) const {
        int above=noLeaves?c.trunk:c.motion;
        if(above) return c.y+1+above;
        uchar s=c.soil;
        int y=c.y;
        while(y>=-64) {
            uint flags=placement_flags[s];
            if(contains_water(s) || s==Lava || ((flags&32768u) && !(noLeaves && (flags&16384u)))) break;
            s=block(j,--y);
        }
        return y+1;
    }
    uchar cover(int j,device const RegionColumn &c,int k) const {
        if(k<0 || k>=c.high) return Air;
        return k<inline_cover?c.cover[k]:block(j,c.y+k+1);
    }
    void setCover(int j,device RegionColumn &c,int k,uchar s) const {
        if(k<inline_cover) c.cover[k]=s;
        else if(history.tile>=0) history.store(j,c.y+k+1,s,false);
        else world.subsurface.minerals.setOverhang(j,c.y+k+1,s);
    }
    void setVariant(int j,int y,uchar state,uint variant) const {
        if(history.tile<0) world.subsurface.minerals.setVariant(j,y,variant);
        else history.store(j,y,state,false,variant);
    }
    void plantBelow(int j,int y,uchar state) const {
        if(history.tile<0) world.subsurface.minerals.access(j,y,plant_key(state),true);
        else history.store(j,y,state,false);
    }
};

inline void publish_structure_material(MineralSites sites,int j,int y,uchar state) {
    uint deep=deep_material_key(state);
    if(deep!=255) {
        sites.access(j,y,deep,true);
        return;
    }
    if(state>GlowLichen) {
        uint key=128+sizeof(structure_materials)+state-GlowLichen-1;
        if(key>=tuff_key) atomic_store_explicit(sites.overflow,256u+uint(state),memory_order_relaxed);
        else sites.access(j,y,key,true);
        return;
    }
    for(uint k=0;k<sizeof(structure_materials);k++) if(structure_materials[k]==state) {
        sites.access(j,y,128+k,true);
        return;
    }
    atomic_store_explicit(sites.overflow,256u+uint(state),memory_order_relaxed);
}

inline void publish_structure(device Occupancy *cells,MineralSites sites,int j,int y,uchar state,bool deep) {
    // A template may place an entire plant in a cavity below a
    // higher surface. Use the same air-cell encoding as a feature
    // writer so the two halves and the lighting path survive.
    bool plant=deep && (aquatic_plant(state) || (ground_plant(state) && !(placement_flags[state]&32768u)));
    bool water=contains_water(state);
    set_cell(cells,j,y,state && !water && !(deep && (plant || state==Lava)),water);
    if(!deep) return;
    if(!state || state==Water) sites.access(j,y,255,true);
    else if(state==Lava) sites.access(j,y,buried_lava,true);
    else if(plant) sites.access(j,y,plant_key(state),true);
    else publish_structure_material(sites,j,y,state);
}

// Compare state, including buried edits. A changed pointer is insufficient:
// re-evaluating an unchanged writer gives it a fresh storage slot.
inline bool same_result(device const RegionColumn &initial,device const ColumnVersion *pages,device const DeepEdits *deep,uint a,uint b) {
    if(a==b) return true;
    if((a?pages[a].portal:0)!=(b?pages[b].portal:0)) return false;
    device const RegionColumn &x=a?pages[a].data:initial;
    device const RegionColumn &y=b?pages[b].data:initial;
    device const uint *left=reinterpret_cast<device const uint *>(&x);
    device const uint *right=reinterpret_cast<device const uint *>(&y);
    for(uint k=0;k<sizeof(RegionColumn)/sizeof(uint);k++) if(left[k]!=right[k]) return false;
    uint i=a?(pages[a].extra&~used_version):0;
    uint j=b?(pages[b].extra&~used_version):0;
    if(i==j) return true;
    if(!i || !j || ((i|j)&single_edit)) return false;
    while(i!=j) {
        if(!i || !j || (i>>DeepPageBits)!=(j>>DeepPageBits)) return false;
        device const DeepEdits &u=deep[i&page_index],&v=deep[j&page_index];
        if(u.mask!=v.mask) return false;
        for(uint bits=u.mask;bits;bits&=bits-1) if(u.state[ctz(bits)]!=v.state[ctz(bits)]) return false;
        i=u.next;
        j=v.next;
    }
    return true;
}

kernel void writer_neighborhood(device const int2 *chunks,constant int4 &domain,device const int *tiles,device int *neighbors,uint id [[thread_position_in_grid]]) {
    int2 p=chunks[id/9]+int2(id%3,(id%9)/3)-1-domain.xy;
    neighbors[id]=any(p<0)||any(p>=domain.zw)?-1:tiles[p.y*domain.z+p.x];
}
kernel void prepare_writers(device const int *neighbors,device ColumnAccess *log,device const uint *jobs,device atomic_uint *retry,device atomic_uint *seen,device int *affected,device atomic_uint *counters,constant uint &round,constant WriterLimits &capacity,uint id [[thread_position_in_grid]]) {
    int tile=jobs[id>>8];
    bool first=(id&255)==0;
    if(first) atomic_store_explicit(retry+tile,0u,memory_order_relaxed);
    for(int k=0;k<9;k++) {
        int neighbor=neighbors[9*tile+k];
        if(neighbor<0) continue;
        if(first && atomic_exchange_explicit(seen+neighbor,round,memory_order_relaxed)!=round) {
            uint i=atomic_fetch_add_explicit(counters+WriterAffected,1u,memory_order_relaxed);
            affected[i]=neighbor;
        }
        device ColumnAccess &a=log[(neighbor*256+(id&255)-capacity.firstColumn)*9+8-k];
        a.source&=~used_version;
        if(!a.result) continue;
        // Every result belongs to exactly one writer. Even if a retry does
        // not write this column again, validation will replace *all* nine
        // input pointers before the page can be handed out again.
        uint ready=atomic_load_explicit(counters+WriterHighWater,memory_order_relaxed)-atomic_load_explicit(counters+WriterPriorLive,memory_order_relaxed);
        uint head=atomic_load_explicit(counters+WriterHead,memory_order_relaxed);
        uint offset=atomic_fetch_add_explicit(counters+WriterRetired,1u,memory_order_relaxed);
        uint index=(head+ready+offset)%capacity.pages;
        atomic_store_explicit(counters+WriterRing+index,a.result&~used_version,memory_order_relaxed);
        a.result=0;
    }
}
kernel void validate_writers(device const int *neighbors,device ColumnAccess *log,device const ColumnVersion *pages,device const DeepEdits *deep,device const RegionColumn *base,device atomic_uint *retry,device atomic_uint *counters,device const int *affected,constant WriterLimits &capacity,uint id [[thread_position_in_grid]]) {
    if((id>>8)>=atomic_load_explicit(counters+WriterAffected,memory_order_relaxed)) return;
    uint j=uint(affected[id>>8])*256+(id&255);
    uint prior=0;
    for(int k=0;k<9;k++) {
        device ColumnAccess &a=log[(j-capacity.firstColumn)*9+k];
        if(a.source&used_version) {
            uint input=a.source&~used_version;
            if(!same_result(base[j],pages,deep,input,prior)) {
                int writer=neighbors[(j>>8)*9+k];
                atomic_store_explicit(retry+writer,1u,memory_order_relaxed);
            }
        }
        a.source=(a.source&used_version)|prior;
        if(a.result&used_version) prior=a.result&~used_version;
    }
}
// Find the part of this band where a retry would replay an entire
// scatter crown. Placing the strip seam just before it keeps related
// wet writers consecutive. This hint never changes the validation order.
kernel void canopy_span(device const int2 *chunks,constant int4 &domain,device const FeatureDomain *features,constant uint &begin,device atomic_uint *span,uint i [[thread_position_in_grid]]) {
    uint tile=begin+i;
    if(!(features[tile].volume.y&(1u<<18))) return;
    int2 delta=chunks[tile]-domain.xy;
    uint rank=uint(delta.x+3*delta.y);
    atomic_fetch_min_explicit(span,rank,memory_order_relaxed);
    atomic_fetch_max_explicit(span+1,rank,memory_order_relaxed);
    atomic_fetch_add_explicit(span+2,1u,memory_order_relaxed);
}
// Start each strip in increasing X+3Z. Earlier neighbors usually publish
// before their readers. Wraparound and ties can violate that order, so
// every read is still validated against the exact Z,X predecessor.
kernel void initial_writers(device const int2 *chunks,constant int4 &domain,device const uchar *active,device atomic_uint *counters,device uint *jobs,constant uint4 &batch,uint tile [[thread_position_in_grid]]) {
    tile+=batch.z;
    int2 pos=chunks[tile]-domain.xy;
    if(active[tile] && uint(pos.x+3*pos.y)%batch.y==batch.x) jobs[atomic_fetch_add_explicit(counters+WriterJobs,1u,memory_order_relaxed)]=tile;
}
// Defer an invalidated writer while an earlier adjacent writer is
// pending. More distant interactions are still validated. A pending bit survives
// until prepare_writers actually runs that job. The first pending writer
// in Z,X order always runs, so an empty list implies full convergence.
kernel void ready_writers(device const int *neighbors,device atomic_uint *retry,device atomic_uint *counters,device uint *jobs,uint tile [[thread_position_in_grid]]) {
    if(!atomic_load_explicit(retry+tile,memory_order_relaxed)) return;
    for(int k=0;k<4;k++) {
        int prior=neighbors[tile*9+k];
        if(prior>=0 && atomic_load_explicit(retry+prior,memory_order_relaxed)) return;
    }
    jobs[atomic_fetch_add_explicit(counters+WriterJobs,1u,memory_order_relaxed)]=tile;
}
// Store the six-face mask with the final column, after any earlier
// template has opened a cavity in what used to be solid stone.
inline void store_lichen(device Occupancy *cells,MineralSites minerals,int j,int y,int h,uint mask) {
    if(h>inline_cover) {
        minerals.setOverhang(j,y,GlowLichen);
        minerals.setVariant(j,y,mask-1);
    } else {
        if(h<=-32) set_cell(cells,j,y,false,column_mask(cells,j).fluid(y));
        minerals.access(j,y,255u-mask,true);
    }
}

kernel void publish_writers(device const ColumnAccess *log,device const ColumnVersion *pages,device const DeepEdits *deep,device RegionColumn *base,device Occupancy *cells,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,constant WriterLimits &limits,uint local [[thread_position_in_grid]]) {
    uint j=local+limits.firstColumn;
    uint index=0;
    for(int k=8;k>=0;k--) {
        uint r=log[local*9+k].result;
        if(r&used_version) { index=r&~used_version;break; }
    }
    if(!index) return;
    device const ColumnVersion &out=pages[index];
    base[j]=out.data;
    if(!(out.portal|out.extra)) return;
    MineralSites minerals{sites,overflow,capacity};
    for(uint mask=out.portal;mask;mask&=mask-1) {
        int d=int(ctz(mask));
        publish_structure(cells,minerals,j,out.data.y-d,d?out.data.strata[d-1]:out.data.soil,false);
    }
    if(!out.extra) return;
    bool single=(out.extra&single_edit)!=0;
    for(uint link=out.extra&~used_version;link;link=single?0:deep[link&page_index].next) {
        int origin=single?edit_height(link):int(link>>DeepPageBits)*16;
        for(uint mask=single?1:deep[link&page_index].mask;mask;mask&=mask-1) {
            int k=int(ctz(mask));
            ushort change=single?ushort(link):deep[link&page_index].state[k];
            uint tag=change>>8;
            int y=origin+k-64;
            if(uchar(change)==GlowLichen && tag>=3) {
                store_lichen(cells,minerals,j,y,y-out.data.y,tag-2);
                continue;
            }
            if(tag>=3) minerals.setVariant(j,y,tag-3);
            // A variant replaces the temporary tag of a structure write.
            // Buried reefs and waterlogged dripleaves also change the occupancy masks.
            uchar state=uchar(change);
            bool volume=state==Crystal || state==Pointed || state==WetPointed || (state>=CoralBlock && state<=WetBigStem);
            if(y>out.data.y+inline_cover) minerals.setOverhang(j,y,state);
            else if(tag==2 || (y<=out.data.y-32 && volume)) publish_structure(cells,minerals,j,y,uchar(change),true);
            else if(y<=out.data.y-32) minerals.access(j,y,plant_key(uchar(change)),true);
        }
    }
}
