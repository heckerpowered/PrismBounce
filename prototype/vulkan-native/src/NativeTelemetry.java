package prism.primary;

import com.mojang.renderpearl.backend.vulkan.VulkanDevice;
import com.mojang.renderpearl.api.commands.GpuFence;
import java.util.function.BooleanSupplier;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.vulkan.*;
import static org.lwjgl.vulkan.VK10.*;
import static org.lwjgl.vulkan.VK13.*;

/** Optional non-blocking timestamp measurements. Results are workload brackets, not occupancy. */
public final class NativeTelemetry implements AutoCloseable {
    private static final String METRICS=System.getProperty("prism.native.benchmark","off");
    private static final boolean GPU=METRICS.equals("gpu")||METRICS.equals("true");
    private static final long AS_STAGE=KHRSynchronization2.VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR;
    private static final int CAPACITY=128;
    private static NativeTelemetry live;

    enum Stage {
        TRACE(VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT),
        SHARC(VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT),
        GUIDE_COPY(VK_PIPELINE_STAGE_2_TRANSFER_BIT),
        RR_EVAL(VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT),
        BLOOM(VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT),
        TONE_DISPLAY(VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT),
        AS_INITIAL(AS_STAGE),
        AS_UPDATE(AS_STAGE);
        final long start;
        Stage(long start){this.start=start;}
    }
    private static final int STAGES=Stage.values().length;
    private static final int QUERIES=STAGES*2;
    private static final class Sample {
        long frame, begun;
        int open, written;
        boolean occupied;
        GpuFence mainFence;
        BooleanSupplier detachedReady;
    }
    private final VkDevice device;
    private final long pool;
    private final int timestampBits;
    private final double nanosPerTick;
    private final Sample[] samples=new Sample[CAPACITY];
    private final long[] presentFrames=new long[16_384], intervals=new long[16_384], cpuSpans=new long[16_384];
    private int presentSamples;
    private Sample current;
    private long frame,frameBegin,lastPresent,lastPresentNs,dropped;

    static void install(VulkanDevice renderDevice){
        if(METRICS.equals("off"))return;
        if(!GPU&&!METRICS.equals("cpu"))throw new IllegalArgumentException("prism.native.benchmark must be off, cpu, or gpu");
        try{live=new NativeTelemetry(renderDevice);}
        catch(RuntimeException notAvailable){log("PBENCH telemetry_unavailable reason=%s%n",notAvailable.getMessage());}
    }

    static boolean gpuEnabled(){return live!=null&&GPU;}

    private NativeTelemetry(VulkanDevice renderDevice){
        device=renderDevice.vkDevice();
        if(!GPU){pool=0;timestampBits=0;nanosPerTick=0;return;}
        if(device.getCapabilities().vkCmdWriteTimestamp2KHR==0)
            throw new IllegalStateException("synchronization2 timestamps unavailable");
        try(var s=MemoryStack.stackPush()){
            var count=s.ints(0);
            vkGetPhysicalDeviceQueueFamilyProperties(device.getPhysicalDevice(),count,null);
            var families=VkQueueFamilyProperties.calloc(count.get(0),s);
            vkGetPhysicalDeviceQueueFamilyProperties(device.getPhysicalDevice(),count,families);
            var gfx=renderDevice.graphicsQueue();
            var compute=renderDevice.computeQueue();
            int gfxBits=families.get(gfx.queueFamilyIndex()).timestampValidBits();
            int computeBits=compute==null?gfxBits:families.get(compute.queueFamilyIndex()).timestampValidBits();
            timestampBits=computeBits>=36?Math.min(gfxBits,computeBits):gfxBits;
            if(timestampBits<36)throw new IllegalStateException("Insufficient graphics timestamp width");
            var properties=VkPhysicalDeviceProperties.calloc(s);
            vkGetPhysicalDeviceProperties(device.getPhysicalDevice(),properties);
            nanosPerTick=properties.limits().timestampPeriod();
            if(!(nanosPerTick>0))throw new IllegalStateException("Invalid timestamp period");
            var info=VkQueryPoolCreateInfo.calloc(s).sType$Default().queryType(VK_QUERY_TYPE_TIMESTAMP).queryCount(CAPACITY*QUERIES);
            var out=s.mallocLong(1);
            PrimaryCompute.check(vkCreateQueryPool(device,info,null,out),"benchmark timestamp pool");
            pool=out.get(0);
        }
        for(int i=0;i<CAPACITY;i++)samples[i]=new Sample();
    }

    private int index(long frame,Stage stage){return (int)(frame%CAPACITY)*QUERIES+stage.ordinal()*2;}
    private long ticks(long newer,long older){int shift=64-timestampBits;return ((newer-older)<<shift)>>shift;}

    static void frame(int w,int h,long ownedBytes) {
        var a=live;
        if(a==null)return;
        a.frameBegin=System.nanoTime();
        ++a.frame;
        if(!GPU)return;
        a.drain();
        var sample=a.samples[(int)(a.frame%CAPACITY)];
        if(sample.occupied){a.dropped++;a.current=null;return;}
        sample.frame=a.frame;
        sample.begun=System.nanoTime();
        sample.open=sample.written=0;
        sample.mainFence=null;
        sample.detachedReady=null;
        sample.occupied=true;
        a.current=sample;
        log("PBENCH frame=%d width=%d height=%d renderer_owned_vk_bytes=%d%n",a.frame,w,h,ownedBytes);
    }

    public static void presented() {
        var a=live;
        if(a==null||a.frame==0||a.lastPresent==a.frame)return;
        long now=System.nanoTime(), interval=a.lastPresentNs==0?0:now-a.lastPresentNs;
        if(a.presentSamples<a.presentFrames.length){
            int i=a.presentSamples++;
            a.presentFrames[i]=a.frame;
            a.intervals[i]=interval;
            a.cpuSpans[i]=now-a.frameBegin;
        }else a.dropped++;
        a.lastPresent=a.frame;
        a.lastPresentNs=now;
    }

    static void begin(VkCommandBuffer cmd,Stage stage){
        begin(cmd,stage,stage.start);
    }

    static void begin(VkCommandBuffer cmd,Stage stage,long sourceStage){
        var a=live;if(a==null||!GPU||a.current==null||cmd.getDevice()!=a.device)return;
        var f=a.current;int bit=1<<stage.ordinal();
        if(((f.open|f.written)&bit)!=0)return;
        int q=a.index(f.frame,stage);
        vkCmdResetQueryPool(cmd,a.pool,q,2);
        KHRSynchronization2.vkCmdWriteTimestamp2KHR(cmd,sourceStage,a.pool,q);
        f.open|=bit;
    }

    static void end(VkCommandBuffer cmd,Stage stage){
        var a=live;if(a==null||!GPU||a.current==null||cmd.getDevice()!=a.device)return;
        var f=a.current;int bit=1<<stage.ordinal();
        if((f.open&bit)==0)return;
        KHRSynchronization2.vkCmdWriteTimestamp2KHR(cmd,VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT,a.pool,a.index(f.frame,stage)+1);
        f.open&=~bit;
        f.written|=bit;
    }

    public static void nativeRr(long command,boolean start){
        var a=live;
        if(a==null||!GPU||a.current==null||command==0)return;
        var cmd=new VkCommandBuffer(command,a.device);
        if(start)begin(cmd,Stage.RR_EVAL);else end(cmd,Stage.RR_EVAL);
    }

    static boolean supportsAuxTimestamps(VkPhysicalDevice physical,int family){
        if(!GPU)return true;
        try(var s=MemoryStack.stackPush()){
            var count=s.ints(0);
            vkGetPhysicalDeviceQueueFamilyProperties(physical,count,null);
            var properties=VkQueueFamilyProperties.calloc(count.get(0),s);
            vkGetPhysicalDeviceQueueFamilyProperties(physical,count,properties);
            return properties.get(family).timestampValidBits()>=36;
        }
    }
    static void submitted(GpuFence fence){
        var a=live;
        if(a==null||a.current==null){fence.close();return;}
        a.current.mainFence=fence;
    }
    static void detachedReady(BooleanSupplier predicate){
        if(gpuEnabled()&&live.current!=null)live.current.detachedReady=predicate;
    }
    static boolean needsFence(){return gpuEnabled()&&live.current!=null&&live.current.mainFence==null;}
    private void drain(){
        try(var s=MemoryStack.stackPush()){
            var values=s.mallocLong(4);
            int flags=VK_QUERY_RESULT_64_BIT|VK_QUERY_RESULT_WITH_AVAILABILITY_BIT;
            for(var sample:samples){
                if(!sample.occupied||sample==current&&sample.frame>=frame)continue;
                if(sample.mainFence==null||!sample.mainFence.awaitCompletion(0))continue;
                if(sample.detachedReady!=null&&!sample.detachedReady.getAsBoolean())continue;
                if(sample.open!=0){sample.open=0;dropped++;}
                for(var stage:Stage.values()){
                    int bit=1<<stage.ordinal();
                    if((sample.written&bit)==0)continue;
                    int status=vkGetQueryPoolResults(device,pool,index(sample.frame,stage),2,values,16,flags);
                    if(status==VK_NOT_READY)continue;
                    PrimaryCompute.check(status,"retrieve timestamp");
                    if(values.get(1)==0||values.get(3)==0)continue;
                    var nanos=Math.round(ticks(values.get(2),values.get(0))*nanosPerTick);
                    log("PBENCH gpu frame=%d stage=%s begin_tick=%s end_tick=%s duration_ns=%d%n",
                        sample.frame,stage,Long.toUnsignedString(values.get(0)),Long.toUnsignedString(values.get(2)),nanos);
                    sample.written&=~bit;
                }
                if(sample.written==0){sample.mainFence.close();sample.mainFence=null;sample.occupied=false;}
            }
        }
    }

    static void uninstall(){if(live!=null){live.close();live=null;}}

    @Override public void close(){
        // Caller drains the live renderer before closing this pool.
        if(GPU){
            current=null;
            drain();
            for(var sample:samples)if(sample.occupied){
                if(sample.mainFence!=null)sample.mainFence.close();
                dropped++;
            }
            vkDestroyQueryPool(device,pool,null);
        }
        for(int i=0;i<presentSamples;i++)log(
            "PBENCH present frame=%d app_interval_ns=%d app_frame_cpu_span_ns=%d%n",presentFrames[i],intervals[i],cpuSpans[i]);
        log("PBENCH closed frames=%d missed_samples=%d mode=%s%n",frame,dropped,METRICS);
    }
    private static void log(String format,Object... args){System.out.print(String.format(format,args));}
}
