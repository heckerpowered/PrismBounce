// PFT1 runtime layout: min/max Y (+64) per quadtree node in breadth-first
// order, then twelve little-endian occupancy words per column. A zero node is empty.
struct FarHit { float t; vec3 normal; };
bool farSlab(float o,float d,float lo,float hi,inout float enter,inout float leave) {
    if(d==0.) return o>=lo && o<hi;
    vec2 t=(vec2(lo,hi)-o)/d;
    enter=max(enter,min(t.x,t.y)); leave=min(leave,max(t.x,t.y));
    return enter<leave;
}
int farCell(float p,float d,float pitch) {
    return d<0. ? int(ceil(p/pitch))-1 : int(floor(p/pitch));
}
float farNext(float o,float d,int base,int size,float pitch) {
    return d==0. ? 3.4e38 : (float(base+(d>0.?size:0))*pitch-o)/d;
}
// GLSL 330 nonzero integer bit scans (no GLSL 400 builtins).
int farMsbNonzero(uint x) {
    int b=0;
    if ((x>>16u)!=0u) {x>>=16u;b+=16;}
    if ((x>> 8u)!=0u) {x>>= 8u;b+= 8;}
    if ((x>> 4u)!=0u) {x>>= 4u;b+= 4;}
    if ((x>> 2u)!=0u) {x>>= 2u;b+= 2;}
    if ((x>> 1u)!=0u) {b+=1;}
    return b;
}
bool farLeaf(int words,int column,float y,float dy,float first,float last,out float hit,out bool vertical) {
    float a=y+first*dy, b=y+last*dy;
    int lo=clamp(int(floor(min(a,b))),0,383), hi=clamp(int(floor(max(a,b))),0,383);
    for(int i=0;i<=(hi>>5)-(lo>>5);++i) {
        int w=dy<0.?(hi>>5)-i:(lo>>5)+i;
        uint bits=FAR_WORD(words+12*column+w);
        int l=max(0,lo-32*w), h=min(31,hi-32*w);
        bits &= (0xffffffffu<<uint(l)) & (0xffffffffu>>uint(31-h));
        if(bits==0u) continue;
        // A run touched only at the segment endpoint can be followed by another run.
        while(bits!=0u) {
            int bit=dy<0.?farMsbNonzero(bits):farMsbNonzero(bits & (0u-bits)), blockY=32*w+bit;
            if(dy==0.) {hit=first;vertical=false;return true;}
            float t0=(float(blockY)-y)/dy,t1=(float(blockY+1)-y)/dy;
            float t=max(first,min(t0,t1));
            if(t<min(last,max(t0,t1))) {hit=t;vertical=min(t0,t1)>first;return true;}
            bits &= ~(1u<<uint(bit));
        }
    }
    return false;
}
// World Y, tile-relative XZ; d is normalized, distances are in blocks.
// hier=false is the same leaf geometry visited one horizontal cell at a time.
bool farTrace(vec3 o,vec3 d,float minT,float maxT,int cells,float pitch,int words,bool hier,out FarHit result) {
    float span=float(cells)*pitch,enter=minT,leave=maxT;
    if(!farSlab(o.x,d.x,0.,span,enter,leave)||!farSlab(o.z,d.z,0.,span,enter,leave)
        ||!farSlab(o.y,d.y,-64.,320.,enter,leave))return false;
    vec3 p=o+enter*d;
    ivec2 cell=clamp(ivec2(farCell(p.x,d.x,pitch),farCell(p.z,d.z,pitch)),ivec2(0),ivec2(cells-1));
    int face=abs(p.x)<.02||abs(p.x-span)<.02?0:abs(p.z)<.02||abs(p.z-span)<.02?2:1;
    float t=0.,stop=leave-enter;
    for(int step=0;step<=2*cells+2 && t<stop;++step) {
        int size=hier?cells:1;
        ivec2 base; vec2 crossT; float end;
        for(;;size/=2) {
            base=(cell/size)*size;
            crossT=vec2(farNext(p.x,d.x,base.x,size,pitch),farNext(p.z,d.z,base.y,size,pitch));
            end=min(stop,min(crossT.x,crossT.y));
            if(!hier)break;
            int width=cells/size;
            uint range=FAR_WORD((width*width-1)/3+(base.y/size)*width+base.x/size);
            vec2 yy=p.y+64.+vec2(t,end)*d.y;
            if(range==0u || max(yy.x,yy.y)<float(range&65535u) || min(yy.x,yy.y)>=float(range>>16u))break;
            if(size==1)break;
        }
        if(size==1 && end>t) {
            float hit;bool vertical;
            if(farLeaf(words,cell.y*cells+cell.x,p.y+64.,d.y,t,end,hit,vertical)) {
                int axis=vertical?1:face;vec3 n=vec3(0);n[axis]=d[axis]>0.?-1.:1.;
                result=FarHit(enter+hit,n);return true;
            }
        }
        if(end>=stop)break;
        bool x=crossT.x<=crossT.y,z=crossT.y<=crossT.x;
        vec2 edge=(p.xz+end*d.xz)/pitch;
        // Crossing coordinates are integer boundaries. Clamp the other coordinate
        // to this node to avoid losing a leaf at a nearly coincident corner.
        cell.x=x?(d.x>0.?base.x+size:base.x-1):clamp(int(floor(edge.x)),base.x,base.x+size-1);
        cell.y=z?(d.z>0.?base.y+size:base.y-1):clamp(int(floor(edge.y)),base.y,base.y+size-1);
        if(any(lessThan(cell,ivec2(0)))||any(greaterThanEqual(cell,ivec2(cells))))break;
        face=x?0:2;t=max(t,end);
    }
    return false;
}
vec3 farAlbedo(float y) {return mix(vec3(.20,.31,.26),vec3(.59,.61,.44),clamp((y-48.)/139.,0.,1.));}
