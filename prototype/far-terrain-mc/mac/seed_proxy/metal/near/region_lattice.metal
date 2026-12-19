// Each noise layer shares an axis position across every other X, Y or Z.
// Only the Y component needs the smearing correction. The fade weight
// always uses the original fraction, including for negative heights.
struct LatticeAxis {
    int cell;
    float fraction,weight;
};
static_assert(sizeof(LatticeAxis)==AxisBytes,"density lattice component");

struct LatticePlan {
    int layer,smear;
    Wide horizontal,vertical,horizontalDivisor,verticalDivisor;
};
static_assert(sizeof(LatticePlan)==AxisPlanBytes,"density lattice parameters");

struct LatticeSample {
    device const LatticeAxis *axes;
    int3 site;
    int stride;

    float sum(thread const RouterTables &t,StackRef2 ref,int first) const {
        float acc=0.f;
        for(int i=0;i<ref.count;i++) {
            device const StackLayer &layer=t.layers[ref.first+i];
            device const LatticeAxis *row=axes+(first+i)*stride;
            LatticeAxis x=row[site.x],y=row[site.y],z=row[site.z];
            VolumeCorners c=volume_corners(t.octaves[layer.octave],x.cell,y.cell,z.cell,x.fraction,z.fraction);
            float v=volume_lerp(c,x.weight,y.weight,z.weight,y.fraction);
            acc=acc+layer.amplitude*v;
        }
        return acc;
    }
};

inline LatticeAxis lattice_axis(device const PerlinOctave &o,LatticePlan request,Wide offset,Wide frequency,int block,bool y) {
    Wide scale=y?request.vertical:request.horizontal;
    Wide divisor=y?request.verticalDivisor:request.horizontalDivisor;
    if(divisor.hi!=0.f) scale=scale/divisor;
    Wide position=Wide(block)*(scale*frequency);
    Wide value=gn_wrap(position)+offset;
    int cell=mth_floor(value);
    Wide fraction=value-Wide(cell);
    float fade=mth_smoothstep(float(fraction));
    if(y && request.smear) fraction=fraction-smeared_fudge_y(position,fraction,o.smear);
    return LatticeAxis{cell,float(fraction),fade};
}

// X and Z are four blocks apart. Include the final page, including
// its three unused positions. Y always has 49 knots from -64 to 320.
kernel void region_axes(device const PerlinOctave *oct,device const StackLayer *layers,constant int4 &domain,device LatticeAxis *axes,device const LatticePlan *plan,uint2 id [[thread_position_in_grid]]) {
    int width=4*(domain.z+1),depth=4*(domain.w+1),axis=int(id.x);
    LatticePlan request=plan[id.y];
    device const StackLayer &entry=layers[request.layer];
    device const PerlinOctave &o=oct[entry.octave];
    bool y=axis>=width+depth;
    int block=axis<width?domain.x*16+4*axis:(y?(axis-width-depth)*8-64:domain.y*16+4*(axis-width));
    Wide offset=axis<width?o.ox:(y?o.oy:o.oz);
    axes[id.y*(width+depth+49)+id.x]=lattice_axis(o,request,offset,entry.frequency,block,y);
}
