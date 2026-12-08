package prism.primary;

/** Startup-only X-strip width selection for the native KHR ray-query compute pipeline. */
final class WorkgroupSwizzle {
    private WorkgroupSwizzle() {}

    static String shaderDefine(boolean eligible) {
        if(!eligible)return "";
        return switch(System.getProperty("prism.swizzle.width","0")){
            case "0" -> "";
            case "8" -> "\n#define PRISM_SWIZZLE_WIDTH 8";
            case "16" -> "\n#define PRISM_SWIZZLE_WIDTH 16";
            default -> throw new IllegalArgumentException("prism.swizzle.width must be 0, 8 or 16");
        };
    }
}
