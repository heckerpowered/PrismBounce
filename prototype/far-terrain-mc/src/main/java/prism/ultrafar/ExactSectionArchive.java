package prism.ultrafar;

import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.renderpearl.api.buffers.GpuBuffer;
import com.mojang.renderpearl.api.buffers.GpuBufferSlice;
import com.mojang.renderpearl.api.pipeline.IndexType;
import java.io.*;
import java.nio.file.*;
import java.util.*;
import java.util.zip.*;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.LevelRenderer;
import net.minecraft.client.renderer.chunk.ChunkSectionLayer;
import net.minecraft.client.renderer.texture.TextureAtlas;
import net.minecraft.core.BlockPos;
import net.minecraft.resources.Identifier;
import net.minecraft.world.level.Level;
import org.lwjgl.system.MemoryUtil;

/** A snapshot of world-space section meshes. All offsets in the archive are independent of the source GPU allocations. */
public final class ExactSectionArchive {
    private static final int MAGIC = 0x50584d31;
    private static final int TILED_MAGIC = 0x50584d32;
    private static final int TRIANGLES_MAGIC = 0x50585431;
    private static final int FIXED_VIEW_MAGIC = 0x50585631;
    private static final int FEEDBACK_MAGIC = 0x50584931;
    private static final int MAX_DRAWS = 1_000_000;
    private static final int MAX_BUFFER = 512 << 20;

    record Range(BlockPos origin, ChunkSectionLayer layer, int count, IndexType type, int vertexOffset, int indexOffset, int vertexCount) {}
    record View(double x, double y, double z, float yaw, float pitch, float verticalFov, int width, int height, float[] rotation, float[] projection) {
        private static float[] readMatrix(DataInputStream in) throws IOException {
            float[] matrix = new float[16];
            for (int i = 0; i < matrix.length; i++) matrix[i] = in.readFloat();
            return matrix;
        }
        boolean depthMatches(Minecraft mc) {
            var matrix = mc.gameRenderer.gameRenderState().levelRenderState.cameraRenderState.projectionMatrix;
            return matrix.m22() == projection[10] && matrix.m32() == projection[14];
        }
        boolean matches(Minecraft mc) {
            var target = mc.gameRenderer.mainRenderTarget();
            var cam = mc.gameRenderer.gameRenderState().levelRenderState.cameraRenderState;
            // Depth is set from the archive distance after selecting the view.
            for (int i = 0; i < 16; i++) {
                if (cam.viewRotationMatrix.get(i / 4, i % 4) != rotation[i]) return false;
                if (i != 10 && i != 14 && cam.projectionMatrix.get(i / 4, i % 4) != projection[i]) return false;
            }
            double fov = Math.toDegrees(2 * Math.atan(1 / (double)cam.projectionMatrix.m11()));
            // The camera export writes nanoblock positions and float projection parameters.
            return target.width == width && target.height == height && cam.pos.distanceToSqr(x, y, z) < 1e-16
                    && Math.abs(Math.IEEEremainder(cam.yRot - yaw, 360)) < 1e-6 && Math.abs(cam.xRot - pitch) < 1e-6
                    && Math.abs(fov - verticalFov) < 1e-5;
        }
    }
    record Scene(int distance, List<Range> ranges, byte[] vertices, byte[] indices, View view, String feedbackSource) {}
    private record Copy(GpuBufferSlice from, int offset) {}

    static int stride(ChunkSectionLayer layer) {
        return layer.pipeline(false).getVertexFormatBinding(0).getVertexSize();
    }

    private static String configuration(Minecraft mc) throws IOException {
        var server = mc.getSingleplayerServer();
        Long seed = server == null ? Long.getLong("prism.far.serverSeed") : Long.valueOf(server.overworld().getSeed());
        if (seed == null || mc.level == null || !mc.level.dimension().equals(Level.OVERWORLD))
            throw new IOException("Exact terrain needs the matching Overworld seed");
        var atlas = mc.getTextureManager().getTexture(TextureAtlas.LOCATION_BLOCKS).getTextureView();
        // The same pack name may contain different block models or stitched UVs on another installation.
        java.security.MessageDigest digest;
        try { digest = java.security.MessageDigest.getInstance("SHA-256"); }
        catch (java.security.NoSuchAlgorithmException ex) { throw new AssertionError(ex); }
        java.security.MessageDigest content;
        try { content = (java.security.MessageDigest)digest.clone(); }
        catch (CloneNotSupportedException ex) { throw new AssertionError(ex); }
        var resources = mc.getResourceManager();
        for (String path : List.of("atlases", "models/block", "blockstates", "textures/block", "textures/colormap")) {
            var files = new TreeMap<>(resources.listResources(path, id -> true));
            for (var entry : files.entrySet()) {
                byte[] name = entry.getKey().toString().getBytes(java.nio.charset.StandardCharsets.UTF_8);
                digest.update(name);
                digest.update((byte)0);
                try (var stream = entry.getValue().open()) { digest.update(content.digest(stream.readAllBytes())); }
            }
        }
        var packs = java.util.HexFormat.of().formatHex(digest.digest());
        return "26.3/" + seed + "/" + packs + "/" + atlas.getWidth(0) + "x" + atlas.getHeight(0)
                + "/" + mc.options.ambientOcclusion().get() + "/" + mc.options.biomeBlendRadius().get() + "/" + mc.options.cutoutLeaves().get() + "/" + mc.options.mipmapLevels().get();
    }

    /** Capture already compiled, visible terrain, on the render thread after section uploads have settled. */
    public static void capture(LevelRenderer renderer, Path file) throws IOException {
        var mc = Minecraft.getInstance();
        String config = configuration(mc);
        var ranges = new ArrayList<Range>();
        var vertices = new ArrayList<Copy>();
        var indices = new ArrayList<Copy>();
        int vertexBytes = 0, indexBytes = 0;
        var dispatcher = renderer.sectionRenderDispatcher();
        byte[] v, i;
        dispatcher.lock();
        try {
            for (var section : renderer.visibleSections()) {
                var mesh = section.getSectionMesh();
                var origin = section.getRenderOrigin().immutable();
                for (var layer : ChunkSectionLayer.values()) {
                    var draw = mesh.getSectionDraw(layer);
                    if (draw == null) continue;
                    var slice = dispatcher.getRenderSectionSlice(mesh, layer);
                    if (slice == null || (draw.hasCustomIndexBuffer() && slice.indexBuffer() == null))
                        throw new IOException("Section still uploading at " + origin);
                    int count = draw.indexCount(), stride = stride(layer);
                    if (count <= 0 || count % 6 != 0) throw new IOException("Expected terrain quads");
                    int bytes = Math.multiplyExact(count / 6, 4 * stride);
                    vertexBytes = align(vertexBytes, stride);
                    var type = draw.hasCustomIndexBuffer() ? draw.indexType() : null;
                    indexBytes = align(indexBytes, 4);
                    ranges.add(new Range(origin, layer, count, type, vertexBytes, indexBytes, count / 6 * 4));
                    vertices.add(new Copy(slice.vertexBuffer().slice(slice.vertexBufferOffset(), bytes), vertexBytes));
                    vertexBytes = Math.addExact(vertexBytes, bytes);
                    if (type != null) {
                        int size = Math.multiplyExact(count, type.bytes);
                        indices.add(new Copy(slice.indexBuffer().slice(slice.indexBufferOffset(), size), indexBytes));
                        indexBytes = Math.addExact(indexBytes, size);
                    }
                }
            }
            if (ranges.isEmpty()) throw new IOException("No compiled terrain to export");
            v = readback(vertices, vertexBytes);
            i = readback(indices, indexBytes);
        } finally {
            dispatcher.unlock();
        }
        Path target = file.toAbsolutePath();
        Path tmp = Files.createTempFile(target.getParent(), "prism-sections-", ".tmp");
        try {
            try (var out = new DataOutputStream(new BufferedOutputStream(new DeflaterOutputStream(Files.newOutputStream(tmp))))) {
                out.writeInt(MAGIC);
                out.writeUTF(config);
                out.writeInt(mc.options.getEffectiveRenderDistance());
                out.writeInt(ranges.size());
                for (var range : ranges) {
                    out.writeLong(range.origin.asLong());
                    out.writeByte(range.layer.ordinal());
                    out.writeInt(range.count);
                    out.writeByte(range.type == null ? 0 : range.type.bytes);
                    out.writeInt(range.vertexOffset);
                    out.writeInt(range.indexOffset);
                }
                out.writeInt(v.length); out.write(v);
                out.writeInt(i.length); out.write(i);
            }
            Files.move(tmp, target, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
        } finally {
            Files.deleteIfExists(tmp);
        }
    }

    private static int align(int n, int alignment) {
        return Math.addExact(n, (alignment - n % alignment) % alignment);
    }

    private static byte[] readback(List<Copy> copies, int length) throws IOException {
        if (length > MAX_BUFFER) throw new IOException("Section snapshot exceeds the single buffer limit");
        byte[] bytes = new byte[length];
        if (length == 0) return bytes;
        var device = RenderSystem.getDevice();
        try (var staging = device.createBuffer(() -> "Prism section readback", GpuBuffer.USAGE_COPY_DST | GpuBuffer.USAGE_MAP_READ, length)) {
            var encoder = device.createCommandEncoder();
            for (var copy : copies) encoder.copyToBuffer(copy.from, staging.slice(copy.offset, copy.from.length()));
            encoder.submit();
            try (var mapped = staging.map(true, false)) { mapped.data().get(bytes); }
        }
        return bytes;
    }

    // Repeated UVs are encoded in BLOCK vertices. Only the matching shaders may interpret them.
    private static void requireMatchingShaders(DataInputStream in, Minecraft mc) throws IOException {
        try {
            var digest = java.security.MessageDigest.getInstance("SHA-256");
            var content = java.security.MessageDigest.getInstance("SHA-256");
            for (var name : List.of("core/terrain.vsh", "core/terrain.fsh", "include/texture_sampling.glsl")) {
                var id = Identifier.withDefaultNamespace("shaders/" + name);
                try (var shader = mc.getResourceManager().getResourceOrThrow(id).open()) {
                    digest.update(content.digest(shader.readAllBytes()));
                }
            }
            if (!Arrays.equals(in.readNBytes(32), digest.digest()))
                throw new IOException("Enable the matching terrain shader resource pack for this snapshot");
        } catch (java.security.NoSuchAlgorithmException ex) { throw new AssertionError(ex); }
    }

    static Scene load(Path path, Minecraft mc) throws IOException {
        try (var in = new DataInputStream(new BufferedInputStream(new InflaterInputStream(Files.newInputStream(path))))) {
            int format = in.readInt();
            View view = null;
            if (format == FIXED_VIEW_MAGIC) {
                view = new View(in.readDouble(), in.readDouble(), in.readDouble(), in.readFloat(), in.readFloat(), in.readFloat(), in.readInt(), in.readInt(), View.readMatrix(in), View.readMatrix(in));
                format = in.readInt();
            }
            boolean triangles = format == TRIANGLES_MAGIC;
            if (triangles != (view != null)) throw new IOException("Triangle feedback meshes require a fixed view");
            String feedbackSource = null;
            if (format == FEEDBACK_MAGIC) {
                requireMatchingShaders(in, mc);
                byte[] digest = new byte[32];
                in.readFully(digest);
                feedbackSource = HexFormat.of().formatHex(digest);
            }
            if (format == TILED_MAGIC || (triangles && in.readBoolean())) requireMatchingShaders(in, mc);
            if ((format != MAGIC && format != TILED_MAGIC && format != FEEDBACK_MAGIC && !triangles) || !in.readUTF().equals(configuration(mc))) throw new IOException("Incompatible exact section snapshot");
            int distance = in.readInt();
            if (distance < 1 || distance > 64000) throw new IOException("Invalid archive view distance");
            int count = in.readInt();
            if (count < 1 || count > MAX_DRAWS) throw new IOException("Invalid draw count");
            var ranges = new ArrayList<Range>(count);
            var seen = new EnumMap<ChunkSectionLayer, Set<BlockPos>>(ChunkSectionLayer.class);
            int vertexEnd = 0, indexEnd = 0;
            for (int n = 0; n < count; n++) {
                BlockPos origin = BlockPos.of(in.readLong());
                int l = in.readUnsignedByte(), indexCount = in.readInt(), bytes = in.readUnsignedByte(), vertex = in.readInt(), index = in.readInt();
                int vertexCount = triangles ? in.readInt() : indexCount / 6 * 4;
                if (l >= ChunkSectionLayer.values().length || (bytes != 0 && bytes != 2 && bytes != 4) || indexCount <= 0 || indexCount % 3 != 0 || vertexCount <= 0)
                    throw new IOException("Invalid archived draw");
                var layer = ChunkSectionLayer.values()[l];
                if ((!triangles || bytes == 0 || layer.translucent()) && (indexCount % 6 != 0 || indexCount / 6 * 4 != vertexCount))
                    throw new IOException("Incomplete quad draw");
                int stride = stride(layer);
                if (vertex != align(vertexEnd, stride) || index != align(indexEnd, 4) || ((origin.getX()|origin.getY()|origin.getZ()) & 15) != 0
                        || !seen.computeIfAbsent(layer, k -> new HashSet<>()).add(origin)) throw new IOException("Invalid section range");
                long vend = vertex + (long) vertexCount * stride, iend = index + (long) indexCount * bytes;
                if (vend > MAX_BUFFER || iend > MAX_BUFFER) throw new IOException("Oversized section buffer");
                vertexEnd = (int)vend; indexEnd = (int)iend;
                ranges.add(new Range(origin, layer, indexCount, bytes == 0 ? null : bytes == 2 ? IndexType.SHORT : IndexType.INT, vertex, index, vertexCount));
            }
            byte[] v = readBytes(in, vertexEnd), i = readBytes(in, indexEnd);
            if (in.read() != -1) throw new IOException("Trailing section data");
            var localIndices = java.nio.ByteBuffer.wrap(i).order(java.nio.ByteOrder.nativeOrder());
            for (var range : ranges) {
                if (range.type == null) continue;
                int at = range.indexOffset, limit = range.vertexCount;
                for (int n = 0; n < range.count; n++, at += range.type.bytes) {
                    int idx = range.type == IndexType.SHORT ? Short.toUnsignedInt(localIndices.getShort(at)) : localIndices.getInt(at);
                    if (idx < 0 || idx >= limit) throw new IOException("Index outside its section geometry");
                }
            }
            return new Scene(distance, ranges, v, i, view, feedbackSource);
        }
    }

    private static byte[] readBytes(DataInputStream in, int expected) throws IOException {
        if (in.readInt() != expected) throw new IOException("Bad archive length");
        byte[] data = new byte[expected];
        in.readFully(data);
        return data;
    }

    static GpuBuffer upload(byte[] data, int usage) {
        if (data.length == 0) return null;
        var bytes = MemoryUtil.memAlloc(data.length);
        try {
            bytes.put(data).flip();
            return RenderSystem.getDevice().createBuffer(() -> "Prism exact section faces", usage, bytes);
        } finally {
            MemoryUtil.memFree(bytes);
        }
    }
}
