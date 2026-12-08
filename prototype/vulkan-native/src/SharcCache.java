package prism.primary;

import java.nio.*;
import java.util.*;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import org.lwjgl.vulkan.*;
import static org.lwjgl.vulkan.VK10.*;
import static org.lwjgl.vulkan.VK12.*;

final class SharcCache implements AutoCloseable {
    static final int SLOTS=1<<16;
    private record Buffer(long id,long mem,long address,long bytes) {}
    private final VkDevice device;
    private long allocatedBytes;
    long allocatedBytes(){return allocatedBytes;}
    private final Buffer keys,accum,resolved,addresses,counters;
    private final long update,resolve,query;
    private final ArrayList<Buffer> buffers=new ArrayList<>();
    private final ArrayList<Long> pipelines=new ArrayList<>();
    @FunctionalInterface interface Compiler { long compile(String source,String name); }
    private int frame;
    private float lastCloud,lastDrift,lastSky;

    SharcCache(VkDevice device,SharcSources.Programs source,Compiler compiler) {
        this.device=device;
        try(var s=MemoryStack.stackPush()){
            keys=allocate(s,SLOTS*8L,true,false);
            accum=allocate(s,SLOTS*16L,true,false);
            resolved=allocate(s,SLOTS*16L,true,false);
            addresses=allocate(s,32,false,true);
            counters=allocate(s,800,false,true);
            var pointer=s.mallocPointer(1);
            PrimaryCompute.check(vkMapMemory(device,addresses.mem(),0,addresses.bytes(),0,pointer),"SHaRC address map");
            MemoryUtil.memByteBuffer(pointer.get(0),32).putLong(keys.address()).putLong(accum.address())
                .putLong(resolved.address()).putInt(SLOTS).putInt(0);
            vkUnmapMemory(device,addresses.mem());
            update=compile(compiler,source.update(),"sharc-update.comp");
            resolve=compile(compiler,source.resolve(),"sharc-resolve.comp");
            query=compile(compiler,source.query(),"sharc-query.comp");
            System.out.printf("PRISM_SHARC_INIT slots=%d cacheBytes=%d%n",SLOTS,keys.bytes()+accum.bytes()+resolved.bytes());
        }catch(RuntimeException | Error failure){
            destroy();
            throw failure;
        }
    }
    private long compile(Compiler compiler,String source,String name){
        long pipeline=compiler.compile(source,name);
        pipelines.add(pipeline);
        return pipeline;
    }
    private Buffer allocate(MemoryStack s,long bytes,boolean bda,boolean host){
        var out=s.mallocLong(1);
        int flags=VK_BUFFER_USAGE_STORAGE_BUFFER_BIT|VK_BUFFER_USAGE_TRANSFER_DST_BIT|(bda?VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT:0);
        PrimaryCompute.check(vkCreateBuffer(device,VkBufferCreateInfo.calloc(s).sType$Default().size(bytes)
            .usage(flags).sharingMode(VK_SHARING_MODE_EXCLUSIVE),null,out),"SHaRC buffer");
        long id=out.get(0);
        long mem=0;
        try {
        var req=VkMemoryRequirements.calloc(s);vkGetBufferMemoryRequirements(device,id,req);
        var props=VkPhysicalDeviceMemoryProperties.calloc(s);vkGetPhysicalDeviceMemoryProperties(device.getPhysicalDevice(),props);
        int mask=host?VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT|VK_MEMORY_PROPERTY_HOST_COHERENT_BIT:VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
        int i=0;
        while(i<props.memoryTypeCount()&&((req.memoryTypeBits()>>>i&1)==0||(props.memoryTypes(i).propertyFlags()&mask)!=mask))i++;
        if(i==props.memoryTypeCount())throw new IllegalStateException("SHaRC no memory type");
        var ai=VkMemoryAllocateInfo.calloc(s).sType$Default().allocationSize(req.size()).memoryTypeIndex(i);
        if(bda)ai.pNext(VkMemoryAllocateFlagsInfo.calloc(s).sType$Default().flags(VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT).address());
        PrimaryCompute.check(vkAllocateMemory(device,ai,null,out),"SHaRC memory");
        mem=out.get(0);
        PrimaryCompute.check(vkBindBufferMemory(device,id,mem,0),"SHaRC buffer bind");
        long address=bda?vkGetBufferDeviceAddress(device,VkBufferDeviceAddressInfo.calloc(s).sType$Default().buffer(id)):0;
        if(bda&&address==0)throw new IllegalStateException("SHaRC BDA returned zero");
        var buffer=new Buffer(id,mem,address,bytes);
        allocatedBytes+=req.size();
        buffers.add(buffer);
        return buffer;
        } catch(RuntimeException | Error failure) {
            vkDestroyBuffer(device,id,null);
            if(mem!=0)vkFreeMemory(device,mem,null);
            throw failure;
        }
    }
    void descriptors(MemoryStack s,VkWriteDescriptorSet.Buffer writes,long set, int offset) {
        Buffer[] values={addresses,counters};
        for(int i=0;i<2;i++){
            var value=values[i];
            var info=VkDescriptorBufferInfo.calloc(1,s);
            info.get(0).buffer(value.id()).offset(0).range(value.bytes());
            writes.get(offset+i).sType$Default().dstSet(set).dstBinding(i==0?SharcSources.ADDRESS_BINDING:SharcSources.COUNTER_BINDING)
                .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).pBufferInfo(info);
        }
    }
    void record(VkCommandBuffer cmd,int width,int height,float cloud,float drift,float sky,
                boolean cameraCut,boolean injectedReset) {
        NativeTelemetry.begin(cmd,NativeTelemetry.Stage.SHARC);
        boolean reset=frame==0||cameraCut||injectedReset||Math.abs(cloud-lastCloud)>.125f||Math.abs(drift-lastDrift)>8||Float.compare(sky,lastSky)!=0;
        lastCloud=cloud;lastDrift=drift;lastSky=sky;
        if(reset){
            memory(cmd,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,VK_PIPELINE_STAGE_TRANSFER_BIT,
                VK_ACCESS_MEMORY_READ_BIT|VK_ACCESS_MEMORY_WRITE_BIT,VK_ACCESS_TRANSFER_WRITE_BIT);
            for(var buf:List.of(keys,accum,resolved))vkCmdFillBuffer(cmd,buf.id(),0,buf.bytes(),0);
            if(frame==0){
                vkCmdFillBuffer(cmd,counters.id(),0,counters.bytes(),0);
            }
            System.out.printf("PRISM_SHARC_RESET frame=%d reason=%s%n",frame+1,frame==0?"initial":injectedReset?"QA-invalidated":cameraCut?"camera-cut":"sky-change");
        }
        memory(cmd,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
            VK_ACCESS_SHADER_WRITE_BIT|VK_ACCESS_TRANSFER_WRITE_BIT,VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_SHADER_WRITE_BIT);
        vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,update);
        vkCmdDispatch(cmd,(width+39)/40,(height+39)/40,1);
        memory(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
            VK_ACCESS_SHADER_WRITE_BIT,VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_SHADER_WRITE_BIT);
        vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,resolve);
        vkCmdDispatch(cmd,128,SLOTS/(128*64),1);
        memory(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
            VK_ACCESS_SHADER_WRITE_BIT,VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_SHADER_WRITE_BIT);
        NativeTelemetry.end(cmd,NativeTelemetry.Stage.SHARC);
        NativeTelemetry.begin(cmd,NativeTelemetry.Stage.TRACE);
        vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,query);
        vkCmdDispatch(cmd,(width+7)/8,(height+7)/8,1);
        NativeTelemetry.end(cmd,NativeTelemetry.Stage.TRACE);
        memory(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_PIPELINE_STAGE_HOST_BIT,
            VK_ACCESS_SHADER_WRITE_BIT,VK_ACCESS_HOST_READ_BIT);
        frame++;
    }
    private static void memory(VkCommandBuffer cmd,int src,int dst,int sAccess,int dAccess){
        try(var s=MemoryStack.stackPush()){
            var v=VkMemoryBarrier.calloc(1,s);
            v.get(0).sType$Default().srcAccessMask(sAccess).dstAccessMask(dAccess);
            vkCmdPipelineBarrier(cmd,src,dst,0,v,null,null);
        }
    }
    @Override public void close(){
        if(frame==0){destroy();return;}
        try(var s=MemoryStack.stackPush()){
            var p=s.mallocPointer(1);
            PrimaryCompute.check(vkMapMemory(device,counters.mem(),0,counters.bytes(),0,p),"SHaRC counter read");
            var c=MemoryUtil.memIntBuffer(p.get(0),200);
            int hits=0,eligible=0,trained=0;
            for(int i=0;i<Math.min(frame,50);i++){
                int h=c.get(i*4),q=c.get(i*4+1),t=c.get(i*4+2); hits+=h;eligible+=q;trained+=t;
                if(i==0 || i==9 || i>=35&&i<=41 || i==49)
                    System.out.printf("PRISM_SHARC_HISTORY frame=%d sampleHits=%d eligible=%d trained=%d%n",i+1,h,q,t);
            }
            System.out.printf("PRISM_SHARC_SAMPLE_STAT hits=%d eligible=%d trained=%d sampleRate=1/64%n",hits,eligible,trained);
            vkUnmapMemory(device,counters.mem());
        } finally {
            destroy();
        }
    }

    private void destroy(){
        for(long pipeline:pipelines)vkDestroyPipeline(device,pipeline,null);
        pipelines.clear();
        for(var buffer:buffers){
            vkDestroyBuffer(device,buffer.id(),null);
            vkFreeMemory(device,buffer.mem(),null);
        }
        buffers.clear();
    }
}
