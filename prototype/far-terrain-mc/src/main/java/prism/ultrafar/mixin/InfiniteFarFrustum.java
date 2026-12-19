package prism.ultrafar.mixin;

import net.minecraft.client.renderer.culling.Frustum;
import org.joml.FrustumIntersection;
import org.joml.Matrix4fc;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Redirect;

/** AABB and point half-space tests also work with unnormalized plane equations. */
@Mixin(Frustum.class)
abstract class InfiniteFarFrustum {
    @Redirect(method = {"calculateFrustum", "set"}, at = @At(value = "INVOKE", target = "Lorg/joml/FrustumIntersection;set(Lorg/joml/Matrix4fc;)Lorg/joml/FrustumIntersection;"))
    private FrustumIntersection buildPlanes(FrustumIntersection planes, Matrix4fc clip) {
        // Vanilla builds a forward-Z frustum for culling. Render projections can
        // also use reversed Z. Both constant, positive planes accept every AABB.
        boolean farPlus = clip.m03() == -clip.m02() && clip.m13() == -clip.m12() && clip.m23() == -clip.m22() && clip.m33() + clip.m32() > 0;
        boolean farMinus = clip.m03() == clip.m02() && clip.m13() == clip.m12() && clip.m23() == clip.m22() && clip.m33() - clip.m32() > 0;
        return planes.set(clip, !(farPlus || farMinus));
    }
}
