// Four independent lattice columns per requested X/Z. Buffers contain
// interpolation knots, never a 16x384x16 volume of block states.
kernel void column_graph(device const int2* xz [[buffer(0)]],device const PerlinOctave* octaves [[buffer(1)]],device const StackLayer* layers [[buffer(2)]],device float4* columns [[buffer(3)]],uint id [[thread_position_in_grid]]){
    int2 p=(xz[id/4]&~3)+int2(4*((id>>1)&1),4*(id&1));
    RouterTables t{octaves,layers}; ColumnA c{t,p.x,0,p.y};
    columns[id]=float4(c.n36(),c.n47(),c.n54(),c.n160());
}
kernel void corner_graph(device const int2* xz [[buffer(0)]],device const PerlinOctave* octaves [[buffer(1)]],device const StackLayer* layers [[buffer(2)]],device const float4* columns [[buffer(3)]],device float* knots [[buffer(4)]],uint2 id [[thread_position_in_grid]]){
    uint k=id.x,band=id.y;
    int2 p=(xz[k/4]&~3)+int2(4*((k>>1)&1),4*(k&1));
    float4 local=columns[k];float col[4]={local.x,local.y,local.z,local.w};
    RouterTables t{octaves,layers};CornerEval e{t,p.x,-64+int(band)*8,p.y,col};
    device float* dst=knots+(k*49+band)*5;
    dst[0]=e.n193();dst[1]=e.n198();dst[2]=e.n206();dst[3]=e.n209();dst[4]=e.n213();
}
inline float at_level(device const float* s,float dx,float dz){
    float l=mth_lerp(dz,s[0],s[245]),r=mth_lerp(dz,s[490],s[735]);return mth_lerp(dx,l,r);
}
kernel void find_surface(device const int2* xz [[buffer(0)]],device const float* knots [[buffer(1)]],device int* solid [[buffer(2)]],uint id [[thread_position_in_grid]]){
    int2 p=xz[id];float dx=(p.x&3)*.25f,dz=(p.y&3)*.25f;
    device const float* levels=knots+id*4*49*5;
    for(int band=47;band>=0;--band){
        float v[5],step[5];int highest=-1;
        for(int c=0;c<5;++c){
            device const float* at=levels+band*5+c;
            v[c]=at_level(at,dx,dz);step[c]=(at_level(at+5,dx,dz)-v[c])*.125f;
        }
        for(int j=0;j<8;++j){
            float body=un_squeeze(v[0]);
            float cave=(v[1]>=-1000000.f && v[1]<0.f)?64.f:v[2]+1.5f*max(abs(v[3]),abs(v[4]));
            if(min(body,cave)>0.f)highest=j;
            for(int c=0;c<5;++c)v[c]+=step[c];
        }
        if(highest>=0){solid[id]=-64+band*8+highest;return;}
    }
    solid[id]=-65;
}
