// BlockPos.HashSet iteration is a stable bucket traversal until its ninth
// collision. Java promotes the root of a red-black tree to the front of
// that bucket. Even one promotion changes which plant receives each draw.
// Only keys with the same six low hash bits can ever share a tree. For
// each of the 16 x 16 encoded XZ offsets, 31*y is unique modulo 64 between two successive
// carries into the upper half of the hash. A span of 33 levels can
// cross only one such boundary. Index zero means no link.
inline int position_hash(int3 p) {
    uint h=(uint(p.z)*31u+uint(p.y))*31u+uint(p.x);
    return as_type<int>(h^(h>>16));
}
template<uint Size> struct PositionBucket {
    struct Node {
        int hash;
        ushort value,next,parent;
        ushort child[2];
        bool red;
    };
    Node node[Size+1];

    void rotateUp(ushort k,thread ushort &root) {
        ushort p=node[k].parent,g=node[p].parent;
        bool high=node[p].child[1]==k;
        ushort middle=node[k].child[!high];
        node[p].child[high]=middle;
        if(middle) node[middle].parent=p;
        node[k].child[!high]=p;
        node[p].parent=k;
        node[k].parent=g;
        if(g) node[g].child[node[g].child[1]==p]=k;
        else root=k;
    }
    ushort insert(ushort k,thread ushort &root) {
        node[k].child[0]=node[k].child[1]=0;
        ushort p=root;
        bool side=false;
        while(p) {
            side=node[k].hash>node[p].hash;
            if(!node[p].child[side]) break;
            p=node[p].child[side];
        }
        node[k].parent=p;
        node[k].red=true;
        if(p) node[p].child[side]=k;
        else root=k;
        ushort at=k;
        while(node[at].parent && node[node[at].parent].red) {
            ushort parent=node[at].parent,g=node[parent].parent;
            bool right=node[g].child[1]==parent;
            ushort uncle=node[g].child[!right];
            if(uncle && node[uncle].red) {
                node[uncle].red=node[parent].red=false;
                node[g].red=true;
                at=g;
                continue;
            }
            if(node[parent].child[!right]==at) {
                rotateUp(at,root);
                parent=at;
            }
            node[parent].red=false;
            node[g].red=true;
            rotateUp(parent,root);
            break;
        }
        node[root].red=false;
        return p;
    }
    ushort promote(ushort head,ushort root) {
        if(root==head) return head;
        ushort prev=head;
        while(node[prev].next!=root) prev=node[prev].next;
        node[prev].next=node[root].next;
        node[root].next=head;
        return root;
    }
    ushort makeTree(ushort head) {
        ushort root=0;
        for(ushort q=head;q;q=node[q].next) insert(q,root);
        return promote(head,root);
    }
    void add(ushort k,thread ushort &head,bool canTreeify) {
        if(!head) { head=k;return; }
        if(node[head].child[0] || node[head].child[1]) {
            ushort root=head;
            ushort p=insert(k,root);
            node[k].next=node[p].next;
            node[p].next=k;
            head=promote(head,root);
            return;
        }
        int count=2;
        ushort last=head;
        while(node[last].next) {last=node[last].next;count++;}
        node[last].next=k;
        if(canTreeify && count>=9) head=makeTree(head);
    }
    // A resize splits a list in insertion order and rebuilds only the
    // nonempty tree halves with more than six elements.
    void split(thread ushort &low,thread ushort &high,uint bit) {
        high=0;
        if(!low) return;
        ushort first[2]={0,0},last[2]={0,0};
        int size[2]={0,0};
        for(ushort k=low;k;k=node[k].next) {
            bool side=(node[k].hash&bit)!=0;
            if(last[side]) node[last[side]].next=k;
            else first[side]=k;
            last[side]=k;
            size[side]++;
        }
        if(!first[0]) {high=low;low=0;return;}
        if(!first[1]) return;
        bool tree=node[low].child[0] || node[low].child[1];
        for(int i=0;i<2;i++) {
            node[last[i]].next=0;
            if(tree && size[i]>6) first[i]=makeTree(first[i]);
            else node[first[i]].child[0]=node[first[i]].child[1]=0;
        }
        low=first[0];
        high=first[1];
    }
};

// TreeDecorator takes a HashSet of distinct positions, then sorts it
// stably by Y. Directions of vines and later trees depend on that order.
// Keep a tree-local list instead of three 16 x 16 x 384 block volumes.
// Lush-cave patches reach +/-8 on both axes. Their smaller vertical span
// leaves room in the same 16-bit key for a fifth bit per horizontal axis.
template<uint MaxCells, uint MaxBuckets, bool Wide=false> struct OrderedTreePositions {
    static_assert(MaxBuckets>=64 && 4*MaxCells<=3*MaxBuckets,"tree counting sort capacity");
    ushort cells[MaxCells];
    uint leaves[256];
    uint count;

    static ushort encode(int2 delta,int y) {
        if(Wide) return ushort((y+1)*1024+(delta.y+8)*32+delta.x+8);
        return ushort((y+1)*256+(delta.y+6)*16+delta.x+6);
    }
    static int3 decode(ushort value) {
        if(Wide) return int3(int(value&31)-8,int(value>>10)-1,int((value>>5)&31)-8);
        return int3(int(value&15)-6,int(value>>8)-1,int((value>>4)&15)-6);
    }
    void append(int2 delta,int y) {
        cells[count++]=encode(delta,y);
    }
    void leaf(int2 delta,int y) {
        ushort p=encode(delta,y);
        uint bit=1u<<y;
        if(!(leaves[p&255]&bit)) cells[count++]=p;
        leaves[p&255]|=bit;
    }
    int hashAt(int3 origin,uint k) const {
        return position_hash(origin+decode(cells[k]));
    }
    // Two early expansions may also be caused by collisions. Record the
    // last insertion before the table first permits tree bins.
    uint smallTable(int3 origin,uint start,uint n,thread uint &capacity) const {
        uchar counts[32]={};
        capacity=16;
        for(uint i=0;i<min(24u,n);i++) {
            uint h=uint(hashAt(origin,start+i))&31u;
            ++counts[h];
            uint size=counts[h]+(capacity==16?counts[h^16u]:0);
            if(size>=9 || 4*(i+1)>capacity*3) capacity*=2;
            if(capacity==64) return i+1;
        }
        return min(25u,n);
    }
    // The prefix chain is in reverse insertion order. Gaps between its
    // entries only resize the table. Replay those splits without rescanning
    // every unrelated leaf in the canopy.
    __attribute__((noinline)) void orderBin(int3 origin,uint start,uint n,uint chain,uint initial,thread const ushort *previous) {
        constexpr uint limit=MaxCells<512?MaxCells:512;
        PositionBucket<limit> bin;
        ushort locations[limit];
        uint count=chain>>16;
        uint link=ushort(chain);
        for(uint i=count;i>0;i--) {
            locations[i-1]=ushort(link-1);
            link=previous[link-1];
        }
        ushort head[MaxBuckets/64];
        head[0]=0;
        uint capacity=64;
        for(uint i=0;i<=count;i++) {
            // Java resizes after an insertion crosses the load threshold.
            // A final resize can promote a different root even at end-of-set.
            uint inserted=i==count?n:locations[i];
            while(4*inserted>3*capacity) {
                for(uint j=0;j<capacity/64;j++) bin.split(head[j],head[j+capacity/64],capacity);
                capacity*=2;
            }
            if(i==count) break;
            int hash=hashAt(origin,start+inserted);
            bin.node[i+1]={hash,cells[start+inserted],0,0,{0,0},false};
            bin.add(ushort(i+1),head[(uint(hash)&(capacity-1))>>6],inserted>=initial);
        }
        uint dst=0;
        for(uint group=0;group<capacity/64;group++) {
            for(ushort k=head[group];k;k=bin.node[k].next) cells[start+locations[dst++]]=bin.node[k].value;
        }
    }
    // Keep ordinary buckets on a stable counting sort. Only simulate
    // insertion, root promotion and splitting for crowded prefixes.
    __attribute__((noinline)) void order(int3 origin,uint start,uint end,bool sortHeight=true) {
        uint n=end-start;
        if(n<2) return;
        uint capacity=16;
        while(3*capacity<4*n) capacity*=2;
        ushort ordered[MaxCells];
        ushort offsets[MaxBuckets];
        for(uint i=0;i<max(capacity,64u);i++) offsets[i]=0;
        // Only a ninth collision *before the next resize* can promote a
        // bin. Reuse the counting-sort scratch to link the older insertions
        // of each prefix. The final table can be far larger than 64 buckets.
        uint prefixes[64]={};
        uint active=64;
        ulong crowded=0;
        for(uint i=start;i<end;i++) {
            uint hash=uint(hashAt(origin,i));
            ++offsets[hash&(capacity-1)];
            uint bucket=hash&63u;
            uint chain=prefixes[bucket];
            ordered[i-start]=ushort(chain);
            prefixes[bucket]=((chain&0xffff0000u)+65536u)|(i-start+1);
            if(chain>=8u*65536u && !(crowded&(1ul<<bucket))) {
                uint matches=1;
                for(uint link=ushort(chain);link && matches<9;link=ordered[link-1]) {
                    if(!((uint(hashAt(origin,start+link-1))^hash)&(active-1))) matches++;
                }
                if(matches==9) crowded|=1ul<<bucket;
            }
            if(4*(i-start+1)>3*active) active*=2;
        }
        if(crowded || (n>=9 && n<=24)) {
            uint small;
            uint initial=smallTable(origin,start,n,small);
            if(small>capacity) {
                capacity=small;
                for(uint i=0;i<capacity;i++) offsets[i]=0;
                for(uint i=start;i<end;i++) ++offsets[uint(hashAt(origin,i))&(capacity-1)];
            }
            while(crowded && initial<n) {
                orderBin(origin,start,n,prefixes[ctz(crowded)],initial,ordered);
                crowded&=crowded-1;
            }
        }
        ushort total=0;
        for(uint i=0;i<capacity;i++) {
            ushort k=offsets[i];
            offsets[i]=total;
            total+=k;
        }
        for(uint i=start;i<end;i++) {
            ordered[offsets[uint(hashAt(origin,i))&(capacity-1)]++]=cells[i];
        }
        if(!sortHeight) {
            for(uint i=0;i<n;i++) cells[start+i]=ordered[i];
            return;
        }
        for(uint i=0;i<33;i++) offsets[i]=0;
        for(uint i=0;i<n;i++) ++offsets[ordered[i]>>(Wide?10:8)];
        total=ushort(start);
        for(uint i=0;i<33;i++) {
            ushort k=offsets[i];
            offsets[i]=total;
            total+=k;
        }
        for(uint i=0;i<n;i++) cells[offsets[ordered[i]>>(Wide?10:8)]++]=ordered[i];
    }
};

