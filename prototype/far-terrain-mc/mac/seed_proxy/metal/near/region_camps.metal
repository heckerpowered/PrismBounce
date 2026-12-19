struct LegacyStream {
    ulong state;
    explicit LegacyStream(ulong seed):state(seed^25214903917ul) {}
    uint bits(int n) {
        state=(state*25214903917ul+11ul)&0xfffffffffffful;
        return uint(state>>(48-n));
    }
    int below(uint n) {
        uint x=bits(31);
        if((n&(n-1))==0) return int((ulong(n)*x)>>31);
        while(x-x%n+n-1>=0x80000000u) x=bits(31);
        return int(x%n);
    }
    float unit() { return float(bits(24))*0x1p-24f; }
    ulong nextLong() {
        ulong a=bits(32);
        return (a<<32)+ulong(long(as_type<int>(bits(32))));
    }
    float drift() {
        float a=unit(),b=unit();
        return (a-b)*unit();
    }
};
