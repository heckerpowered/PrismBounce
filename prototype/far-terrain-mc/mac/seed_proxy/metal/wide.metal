#include <metal_stdlib>
using namespace metal;
#pragma clang fp contract(off)
using uint8_t=uchar;
using uint32_t=uint;
using int32_t=int;

// Compensated coordinate arithmetic for devices without native binary64.
// Keep the Jacobian and noise graph in the vanilla binary32 precision.
struct Wide {
    float hi,lo;
    Wide()=default;
    Wide(float h):hi(h),lo(0.f){}
    Wide(int i):hi(float(i)),lo(float(long(i)-long(hi))){}
    Wide(float h,float l):hi(h),lo(l){}
    explicit operator float() const {return hi+lo;}
};
inline Wide renorm(float a,float b){float s=a+b;return Wide(s,b-(s-a));}
inline Wide operator+(Wide a,Wide b){
    float s=a.hi+b.hi,v=s-a.hi;
    float err=(a.hi-(s-v))+(b.hi-v);
    return renorm(s,err+(a.lo+b.lo));
}
inline Wide operator-(Wide a){return Wide(-a.hi,-a.lo);}
inline Wide operator-(Wide a,Wide b){return a+(-b);}
inline Wide operator*(Wide a,Wide b){
    float p=a.hi*b.hi;
    return renorm(p,fma(a.hi,b.hi,-p)+(a.hi*b.lo+a.lo*b.hi));
}
inline Wide operator/(Wide a,Wide b){
    float q=a.hi/b.hi;
    Wide rest=a-Wide(q)*b;
    return renorm(q,(rest.hi+rest.lo)/b.hi);
}
inline bool operator<(Wide a,Wide b){return a.hi<b.hi || (a.hi==b.hi && a.lo<b.lo);}
inline bool operator>=(Wide a,Wide b){return !(a<b);}
inline int mth_floor(Wide w){float base=floor(w.hi);return int(base)+int(floor((w.hi-base)+w.lo));}
inline Wide gn_wrap(Wide w){
    if(w.hi > -16777216.f && w.hi < 16777216.f)return w;
    return w-Wide(mth_floor(w*Wide(0x1p-25f)+Wide(.5f)))*Wide(0x1p25f);
}
inline uint f2bits(float x){return as_type<uint>(x);}
inline float bits2f(uint x){return as_type<float>(x);}
