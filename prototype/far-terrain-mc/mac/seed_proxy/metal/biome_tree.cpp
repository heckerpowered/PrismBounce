// Export the seed-independent search order of the stock climate tree.
#include "mccuda/biome.h"
#include <fstream>
#include <stdexcept>
int main(int argc, char **argv) {
    if (argc != 3)
        return 2;
    auto model = mcc::load_terrain_model(argv[1]);
    mcc::BiomeTree tree(model.params);
    std::ofstream out(argv[2], std::ios::binary);
    auto write = [&](int value) { out.write(reinterpret_cast<const char *>(&value), 4); };
    write(tree.root());
    write(tree.flat().size());
    for (auto &n : tree.flat()) {
        for (auto v : n.min) {
            if (v != int(v))
                throw std::runtime_error("Climate range");
            write(v);
        }
        for (auto v : n.max) {
            if (v != int(v))
                throw std::runtime_error("Climate range");
            write(v);
        }
        write(n.first_child);
        write(n.child_count);
        write(n.leaf < 0 ? -1 : tree.leaf_biome(n.leaf));
    }
    for (auto child : tree.flat_children())
        write(child);
    return out.good() ? 0 : 1;
}
