package prism.primary

/** Photopic core, corneal scatter and broad tail from Spencer et al. §3.2. */
object FogGlowKernel {
    /** Largest displacement that can fit inside the existing linear-convolution padding. */
    const val FFT_PADDING: Int = 60
    const val SCALE: Float = 0.5f
    const val INTENSITY: Float = 1.0f
    @JvmField val RADIUS_PIXELS: Int = (FFT_PADDING * SCALE).toInt()

    private const val REFERENCE_VERTICAL_SPAN_DEGREES: Double = 45.0

    @JvmStatic
    fun degreesPerPixel(rasterHeight: Int): Float =
        (REFERENCE_VERTICAL_SPAN_DEGREES / (rasterHeight * SCALE)).toFloat()

    @JvmStatic
    fun inverseMass(degreesPerPixel: Float): Float {
        var mass = 0.0
        val radius = RADIUS_PIXELS
        for (y in -radius..radius) {
            for (x in -radius..radius) {
                val r2 = x * x + y * y
                if (r2 <= radius * radius) {
                    mass += opticalResponse(Math.sqrt(r2.toDouble()) * degreesPerPixel)
                }
            }
        }
        return (1.0 / mass).toFloat()
    }

    @JvmStatic
    fun opticalResponse(angleDegrees: Double): Double {
        val coreCoordinate = 50.0 * angleDegrees
        val falloff = 1.0 / (angleDegrees + 0.02)
        return 1_002_240.0 * Math.exp(-coreCoordinate * coreCoordinate) +
            falloff * falloff * (9.98706 + 9.99498 * falloff)
    }
}
