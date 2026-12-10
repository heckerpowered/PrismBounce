package prism.ultrafar;

import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.renderpearl.api.buffers.GpuBuffer;
import com.mojang.renderpearl.api.commands.CommandEncoder;
import java.util.Arrays;
import java.util.List;
import net.minecraft.client.renderer.DynamicGpuData.ChunkSectionInfo;
import net.minecraft.client.renderer.LevelRenderer;
import net.minecraft.client.renderer.chunk.CompiledSectionMesh;
import org.lwjgl.system.MemoryUtil;

/** The actual terrain draw list for this frame. Each column stores one bit per Overworld section. */
final class SectionOwnership implements AutoCloseable {
    private static final int HEADER = 4;
    private int[] previous = {};
    private int[] current = {};
    private boolean dirty;
    private GpuBuffer buffer;
    private int firstX, firstZ, width, depth;

    void capture(LevelRenderer renderer, List<ChunkSectionInfo> draws, TerrainField tile) {
        var area = renderer.viewArea();
        width = 0;
        depth = 0;
        if (area != null) {
            var center = area.getCameraSectionPos();
            int radius = area.getViewDistance();
            int span = tile.pitch() * tile.cells();
            firstX = Math.max(center.x() - radius, tile.x() >> 4);
            firstZ = Math.max(center.z() - radius, tile.z() >> 4);
            width = Math.max(0, Math.min(center.x() + radius, (tile.x() + span - 1) >> 4) - firstX + 1);
            depth = Math.max(0, Math.min(center.z() + radius, (tile.z() + span - 1) >> 4) - firstZ + 1);
        }

        int size = HEADER + width * depth;
        if (current.length != size) current = new int[size];
        else Arrays.fill(current, 0);
        current[0] = (firstX << 4) - tile.x();
        current[1] = (firstZ << 4) - tile.z();
        current[2] = width;
        current[3] = depth;
        if (width > 0 && depth > 0) {
            // Vanilla deliberately omits fully air sections from its visible octree. They still
            // own their air, including player excavations that differ from the procedural terrain.
            var knownAir = (SectionAirColumns) renderer.sectionOcclusionGraph();
            for (int dz = 0; dz < depth; ++dz) for (int dx = 0; dx < width; ++dx)
                current[HEADER + dz * width + dx] = knownAir.prismEmptyMask(firstX + dx, firstZ + dz);
            for (var draw : draws) mark(draw.x(), draw.y(), draw.z());
            // A compiled empty section belongs to vanilla too: a saved edit may have removed a mountain.
            // UNCOMPILED and non-empty meshes still waiting for an actual draw have no ownership.
            for (var section : renderer.visibleSections()) {
                var mesh = section.getSectionMesh();
                if (mesh != CompiledSectionMesh.UNCOMPILED && !mesh.hasRenderableLayers()) {
                    var origin = section.getRenderOrigin();
                    mark(origin.getX(), origin.getY(), origin.getZ());
                }
            }
        }
        if (!Arrays.equals(current, previous)) {
            int[] swap = previous;
            previous = current;
            current = swap;
            dirty = true;
        }
    }

    private void mark(int x, int y, int z) {
        int col = (x >> 4) - firstX;
        int row = (z >> 4) - firstZ;
        int bit = (y >> 4) + 4;
        if (col >= 0 && col < width && row >= 0 && row < depth && bit >= 0 && bit < 24)
            current[HEADER + row * width + col] |= 1 << bit;
    }

    boolean ready() {
        return previous.length >= HEADER;
    }

    GpuBuffer upload(CommandEncoder encoder) {
        if (!dirty) return buffer;
        int bytes = Math.multiplyExact(previous.length, Integer.BYTES);
        var data = MemoryUtil.memAlloc(bytes);
        try {
            data.asIntBuffer().put(previous);
            if (buffer == null || buffer.size() < bytes) {
                var next = RenderSystem.getDevice().createBuffer(() -> "Prism vanilla section ownership",
                        GpuBuffer.USAGE_UNIFORM_TEXEL_BUFFER | GpuBuffer.USAGE_COPY_DST, data);
                if (buffer != null) buffer.close();
                buffer = next;
            } else {
                encoder.writeToBuffer(buffer.slice(0, bytes), data);
            }
            dirty = false;
            return buffer;
        } finally {
            MemoryUtil.memFree(data);
        }
    }

    public void close() {
        if (buffer != null) buffer.close();
        buffer = null;
        previous = new int[0];
        current = new int[0];
        dirty = false;
    }
}
