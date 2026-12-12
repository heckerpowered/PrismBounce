package prism.primary;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.regex.Pattern;

/** Launch-time choices. A legacy launch retains the original standalone estimators. */
final class TransportSettings {
    enum Profile { LEGACY, UNIFIED, WAVEFRONT }
    enum Grid { OFF, GRID, ONION }

    static final Profile PROFILE = Profile.valueOf(System.getProperty("prism.transport", "legacy").toUpperCase(java.util.Locale.ROOT));
    static final boolean UNIFIED = PROFILE != Profile.LEGACY;
    static final boolean WAVEFRONT = PROFILE == Profile.WAVEFRONT;
    static final Grid GRID = Grid.valueOf(System.getProperty("prism.regir", UNIFIED ? "grid" : "off").toUpperCase(java.util.Locale.ROOT));
    static final boolean ATMOSPHERE = option("atmosphere", UNIFIED);
    static final boolean SPECTRAL = option("spectral", false);
    static final boolean MIPMAPS = option("rayCone", UNIFIED);
    static final boolean EON = option("eon", UNIFIED);
    static final boolean SKY = option("skySampling", UNIFIED);
    static final boolean PRODUCT = option("warpProduct", UNIFIED);
    static final boolean HALF = option("halfState", WAVEFRONT);
    static final boolean COLLABORATIVE = option("collaborative", UNIFIED);
    private static final Pattern INCLUDE = Pattern.compile("(?m)^\\h*#include\\h+\"(transport/[a-z0-9_-]+\\.glsl)\"\\h*$");

    private TransportSettings() {}

    static boolean option(String name, boolean fallback) {
        String value = System.getProperty("prism." + name);
        if (value == null) return fallback;
        if ("true".equalsIgnoreCase(value)) return true;
        if ("false".equalsIgnoreCase(value)) return false;
        throw new IllegalArgumentException("prism." + name + " must be true or false");
    }

    static String definitions() {
        var result = new StringBuilder();
        define(result, "PRISM_UNIFIED", UNIFIED);
        define(result, "PRISM_HASH_ALPHA", option("hashedAlpha", UNIFIED));
        define(result, "PRISM_RAY_CONE", MIPMAPS);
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
