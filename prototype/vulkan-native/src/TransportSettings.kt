package prism.primary

import java.io.IOException
import java.nio.charset.StandardCharsets
import java.util.regex.Pattern

/** Launch-time choices. A legacy launch retains the original standalone estimators. */
object TransportSettings {
    enum class Profile {
        LEGACY,
        UNIFIED,
        WAVEFRONT,
        REALTIME,
        REFERENCE,
    }

    enum class Grid {
        OFF,
        GRID,
        ONION,
    }

    @JvmField
    val PROFILE: Profile =
        Profile.valueOf(
            System.getProperty("prism.transport", "legacy").uppercase(java.util.Locale.ROOT)
        )
    @JvmField val UNIFIED: Boolean = PROFILE != Profile.LEGACY
    @JvmField val WAVEFRONT: Boolean = PROFILE == Profile.WAVEFRONT
    @JvmField val REFERENCE: Boolean = PROFILE == Profile.REFERENCE
    @JvmField val REALTIME: Boolean = PROFILE == Profile.REALTIME
    @JvmField val VOLUME_WALK: Boolean = REALTIME || REFERENCE
    @JvmField val ACCUMULATE: Boolean = VOLUME_WALK && option("accumulate", REFERENCE)
    // Combined GI and its conditional replays start at the first secondary hit.
    @JvmField val MAX_BOUNCES: Int = if (UNIFIED) pathLimit("maxBounces", 6, 2) else 2
    @JvmField
    val ROULETTE_START: Int =
        if (UNIFIED) depth("rouletteStart", if (REALTIME) 2 else 3, 2, 65) else 3
    // The short-path kernel handles glass directly and has no camera-medium pass.
    private val sceneRealtime = !UNIFIED && System.getProperty("prism.restir") == "realtime"
    @JvmField
    val PATH_MEDIA: Boolean = !sceneRealtime && (VOLUME_WALK || option("pathMedia", UNIFIED))
    @JvmField val MAX_INTERFACES: Int = if (PATH_MEDIA) pathLimit("maxInterfaces", 16, 1) else 0
    @JvmField
    val GRID: Grid =
        Grid.valueOf(
            System.getProperty("prism.regir", if (UNIFIED) "grid" else "off")
                .uppercase(java.util.Locale.ROOT)
        )
    @JvmField val CELESTIAL: Boolean = option("celestial", true)

    private val MOON_STRENGTH: Float = number("moonStrength", 0.015f, 0f, 1f)
    private val MOON_RADIUS: Float = number("moonRadiusDegrees", 1.25f, 0.1f, 10f)
    @JvmField val ATMOSPHERE: Boolean = option("atmosphere", UNIFIED)
    @JvmField val SPECTRAL: Boolean = option("spectral", false)
    @JvmField val MIPMAPS: Boolean = option("rayCone", UNIFIED)
    @JvmField val HASH_ALPHA: Boolean = option("hashedAlpha", UNIFIED)
    // Static OMM states must agree with the base texel even at a distance.
    @JvmField
    val COVERAGE_MIPS: Boolean =
        HASH_ALPHA && MIPMAPS && !RayVariants.opacity() && option("coverageMips", true)
    @JvmField val EON: Boolean = option("eon", UNIFIED)
    @JvmField val SKY: Boolean = option("skySampling", UNIFIED)
    @JvmField val GPU_LIGHT_TREE: Boolean = option("gpuLightTree", UNIFIED)
    @JvmField val PRODUCT: Boolean = option("warpProduct", UNIFIED)
    @JvmField val HALF: Boolean = option("halfState", WAVEFRONT)
    @JvmField val BILINEAR: Boolean = option("bilinear", UNIFIED)
    @JvmField val COLLABORATIVE: Boolean = BILINEAR && option("collaborative", UNIFIED)
    @JvmField val ADAPTIVE: Boolean = option("adaptive", false)
    @JvmField val NEURAL: Boolean = option("neural", ADAPTIVE)
    @JvmField val TWO_LEVEL: Boolean = option("twoLevel", false)
    @JvmField val AREA: Boolean = option("area", false)
    @JvmField val OPTICAL_MOTION: Boolean = REALTIME && option("opticalMotion", true)
    @JvmField val SSS: Boolean = option("sss", true)
    @JvmField val DI: Boolean = option("di", true)
    @JvmField val GI: Boolean = option("gi", true)
    @JvmField val PT: Boolean = option("pt", true)
    @JvmField val JOINT_PT: Boolean = DI && PT && option("jointPT", true)
    @JvmField val PERSIST: Boolean = option("worldReservoirs", true)
    @JvmField val SPATIAL: Boolean = (DI || GI || PT) && option("spatial", true)
    @JvmField val NEE_AT: Boolean = option("neeAT", true)
    @JvmField val F2_VCM: Boolean = !VOLUME_WALK && option("f2Vcm", UNIFIED)
    @JvmField val MCMC: Boolean = option("mcmc", false)

    private val INCLUDE: Pattern =
        Pattern.compile("(?m)^\\h*#include\\h+\"(transport/[a-z0-9_-]+\\.glsl)\"\\h*\$")

    private fun pathLimit(name: String, fallback: Int, min: Int): Int {
        // Both volume walks advance locally, without a CPU dispatch
        // budget. Leave both path lengths to roulette unless explicitly capped.
        if (VOLUME_WALK && System.getProperty("prism." + name) == null) return Integer.MAX_VALUE
        return depth(name, fallback, min, 64)
    }

    private fun depth(name: String, fallback: Int, min: Int, max: Int): Int {
        val key = "prism." + name
        val value = Integer.parseInt(System.getProperty(key, Integer.toString(fallback)))
        if (value < min || value > max)
            throw IllegalArgumentException(key + " must be " + min + ".." + max)
        return value
    }

    @JvmStatic
    fun option(name: String, fallback: Boolean): Boolean {
        val value = System.getProperty("prism." + name)
        if (value == null) return fallback
        if ("true".equals(value, ignoreCase = true)) return true
        if ("false".equals(value, ignoreCase = true)) return false
        throw IllegalArgumentException("prism." + name + " must be true or false")
    }

    private fun number(name: String, fallback: Float, min: Float, max: Float): Float {
        val value =
            java.lang.Float.parseFloat(
                System.getProperty("prism." + name, java.lang.Float.toString(fallback))
            )
        if (!(value >= min && value <= max))
            throw IllegalArgumentException(
                "prism." + name + " must be in [" + min + ", " + max + "]"
            )
        return value
    }

    @JvmStatic
    fun definitions(): String {
        val result = StringBuilder()
        result.append("#define PRISM_MOON_STRENGTH ").append(MOON_STRENGTH).append('\n')
        result
            .append("#define PRISM_MOON_CAP ")
            .append((1 - Math.cos(Math.toRadians(MOON_RADIUS.toDouble()))).toFloat())
            .append('\n')
        define(result, "PRISM_UNIFIED", UNIFIED)
        define(result, "PRISM_REFERENCE", REFERENCE)
        define(result, "PRISM_REALTIME", REALTIME)
        define(result, "PRISM_VOLUME_WALK", VOLUME_WALK)
        result
            .append("#define PRISM_MAX_BOUNCES ")
            .append(MAX_BOUNCES)
            .append('\n')
            .append("#define PRISM_ROULETTE_START ")
            .append(ROULETTE_START)
            .append('\n')
        if (PATH_MEDIA) {
            result.append("#define PRISM_MAX_INTERFACES ").append(MAX_INTERFACES).append('\n')
        }
        define(result, "PRISM_EXTENDED_GLASS", option("extendedGlass", UNIFIED))
        define(result, "PRISM_HASH_ALPHA", HASH_ALPHA)
        define(result, "PRISM_COVERAGE_MIPS", COVERAGE_MIPS)
        define(result, "PRISM_RAY_CONE", MIPMAPS)
        define(result, "PRISM_BILINEAR", BILINEAR)
        define(result, "PRISM_EON", EON)
        define(result, "PRISM_CLTC", EON && option("cltc", true))
        define(result, "PRISM_SOLID_ANGLE", option("solidAngle", UNIFIED))
        define(result, "PRISM_PRODUCT", PRODUCT && option("solidAngle", UNIFIED))
        define(result, "PRISM_SKY", SKY)
        define(result, "PRISM_ATMOSPHERE", ATMOSPHERE)
        define(result, "PRISM_SPECTRAL", SPECTRAL)
        define(result, "PRISM_HALF", HALF)
        return result.toString()
    }

    @JvmStatic
    fun combinedDefinitions(subgroup: Boolean, emitters: Boolean): String {
        val result = StringBuilder("#define PRISM_COMBINED 1\n")
        define(result, "PRISM_GRID", GRID != Grid.OFF)
        define(result, "PRISM_ONION", GRID == Grid.ONION)
        if (SPATIAL) {
            result
                .append("#define PRISM_SPATIAL 1\n#define SPATIAL_STRIDE ")
                .append(ReservoirLayout.SPATIAL_RECORDS)
                .append('\n')
        }
        define(result, "PRISM_DISOCCLUSION", SPATIAL && option("disocclusion", true))
        define(result, "PRISM_COLOR_TARGET", option("colorTarget", true))
        define(result, "PRISM_PERSIST", PERSIST)
        define(result, "PRISM_PG", option("guiding", true))
        define(result, "PRISM_JOINT_PT", JOINT_PT && emitters)
        define(result, "PRISM_MCMC", MCMC)
        define(result, "PRISM_ADAPTIVE", ADAPTIVE)
        if (ADAPTIVE) {
            result
                .append("#define MAX_REUSE_FRAMES ")
                .append(Math.clamp(Integer.getInteger("prism.maxReuseFrames", 8).toLong(), 0, 255))
                .append("u\n")
        }
        define(result, "PRISM_NEURAL", NEURAL)
        define(result, "PRISM_TWO_LEVEL", TWO_LEVEL)
        define(result, "PRISM_COLLABORATIVE", COLLABORATIVE && subgroup)
        define(result, "PRISM_SUBGROUP", subgroup)
        return result.toString()
    }

    @JvmStatic
    fun define(result: StringBuilder, name: String, enabled: Boolean) {
        if (enabled) {
            result.append("#define ").append(name).append(" 1\n")
        }
    }

    // shaderc is called from an in-memory JAR. Only resolve bundled transport snippets.
    @JvmStatic
    fun expand(source: String): String {
        return INCLUDE.matcher(source)
            .replaceAll({ match ->
                try {
                    TransportSettings::class.java.getResourceAsStream("/" + match.group(1)).use {
                        input ->
                        if (input == null) throw IOException("Missing " + match.group(1))
                        java.util.regex.Matcher.quoteReplacement(
                            String(input.readAllBytes(), StandardCharsets.UTF_8)
                        )
                    }
                } catch (e: IOException) {
                    throw java.io.UncheckedIOException(e)
                }
            })
    }
}
