#pragma once

#include "mccuda_router.cuh"

namespace prism {

struct Bounds { float lo, hi; };

__device__ inline Bounds point(float x) { return {x, x}; }
__device__ inline Bounds unknown_bounds() { return {-CUDART_INF_F, CUDART_INF_F}; }
__device__ inline Bounds bounds_min(Bounds a, Bounds b) { return {fminf(a.lo,b.lo), fminf(a.hi,b.hi)}; }
__device__ inline Bounds bounds_max(Bounds a, Bounds b) { return {fmaxf(a.lo,b.lo), fmaxf(a.hi,b.hi)}; }
__device__ inline Bounds bounds_add(Bounds a, Bounds b) { return {a.lo + b.lo, a.hi + b.hi}; }
__device__ inline Bounds bounds_mul(Bounds a, Bounds b) {
    if (!isfinite(a.lo) || !isfinite(a.hi) || !isfinite(b.lo) || !isfinite(b.hi)) return unknown_bounds();
    float p = a.lo*b.lo, q = a.lo*b.hi, r = a.hi*b.lo, s = a.hi*b.hi;
    return {fminf(fminf(p,q),fminf(r,s)), fmaxf(fmaxf(p,q),fmaxf(r,s))};
}
__device__ inline Bounds bounds_abs(Bounds a) {
    float low = a.lo <= 0 && a.hi >= 0 ? 0 : fminf(fabsf(a.lo), fabsf(a.hi));
    return {low, fmaxf(fabsf(a.lo), fabsf(a.hi))};
}
__device__ inline Bounds bounds_squeeze(Bounds a) {
    float l = mcc::mth_clamp(a.lo, -1.f, 1.f), h = mcc::mth_clamp(a.hi, -1.f, 1.f);
    // Bound both operands in the upstream rounded expression, including rounding near zero.
    return {l/2.f - mcc::mth_cube(h)/24.f, h/2.f - mcc::mth_cube(l)/24.f};
}
__device__ inline Bounds bounds_choice(Bounds x, float low, float high, Bounds yes, Bounds no) {
    if (x.lo >= low && x.hi < high) return yes;
    if (x.hi < low || x.lo >= high) return no;
    return {fminf(yes.lo,no.lo), fmaxf(yes.hi,no.hi)};
}
#include "density_bounds.cuh"

struct Column { float v[mcc::gen::kNumColumns]; };
struct Channels { float v[mcc::gen::kNumChannels]; };

// All horizontal coordinates are block coordinates. Sample and knot grids include the halo.
struct Tile {
    int x, z, nx, nz, pitch, firstSampleX, firstSampleZ;
    int firstKnotX, firstKnotZ, knotPitch, knotsX, knotsZ;
    int minY, bands;

    __host__ __device__ int samplesX() const { return nx+2; }
    __host__ __device__ int sampleCount() const { return samplesX()*(nz+2); }
    __host__ __device__ int knotCount() const { return knotsX*knotsZ; }
};

__global__ void evaluateColumns(mcc::RouterTables tables, Tile t, Column* columns) {
    int i = blockIdx.x*blockDim.x + threadIdx.x;
    if (i >= t.knotCount()) return;
    mcc::gen::eval_columns(tables, t.firstKnotX+(i%t.knotsX)*t.knotPitch,
                          t.firstKnotZ+(i/t.knotsX)*t.knotPitch, columns[i].v);
}

__global__ void evaluateCorners(mcc::RouterTables tables, Tile t, const Column* columns, Channels* corners) {
    int i = blockIdx.x*blockDim.x + threadIdx.x;
    if (i >= t.knotCount()*(t.bands+1)) return;
    int col = i%t.knotCount(), y = t.minY + 8*(i/t.knotCount());
    mcc::gen::eval_corners(tables, t.firstKnotX+(col%t.knotsX)*t.knotPitch, y,
                          t.firstKnotZ+(col/t.knotsX)*t.knotPitch, columns[col].v, corners[i].v);
}

__device__ inline Channels sampleRow(const Channels* row, int stride, int dx, int dz) {
    if (dx == 0 && dz == 0) return *row;
    Channels out;
    for (int k=0; k<mcc::gen::kNumChannels; ++k) {
        float l = mcc::mth_lerp(dz*.25f, row[0].v[k], row[stride].v[k]);
        float r = mcc::mth_lerp(dz*.25f, row[1].v[k], row[stride+1].v[k]);
        out.v[k] = mcc::mth_lerp(dx*.25f, l, r);
    }
    return out;
}

__global__ void classifyColumns(mcc::RouterTables tables, Tile t, const Channels* corners,
                                uint8_t* masks, unsigned* mixedBands) {
    int col = blockIdx.x*blockDim.x + threadIdx.x;
    if (col >= t.sampleCount()) return;
    int x = t.firstSampleX + (col%t.samplesX())*t.pitch;
    int z = t.firstSampleZ + (col/t.samplesX())*t.pitch;
    int sx = x-t.firstKnotX, sz = z-t.firstKnotZ;
    int dx = sx%t.knotPitch, dz = sz%t.knotPitch;
    const Channels* row = corners + (sz/t.knotPitch)*t.knotsX + sx/t.knotPitch;
    Channels lower = sampleRow(row, t.knotsX, dx, dz);
    unsigned mixed = 0;
    for (int band=0; band<t.bands; ++band) {
        row += t.knotCount();
        Channels upper = sampleRow(row, t.knotsX, dx, dz);
        Channels value = lower, step;
        Bounds bounds[mcc::gen::kNumChannels];
        for (int k=0; k<mcc::gen::kNumChannels; ++k) {
            step.v[k] = (upper.v[k]-lower.v[k])*.125f;
            // The volume path adds the rounded step seven times. Intermediate
            // samples are monotone; the eighth sample need not equal lerp(7/8).
            float last = value.v[k];
            for (int j=1; j<8; ++j) last += step.v[k];
            bounds[k] = {fminf(last,value.v[k]), fmaxf(last,value.v[k])};
        }
        Bounds d = density_bounds(bounds);
        unsigned mask = 0;
        if (d.lo > 0) {
            mask = 255;
        } else if (!(d.hi <= 0)) {
            ++mixed;
            int y = t.minY+8*band;
            for (int j=0; j<8; ++j) {
                if (mcc::gen::eval_block(tables,x,y+j,z,value.v) > 0) mask |= 1u<<j;
                for (int k=0; k<mcc::gen::kNumChannels; ++k) value.v[k] += step.v[k];
            }
        }
        masks[band*t.sampleCount()+col] = static_cast<uint8_t>(mask);
        lower = upper;
    }
    if (mixed) atomicAdd(mixedBands, mixed);
}

} // namespace prism
