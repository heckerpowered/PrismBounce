#include "selection.h"
#include <iomanip>
#include <memory>
#include <cmath>
#include <numeric>

namespace terrain {
using Clock = std::chrono::steady_clock;

static double millis(Clock::time_point start) {
    return std::chrono::duration<double, std::milli>(Clock::now() - start).count();
}

static Frame captured(const fs::path &root, const string &name) {
    return {readFile<uint32_t>(root/(name+".rgba")), readFile<uint32_t>(root/(name+".f32")), {}};
}

static void writeFrame(const fs::path &root, const string &name, const Frame &capture) {
    writeFile(root/(name+".rgba"), capture.rgba);
    writeFile(root/(name+".f32"), capture.depth);
}

struct Timing {
    double source = 0, reduced = 0;
    double sourceP95 = 0, reducedP95 = 0, guard = 0;

    // Account for discovery and certification once per identical view. A mesh
    // is eligible only if it also wins in the slower tail of the paired run.
    int breakEven(double preparation) const {
        if (reducedP95 >= sourceP95 || guard<=0) return 0;
        double frames = std::floor(preparation/guard)+1;
        return frames <= INT32_MAX ? int(frames) : 0;
    }
};

static Timing benchmark(View &view, const Mesh &source, const Mesh &proxy, int samples, const fs::path &destination) {
    if (samples < 1) return {};
    std::ofstream out(destination);
    out << "pair,source_ms,proxy_ms\n" << std::setprecision(10);
    Timing mean;
    vector<double> denseTimes, compactTimes;
    double sumSquares = 0;
    auto measure = [&](const Mesh &mesh, bool compact) {
        // Reset only the common foreground outside the measurement window.
        view.begin(false,false,mesh.needsStencil());
        glFinish();
        auto start = Clock::now();
        mesh.draw(view.stock, false, false, compact);
        view.translucent(mesh);
        glFinish();
        return millis(start);
    };
    for (int i = -10; i < samples; ++i) {
        double a, b;
        if (i & 1) {
            b = measure(proxy, true);
            a = measure(source, false);
        } else {
            a = measure(source, false);
            b = measure(proxy, true);
        }
        if (i < 0) continue;
        mean.source += a;
        mean.reduced += b;
        denseTimes.push_back(a);
        compactTimes.push_back(b);
        sumSquares += (a-b)*(a-b);
        out << i << ',' << a << ',' << b << '\n';
    }
    check("timed draws");
    if (!out) throw runtime_error("Timing output failed");
    mean.source /= samples;
    mean.reduced /= samples;
    auto p95 = [](vector<double> &values) {
        auto at = values.begin() + size_t(std::ceil(values.size()*.95))-1;
        std::nth_element(values.begin(),at,values.end());
        return *at;
    };
    mean.sourceP95 = p95(denseTimes);
    mean.reducedP95 = p95(compactTimes);
    if (samples >= 2) {
        double saving=mean.source-mean.reduced;
        double variance=std::max(0.,(sumSquares-samples*saving*saving)/(samples-1));
        mean.guard=saving-2*std::sqrt(variance/samples);
    }
    return mean;
}

// A direct readback isolates generator errors from the hit-ID program,
// winner selection, proof passes and timing. Neither the winner attachment
// nor any compressed draw is used in this comparison.
static int compareSource(View &view,const Mesh &source,const fs::path &inputs,const string &label,const fs::path &output,int phases,int runs) {
    bool passed=true;
    std::ofstream replay;
    if(runs>1) {
        replay.open(output/"repeats.csv");
        replay << "phase,run,runs,opaque_rgba8,opaque_d32,composite_rgba8,composite_d32,drift_opaque_rgba8,drift_opaque_d32,drift_composite_rgba8,drift_composite_d32\n";
    }
    std::ofstream out(output/"source.csv");
    out << "phase,opaque_rgba8,opaque_d32,composite_rgba8,composite_d32\n";
    for(int phase=0;phase<phases;++phase) {
        string tag=phase ? "canonical-s"+to_string(phase-1) : "canonical";
        view.phase(tag);
        auto opaque=view.opaque(source);
        view.translucent(source);
        auto composite=view.read(false);
        writeFrame(output,tag+"-OPAQUE-proxy",opaque);
        writeFrame(output,tag+"-TRANSLUCENT-proxy",composite);
        auto reference=captured(inputs,tag+"-OPAQUE-"+label);
        auto finalReference=captured(inputs,tag+"-TRANSLUCENT-"+label);
        Errors a(opaque,reference),b(composite,finalReference);
        out << phase << ',' << a.color << ',' << a.depth << ',' << b.color << ',' << b.depth << '\n';
        passed &= a.exact() && b.exact();
        // Never replace the first readback with a more favorable retry.
        // Keep one divergent pair per phase for independent inspection.
        bool saved=false;
        for(int run=2;run<=runs;run++) {
            auto solid=view.opaque(source);
            view.translucent(source);
            auto finalFrame=view.read(false);
            Errors c(solid,reference),d(finalFrame,finalReference),e(solid,opaque),f(finalFrame,composite);
            replay << phase << ',' << run << ',' << runs << ',' << c.color << ',' << c.depth << ',' << d.color << ',' << d.depth << ',' << e.color << ',' << e.depth << ',' << f.color << ',' << f.depth << '\n';
            if(!saved && (!e.exact() || !f.exact())) {
                auto name=tag+"-run"+to_string(run);
                writeFrame(output,name+"-OPAQUE-proxy",solid);
                writeFrame(output,name+"-TRANSLUCENT-proxy",finalFrame);
                saved=true;
            }
            passed &= c.exact() && d.exact() && e.exact() && f.exact();
        }
    }
    if(runs>1) {
        replay.close();
        if(!replay) throw runtime_error("Writing repeated comparisons failed");
    }
    out.close();
    if(!out) throw runtime_error("Writing source comparison failed");
    return passed?0:1;
}

static int run(const fs::path &inputs, const fs::path &directory, const string &label, const fs::path &output, int phases, int pairs, const string &mode, int frames, bool timeAll) {
    if (frames < 1 || phases < 1 || phases > 17 || pairs < 0 || (label != "-" && label != "original" && label != "proxy")) throw runtime_error("Invalid capture parameters");
    bool keep=mode=="save";
    if((mode=="source" || mode=="repeat") && (pairs || label=="-")) throw runtime_error("Source readback requires a reference and zero timing pairs");
    if(mode=="repeat" && frames<2) throw runtime_error("Specify at least two identical frames for repeated source readback");
    if (!fs::create_directory(output)) throw runtime_error("Output must be a new directory");
    Context context;
    View view(inputs,fs::exists(directory/"outer.pbc"));
    Scene scene(directory);
    TrianglePages outer(scene.opaqueCount);
    if (fs::exists(directory/"outer.pbc")) outer.read(directory/"outer.pbc");
    Mesh source(scene);
    source.attach(outer);
    if(mode=="source" || mode=="repeat") return compareSource(view,source,inputs,label,output,phases,mode=="repeat"?frames:1);
    std::ofstream out(output / "samples.csv");
    out << "phase,source_opaque,source_water,live_water,forced_opaque,winners_opaque,compact_opaque,compact_water,draws,front_color,front_depth,final_color,final_depth,mc_color,mc_depth,selection_ms,source_ms,proxy_ms,selection,source_p95_ms,proxy_p95_ms,discovery_ms,break_even_frames,planned_frames,active_ms,active_draws,bound_audit_ms\n" << std::setprecision(10);
    bool passed = true;
    vector<uint32_t> unionForced, unionWinners;
    for (int phase = 0; phase < phases; ++phase) {
        string tag = phase ? "canonical-s" + to_string(phase-1) : "canonical";
        view.phase(tag);
        auto prepare = Clock::now();
        auto tagged = view.opaque(source,true);
        view.translucent(source,{},true);
        auto target = view.read(true);
        auto start = Clock::now();
        auto selection=reduce(view,scene,outer,source,std::move(tagged),target);
        auto &[coverage,geometry,result,a,b,witness]=selection;
        double elapsed = millis(start);
        double discovery = millis(prepare);
        // Independent uninstrumented replay, excluded from preparation.
        view.verifySource(source,witness,target);
        const auto &original=witness;
        const auto &composite=target;
        size_t nativeColor = 0, nativeDepth = 0;
        // Cross-check the isolated source against its own client replay only
        // after building the proxy. The other world's readbacks are never read.
        if (label != "-") {
            Errors c(original, captured(inputs, tag+"-OPAQUE-"+label));
            Errors d(composite, captured(inputs, tag+"-TRANSLUCENT-"+label));
            nativeColor = c.color + d.color;
            nativeDepth = c.depth + d.depth;
        }
        size_t solid = 0;
        for (const auto &draw : result->draws) if (draw.layer != Translucent) solid += draw.indices/3;
        size_t fluid = result->triangles - solid - scene.liveCount;
        bool exact = a.exact() && b.exact() && !nativeColor && !nativeDepth;
        int samples = (phase && !timeAll) || !exact ? 0 : pairs;
        auto t = benchmark(view, source, *result, samples, output/(phase?tag+"-draws.csv":"draws.csv"));
        int amortized = t.breakEven(discovery);
        bool useCompact = exact && amortized && frames >= amortized;
        auto pick = !exact ? "source-error" : !samples ? "source-unmeasured" : !amortized ? "source-time" : !useCompact ? "source-setup" : "compact";
        if (keep && useCompact) {
            geometry.save(output/tag);
            // Check exactly what a consumer can reconstruct after the round trip.
            result = std::make_unique<Mesh>(Geometry::load(output/tag));
        }
        const Mesh &active = useCompact ? *result : source;
        auto selected = view.opaque(active,false,false,useCompact);
        view.translucent(active);
        auto blended = view.read(false);
        if (!Errors(original,selected).exact() || !Errors(composite,blended).exact())
            throw runtime_error("Selected draw stream did not reproduce the frame");
        if (keep) {
            writeFrame(output, tag+"-OPAQUE-proxy", selected);
            writeFrame(output, tag+"-TRANSLUCENT-proxy", blended);
        }
        // The strict-depth pass is only a proof of the lower bound. The
        // drawable above is complete without it, even on cold startup.
        auto proofStart = Clock::now();
        auto floor=view.witnessFloor(source,witness,scene.opaqueCount);
        coverage.recordStrict(witness,view.opaque(source,true,true),floor,scene.opaqueCount+outer.triangles());
        double proofTime = millis(proofStart);
        unionForced.insert(unionForced.end(), coverage.mandatory.begin(), coverage.mandatory.end());
        unionWinners.insert(unionWinners.end(), coverage.winners.begin(), coverage.winners.end());
        out << phase << ',' << scene.opaqueCount + outer.triangles() << ',' << scene.triangles()-scene.opaqueCount-scene.liveCount << ',' << scene.liveCount << ',' << coverage.mandatory.size() << ',' << coverage.winners.size() << ',' << solid << ',' << fluid << ',' << result->draws.size() << ',' << a.color << ',' << a.depth << ',' << b.color << ',' << b.depth << ',' << nativeColor << ',' << nativeDepth << ',' << elapsed << ',' << t.source << ',' << t.reduced << ',' << pick << ',' << t.sourceP95 << ',' << t.reducedP95 << ',' << discovery << ',' << amortized << ',' << frames << ',' << (useCompact ? t.reduced+discovery/frames : t.source) << ',' << active.draws.size() << ',' << proofTime << std::endl;
        std::cout << tag << " opaque " << solid << " fluid " << fluid << " differences " << a.color << '/' << a.depth << ' ' << b.color << '/' << b.depth << " calibration " << nativeColor << '/' << nativeDepth << " result " << pick << std::endl;
        passed &= exact;
    }
    uniqueIds(unionForced);
    uniqueIds(unionWinners);
    if (!out) throw runtime_error("Result output failed");
    std::cout << "Union of strict witnesses " << unionForced.size() << " of " << unionWinners.size() << " winners\n";
    return passed ? 0 : 1;
}
} // namespace terrain

int main(int argc, char **argv) try {
    if (argc < 5 || argc > 10) throw std::runtime_error("Usage: select frame-input scene original|proxy|- new-directory [phases [timing-pairs [save|report|source|repeat [identical-frames [all|center]]]]]");
    return terrain::run(argv[1], argv[2], argv[3], argv[4], argc > 5 ? std::stoi(argv[5]) : 17, argc > 6 ? std::stoi(argv[6]) : 0, argc > 7 ? argv[7] : "report", argc > 8 ? std::stoi(argv[8]) : 1, argc > 9 && std::string(argv[9]) == "all");
} catch (const std::exception &error) {
    std::cerr << error.what() << std::endl;
    return 2;
}
