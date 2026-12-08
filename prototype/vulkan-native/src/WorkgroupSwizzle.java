package prism.primary;

/** Startup-only X-strip width selection for the native KHR ray-query compute pipeline. */
final class WorkgroupSwizzle {
    private WorkgroupSwizzle() {}

    static int requestedWidth() {
        return switch(System.getProperty("prism.swizzle.width","8")){
            case "0" -> 0;
            case "8" -> 8;
            case "16" -> 16;
            default -> throw new IllegalArgumentException("prism.swizzle.width must be 0, 8 or 16");
        };
    }

    static String shaderDefine(int width) {
        return width==0?"":"\n#define PRISM_SWIZZLE_WIDTH "+width;
    }
}
