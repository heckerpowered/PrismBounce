// Key hashes and octave amplitudes are properties of the stock graph.
// The world seed is consumed here. No per-world permutations come from the host.
struct Rng {
    ulong a,b;
    Rng(ulong x,ulong y):a(x),b(y){if(!(a|b)){a=0x9e3779b97f4a7c15ul;b=0x6a09e667f3bcc909ul;}}
    ulong next(){
        ulong result=rotate(a+b,17ul)+a;
        b^=a;a=rotate(a,49ul)^b^(b<<21);b=rotate(b,28ul);
        return result;
    }
    Rng fork(){ulong x=next();ulong y=next();return Rng(x,y);}
    uint bounded(uint bound){
        ulong p=ulong(uint(next()))*bound;
        if(uint(p)<bound){uint limit=(0u-bound)%bound;while(uint(p)<limit)p=ulong(uint(next()))*bound;}
        return uint(p>>32);
    }
};
inline ulong mix_seed(ulong n){
    n=(n^(n>>30))*0xbf58476d1ce4e5b9ul;
    n=(n^(n>>27))*0x94d049bb133111ebul;
    return n^(n>>31);
}
inline Wide offset53(ulong raw){
    ulong u=raw>>11;
    return Wide(float(u>>29)*0x1p-16f)+Wide(float((u>>5)&0xfffffful)*0x1p-40f)+Wide(float(u&31ul)*0x1p-45f);
}
struct Recipe{ulong key0,key1,oct0,oct1; int first,count,second,unused;};
kernel void seed_octaves(constant ulong& world [[buffer(0)]],device const Recipe* recipes [[buffer(1)]],device const Wide* smear [[buffer(2)]],device PerlinOctave* out [[buffer(3)]],uint id [[thread_position_in_grid]]){
    Recipe desc=recipes[id];
    ulong s=world^0x6a09e667f3bcc909ul;
    Rng r(mix_seed(s),mix_seed(s+0x9e3779b97f4a7c15ul));
    Rng base=r.fork();
    Rng key(base.a^desc.key0,base.b^desc.key1);
    if(desc.second>=0){
        Rng pos=key.fork();if(desc.second)pos=key.fork();
        key=Rng(pos.a^desc.oct0,pos.b^desc.oct1);
    }
    for(int j=0;j<desc.count;++j){
        device PerlinOctave& o=out[desc.first+j];
        Wide x=offset53(key.next()),y=offset53(key.next()),z=offset53(key.next());
        o.ox=x;o.oy=y;o.oz=z;o.smear=smear[desc.first+j];
        for(int i=0;i<256;++i)o.perm[i]=uchar(i);
        for(int i=0;i<256;++i){
            int k=i+key.bounded(256-i);uchar swap=o.perm[i];o.perm[i]=o.perm[k];o.perm[k]=swap;
        }
    }
}
