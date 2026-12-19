package prism.ultrafar;

import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.renderpearl.api.buffers.GpuBuffer;
import com.mojang.renderpearl.api.buffers.GpuBufferSlice;
import com.mojang.renderpearl.api.pipeline.IndexType;
import net.minecraft.client.renderer.chunk.ChunkSectionLayer;
import net.minecraft.core.BlockPos;

import java.io.BufferedOutputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;

/** Test-only record of the active archive ranges and sorted fluids. Use once on the render thread, before ending the terrain frame. */
public final class TerrainStreams {
    private record Range(BlockPos pos, int layer, int indices, boolean live, GpuBufferSlice vertices, GpuBufferSlice order, int width) {}

    public static final TerrainStreams original = new TerrainStreams();
    public static final TerrainStreams proxy = new TerrainStreams();

    private final ArrayList<Range> parts = new ArrayList<>();
    private boolean exported;

    void begin() {
        parts.clear();
    }

    void add(BlockPos pos, ChunkSectionLayer layer, boolean live, int count, GpuBuffer vertices, int vertex, GpuBuffer indices, int first, IndexType type) {
        if (exported || (live && layer != ChunkSectionLayer.TRANSLUCENT)) return;
        GpuBufferSlice v = null;
        GpuBufferSlice i = null;
        int width = 0;
        if (layer == ChunkSectionLayer.TRANSLUCENT) {
            if (count % 6 != 0) throw new IllegalArgumentException("Fluid draw has incomplete quads");
            v = vertices.slice(Math.multiplyExact(vertex, 28), Math.multiplyExact(count / 6, 112));
            if (type != null) {
                width = type.bytes;
                i = indices.slice(Math.multiplyExact(first, width), Math.multiplyExact(count, width));
            }
        }
        parts.add(new Range(pos, layer.ordinal(), count, live, v, i, width));
    }

    /** The translucent group runs in reverse section order with independently sorted indices within each section. */
    public void save(String stream) {
        if (exported) return;
        try (var active = new DataOutputStream(new BufferedOutputStream(Files.newOutputStream(Path.of(stream + "-draws.bin"))));
             var water = new DataOutputStream(new BufferedOutputStream(Files.newOutputStream(Path.of(stream + "-water.bin"))))) {
            for (var p : parts) {
                if (p.live) continue;
                active.writeInt(p.pos.getX());
                active.writeInt(p.pos.getY());
                active.writeInt(p.pos.getZ());
                active.writeInt(p.layer);
                active.writeInt(p.indices);
            }
            var device = RenderSystem.getDevice();
            for (var p : parts.reversed()) {
                if (p.vertices == null) continue;
                water.writeInt(p.pos.getX());
                water.writeInt(p.pos.getY());
                water.writeInt(p.pos.getZ());
                water.writeInt(p.live ? 1 : 0);
                water.writeInt(p.indices);
                water.writeInt(p.width);
                int bytes = Math.toIntExact(p.vertices.length() + (p.order == null ? 0 : p.order.length()));
                try (var stage = device.createBuffer(() -> "Isolated fluid draw", GpuBuffer.USAGE_COPY_DST | GpuBuffer.USAGE_MAP_READ, bytes)) {
                    var encoder = device.createCommandEncoder();
                    encoder.copyToBuffer(p.vertices, stage.slice(0, p.vertices.length()));
                    if (p.order != null) encoder.copyToBuffer(p.order, stage.slice(p.vertices.length(), p.order.length()));
                    encoder.submit();
                    try (var read = stage.map(true, false)) {
                        byte[] data = new byte[bytes];
                        read.data().get(data);
                        water.write(data);
                    }
                }
            }
            exported = true;
        } catch (IOException ex) {
            throw new UncheckedIOException(ex);
        } finally {
            parts.clear();
        }
    }
}
