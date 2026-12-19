// Independent fixed-view lower bound. Assume the original order, coverage,
// D32 and per-fragment RGBA8 survive deletion. No part of this analysis
// participates in the timed draw or in construction of the compact mesh.
#include "terrain_gl.h"
#include <set>
#include <map>

namespace terrain {
using Pair = array<uint32_t,2>;

// Before blending, any surviving maximum must also match its target color.
// After blending only its depth is mandatory, since earlier layers may
// still influence the final color. Keep the two sets of IDs separate.
struct Witnesses {
    std::set<uint32_t> strict, winners;
    std::map<vector<uint32_t>,size_t> alternatives;
    size_t multiple = 0;

    void require(const vector<uint32_t> &choices,size_t count) {
        if (count==choices.size()) strict.insert(choices.begin(),choices.end());
        else {
            auto &minimum=alternatives[choices];
            minimum=std::max(minimum,count);
        }
    }
    void merge(const Witnesses &other) {
        strict.insert(other.strict.begin(),other.strict.end());
        winners.insert(other.winners.begin(),other.winners.end());
        for (const auto &[ids,count] : other.alternatives) require(ids,count);
        multiple += other.multiple;
    }

    // Charge only IDs outside the union of the previous constraints.
    // Even if every shared ID survives, the remaining deficit is mandatory.
    size_t bound() const {
        auto used = strict;
        size_t n = used.size();
        for (const auto &[ids,minimum] : alternatives) {
            size_t shared=std::count_if(ids.begin(),ids.end(),[&](uint32_t id){return used.contains(id);});
            if (shared>=minimum) continue;
            used.insert(ids.begin(),ids.end());
            n+=minimum-shared;
        }
        return n;
    }
};

struct Tie {
    size_t sample;
    vector<uint32_t> matches;
    bool multiple = false;
};

class DepthPeel {
    array<GLuint,3> programs{};
    GLuint intervals{};
public:
    explicit DepthPeel(const View &view) {
        for (auto layer : {Solid,Cutout,Translucent}) programs[layer] = program(view.root,layer,true,true);
        glGenTextures(1,&intervals);
        glActiveTexture(GL_TEXTURE3);
        glBindTexture(GL_TEXTURE_2D,intervals);
        glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MIN_FILTER,GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MAG_FILTER,GL_NEAREST);
        glTexImage2D(GL_TEXTURE_2D,0,GL_RG32UI,view.w,view.h,0,GL_RG_INTEGER,GL_UNSIGNED_INT,nullptr);
        check("witness allocation");
    }
    DepthPeel(const DepthPeel &) = delete;
    ~DepthPeel() {
        for (auto h : programs) if (h) glDeleteProgram(h);
        glDeleteTextures(1,&intervals);
    }

    // All live water stays, as do the unique D32 witnesses. Remove every
    // other contributor at once. At a changed sample at least one of the
    // omitted fragments covering that sample must survive. This also
    // detects layers that blend before the eventual depth winner.
    void blend(View &view,const Mesh &source,const Scene &scene,const Frame &front,const Frame &composite,Witnesses &water) {
        vector<uint32_t> fixed(water.strict.begin(),water.strict.end());
        for (auto r : scene.ranges) if (r.layer==ForegroundFluid) {
            for (uint32_t id=r.first*2+1;id<=(r.first+r.count)*2;id++) fixed.push_back(id);
        }
        uniqueIds(fixed);
        // Peel in stream order with depth writes disabled. An optional
        // fragment initially hidden by another water layer is still a
        // possible replacement. Opaque depth, in contrast, is invariant.
        vector<Pair> limits(view.fg.size(),{0,scene.triangles()+1});
        vector<vector<uint32_t>> byPixel(limits.size());
        vector<uint32_t> omitted, ids(limits.size());
        for (;;) {
            glActiveTexture(GL_TEXTURE3);
            glBindTexture(GL_TEXTURE_2D,intervals);
            glTexSubImage2D(GL_TEXTURE_2D,0,0,0,view.w,view.h,GL_RG_INTEGER,GL_UNSIGNED_INT,limits.data());
            view.begin(true,false,false);
            view.uploadDepth(front.depth);
            glDepthMask(GL_FALSE);
            source.draw(programs,true,true,false,fixed);
            glDepthMask(GL_TRUE);
            glReadBuffer(GL_COLOR_ATTACHMENT1);
            glReadPixels(0,0,view.w,view.h,GL_RED_INTEGER,GL_UNSIGNED_INT,ids.data());
            check("water witnesses");
            size_t before=omitted.size();
            for (size_t i=0;i<ids.size();++i) {
                uint32_t id=ids[i];
                if (!id) continue;
                if (id<=scene.opaqueCount || id>=limits[i][1]) throw runtime_error("Water peel did not advance");
                limits[i][1]=id;
                byPixel[i].push_back(id);
                omitted.push_back(id);
            }
            if (before==omitted.size()) break;
        }
        if (omitted.empty()) return;
        uniqueIds(omitted);
        auto kept=view.blendOver(source,front,omitted);
        auto matches=[&](const Frame &f,size_t i) {
            return f.rgba[i]==composite.rgba[i] && f.depth[i]==composite.depth[i];
        };
        // Enumerate complete cardinalities in increasing order. A
        // successful subset of size m proves sufficiency at this sample
        // only. Rejecting every smaller subset proves necessity. When
        // work is capped, the first untested cardinality remains valid.
        unsigned budget=256;
        for (size_t i=0;i<limits.size();++i) {
            if (matches(kept,i)) continue;
            auto &options=byPixel[i];
            if (options.empty()) throw runtime_error("Unexplained water difference");
            uniqueIds(options);
            unsigned minimum=1;
            if (options.size()<=8) {
                unsigned all=(1u<<options.size())-1;
                while (minimum<options.size() && budget) {
                    bool rejected=true;
                    for (unsigned subset=1;subset<all;++subset) {
                        if (std::popcount(subset)!=minimum) continue;
                        if (!budget) { rejected=false;break; }
                        vector<uint32_t> drop;
                        for (size_t k=0;k<options.size();++k) if (!(subset&(1u<<k))) drop.push_back(options[k]);
                        --budget;
                        if (matches(view.blendOver(source,front,drop),i)) { rejected=false;break; }
                    }
                    if (!rejected) break;
                    ++minimum;
                }
            }
            water.require(options,minimum);
        }
    }

    // IDs increase in draw order. GREATER and GEQUAL give the first and
    // last maximum. Query the open interval between them, then move its
    // upper endpoint down to the next maximum until all ties are known.
    Witnesses trace(View &view, const Mesh &source, const Scene &scene, const Frame &first, const Frame &last, std::span<const uint32_t> floor, uint32_t count, bool fluid) const {
        Coverage hits(last,first,floor,count);
        Witnesses result;
        auto live = [&](uint32_t id){return fluid && scene.range(id).layer == ForegroundFluid;};
        for (auto id : hits.winners) if (!live(id)) result.winners.insert(id);
        for (auto id : hits.mandatory) if (!live(id)) result.strict.insert(id);
        vector<Pair> limits(floor.size());
        vector<Tie> ties;
        for (size_t i = 0; i < floor.size(); i++) {
            auto a = first.ids[i], b = last.ids[i];
            if (!a || !b || a == b || last.depth[i] <= floor[i]) continue;
            if (a > b) throw runtime_error("Nonmonotone source IDs");
            ties.push_back({i,{b}});
            if (fluid || first.rgba[i] == last.rgba[i]) ties.back().matches.push_back(a);
            limits[i] = {a,b};
        }
        for (;;) {
            bool pending = false;
            for (const auto &tie : ties) {
                auto [lo,hi] = limits[tie.sample];
                if (hi > lo + 1) { pending = true; break; }
            }
            if (!pending) break;
            glActiveTexture(GL_TEXTURE3);
            glBindTexture(GL_TEXTURE_2D,intervals);
            glTexSubImage2D(GL_TEXTURE_2D,0,0,0,view.w,view.h,GL_RG_INTEGER,GL_UNSIGNED_INT,limits.data());
            view.begin(true,false,!fluid);
            if (fluid) view.uploadDepth(floor);
            source.draw(programs,fluid,true);
            auto middle = view.read(true);
            for (auto &tie : ties) {
                auto i = tie.sample;
                auto &[lo,hi] = limits[i];
                if (hi <= lo + 1) continue;
                auto id = middle.ids[i];
                if (middle.depth[i] > last.depth[i] || (id && (id <= lo || id >= hi))) throw runtime_error("Peel changed coverage");
                if (middle.depth[i] < last.depth[i]) { hi = lo; continue; }
                if (!id) throw runtime_error("Missing tied maximum");
                tie.multiple = true;
                if (fluid || middle.rgba[i] == last.rgba[i]) tie.matches.push_back(id);
                hi = id;
            }
        }
        for (auto &tie : ties) {
            auto &ids = tie.matches;
            result.multiple += tie.multiple;
            if (std::any_of(ids.begin(),ids.end(),live)) continue;
            if (ids.size() == 1) result.strict.insert(ids.front());
            else {
                uniqueIds(ids);
                result.require(ids,1);
            }
        }
        return result;
    }
};

void report(const string &phase, const Witnesses &opaque, const Witnesses &fluid) {
    auto lower = opaque.bound(), water = fluid.bound();
    std::cout << phase << ',' << opaque.strict.size() << ',' << opaque.alternatives.size() << ',' << opaque.multiple << ',' << lower << ',' << opaque.winners.size() << ',' << water << ',' << fluid.winners.size() << ',' << lower + water << std::endl;
}
} // namespace terrain

int main(int argc,char **argv) try {
    using namespace terrain;
    if (argc != 3) throw runtime_error("Usage: bound frame-input scene");
    Context context;
    View view(argv[1],fs::exists(fs::path(argv[2])/"outer.pbc"));
    Scene scene(argv[2]);
    TrianglePages outer(scene.opaqueCount);
    if (fs::exists(fs::path(argv[2])/"outer.pbc")) outer.read(fs::path(argv[2])/"outer.pbc");
    Mesh source(scene);
    source.attach(outer);
    DepthPeel peel(view);
    Witnesses combined, fluids;
    std::cout << "phase,strict,distinct_ties,multiple_samples,lower_opaque,winners_opaque,lower_fluid,winners_fluid,lower_total\n";
    for (int p = 0; p < 17; p++) {
        view.phase(p ? "canonical-s"+to_string(p-1) : "canonical");
        auto first = view.opaque(source,true,true);
        auto last = view.opaque(source,true);
        view.translucent(source);
        auto composite = view.read(false);
        auto floor = view.witnessFloor(source,last,scene.opaqueCount);
        auto opaque = peel.trace(view,source,scene,first,last,floor,scene.opaqueCount+outer.triangles(),false);
        auto early = view.fluidHits(source,last,true);
        auto late = view.fluidHits(source,last,false);
        auto water = peel.trace(view,source,scene,early,late,last.depth,scene.triangles(),true);
        peel.blend(view,source,scene,last,composite,water);
        combined.merge(opaque);
        fluids.merge(water);
        report(to_string(p),opaque,water);
    }
    report("union",combined,fluids);
    return 0;
} catch (const std::exception &e) {
    std::cerr << e.what() << std::endl;
    return 1;
}
