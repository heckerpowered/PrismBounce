package prism.ultrafar.mixin;

import net.minecraft.client.renderer.GameRenderer;
import net.minecraft.client.renderer.chunk.ChunkSectionLayerGroup;
import net.minecraft.client.renderer.chunk.ChunkSectionsToRender;
import com.mojang.renderpearl.api.commands.RenderPass;
import com.mojang.renderpearl.api.textures.GpuSampler;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import org.joml.Matrix4f;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.*;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
import prism.ultrafar.ProjectionFeedback;

@Mixin(GameRenderer.class)
abstract class FeedbackProjection {
    @ModifyArg(method="renderLevel", at=@At(value="INVOKE", target="Lnet/minecraft/client/renderer/ProjectionMatrixBuffer;getBuffer(Lorg/joml/Matrix4f;)Lcom/mojang/renderpearl/api/buffers/GpuBufferSlice;"), index=0)
    private Matrix4f sampleProjection(Matrix4f projection) { return ProjectionFeedback.projection(projection); }
}

@Mixin(ChunkSectionsToRender.class)
abstract class FeedbackReadback {
    @Inject(method="renderGroup", at=@At("RETURN"))
    private void readOpaque(ChunkSectionLayerGroup group, RenderPass pass, GpuSampler sampler, GpuTextureView atlas, boolean wire, CallbackInfo ci) {
        if (group == ChunkSectionLayerGroup.OPAQUE && !wire) ProjectionFeedback.readOpaque();
    }
}
