import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.List;
import java.util.TreeSet;
import net.minecraft.server.level.ChunkLevel;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.server.level.Ticket;
import net.minecraft.server.level.TicketType;
import net.minecraft.world.level.ChunkPos;
import net.minecraft.world.level.chunk.status.ChunkStatus;

/** Finish every FEATURES writer that can reach the requested columns before any FULL request. */
final class OrderedDecoration {
    private static final int BATCH_SIZE = 192;

    // Keep pending writes bounded when requesting tens of thousands of
    // chunks outside of the normal server tick loop. This is deliberately
    // independent of the request order and never advances the game clock.
    static void finishBatch(ServerLevel world, int count, ChunkStatus status) {
        if (count % BATCH_SIZE != 0) return;
        var cache = world.getChunkSource();
        var server = world.getServer();
        server.managedBlock(() -> server.getPendingTasksCount() == 0);
        cache.tick(() -> true, false);
        if (count % (4 * BATCH_SIZE) != 0) return;
        cache.save(true);
        server.managedBlock(() -> server.getPendingTasksCount() == 0);
        System.out.println("ORDERED_BATCH " + status + " count=" + count + " loaded=" + cache.getLoadedChunksCount());
    }

    static void prepare(ServerLevel world, List<ChunkPos> core) {
        for (var stage : List.of(ChunkStatus.FEATURES, ChunkStatus.INITIALIZE_LIGHT, ChunkStatus.LIGHT)) prepare(world, core, stage);
    }

    // The LIGHT task needs the eight neighboring INITIALIZE_LIGHT tasks.
    // Keep each barrier separate so a large reference can close and reopen
    // its own world between stages without changing the Z,X writer order.
    static void prepare(ServerLevel world, List<ChunkPos> core, ChunkStatus target) {
        Iterable<ChunkPos> positions = core;
        if (target != ChunkStatus.LIGHT) {
            var writers = new TreeSet<ChunkPos>(Comparator.comparingInt(ChunkPos::z).thenComparingInt(ChunkPos::x));
            for (var pos : core) {
                for (int dz = -1; dz <= 1; dz++) {
                    for (int dx = -1; dx <= 1; dx++) writers.add(new ChunkPos(pos.x() + dx, pos.z() + dz));
                }
            }
            positions = writers;
        }
        // A lighting request only keeps its UNKNOWN ticket for one cache
        // tick. A wide row can span several ticks. Keep already lit chunks
        // available through their final neighbor without advancing a future
        // request or changing the order of terrain decoration.
        var lastNeighbor = new HashMap<ChunkPos, Integer>();
        var lit = new ArrayList<ChunkPos>();
        if (target == ChunkStatus.LIGHT) {
            int index = 0;
            for (var pos : core) {
                index++;
                for (int dz = -1; dz <= 1; dz++) {
                    for (int dx = -1; dx <= 1; dx++) lastNeighbor.put(new ChunkPos(pos.x() + dx, pos.z() + dz), index);
                }
            }
        }
        int count = 0;
        for (var pos : positions) {
            var chunk = world.getChunkSource().getChunk(pos.x(), pos.z(), target, true);
            if (chunk == null || !chunk.getPersistedStatus().isOrAfter(target))
                throw new IllegalStateException(target + " unavailable for " + pos);
            count++;
            if (target == ChunkStatus.LIGHT) {
                lit.add(pos);
                if (count % BATCH_SIZE == 0) {
                    int completed = count;
                    lit.removeIf(previous -> lastNeighbor.get(previous) <= completed);
                    for (var previous : lit) world.getChunkSource().addTicket(new Ticket(TicketType.UNKNOWN, ChunkLevel.byStatus(target)), previous);
                }
            }
            finishBatch(world, count, target);
        }
        if (target == ChunkStatus.FEATURES) System.out.println("ORDERED_FEATURES_COMPLETE " + count);
        System.out.println("ORDERED_BARRIER " + target + " " + count);
    }

    static void flush(ServerLevel world) {
        var cache = world.getChunkSource();
        var server = world.getServer();
        for (int i = 0; i < 4; i++) {
            server.managedBlock(() -> server.getPendingTasksCount() == 0);
            cache.tick(() -> true, false);
            cache.save(true);
        }
    }
}
