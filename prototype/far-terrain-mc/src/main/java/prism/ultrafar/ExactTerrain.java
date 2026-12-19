package prism.ultrafar;

import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.blaze3d.vertex.CompactVectorArray;
import com.mojang.blaze3d.vertex.MeshData;
import com.mojang.blaze3d.vertex.VertexSorting;
import com.mojang.renderpearl.api.buffers.GpuBuffer;
import com.mojang.renderpearl.api.buffers.GpuBufferSlice;
import com.mojang.renderpearl.api.commands.RenderPass.Draw;
import com.mojang.renderpearl.api.pipeline.IndexType;
import com.mojang.renderpearl.api.pipeline.PrimitiveTopology;
import java.io.IOException;
import java.nio.*;
import java.nio.file.Path;
import java.util.*;
import net.minecraft.client.Minecraft;
import net.minecraft.client.Options;
import net.minecraft.client.renderer.chunk.CompiledSectionMesh;
import net.minecraft.world.level.chunk.status.ChunkStatus;
import net.minecraft.client.renderer.DynamicGpuData.ChunkSectionInfo;
import net.minecraft.client.renderer.LevelRenderer;
import net.minecraft.client.renderer.chunk.ChunkSectionLayer;
import net.minecraft.client.renderer.chunk.ChunkSectionsToRender;
import net.minecraft.client.renderer.texture.TextureAtlas;
import net.minecraft.core.BlockPos;
import net.minecraft.util.Util;
import net.minecraft.world.phys.AABB;
import net.minecraft.world.phys.Vec3;
import org.joml.Matrix4fc;
import org.lwjgl.system.MemoryUtil;

/** Draw archived block faces and live sections in the same depth, atlas, lightmap and fog pass. */
public final class ExactTerrain {
    private static final String FILE = System.getProperty("prism.far.exactScene");
    private static final String EXPORT = System.getProperty("prism.far.exportExact");
    private static boolean exported;
    private static Vec3 exportEye;
    private static long stableSince;
    private static int stableSections;
    private static Object world, atlasView;
    private static Batch archive;
    private static boolean tried;
    public record DrawCounts(int liveSections, int archivedSections, int archivedQuads, int archivedTriangles) {
        public DrawCounts(int liveSections, int archivedSections, int archivedQuads) {
            this(liveSections, archivedSections, archivedQuads, archivedQuads * 2);
        }
    }
    private static final DrawCounts EMPTY = new DrawCounts(0, 0, 0);
    private static DrawCounts lastDraws = EMPTY;

    static String feedbackSource() { return archive == null ? null : archive.feedbackSource; }

    public static DrawCounts lastDraws() { return lastDraws; }

    public static boolean selected() { return FILE != null && !System.getProperty("prism.far.mode", "hierarchy").equalsIgnoreCase("off"); }

    public static int visualDistance(Options options) {
        return selected() && archive != null && world == Minecraft.getInstance().level && archive.matches(Minecraft.getInstance()) ? Math.max(options.getEffectiveRenderDistance(), archive.distance) : options.getEffectiveRenderDistance();
    }

    /** The exporter captures one settled view into the explicitly named archive. */
    private static void exportWhenReady(LevelRenderer renderer, Minecraft mc) {
        if (EXPORT == null || exported || renderer.viewArea() == null || mc.level == null) return;
        var eye = mc.gameRenderer.gameRenderState().levelRenderState.cameraRenderState.pos;
        long now = Util.getMillis();
        int count = renderer.visibleSections().size();
        if (!renderer.hasRenderedAllSections() || count == 0 || !eye.equals(exportEye) || count != stableSections) {
            stableSince = now;
            stableSections = count;
            exportEye = eye;
            return;
        }
        if (now - stableSince < 3000) return;
        try {
            ExactSectionArchive.capture(renderer, Path.of(EXPORT));
            exported = true;
        } catch (IOException ex) {
            throw new java.io.UncheckedIOException(ex);
        }
    }

    private record Part(ChunkSectionLayer layer, GpuBuffer vertices, GpuBuffer indices, IndexType type, int firstIndex, int count, int baseVertex) {}
    private record Section(BlockPos origin, List<Part> parts, float visibility) {}
    private record Sorted(ExactSectionArchive.Range range, MeshData.SortState sort) {}

    private static final class Batch implements AutoCloseable {
        final Map<BlockPos, Section> sections = new LinkedHashMap<>();
        final Map<BlockPos, AABB> expandedBounds = new HashMap<>();
        final List<Sorted> translucent = new ArrayList<>();
        final GpuBuffer vertices, indices;
        final int distance;
        final ExactSectionArchive.View view;
        final String feedbackSource;
        boolean matches(Minecraft mc) { return view == null || view.matches(mc); }

        final List<Batch> pages = new ArrayList<>();
        BlockPos sortedAt;
        static Batch load(Path file, Minecraft mc) throws IOException {
            Batch root = new Batch(ExactSectionArchive.load(file, mc));
            try {
                for (String extra : System.getProperty("prism.far.exactScenePages", "").split(java.io.File.pathSeparator)) {
                    if (extra.isBlank()) continue;
                    Batch page = new Batch(ExactSectionArchive.load(Path.of(extra), mc));
                    root.pages.add(page);
                    if (page.distance != root.distance || page.view != null || root.view != null || !Objects.equals(page.feedbackSource, root.feedbackSource))
                        throw new IOException("Incompatible additional terrain page");
                    page.expandedBounds.forEach((pos, bounds) -> root.expandedBounds.merge(pos, bounds, AABB::minmax));
                    for (Section section : page.sections.values()) {
                        Section previous = root.sections.putIfAbsent(section.origin, section);
                        if (previous == null) continue;
                        for (Part part : section.parts) {
                            if (previous.parts.stream().anyMatch(old -> old.layer == part.layer))
                                throw new IOException("Duplicate range in reference pages at " + section.origin);
                            previous.parts.add(part);
                        }
                    }
                }
                return root;
            } catch (IOException | RuntimeException | Error ex) {
                root.close();
                throw ex;
            }
        }
        Batch(ExactSectionArchive.Scene scene) {
            distance = scene.distance();
            view = scene.view();
            feedbackSource = scene.feedbackSource();
            var raw = ByteBuffer.wrap(scene.vertices()).order(ByteOrder.nativeOrder());
            vertices = ExactSectionArchive.upload(scene.vertices(), GpuBuffer.USAGE_VERTEX);
            GpuBuffer indexBuffer = null;
            try {
                indexBuffer = ExactSectionArchive.upload(scene.indices(), GpuBuffer.USAGE_INDEX | GpuBuffer.USAGE_COPY_DST);
                for (var range : scene.ranges()) {
                    var type = range.type();
                    var layer = range.layer();
                    int stride = ExactSectionArchive.stride(layer);
                    if (distance > 320) includeProxyBounds(raw, range, stride);
                    var part = new Part(layer, vertices, type == null ? null : indexBuffer, type,
                            type == null ? 0 : range.indexOffset() / type.bytes, range.count(), range.vertexOffset() / stride);
                    sections.computeIfAbsent(range.origin(), pos -> new Section(pos, new ArrayList<>(), feedbackSource == null ? 1 : -1)).parts.add(part);
                    if (type != null && layer.translucent()) {
                        int quads = range.count() / 6;
                        var centers = new CompactVectorArray(quads);
                        var data = raw.slice(range.vertexOffset(), quads * 4 * stride).order(ByteOrder.nativeOrder());
                        MeshData.decodeQuadCentroids(data, quads * 4, layer.pipeline(false).getVertexFormatBinding(0), centers, 0);
                        translucent.add(new Sorted(range, new MeshData.SortState(centers, type)));
                    }
                }
                indices = indexBuffer;
            } catch (RuntimeException | Error ex) {
                if (indexBuffer != null) indexBuffer.close();
                vertices.close();
                throw ex;
            }
        }

        // A coarse triangle can span multiple native sections. Keep the legacy section box as a minimum.
        private void includeProxyBounds(ByteBuffer raw, ExactSectionArchive.Range range, int stride) {
            float x0 = 0, y0 = 0, z0 = 0, x1 = 16, y1 = 16, z1 = 16;
            int offset = range.vertexOffset();
            for (int i = 0; i < range.vertexCount(); i++, offset += stride) {
                float x = raw.getFloat(offset), y = raw.getFloat(offset + 4), z = raw.getFloat(offset + 8);
                x0 = Math.min(x0, x); y0 = Math.min(y0, y); z0 = Math.min(z0, z);
                x1 = Math.max(x1, x); y1 = Math.max(y1, y); z1 = Math.max(z1, z);
            }
            if (x0 == 0 && y0 == 0 && z0 == 0 && x1 == 16 && y1 == 16 && z1 == 16) return;
            var pos = range.origin();
            var bounds = new AABB(x0, y0, z0, x1, y1, z1).move(pos.getX(), pos.getY(), pos.getZ());
            expandedBounds.merge(pos, bounds, AABB::minmax);
        }

        void sortTranslucency(Vec3 eye) {
            var cell = BlockPos.containing(eye);
            if (cell.equals(sortedAt)) return;
            for (var page : pages) page.sortTranslucency(eye);
            if (!translucent.isEmpty()) {
                var encoder = RenderSystem.getDevice().createCommandEncoder();
                for (var entry : translucent) {
                    var r = entry.range;
                    var o = r.origin();
                    var data = MemoryUtil.memAlloc(r.count() * r.type().bytes);
                    try {
                        entry.sort.writeSortedIndexBuffer(data, VertexSorting.byDistance((float)(eye.x-o.getX()), (float)(eye.y-o.getY()), (float)(eye.z-o.getZ())));
                        data.clear();
                        encoder.writeToBuffer(indices.slice(r.indexOffset(), data.remaining()), data);
                    } finally {
                        MemoryUtil.memFree(data);
                    }
                }
                encoder.submit();
            }
            sortedAt = cell;
        }

        @Override public void close() {
            for (var page : pages) page.close();
            if (indices != null) indices.close();
            vertices.close();
        }
    }

    public static ChunkSectionsToRender prepare(LevelRenderer renderer, Matrix4fc matrix, boolean sortTranslucent) {
        if (EXPORT == null && !selected()) return null;
        var mc = Minecraft.getInstance();
        exportWhenReady(renderer, mc);
        if (!selected()) return null;
        var dispatcher = renderer.sectionRenderDispatcher();
        if (mc.level == null || dispatcher == null || renderer.viewArea() == null) return null;
        var atlas = mc.getTextureManager().getTexture(TextureAtlas.LOCATION_BLOCKS).getTextureView();
        if (world != mc.level || atlasView != atlas) {
            close();
            world = mc.level;
            atlasView = atlas;
        }
        if (!tried) {
            tried = true;
            try {
                archive = Batch.load(Path.of(FILE), mc);
            } catch (IOException ex) {
                System.err.println("PRISM_EXACT " + ex.getMessage());
            }
        }
        if (archive == null || !archive.matches(mc) || (archive.view != null && !archive.view.depthMatches(mc))) {
            lastDraws = EMPTY;
            return null;
        }
        var cam = mc.gameRenderer.gameRenderState().levelRenderState.cameraRenderState;
        var eye = cam.pos;
        if (sortTranslucent) archive.sortTranslucency(eye);
        int radius = renderer.viewArea().getViewDistance();
        int cx = ((int)Math.floor(eye.x)) >> 4, cz = ((int)Math.floor(eye.z)) >> 4;
        var draws = new ArrayList<Section>();
        var liveOwnership = new HashSet<BlockPos>();
        int liveSections = 0, archivedSections = 0, archivedTriangles = 0;
        long time = Util.getMillis(), fade = Math.round(mc.options.chunkSectionFadeInTime().get() * 1000);
        dispatcher.lock();
        try {
            for (var section : renderer.visibleSections()) {
                var pos = section.getRenderOrigin();
                var mesh = section.getSectionMesh();
                if (!mesh.hasRenderableLayers()) {
                    if (mesh != CompiledSectionMesh.UNCOMPILED) liveOwnership.add(pos.immutable());
                    continue;
                }
                var parts = new ArrayList<Part>();
                boolean complete = true;
                for (var layer : ChunkSectionLayer.values()) {
                    var draw = mesh.getSectionDraw(layer);
                    if (draw == null) continue;
                    var slice = dispatcher.getRenderSectionSlice(mesh, layer);
                    if (slice == null || (draw.hasCustomIndexBuffer() && slice.indexBuffer() == null)) {
                        complete = false;
                        continue;
                    }
                    var type = draw.hasCustomIndexBuffer() ? draw.indexType() : null;
                    parts.add(new Part(layer, slice.vertexBuffer(), type == null ? null : slice.indexBuffer(), type,
                            type == null ? 0 : Math.toIntExact(slice.indexBufferOffset() / type.bytes), draw.indexCount(),
                            Math.toIntExact(slice.vertexBufferOffset() / ExactSectionArchive.stride(layer))));
                }
                if (!parts.isEmpty() && (complete || !archive.sections.containsKey(pos))) {
                    liveOwnership.add(pos.immutable());
                    draws.add(new Section(pos.immutable(), parts, section.getVisibility(time, fade)));
                    liveSections++;
                }
            }
        } finally {
            dispatcher.unlock();
        }
        for (var section : archive.sections.values()) {
            var pos = section.origin;
            if (liveOwnership.contains(pos)) continue;
            // The client's drawable set is rounded and occlusion-culled. A radius alone leaves holes at its corners.
            if (near(pos, cx, cz, radius)) {
                var chunk = mc.level.getChunkSource().getChunk(pos.getX() >> 4, pos.getZ() >> 4, ChunkStatus.FULL, false);
                if (chunk != null && chunk.getSection(chunk.getSectionIndex(pos.getY())).hasOnlyAir()) continue;
            }
            var box = archive.expandedBounds.get(pos);
            if (box == null) box = new AABB(pos.getX(), pos.getY(), pos.getZ(), pos.getX()+16, pos.getY()+16, pos.getZ()+16);
            if (cam.cullFrustum != null && !cam.cullFrustum.isVisible(box)) continue;
            draws.add(section);
            archivedSections++;
            for (var part : section.parts) archivedTriangles += part.count / 3;
        }
        lastDraws = new DrawCounts(liveSections, archivedSections, archivedTriangles / 2, archivedTriangles);
        // Classic transparency reverses this order below; solid and cutout write the shared terrain depth.
        draws.sort(Comparator.comparingDouble(s -> eye.distanceToSqr(s.origin.getX()+8, s.origin.getY()+8, s.origin.getZ()+8)));
        var byLayer = new EnumMap<ChunkSectionLayer, List<Draw<GpuBufferSlice[]>>>(ChunkSectionLayer.class);
        for (var layer : ChunkSectionLayer.values()) byLayer.put(layer, new ArrayList<>());
        var infos = new ChunkSectionInfo[draws.size()];
        int max = 0;
        for (int n = 0; n < draws.size(); n++) {
            final int id = n;
            var section = draws.get(n);
            var o = section.origin;
            infos[n] = new ChunkSectionInfo(o.getX(), o.getY(), o.getZ(), section.visibility);
            for (var part : section.parts) {
                if (part.type == null) max = Math.max(max, part.count);
                byLayer.get(part.layer).add(new Draw<>(0, part.vertices, part.indices, part.type, part.firstIndex, part.count, part.baseVertex,
                        (ubos, uploader) -> uploader.setUniform("ChunkSection", ubos[id])));
            }
        }
        if (sortTranslucent) Collections.reverse(byLayer.get(ChunkSectionLayer.TRANSLUCENT));
        if (max > 0) RenderSystem.getSequentialBuffer(PrimitiveTopology.QUADS).requestIndexCount(max);
        var uniforms = RenderSystem.getDynamicUniforms();
        return new ChunkSectionsToRender.DrawSeparate(uniforms.writeTerrainTransform(matrix, atlas.getWidth(0), atlas.getHeight(0)), byLayer, max, uniforms.writeChunkSections(infos));
    }

    private static boolean near(BlockPos origin, int cx, int cz, int radius) {
        return Math.max(Math.abs((origin.getX() >> 4) - cx), Math.abs((origin.getZ() >> 4) - cz)) <= radius;
    }

    public static void close() {
        if (archive != null) archive.close();
        lastDraws = EMPTY;
        archive = null;
        world = null;
        atlasView = null;
        tried = false;
    }
}
