package prism.primary;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.regex.Pattern;

/** Launch-time choices. A legacy launch retains the original standalone estimators. */
final class TransportSettings {
    enum Profile { LEGACY, UNIFIED, WAVEFRONT, REALTIME, REFERENCE }
    enum Grid { OFF, GRID, ONION }

    static final Profile PROFILE = Profile.valueOf(System.getProperty("prism.transport", "legacy").toUpperCase(java.util.Locale.ROOT));
    static final boolean UNIFIED = PROFILE != Profile.LEGACY;
    static final boolean WAVEFRONT = PROFILE == Profile.WAVEFRONT;
    static final boolean REFERENCE = PROFILE == Profile.REFERENCE;
    static final boolean REALTIME = PROFILE == Profile.REALTIME;
    static final boolean VOLUME_WALK = REALTIME || REFERENCE;
    static final boolean ACCUMULATE = VOLUME_WALK && option("accumulate", REFERENCE);
    // Combined GI and its conditional replays start at the first secondary hit.
    static final int MAX_BOUNCES = UNIFIED ? pathLimit("maxBounces", 6, 2) : 2;
    static final int ROULETTE_START = UNIFIED ? depth("rouletteStart", REALTIME ? 2 : 3, 2, 65) : 3;
    static final boolean PATH_MEDIA = VOLUME_WALK || option("pathMedia", UNIFIED);
    static final int MAX_INTERFACES = PATH_MEDIA ? pathLimit("maxInterfaces", 16, 1) : 0;
    static final Grid GRID = Grid.valueOf(System.getProperty("prism.regir", UNIFIED ? "grid" : "off").toUpperCase(java.util.Locale.ROOT));
    static final boolean CELESTIAL = option("celestial", true);
    private static final float MOON_STRENGTH = number("moonStrength", .015f, 0, 1);
    private static final float MOON_RADIUS = number("moonRadiusDegrees", 1.25f, .1f, 10);
    static final boolean ATMOSPHERE = option("atmosphere", UNIFIED);
    static final boolean SPECTRAL = option("spectral", false);
    static final boolean MIPMAPS = option("rayCone", UNIFIED);
    static final boolean HASH_ALPHA = option("hashedAlpha", UNIFIED);
    // Static OMM states must agree with the base texel even at a distance.
    static final boolean COVERAGE_MIPS = HASH_ALPHA && MIPMAPS && !RayVariants.opacity() && option("coverageMips", true);
    static final boolean EON = option("eon", UNIFIED);
    static final boolean SKY = option("skySampling", UNIFIED);
    static final boolean GPU_LIGHT_TREE = option("gpuLightTree", UNIFIED);
    static final boolean PRODUCT = option("warpProduct", UNIFIED);
    static final boolean HALF = option("halfState", WAVEFRONT);
    static final boolean BILINEAR = option("bilinear", UNIFIED);
    static final boolean COLLABORATIVE = BILINEAR && option("collaborative", UNIFIED);
    static final boolean ADAPTIVE = option("adaptive", false);
    static final boolean NEURAL = option("neural", ADAPTIVE);
    static final boolean TWO_LEVEL = option("twoLevel", false);
    static final boolean AREA = option("area", false);
    static final boolean OPTICAL_MOTION = REALTIME && option("opticalMotion", true);
    static final boolean SSS = option("sss", true);
    static final boolean DI = option("di", true);
    static final boolean GI = option("gi", true);
    static final boolean PT = option("pt", true);
    static final boolean JOINT_PT = DI && PT && option("jointPT", true);
    static final boolean PERSIST = option("worldReservoirs", true);
    static final boolean SPATIAL = (DI || GI || PT) && option("spatial", true);
    static final boolean NEE_AT = option("neeAT", true);
    static final boolean F2_VCM = !VOLUME_WALK && option("f2Vcm", UNIFIED);
    static final boolean MCMC = option("mcmc", false);

    private static final Pattern INCLUDE = Pattern.compile("(?m)^\\h*#include\\h+\"(transport/[a-z0-9_-]+\\.glsl)\"\\h*$");

    private TransportSettings() {}

    private static int pathLimit(String name, int fallback, int min) {
        // Both volume walks advance locally, without a CPU dispatch
        // budget. Leave both path lengths to roulette unless explicitly capped.
        if (VOLUME_WALK && System.getProperty("prism." + name) == null) return Integer.MAX_VALUE;
        return depth(name, fallback, min, 64);
    }

    private static int depth(String name, int fallback, int min, int max) {
        String key = "prism." + name;
        int value = Integer.parseInt(System.getProperty(key, Integer.toString(fallback)));
        if (value < min || value > max)
            throw new IllegalArgumentException(key + " must be " + min + ".." + max);
        return value;
    }

    static boolean option(String name, boolean fallback) {
        String value = System.getProperty("prism." + name);
        if (value == null) return fallback;
        if ("true".equalsIgnoreCase(value)) return true;
        if ("false".equalsIgnoreCase(value)) return false;
        throw new IllegalArgumentException("prism." + name + " must be true or false");
    }

    private static float number(String name, float fallback, float min, float max) {
        float value = Float.parseFloat(System.getProperty("prism." + name, Float.toString(fallback)));
        if (!(value >= min && value <= max))
            throw new IllegalArgumentException("prism." + name + " must be in [" + min + ", " + max + "]");
        return value;
    }

    static String definitions() {
        var result = new StringBuilder();
        result.append("#define PRISM_MOON_STRENGTH ").append(MOON_STRENGTH).append('\n');
        result.append("#define PRISM_MOON_CAP ").append((float)(1 - Math.cos(Math.toRadians(MOON_RADIUS)))).append('\n');
        define(result, "PRISM_UNIFIED", UNIFIED);
        define(result, "PRISM_REFERENCE", REFERENCE);
        define(result, "PRISM_REALTIME", REALTIME);
        define(result, "PRISM_VOLUME_WALK", VOLUME_WALK);
        result.append("#define PRISM_MAX_BOUNCES ").append(MAX_BOUNCES).append('\n')
            .append("#define PRISM_ROULETTE_START ").append(ROULETTE_START).append('\n');
        if (PATH_MEDIA) result.append("#define PRISM_MAX_INTERFACES ").append(MAX_INTERFACES).append('\n');
        define(result, "PRISM_EXTENDED_GLASS", option("extendedGlass", UNIFIED));
        define(result, "PRISM_HASH_ALPHA", HASH_ALPHA);
        define(result, "PRISM_COVERAGE_MIPS", COVERAGE_MIPS);
        define(result, "PRISM_RAY_CONE", MIPMAPS);
        define(result, "PRISM_BILINEAR", BILINEAR);
        define(result, "PRISM_EON", EON);
        define(result, "PRISM_CLTC", EON && option("cltc", true));
        define(result, "PRISM_SOLID_ANGLE", option("solidAngle", UNIFIED));
        define(result, "PRISM_PRODUCT", PRODUCT && option("solidAngle", UNIFIED));
        define(result, "PRISM_SKY", SKY);
        define(result, "PRISM_ATMOSPHERE", ATMOSPHERE);
        define(result, "PRISM_SPECTRAL", SPECTRAL);
        define(result, "PRISM_HALF", HALF);
        return result.toString();
    }

    static String combinedDefinitions(boolean subgroup, boolean emitters) {
        var result = new StringBuilder("#define PRISM_COMBINED 1\n");
        define(result, "PRISM_GRID", GRID != Grid.OFF);
        define(result, "PRISM_ONION", GRID == Grid.ONION);
        if (SPATIAL) result.append("#define PRISM_SPATIAL 1\n#define SPATIAL_STRIDE ")
            .append(ReservoirLayout.SPATIAL_RECORDS).append('\n');
        define(result, "PRISM_DISOCCLUSION", SPATIAL && option("disocclusion", true));
        define(result, "PRISM_COLOR_TARGET", option("colorTarget", true));
        define(result, "PRISM_PERSIST", PERSIST);
        define(result, "PRISM_PG", option("guiding", true));
        define(result, "PRISM_JOINT_PT", JOINT_PT && emitters);
        define(result, "PRISM_MCMC", MCMC);
        define(result, "PRISM_ADAPTIVE", ADAPTIVE);
        if (ADAPTIVE) result.append("#define MAX_REUSE_FRAMES ")
            .append(Math.clamp(Integer.getInteger("prism.maxReuseFrames",8),0,255)).append("u\n");
        define(result, "PRISM_NEURAL", NEURAL);
        define(result, "PRISM_TWO_LEVEL", TWO_LEVEL);
        define(result, "PRISM_COLLABORATIVE", COLLABORATIVE && subgroup);
        define(result, "PRISM_SUBGROUP", subgroup);
        return result.toString();
    }

    static void define(StringBuilder result, String name, boolean enabled) {
        if (enabled) result.append("#define ").append(name).append(" 1\n");
    }

    // shaderc is called from an in-memory JAR. Only resolve bundled transport snippets.
    static String expand(String source) {
        return INCLUDE.matcher(source).replaceAll(match -> {
            try (var input = TransportSettings.class.getResourceAsStream("/" + match.group(1))) {
                if (input == null) throw new IOException("Missing " + match.group(1));
                return java.util.regex.Matcher.quoteReplacement(new String(input.readAllBytes(), StandardCharsets.UTF_8));
            } catch (IOException e) {
                throw new java.io.UncheckedIOException(e);
            }
        });
    }
}
