package prism.primary;

import java.util.ArrayList;
import java.util.List;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.vulkan.*;
import static org.lwjgl.vulkan.VK10.*;
import static org.lwjgl.vulkan.VK11.*;

/** Prepasses run on the same queue as the consumer. Storage and pipelines are
 * owned by the enclosing PrimaryCompute, including in alternating RR slots. */
final class TransportPasses {
    record Storage(int binding, long bytes, long buffer) {}
    @FunctionalInterface interface Allocator { long allocate(long bytes, int usage); }
    @FunctionalInterface interface Compiler { long create(String source, String name); }

    private static final int WORLD_CELLS = 32768;
    private static final int GRID_SAMPLES = 16*16*16*4;
    private static final int PREPARE_GROUPS = 1024;
    private static final int HEADER_WORDS = 4096;
    private static final int WORLD_CORE_WORDS = 22;
    // Six FP16 RGB/weight pairs of words and four FP32 regression moments.
    private static final int WORLD_WORDS = WORLD_CORE_WORDS + (TransportSettings.TWO_LEVEL ? 16 : 0);
    private final int width,height,tileSize;
    private final List<Storage> storage = new ArrayList<>();
    private final String definitions;
    private final Wavefront wave;
    private long visibility, prepare, feedback, spatial, train;
    private final boolean feedbackEnabled;

    TransportPasses(VkDevice device, int width, int height, ReservoirLayout history, int emitters, long maxRange, Allocator allocator) {
        this.width=width;
        this.height=height;
        this.tileSize=history.tileSize();
        boolean subgroup = subgroupAvailable(device);
        long pixels = (long)width*height;
        // The 24-bit origin field names a fresh tile, a reactivated world
        // cell or a mutation. Direct and continuation seeds are separate.
        long tilesOnScreen = (long)Math.ceilDiv(width,tileSize)*Math.ceilDiv(height,tileSize);
        long origins = tilesOnScreen * (TransportSettings.MCMC ? 2 : 1)
            + (TransportSettings.PERSIST ? WORLD_CELLS : 0);
        if (TransportSettings.PT && origins > (1L<<24))
            throw new IllegalArgumentException("PT sample origin exceeds 24 bits");
        long lineageSlots = TransportSettings.PT ? origins * (TransportSettings.JOINT_PT && emitters>0 ? 2 : 1) : 0;
        long worldWords = HEADER_WORDS + 2L*WORLD_CELLS*WORLD_WORDS + 4L*GRID_SAMPLES + 2L*lineageSlots;
        feedbackEnabled = TransportSettings.NEE_AT && emitters>0;
        long nodes=feedbackEnabled ? 2L*emitters-1 : 0;
        long tiles=Math.ceilDiv(width,8)*(long)Math.ceilDiv(height,8);
        if(feedbackEnabled)worldWords+=nodes+8*tiles+2*pixels;
        add(12, 4L*worldWords, maxRange, allocator);
        add(13, (TransportSettings.ADAPTIVE || TransportSettings.NEURAL ? 64L : 32L)*pixels, maxRange, allocator);
        wave=TransportSettings.WAVEFRONT ? new Wavefront(width,height,maxRange,subgroup,allocator) : null;
        if(wave!=null)storage.add(wave.storage());
        definitions=TransportSettings.combinedDefinitions(subgroup,emitters>0)+history.definitions()
            +(wave==null?"":wave.definitions())
            +(feedbackEnabled?"#define PRISM_NEE_AT 1\n#define FEEDBACK_NODES "+nodes+"u\n":"")
            +"#define WORLD_CELLS "+WORLD_CELLS+"u\n#define GRID_SAMPLES "+GRID_SAMPLES+"u\n"
            +"#define DUPLICATION_SLOTS "+lineageSlots+"u\n#define HEADER_WORDS "+HEADER_WORDS+"u\n"
            +"#define WORLD_WORDS "+WORLD_WORDS+"u\n#define RADIANCE_SLOT "+WORLD_CORE_WORDS+"u\n";
        System.out.printf("PRISM_PASSES storageMiB=%.2f subgroup=%s features=%s%n",
            storage.stream().mapToLong(Storage::bytes).sum()/1048576.,subgroup,definitions.replace('\n',' '));
    }

    private static boolean subgroupAvailable(VkDevice device) {
        try (var s=MemoryStack.stackPush()) {
            var caps=VkPhysicalDeviceSubgroupProperties.calloc(s).sType$Default();
            vkGetPhysicalDeviceProperties2(device.getPhysicalDevice(),
                VkPhysicalDeviceProperties2.calloc(s).sType$Default().pNext(caps.address()));
            int needed=VK_SUBGROUP_FEATURE_BASIC_BIT|VK_SUBGROUP_FEATURE_BALLOT_BIT|VK_SUBGROUP_FEATURE_SHUFFLE_BIT;
            return (caps.supportedStages()&VK_SHADER_STAGE_COMPUTE_BIT)!=0
                && (caps.supportedOperations()&needed)==needed && caps.subgroupSize()>=4;
        }
    }

    private void add(int binding,long bytes,long maxRange,Allocator allocator) {
        if (bytes>maxRange) throw new IllegalArgumentException("Transport binding "+binding+
            " needs "+bytes+" bytes, exceeding maxStorageBufferRange="+maxRange);
        storage.add(new Storage(binding,bytes,allocator.allocate(bytes,
            VK_BUFFER_USAGE_STORAGE_BUFFER_BIT|VK_BUFFER_USAGE_TRANSFER_DST_BIT)));
    }

    List<Storage> storage() {return storage;}

    String specialize(String source,String pass) {
        int start=source.indexOf('\n')+1;
        return source.substring(0,start)+definitions+"#define "+pass+" 1\n"+source.substring(start);
    }

    int stripHeight() {return wave==null?height:wave.rows();}
    void traceStrip(VkCommandBuffer cmd,int y,int count,int stages) {
        if(wave!=null)wave.record(cmd,y,count,stages);
    }

    void compile(String source,String sdk,Compiler compiler) throws java.io.IOException {
        visibility=compiler.create(specialize(source,"PASS_VISIBILITY"),"visibility.comp");
        prepare=compiler.create(specialize(source,"PASS_PREPARE"),"prepare-lighting.comp");
        if(feedbackEnabled)
            feedback=compiler.create(specialize(source,"PASS_FEEDBACK"),"light-feedback.comp");
        if(TransportSettings.SPATIAL)
            spatial=compiler.create(specialize(source,"PASS_SPATIAL"),"spatial-candidates.comp");
        if(wave!=null){
            String shading=sdk==null ? source : SharcSources.query(source,sdk);
            wave.compile(source,shading,this,compiler);
        }
        if(TransportSettings.NEURAL)
            train=compiler.create(specialize(source,"PASS_TRAIN"),"train-budget.comp");
    }

    void beforeTrace(VkCommandBuffer cmd, boolean reset, int stages) {
        if (reset) {
            var world=storage.getFirst();
            vkCmdFillBuffer(cmd,world.buffer,0,world.bytes,0);
            memory(cmd,VK_PIPELINE_STAGE_TRANSFER_BIT,stages,VK_ACCESS_TRANSFER_WRITE_BIT);
        }
        vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,visibility);
        vkCmdDispatch(cmd,(width+7)/8,(height+7)/8,1);
        sync(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT);
        vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,prepare);
        vkCmdDispatch(cmd,PREPARE_GROUPS,1,1);
        if(feedback!=0){
            sync(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT);
            vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,feedback);
            vkCmdDispatch(cmd,(width+7)/8,(height+7)/8,1);
        }
        if(spatial!=0){
            sync(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT);
            vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,spatial);
            vkCmdDispatch(cmd,Math.ceilDiv(width,8*tileSize),Math.ceilDiv(height,8*tileSize),1);
        }
        sync(cmd,stages);
    }

    void afterTrace(VkCommandBuffer cmd, int stages) {
        if(train!=0) {
            memory(cmd,stages,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_ACCESS_SHADER_WRITE_BIT);
            vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,train);
            vkCmdDispatch(cmd,1,1,1);
        }
    }

    static void sync(VkCommandBuffer cmd,int target) {
        memory(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,target,VK_ACCESS_SHADER_WRITE_BIT);
    }

    private static void memory(VkCommandBuffer cmd,int source,int target,int access) {
        try(var s=MemoryStack.stackPush()) {
            var barrier=VkMemoryBarrier.calloc(1,s);
            barrier.get(0).sType$Default().srcAccessMask(access)
                .dstAccessMask(VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_SHADER_WRITE_BIT);
            vkCmdPipelineBarrier(cmd,source,target,0,barrier,null,null);
        }
    }
}
