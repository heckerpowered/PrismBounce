package prism.primary;

import java.io.IOException;
import java.nio.IntBuffer;
import java.nio.charset.StandardCharsets;
import java.util.*;
import me.snowmii.dlss.api.ImageBinding;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.vulkan.*;
import static org.lwjgl.vulkan.VK10.*;
import static org.lwjgl.util.shaderc.Shaderc.*;

/** Render-thread-owned optional bloom graphs. Frame leases retire them through the native renderer's fences. */
final class NativeBloom {
    private static final System.Logger LOG=System.getLogger(NativeBloom.class.getName());
    private static final int LANES=128, PUSH_BYTES=32;
    private static final long LIVE_BUDGET=512L<<20;
    private static final float THRESHOLD=1;
    private static final float[] WIDTHS={.3f,1,2,10,30,64}, WEIGHTS={.3465f,.138f,.1176f,.066f,.066f,.061f};
    private static final float[] ZERO=new float[8];
    private static final Set<Graph> live=new HashSet<>();
    private static Graph exposure, current;
    private static boolean exposureUnavailable; private static BloomSettings.Mode selected=BloomSettings.Mode.OFF; private static long retryAfter;
    private static String lastStatus="OFF";
    private static VkDevice device;
    private static int width,height;
    private static long allocatedBytes;
    private enum Work {STANDARD, CONVOLUTION, LOCAL_EXPOSURE}
    private record Surface(int width,int height,long image,long memory,long view,long bytes) {}
    private record Pipeline(long descriptors,long layout,long pipeline,int count) {}
    private record Pass(Pipeline pipeline,long set,int x,int y,float[] constants,long[] externalViews) {
        boolean dynamic(){return externalViews!=null;}
    }
    private record Dispatch(Pass pass,long descriptor) {}

    static final class Frame implements AutoCloseable {
        private final Graph graph;
        private final long pool;
        private final List<Dispatch> dispatches;
        private boolean closed;
        Frame(Graph graph,long pool,List<Dispatch> dispatches){this.graph=graph;this.pool=pool;this.dispatches=dispatches;}
        long outputView(){return graph.output.view();}
        ImageBinding outputBinding(){return new ImageBinding(graph.output.view(),graph.output.image(),graph.outputFormat());}
        void record(VkCommandBuffer cmd){
            try(var stack=MemoryStack.stackPush()){
                if(!graph.initialized){
                    var begin=VkImageMemoryBarrier.calloc(graph.images.size(),stack);
                    for(int i=0;i<graph.images.size();i++){
                        begin.get(i).sType$Default().oldLayout(VK_IMAGE_LAYOUT_UNDEFINED).newLayout(VK_IMAGE_LAYOUT_GENERAL)
                            .srcQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED).dstQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED)
                            .dstAccessMask(VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_SHADER_WRITE_BIT).image(graph.images.get(i).image())
                            .subresourceRange().set(VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1);
                    }
                    vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,0,null,null,begin);
                }
                barrier(cmd,stack,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,VK_ACCESS_MEMORY_READ_BIT|VK_ACCESS_MEMORY_WRITE_BIT);
                for(var dispatch:dispatches){
                    var pass=dispatch.pass();var pipeline=pass.pipeline();
                    var push=stack.malloc(PUSH_BYTES);
                    for(float value:pass.constants())push.putFloat(value);
                    push.flip();
                    vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipeline.pipeline());
                    vkCmdBindDescriptorSets(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipeline.layout(),0,stack.longs(dispatch.descriptor()),(IntBuffer)null);
                    vkCmdPushConstants(cmd,pipeline.layout(),VK_SHADER_STAGE_COMPUTE_BIT,0,push);
                    vkCmdDispatch(cmd,pass.x(),pass.y(),1);
                    barrier(cmd,stack,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_ACCESS_SHADER_WRITE_BIT);
                }
                if(!graph.initialized&&graph.work==Work.LOCAL_EXPOSURE)
                    LOG.log(System.Logger.Level.INFO,"PrismBounce Local Exposure: ACTIVE native "+graph.width+"x"+graph.height+" before Bloom");
                graph.initialized=true;
            }
        }
        @Override public void close(){
            if(closed)return;
            closed=true;
            vkDestroyDescriptorPool(graph.device,pool,null);
            graph.frameCount--;
            graph.disposeIfRetired();
        }
    }

    static String status(){return lastStatus;}
    static void reportActive(BloomSettings.Mode mode){
        var graph=current;
        if(mode==BloomSettings.Mode.CONVOLUTION&&graph!=null&&graph.tileCount>0)
            report("CONVOLUTION (native "+graph.width+"x"+graph.height+", "+graph.tileCount+" overlap-save tiles, FFT "+graph.tileFft+", halo "+FogGlowKernel.RADIUS_PIXELS+", "+graph.normal.size()+" dispatches)",false);
        else report(mode.name(),false);
    }
    static void reportDisplayFallback(BloomSettings.Mode mode,int width,int height,String reason){
        retryAfter=System.nanoTime()+2_000_000_000L;
        report("OFF ("+mode+" display unavailable at "+width+"x"+height+": "+reason+")",true);
    }

    /** No commands have been recorded when this method declines bloom. */
    static Frame prepare(VkDevice requestedDevice,ImageBinding source,int w,int h,BloomSettings.Mode mode){
        if(device!=requestedDevice||width!=w||height!=h||selected!=mode){
            retireCurrent();
            device=requestedDevice;width=w;height=h;selected=mode;retryAfter=0;
        }
        if(mode==BloomSettings.Mode.OFF){report("OFF",false);return null;}
        if(retryAfter!=0&&System.nanoTime()-retryAfter<0)return null;
        try{
            if(current==null){
                current=new Graph(requestedDevice,w,h,mode==BloomSettings.Mode.CONVOLUTION?Work.CONVOLUTION:Work.STANDARD);
                live.add(current);
            }
            return current.prepare(source.view());
        }catch(BloomUnavailable unavailable){
            retryAfter=System.nanoTime()+2_000_000_000L;
            report("OFF ("+mode+" unavailable at "+w+"x"+h+": "+unavailable.getMessage()+")",true);
            return null;
        }
    }
    // Uses the same compute image lifetime, descriptors and fence retirement as Bloom.
    static Frame prepareLocalExposure(VkDevice device,ImageBinding source,int w,int h){
        if(!Boolean.getBoolean("prism.localExposure"))return null;
        if(exposure!=null&&(exposure.device!=device||exposure.width!=w||exposure.height!=h))retireExposure();
        if(exposureUnavailable)return null;
        try{
            if(exposure==null){exposure=new Graph(device,w,h,Work.LOCAL_EXPOSURE);live.add(exposure);}
            return exposure.prepare(source.view());
        }catch(BloomUnavailable failure){
            exposureUnavailable=true;retireExposure();
            LOG.log(System.Logger.Level.WARNING,"PrismBounce Local Exposure unavailable: "+failure.getMessage());
            return null;
        }
    }
    private static void retireExposure(){
        if(exposure!=null){var old=exposure;exposure=null;old.retired=true;old.disposeIfRetired();}
    }

    private static void report(String value,boolean warning){
        if(value.equals(lastStatus))return;
        lastStatus=value;
        LOG.log(warning?System.Logger.Level.WARNING:System.Logger.Level.INFO,"PrismBounce Bloom: {0}",value);
    }
    private static void retireCurrent(){
        var old=current;current=null;
        if(old!=null){old.retired=true;old.disposeIfRetired();}
    }
    static void close(){
        retireCurrent();retireExposure();exposureUnavailable=false;
        // PrimaryWorld waits the device idle, then drains frame leases before calling RrDisplay.close().
        device=null;width=height=0;retryAfter=0;
        lastStatus="OFF (no native RR frame)";
        if(!live.isEmpty())LOG.log(System.Logger.Level.WARNING,"PrismBounce Bloom closed with pending render leases");
    }
    private static final class Graph {
        final VkDevice device;
        final int width,height,maxX,maxY;
        final Work work;
        final List<Surface> images=new ArrayList<>();
        final Map<String,Pipeline> pipelines=new HashMap<>();
        final List<Pass> normal=new ArrayList<>(),initial=new ArrayList<>();
        final long descriptors;
        Surface output;
        boolean initialized,retired;
        int frameCount,tileCount,tileFft;

        Graph(VkDevice device,int w,int h,Work work){
            this.device=device;this.width=w;this.height=h;this.work=work;
            try(var stack=MemoryStack.stackPush()){
                var props=VkPhysicalDeviceProperties.calloc(stack);
                vkGetPhysicalDeviceProperties(device.getPhysicalDevice(),props);
                var lim=props.limits();
                maxX=lim.maxComputeWorkGroupCount(0);maxY=lim.maxComputeWorkGroupCount(1);
                boolean localExposure=work==Work.LOCAL_EXPOSURE;
                boolean convolution=work==Work.CONVOLUTION;
                int fft=convolution?fftExtent(w,h):0;
                if(w<1||h<1||Math.max(w,h)>lim.maxImageDimension2D()
                    ||lim.maxComputeWorkGroupInvocations()<LANES||lim.maxComputeWorkGroupSize(0)<LANES
                    ||lim.maxComputeWorkGroupSize(1)<8||lim.maxPerStageDescriptorStorageImages()<((convolution||localExposure)?4:3)
                    ||lim.maxDescriptorSetStorageImages()<((convolution||localExposure)?4:3)
                    ||lim.maxComputeSharedMemorySize()<(convolution?16*fft:localExposure?16384:12288))
                    throw new BloomUnavailable("insufficient compute or image limits");
                requireStorage(stack,VK_FORMAT_R16G16B16A16_SFLOAT);
                if(convolution||localExposure)requireStorage(stack,VK_FORMAT_R32G32B32A32_SFLOAT);
                descriptors=createPool(device,32,96);
                try {
                    if(localExposure)localExposure();else if(convolution)convolution(fft);else standard();
                }catch(RuntimeException failure){dispose();throw failure;}
            }
        }

        private void requireStorage(MemoryStack stack,int format){
            var info=VkFormatProperties.calloc(stack);
            vkGetPhysicalDeviceFormatProperties(device.getPhysicalDevice(),format,info);
            if((info.optimalTilingFeatures()&VK_FORMAT_FEATURE_STORAGE_IMAGE_BIT)==0)
                throw new BloomUnavailable("storage image format "+format+" unavailable");
        }

        int outputFormat(){return work==Work.CONVOLUTION?VK_FORMAT_R32G32B32A32_SFLOAT:VK_FORMAT_R16G16B16A16_SFLOAT;}
        private void localExposure(){
            int fw=(width+3)/4,fh=(height+3)/4;
            var field=floatSurface(fw,fh);
            var grid=floatSurface(((fw+63)/64)*32,(fh+63)/64);
            var reduced=halfSurface((fw+7)/8,(fh+7)/8);
            float radius=Math.clamp(reduced.width()*50f*.005f,.0001f,127f);
            var horizontal=halfSurface(radius>=7?half(reduced.width()):reduced.width(),reduced.height());
            var blurred=halfSurface(reduced.width(),reduced.height());
            output=halfSurface(width,height);
            add(normal,"local_meter",tiles(field.width()),tiles(field.height()),ZERO,0,field.view());
            add(normal,"local_bilateral",grid.width()/32,grid.height(),ZERO,field.view(),grid.view());
            add(normal,"local_blur_setup",tiles(reduced.width()),tiles(reduced.height()),ZERO,field.view(),reduced.view());
            add(normal,"local_blur",tiles(horizontal.width()),tiles(horizontal.height()),new float[]{1,radius,0,0,0,0,0,0},reduced.view(),horizontal.view());
            add(normal,"local_blur",tiles(blurred.width()),tiles(blurred.height()),new float[]{0,radius,0,0,0,0,0,0},horizontal.view(),blurred.view());
            add(normal,"local_apply",tiles(output.width()),tiles(output.height()),new float[]{.8f,.8f,1,.6f,0,0,0,0},0,grid.view(),blurred.view(),output.view());
        }
        private void standard(){
            var half=halfSurface(half(width),half(height));
            var setup=halfSurface(half.width(),half.height());
            output=halfSurface(width,height);
            var levels=new Surface[6];var horizontal=new Surface[6];var combined=new Surface[6];
            var input=setup;
            addFlat("bloom_downsample",half,ZERO,0,half.view());
            addFlat("bloom_setup",setup,new float[]{THRESHOLD,0,0,0,0,0,0,0},half.view(),setup.view());
            for(int i=0;i<6;i++){
                var level=halfSurface(half(input.width()),half(input.height()));
                levels[i]=level;combined[i]=halfSurface(level.width(),level.height());
                horizontal[i]=halfSurface(radius(level,i)>=7?half(level.width()):level.width(),level.height());
                addFlat("bloom_downsample",level,new float[]{1,0,0,0,0,0,0,0},input.view(),level.view());
                input=level;
            }
            for(int i=5;i>=0;i--){
                float r=radius(levels[i],i),gain=.675f/6*WEIGHTS[i];
                var h=horizontal[i];var c=combined[i];
                addGroups("bloom_gaussian_h",groups(h.width())*h.height(),new float[]{r,-16.7f,0,0,1,1,1,0},
                    levels[i].view(),h.view());
                addGroups("bloom_fused_v",groups(c.height())*c.width(),new float[]{r,-16.7f,i<5?1:0,0,gain,gain,gain,0},
                    h.view(),i<5?combined[i+1].view():h.view(),c.view());
            }
            addFlat("bloom_resize",output,ZERO,combined[0].view(),output.view());
        }

        private void convolution(int fft){
            if(fft>maxX)throw new BloomUnavailable("FFT dispatch exceeds device limits");
            var a=floatSurface(fft,fft);var b=floatSurface(fft,fft);
            var spectrum=floatSurface(fft,fft);var twiddle=floatSurface(fft,1);
            output=floatSurface(width,height);
            String prefix="fft_"+fft+"_";
            float angle=FogGlowKernel.degreesPerPixel(height);
            float norm=FogGlowKernel.inverseMass(angle);
            int radius=FogGlowKernel.RADIUS_PIXELS;
            int taps=radius*2+1;
            var prefixMass=floatSurface(taps,taps);var rowMass=floatSurface(taps,taps);
            add(initial,"fog_glow_spatial",fft/8,fft/8,new float[]{angle,norm,radius*radius,radius,0,0,0,0},twiddle.view(),a.view(),prefixMass.view());
            add(initial,"fog_glow_prefix",tiles(taps),tiles(taps),ZERO,prefixMass.view(),rowMass.view());
            add(initial,"fog_glow_prefix",tiles(taps),tiles(taps),new float[]{Float.intBitsToFloat(1),0,0,0,0,0,0,0},rowMass.view(),prefixMass.view());
            add(initial,prefix+"h_forward",fft,1,ZERO,a.view(),twiddle.view(),b.view());
            add(initial,"fog_glow_transpose",fft/8,fft/8,ZERO,b.view(),a.view());
            add(initial,prefix+"h_forward",fft,1,ZERO,a.view(),twiddle.view(),b.view());
            add(initial,"fog_glow_transpose",fft/8,fft/8,ZERO,b.view(),spectrum.view());
            if(Math.max(width,height)>fft-FogGlowKernel.FFT_PADDING){
                convolutionTiled(FogGlowTilePlan.over(width,height,fft,radius),prefix,a,b,twiddle,spectrum,prefixMass);
                return;
            }
            var scatterRG=floatSurface(width,height);var scatterRGB=floatSurface(width,height);
            for(int pair=0;pair<2;pair++){
                boolean first=pair==0;
                // Fog Glow preset processes the entire HDR signal without highlight boost or a threshold.
                float[] pack=first?new float[]{0,0,0,0,1,0,0,1}:new float[]{0,0,0,0,0,0,1,0};
                add(normal,"convolution_pack",fft/8,fft/8,pack,0,a.view());
                add(normal,prefix+"h_forward",fft,1,ZERO,a.view(),twiddle.view(),b.view());
                add(normal,prefix+"fused_v",fft,1,ZERO,b.view(),twiddle.view(),spectrum.view(),a.view());
                add(normal,prefix+"h_inverse",fft,1,ZERO,a.view(),twiddle.view(),b.view());
                float gain=FogGlowKernel.INTENSITY;
                float[] crop=first?new float[]{0,0,0,0,gain,gain,0,0}:new float[]{0,0,Float.intBitsToFloat(1),0,0,0,gain,0};
                add(normal,"convolution_crop",tiles(width),tiles(height),crop,b.view(),
                    first?output.view():scatterRG.view(),first?scatterRG.view():scatterRGB.view());
            }
            add(normal,"fog_glow_delta",tiles(width),tiles(height),new float[]{Float.intBitsToFloat(radius),FogGlowKernel.INTENSITY,0,0,0,0,0,0},
                0,scatterRGB.view(),prefixMass.view(),output.view());
        }

        private void convolutionTiled(FogGlowTilePlan plan,String prefix,Surface a,Surface b,
                                      Surface twiddle,Surface spectrum,Surface prefixMass){
            tileCount=plan.tiles().size();tileFft=plan.fft();
            int fft=plan.fft(),radius=plan.radius();
            int start=normal.size();
            for(var tile:plan.tiles()){
                boolean firstTile=normal.size()==start;
                float[] region={bits(tile.x()),bits(tile.y()),bits(tile.width()),bits(tile.height()),
                    bits(radius),FogGlowKernel.INTENSITY,0,0};
                int gx=tiles(tile.width()),gy=tiles(tile.height());
                for(int pair=0;pair<2;pair++){
                    boolean first=pair==0;
                    int templateSlot=start+pair*5;
                    float[] pack={bits(tile.x()),bits(tile.y()),bits(radius),0,
                        first?1:0,0,first?0:1,first?1:0};
                    if(firstTile){
                        add(normal,"fog_glow_tile_pack",fft/8,fft/8,pack,0,a.view());
                        add(normal,prefix+"h_forward",fft,1,ZERO,a.view(),twiddle.view(),b.view());
                        add(normal,prefix+"fused_v",fft,1,ZERO,b.view(),twiddle.view(),spectrum.view(),a.view());
                        add(normal,prefix+"h_inverse",fft,1,ZERO,a.view(),twiddle.view(),b.view());
                        if(first)add(normal,"fog_glow_tile_rg",gx,gy,region,b.view(),output.view());
                        else add(normal,"fog_glow_tile_finish",gx,gy,region,b.view(),0,prefixMass.view(),output.view());
                    }else{
                        var packPass=normal.get(templateSlot);
                        normal.add(new Pass(packPass.pipeline(),packPass.set(),packPass.x(),packPass.y(),pack,packPass.externalViews()));
                        for(int i=1;i<=3;i++)normal.add(normal.get(templateSlot+i));
                        var crop=normal.get(templateSlot+4);
                        normal.add(new Pass(crop.pipeline(),crop.set(),gx,gy,region,crop.externalViews()));
                    }
                }
            }
        }

        private static float bits(int value){return Float.intBitsToFloat(value);}
        private void addFlat(String name,Surface surface,float[] constants,long... views){
            addGroups(name,groups(checkedArea(surface.width(),surface.height())),constants,views);
        }
        private void addGroups(String name,int total,float[] constants,long... views){
            int x=Math.min(maxX,total),y=1+(total-1)/x;
            add(normal,name,x,y,constants,views);
        }
        private void add(List<Pass> list,String name,int x,int y,float[] constants,long... views){
            if(x<1||y<1||x>maxX||y>maxY)throw new BloomUnavailable("dispatch exceeds device limits");
            var p=pipelines.computeIfAbsent(name,k->createPipeline(device,k,views.length));
            boolean dynamic=Arrays.stream(views).anyMatch(view->view==0);
            list.add(new Pass(p,dynamic?0:bind(device,descriptors,p,views),x,y,constants,dynamic?views:null));
        }
        private Frame prepare(long sourceView){
            var pool=createPool(device,3,8);
            var reuse=tileCount>0?new IdentityHashMap<long[],Long>():null;
            try{
                var dispatches=new ArrayList<Dispatch>(initial.size()+normal.size());
                if(!initialized)for(var pass:initial)dispatches.add(new Dispatch(pass,pass.set()));
                for(var pass:normal){
                    long set=pass.set();
                    if(pass.dynamic()){
                        var reuseKey=pass.externalViews();
                        Long cached=reuse==null?null:reuse.get(reuseKey);
                        if(cached!=null)set=cached;
                        else{
                            var views=reuseKey.clone();
                            for(int i=0;i<views.length;i++)if(views[i]==0)views[i]=sourceView;
                            set=bind(device,pool,pass.pipeline(),views);
                            if(reuse!=null)reuse.put(reuseKey,set);
                        }
                    }
                    dispatches.add(new Dispatch(pass,set));
                }
                frameCount++;
                return new Frame(this,pool,dispatches);
            }catch(RuntimeException failure){vkDestroyDescriptorPool(device,pool,null);throw failure;}
        }

        private Surface halfSurface(int w,int h){return surface(w,h,VK_FORMAT_R16G16B16A16_SFLOAT);}
        private Surface floatSurface(int w,int h){return surface(w,h,VK_FORMAT_R32G32B32A32_SFLOAT);}
        private Surface surface(int w,int h,int format){
            long image=0,memory=0,view=0;
            try(var stack=MemoryStack.stackPush()){
                var info=VkImageCreateInfo.calloc(stack).sType$Default().imageType(VK_IMAGE_TYPE_2D)
                    .format(format).mipLevels(1).arrayLayers(1).samples(VK_SAMPLE_COUNT_1_BIT).tiling(VK_IMAGE_TILING_OPTIMAL)
                    .usage(VK_IMAGE_USAGE_STORAGE_BIT).sharingMode(VK_SHARING_MODE_EXCLUSIVE).initialLayout(VK_IMAGE_LAYOUT_UNDEFINED);
                info.extent().set(w,h,1);
                var out=stack.mallocLong(1);
                check(vkCreateImage(device,info,null,out),"create intermediate");
                image=out.get(0);
                var req=VkMemoryRequirements.calloc(stack);
                vkGetImageMemoryRequirements(device,image,req);
                if(req.size()>LIVE_BUDGET-allocatedBytes)throw new BloomUnavailable("512 MiB live resource budget");
                var props=VkPhysicalDeviceMemoryProperties.calloc(stack);
                vkGetPhysicalDeviceMemoryProperties(device.getPhysicalDevice(),props);
                int type=0;
                while(type<props.memoryTypeCount()&&((req.memoryTypeBits()>>>type&1)==0 ||
                    (props.memoryTypes(type).propertyFlags()&VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT)==0))type++;
                if(type==props.memoryTypeCount())throw new BloomUnavailable("device-local memory type missing");
                check(vkAllocateMemory(device,VkMemoryAllocateInfo.calloc(stack).sType$Default()
                    .allocationSize(req.size()).memoryTypeIndex(type),null,out),"allocate intermediate");
                memory=out.get(0);
                check(vkBindImageMemory(device,image,memory,0),"bind intermediate");
                var vi=VkImageViewCreateInfo.calloc(stack).sType$Default().image(image).viewType(VK_IMAGE_VIEW_TYPE_2D).format(format);
                vi.subresourceRange().set(VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1);
                check(vkCreateImageView(device,vi,null,out),"create intermediate view");
                view=out.get(0);
                var result=new Surface(w,h,image,memory,view,req.size());
                images.add(result);
                allocatedBytes+=result.bytes();
                return result;
            }catch(RuntimeException failure){
                if(view!=0)vkDestroyImageView(device,view,null);
                if(image!=0)vkDestroyImage(device,image,null);
                if(memory!=0)vkFreeMemory(device,memory,null);
                throw failure;
            }
        }
        private void disposeIfRetired(){
            if(retired&&frameCount==0)dispose();
        }
        private void dispose(){
            live.remove(this);
            vkDestroyDescriptorPool(device,descriptors,null);
            for(var p:pipelines.values()){
                vkDestroyPipeline(device,p.pipeline(),null);
                vkDestroyPipelineLayout(device,p.layout(),null);
                vkDestroyDescriptorSetLayout(device,p.descriptors(),null);
            }
            for(var i:images){
                vkDestroyImageView(device,i.view(),null);
                vkDestroyImage(device,i.image(),null);
                vkFreeMemory(device,i.memory(),null);
                allocatedBytes-=i.bytes();
            }
        }
    }

    static int fftExtent(int w,int h){
        if(w<1||h<1)throw new BloomUnavailable("invalid render extent");
        int longest=Math.max(w,h);
        if(longest<=1024-FogGlowKernel.FFT_PADDING)return 1024;
        return 2048; // Larger extents use overlap-save, not a larger FFT or a downsample.
    }
    private static float radius(Surface level,int i){return Math.clamp(level.width()*WIDTHS[i]*4*.005f,.00001f,31f);}
    private static int half(int n){return 1+(n-1)/2;}
    private static int tiles(int n){return 1+(n-1)/8;}
    private static int groups(int n){return 1+(n-1)/LANES;}
    private static int checkedArea(int w,int h){
        long area=(long)w*h;if(area>Integer.MAX_VALUE)throw new BloomUnavailable("storage image area exceeds shader index range");
        return (int)area;
    }

    private static long createPool(VkDevice device,int sets,int descriptors){
        try(var stack=MemoryStack.stackPush()){
            var sizes=VkDescriptorPoolSize.calloc(1,stack);
            sizes.get(0).type(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(descriptors);
            var out=stack.mallocLong(1);
            check(vkCreateDescriptorPool(device,VkDescriptorPoolCreateInfo.calloc(stack).sType$Default()
                .maxSets(sets).pPoolSizes(sizes),null,out),"create descriptor pool");
            return out.get(0);
        }
    }
    private static long bind(VkDevice device,long pool,Pipeline pipeline,long[] views){
        try(var stack=MemoryStack.stackPush()){
            var out=stack.mallocLong(1);
            check(vkAllocateDescriptorSets(device,VkDescriptorSetAllocateInfo.calloc(stack).sType$Default()
                .descriptorPool(pool).pSetLayouts(stack.longs(pipeline.descriptors())),out),"allocate descriptor set");
            long set=out.get(0);
            var writes=VkWriteDescriptorSet.calloc(views.length,stack);
            var infos=VkDescriptorImageInfo.calloc(views.length,stack);
            for(int i=0;i<views.length;i++){
                infos.get(i).imageView(views[i]).imageLayout(VK_IMAGE_LAYOUT_GENERAL);
                writes.get(i).sType$Default().dstSet(set).dstBinding(i).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE)
                    .descriptorCount(1).pImageInfo(VkDescriptorImageInfo.create(infos.get(i).address(),1));
            }
            vkUpdateDescriptorSets(device,writes,null);
            return set;
        }
    }
    private static Pipeline createPipeline(VkDevice device,String shader,int count){
        long module=0,descriptors=0,layout=0;
        long compiler=shaderc_compiler_initialize(),result=0;
        if(compiler==0)throw new BloomUnavailable("shader compiler unavailable");
        try(var stack=MemoryStack.stackPush();var in=NativeBloom.class.getResourceAsStream("/bloom/"+shader+".comp")){
            if(in==null)throw new BloomUnavailable("shader resource missing: "+shader);
            String source=new String(in.readAllBytes(),StandardCharsets.UTF_8);
            result=shaderc_compile_into_spv(compiler,source,shaderc_compute_shader,shader+".comp","main",0);
            if(result==0||shaderc_result_get_compilation_status(result)!=shaderc_compilation_status_success)
                throw new BloomUnavailable(result==0?"shader compilation failed: "+shader:shaderc_result_get_error_message(result));
            var out=stack.mallocLong(1);
            check(vkCreateShaderModule(device,VkShaderModuleCreateInfo.calloc(stack).sType$Default()
                .pCode(shaderc_result_get_bytes(result)),null,out),"create shader module");
            module=out.get(0);
            var bindings=VkDescriptorSetLayoutBinding.calloc(count,stack);
            for(int i=0;i<count;i++)bindings.get(i).binding(i).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE)
                .descriptorCount(1).stageFlags(VK_SHADER_STAGE_COMPUTE_BIT);
            check(vkCreateDescriptorSetLayout(device,VkDescriptorSetLayoutCreateInfo.calloc(stack).sType$Default()
                .pBindings(bindings),null,out),"create descriptor layout");
            descriptors=out.get(0);
            var push=VkPushConstantRange.calloc(1,stack);
            push.get(0).offset(0).size(PUSH_BYTES).stageFlags(VK_SHADER_STAGE_COMPUTE_BIT);
            check(vkCreatePipelineLayout(device,VkPipelineLayoutCreateInfo.calloc(stack).sType$Default()
                .pSetLayouts(stack.longs(descriptors)).pPushConstantRanges(push),null,out),"create pipeline layout");
            layout=out.get(0);
            var ci=VkComputePipelineCreateInfo.calloc(1,stack);
            ci.get(0).sType$Default().layout(layout).basePipelineIndex(-1).stage().sType$Default()
                .stage(VK_SHADER_STAGE_COMPUTE_BIT).module(module).pName(stack.UTF8("main"));
            check(vkCreateComputePipelines(device,0,ci,null,out),"create "+shader+" pipeline");
            return new Pipeline(descriptors,layout,out.get(0),count);
        }catch(IOException|RuntimeException failure){
            if(layout!=0)vkDestroyPipelineLayout(device,layout,null);
            if(descriptors!=0)vkDestroyDescriptorSetLayout(device,descriptors,null);
            if(failure instanceof RuntimeException exception)throw exception;
            throw new BloomUnavailable("cannot read shader "+shader);
        }finally{
            if(module!=0)vkDestroyShaderModule(device,module,null);
            if(result!=0)shaderc_result_release(result);
            shaderc_compiler_release(compiler);
        }
    }

    private static void barrier(VkCommandBuffer cmd,MemoryStack stack,int source,int access){
        var memory=VkMemoryBarrier.calloc(1,stack);
        memory.get(0).sType$Default().srcAccessMask(access).dstAccessMask(VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_SHADER_WRITE_BIT);
        vkCmdPipelineBarrier(cmd,source,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,0,memory,null,null);
    }
    private static void check(int result,String what){
        if(result==VK_ERROR_DEVICE_LOST)throw new IllegalStateException(what+": Vulkan device lost");
        if(result!=VK_SUCCESS)throw new BloomUnavailable(what+": VkResult "+result);
    }
    private static final class BloomUnavailable extends RuntimeException{
        BloomUnavailable(String message){super(message);}
    }
}
