package prism.primary;

import com.mojang.renderpearl.api.commands.GpuFence;
import com.mojang.renderpearl.backend.vulkan.VulkanCommandEncoder;
import com.mojang.renderpearl.backend.vulkan.VulkanDevice;
import com.mojang.renderpearl.backend.vulkan.VulkanQueue;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.vulkan.*;
import java.util.Locale;
import java.util.Objects;
import static org.lwjgl.vulkan.VK10.*;
import static org.lwjgl.vulkan.VK12.*;
import static org.lwjgl.vulkan.VK13.*;

/** Schedules immutable, unpublished acceleration generations after the current trace. */
public final class PrismAsyncBuilds implements AutoCloseable {
    public interface Job {
        int sections();
        /** True only if every cross-family resource is concurrent or the job records matching ownership barriers. */
        boolean supportsConcurrentQueues(int graphicsFamily, int computeFamily);
        /** Writes detached storage only. No writes to a descriptor, AS, geometry buffer or scratch in use by tracing. */
        void record(VkCommandBuffer command);
        /** Publishes only for future traces, records required consumer barriers and arranges retirement of the old generation. */
        void publish(VulkanCommandEncoder main);
        /** Called on cancellation after device idle; owns only the unpublished generation. */
        void discard();
    }

    enum Mode {
        Off, Sync, AsyncBatch;
        static Mode parse(String value) {
            return switch(value.toLowerCase(Locale.ROOT)) {
                case "off" -> Off;
                case "sync" -> Sync;
                case "async-batch" -> AsyncBatch;
                default -> throw new IllegalArgumentException("prism.native.asSchedule must be off, sync or async-batch");
            };
        }
    }

    private final Mode mode;
    private final int minimum;
    private final VkDevice device;
    private final VulkanQueue compute;
    private final int gfxFamily;
    private final Thread owner = Thread.currentThread();
    private long pool, rrEligible, completed, serial;
    private Job pending;
    private Flight flight;
    private boolean closed;
    private record Flight(Job job, VkCommandBuffer command, long value, GpuFence fence) {}

    PrismAsyncBuilds(VulkanDevice renderDevice) {
        mode=Mode.parse(System.getProperty("prism.native.asSchedule","off"));
        minimum=Integer.parseInt(System.getProperty("prism.native.asyncMinSections",Integer.toString(Integer.MAX_VALUE)));
        if(minimum<1)throw new IllegalArgumentException("prism.native.asyncMinSections must be positive");
        device=renderDevice.vkDevice();
        var gfx=renderDevice.graphicsQueue();
        gfxFamily=gfx.queueFamilyIndex();
        var candidate=renderDevice.computeQueue();
        var caps=device.getCapabilities();
        compute=mode==Mode.AsyncBatch && candidate!=null && candidate.vkQueue().address()!=gfx.vkQueue().address() &&
            caps.vkQueueSubmit2KHR!=0 && caps.vkGetSemaphoreCounterValue!=0&&
            NativeTelemetry.supportsAuxTimestamps(device.getPhysicalDevice(),candidate.queueFamilyIndex())?candidate:null;
        System.out.printf("PBENCH as_schedule requested=%s detached_queue=%s min_sections=%d%n",mode,compute!=null,minimum);
    }

    private void assertOwner(){
        if(closed || Thread.currentThread()!=owner)throw new IllegalStateException("AS scheduler requires the live render thread");
    }

    boolean offer(Job job){
        assertOwner();
        Objects.requireNonNull(job);
        if(job.sections()<1)throw new IllegalArgumentException("Empty AS update");
        if(mode==Mode.Off||pending!=null)return false;
        pending=job;return true;
    }

    void publishReady(VulkanCommandEncoder main) {
        assertOwner();
        if(flight==null)return;
        if(flight.fence()!=null){
            if(!flight.fence().awaitCompletion(0))return;
            flight.fence().close();
        }else{
            {
                if(!completed(flight.value()))return;
                // Poll only decides whether publication can be nonblocking. The GPU semaphore wait
                // is still needed for the producer→consumer memory dependency.
                main.waitSemaphore(completed,flight.value(),VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT);
                vkFreeCommandBuffers(device,pool,flight.command());
            }
        }
        var ready=flight;
        flight=null;
        ready.job().publish(main);
        System.out.printf("PBENCH as_publish generation=%d sections=%d%n",ready.value(),ready.job().sections());
    }

    void beforeRr(VulkanCommandEncoder main) {
        assertOwner();
        if(pending==null||flight!=null)return;
        Job job=pending;
        if(compute==null||job.sections()<minimum||!job.supportsConcurrentQueues(gfxFamily,compute.queueFamilyIndex())){
            var cmd=main.allocateAndBeginTransientCommandBuffer();
            record(job,cmd);
            PrimaryCompute.check(vkEndCommandBuffer(cmd),"end same-queue detached AS generation");
            main.execute(cmd);
            flight=new Flight(job,null,++serial,main.createFence());
            pending=null;
            System.out.printf("PBENCH as_submit generation=%d sections=%d queue=graphics%n",serial,job.sections());
            return;
        }

        ensureAsync();
        long value=serial+1;
        try(var s=MemoryStack.stackPush()){
            var out=s.mallocPointer(1);
            var allocate=VkCommandBufferAllocateInfo.calloc(s).sType$Default().commandPool(pool)
                .level(VK_COMMAND_BUFFER_LEVEL_PRIMARY).commandBufferCount(1);
            PrimaryCompute.check(vkAllocateCommandBuffers(device,allocate,out),"allocate detached AS generation");
            var cmd=new VkCommandBuffer(out.get(0),device);
            try{
                var begin=VkCommandBufferBeginInfo.calloc(s).sType$Default().flags(VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT);
                PrimaryCompute.check(vkBeginCommandBuffer(cmd,begin),"begin detached AS generation");
                record(job,cmd);
                PrimaryCompute.check(vkEndCommandBuffer(cmd),"end detached AS generation");
                // After RR-guide producer native copy; no dependency from this frame's RR back to this AS job.
                main.signalSemaphore(rrEligible,value,VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT);
                var wait=VkSemaphoreSubmitInfo.calloc(1,s);
                wait.get(0).sType$Default().semaphore(rrEligible).value(value).stageMask(VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT);
                var signal=VkSemaphoreSubmitInfo.calloc(1,s);
                signal.get(0).sType$Default().semaphore(completed).value(value).stageMask(VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT);
                var info=VkCommandBufferSubmitInfo.calloc(1,s);
                info.get(0).sType$Default().commandBuffer(cmd);
                var submit=VkSubmitInfo2.calloc(1,s);
                submit.get(0).sType$Default().pWaitSemaphoreInfos(wait).pSignalSemaphoreInfos(signal).pCommandBufferInfos(info);
                PrimaryCompute.check(KHRSynchronization2.vkQueueSubmit2KHR(compute.vkQueue(),submit,VK_NULL_HANDLE),
                    "submit detached AS generation");
            }catch(RuntimeException failure){
                vkFreeCommandBuffers(device,pool,cmd);
                throw failure;
            }
            NativeTelemetry.detachedReady(()->completed(value));
            serial=value;
            flight=new Flight(job,cmd,value,null);
            pending=null;
        }
        System.out.printf("PBENCH as_submit generation=%d sections=%d queue=compute%n",serial,job.sections());
    }

    private static void record(Job job,VkCommandBuffer cmd){
        NativeTelemetry.begin(cmd,NativeTelemetry.Stage.AS_UPDATE);
        job.record(cmd);
        NativeTelemetry.end(cmd,NativeTelemetry.Stage.AS_UPDATE);
    }

    private boolean completed(long expected){
        try(var s=MemoryStack.stackPush()){
            var value=s.longs(0);
            PrimaryCompute.check(vkGetSemaphoreCounterValue(device,completed,value),"poll detached AS completion");
            return value.get(0)>=expected;
        }
    }

    private void ensureAsync(){
        if(pool!=0)return;
        try(var s=MemoryStack.stackPush()){
            var out=s.mallocLong(1);
            var info=VkCommandPoolCreateInfo.calloc(s).sType$Default().queueFamilyIndex(compute.queueFamilyIndex())
                .flags(VK_COMMAND_POOL_CREATE_TRANSIENT_BIT);
            PrimaryCompute.check(vkCreateCommandPool(device,info,null,out),"detached AS command pool");
            pool=out.get(0);
            rrEligible=createTimeline(s);
            completed=createTimeline(s);
        }catch(RuntimeException failure){
            close();
            throw failure;
        }
    }

    private long createTimeline(MemoryStack s){
        var type=VkSemaphoreTypeCreateInfo.calloc(s).sType$Default().semaphoreType(VK_SEMAPHORE_TYPE_TIMELINE).initialValue(0);
        var info=VkSemaphoreCreateInfo.calloc(s).sType$Default().pNext(type.address());
        var out=s.mallocLong(1);
        PrimaryCompute.check(vkCreateSemaphore(device,info,null,out),"detached AS timeline");
        return out.get(0);
    }

    @Override public void close(){
        if(closed)return;
        assertOwner();
        closed=true;
        // The renderer waits idle before destroying the scheduler. Neither source nor result
        // may be discarded while either queue is still using it.
        if(pending!=null)pending.discard();
        if(flight!=null){
            if(flight.fence()!=null)flight.fence().close();
            flight.job().discard();
        }
        if(completed!=0)vkDestroySemaphore(device,completed,null);
        if(rrEligible!=0)vkDestroySemaphore(device,rrEligible,null);
        if(pool!=0)vkDestroyCommandPool(device,pool,null);
    }
}
