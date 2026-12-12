package prism.primary;

import net.minecraft.client.Camera;
import net.minecraft.client.renderer.state.level.LevelRenderState;
import net.minecraft.world.attribute.EnvironmentAttributes;
import net.minecraft.world.level.MoonPhase;
import net.minecraft.world.level.dimension.DimensionType;

/** The apparent orbits and lunar phase of one displayed frame. Cloud coverage
 * belongs to the ray through the cloud layer and never changes this state. */
record CelestialLighting(float sunRadians, float moonRadians, MoonPhase phase) {
    private static final CelestialLighting FIXED = new CelestialLighting(0, 0, null);
    private static final MoonPhase OVERRIDE = phaseOverride();

    private static MoonPhase phaseOverride() {
        String key = System.getProperty("prism.moonPhase", "auto");
        if ("auto".equalsIgnoreCase(key)) return null;
        for (MoonPhase phase : MoonPhase.values()) {
            if (phase.getSerializedName().equalsIgnoreCase(key)) return phase;
        }
        throw new IllegalArgumentException("Unknown prism.moonPhase '" + key + "', use auto or a Minecraft moon phase name");
    }

    static CelestialLighting capture(LevelRenderState frame, Camera camera, DimensionType dimension, float skyScale) {
        if (!TransportSettings.CELESTIAL || skyScale <= 0 || dimension.skybox() != DimensionType.Skybox.OVERWORLD)
            return FIXED;
        var sky = frame.skyRenderState;
        if (sky.skybox == DimensionType.Skybox.OVERWORLD && sky.moonPhase != null)
            return new CelestialLighting(sky.sunAngle, sky.moonAngle, OVERRIDE == null ? sky.moonPhase : OVERRIDE);

        // Vanilla can omit sky extraction when the camera is submerged.
        // Use the same interpolated attributes as SkyRenderer in that case.
        var probe = camera.attributeProbe();
        float partial = frame.worldPartialTicks;
        float sun = probe.getValue(EnvironmentAttributes.SUN_ANGLE, partial);
        float moon = probe.getValue(EnvironmentAttributes.MOON_ANGLE, partial);
        var phase = OVERRIDE == null ? probe.getValue(EnvironmentAttributes.MOON_PHASE, partial) : OVERRIDE;
        return new CelestialLighting((float)Math.toRadians(sun), (float)Math.toRadians(moon), phase);
    }

    // One unsigned turn per half word. Both axes survive F2's camera copy.
    int packedAngles() {
        return turn(sunRadians) | (turn(moonRadians) << 16);
    }

    private static int turn(float radians) {
        return (int)Math.round(radians * (65536.0 / (2 * Math.PI))) & 0xffff;
    }

    // Zero selects the fixed capture sun. Values 1..8 follow MoonPhase.index().
    int phaseCode() { return phase == null ? 0 : phase.index() + 1; }

    String resetReason(CelestialLighting previous) {
        if (phase != previous.phase) return "moon-phase";
        if (jumped(sunRadians, previous.sunRadians) || jumped(moonRadians, previous.moonRadians))
            return "celestial-jump";
        return null;
    }

    private static boolean jumped(float current, float previous) {
        // Ignore angle wrap and continuous motion. Flush the lighting history
        // on time skips and when a disk center crosses the horizon.
        return Math.abs(Math.IEEEremainder(current - previous, 2 * Math.PI)) > Math.toRadians(1)
            || (Math.cos(current) > 0) != (Math.cos(previous) > 0);
    }
}
