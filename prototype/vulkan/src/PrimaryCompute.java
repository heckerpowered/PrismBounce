package prism.primary;

import java.nio.*;
import org.lwjgl.PointerBuffer;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import org.lwjgl.vulkan.*;
import org.joml.Vector3fc;
import static org.lwjgl.vulkan.VK10.*;
import static org.lwjgl.util.shaderc.Shaderc.*;

final class PrimaryCompute implements AutoCloseable {
    private final VkDevice device;
    private final int width,height;
    private final long image,imageMemory,view,voxels,voxelMemory,layout,pipelineLayout,pipeline,pool,set,probe,probeMemory;
    private boolean first=true;
    private final long history, historyMemory, denoise;
    private static final boolean CONVENTIONAL=Boolean.getBoolean("prism.denoise.compute");
    private record Guide(long image,long memory,long view,int format,int bytesPerPixel){}
    private final Guide[] guide=new Guide[6];
    private final long guideRead,guideReadMemory;
    private final int guideFrameBytes;
    private static final int PROBE_BYTES=3*144*8*4;

    PrimaryCompute(VkDevice device,int width,int height,int[] map) throws Exception {
        this.device=device; this.width=width; this.height=height;
        try(var s=MemoryStack.stackPush()) {
            LongBuffer out=s.mallocLong(1);
            var img=VkImageCreateInfo.calloc(s).sType$Default().imageType(VK_IMAGE_TYPE_2D).format(VK_FORMAT_R8G8B8A8_UNORM)
                .mipLevels(1).arrayLayers(1).samples(VK_SAMPLE_COUNT_1_BIT).tiling(VK_IMAGE_TILING_OPTIMAL)
                .usage(VK_IMAGE_USAGE_STORAGE_BIT|VK_IMAGE_USAGE_TRANSFER_SRC_BIT).sharingMode(VK_SHARING_MODE_EXCLUSIVE).initialLayout(VK_IMAGE_LAYOUT_UNDEFINED);
            img.extent().set(width,height,1);
            check(vkCreateImage(device,img,null,out),"image");
            image=out.get(0);
            var req=VkMemoryRequirements.calloc(s);
            vkGetImageMemoryRequirements(device,image,req);
            imageMemory=allocate(s,req,VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
            check(vkBindImageMemory(device,image,imageMemory,0),"image memory bind");
            var iv=VkImageViewCreateInfo.calloc(s).sType$Default().image(image).viewType(VK_IMAGE_VIEW_TYPE_2D).format(VK_FORMAT_R8G8B8A8_UNORM);
            iv.subresourceRange().set(VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1);
            check(vkCreateImageView(device,iv,null,out),"output image view");
            view=out.get(0);
            guide[0]=newGuide(s,VK_FORMAT_R16G16B16A16_SFLOAT,8);
            guide[1]=newGuide(s,VK_FORMAT_R16G16B16A16_SFLOAT,8);
            guide[2]=newGuide(s,VK_FORMAT_R16G16B16A16_SFLOAT,8);
            guide[3]=newGuide(s,VK_FORMAT_R16G16B16A16_SFLOAT,8);
            guide[4]=newGuide(s,VK_FORMAT_R32_SFLOAT,4);
            guide[5]=newGuide(s,VK_FORMAT_R16G16_SFLOAT,4);
            guideFrameBytes=40*Math.multiplyExact(width,height);
            check(vkCreateBuffer(device,VkBufferCreateInfo.calloc(s).sType$Default().size(16L*guideFrameBytes+8L*width*height*4)
                .usage(VK_BUFFER_USAGE_TRANSFER_DST_BIT).sharingMode(VK_SHARING_MODE_EXCLUSIVE),null,out),"guide readback");
            guideRead=out.get(0);
            vkGetBufferMemoryRequirements(device,guideRead,req);
            guideReadMemory=allocate(s,req,VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT|VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
            check(vkBindBufferMemory(device,guideRead,guideReadMemory,0),"guide readback bind");
            long bytes=map.length*4L;
            check(vkCreateBuffer(device,VkBufferCreateInfo.calloc(s).sType$Default().size(bytes)
                .usage(VK_BUFFER_USAGE_STORAGE_BUFFER_BIT).sharingMode(VK_SHARING_MODE_EXCLUSIVE),null,out),"terrain buffer");
            voxels=out.get(0);
            vkGetBufferMemoryRequirements(device,voxels,req);
            voxelMemory=allocate(s,req,VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT|VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
            check(vkBindBufferMemory(device,voxels,voxelMemory,0),"terrain bind");
            PointerBuffer address=s.mallocPointer(1);
            check(vkMapMemory(device,voxelMemory,0,bytes,0,address),"terrain map");
            MemoryUtil.memIntBuffer(address.get(0),map.length).put(map);
            vkUnmapMemory(device,voxelMemory);

            check(vkCreateBuffer(device,VkBufferCreateInfo.calloc(s).sType$Default().size(PROBE_BYTES)
                .usage(VK_BUFFER_USAGE_STORAGE_BUFFER_BIT).sharingMode(VK_SHARING_MODE_EXCLUSIVE),null,out),"probe buffer");
            probe=out.get(0);
            vkGetBufferMemoryRequirements(device,probe,req);
            probeMemory=allocate(s,req,VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT|VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
            check(vkBindBufferMemory(device,probe,probeMemory,0),"probe bind");
            long historyBytes=64L*width*height;
            check(vkCreateBuffer(device,VkBufferCreateInfo.calloc(s).sType$Default().size(historyBytes)
                .usage(VK_BUFFER_USAGE_STORAGE_BUFFER_BIT).sharingMode(VK_SHARING_MODE_EXCLUSIVE),null,out),"history buffer");
            history=out.get(0);
            vkGetBufferMemoryRequirements(device,history,req);
            historyMemory=allocate(s,req,VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
            check(vkBindBufferMemory(device,history,historyMemory,0),"history bind");
            var bindings=VkDescriptorSetLayoutBinding.calloc(10,s);
            bindings.get(9).binding(9).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).stageFlags(VK_SHADER_STAGE_COMPUTE_BIT);
            bindings.get(0).binding(0).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(1).stageFlags(VK_SHADER_STAGE_COMPUTE_BIT);
            bindings.get(1).binding(1).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).stageFlags(VK_SHADER_STAGE_COMPUTE_BIT);
            bindings.get(2).binding(2).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).stageFlags(VK_SHADER_STAGE_COMPUTE_BIT);
            for(int i=0;i<guide.length;i++)bindings.get(i+3).binding(i+3).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(1).stageFlags(VK_SHADER_STAGE_COMPUTE_BIT);
            check(vkCreateDescriptorSetLayout(device,VkDescriptorSetLayoutCreateInfo.calloc(s).sType$Default().pBindings(bindings),null,out),"descriptor layout");
            layout=out.get(0);
            var push=VkPushConstantRange.calloc(1,s);
            push.get(0).stageFlags(VK_SHADER_STAGE_COMPUTE_BIT).offset(0).size(116);
            check(vkCreatePipelineLayout(device,VkPipelineLayoutCreateInfo.calloc(s).sType$Default()
                .pSetLayouts(s.longs(layout)).pPushConstantRanges(push),null,out),"pipeline layout");
            pipelineLayout=out.get(0);
            pipeline=compile(s,"prism-primary.comp");
            denoise=CONVENTIONAL?compile(s,"prism-denoise.comp"):0;
            var sizes=VkDescriptorPoolSize.calloc(2,s);
            sizes.get(0).type(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(7);
            sizes.get(1).type(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(3);
            check(vkCreateDescriptorPool(device,VkDescriptorPoolCreateInfo.calloc(s).sType$Default()
                .maxSets(1).pPoolSizes(sizes),null,out),"descriptor pool");
            pool=out.get(0);
            check(vkAllocateDescriptorSets(device,VkDescriptorSetAllocateInfo.calloc(s).sType$Default()
                .descriptorPool(pool).pSetLayouts(s.longs(layout)),out),"descriptor set");
            set=out.get(0);
            var texture=VkDescriptorImageInfo.calloc(1,s);
            texture.get(0).imageView(view).imageLayout(VK_IMAGE_LAYOUT_GENERAL);
            var buffer=VkDescriptorBufferInfo.calloc(1,s);
            buffer.get(0).buffer(voxels).offset(0).range(bytes);
            var probeInfo=VkDescriptorBufferInfo.calloc(1,s);probeInfo.get(0).buffer(probe).offset(0).range(PROBE_BYTES);
            var writes=VkWriteDescriptorSet.calloc(10,s);
            var historyInfo=VkDescriptorBufferInfo.calloc(1,s);historyInfo.get(0).buffer(history).offset(0).range(historyBytes);
            writes.get(9).sType$Default().dstSet(set).dstBinding(9).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).pBufferInfo(historyInfo);
            writes.get(0).sType$Default().dstSet(set).dstBinding(0).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(1).pImageInfo(texture);
            writes.get(1).sType$Default().dstSet(set).dstBinding(1).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).pBufferInfo(buffer);
            writes.get(2).sType$Default().dstSet(set).dstBinding(2).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).pBufferInfo(probeInfo);
            for(int i=0;i<guide.length;i++){
                var g=VkDescriptorImageInfo.calloc(1,s);
                g.get(0).imageView(guide[i].view()).imageLayout(VK_IMAGE_LAYOUT_GENERAL);
                writes.get(i+3).sType$Default().dstSet(set).dstBinding(i+3).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(1).pImageInfo(g);
            }
            vkUpdateDescriptorSets(device,writes,null);
        }
    }

    private Guide newGuide(MemoryStack s,int format,int stride) {
        var out=s.mallocLong(1);
        var info=VkImageCreateInfo.calloc(s).sType$Default().imageType(VK_IMAGE_TYPE_2D).format(format)
            .mipLevels(1).arrayLayers(1).samples(VK_SAMPLE_COUNT_1_BIT).tiling(VK_IMAGE_TILING_OPTIMAL)
            .usage(VK_IMAGE_USAGE_STORAGE_BIT|VK_IMAGE_USAGE_TRANSFER_SRC_BIT|VK_IMAGE_USAGE_SAMPLED_BIT)
            .sharingMode(VK_SHARING_MODE_EXCLUSIVE).initialLayout(VK_IMAGE_LAYOUT_UNDEFINED);
        info.extent().set(width,height,1);
        check(vkCreateImage(device,info,null,out),"guide image");
        long imageHandle=out.get(0);
        var req=VkMemoryRequirements.calloc(s);
        vkGetImageMemoryRequirements(device,imageHandle,req);
        long memory=allocate(s,req,VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
        check(vkBindImageMemory(device,imageHandle,memory,0),"guide image bind");
        var viewInfo=VkImageViewCreateInfo.calloc(s).sType$Default().image(imageHandle).viewType(VK_IMAGE_VIEW_TYPE_2D).format(format);
        viewInfo.subresourceRange().set(VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1);
        check(vkCreateImageView(device,viewInfo,null,out),"guide image view");
        return new Guide(imageHandle,memory,out.get(0),format,stride);
    }

    private long allocate(MemoryStack s,VkMemoryRequirements req,int properties) {
        var memory=VkPhysicalDeviceMemoryProperties.calloc(s);
        vkGetPhysicalDeviceMemoryProperties(device.getPhysicalDevice(),memory);
        for(int i=0;i<memory.memoryTypeCount();i++){
            if(((req.memoryTypeBits()>>>i)&1)==0 || (memory.memoryTypes(i).propertyFlags() & properties)!=properties)continue;
            var out=s.mallocLong(1);
            check(vkAllocateMemory(device,VkMemoryAllocateInfo.calloc(s).sType$Default().allocationSize(req.size()).memoryTypeIndex(i),null,out),"allocate");
            return out.get(0);
        }
        throw new IllegalStateException("No Vulkan memory type");
    }

    private long compile(MemoryStack s,String sourceName) throws Exception {
        final String source;
        try(var in=PrimaryCompute.class.getResourceAsStream("/"+sourceName)) {
            if(in==null)throw new IllegalStateException("Missing path tracing kernel");
            source=new String(in.readAllBytes(),java.nio.charset.StandardCharsets.UTF_8);
        }
        var out=s.mallocLong(1);
        long compiler=shaderc_compiler_initialize();
        if(compiler==0)throw new IllegalStateException("No shaderc");
        long result=0;
        try {
            result=shaderc_compile_into_spv(compiler,source,shaderc_compute_shader,sourceName,"main",0);
            if(result==0 || shaderc_result_get_compilation_status(result)!=shaderc_compilation_status_success)
                throw new IllegalStateException(result==0?"No shader result":shaderc_result_get_error_message(result));
            check(vkCreateShaderModule(device,VkShaderModuleCreateInfo.calloc(s).sType$Default().pCode(shaderc_result_get_bytes(result)),null,out),"shader module");
            long module=out.get(0);
            try {
                var pipes=VkComputePipelineCreateInfo.calloc(1,s);
                pipes.get(0).sType$Default().layout(pipelineLayout).basePipelineIndex(-1).stage()
                    .sType$Default().stage(VK_SHADER_STAGE_COMPUTE_BIT).module(module).pName(s.UTF8("main"));
                check(vkCreateComputePipelines(device,0,pipes,null,out),"path compute pipeline");
                return out.get(0);
            } finally {vkDestroyShaderModule(device,module,null);}
        } finally {if(result!=0)shaderc_result_release(result);shaderc_compiler_release(compiler);}
    }

    void record(VkCommandBuffer cmd,long destination,float x,float y,float z,float halfFov,
                Vector3fc forward,Vector3fc right,Vector3fc up,float px,float py,float pz,float prevFov,Vector3fc prevForward,int index,float near,float far,float cloudBase,float drift,int seed,int samples) {
        try(var s=MemoryStack.stackPush()){
            var start=VkImageMemoryBarrier.calloc(1+guide.length,s);
            for(int i=0;i<=guide.length;i++){
                start.get(i).sType$Default().srcQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED).dstQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED)
                    .image(i==0?image:guide[i-1].image()).oldLayout(first?VK_IMAGE_LAYOUT_UNDEFINED:VK_IMAGE_LAYOUT_GENERAL).newLayout(VK_IMAGE_LAYOUT_GENERAL)
                    .srcAccessMask(first?0:VK_ACCESS_MEMORY_READ_BIT|VK_ACCESS_MEMORY_WRITE_BIT).dstAccessMask(VK_ACCESS_SHADER_WRITE_BIT)
                    .subresourceRange().set(VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1);
            }
            vkCmdPipelineBarrier(cmd,first?VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT:VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,0,null,null,start);
            first=false;
            var pc=s.malloc(116);
            pc.putFloat(x).putFloat(y).putFloat(z).putFloat(halfFov);
            vector(pc,forward,(float)width/height); vector(pc,right,near); vector(pc,up,far);
            pc.putFloat(px).putFloat(py).putFloat(pz).putFloat(prevFov);
            vector(pc,prevForward,(float)width/height);
            pc.putInt(samples).putInt(index).putFloat(cloudBase).putFloat(drift).putInt(seed).flip();
            vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipeline);
            vkCmdBindDescriptorSets(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipelineLayout,0,s.longs(set),(IntBuffer)null);
            vkCmdPushConstants(cmd,pipelineLayout,VK_SHADER_STAGE_COMPUTE_BIT,0,pc);
            vkCmdDispatch(cmd,(width+7)/8,(height+7)/8,1);
            if(CONVENTIONAL && samples==8){
                barrier(cmd,s,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                    VK_ACCESS_SHADER_WRITE_BIT,VK_ACCESS_SHADER_WRITE_BIT|VK_ACCESS_SHADER_READ_BIT);
                vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,denoise);
                vkCmdPushConstants(cmd,pipelineLayout,VK_SHADER_STAGE_COMPUTE_BIT,0,s.ints(seed));
                vkCmdDispatch(cmd,(width+7)/8,(height+7)/8,1);
            }
            if(index>=0 && index<3)barrier(cmd,s,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_PIPELINE_STAGE_HOST_BIT,
                VK_ACCESS_SHADER_WRITE_BIT,VK_ACCESS_HOST_READ_BIT);
            barrier(cmd,s,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,VK_PIPELINE_STAGE_TRANSFER_BIT,
                VK_ACCESS_MEMORY_READ_BIT|VK_ACCESS_MEMORY_WRITE_BIT,VK_ACCESS_TRANSFER_READ_BIT|VK_ACCESS_TRANSFER_WRITE_BIT);
            if(CONVENTIONAL && index>=0 && index<8){
                var result=VkBufferImageCopy.calloc(1,s);
                result.get(0).bufferOffset(16L*guideFrameBytes+(long)index*width*height*4);
                result.get(0).imageSubresource().set(VK_IMAGE_ASPECT_COLOR_BIT,0,0,1);
                result.get(0).imageExtent().set(width,height,1);
                vkCmdCopyImageToBuffer(cmd,image,VK_IMAGE_LAYOUT_GENERAL,guideRead,result);
            }
            if(index>=0){
                long offset=(long)index*guideFrameBytes;
                var imageRegion=VkBufferImageCopy.calloc(1,s);
                imageRegion.get(0).imageSubresource().set(VK_IMAGE_ASPECT_COLOR_BIT,0,0,1);
                imageRegion.get(0).imageExtent().set(width,height,1);
                for(var g:guide){
                    imageRegion.get(0).bufferOffset(offset);
                    vkCmdCopyImageToBuffer(cmd,g.image(),VK_IMAGE_LAYOUT_GENERAL,guideRead,imageRegion);
                    offset+=(long)width*height*g.bytesPerPixel();
                }
                barrier(cmd,s,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_PIPELINE_STAGE_HOST_BIT,VK_ACCESS_TRANSFER_WRITE_BIT,VK_ACCESS_HOST_READ_BIT);
            }
            var region=VkImageCopy.calloc(1,s);
            region.get(0).srcSubresource().set(VK_IMAGE_ASPECT_COLOR_BIT,0,0,1);
            region.get(0).dstSubresource().set(VK_IMAGE_ASPECT_COLOR_BIT,0,0,1);
            region.get(0).extent().set(width,height,1);
            vkCmdCopyImage(cmd,image,VK_IMAGE_LAYOUT_GENERAL,destination,VK_IMAGE_LAYOUT_GENERAL,region);
            barrier(cmd,s,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,VK_ACCESS_TRANSFER_WRITE_BIT,
                VK_ACCESS_MEMORY_READ_BIT|VK_ACCESS_MEMORY_WRITE_BIT);
        }
    }
    private static void vector(ByteBuffer b,Vector3fc v,float w){b.putFloat(v.x()).putFloat(v.y()).putFloat(v.z()).putFloat(w);}
    private static void barrier(VkCommandBuffer cmd, MemoryStack s,int sourceStages,int targetStages,int source,int target){
        var m=VkMemoryBarrier.calloc(1,s);
        m.get(0).sType$Default().srcAccessMask(source).dstAccessMask(target);
        vkCmdPipelineBarrier(cmd,sourceStages,targetStages,0,m,null,null);
    }
    static void check(int result,String msg){if(result!=VK_SUCCESS)throw new IllegalStateException(msg+": "+result);}

    me.snowmii.dlss.api.ImageBinding binding(int i){
        var g=guide[i];
        return new me.snowmii.dlss.api.ImageBinding(g.view(),g.image(),g.format());
    }
    void verifyProbe() {
        try(var s=MemoryStack.stackPush()){
            var ptr=s.mallocPointer(1);
            check(vkMapMemory(device,probeMemory,0,PROBE_BYTES,0,ptr),"probe result map");
            try{
                var a=MemoryUtil.memFloatBuffer(ptr.get(0),PROBE_BYTES/4);
                for(int frame=0;frame<3;frame++){
                    int base=frame*144*8,hits=0;
                    float lo=Float.POSITIVE_INFINITY,hi=0,maxMotion=0;
                    int positive=0;
                    var unique=new java.util.HashSet<Integer>();
                    for(int i=0;i<144;i++){
                        int at=base+i*8;
                        for(int j=0;j<8;j++)if(!Float.isFinite(a.get(at+j)))throw new IllegalStateException("Invalid guide");
                        float z=a.get(at);
                        if(z==0)continue;
                        hits++;
                        float cardinal=Math.abs(a.get(at+1))+Math.abs(a.get(at+2))+Math.abs(a.get(at+3));
                        if(z<0||cardinal!=1||a.get(at+6)!=1f)throw new IllegalStateException("Invalid hit data: "+z+" / "+cardinal);
                        lo=Math.min(lo,z);hi=Math.max(hi,z);
                        float mx=a.get(at+4),my=a.get(at+5);
                        if(mx>20)positive++;
                        maxMotion=Math.max(maxMotion,(float)Math.hypot(mx,my));
                        unique.add((int)a.get(at+7));
                    }
                    System.out.printf("PRISM_GUIDE index=%d hits=%d depth=[%.4f,%.4f] materials=%d maxMotionPx=%.4f positiveX=%d%n",frame,hits,lo,hi,unique.size(),maxMotion,positive);
                    if(hits<80||unique.size()<3||hi<lo+3)throw new IllegalStateException("Not enough visible geometry");
                    if(frame==1?(maxMotion<30||positive<hits*.8):(maxMotion>.02))throw new IllegalStateException("Unexpected reprojection: "+maxMotion+" / "+positive);
                }
            }finally{vkUnmapMemory(device,probeMemory);}
        }
    }

    void exportGuides(java.nio.file.Path path) throws java.io.IOException {
        try(var s=MemoryStack.stackPush();var output=java.nio.channels.FileChannel.open(path, java.nio.file.StandardOpenOption.CREATE_NEW,java.nio.file.StandardOpenOption.WRITE)){
            var ptr=s.mallocPointer(1);
            check(vkMapMemory(device,guideReadMemory,0,16L*guideFrameBytes+8L*width*height*4,0,ptr),"history readback map");
            try{
                var buffer=MemoryUtil.memByteBuffer(ptr.get(0),16*guideFrameBytes+8*width*height*4);
                while(buffer.hasRemaining())output.write(buffer);
            }finally{vkUnmapMemory(device,guideReadMemory);}
        }
    }
    void verifyFullGuides(){
        try(var s=MemoryStack.stackPush()){
            var ptr=s.mallocPointer(1);
            check(vkMapMemory(device,guideReadMemory,0,16L*guideFrameBytes+8L*width*height*4,0,ptr),"full guide results map");
            try{
                var bytes=MemoryUtil.memByteBuffer(ptr.get(0),16*guideFrameBytes).order(ByteOrder.nativeOrder()).order(ByteOrder.nativeOrder());
                int pixels=width*height;
                for(int frame=0;frame<3;frame++){
                    int base=frame*guideFrameBytes, hits=0, positive=0;
                    float maxMotion=0,minDepth=1,maxDepth=0,maxRadiance=0;
                    var colors=new java.util.HashSet<Long>();
                    for(int i=0;i<pixels;i++){
                        int hdr=base+i*8,alb=hdr+pixels*8,spec=alb+pixels*8,nrm=spec+pixels*8;
                        int dep=base+pixels*32+i*4,mov=dep+pixels*4;
                        for(int c=0;c<3;c++){
                            float h=Float.float16ToFloat(bytes.getShort(hdr+2*c)), a=Float.float16ToFloat(bytes.getShort(alb+2*c));
                            if(!Float.isFinite(h)||h<0||!Float.isFinite(a)||a<0||a>1||bytes.getShort(spec+2*c)!=0)
                                throw new IllegalStateException("Invalid radiance or albedo");
                            maxRadiance=Math.max(maxRadiance,h);
                        }
                        float z=bytes.getFloat(dep);
                        if(!Float.isFinite(z)||z<0||z>1)throw new IllegalStateException("Invalid reverse-Z");
                        float mx=Float.float16ToFloat(bytes.getShort(mov)),my=Float.float16ToFloat(bytes.getShort(mov+2));
                        if(!Float.isFinite(mx)||!Float.isFinite(my))throw new IllegalStateException("Invalid motion");
                        if(z>0){
                            hits++;
                            minDepth=Math.min(minDepth,z);maxDepth=Math.max(maxDepth,z);
                            float cardinal=0;
                            for(int c=0;c<3;c++)cardinal+=Math.abs(Float.float16ToFloat(bytes.getShort(nrm+2*c)));
                            if(cardinal!=1||Float.float16ToFloat(bytes.getShort(nrm+6))!=1)
                                throw new IllegalStateException("Invalid primary normal/roughness");
                            if(mx>20)positive++;
                            colors.add(bytes.getLong(alb));
                        }else if(mx!=0||my!=0)throw new IllegalStateException("Sky has undefined-motion probe value");
                        maxMotion=Math.max(maxMotion,(float)Math.hypot(mx,my));
                    }
                    if(hits<pixels/2||hits>=pixels||colors.size()<3||maxRadiance<.25f||!(maxDepth>minDepth))
                        throw new IllegalStateException("Incomplete guide image");
                    if(frame==1?(maxMotion<30||positive<hits*.8):(maxMotion>.02))throw new IllegalStateException("Guide image motion mismatch");
                    System.out.printf("PRISM_GUIDES_FULL frame=%d pixels=%d hits=%d emissiveMax=%.4f reverseZ=[%.5f,%.5f] colors=%d maxMotionPx=%.5f positive=%d%n",frame,pixels,hits,maxRadiance,minDepth,maxDepth,colors.size(),maxMotion,positive);
                }
            }finally{vkUnmapMemory(device,guideReadMemory);}
        }
    }
    public void close(){
        if(denoise!=0)vkDestroyPipeline(device,denoise,null);
        vkDestroyBuffer(device,history,null);
        vkFreeMemory(device,historyMemory,null);
        vkDestroyBuffer(device,guideRead,null);
        vkFreeMemory(device,guideReadMemory,null);
        for(var g:guide){
            vkDestroyImageView(device,g.view(),null);
            vkDestroyImage(device,g.image(),null);
            vkFreeMemory(device,g.memory(),null);
        }
        vkDestroyBuffer(device,probe,null);
        vkFreeMemory(device,probeMemory,null);
        vkDestroyDescriptorPool(device,pool,null);
        vkDestroyPipeline(device,pipeline,null);
        vkDestroyPipelineLayout(device,pipelineLayout,null);
        vkDestroyDescriptorSetLayout(device,layout,null);
        vkDestroyBuffer(device,voxels,null);
        vkFreeMemory(device,voxelMemory,null);
        vkDestroyImageView(device,view,null);
        vkDestroyImage(device,image,null);
        vkFreeMemory(device,imageMemory,null);
    }
}
