#define CL_SILENCE_DEPRECATION
#include <OpenCL/opencl.h>
#include <dispatch/dispatch.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <memory>
#include <optional>
#include <string_view>
#include <stdexcept>
#include <vector>
#include "mccuda/seed_tables.h"
#include "mccuda_router.cuh"

using namespace mcc;

static void check(cl_int code, const char* operation) {
    if (code != CL_SUCCESS) throw std::runtime_error(std::string(operation) + " (OpenCL " + std::to_string(code) + ")");
}

template<auto release, class T>
static auto own(T handle, cl_int status, const char* operation) {
    check(status, operation);
    return std::unique_ptr<std::remove_pointer_t<T>, decltype(release)>(handle, release);
}

static RouterTables bind(const SeedTables& seed) {
    RouterTables t{};
    t.octaves = seed.octaves.data();
    t.layers = seed.layers.data();
    auto ref = [](const StackRef& s) { return StackRef2{s.first_layer, s.count}; };
    for (int i = 0; i < gen::kNumNoises; ++i) t.stacks[i] = ref(seed.noise.at(gen::kNoiseKeys[i]));
    for (int i = 0; i < gen::kNumBlended; ++i) {
        const auto& b = seed.blended.at(gen::kBlendedNodeIds[i]);
        t.blended[i] = {ref(b.min_limit), ref(b.max_limit), ref(b.main)};
    }
    return t;
}

struct ScreenTile {
    // Screen coordinates relative to the optical center, increasing upward.
    std::array<cl_int,4> roi;
    std::array<cl_float,4> nearCenter;
    std::array<cl_float,2> heading;
    cl_float focal;
    int sub;
};

static ScreenTile screenTile(int span, double nearest, double degrees, int sub) {
    if (!std::isfinite(nearest) || nearest <= 0 || nearest > 30000000 || !std::isfinite(degrees) || sub < 1 || sub > 64)
        throw std::invalid_argument("expected depth in (0,30000000] and 1..64 samples per pixel axis");
    const double rad = std::acos(-1.)/180;
    const double angle = std::remainder(degrees, 360.) * rad;
    double fx=std::sin(angle), fz=std::cos(angle);
    if (std::abs(fx)<1e-14) fx=0;
    if (std::abs(fz)<1e-14) fz=0;
    const double f=1080/std::tan(35*rad), eyeY=96;
    double halfDepth=.5*span*(std::abs(fx)+std::abs(fz));
    double xmin=1920, xmax=-1920, ymin=1080, ymax=-1080;
    for (int x : {0,span}) for (int z : {0,span}) {
        double dx=x-span*.5, dz=z-span*.5;
        double depth=nearest+std::max(0.,halfDepth+dx*fx+dz*fz);
        double u=f*(dx*fz-dz*fx)/depth;
        xmin=std::min(xmin,u); xmax=std::max(xmax,u);
        ymin=std::min(ymin,f*(-64-eyeY)/depth); ymax=std::max(ymax,f*(320-eyeY)/depth);
    }
    int left=static_cast<int>(std::floor(std::max(-1920.,xmin)));
    int bottom=static_cast<int>(std::floor(std::max(-1080.,ymin)));
    int right=static_cast<int>(std::ceil(std::min(1920.,xmax)));
    int top=static_cast<int>(std::ceil(std::min(1080.,ymax)));
    return {{left,bottom,right-left,top-bottom},
            {float(span*.5-halfDepth*fx),float(eyeY+64),float(span*.5-halfDepth*fz),float(nearest)},
            {float(fx),float(fz)},float(f),sub};
}

static std::string kernelSource(const std::filesystem::path& path) {
    std::ifstream input(path);
    if (!input) throw std::runtime_error("cannot read kernel " + path.string());
    return {std::istreambuf_iterator<char>(input), {}};
}

static void generate(int argc, char** argv) {
    static_assert(gen::kNumChannels == 5 && gen::kChannelNodeIds[0] == 194 &&
        gen::kChannelNodeIds[1] == 199 && gen::kChannelNodeIds[2] == 207 &&
        gen::kChannelNodeIds[3] == 210 && gen::kChannelNodeIds[4] == 214);
    auto ir = load_ir(argv[1]);
    auto seed = build_seed_tables(ir, std::stoll(argv[3]));
    const auto tables = bind(seed);
    const int x0 = std::stoi(argv[4]), z0 = std::stoi(argv[5]), span = std::stoi(argv[6]), pitch = std::stoi(argv[7]);
    if (ir.minecraft != "26.3" || ir.min_y != -64 || ir.height != 384 || span <= 0 || span > 1024 ||
        pitch < 1 || pitch > span || (pitch & (pitch - 1)) || span % pitch || span % 4 ||
        x0 % 4 || z0 % 4 || x0 % pitch || z0 % pitch) throw std::invalid_argument("stock graph and aligned tile up to 1024 blocks required");
    std::optional<ScreenTile> view;
    if (argc == 13) view = screenTile(span, std::stod(argv[10]), std::stod(argv[11]), std::stoi(argv[12]));
    const int cells = span / pitch, bands = ir.height / 8;
    const int width = pitch >= 8 ? cells : span / 4 + 1;
    const int stride = pitch >= 8 ? pitch : 4, offset = pitch >= 8 ? pitch / 2 : 0;
    const int plane = width * width, minY = ir.min_y;
    std::vector<float> knots((size_t) plane * (bands + 1) * gen::kNumChannels);
    auto* data = knots.data();
    const auto* tablePtr = &tables;
    dispatch_apply(width, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t row) {
        int z = z0 + static_cast<int>(row) * stride + offset;
        for (int i = 0; i < width; ++i) {
            int x = x0 + i * stride + offset;
            float column[gen::kNumColumns];
            gen::eval_columns(*tablePtr, x, z, column);
            for (int level = 0; level <= bands; ++level)
                gen::eval_corners(*tablePtr, x, minY + level * 8, z, column,
                    data + (level * plane + row * width + i) * gen::kNumChannels);
        }
    });

    cl_platform_id platform;
    cl_device_id device;
    check(clGetPlatformIDs(1, &platform, nullptr), "platform");
    check(clGetDeviceIDs(platform, CL_DEVICE_TYPE_GPU, 1, &device, nullptr), "GPU");
    char deviceName[256]{};
    check(clGetDeviceInfo(device, CL_DEVICE_NAME, sizeof(deviceName), deviceName, nullptr), "GPU name");
    cl_int status;
    auto rawContext = clCreateContext(nullptr, 1, &device, nullptr, nullptr, &status);
    auto context = own<clReleaseContext>(rawContext, status, "context");
    auto rawQueue = clCreateCommandQueue(context.get(), device, 0, &status);
    auto queue = own<clReleaseCommandQueue>(rawQueue, status, "queue");
    std::filesystem::path sourcePath(argv[2]);
    std::string code = kernelSource(sourcePath);
    if (view) code += "\n" + kernelSource(sourcePath.parent_path() / "pixels.cl");
    const char* source = code.c_str();
    auto rawProgram = clCreateProgramWithSource(context.get(), 1, &source, nullptr, &status);
    auto program = own<clReleaseProgram>(rawProgram, status, "program");
    status = clBuildProgram(program.get(), 1, &device, "-cl-std=CL1.2", nullptr, nullptr);
    if (status != CL_SUCCESS) {
        size_t length = 0;
        clGetProgramBuildInfo(program.get(), device, CL_PROGRAM_BUILD_LOG, 0, nullptr, &length);
        std::vector<char> log(length + 1);
        clGetProgramBuildInfo(program.get(), device, CL_PROGRAM_BUILD_LOG, length, log.data(), nullptr);
        throw std::runtime_error(log.data());
    }
    auto rawKernel = clCreateKernel(program.get(), view ? "render_pixels" : "make_proxy", &status);
    auto kernel = own<clReleaseKernel>(rawKernel, status, "kernel");
    auto rawIn = clCreateBuffer(context.get(), CL_MEM_COPY_HOST_PTR | CL_MEM_READ_ONLY,
                                knots.size() * sizeof(float), data, &status);
    auto gpuKnots = own<clReleaseMemObject>(rawIn, status, "knots");
    size_t bytes = view ? size_t(view->roi[2])*view->roi[3]*8 : size_t(cells)*cells*bands;
    std::vector<unsigned char> result(bytes);
    auto rawOut = clCreateBuffer(context.get(), CL_MEM_WRITE_ONLY, bytes, nullptr, &status);
    auto gpuOutput = own<clReleaseMemObject>(rawOut, status, "output");
    auto arg = [&](int i, const auto& value) { check(clSetKernelArg(kernel.get(), i, sizeof(value), &value), "argument"); };
    arg(0, rawIn); arg(1, width); arg(2, cells); arg(3, pitch); arg(4, bands);
    if (view) {
        arg(5, view->nearCenter); arg(6, view->heading); arg(7, view->roi); arg(8, view->focal);
        arg(9, view->sub); arg(10, rawOut);
        size_t group = 64, total = size_t(view->roi[2])*view->roi[3]*group;
        check(clEnqueueNDRangeKernel(queue.get(), kernel.get(), 1, nullptr, &total, &group, 0, nullptr, nullptr), "trace pixels");
    } else {
        arg(5, rawOut);
        size_t work[] = {size_t(cells)*cells, size_t(bands)};
        check(clEnqueueNDRangeKernel(queue.get(), kernel.get(), 2, nullptr, work, nullptr, 0, nullptr, nullptr), "make proxy");
    }
    check(clEnqueueReadBuffer(queue.get(), rawOut, CL_TRUE, 0, bytes, result.data(), 0, nullptr, nullptr), "read result");
    std::ofstream output;
    output.exceptions(std::ios::failbit | std::ios::badbit);
    output.open(argv[8], std::ios::binary);
    if (view) output.write(reinterpret_cast<const char*>(view->roi.data()), sizeof(view->roi));
    output.write(reinterpret_cast<const char*>(result.data()), bytes);
    output.close();
    std::cout << deviceName << " pitch=" << pitch;
    if (view) std::cout << " roi=" << view->roi[2] << "x" << view->roi[3] << " knot_bytes=" << knots.size()*sizeof(float);
    else std::cout << " columns=" << cells*cells;
    std::cout << " bytes=" << bytes << '\n';
}

int main(int argc, char** argv) {
    try {
        if (argc != 9 && !(argc == 13 && std::string_view(argv[9]) == "--pixels"))
            throw std::invalid_argument("mac_proxy IR.json proxy.cl seed x z span pitch output [--pixels nearestDepth yaw samplesPerAxis]");
        generate(argc, argv);
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}
