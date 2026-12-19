// Stock 26.3 final_density, after its five interpolated channels. Each work item
// writes eight vertically consecutive block classifications for one proxy column.
#pragma OPENCL FP_CONTRACT OFF

float channel_at(__global const float *knots, int base, int width,
                 int dx, int dz, int channel) {
    __global const float *p = knots + base + channel;
    if (dx == 0 && dz == 0) return p[0];
    float left = p[0] + (dz * .25f) * (p[width * 5] - p[0]);
    float right = p[5] + (dz * .25f) * (p[(width + 1) * 5] - p[5]);
    return left + (dx * .25f) * (right - left);
}

uchar sample_band(__global const float *knots, int width, int cells, int pitch, int col, int band) {
    int x = col % cells, z = col / cells;
    int dx = 0, dz = 0;
    if (pitch < 8) {
        x = x * pitch + pitch / 2;
        z = z * pitch + pitch / 2;
        dx = x % 4;
        dz = z % 4;
        x /= 4;
        z /= 4;
    }
    int plane = width * width * 5;
    int base = band * plane + (z * width + x) * 5;
    float value[5], step[5];
    for (int k = 0; k < 5; ++k) {
        value[k] = channel_at(knots, base, width, dx, dz, k);
        float upper = channel_at(knots, base + plane, width, dx, dz, k);
        step[k] = (upper - value[k]) * .125f;
    }
    float last = value[0];
    for (int j = 1; j < 8; ++j) last += step[0];
    // squeeze(c) has the sign of c at ordinary terrain magnitudes. Evaluating
    // its actual expression below also handles IEEE rounding close to zero.
    float high = fmax(value[0], last);
    uchar bits = 0;
    if (high > 0) {
        for (int j = 0; j < 8; ++j) {
            float c = clamp(value[0], -1.f, 1.f);
            float body = c / 2.f - (c * c * c) / 24.f;
            float cave = value[1] >= -1000000.f && value[1] < 0.f
                ? 64.f : value[2] + 1.5f * fmax(fabs(value[3]), fabs(value[4]));
            if (fmin(body, cave) > 0) bits |= (uchar)(1u << j);
            for (int k = 0; k < 5; ++k) value[k] += step[k];
        }
    }
    return bits;
}

__kernel void make_proxy(__global const float *knots, int width, int cells,
                         int pitch, int bands, __global uchar *mask) {
    int col = get_global_id(0), band = get_global_id(1);
    mask[col * bands + band] = sample_band(knots, width, cells, pitch, col, band);
}
