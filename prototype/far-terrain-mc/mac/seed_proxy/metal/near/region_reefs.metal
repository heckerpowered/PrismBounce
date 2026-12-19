// Warm ocean vegetation uses the unmodified OCEAN_FLOOR_WG height,
// then follows the selected shape in placement order. Top decorations
// consume their random draws before the four wall attempts. A later
// branch can reuse a top coral but cannot replace a pickle or wall fan.
struct CoralReef {
    thread PortalWriter &writer;
    thread DecorationRandom &rng;
    uchar species;

    static int3 horizontal(uint i) {
        return side_offset[i==0?2:i==1?5:i==2?3:4];
    }
    void place(int j,int y,uchar state,uint variant) {
        writer.set(j,y,state);
        writer.region.setVariant(j,y,state,variant);
    }
    bool branch(int3 p) {
        int j=writer.region.index(p.xz);
        uchar current=writer.region.block(j,p.y);
        if((current!=Water && current!=CoralTop) || writer.region.block(j,p.y+1)!=Water) return false;
        place(j,p.y,CoralBlock,species);
        uint top=rng.below(80);
        if(top<20) place(j,p.y+1,CoralTop,rng.below(10));
        else if(top<23) place(j,p.y+1,SeaPickle,rng.below(4));
        for(uint d=0;d<4;d++) {
            if(uniform01(rng)>=.2f) continue;
            int neighbor=writer.region.index(p.xz+horizontal(d).xz);
            if(writer.region.block(neighbor,p.y)==Water) place(neighbor,p.y,CoralWall,rng.below(5)*4+d);
        }
        return true;
    }
    void shuffle(thread uint *directions,uint count) {
        for(uint n=count;n>1;n--) {
            uint i=rng.below(n),v=directions[i];
            directions[i]=directions[n-1];
            directions[n-1]=v;
        }
    }
    void tree(int3 root) {
        int height=1+int(rng.below(3));
        for(int i=0;i<height;i++,root.y++) if(!branch(root)) return;
        int arms=2+int(rng.below(3));
        uint directions[4]={0,1,2,3};
        shuffle(directions,4);
        for(int a=0;a<arms;a++) {
            int3 step=horizontal(directions[a]);
            int3 p=root+step;
            int length=2+int(rng.below(5)),vertical=0;
            for(int k=0;k<length;k++) {
                if(!branch(p)) break;
                vertical++;
                p.y++;
                if(!k || (vertical>=2 && uniform01(rng)<.25f)) {
                    p+=step;
                    vertical=0;
                }
            }
        }
    }
    void claw(int3 root) {
        if(!branch(root)) return;
        uint forward=rng.below(4);
        int arms=2+int(rng.below(2));
        uint directions[3]={forward,(forward+1)&3,(forward+3)&3};
        shuffle(directions,3);
        for(int a=0;a<arms;a++) {
            int side=1+int(rng.below(2));
            int3 step=horizontal(directions[a]);
            int3 p=root+step;
            bool middle=directions[a]==forward;
            if(!middle) {
                p.y++;
                if(rng.below(2)) step=int3(0,1,0);
            }
            int length=(middle?2:3)+int(rng.below(3));
            for(int k=0;k<side;k++) {
                if(!branch(p)) break;
                p+=step;
            }
            p-=step;
            p.y++;
            for(int k=0;k<length;k++) {
                p+=horizontal(forward);
                if(!branch(p)) break;
                if(uniform01(rng)<.25f) p.y++;
            }
        }
    }
    void shell(int3 p) {
        p.y+=int(rng.below(3))-3;
        int h=3+int(rng.below(3));
        int w=3+int(rng.below(3));
        int l=3+int(rng.below(3));
        // CuboidPlacement includes both endpoints. Exactly one axis
        // touches a boundary on a face with neither edges nor interior.
        for(int x=0;x<=w;x++) for(int y=0;y<=h;y++) for(int z=0;z<=l;z++) {
            int sides=int(!x || x==w)+int(!y || y==h)+int(!z || z==l);
            if(sides==1 && uniform01(rng)<.9f) branch(p+int3(x,y,z));
        }
    }
};

__attribute__((noinline)) void warm_reefs(thread PortalWriter &writer,device const BiomeRule *rules,int2 origin,float noise,thread DecorationRandom &rng) {
    int count=placement_count(noise,20);
    for(int k=0;k<count;k++) {
        int x=int(rng.below(16));
        int z=int(rng.below(16));
        int2 p=origin+int2(x,z);
        int j=writer.region.index(p);
        if(j<0) continue;
        int y=writer.region.read(j).terrainFloor+1;
        if(y<=-64 || !eligible(rules,writer.region.biome(p,y),99)) continue;
        uint selector=rng.below(15);
        CoralReef reef{writer,rng,uchar(selector/3)};
        int3 root=int3(p.x,y,p.y);
        if(selector%3==0) reef.tree(root);
        else if(selector%3==1) reef.claw(root);
        else reef.shell(root);
    }
}
