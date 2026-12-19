// Perspective projection of a z,x,y column-mask file. Emit exact upper envelope
// ordinates at subpixel x positions and supersampled binary terrain coverage.
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <fstream>
#include <iostream>
#include <limits>
#include <stdexcept>
#include <string_view>
#include <vector>

constexpr int bands = 48, minY = -64;
constexpr double infinity = std::numeric_limits<double>::infinity();
struct Run { int16_t low, high; };
struct Terrain {
    std::vector<int> offsets;
    std::vector<Run> runs;
    Terrain(const char* file, int cells) {
        std::ifstream src(file, std::ios::binary | std::ios::ate);
        if (src.tellg() != int64_t(cells) * cells * bands) throw std::runtime_error("incorrect mask size");
        src.seekg(0);
        offsets.reserve(cells * cells + 1);
        std::vector<uint8_t> row(cells * bands);
        for (int z = 0; z < cells; ++z) {
            src.read(reinterpret_cast<char*>(row.data()), row.size());
            for (int x = 0; x < cells; ++x) {
                offsets.push_back(static_cast<int>(runs.size()));
                int low = 0;
                bool solid = false;
                for (int b = 0; b < bands; ++b) {
                    unsigned bits = row[x * bands + b];
                    unsigned edges = (bits ^ ((bits << 1) | unsigned(solid))) & 255;
                    while (edges) {
                        int y = minY + b * 8 + __builtin_ctz(edges);
                        if (solid) runs.push_back({int16_t(low), int16_t(y)});
                        else low = y;
                        solid = !solid;
                        edges &= edges - 1;
                    }
                }
                if (solid) runs.push_back({int16_t(low), minY + bands*8});
            }
        }
        offsets.push_back(static_cast<int>(runs.size()));
    }
};

struct Axis {
    double origin, direction;
    int index, step;
    double near, far, next, delta;
    Axis(double origin, double direction, int span) : origin(origin), direction(direction) {
        if (std::abs(direction) < 1e-14) {
            step = 0;
            near = origin >= 0 && origin < span ? -infinity : infinity;
            far = infinity;
        } else {
            step = direction > 0 ? 1 : -1;
            near = -origin / direction;
            far = (span - origin) / direction;
            if (near > far) std::swap(near, far);
        }
    }
    void start(double t, int pitch, int cells) {
        index = std::clamp(int(std::floor((origin + t * direction) / pitch)), 0, cells - 1);
        next = step ? ((index + (step > 0)) * pitch - origin) / direction : infinity;
        delta = step ? pitch / std::abs(direction) : infinity;
    }
    void advance() { index += step; next += delta; }
};

// Each run projects to [first, after) vertical subsamples at this screen X.
// Record the closest intersection among covered samples in each native pixel.
static void recordDepth(double* column, int first, int after, int sub, int bottom,
                        double focal, double eye, double enter, double end, Run run) {
    for (int j=first; j<after;) {
        int row = j/sub, nextRow = std::min(after, (row+1)*sub);
        for (int k=j; k<nextRow && enter < column[row]; ++k) {
            double slope = (bottom+(k+.5)/sub)/focal;
            double t = enter;
            if (slope != 0) {
                double a=(run.low-eye)/slope, b=(run.high-eye)/slope;
                t = std::max(t,std::min(a,b));
                if (t >= std::min(end,std::max(a,b))) continue;
            } else if (eye < run.low || eye >= run.high) continue;
            column[row] = std::min(column[row],t);
        }
        j=nextRow;
    }
}

static void render(char** argv, std::string_view mode) {
    bool skyOnly = mode == "skyline", withDepth = mode == "depth";
    int span = std::stoi(argv[2]), pitch = std::stoi(argv[3]), sub = std::stoi(argv[7]);
    double depth = std::stod(argv[4]), angle = std::stod(argv[5]) * std::acos(-1.) / 180, eye = std::stod(argv[6]);
    if (pitch < 1 || span < pitch || span % pitch || depth <= 0 || sub < 1) throw std::invalid_argument("invalid projection");
    int cells = span / pitch;
    Terrain terrain(argv[1], cells);
    double fx = std::sin(angle), fz = std::cos(angle);
    if (std::abs(fx) < 1e-14) fx = 0;
    if (std::abs(fz) < 1e-14) fz = 0;
    double centerDepth = depth + span * .5 * (std::abs(fx) + std::abs(fz));
    double cx = span * .5 - centerDepth * fx, cz = span * .5 - centerDepth * fz;
    double focal = 1080 / std::tan(35 * std::acos(-1.) / 180);
    double xmin = infinity, xmax = -infinity, ymin = infinity, ymax = -infinity;
    for (int x : {0,span}) for (int z : {0,span}) {
        double d = fx * (x - cx) + fz * (z - cz);
        double u = focal * (fz * (x - cx) - fx * (z - cz)) / d;
        xmin = std::min(xmin,u); xmax = std::max(xmax,u);
        ymin = std::min(ymin, focal * (minY - eye) / d);
        ymax = std::max(ymax, focal * (minY + bands * 8 - eye) / d);
    }
    int left = int(std::floor(xmin)) - 1, bottom = int(std::floor(ymin)) - 1;
    int width = (int(std::ceil(xmax)) + 1 - left) * sub;
    int height = (int(std::ceil(ymax)) + 1 - bottom) * sub;
    // Columns contiguous; sample centers are left+(i+0.5)/sub, bottom+(j+0.5)/sub.
    std::vector<uint8_t> coverage(skyOnly ? 0 : size_t(width) * height);
    std::vector<double> skyline(width, std::numeric_limits<double>::quiet_NaN());
    std::vector<int> diff(height + 1);
    std::vector<double> nearestDepth(withDepth ? size_t(width/sub)*(height/sub) : 0, infinity);
    for (int col = 0; col < width; ++col) {
        double u = (left + (col + .5) / sub) / focal;
        Axis x(cx, fx + fz * u, span), z(cz, fz - fx * u, span);
        double t = std::max(x.near, z.near), stop = std::min(x.far, z.far);
        if (t >= stop) continue;
        x.start(t, pitch, cells); z.start(t, pitch, cells);
        if (!skyOnly) std::fill(diff.begin(), diff.end(), 0);
        double top = -infinity;
        while (x.index >= 0 && x.index < cells && z.index >= 0 && z.index < cells && t < stop) {
            double end = std::min({x.next,z.next,stop});
            if (end > t) {
                int cell = z.index * cells + x.index;
                double nearScale = focal / t, farScale = focal / end;
                int afterRun = terrain.offsets[cell + 1];
                int firstRun = terrain.offsets[cell];
                if (skyOnly) firstRun = std::max(firstRun, afterRun - 1);
                for (int r = firstRun; r < afterRun; ++r) {
                    Run run = terrain.runs[r];
                    double lo = (run.low - eye) * (run.low < eye ? nearScale : farScale);
                    double hi = (run.high - eye) * (run.high > eye ? nearScale : farScale);
                    top = std::max(top, hi);
                    if (skyOnly) continue;
                    int first = std::clamp(int(std::ceil((lo - bottom) * sub - .5)), 0, height);
                    int after = std::clamp(int(std::ceil((hi - bottom) * sub - .5)), 0, height);
                    ++diff[first]; --diff[after];
                    if (withDepth) recordDepth(nearestDepth.data() + size_t(col/sub)*(height/sub), first, after,
                                               sub, bottom, focal, eye, t, end, run);
                }
            }
            if (x.next <= end) x.advance();
            if (z.next <= end) z.advance();
            t = end;
        }
        if (std::isfinite(top)) skyline[col] = top;
        if (skyOnly) continue;
        int count = 0;
        for (int j = 0; j < height; ++j) {
            count += diff[j];
            coverage[size_t(col) * height + j] = count > 0;
        }
    }
    std::ofstream out;
    out.exceptions(std::ios::badbit | std::ios::failbit);
    out.open(argv[8], std::ios::binary);
    int32_t header[] = {left,bottom,width,skyOnly ? 0 : height};
    out.write(reinterpret_cast<const char*>(header), sizeof(header));
    out.write(reinterpret_cast<const char*>(skyline.data()), width * sizeof(double));
    if (!skyOnly) out.write(reinterpret_cast<const char*>(coverage.data()), coverage.size());
    if (withDepth) out.write(reinterpret_cast<const char*>(nearestDepth.data()), nearestDepth.size()*sizeof(double));
    out.close();
}

int main(int argc, char** argv) {
    try {
        std::string_view mode = argc == 10 ? argv[9] : "";
        if (argc != 9 && !(argc == 10 && (mode == "skyline" || mode == "depth")))
            throw std::invalid_argument("project mask span pitch nearestDepth yaw eyeY subpixelRate out [skyline|depth]");
        render(argv, mode);
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}
