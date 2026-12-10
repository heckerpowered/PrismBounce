package prism.ultrafar.mixin;

import it.unimi.dsi.fastutil.longs.Long2IntOpenHashMap;
import it.unimi.dsi.fastutil.longs.LongOpenHashSet;
import net.minecraft.client.renderer.SectionOcclusionGraph;
import net.minecraft.client.renderer.ViewArea;
import net.minecraft.core.SectionPos;
import net.minecraft.world.level.ChunkPos;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
import prism.ultrafar.SectionAirColumns;

@Mixin(SectionOcclusionGraph.class)
abstract class EmptySections implements SectionAirColumns {
    @Shadow @Final private LongOpenHashSet loadedChunks;
    @Unique private final Long2IntOpenHashMap prismAirColumns = new Long2IntOpenHashMap();

    @Inject(method = "waitAndReset", at = @At("RETURN"))
    private void resetAirColumns(ViewArea area, CallbackInfo ci) {
        // The occlusion graph keeps its loaded/empty sets when the view radius changes.
        if (area == null) prismAirColumns.clear();
    }

    @Inject(method = "updateEmptySections", at = @At("RETURN"))
    private void recordAirChanges(LongOpenHashSet added, LongOpenHashSet removed, CallbackInfo ci) {
        prismUpdateAir(added, true);
        prismUpdateAir(removed, false);
    }

    @Unique
    private void prismUpdateAir(LongOpenHashSet sections, boolean empty) {
        var it = sections.iterator();
        while (it.hasNext()) {
            long section = it.nextLong();
            int bit = SectionPos.y(section) + 4;
            if (bit < 0 || bit >= 24) continue;
            long chunk = ChunkPos.fromSectionNode(section);
            int value = prismAirColumns.get(chunk);
            value = empty ? value | (1 << bit) : value & ~(1 << bit);
            if (value == 0) prismAirColumns.remove(chunk);
            else prismAirColumns.put(chunk, value);
        }
    }

    @Override public int prismEmptyMask(int sectionX, int sectionZ) {
        long chunk = ChunkPos.pack(sectionX, sectionZ);
        return loadedChunks.contains(chunk) ? prismAirColumns.get(chunk) : 0;
    }
}
