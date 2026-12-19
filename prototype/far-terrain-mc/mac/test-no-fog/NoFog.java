package prism.fartest;

import net.fabricmc.api.ClientModInitializer;
import net.minecraft.client.renderer.fog.FogRenderer;

/** Use the vanilla clear-fog uniform for a single terrain-test client session. */
public final class NoFog implements ClientModInitializer {
    @Override public void onInitializeClient() {
        if (!Boolean.getBoolean("prism.far.testNoFog")) return;
        // Vanilla returns the new enabled state after toggling.
        if (FogRenderer.toggleFog()) FogRenderer.toggleFog();
        System.out.println("FAR_REFERENCE_FOG_DISABLED");
    }
}
