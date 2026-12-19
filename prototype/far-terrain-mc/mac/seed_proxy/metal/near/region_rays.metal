// Query the finite far scene in world space. Screen coverage, front-facing
// triangles and a particular camera never participate in construction.
struct FarRay {
    int4 cell;            // integer reference origin, W query flags, negative disables
    float4 start;         // offset from cell, inclusive lower distance
    float4 direction;     // unit direction, inclusive upper distance
};
struct FarHit {
    int4 block;           // XYZ and BlockKind
    float4 point;         // position relative to block, distance along ray
    float4 normal;        // geometric normal, W positive at the front
    float4 texel;         // sampled atlas RGB, opacity
    float2 uv;
    uint face,model;      // stable template index, plus triangle half
    uint status,nodes,columns,tests;
};
constant int REQUIRE_COVERAGE=1, EXCLUDE_TRANSMISSION=2, OPEN_ENDPOINT=4;
constant uint FAR_MISS=0, FAR_HIT=1, FAR_UNRESOLVED=2, FAR_INACTIVE=3;
struct FarGrid {
    uint width,height,side,rayCount;
    uint atlasWidth,atlasHeight,seed,unused;
};
static_assert(sizeof(FarRay)==48 && sizeof(FarHit)==96 && sizeof(FarGrid)==32,"Far ray ABI");

inline uint far_index(uint2 cell,uint side) {
    return (side*side-1)/3+cell.y*side+cell.x;
}

// A node covers a power-of-two square of columns. At the leaves the four
// columns are looked up directly. Empty nodes have an inverted interval.
kernel void far_bound(device const RegionColumn *cols,constant int4 &domain,device const int *tiles,device const uchar *farFlag,device short2 *bands,constant uint &side,uint id [[thread_position_in_grid]]) {
    uint2 cell=uint2(id%side,id/side);
    int2 p=int2(cell*2);
    int2 tile=p>>4;
    int index=any(tile>=domain.zw)?-1:tiles[tile.y*domain.z+tile.x];
    short2 extent=short2(32767,-32768);
    if(index>=0 && farFlag[index]) {
        int j=index*256+(p.y&15)*16+(p.x&15);
        for(int i=0;i<4;i++) {
            device const RegionColumn &c=cols[j+(i&1)+16*(i>>1)];
            extent.y=max(extent.y,short(c.y+int(c.high)+1));
        }
        extent.x=-64;
    }
    bands[far_index(cell,side)]=extent;
}
kernel void far_merge(device short2 *bands,constant uint &side,uint id [[thread_position_in_grid]]) {
    uint2 cell=uint2(id%side,id/side);
    short2 extent=short2(32767,-32768);
    for(int i=0;i<4;i++) {
        short2 bounds=bands[far_index(cell*2+uint2(i&1,i>>1),side*2)];
        extent.x=min(extent.x,bounds.x);
        extent.y=max(extent.y,bounds.y);
    }
    bands[far_index(cell,side)]=extent;
}
inline float2 far_segment(float pos,float dir,float lo,float hi) {
    if(dir==0.f) return pos>=lo && pos<=hi ? float2(-INFINITY,INFINITY) : float2(INFINITY,-INFINITY);
    float a=(lo-pos)/dir,b=(hi-pos)/dir;
    return float2(min(a,b),max(a,b));
}
inline float2 far_overlap(float2 a,float2 b) { return float2(max(a.x,b.x),min(a.y,b.y)); }
inline float far_margin(float t) { return .0001f+fabs(t)*(8.f*FLT_EPSILON); }
inline bool far_nonempty(float2 t) { return t.x<=t.y || (isfinite(t.x) && isfinite(t.y) && t.x-t.y<=far_margin(t.y)); }
inline float2 far_xz(thread const FarRay &ray,int2 lo,int size,float limit) {
    // A shifted plant may extend outside its cell. Include both sides even
    // when the ray is parallel to the grid or lies exactly on a tile edge.
    float2 a=float2(lo-ray.cell.xz);
    float2 b=a+float(size);
    float2 tx=far_segment(ray.start.x,ray.direction.x,a.x-.25f,b.x+.25f);
    float2 tz=far_segment(ray.start.z,ray.direction.z,a.y-.25f,b.y+.25f);
    return far_overlap(far_overlap(tx,tz),float2(ray.start.w,limit));
}
inline bool earlier(int3 p,uint key,thread const FarHit &hit) {
    if(hit.status!=FAR_HIT) return true;
    if(p.y!=hit.block.y) return p.y<hit.block.y;
    if(p.z!=hit.block.z) return p.z<hit.block.z;
    if(p.x!=hit.block.x) return p.x<hit.block.x;
    return key<hit.model;
}
// A finite provider can be queried as a layer, or asked to certify an
// entire segment. The latter is necessary for shadow and ReSTIR visibility.
// Test all touched tiles, including the quarter-block halo of shifted plants.
inline float far_uncovered(thread const Region &r,device const uchar *owners,thread const FarRay &ray,float limit) {
    float2 t=far_overlap(float2(ray.start.w,limit),far_segment(ray.start.y,ray.direction.y,float(-64-ray.cell.y),float(320-ray.cell.y)));
    if(!far_nonempty(t)) return INFINITY;
    int axis=abs(ray.direction.x)>=abs(ray.direction.z)?0:1, other=1-axis;
    float2 s=ray.start.xz,d=ray.direction.xz;
    int2 eye=ray.cell.xz;
    float2 u=s[axis]+t*d[axis];
    float padding=.25f+far_margin(limit);
    int first=(eye[axis]+int(floor(min(u.x,u.y)-padding)))>>4;
    int last=(eye[axis]+int(floor(max(u.x,u.y)+padding)))>>4;
    float unknown=INFINITY;
    for(int i=0;i<=last-first;i++) {
        int a=d[axis]<0.f?last-i:first+i;
        float p=float(16*a-eye[axis]);
        float2 at=far_overlap(t,far_segment(s[axis],d[axis],p-padding,p+16.f+padding));
        // Slabs are visited in ray order, including for negative axes.
        // Once past the first gap no later tile can certify the segment.
        if(at.x>unknown) break;
        if(!far_nonempty(at)) continue;
        float2 v=s[other]+at*d[other];
        int lo=(eye[other]+int(floor(min(v.x,v.y)-padding)))>>4;
        int hi=(eye[other]+int(floor(max(v.x,v.y)+padding)))>>4;
        for(int b=lo;b<=hi;b++) {
            int tile=r.tile(axis?int2(b,a):int2(a,b));
            if(tile>=0 && owners[tile]) continue;
            float q=float(16*b-eye[other]);
            float2 gap=far_overlap(at,far_segment(s[other],d[other],q-padding,q+16.f+padding));
            if(far_nonempty(gap)) unknown=min(unknown,gap.x);
        }
    }
    return unknown;
}

struct FarSurface {
    Region region;
    device const uchar *farFlag;
    device const StateInfo *info;
    device const LocalBlockQuad *models;
    device const uint *ranges;
    device const uchar *sides;
    device const short2 *bands;
    device const uchar4 *pixels;
    device const float4 *sprites;
    FarGrid grid;
    FarRay ray;
    FarHit hit;
    int a,b,c;
    float3 shear;

    void begin() {
        hit={};
        hit.point.w=ray.direction.w;
        float3 d=abs(ray.direction.xyz);
        c=d.x>d.y?(d.x>d.z?0:2):(d.y>d.z?1:2);
        a=(c+1)%3;b=(c+2)%3;
        shear=float3(ray.direction[a],ray.direction[b],1.f)/ray.direction[c];
    }
    float2 flatten(float3 p) const { return float2(p[a],p[b])-p[c]*shear.xy; }

    void triangle(int3 pos,uint state,int face,uint key,int layer,thread float3 *points,thread float2 *uv,int i,int j,int k) {
        hit.tests++;
        float3 delta=float3(pos-ray.cell.xyz)-ray.start.xyz;
        float3 v0=delta+points[i],v1=delta+points[j],v2=delta+points[k];
        float2 p=flatten(v0),q=flatten(v1),r=flatten(v2);
        float3 edges=float3(q.x*r.y-q.y*r.x,r.x*p.y-r.y*p.x,p.x*q.y-p.y*q.x);
        if(any(edges<0.f) && any(edges>0.f)) return;
        float det=edges.x+edges.y+edges.z;
        if(det==0.f) return;
        float3 w=edges/det;
        float distance=dot(w,float3(v0[c],v1[c],v2[c]))*shear.z;
        if(!(distance>=ray.start.w && distance<=hit.point.w)) return;
        if((ray.cell.w&OPEN_ENDPOINT) && distance>=ray.direction.w) return;
        if(distance==hit.point.w && !earlier(pos,key,hit)) return;
        float2 coord=uv[i]*w.x+uv[j]*w.y+uv[k]*w.z;
        uint2 dim=uint2(grid.atlasWidth,grid.atlasHeight);
        uint2 pixel=min(uint2(max(coord,0.f)*float2(dim)),dim-1u);
        uchar4 color=pixels[pixel.y*dim.x+pixel.x];
        if(layer==1 && color.w<128) return;
        float3 normal=normalize(cross(points[j]-points[i],points[k]-points[i]));
        if(dot(normal,float3(side_offset[face]))<0) normal=-normal;
        hit.status=FAR_HIT;
        hit.block=int4(pos,state);
        hit.point=float4(points[i]*w.x+points[j]*w.y+points[k]*w.z,distance);
        hit.normal=float4(normal,dot(ray.direction.xyz,normal)<=0?1.f:-1.f);
        hit.uv=coord;
        hit.texel=float4(color)/255.f;
        hit.face=face;
        hit.model=key;
    }
    void quad(int3 p,uint s,int f,uint key,int layer,thread float3 *points,thread float2 *uv) {
        triangle(p,s,f,key*2,layer,points,uv,0,1,2);
        triangle(p,s,f,key*2+1,layer,points,uv,2,3,0);
    }
    void water(int3 pos,thread const uint *adj) {
        WaterSurface surface;
        if(!surface.build(region,info,pos,adj)) return;
        float3 points[4];
        float2 uv[4];
        for(int f=0;f<6;f++) {
            if(!surface.open(f)) continue;
            surface.face(f,sprites,points,uv);
            quad(pos,Water,f,f<2?1-f:f,2,points,uv);
        }
    }
    void block(int j,int3 p,uchar s) {
        uint material=region.model(j,p.y,s);
        uint adj[6];
        bool buried=true;
        for(int f=0;f<6;f++) {
            int3 q=p+side_offset[f];
            adj[f]=region.neighborModel(f<2?j:region.index(q.xz),q.y);
            if(info[adj[f]].permeable) buried=false;
        }
        if((ray.cell.w&EXCLUDE_TRANSMISSION) && (s==Water || s==Ice)) return;
        if(water_model(info,material) && !(ray.cell.w&EXCLUDE_TRANSMISSION)) water(p,adj);
        if(s==Water) return;
        if(buried && info[material].opacity==15) return;
        uint key=material*4+model_variant(p);
        float3 shift=plant_shift(p,s);
        for(uint k=ranges[key];k<ranges[key+1];k++) {
            device const LocalBlockQuad &q=models[k];
            if(!model_face_visible(material,q.cull,adj,sides,StateCount)) continue;
            float3 points[4];
            float2 tex[4];
            for(int i=0;i<4;i++) {
                points[i]=shift+float3(as_type<float>(q.attributes[i][0]),as_type<float>(q.attributes[i][1]),as_type<float>(q.attributes[i][2]));
                tex[i]=float2(as_type<float>(q.attributes[i][3]),as_type<float>(q.attributes[i][4]));
            }
            quad(p,material,q.face,k,q.layer,points,tex);
        }
    }
    void column(int2 p) {
        int j=region.index(p);
        if(j<0 || !farFlag[j/256]) return;
        float2 t=far_xz(ray,p,1,hit.point.w);
        if(!far_nonempty(t)) return;
        hit.columns++;
        device const RegionColumn &column=region.cols[j];
        float2 h=ray.start.y+t*ray.direction.y;
        float eps=far_margin(t.y);
        int low=max(-64,ray.cell.y+int(floor(min(h.x,h.y)-1.f-eps)));
        int high=min(column.y+int(column.high),ray.cell.y+int(floor(max(h.x,h.y)+.2f+eps)));
        for(int k=0;k<=high-low;k++) {
            int y=ray.direction.y<0?high-k:low+k;
            float base=float(y-ray.cell.y);
            float2 span=far_overlap(t,far_segment(ray.start.y,ray.direction.y,base-.2f,base+1.f));
            if(span.x>hit.point.w+eps) break;
            if(!far_nonempty(span)) continue;
            uchar state=region.block(j,y);
            if(state) block(j,int3(p.x,y,p.y),state);
        }
    }
    void traverse() {
        int2 cell=0;
        int size=int(grid.side);
        int2 flip=int2(ray.direction.x<0.f,ray.direction.z<0.f);
        int2 base=region.domain.xy*16;
        // The two parity bits give the current child. Ascending clears them,
        // so a ray needs no stack even when it traverses an entire region.
        while(true) {
            short2 bound=bands[far_index(uint2(cell),grid.side/uint(size))];
            int2 p=base+cell*size;
            hit.nodes++;
            if(bound.x<=bound.y) {
                float2 t=far_xz(ray,p,size,hit.point.w);
                float2 interval=float2(int2(bound)-ray.cell.y)+float2(-.2f,0.f);
                t=far_overlap(t,far_segment(ray.start.y,ray.direction.y,interval.x,interval.y));
                if(far_nonempty(t)) {
                    if(size>2) { cell=cell*2+flip;size>>=1;continue; }
                    for(int i=0;i<4;i++) column(p+(int2(i&1,i>>1)^flip));
                }
            }
            while(true) {
                if(size==int(grid.side)) return;
                int2 child=(cell&1)^flip;
                int next=child.x+2*child.y+1;
                cell>>=1;
                if(next<4) { cell=cell*2+(int2(next&1,next>>1)^flip);break; }
                size<<=1;
            }
        }
    }
    // Diagnostic control. Sweep every unit slab on the dominant horizontal
    // axis without consulting a height bound or an acceleration node.
    void linear() {
        int2 base=region.domain.xy*16;
        int2 end=base+region.domain.zw*16;
        int u=abs(ray.direction.x)>=abs(ray.direction.z)?0:1,v=1-u;
        float2 start=ray.start.xz,dir=ray.direction.xz;
        int2 origin=ray.cell.xz;
        float2 h=start[u]+dir[u]*float2(ray.start.w,ray.direction.w);
        int first=max(base[u],origin[u]+int(floor(min(h.x,h.y)-1.26f)));
        int last=min(end[u]-1,origin[u]+int(floor(max(h.x,h.y)+.26f)));
        for(int n=0;n<=last-first;n++) {
            int x=dir[u]<0?last-n:first+n;
            float p=float(x-origin[u]);
            float2 t=far_overlap(float2(ray.start.w,hit.point.w),far_segment(start[u],dir[u],p-.25f,p+1.25f));
            if(!far_nonempty(t)) continue;
            float2 z=start[v]+dir[v]*t;
            int a=max(base[v],origin[v]+int(floor(min(z.x,z.y)-1.26f)));
            int b=min(end[v]-1,origin[v]+int(floor(max(z.x,z.y)+.26f)));
            for(int y=a;y<=b;y++) column(u?int2(y,x):int2(x,y));
        }
    }
};

// Independent of ray type. A consumer can supply batched primary, bounce or
// light-visibility queries. FAR_MISS refers to this finite proxy only.
kernel void far_trace(device const FarRay *rays,device FarHit *out,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const Occupancy *occupancy,device const uchar *farFlag,device const StateInfo *info,device const LocalBlockQuad *models,device const uint *ranges,device const uchar *sides,device const short2 *bands,device const uchar4 *pixels,device const float4 *sprites,constant FarGrid &grid,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device const uint *stamps,constant uint &linear,uint id [[thread_position_in_grid]]) {
    FarRay ray=rays[id];
    if(ray.cell.w<0) {
        FarHit empty={};
        empty.status=FAR_INACTIVE;
        out[id]=empty;
        return;
    }
    if((ray.cell.w & ~7)!=0 || ray.direction.w>1.e8f || any(abs(ray.cell.xyz)>int3(100000000)) || any(abs(ray.start.xyz)>float3(1.e8f)) || abs(dot(ray.direction.xyz,ray.direction.xyz)-1.f)>1.e-4f || !all(isfinite(ray.direction)) || !all(isfinite(ray.start)) || ray.start.w<0 || ray.start.w>ray.direction.w || !any(ray.direction.xyz!=0.f)) {
        FarHit empty={};
        empty.status=FAR_UNRESOLVED;
        out[id]=empty;
        return;
    }
    FarSurface surface{{domain,tiles,cols,nullptr,0,{occupancy,{sites,overflow,capacity}},stamps},farFlag,info,models,ranges,sides,bands,pixels,sprites,grid,ray};
    surface.begin();
    if(linear) surface.linear();
    else surface.traverse();
    float gap=(ray.cell.w&REQUIRE_COVERAGE)?far_uncovered(surface.region,farFlag,ray,surface.hit.point.w):INFINITY;
    if(gap<=surface.hit.point.w) {
        surface.hit.status=FAR_UNRESOLVED;
        surface.hit.point.w=gap;
    }
    out[id]=surface.hit;
}

inline float far_uniform(thread uint &state) {
    state=state*747796405u+2891336453u;
    uint word=((state>>((state>>28u)+4u))^state)*277803737u;
    return float((word^(word>>22))>>8)*0x1p-24f;
}
inline float3 far_lobe(float3 n,thread uint &seed) {
    float a=far_uniform(seed)*2.f*M_PI_F;
    float r2=far_uniform(seed);
    float3 x=normalize(cross(abs(n.y)<.9f?float3(0,1,0):float3(1,0,0),n));
    float3 z=cross(n,x);
    return normalize(n*sqrt(1.f-r2)+(cos(a)*x+sin(a)*z)*sqrt(r2));
}
inline FarRay far_camera_ray(constant ProjectionView &view,uint id,float limit) {
    uint2 size=view.layout.xy;
    float2 uv=(float2(id%size.x,id/size.x)+.5f)/float2(size);
    float3 local=float3((2.f*uv.x-1.f)/view.projection[0][0],(1.f-2.f*uv.y)/view.projection[1][1],-1);
    float3 dir=normalize((transpose(view.rotation)*float4(local,0)).xyz);
    return {int4(int3(view.eyeFloor.xyz),0),float4(-view.negativeFraction.xyz,.001f),float4(dir,limit)};
}
kernel void far_primary(constant ProjectionView &view,device FarRay *rays,constant float &limit,uint id [[thread_position_in_grid]]) {
    rays[id]=far_camera_ray(view,id,limit);
}

constant float3 FAR_SUN=float3(-.45f,.8f,-.18f);
inline float3 far_sky(float3 dir) {
    float h=clamp(dir.y*1.8f,0.f,1.f);
    return mix(float3(.67f,.8f,1.f),float3(.16f,.38f,.78f),sqrt(h));
}
inline float3 far_albedo(thread const Region &r,device const BiomeRule *rules,device const LocalBlockQuad *models,thread const FarHit &h) {
    uint state=uint(h.block.w);
    bool tinted=state==Water || models[h.model/2].tint>=0;
    float3 color=h.texel.xyz;
    if(tinted) color*=float3(biome_tint(r,rules,h.block.xyz,state))/255.f;
    return pow(clamp(color,0.f,1.f),float3(2.2f));
}
inline FarRay far_spawn(thread const FarHit &hit,float3 dir,float limit) {
    float3 n=dot(dir,hit.normal.xyz)<0?-hit.normal.xyz:hit.normal.xyz;
    return {int4(hit.block.xyz,0),float4(hit.point.xyz+.0002f*n,.0001f),float4(dir,limit)};
}

// One cosine-weighted diffuse sample or a Fresnel-weighted dielectric sample.
// A separate shadow ray is traced at each vertex. Neither uses a camera depth.
kernel void far_scatter(device const FarRay *incoming,device const FarHit *hits,device FarRay *shadow,device FarRay *bounce,constant uint &seed,uint id [[thread_position_in_grid]]) {
    FarHit h=hits[id];
    FarRay src=incoming[id];
    if(h.status!=FAR_HIT) {
        FarRay inactive={int4(0,0,0,-1),float4(0),float4(0,1,0,0)};
        shadow[id]=inactive;bounce[id]=inactive;
        return;
    }
    uint rng=(id*2654435761u)^seed;
    float3 n=h.normal.xyz*h.normal.w;
    float3 dir;
    if(h.block.w==Water || h.block.w==Ice) {
        float eta=h.block.w==Water?1.333f:1.31f;
        float ratio=h.normal.w<0?eta:1.f/eta;
        float3 transmitted=refract(src.direction.xyz,n,ratio);
        float r=(1.f-eta)/(1.f+eta);
        float fresnel=r*r+(1.f-r*r)*pow(saturate(1.f+dot(n,src.direction.xyz)),5.f);
        dir=dot(transmitted,transmitted)<.5f || far_uniform(rng)<fresnel ? reflect(src.direction.xyz,n) : transmitted;
    } else dir=far_lobe(n,rng);
    shadow[id]=far_spawn(h,normalize(FAR_SUN),src.direction.w);
    bounce[id]=far_spawn(h,normalize(dir),src.direction.w);
}

kernel void far_integrate(device const FarRay *rays,device const FarHit *hits,device const FarHit *shadows,device const FarRay *rays2,device const FarHit *second,device const FarHit *shadows2,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,constant ulong &zoom,device const BiomeRule *rules,device const LocalBlockQuad *models,device const uchar *emission,device float4 *direct,device float4 *lit,device const uchar *perm,uint id [[thread_position_in_grid]]) {
    Region r{domain,tiles,cols,quarts,zoom,{},nullptr,perm};
    FarHit h=hits[id],other=second[id];
    if(h.status!=FAR_HIT) {
        direct[id]=lit[id]=h.status==FAR_MISS?float4(far_sky(rays[id].direction.xyz),1):float4(1,0,1,0);
        return;
    }
    float3 sun=normalize(FAR_SUN);
    float3 flux=float3(1.45f,1.31f,1.14f);
    float3 a=far_albedo(r,rules,models,h);
    float3 b=other.status==FAR_HIT?far_albedo(r,rules,models,other):float3(0);
    bool glass=h.block.w==Water || h.block.w==Ice;
    float cosA=glass?0.f:max(0.f,dot(sun,h.normal.xyz*h.normal.w));
    float cosB=max(0.f,dot(sun,other.normal.xyz*other.normal.w));
    float3 primary=a*(float(emission[h.block.w])/15.f+flux*cosA*float(shadows[id].status==FAR_MISS));
    float3 indirect=other.status==FAR_MISS ? far_sky(rays2[id].direction.xyz) : b*(float(emission[other.block.w])/15.f+flux*cosB*float(shadows2[id].status==FAR_MISS));
    float3 throughput=glass ? mix(float3(1),a,.25f) : a;
    if(glass && h.normal.w>0 && dot(rays2[id].direction.xyz,h.normal.xyz)<0)
        throughput*=exp(-min(other.point.w,48.f)*float3(.105f,.036f,.014f));
    bool missing=shadows[id].status==FAR_UNRESOLVED || other.status==FAR_UNRESOLVED || (other.status==FAR_HIT && shadows2[id].status==FAR_UNRESOLVED);
    direct[id]=float4(primary,1);
    lit[id]=float4(primary+indirect*throughput,missing?0.f:1.f);
}

// Interleave camera, shadow, indirect and non-camera directions in a small
// diagnostic batch. Tile edges and axis-parallel rays exercise zero slopes.
kernel void far_audit_rays(device const FarRay *primary,device const FarRay *shadow,device const FarRay *bounce,device const int2 *chunks,device const RegionColumn *cols,constant uint &tileCount,constant FarGrid &grid,device FarRay *out,uint id [[thread_position_in_grid]]) {
    uint seed=grid.seed^id;
    uint k=min(grid.rayCount-1,uint(far_uniform(seed)*grid.rayCount));
    if(id%4==0) { out[id]=primary[k];return; }
    if(id%4==1 && shadow[k].direction.w>0.f) { out[id]=shadow[k];return; }
    if(id%4==2 && bounce[k].direction.w>0.f) { out[id]=bounce[k];return; }
    uint tile=min(tileCount-1,uint(far_uniform(seed)*tileCount));
    int2 p=chunks[tile]*16;
    int3 cell=int3(p.x,cols[tile*256].y+4,p.y);
    float angle=far_uniform(seed)*2.f*M_PI_F;
    float h=far_uniform(seed)*2.f-1.f;
    float s=sqrt(1.f-h*h);
    float3 d=float3(cos(angle)*s,h,sin(angle)*s);
    if((id&8)==0) d=float3(side_offset[(id>>4)%6]);
    out[id]=FarRay{int4(cell,0),float4(0,0,0,.0001f),float4(d,primary[k].direction.w)};
}
