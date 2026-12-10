#pragma once

#include "density.cuh"

namespace prism {

enum class Side : unsigned { west, east, north, south, bottom, top };

// One GPU-ready rectangle. x,z are the world-space block origin of a pitch-wide
// cell. Vertical faces cover [low,high); horizontal faces have low == high.
struct Face {
    int x, z;
    short low, high;
    Side side;
};
static_assert(sizeof(Face) == 16);

struct FaceWriter {
    Face* output;
    int x, z, count = 0;

    __device__ void add(Side side, int low, int high) {
        output[count++] = {x,z,static_cast<short>(low),static_cast<short>(high),side};
    }
};

// The one-column halo belongs to adjacent terrain. It suppresses artificial
// walls at batch edges and is never emitted by this batch.
template<bool emit>
__global__ void exposedFaces(Tile t, const uint8_t* masks, int* counts, const int* offsets, Face* faces) {
    int i = blockIdx.x*blockDim.x + threadIdx.x;
    if (i >= t.nx*t.nz) return;
    int x = i%t.nx, z = i/t.nx;
    int col = (z+1)*t.samplesX()+x+1;
    FaceWriter writer{nullptr, t.x+x*t.pitch, t.z+z*t.pitch};
    if constexpr (emit) writer.output = faces+offsets[i];
    const int neighbors[] = {-1,1,-t.samplesX(),t.samplesX()};
    int starts[4];
    bool open[4] = {};
    unsigned below = 0;
    for (int band=0; band<t.bands; ++band) {
        const uint8_t* row = masks + band*t.sampleCount()+col;
        unsigned occupied = *row;
        unsigned above = band+1 < t.bands ? row[t.sampleCount()] : 0;
        int y = t.minY+band*8;
        unsigned tops = occupied & ~((occupied>>1) | ((above&1)<<7));
        unsigned bottoms = occupied & ~((occupied<<1) | (below>>7));
        if constexpr (emit) {
            for (; tops; tops &= tops-1) {
                int plane = y+__ffs(tops);
                writer.add(Side::top,plane,plane);
            }
            for (; bottoms; bottoms &= bottoms-1) {
                int plane = y+__ffs(bottoms)-1;
                writer.add(Side::bottom,plane,plane);
            }
        } else {
            writer.count += __popc(tops)+__popc(bottoms);
        }
        for (int side=0; side<4; ++side) {
            unsigned exposed = occupied & ~row[neighbors[side]];
            unsigned transitions = (exposed ^ ((exposed<<1) | unsigned(open[side]))) & 255;
            if constexpr (emit) {
                for (; transitions; transitions &= transitions-1) {
                    int plane = y+__ffs(transitions)-1;
                    if (open[side]) writer.add(static_cast<Side>(side),starts[side],plane);
                    else starts[side] = plane;
                    open[side] = !open[side];
                }
            } else {
                writer.count += __popc(transitions & exposed);
                open[side] = (exposed & 128) != 0;
            }
        }
        below = occupied;
    }
    if constexpr (emit) {
        for (int side=0; side<4; ++side)
            if (open[side]) writer.add(static_cast<Side>(side),starts[side],t.minY+8*t.bands);
    } else {
        counts[i] = writer.count;
    }
}

} // namespace prism
