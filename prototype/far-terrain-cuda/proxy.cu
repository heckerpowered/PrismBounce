#include <cuda_runtime.h>
#include <math_constants.h>
#include <cub/device/device_scan.cuh>

#include <algorithm>
#include <bit>
#include <charconv>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <stdexcept>
#include <string>
#include <string_view>
#include <vector>
#include "mccuda/seed_tables.h"
#include "faces.cuh"

namespace prism {

void check(cudaError_t error, const char* operation) {
    if (error != cudaSuccess) throw std::runtime_error(std::string(operation)+": "+cudaGetErrorString(error));
}

template<class T> class DeviceBuffer {
    size_t capacity=0;
public:
    explicit DeviceBuffer(size_t size=0) { reserve(size); }
    DeviceBuffer(const DeviceBuffer&) = delete;
    DeviceBuffer& operator=(const DeviceBuffer&) = delete;
    ~DeviceBuffer() { if (data) cudaFree(data); }
    void reserve(size_t size) {
        if (size<=capacity) return;
        T* next;
        check(cudaMalloc(&next,size*sizeof(T)), "allocate device buffer");
        if (data) cudaFree(data);
        data=next;
        capacity=size;
    }
    T* data = nullptr;
};

class Seed {
    DeviceBuffer<mcc::PerlinOctave> octaves;
    DeviceBuffer<mcc::StackLayer> layers;
public:
    mcc::RouterTables tables{};
    explicit Seed(const mcc::SeedTables& host) : octaves(host.octaves.size()), layers(host.layers.size()) {
        static_assert(mcc::gen::kNumNoises <= mcc::kMaxStacks && mcc::gen::kNumBlended <= mcc::kMaxBlended);
        check(cudaMemcpy(octaves.data,host.octaves.data(),host.octaves.size()*sizeof(*octaves.data),
                         cudaMemcpyHostToDevice), "upload seeded octaves");
        check(cudaMemcpy(layers.data,host.layers.data(),host.layers.size()*sizeof(*layers.data),
                         cudaMemcpyHostToDevice), "upload octave weights");
        tables.octaves = octaves.data;
        tables.layers = layers.data;
        auto ref = [](const mcc::StackRef& s) { return mcc::StackRef2{s.first_layer,s.count}; };
        for (int i=0; i<mcc::gen::kNumNoises; ++i) tables.stacks[i] = ref(host.noise.at(mcc::gen::kNoiseKeys[i]));
        for (int i=0; i<mcc::gen::kNumBlended; ++i) {
            const auto& b = host.blended.at(mcc::gen::kBlendedNodeIds[i]);
            tables.blended[i] = {ref(b.min_limit),ref(b.max_limit),ref(b.main)};
        }
    }
};

Tile makeTile(int x, int z, int nx, int nz, int pitch, const mcc::IR& ir) {
    Tile t{};
    t.x=x; t.z=z; t.nx=nx; t.nz=nz; t.pitch=pitch; t.minY=ir.min_y; t.bands=ir.height/8;
    t.firstSampleX=x-pitch+pitch/2;
    t.firstSampleZ=z-pitch+pitch/2;
    // At pitch >= 8 every cell centre already lies on a vanilla knot.
    // All intervening native columns, including ore/biome/material work, can be omitted.
    t.knotPitch = pitch >= 8 ? pitch : 4;
    t.firstKnotX = mcc::floor_div(t.firstSampleX,4)*4;
    t.firstKnotZ = mcc::floor_div(t.firstSampleZ,4)*4;
    int endX=t.firstSampleX+(nx+1)*pitch, endZ=t.firstSampleZ+(nz+1)*pitch;
    int padding = pitch >= 8 ? 1 : 2;
    t.knotsX=(endX-t.firstKnotX)/t.knotPitch+padding;
    t.knotsZ=(endZ-t.firstKnotZ)/t.knotPitch+padding;
    return t;
}

struct Totals {
    int64_t columns = 0, bands = 0, mixed = 0;
};

struct DeviceFaces {
    const Face* data;
    int count;
};

class CudaTimer {
    cudaEvent_t event{};
public:
    CudaTimer(){check(cudaEventCreate(&event),"create CUDA timer");}
    ~CudaTimer(){cudaEventDestroy(event);}
    CudaTimer(const CudaTimer&)=delete;
    void record(){check(cudaEventRecord(event),"record CUDA timestamp");}
    float elapsedSince(const CudaTimer& start){
        check(cudaEventSynchronize(event),"complete CUDA timer");
        float ms;check(cudaEventElapsedTime(&ms,start.event,event),"CUDA elapsed time");return ms;
    }
};

class TileGenerator {
    DeviceBuffer<Column> columns;
    DeviceBuffer<Channels> corners;
    DeviceBuffer<uint8_t> masks, scratch;
    DeviceBuffer<unsigned> mixed{1};
    DeviceBuffer<int> counts, offsets;
    DeviceBuffer<Face> faces;
public:
    // Device records stay valid until the next generate call or this generator's destruction.
    DeviceFaces generate(const Seed& seed, Tile t, Totals& totals);
    void classify(const Seed& seed, Tile t);
    float copyField(const Seed& seed, Tile t, int dstX, int dstZ, int width, std::vector<uint8_t>& field, CudaTimer& start, CudaTimer& end);
};

void TileGenerator::classify(const Seed& seed, Tile t) {
    constexpr int threads=128;
    auto grid = [](int n) { return (n+threads-1)/threads; };
    int knots=t.knotCount();
    columns.reserve(knots);
    corners.reserve(knots*(t.bands+1));
    masks.reserve(t.sampleCount()*t.bands);
    check(cudaMemset(mixed.data,0,sizeof(unsigned)), "clear mixed-band count");
    evaluateColumns<<<grid(knots),threads>>>(seed.tables,t,columns.data);
    check(cudaGetLastError(), "evaluate knot columns");
    evaluateCorners<<<grid(knots*(t.bands+1)),threads>>>(seed.tables,t,columns.data,corners.data);
    check(cudaGetLastError(), "evaluate knot rows");
    classifyColumns<<<grid(t.sampleCount()),threads>>>(seed.tables,t,corners.data,masks.data,mixed.data);
    check(cudaGetLastError(), "classify vertical bands");
}

float TileGenerator::copyField(const Seed& seed, Tile t, int dstX, int dstZ, int width, std::vector<uint8_t>& field, CudaTimer& start, CudaTimer& end) {
    start.record(); classify(seed,t); end.record();
    std::vector<uint8_t> tile(size_t(t.sampleCount())*t.bands);
    check(cudaMemcpy(tile.data(),masks.data,tile.size(),cudaMemcpyDeviceToHost),"download density mask");
    for (int z=0;z<t.nz;++z) for (int x=0;x<t.nx;++x) {
        int source=(z+1)*t.samplesX()+x+1;
        size_t dest=(size_t(dstZ+z)*width+dstX+x)*t.bands;
        for (int b=0;b<t.bands;++b) field[dest+b]=tile[b*t.sampleCount()+source];
    }
    return end.elapsedSince(start);
}

DeviceFaces TileGenerator::generate(const Seed& seed, Tile t, Totals& totals) {
    constexpr int threads=128;
    auto grid = [](int n) { return (n+threads-1)/threads; };
    int n=t.nx*t.nz;
    classify(seed,t);
    counts.reserve(n+1);
    offsets.reserve(n+1);
    check(cudaMemset(counts.data+n,0,sizeof(int)), "terminate face counts");
    exposedFaces<false><<<grid(n),threads>>>(t,masks.data,counts.data,nullptr,nullptr);
    check(cudaGetLastError(), "count exposed faces");
    size_t scratchBytes=0;
    check(cub::DeviceScan::ExclusiveSum(nullptr,scratchBytes,counts.data,offsets.data,n+1), "size face scan");
    scratch.reserve(scratchBytes);
    check(cub::DeviceScan::ExclusiveSum(scratch.data,scratchBytes,counts.data,offsets.data,n+1), "scan face counts");
    int faceCount;
    check(cudaMemcpy(&faceCount,offsets.data+n,sizeof(int),cudaMemcpyDeviceToHost), "read face count");
    if (faceCount) {
        faces.reserve(faceCount);
        exposedFaces<true><<<grid(n),threads>>>(t,masks.data,nullptr,offsets.data,faces.data);
        check(cudaGetLastError(), "emit exposed faces");
    }
    unsigned mixedCount;
    check(cudaMemcpy(&mixedCount,mixed.data,sizeof(unsigned),cudaMemcpyDeviceToHost), "read mixed-band count");
    totals.columns+=t.sampleCount();
    totals.bands+=t.sampleCount()*t.bands;
    totals.mixed+=mixedCount;
    return {faces.data, faceCount};
}

// Stage beside the requested output so a failed CUDA job or short write
// leaves the previous export available. Each concurrent invocation owns its directory.
class StagedOutput {
    std::filesystem::path directory, destination;
public:
    explicit StagedOutput(const char* path) : destination(path) {
        for (unsigned i=0;; ++i) {
            directory=destination;
            directory+=".partial."+std::to_string(i);
            if (std::filesystem::create_directory(directory)) break;
        }
    }
    std::filesystem::path file() const { return directory/"mesh.ply"; }
    void publish() { std::filesystem::rename(file(),destination); }
    ~StagedOutput() {
        std::error_code ignored;
        std::filesystem::remove(file(),ignored);
        std::filesystem::remove(directory,ignored);
    }
};

// PLY stores all vertices before the index lists. Stream vertices batch by batch
// and fill in the two count fields after writing the implicit quad indices.
class Ply {
    StagedOutput staged;
    std::ofstream out;
    std::vector<Face> host;
    std::streampos vertexCountPos, faceCountPos;
    int originX, originZ, pitch;
    uint64_t quads=0;
public:
    Ply(const char* path,int x,int z,int step) : staged(path),originX(x),originZ(z),pitch(step) {
        static_assert(std::endian::native == std::endian::little);
        out.exceptions(std::ios::badbit | std::ios::failbit);
        out.open(staged.file(),std::ios::binary);
        out<<"ply\nformat binary_little_endian 1.0\ncomment world_origin "<<x<<" 0 "<<z
           <<"\ncomment pitch_blocks "<<step<<"\nelement vertex ";
        vertexCountPos=out.tellp();
        out<<std::setw(20)<<0<<"\nproperty float x\nproperty float y\nproperty float z\nelement face ";
        faceCountPos=out.tellp();
        out<<std::setw(20)<<0<<"\nproperty list uchar uint vertex_indices\nend_header\n";
    }
    void append(DeviceFaces faces) {
        if (!faces.count) return;
        if (quads+faces.count > (uint64_t{1}<<30)) throw std::length_error("PLY exceeds 32-bit vertex indices");
        host.resize(faces.count);
        check(cudaMemcpy(host.data(),faces.data,host.size()*sizeof(Face),cudaMemcpyDeviceToHost), "export face records");
        // Corner bits select high X, Y and Z. All six quads wind outwards.
        static constexpr unsigned corners[6][4] = {
            {0,4,6,2}, {5,1,3,7}, {1,0,2,3}, {4,5,7,6}, {0,1,5,4}, {0,4,5,1}
        };
        for (auto face : host) {
            float xyz[12];
            int p=0;
            for (auto corner : corners[static_cast<unsigned>(face.side)]) {
                xyz[p++]=static_cast<float>(face.x-originX+((corner&1)?pitch:0));
                xyz[p++]=(corner&2)?face.high:face.low;
                xyz[p++]=static_cast<float>(face.z-originZ+((corner&4)?pitch:0));
            }
            out.write(reinterpret_cast<const char*>(xyz),sizeof(xyz));
        }
        quads+=host.size();
    }
    uint64_t finish() {
        for (uint64_t i=0; i<quads; ++i) {
            uint32_t first=static_cast<uint32_t>(4*i);
            uint32_t indices[]={first,first+1,first+2,first+3};
            out.put(4);
            out.write(reinterpret_cast<const char*>(indices),sizeof(indices));
        }
        out.seekp(vertexCountPos); out<<std::setw(20)<<4*quads;
        out.seekp(faceCountPos); out<<std::setw(20)<<quads;
        out.close();
        staged.publish();
        return quads;
    }
};

template<class T> T number(std::string_view arg) {
    T value{};
    auto [end,err]=std::from_chars(arg.data(),arg.data()+arg.size(),value);
    if (err!=std::errc{} || end!=arg.data()+arg.size()) throw std::invalid_argument("Invalid number: "+std::string(arg));
    return value;
}

int samplingPitch(double depth,int width,int height,double fov,int x,int z,int span) {
    if (!std::isfinite(depth) || depth<0 || width<=0 || height<=0 || !std::isfinite(fov) || fov<=0 || fov>=180)
        throw std::invalid_argument("Expected nonnegative nearest depth, positive output size, and 0 < vertical FOV < 180");
    double tanY=std::tan(fov*std::acos(-1.0)/360), tanX=tanY*width/height;
    double focalPixels=height/(2*tanY);
    double projectedDiagonal=focalPixels*std::sqrt(2*(1+tanX*tanX+tanY*tanY));
    int pitch=1;
    while (pitch<=span/2) {
        int next=pitch*2;
        if (next*projectedDiagonal>depth || x%next || z%next || span%next) break;
        pitch=next;
    }
    return pitch;
}

// PFT1 is consumed directly by the Fabric module and uses no face buffers.
void writeField(char** argv) {
    static_assert(std::endian::native==std::endian::little && sizeof(int)==4);
    auto seedValue=number<int64_t>(argv[2]);
    int x=number<int>(argv[3]),z=number<int>(argv[4]),span=number<int>(argv[5]),pitch=number<int>(argv[6]);
    if (pitch<1 || pitch>4096 || (pitch&(pitch-1)) || span<pitch || span%pitch || x%pitch || z%pitch ||
        x < -30000000 || z < -30000000 || int64_t(x)+span>30000000 || int64_t(z)+span>30000000)
        throw std::invalid_argument("Expected an aligned square within world bounds");
    int cells=span/pitch;
    if(cells>1024 || (cells&(cells-1)))throw std::invalid_argument("Expected a power of two up to 1024 cells per side");
    auto begin=std::chrono::steady_clock::now();
    auto ir=mcc::load_ir(PRISM_DENSITY_IR);
    if(ir.min_y!=-64 || ir.height!=384 || ir.minecraft!="26.3")throw std::invalid_argument("Expected the 26.3 Overworld");
    check(cudaDeviceSetLimit(cudaLimitStackSize,16*1024),"reserve evaluator stack");
    Seed seed(mcc::build_seed_tables(ir,seedValue));
    TileGenerator generator;
    std::vector<uint8_t> field(size_t(cells)*cells*48);
    CudaTimer started,stopped;
    double gpuMs=0;
    for(int iz=0;iz<cells;iz+=128)for(int ix=0;ix<cells;ix+=128){
        auto t=makeTile(x+ix*pitch,z+iz*pitch,std::min(128,cells-ix),std::min(128,cells-iz),pitch,ir);
        gpuMs+=generator.copyField(seed,t,ix,iz,cells,field,started,stopped);
    }
    StagedOutput staged(argv[7]);
    std::ofstream file;
    file.exceptions(std::ios::badbit | std::ios::failbit);
    file.open(staged.file(),std::ios::binary);
    int meta[]={x,z,pitch,cells,-64,384};
    file.write("PFT1",4); file.write(reinterpret_cast<const char*>(&seedValue),8);
    file.write(reinterpret_cast<const char*>(meta),sizeof(meta));
    file.write(reinterpret_cast<const char*>(field.data()),field.size());file.close();staged.publish();
    std::cout<<"field_columns="<<size_t(cells)*cells<<" bytes="<<field.size()
             <<" cuda_classify_ms="<<gpuMs<<" generation_wall_ms="
             <<std::chrono::duration<double,std::milli>(std::chrono::steady_clock::now()-begin).count()<<"\n";
}

} // namespace prism

int main(int argc,char** argv) {
    using namespace prism;
    try {
        if(argc==8 && std::string_view(argv[1])=="--field"){writeField(argv);return 0;}
        if (argc!=10) throw std::invalid_argument(
            "Usage: prism_proxy SEED ORIGIN_X ORIGIN_Z SPAN_BLOCKS NEAREST_DEPTH OUTPUT_WIDTH OUTPUT_HEIGHT VERTICAL_FOV FILE.ply\n       prism_proxy --field SEED X Z SPAN PITCH FILE.pft");
        auto seedValue=number<int64_t>(argv[1]);
        int x=number<int>(argv[2]), z=number<int>(argv[3]), span=number<int>(argv[4]);
        constexpr int limit=30000000;
        if (x < -limit || z < -limit || span<=0 || int64_t(x)+span>limit || int64_t(z)+span>limit)
            throw std::invalid_argument("Requested square exceeds the overworld coordinate range");
        int pitch=samplingPitch(number<double>(argv[5]),number<int>(argv[6]),number<int>(argv[7]),number<double>(argv[8]),x,z,span);
        auto ir=mcc::load_ir(PRISM_DENSITY_IR);
        if (ir.min_y!=-64 || ir.height!=384 || ir.minecraft!="26.3")
            throw std::invalid_argument("Expected the vanilla 26.3 overworld density graph");
        check(cudaDeviceSetLimit(cudaLimitStackSize,16*1024), "reserve generated evaluator stack");
        Seed seed(mcc::build_seed_tables(ir,seedValue));
        Totals totals;
        TileGenerator generator;
        Ply out(argv[9],x,z,pitch);
        int cells=span/pitch;
        constexpr int batch=128;
        for (int iz=0; iz<cells; iz+=batch) for (int ix=0; ix<cells; ix+=batch) {
            Tile tile=makeTile(x+ix*pitch,z+iz*pitch,std::min(batch,cells-ix),std::min(batch,cells-iz),pitch,ir);
            out.append(generator.generate(seed,tile,totals));
        }
        auto faces=out.finish();
        std::cout<<"pitch_blocks="<<pitch<<" sampled_columns_with_halos="<<totals.columns
                 <<" uniform_bands="<<(totals.bands-totals.mixed)<<" mixed_bands="<<totals.mixed
                 <<" scalar_density_queries="<<(8*totals.mixed)<<" quads="<<faces<<"\n";
    } catch (const std::exception& error) {
        std::cerr<<error.what()<<"\n";
        return 1;
    }
}
