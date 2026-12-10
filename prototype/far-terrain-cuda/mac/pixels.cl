// Appended to proxy.cl by mac_proxy. A work group owns one output pixel.
// The ray parameter is forward depth relative to the nearest plane of the tile.
typedef struct { uchar4 rgba; float depth; } Pixel;

float2 slab(float o, float d, float extent) {
    if (d == 0.f) return (o >= 0 && o < extent) ? (float2)(-INFINITY, INFINITY) : (float2)(INFINITY, -INFINITY);
    float a = -o / d, b = (extent-o) / d;
    return (float2)(fmin(a,b), fmax(a,b));
}

float next_plane(float o, float d, int cell, int size) {
    return d == 0.f ? INFINITY : ((cell + (d > 0.f)) * size - o) / d;
}

// Coordinates use the tile origin in X/Z and the world floor (-64) in Y.
float first_hit(__global const float* knots, int width, int cells, int pitch, int bands,
                float3 o, float3 d, float3* normal) {
    int span = cells * pitch;
    float2 sx = slab(o.x,d.x,span), sy = slab(o.y,d.y,bands*8), sz = slab(o.z,d.z,span);
    float t = fmax(0.f,fmax(sx.x,fmax(sy.x,sz.x)));
    float stop = fmin(sx.y,fmin(sy.y,sz.y));
    if (t >= stop) return INFINITY;
    int axis = sx.x >= sy.x && sx.x >= sz.x ? 0 : sy.x >= sz.x ? 1 : 2;
    int3 size = (int3)(pitch,8,pitch), limit = (int3)(cells,bands,cells);
    int3 cell = clamp(convert_int3_rtn((o + t*d)/convert_float3(size)), (int3)(0), limit-1);
    int3 step = convert_int3(sign(d));
    while (all(cell >= 0) && all(cell < limit) && t < stop) {
        float3 next = (float3)(next_plane(o.x,d.x,cell.x,pitch),next_plane(o.y,d.y,cell.y,8),
                               next_plane(o.z,d.z,cell.z,pitch));
        float edge = fmin(next.x,fmin(next.y,next.z)), end = fmin(edge,stop);
        if (end > t) {
            uchar mask = sample_band(knots,width,cells,pitch,cell.z*cells+cell.x,cell.y);
            float hit = INFINITY;
            int hit_axis = axis;
            if (mask == 255) hit = t;
            else if (mask && d.y == 0.f) {
                if (mask & (1u << (convert_int_rtn(o.y) & 7))) hit = t;
            } else if (mask) {
                // Visit only intersected unit heights, in ray order, in this 8-high band.
                for (int i=0; i<8; ++i) {
                    int bit = d.y > 0.f ? i : 7-i;
                    if (!(mask & (1u<<bit))) continue;
                    float base = (cell.y*8 + bit - o.y) / d.y;
                    float roof = (cell.y*8 + bit + 1 - o.y) / d.y;
                    float enter = fmin(base,roof);
                    if (fmax(t,enter) < fmin(end,fmax(base,roof))) {
                        hit = fmax(t,enter);
                        if (enter > t) hit_axis = 1;
                        break;
                    }
                }
            }
            if (isfinite(hit)) {
                *normal = (float3)(0.f);
                (*normal)[hit_axis] = -sign(d[hit_axis]);
                return hit;
            }
        }
        if (edge >= stop) break;
        axis = next.x == edge ? 0 : next.y == edge ? 1 : 2;
        if (next.x == edge) cell.x += step.x;
        if (next.y == edge) cell.y += step.y;
        if (next.z == edge) cell.z += step.z;
        t = fmax(t,edge);
    }
    return INFINITY;
}

__attribute__((reqd_work_group_size(64,1,1)))
__kernel void render_pixels(__global const float* knots, int width, int cells, int pitch, int bands,
                            float4 near_center, float2 forward, int4 roi, float focal, int sub,
                            __global Pixel* output) {
    int pixel = get_group_id(0), lane = get_local_id(0);
    int2 corner = roi.xy + (int2)(pixel % roi.z, pixel / roi.z);
    float3 f = (float3)(forward.x,0,forward.y), right = (float3)(forward.y,0,-forward.x);
    float4 sum = 0.f;
    float nearest = INFINITY;
    for (int i=lane; i<sub*sub; i+=64) {
        float2 uv = (convert_float2(corner) + (convert_float2((int2)(i%sub,i/sub))+.5f)/sub)/focal;
        float3 offset = uv.x*right + (float3)(0,uv.y,0);
        float3 origin = near_center.xyz + near_center.w*offset, dir = f + offset, normal;
        float hit = first_hit(knots,width,cells,pitch,bands,origin,dir,&normal);
        if (isfinite(hit)) {
            // Linear diagnostic relief shading; alpha is fractional coverage.
            float height = origin.y + hit*dir.y - 64.f;
            float3 tint = mix((float3)(.20f,.31f,.26f),(float3)(.59f,.61f,.44f),clamp((height-48.f)/139.f,0.f,1.f));
            float light = .52f + .44f*fmax(0.f,dot(normal,(float3)(-.60f,.72f,.35f)));
            sum += (float4)(tint*light,1.f);
            nearest = fmin(nearest,hit);
        }
    }
    __local float4 colors[64];
    __local float depths[64];
    colors[lane] = sum; depths[lane] = nearest;
    for (int stride=32; stride>0; stride/=2) {
        barrier(CLK_LOCAL_MEM_FENCE);
        if (lane < stride) {
            colors[lane] += colors[lane+stride];
            depths[lane] = fmin(depths[lane],depths[lane+stride]);
        }
    }
    if (!lane) {
        Pixel out = {convert_uchar4_sat_rte(colors[0]*(255.f/(sub*sub))),near_center.w+depths[0]};
        output[pixel] = out;
    }
}
