#include "metal_host.h"
#include "horizon.h"

int main(int argc, char **argv) {
    @autoreleasepool {
        try {
            bool dense=argc>1 && std::string(argv[argc-1])=="--dense";
            if (dense) --argc;
            if (argc != 6 && argc != 7)
                throw std::runtime_error("usage: cold-metal graph-folder camera-folder kernels-folder seed drawable [near-kernels-folder] [--dense]");
            auto gpu = MTLCreateSystemDefaultDevice();
            if (!gpu) throw std::runtime_error("Metal unavailable");
            auto output=horizon::generate(gpu,@(argv[1]),@(argv[2]),@(argv[3]),std::stoull(argv[4]),argc==7?@(argv[6]):nil,nil,!dense);
            output.save(argv[5]);
            std::cout << output.metrics;
            return 0;
        } catch (const std::exception &e) {
            std::cerr << e.what() << "\n";
            return 1;
        }
    }
}
