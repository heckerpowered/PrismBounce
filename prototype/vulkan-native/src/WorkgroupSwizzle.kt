package prism.primary

/** Startup-only X-strip width selection for the native KHR ray-query compute pipeline. */
object WorkgroupSwizzle {
    @JvmStatic
    fun requestedWidth(): Int {
        return when (System.getProperty("prism.swizzle.width", "8")) {
            "0" -> 0
            "8" -> 8
            "16" -> 16
            else -> throw IllegalArgumentException("prism.swizzle.width must be 0, 8 or 16")
        }
    }

    @JvmStatic
    fun shaderDefine(width: Int): String =
        if (width == 0) "" else "\n#define PRISM_SWIZZLE_WIDTH " + width
}
