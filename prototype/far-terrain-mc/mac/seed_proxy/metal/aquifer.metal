// One query matches vanilla's 1 x 384 x 1 density volume. This changes the
// prefilled surface-level domain compared with a chunk-wide volume.
constant int GRID_W=23,GRID_H=15,GRID_N=345,AQ_N=144;
inline int2 aq_origin(int2 p){return (p-5)>>4;}
kernel void fluid_grid(device const int2* xz [[buffer(0)]],device const PerlinOctave* oct [[buffer(1)]],device const StackLayer* layers [[buffer(2)]],device short* out [[buffer(3)]],uint2 id [[thread_position_in_grid]]){
    int2 rel=int2(id.y%GRID_W,id.y/GRID_W)-int2(12,4);
    int2 p=(4*aq_origin(xz[id.x])+rel)*4;
    RouterTables t{oct,layers};
    out[id.x*GRID_N+id.y]=short(all(rel>=0)&&all(rel<=6)?fts_volume(t,p.x,p.y):fts_point(t,p.x,p.y));
}
inline long location_hash(int x,int y,int z){
    ulong k=ulong(long(as_type<int>(uint(x)*3129871u)))^(ulong(long(z))*116129781ul)^ulong(long(y));
    return as_type<long>(k*k*42317861ul+k*11ul)>>16;
}
inline Rng fluid_rng(ulong world,int3 g){
    ulong s=world^0x6a09e667f3bcc909ul;
    Rng source(mix_seed(s),mix_seed(s+0x9e3779b97f4a7c15ul));
    Rng base=source.fork(),aq(base.a^AQ_KEY0,base.b^AQ_KEY1);Rng positional=aq.fork();
    return Rng(positional.a^ulong(location_hash(g.x,g.y,g.z)),positional.b);
}
constant int2 nearby[]={{0,0},{-2,-1},{-1,-1},{0,-1},{1,-1},{-3,0},{-2,0},{-1,0},{1,0},{-2,1},{-1,1},{0,1},{1,1}};
inline int2 world_fluid(int y){return y< -54?int2(-54,2):int2(63,1);}
inline int at_y(int2 st,int y){return y<st.x?st.y:0;}
inline int2 status_for(thread const RouterTables& t,device const short* grid,int2 base,int3 p){
    int2 global=world_fluid(p.y);int low=32767;bool center=false;
    for(int i=0;i<13;++i){
        int2 q=(p.xz>>2)-base+4*nearby[i]+int2(12,4);int level=grid[q.y*GRID_W+q.x];
        int edge=level+8;
        if(i==0 && p.y-12>edge)return global;
        bool pokes=p.y+12>edge;
        if(pokes || i==0){
            int2 sea=world_fluid(edge);
            if(at_y(sea,edge)){if(i==0)center=true;if(pokes)return sea;}
        }
        low=min(low,level);
    }
    int level=-32512;
    if(eval_point(t,p.x,p.y,p.z,4)<=0.f){
        float f=center?clamp(1.f-float(low+8-p.y)/64.f,0.f,1.f):0.f;
        float noise=clamp(eval_point(t,p.x,p.y,p.z,1),-1.f,1.f);
        if(noise>-.3f+(1.f-f)*1.1f)level=global.x;
        else if(noise>-.8f+(1.f-f)*1.2f){
            int cy=floor_div(p.y,40);
            float spread=eval_point(t,p.x>>4,cy,p.z>>4,2)*10.f;
            level=min(low,cy*40+20+int(floor(spread/3.f))*3);
        }
    }
    int type=global.y;
    if(level<=-10 && level!=-32512 && type!=2 && abs(eval_point(t,p.x>>6,floor_div(p.y,40),p.z>>6,3))>.3f)type=2;
    return int2(level,type);
}
kernel void fluid_cells(device const int2* xz [[buffer(0)]],device const PerlinOctave* oct [[buffer(1)]],device const StackLayer* layers [[buffer(2)]],device const short* grid [[buffer(3)]],device int4* cells [[buffer(4)]],constant ulong& world [[buffer(5)]],uint2 id [[thread_position_in_grid]]){
    int2 base=aq_origin(xz[id.x]);int gy=int(id.y)/4-7;
    int3 g=int3(base.x+int(id.y%2),gy,base.y+int((id.y>>1)&1));
    Rng r=fluid_rng(world,g);int dx=r.bounded(10),dy=r.bounded(9),dz=r.bounded(10);
    int3 p=g*int3(16,12,16)+int3(dx,dy,dz);RouterTables t{oct,layers};
    int2 st=status_for(t,grid+id.x*GRID_N,base*4,p);
    cells[id.x*AQ_N+id.y]=int4(p,st.x*4+st.y);
}
inline int2 unpack_status(int packed){return int2(packed>>2,packed&3);}
inline float pressure(thread const RouterTables& t,int3 p,int2 a,int2 b,thread float& noise){
    int f=at_y(a,p.y),g=at_y(b,p.y);
    if(f+g==3 && f!=g)return 2.f;
    int diff=abs(a.x-b.x);if(!diff)return 0.f;
    float above=p.y+.5f-.5f*(a.x+b.x),towards=.5f*diff-abs(above);
    float center=towards+(above>0?0.f:3.f);
    float grad=center/(above>0?(center>0?1.5f:2.5f):(center>0?3.f:10.f));
    if(abs(grad)>2.f)return 2.f*grad;
    if(isnan(noise))noise=eval_point(t,p.x,p.y,p.z,0);
    return 2.f*(noise+grad);
}
inline int resolve_fluid(thread const RouterTables& t,device const int4* cells,int3 p,float d,int skip){
    int2 global=world_fluid(p.y);
    if(p.y>skip || at_y(global,p.y)==2)return at_y(global,p.y);
    int3 ds=int3(2147483647),st=int3(0);
    int gy=floor_div(p.y+1,12);
    for(int x=0;x<2;++x)for(int y=-1;y<2;++y)for(int z=0;z<2;++z){
        int4 c=cells[4*(gy+y+7)+2*z+x];int3 v=c.xyz-p;
        int n=v.x*v.x+v.y*v.y+v.z*v.z;
        if(n<=ds.x){ds=int3(n,ds.xy);st=int3(c.w,st.xy);}
        else if(n<=ds.y){ds.yz=int2(n,ds.y);st.yz=int2(c.w,st.y);}
        else if(n<=ds.z){ds.z=n;st.z=c.w;}
    }
    int2 a=unpack_status(st.x),b=unpack_status(st.y),c=unpack_status(st.z);
    int fluid=at_y(a,p.y);float ab=1.f-(ds.y-ds.x)/25.f;
    if(ab<=0.f || (fluid==1 && p.y-1 < -54))return fluid;
    float noise=NAN;
    if(d+ab*pressure(t,p,a,b,noise)>0.f)return 3;
    float ac=1.f-(ds.z-ds.x)/25.f,bc=1.f-(ds.z-ds.y)/25.f;
    if(ac>0.f && d+ab*ac*pressure(t,p,a,c,noise)>0.f)return 3;
    if(bc>0.f && d+ab*bc*pressure(t,p,b,c,noise)>0.f)return 3;
    return fluid;
}
kernel void wet_surface(device const int2* xz [[buffer(0)]],device const PerlinOctave* oct [[buffer(1)]],device const StackLayer* layers [[buffer(2)]],device const float* knots [[buffer(3)]],device const short* grid [[buffer(4)]],device const int4* cells [[buffer(5)]],device const int* solid [[buffer(6)]],device int2* out [[buffer(7)]],uint id [[thread_position_in_grid]]){
    int peak=-32768;for(int z=0;z<=6;++z)for(int x=0;x<=6;++x)peak=max(peak,int(grid[id*GRID_N+(z+4)*GRID_W+x+12]));
    int skip=(floor_div(peak+20,12)+1)*12+10;
    int2 p=xz[id]; int floorY=solid[id],ceiling=min(319,max(skip,62));
    int hit=floorY,wet=0;
    RouterTables t{oct,layers};
    for(int band=(ceiling+64)/8;band>=0 && band*8-57>floorY;--band){
        float v[5],step[5],dens[8];
        for(int c=0;c<5;++c){
            device const float* s=knots+(id*4*49+band)*5+c;
            float dx=(p.x&3)*.25f,dz=(p.y&3)*.25f;
            v[c]=at_level(s,dx,dz);step[c]=(at_level(s+5,dx,dz)-v[c])*.125f;
        }
        for(int j=0;j<8;++j){
            dens[j]=min(un_squeeze(v[0]),v[1]>=-1000000.f && v[1]<0?64.f:v[2]+1.5f*max(abs(v[3]),abs(v[4])));
            for(int c=0;c<5;++c)v[c]+=step[c];
        }
        for(int j=7;j>=0;--j){
            int y=band*8-64+j;if(y>ceiling || y<=floorY)continue;
            int mat=resolve_fluid(t,cells+id*AQ_N,int3(p.x,y,p.y),dens[j],skip);
            if(mat){hit=y;wet=(y<63 && mat!=3);break;}
        }
        if(hit>floorY)break;
    }
    out[id]=int2(hit,wet);
}
