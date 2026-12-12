package prism.primary;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.HexFormat;
import java.util.Map;
import java.util.regex.Pattern;

final class SharcSources {
    static final String SDK_REVISION = "4e21b585c33c83d723ca9a1e11bbb1090d145793";
    static final int ADDRESS_BINDING = 15;
    private static final Map<String, String> HEADER_HASHES = Map.of(
        "HashGridCommon.h", "74585a8af1eee32c90c9f56ef0db5d50ca8929ac4d1fbc093ea8664957b02334",
        "HashGridTypes.h", "f5a04ff7f7a511cb8ccd7150fdf39e689f10afa4c0c355982ef52f6859e9340f",
        "SharcCommon.h", "097e5238a3c3a3360d1e8685b56189a75b5c663dbdcc74383d5384c61b936a76",
        "SharcGlslHelpers.h", "a2498aabe6137f9b528907432d16c14ceddf5941c3cc059cb4c4bc74957d09dc",
        "SharcTypes.h", "cde3f200e4e84f029968dffd9eede5228f2ae0b0bbc166d2babb1aa88dc044b3");
    private static final Pattern INCLUDE = Pattern.compile("(?m)^\\h*#include\\h+\"([^\"]+)\"\\h*$");
    private static final String EXTENSIONS = """
        #extension GL_EXT_buffer_reference : require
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
        """;

    record Programs(String update, String resolve) {}

    static String load(org.lwjgl.vulkan.VkDevice device) {
        if (!Boolean.getBoolean("prism.sharc")) return null;
        String sdk = System.getProperty("prism.sharc.sdk");
        if (sdk == null || sdk.isBlank()) {
            System.out.println("PRISM_SHARC_DISABLED reason=missing-external-SDK; set -Dprism.sharc.sdk");
            return null;
        }
        if (!SharcDeviceFeatures.enabled(device)) {
            System.out.println("PRISM_SHARC_DISABLED reason=unavailable-device-features");
            return null;
        }
        try {
            return headers(Path.of(sdk));
        } catch (IOException | IllegalArgumentException failure) {
            System.out.printf("PRISM_SHARC_DISABLED reason=%s%n", failure.getMessage());
            return null;
        }
    }

    private static String headers(Path sdk) throws IOException {
        var includes = new java.util.HashMap<String, String>();
        for (var entry : HEADER_HASHES.entrySet()) {
            String contents = normalize(Files.readString(sdk.resolve("include").resolve(entry.getKey())));
            if (!sha256(contents).equals(entry.getValue())) throw new IOException("SDK header differs from pinned version: " + entry.getKey());
            includes.put(entry.getKey(), contents);
        }
        return expand(EXTENSIONS, includes, 0);
    }

    private static final String HOOK = "// PRISM_CACHE_DECLARATIONS";
    private static final String TRAINING_END = "// PRISM_CACHE_TRAINING_END";

    static Programs assemble(String source,String sdk) throws IOException {
        int end=source.indexOf(HOOK);
        if(end<0)throw new IOException("Missing SHaRC scene hook");
        int trainingEnd=source.indexOf(TRAINING_END,end);
        if(trainingEnd<0)throw new IOException("Missing SHaRC path hook");
        String common=source.substring(source.indexOf('\n')+1,end)+"\n"+resource("/sharc/world-cache.glsl")+"\n";
        // SHARC_UPDATE selects the SDK's writer API. The ordinary path code
        // following it must still apply throughput along a refracted suffix.
        String update="#define SHARC_UPDATE 1\n"+sdk+"\n#undef SHARC_UPDATE\n#define PRISM_RGB_TRAINING 1\n";
        String prefix=source.substring(0,source.indexOf('\n')+1);
        return new Programs(
            prefix+update+common+source.substring(end,trainingEnd)+resource("/sharc/train.glsl"),
            prefix+sdk+"\n"+common+resource("/sharc/resolve.glsl"));
    }

    static String query(String source,String sdk) throws IOException {
        int first=source.indexOf('\n')+1;
        return source.substring(0,first)+"#define SHARC_QUERY 1\n"+sdk+"\n"+
            source.substring(first).replace(HOOK,resource("/sharc/world-cache.glsl"));
    }

    private static String expand(String text, Map<String, String> includes, int level) throws IOException {
        if (level > 12) throw new IOException("unexpected recursive SDK include");
        var matcher = INCLUDE.matcher(text);
        StringBuilder result = new StringBuilder();
        int previous = 0;
        while (matcher.find()) {
            result.append(text, previous, matcher.start()).append('\n');
            String header = includes.get(matcher.group(1));
            if (header == null) throw new IOException("unknown SDK header " + matcher.group(1));
            result.append(expand(header, includes, level + 1)).append('\n');
            previous = matcher.end();
        }
        return result.append(text, previous, text.length()).toString();
    }

    private static String resource(String name) throws IOException {
        try (var in = SharcSources.class.getResourceAsStream(name)) {
            if (in == null) throw new IOException("missing PrismBounce SHaRC integration resource " + name);
            return normalize(new String(in.readAllBytes(), StandardCharsets.UTF_8));
        }
    }
    private static String normalize(String source) { return source.replace("\r\n", "\n"); }
    private static String sha256(String text) {
        try {
            return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256")
                .digest(text.getBytes(StandardCharsets.UTF_8)));
        } catch (NoSuchAlgorithmException impossible) {
            throw new AssertionError(impossible);
        }
    }
}
