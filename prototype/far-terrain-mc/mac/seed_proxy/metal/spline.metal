// Recursion depth is finite at graph export. Specializing by depth produces
// a bounded shader call graph while sharing repeated spline subtrees.
template<int Depth> float eval_spline(int id,uint bits,thread const float* x){
    if(id<0)return as_type<float>(bits);
    Spline s=splines[id];float t=x[s.axis];
    int i=0;while(i<s.n && t>=as_type<float>(points[s.off+i].loc))++i;
    int left=clamp(i-1,0,s.n-1);Knot a=points[s.off+left];
    float x1=as_type<float>(a.loc),d1=as_type<float>(a.d);
    float y1=eval_spline<Depth-1>(a.child,a.k,x);
    if(i==0 || i==s.n)return d1==0.f?y1:y1+d1*(t-x1);
    Knot b=points[s.off+i];float x2=as_type<float>(b.loc),d2=as_type<float>(b.d);
    float y2=eval_spline<Depth-1>(b.child,b.k,x);
    float dx=x2-x1,dy=y2-y1,f=(t-x1)/dx;
    return mth_lerp(f,y1,y2)+f*(1.f-f)*mth_lerp(f,d1*dx-dy,-d2*dx+dy);
}
template<> inline float eval_spline<0>(int,uint bits,thread const float*){return as_type<float>(bits);}
