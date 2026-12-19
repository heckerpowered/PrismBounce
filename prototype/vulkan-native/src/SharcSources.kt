package prism.primary

import java.io.IOException
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.Path
import java.security.MessageDigest
import java.security.NoSuchAlgorithmException
import java.util.HexFormat
import java.util.regex.Pattern

object SharcSources {
    const val SDK_REVISION: String = "4e21b585c33c83d723ca9a1e11bbb1090d145793"
    const val ADDRESS_BINDING: Int = 15
    private val HEADER_HASHES: Map<String, String> =
        java.util.Map.of(
            "HashGridCommon.h",
            "74585a8af1eee32c90c9f56ef0db5d50ca8929ac4d1fbc093ea8664957b02334",
            "HashGridTypes.h",
            "f5a04ff7f7a511cb8ccd7150fdf39e689f10afa4c0c355982ef52f6859e9340f",
            "SharcCommon.h",
            "097e5238a3c3a3360d1e8685b56189a75b5c663dbdcc74383d5384c61b936a76",
            "SharcGlslHelpers.h",
            "a2498aabe6137f9b528907432d16c14ceddf5941c3cc059cb4c4bc74957d09dc",
            "SharcTypes.h",
            "cde3f200e4e84f029968dffd9eede5228f2ae0b0bbc166d2babb1aa88dc044b3",
        )
    private val INCLUDE: Pattern = Pattern.compile("(?m)^\\h*#include\\h+\"([^\"]+)\"\\h*\$")
    private const val EXTENSIONS =
        """#extension GL_EXT_buffer_reference : require
#extension GL_EXT_shader_explicit_arithmetic_types_int64 : require
#extension GL_EXT_shader_explicit_arithmetic_types_float16 : require
#extension GL_EXT_shader_atomic_int64 : require
#extension GL_KHR_shader_subgroup_ballot : require
#extension GL_EXT_shader_16bit_storage : require
#extension GL_EXT_control_flow_attributes : require
#define SHARC_ENABLE_GLSL 1
#define SHARC_ENABLE_CACHE_RESAMPLING 0
#define SHARC_SAMPLE_NUM_THRESHOLD 7
#define SHARC_BLEND_ADJACENT_LEVELS 0
#define SHARC_SEPARATE_EMISSIVE 0
#include "SharcGlslHelpers.h"
#include "SharcCommon.h"
"""

    @JvmRecord data class Programs(val update: String, val resolve: String)

    @JvmStatic
    fun load(device: org.lwjgl.vulkan.VkDevice): String? {
        if (!java.lang.Boolean.getBoolean("prism.sharc")) return null
        val sdk = System.getProperty("prism.sharc.sdk")
        if (sdk == null || sdk.isBlank()) {
            System.out.println(
                "PRISM_SHARC_DISABLED reason=missing-external-SDK; set -Dprism.sharc.sdk"
            )
            return null
        }
        if (!SharcDeviceFeatures.enabled(device)) {
            System.out.println("PRISM_SHARC_DISABLED reason=unavailable-device-features")
            return null
        }
        try {
            return headers(Path.of(sdk))
        } catch (failure: Throwable) {
            if (failure !is IOException && failure !is IllegalArgumentException) throw failure
            System.out.printf("PRISM_SHARC_DISABLED reason=%s%n", failure.message)
            return null
        }
    }

    @Throws(IOException::class)
    private fun headers(sdk: Path): String {
        val includes = HashMap<String, String>()
        for (entry in HEADER_HASHES.entries) {
            val contents = normalize(Files.readString(sdk.resolve("include").resolve(entry.key)))
            if (!sha256(contents).equals(entry.value))
                throw IOException("SDK header differs from pinned version: " + entry.key)
            includes.put(entry.key, contents)
        }
        return expand(EXTENSIONS, includes, 0)
    }

    private const val HOOK: String = "// PRISM_CACHE_DECLARATIONS"
    private const val TRAINING_END: String = "// PRISM_CACHE_TRAINING_END"

    @Throws(IOException::class)
    @JvmStatic
    fun assemble(source: String, sdk: String?): Programs {
        val end = source.indexOf(HOOK)
        if (end < 0) throw IOException("Missing SHaRC scene hook")
        val trainingEnd = source.indexOf(TRAINING_END, end)
        if (trainingEnd < 0) throw IOException("Missing SHaRC path hook")
        val common =
            source.substring(source.indexOf('\n') + 1, end) +
                "\n" +
                resource("/sharc/world-cache.glsl") +
                "\n"
        // SHARC_UPDATE selects the SDK's writer API. The ordinary path code
        // following it must still apply throughput along a refracted suffix.
        val update =
            "#define SHARC_UPDATE 1\n" +
                sdk +
                "\n#undef SHARC_UPDATE\n#define PRISM_RGB_TRAINING 1\n"
        val prefix = source.substring(0, source.indexOf('\n') + 1)
        return Programs(
            prefix +
                update +
                common +
                source.substring(end, trainingEnd) +
                resource("/sharc/train.glsl"),
            prefix + sdk + "\n" + common + resource("/sharc/resolve.glsl"),
        )
    }

    @Throws(IOException::class)
    @JvmStatic
    fun query(source: String, sdk: String?): String {
        val first = source.indexOf('\n') + 1
        return source.substring(0, first) +
            "#define SHARC_QUERY 1\n" +
            sdk +
            "\n" +
            source.substring(first).replace(HOOK, resource("/sharc/world-cache.glsl"))
    }

    @Throws(IOException::class)
    private fun expand(text: String, includes: MutableMap<String, String>, level: Int): String {
        if (level > 12) throw IOException("unexpected recursive SDK include")
        val matcher = INCLUDE.matcher(text)
        val result = StringBuilder()
        var previous = 0
        while (matcher.find()) {
            result.append(text, previous, matcher.start()).append('\n')
            val header = includes.get(matcher.group(1))
            if (header == null) throw IOException("unknown SDK header " + matcher.group(1))
            result.append(expand(header, includes, level + 1)).append('\n')
            previous = matcher.end()
        }
        return result.append(text, previous, text.length).toString()
    }

    @Throws(IOException::class)
    private fun resource(name: String): String {
        SharcSources::class.java.getResourceAsStream(name).use { `in` ->
            if (`in` == null)
                throw IOException("missing PrismBounce SHaRC integration resource " + name)
            return normalize(String(`in`.readAllBytes(), StandardCharsets.UTF_8))
        }
    }

    private fun normalize(source: String): String = source.replace("\r\n", "\n")

    private fun sha256(text: String): String {
        try {
            return HexFormat.of()
                .formatHex(
                    MessageDigest.getInstance("SHA-256")
                        .digest(text.toByteArray(StandardCharsets.UTF_8))
                )
        } catch (impossible: NoSuchAlgorithmException) {
            throw AssertionError(impossible)
        }
    }
}
