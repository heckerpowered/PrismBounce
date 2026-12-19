package prism.primary

import net.minecraft.client.Camera
import net.minecraft.client.renderer.state.level.LevelRenderState
import net.minecraft.world.attribute.EnvironmentAttributes
import net.minecraft.world.level.MoonPhase
import net.minecraft.world.level.dimension.DimensionType

/**
 * The apparent orbits and lunar phase of one displayed frame. Cloud coverage belongs to the ray
 * through the cloud layer and never changes this state.
 */
@JvmRecord
data class CelestialLighting(val sunRadians: Float, val moonRadians: Float, val phase: MoonPhase?) {
    // One unsigned turn per half word. Both axes survive F2's camera copy.
    fun packedAngles(): Int = turn(sunRadians) or (turn(moonRadians) shl 16)

    // Zero selects the fixed capture sun. Values 1..8 follow MoonPhase.index().
    fun phaseCode(): Int = if (phase == null) 0 else phase.index() + 1

    fun resetReason(previous: CelestialLighting): String? {
        if (phase !== previous.phase) return "moon-phase"
        if (jumped(sunRadians, previous.sunRadians) || jumped(moonRadians, previous.moonRadians))
            return "celestial-jump"
        return null
    }

    companion object {
        private val FIXED: CelestialLighting = CelestialLighting(0f, 0f, null)
        private val OVERRIDE: MoonPhase? = phaseOverride()

        private fun phaseOverride(): MoonPhase? {
            val key = System.getProperty("prism.moonPhase", "auto")
            if ("auto".equals(key, ignoreCase = true)) return null
            for (phase in MoonPhase.values()) {
                if (phase.getSerializedName().equals(key, ignoreCase = true)) return phase
            }
            throw IllegalArgumentException(
                "Unknown prism.moonPhase '" + key + "', use auto or a Minecraft moon phase name"
            )
        }

        @JvmStatic
        fun capture(
            frame: LevelRenderState,
            camera: Camera,
            dimension: DimensionType,
            skyScale: Float,
        ): CelestialLighting {
            if (
                !TransportSettings.CELESTIAL ||
                    skyScale <= 0 ||
                    dimension.skybox() != DimensionType.Skybox.OVERWORLD
            )
                return FIXED
            val sky = frame.skyRenderState
            if (
                sky.skybox == DimensionType.Skybox.OVERWORLD &&
                    (sky.moonPhase as MoonPhase?) != null
            )
                return CelestialLighting(
                    sky.sunAngle,
                    sky.moonAngle,
                    if (OVERRIDE == null) sky.moonPhase else OVERRIDE,
                )
            // Vanilla can omit sky extraction when the camera is submerged.
            // Use the same interpolated attributes as SkyRenderer in that case.
            val probe = camera.attributeProbe()
            val partial = frame.worldPartialTicks
            val sun = probe.getValue(EnvironmentAttributes.SUN_ANGLE, partial)
            val moon = probe.getValue(EnvironmentAttributes.MOON_ANGLE, partial)
            val phase =
                if (OVERRIDE == null) probe.getValue(EnvironmentAttributes.MOON_PHASE, partial)
                else OVERRIDE
            return CelestialLighting(
                (Math.toRadians(sun.toDouble())).toFloat(),
                (Math.toRadians(moon.toDouble())).toFloat(),
                phase,
            )
        }

        private fun turn(radians: Float): Int =
            (Math.round(radians * (65536.0 / (2 * Math.PI)))).toInt() and 0xffff

        private fun jumped(current: Float, previous: Float): Boolean {
            // Ignore angle wrap and continuous motion. Flush the lighting history
            // on time skips and when a disk center crosses the horizon.
            return Math.abs(Math.IEEEremainder((current - previous).toDouble(), 2 * Math.PI)) >
                Math.toRadians(1.0) ||
                (Math.cos(current.toDouble()) > 0) != (Math.cos(previous.toDouble()) > 0)
        }
    }
}
