inline int nearest_biome(device const int* tree,thread const int* q){
    int2 stack[16];int sp=1,best=-1;long limit=0x7fffffffffffffffl;
    stack[0]=int2(tree[0],0);
    device const int* nodes=tree+2;device const int* children=nodes+17*tree[1];
    while(sp){
        thread int2& frame=stack[sp-1];device const int* parent=nodes+17*frame.x;
        if(frame.y>=parent[15]){--sp;continue;}
        int idx=children[parent[14]+frame.y++];device const int* n=nodes+17*idx;
        long dist=0;
        for(int k=0;k<7;++k){long d=max(0,max(n[k]-q[k],q[k]-n[7+k]));dist+=d*d;}
        if(dist>=limit)continue;
        if(n[16]<0){stack[sp++]=int2(idx,0);continue;}
        best=n[16];limit=dist;if(!dist)break;
    }
    return best;
}
// Output is already a renderable surface sample (height, sprite, packed tint).
// The grass modifier for swamps affects only ground hidden by the canopy proxy.
kernel void surface_material(device const int2* xz [[buffer(0)]],device const PerlinOctave* oct [[buffer(1)]],device const StackLayer* layers [[buffer(2)]],device const int2* surface [[buffer(3)]],device const int* tree [[buffer(4)]],device const int* palette [[buffer(5)]],device int* results [[buffer(6)]],uint id [[thread_position_in_grid]]){
    int2 p=xz[id]&~3;int2 s=surface[id];RouterTables t{oct,layers};
    ClimateColumns cols{t,p.x,0,p.y};float k[6]={cols.n230(),cols.n232(),cols.n17(),cols.n20(),cols.n36(),cols.n23()};
    ClimateAtSurface e{t,p.x,s.x&~3,p.y,k};
    float climate[6]={e.n231(),e.n233(),e.n223(),e.n226(),e.n38(),e.n228()};
    int q[7];for(int i=0;i<6;++i)q[i]=int(climate[i]*10000.f);q[6]=0;
    int biome=nearest_biome(tree,q),canopy=palette[3*biome],sprite=s.y?6:palette[3*biome+1];
    uint grass=uint(palette[3*biome+2]);
    uint rgb=sprite==0?grass:sprite==1?0x65a14e:sprite==2?0x619961:sprite==6?0x3f76e4:0xffffff;
    uint color=0xff000000u|((rgb&255u)<<16)|(rgb&0xff00u)|(rgb>>16);
    device int* out=results+id*6;
    out[0]=s.x;out[1]=s.y;out[2]=biome;out[3]=s.x+1+(s.y?0:canopy);out[4]=sprite;out[5]=as_type<int>(color);
}
