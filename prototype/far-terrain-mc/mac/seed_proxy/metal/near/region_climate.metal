// Climate and flower simplex permutations use fixed legacy seeds, independent of the world.
inline uint legacy_step(thread ulong &state) {
    state=(state*25214903917ul+11ul)&0xfffffffffffful;
    return uint(state>>17);
}
kernel void climate_permutations(device uchar *out,uint i [[thread_position_in_grid]]) {
    // The three frozen-temperature octaves share a single random stream.
    ulong s=(i==0?1234ul:i==1?2345ul:3456ul)^25214903917ul;
    for(uint octave=0;octave<(i==2?3u:1u);octave++) {
        for(int j=0;j<6;j++) legacy_step(s);
        device uchar *perm=out+256*(i+octave);
        for(int j=0;j<256;j++) perm[j]=uchar(j);
        for(uint j=0;j<256;j++) {
            uint n=256-j, x=legacy_step(s);
            while(x-x%n+n-1>=0x80000000u) x=legacy_step(s);
            uint k=j+((n&(n-1))==0 ? uint((ulong(x)*n)>>31) : x%n);
            uchar tmp=perm[j]; perm[j]=perm[k]; perm[k]=tmp;
        }
    }
}
inline float climate_simplex(device const uchar *perm,float2 p) {
    int2 base=int2(floor(p+(p.x+p.y)*.366025403784f));
    float2 d=p-float2(base)+float(base.x+base.y)*.211324865405f;
    float sum=0;
    for(int i=0;i<3;i++) {
        int2 step=i==1 ? int2(d.x>d.y,d.x<=d.y) : int2(i/2);
        int2 uv=base+step;
        int h=perm[(uv.x+perm[uv.y&255])&255]%12;
        float2 delta=d-float2(step)+float(i)*.211324865405f;
        float k=max(0.f,.5f-dot(delta,delta)); k*=k;
        sum+=k*k*dot(float2(grad_c(h,0),grad_c(h,1)),delta);
    }
    return sum*70.f;
}

// Preserve Java's binary64 rounding when a diagonal gradient nearly
// cancels. A residual of either sign can change ceil(noise * ratio).
// Keep the low 64 bits in units of 2^-58. The integer parts cancel
// before use, and all simplex offsets fit in the signed interval [-32,32).
// At scale 1/25 the smallest nonzero input has a binary64 ulp of 2^-57.
inline ulong placement_round(ulong bits,float value) {
    int shift=int(as_type<uint>(abs(value))>>23)-127+6;
    if(shift<=0) return bits;
    // Near a power of two the float estimate may round up to the
    // next binade. Recover the side from the exact low bits.
    if((as_type<uint>(value)&0x7fffffu)==0u) {
        ulong magnitude=value<0.f?0ul-bits:bits;
        ulong power=shift>=12?0ul:1ul<<(shift+52);
        if(as_type<long>(magnitude-power)<0) shift--;
    }
    ulong mask=(1ul<<shift)-1ul;
    return (bits+(mask>>1)+((bits>>shift)&1ul))&~mask;
}
inline ulong placement_axis(int p,int divisor) {
    uint n=abs(p),d=uint(divisor),r=n%d;
    // Both divisors (5 and 25) are odd. A nonzero remainder has
    // more low bits, so keep a sticky bit when rounding the quotient.
    ulong bits=(ulong(n/d)<<58)+(((ulong(r)<<58)/d)|ulong(r!=0));
    ulong q=placement_round(bits,float(n)/float(d));
    return p<0?0ul-q:q;
}
inline Wide placement_wide(long q) {
    float hi=float(q);
    return Wide(hi*0x1p-58f,float(q-long(hi))*0x1p-58f);
}
inline long placement_add(long a,long b) {
    long q=a+b;
    return as_type<long>(placement_round(ulong(q),float(q)*0x1p-58f));
}
inline long placement_delta(int p,int divisor,int cell,ulong unskew,float estimate) {
    ulong origin=placement_round((ulong(cell)<<58)-unskew,float(cell)-estimate);
    long q=as_type<long>(placement_axis(p,divisor)-origin);
    return placement_add(q,0);
}

// NoiseBasedCountPlacement converts to float only after summing all
// three corners. Form x - (i - (i+j)*G2) in that order on each axis.
__attribute__((noinline)) float placement_simplex(device const uchar *perm,int2 point,int divisor) {
    Wide skew=Wide(point.x+point.y)/Wide(divisor)*Wide(.3660254180431366f,-1.42586980e-8f);
    int2 base=int2(mth_floor(Wide(point.x)/Wide(divisor)+skew),mth_floor(Wide(point.y)/Wide(divisor)+skew));
    constexpr long g=0xd8658ba6fcce40l; // ((3 - sqrt(3)) / 6) * 2^58
    int index=base.x+base.y;
    float estimate=float(index)*.2113248705863953f;
    ulong unskew=placement_round(ulong(index)*ulong(g),estimate);
    long x=placement_delta(point.x,divisor,base.x,unskew,estimate);
    long z=placement_delta(point.y,divisor,base.y,unskew,estimate);
    Wide sum(0);
    for(int i=0;i<3;i++) {
        int2 step=i==1 ? int2(x>z,x<=z) : int2(i/2);
        long u=placement_add(placement_add(x,-(long(step.x)<<58)),i*g);
        long v=placement_add(placement_add(z,-(long(step.y)<<58)),i*g);
        Wide dx=placement_wide(u),dz=placement_wide(v);
        Wide k=Wide(.5f)-dx*dx-dz*dz;
        if(k<Wide(0)) continue;
        int2 uv=base+step;
        int h=perm[(uv.x+perm[uv.y&255])&255]%12;
        k=k*k;
        sum=sum+k*k*placement_wide(grad_c(h,0)*u+grad_c(h,1)*v);
    }
    return float(sum*Wide(70));
}
inline int placement_count(float noise,int ratio) {
    // Do not extract the fractional part with v-floor(v). A tiny
    // negative residual rounds to a fractional part of exactly 1.
    Wide value=Wide(noise)*Wide(ratio);
    int count=int(ceil(value.hi));
    return count+int(Wide(count)<value);
}

constant int deep_frozen_ocean=12, desert_biome=15, eroded_badlands=20, frozen_ocean=23, spike_biome=27;
inline bool old_growth_taiga(int biome) { return biome==38 || biome==39; }
inline bool frozen_sea(int biome) { return biome==deep_frozen_ocean || biome==frozen_ocean; }
inline float frozen_temperature(device const uchar *perm,int2 p,float base) {
    float2 v=float2(p)*.05f;
    float large=climate_simplex(perm+512,v)/7.f;
    large+=climate_simplex(perm+768,v*.5f)*(2.f/7.f);
    large+=climate_simplex(perm+1024,v*.25f)*(4.f/7.f);
    if(large*7.f+climate_simplex(perm+256,float2(p)*.2f)<.3f && climate_simplex(perm+256,float2(p)*.09f)<.8f) return .2f;
    return base;
}
inline float climate_temperature(device const uchar *perm,int2 p,int y,int biome,float base) {
    float t=frozen_sea(biome)?frozen_temperature(perm,p,base):base;
    if(y>80) t-=(climate_simplex(perm,float2(p)/8.f)*8.f+y-80.f)*.05f/40.f;
    return t;
}
