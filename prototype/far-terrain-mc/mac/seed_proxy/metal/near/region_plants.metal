// The meadow and plains providers have their own legacy seed (2345). Their
// three octave names use java.lang.String.hashCode rather than the router MD5.
inline Wide flower_offset(thread LegacyStream &rng) {
    ulong bits=ulong(rng.bits(26))<<27;
    bits|=rng.bits(27);
    return offset53(bits<<11);
}
kernel void flower_noise(device PerlinOctave *oct,device StackLayer *layers,constant ulong &world,uint i [[thread_position_in_grid]]) {
    int hashes[4]={440898197,782942205,1261148513,440898198}; // octave_-3, octave_-10, octave_0, octave_-4
    float scales[4]={.125f,.0009765625f,1.f,.0625f};
    // The last octave pair belongs to geodes and uses the level seed.
    LegacyStream base(i<6?2345ul:world);
    ulong seed=base.nextLong();
    if(i&1) seed=base.nextLong();
    LegacyStream rng(seed^ulong(hashes[i/2]));
    device PerlinOctave &o=oct[i];
    o.ox=flower_offset(rng);
    o.oy=flower_offset(rng);
    o.oz=flower_offset(rng);
    o.smear=Wide(0);
    for(int k=0;k<256;k++) o.perm[k]=uchar(k);
    for(int k=0;k<256;k++) {
        int n=k+rng.below(256-k);
        uchar tmp=o.perm[k];o.perm[k]=o.perm[n];o.perm[n]=tmp;
    }
    Wide frequency=(i&1)?Wide(1.0181268882175227f,4.28577204836e-8f):Wide(1);
    layers[i].frequency=frequency*Wide(scales[i/2]);
    layers[i].amplitude=.8333333333333333f;
    layers[i].octave=int(i);
}
struct Flowers {
    device const PerlinOctave *oct;
    device const StackLayer *layers;
    float noise(int layer,int3 p) const {
        Wide scale=Wide(layer==4?.005f:1.f);
        return stack_get(layers+layer,2,oct,Wide(p.x)*scale,Wide(p.y)*scale,Wide(p.z)*scale);
    }
    uchar meadow(int3 p) const {
        uchar species[8]={TallGrass,Allium,Poppy,Bluet,Dandelion,Cornflower,Daisy,ShortGrass};
        int count=int(clamp(2.5f+noise(2,p)*1.5f,1.f,4.f));
        int pick=int(clamp(.5f+noise(0,p)*.5f,0.f,.9999f)*count);
        float slow=noise(2,p+pick*int3(54545,0,34234));
        return species[int(clamp(.5f+slow*.5f,0.f,.9999f)*8.f)];
    }
    uchar forest(int3 p) const {
        uchar species[11]={Dandelion,Poppy,Allium,Bluet,RedTulip,OrangeTulip,WhiteTulip,PinkTulip,Daisy,Cornflower,Lily};
        Wide scale(.020833334f);
        float value=stack_get(layers+4,2,oct,Wide(p.x)*scale,Wide(p.y)*scale,Wide(p.z)*scale);
        return species[int(clamp(.5f+value*.5f,0.f,.9999f)*11.f)];
    }
    uchar plains(int3 p,thread DecorationRandom &rng) const {
        uchar species[4]={Poppy,Bluet,Daisy,Cornflower};
        if(noise(4,p)<-.8f) return uchar(OrangeTulip+rng.below(4));
        return float(rng.bits(24))*0x1p-24f<.33333334f ? species[rng.below(4)] : uchar(Dandelion);
    }
};
