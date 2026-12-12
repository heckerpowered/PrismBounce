package prism.primary;

import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayDeque;
import java.util.ArrayList;
import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.renderpearl.api.GpuFormat;
import com.mojang.renderpearl.api.commands.GpuFence;
import com.mojang.renderpearl.backend.vulkan.VulkanCommandEncoder;
import com.mojang.renderpearl.backend.vulkan.VulkanGpuTexture;
import com.mojang.renderpearl.frontend.FrontendCommandEncoder;
import me.snowmii.dlss.api.*;
import me.snowmii.dlss.render.SceneResources;
import net.fabricmc.api.ClientModInitializer;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.GameRenderer;
import org.joml.Matrix4f;
import org.joml.Vector3f;
import org.joml.Vector4f;
import prism.nativeemission.NativeEmissionSceneBuffer;
import static org.lwjgl.vulkan.VK10.vkEndCommandBuffer;

public final class PrimaryWorld implements ClientModInitializer {
    private record Options(Path scene, String dimension, double ox, double oy, double oz, float skyScale, int samples) {
        static Options read(Path path) throws java.io.IOException {
            var properties=new java.util.Properties();
            try(var reader=Files.newBufferedReader(path)){properties.load(reader);}
            String dimension=properties.getProperty("dimension","");
            if(dimension.isBlank())throw new IllegalArgumentException("Scene dimension must be specified");
            return new Options(path.toAbsolutePath().getParent(),dimension,
                number(properties,"origin.x",0,-Double.MAX_VALUE,Double.MAX_VALUE),
                number(properties,"origin.y",0,-Double.MAX_VALUE,Double.MAX_VALUE),
                number(properties,"origin.z",0,-Double.MAX_VALUE,Double.MAX_VALUE),
                (float)number(properties,"skyScale",1,0,16),
                Integer.parseInt(properties.getProperty("samples","1")));
        }
        private static double number(java.util.Properties p,String key,double fallback,double minimum,double maximum){
            double n=Double.parseDouble(p.getProperty(key,Double.toString(fallback)));
            if(!Double.isFinite(n)||n<minimum||n>maximum)throw new IllegalArgumentException(key);
            return n;
        }
    }
    private record Pending(GpuFence fence, ArrayList<Runnable> disposers) {
        void close(){fence.close();disposers.forEach(Runnable::run);}
    }
    private static Options options;
    private static PrimaryCompute program,alternate,lastView;
    private static final VcmScreenshots photos=new VcmScreenshots();
    private static AsyncRrTimeline async;
    private static boolean lastRequested,displayedThisFrame,observedNativeRr;
    private static String asyncBlocked;

    static String asyncStatus(){
        if(async!=null)return "on (next-frame PT on independent compute)";
        if(!AsyncRrOptions.requested())return "off";
        if(asyncBlocked!=null)return "synchronous ("+asyncBlocked+")";
        return "synchronous (waiting for native RR)";
    }
    private record CapturedScene(int[] words,NativeRayData rays){}
    private static CapturedScene captured;
    private static HardwareScene acceleration;
    private static boolean rayFallback;
    private static org.lwjgl.vulkan.VkDevice device;
    private static boolean priorRrEnabled;
    private static RayReconstructionGuides guides;
    private static final ArrayDeque<Pending> pending=new ArrayDeque<>();
    private static ArrayList<Runnable> disposers=new ArrayList<>();
    private static Object world;
    private static int width,height,frame;
    private static Vector3f prevForward;
    private static float prevX,prevY,prevZ,prevFov;

    @Override public void onInitializeClient(){
        String config=System.getProperty("prism.native.scene");
        if(config==null)return;
        try{options=Options.read(Path.of(config));}
        catch(java.io.IOException e){throw new java.io.UncheckedIOException("Cannot read native scene configuration",e);}
        if(options.samples()<1 || options.samples()>64)throw new IllegalArgumentException("samples must be 1..64");
        RayReconstruction.guides=()->guides;
    }

    public static me.snowmii.dlss.render.DlssJitterOffset frameJitter(me.snowmii.dlss.render.DlssJitterOffset vanilla){
        if(!hasGuides())return vanilla;
        int jitter=SamplePattern.jitter(frame);
        return new me.snowmii.dlss.render.DlssJitterOffset(vanilla.getIndex(),
            SamplePattern.offset(jitter),SamplePattern.offset(jitter>>>16),vanilla.getRenderDimensions());
    }
    public static boolean hasGuides(){return guides!=null;}
    public static SceneResources strictScene(){return new SceneResources(guides.getNoisyColor(),guides.getDepth());}
    public static boolean replaceWorld(){
        var mc=Minecraft.getInstance();
        return options!=null && mc.level!=null && mc.player!=null &&
            options.dimension().equals(mc.level.dimension().identifier().toString());
    }

    private static VulkanCommandEncoder encoder(){
        var enc=RenderSystem.getDevice().createCommandEncoder();
        var backend=enc instanceof FrontendCommandEncoder frontend?frontend.backend():enc;
        if(!(backend instanceof VulkanCommandEncoder vk))throw new IllegalStateException("Native PrismBounce requires Vulkan");
        return vk;
    }

    private static CapturedScene snapshot(Minecraft mc) throws java.io.IOException {
        var id=net.minecraft.resources.Identifier.withDefaultNamespace("textures/environment/clouds.png");
        int[] cloudWords;
        try(var in=mc.getResourceManager().getResourceOrThrow(id).open();
            var cloud=com.mojang.blaze3d.platform.NativeImage.read(in)){
            int w=cloud.getWidth(),h=cloud.getHeight();
            cloudWords=new int[2+Math.multiplyExact(w,h)];
            cloudWords[0]=w;cloudWords[1]=h;
            for(int z=0;z<h;z++)for(int x=0;x<w;x++)cloudWords[2+z*w+x]=cloud.getPixel(x,z)>>>24;
        }
        Path scene=options.scene();
        byte[] mesh=Files.readAllBytes(scene.resolve("geometry.pbm"));
        byte[] materials=Files.readAllBytes(scene.resolve("materials.mtl"));
        NativeRayData rays=null;
        try{rays=NativeRayData.read(scene,mesh,materials);}
        catch(java.io.IOException | IllegalArgumentException invalid){
            if(NativeRayData.mode()==NativeRayData.Mode.RequireHardware)throw invalid;
            System.out.printf("PRISM_NATIVE_RAYS_METADATA_FALLBACK %s%n",invalid.getMessage());
        }
        if(rays!=null)cloudWords=rays.addContacts(cloudWords);
        FogGlassPlanes.applyOpticalSidecar(scene,materials);
        var packed=NativeEmissionSceneBuffer.pack(mesh,materials,
            Files.readAllBytes(scene.resolve("emission.pbe")),cloudWords).words();
        var output=new int[packed.remaining()];
        packed.get(output);
        int glass = output.length;
        output = FogGlassPlanes.append(output);
        int lights = output.length;
        output = LightTree.append(output);
        int ranks = output.length;
        output = SamplePattern.appendRanks(output);
        int far = 0;
        String fields = System.getProperty("prism.native.farField");
        if (fields != null) {
            if (!mc.level.dimension().equals(net.minecraft.world.level.Level.OVERWORLD))
                throw new IllegalArgumentException("Far terrain requires the Overworld");
            var server = mc.getSingleplayerServer();
            Long seed = server == null ? Long.getLong("prism.far.serverSeed") : Long.valueOf(server.overworld().getSeed());
            far = output.length;
            output = TerrainField.append(output, fields, seed, options.ox(), options.oy(), options.oz());
        }
        int transport = output.length;
        output = TransportTables.append(output, scene, options.oy());
        int end = output.length + 1;
        output = java.util.Arrays.copyOf(output, Math.addExact(end, 4));
        output[end-1] = transport;
        output[end] = glass;
        output[end+1] = lights;
        output[end+2] = ranks;
        output[end+3] = far;
        return new CapturedScene(output,rays);
    }

    private static PrimaryCompute createRenderer(int w,int h)throws Exception{
        var mode=NativeRayData.mode();
        var requested=RayVariants.requested();
        System.out.printf("PRISM_NATIVE_REQUESTED backend=%s dispatch=%s clustered=%b partitioned=%b swizzleWidth=%d asyncRr=%b%n",
            mode,PathDispatch.selected(),requested.clustered(),requested.partitioned(),WorkgroupSwizzle.requestedWidth(),AsyncRrOptions.requested());
        boolean useContacts=captured.rays()!=null;
        if(mode!=NativeRayData.Mode.Software&&!rayFallback){
            String unavailable=!useContacts?"scene has no verified section/contact sidecars":
                !HardwareScene.available(device)?"logical device has no KHR ray query":null;
            if(unavailable==null){
                try{
                    if(acceleration==null)acceleration=buildHardwareScene();
                    try{
                        return createHardwareProgram(w,h);
                    }catch(Exception e){
                        if(deviceLost(e))throw e;
                        if(acceleration.hasMicromap()){
                            System.out.printf("PRISM_OMM_DISABLED reason=pipeline: %s%n",e.getMessage());
                        }else if(acceleration.clustered()||acceleration.partitioned()){
                            System.out.printf("PRISM_AS_FALLBACK backend=standard-khr reason=accelerated pipeline validation failed: %s%n",e.getMessage());
                        }else throw e;
                        closeAcceleration();
                        acceleration=new HardwareScene(device,captured.words(),captured.rays().withoutOpacity(),RayVariants.STANDARD);
                        return createHardwareProgram(w,h);
                    }
                }catch(Exception failure){
                    if(mode==NativeRayData.Mode.RequireHardware || deviceLost(failure))throw failure;
                    if(acceleration!=null){acceleration.close();acceleration=null;}
                    unavailable=failure.getMessage();
                }
            }
            if(mode==NativeRayData.Mode.RequireHardware)throw new IllegalStateException(unavailable);
            System.out.printf("PRISM_NATIVE_RAYS backend=software fallback=%s%n",unavailable);
            rayFallback=true;
        }
        if(requested.usesAlternateAcceleration())
            System.out.println("PRISM_AS_FALLBACK reason=software backend cannot use CLAS or PTLAS");
        PathDispatch dispatch=PathDispatch.resolved(false,false,RayVariants.STANDARD);
        var renderer=new PrimaryCompute(device,w,h,captured.words(),null,useContacts,dispatch);
        System.out.printf("PRISM_NATIVE_EFFECTIVE backend=software dispatch=%s clustered=false partitioned=false swizzleWidth=%d%n",
            dispatch,dispatch.swizzleWidth(false));
        return renderer;
    }

    private static PrimaryCompute createHardwareProgram(int w,int h)throws Exception{
        var caps=device.getCapabilities();
        var active=new RayVariants(acceleration.clustered(),acceleration.partitioned());
        var dispatch=PathDispatch.resolved(true,caps.VK_KHR_ray_tracing_pipeline
            &&caps.VK_EXT_ray_tracing_invocation_reorder && caps.vkCmdTraceRaysKHR!=0,active);
        PrimaryCompute renderer;
        try{
            renderer=new PrimaryCompute(device,w,h,captured.words(),acceleration,true,dispatch);
        }catch(Exception e){
            if(!dispatch.isRayGen()||deviceLost(e))throw e;
            System.out.printf("PRISM_SER_FALLBACK dispatch=compute reason=%s%n",e.getMessage());
            dispatch=PathDispatch.Compute;
            renderer=new PrimaryCompute(device,w,h,captured.words(),acceleration,true,dispatch);
        }
        int swizzle=dispatch.swizzleWidth(true);
        if(WorkgroupSwizzle.requestedWidth()!=0&&swizzle==0)
            System.out.println("PRISM_SWIZZLE_FALLBACK reason=workgroup remapping requires hardware Compute");
        System.out.printf("PRISM_NATIVE_RAYS backend=hardware dispatch=%s clustered=%b partitioned=%b swizzleWidth=%d%n",
            dispatch,active.clustered(),active.partitioned(),swizzle);
        return renderer;
    }

    private static HardwareScene buildHardwareScene(){
        var requested=RayVariants.requested();
        var caps=device.getCapabilities();
        var active=requested.supportedBy(
            caps.VK_NV_cluster_acceleration_structure && caps.vkGetClusterAccelerationStructureBuildSizesNV!=0
                && caps.vkCmdBuildClusterAccelerationStructureIndirectNV!=0,
            caps.VK_NV_partitioned_acceleration_structure && caps.vkGetPartitionedAccelerationStructuresBuildSizesNV!=0
                && caps.vkCmdBuildPartitionedAccelerationStructuresNV!=0);
        if(requested.clustered()&&!active.clustered())
            System.out.println("PRISM_CLAS_FALLBACK reason=logical-device feature or commands unavailable");
        if(requested.partitioned()&&!active.partitioned())
            System.out.println("PRISM_PTLAS_FALLBACK reason=logical-device feature or commands unavailable");
        try{
            return new HardwareScene(device,captured.words(),captured.rays(),active);
        }catch(RuntimeException e){
            if(deviceLost(e))throw e;
            if(captured.rays().opacity()!=null){
                System.out.printf("PRISM_OMM_DISABLED reason=build: %s%n",e.getMessage());
            }else if(active.usesAlternateAcceleration()){
                System.out.printf("PRISM_AS_FALLBACK backend=standard-khr reason=%s%n",e.getMessage());
            }else throw e;
            return new HardwareScene(device,captured.words(),captured.rays().withoutOpacity(),RayVariants.STANDARD);
        }
    }

    private static boolean deviceLost(Exception reason){
        return reason instanceof PrimaryCompute.VulkanFailure vk && vk.result==org.lwjgl.vulkan.VK10.VK_ERROR_DEVICE_LOST;
    }

    private static boolean frameGeneration(){
        var controls=me.snowmii.dlss.client.ClientRuntime.active().activeControls();
        return controls!=null && controls.getFrameGenerationEnabled();
    }

    private static boolean activateAsync(com.mojang.renderpearl.backend.vulkan.VulkanDevice vkDevice,int w,int h) throws Exception {
        String reason=NativeRayData.mode()==NativeRayData.Mode.Software||rayFallback||captured.rays()==null||
            !HardwareScene.available(device)?"native Vulkan hardware ray queries unavailable":AsyncRrTimeline.unavailable(vkDevice);
        String requestedConflict=asyncAccelerationConflict();
        if(requestedConflict!=null)reason=requestedConflict;
        else if(System.getProperty("prism.java.scene.mode")!=null || Boolean.getBoolean("prism.sharc") ||
                Boolean.getBoolean("prism.rt.dynamic"))reason="experimental scene/cache/backend not admitted";
        if(frameGeneration())reason="disable DLSS Frame Generation before enabling async RR";
        if(reason!=null){blockAsync(reason);return false;}
        releaseDraw();
        // HardwareScene allocations are exclusive to the producing queue. Never reuse the
        // old graphics allocation from compute (or vice versa) across a mode switch.
        closeAcceleration();
        try{
            async=new AsyncRrTimeline(vkDevice);
            acceleration=new HardwareScene(device,captured.words(),captured.rays(),RayVariants.STANDARD);
            var families=async.imageFamilies();
            program=new PrimaryCompute(device,w,h,captured.words(),acceleration,true,PathDispatch.Compute,families);
            alternate=new PrimaryCompute(device,w,h,captured.words(),acceleration,true,PathDispatch.Compute,families);
            RayReconstruction.requestHistoryReset();
            System.out.println("PRISM_ASYNC_RR effective=on nextFrameOverlap=true buffers=2");
            return true;
        }catch(Exception failure){
            if(failure instanceof PrimaryCompute.VulkanFailure error && error.result==org.lwjgl.vulkan.VK10.VK_ERROR_DEVICE_LOST)
                throw failure;
            releaseDraw();
            closeAcceleration();
            blockAsync(failure.getMessage()==null?failure.getClass().getSimpleName():failure.getMessage());
            return false;
        }
    }

    private static String asyncAccelerationConflict(){
        if(RayVariants.compact())return "BLAS compaction uses graphics-queue completion fences";
        return AsyncRrPlan.accelerationConflict(RayVariants.requested(),PathDispatch.selected());
    }

    private static void blockAsync(String reason){
        asyncBlocked=reason;
        System.out.printf("PRISM_ASYNC_RR effective=off reason=%s%n",reason);
    }

    private static ImageBinding rrGuide(PrimaryCompute trace,int index){
        var attachment=trace.binding(index);
        return new ImageBinding(attachment.view(),attachment.image(),attachment.format());
    }

    public static boolean requestPhoto(java.io.File directory,com.mojang.blaze3d.pipeline.RenderTarget target,
                                       java.util.function.Consumer<net.minecraft.network.chat.Component> message){
        if(!TransportSettings.F2_VCM || lastView==null || !replaceWorld() || world!=Minecraft.getInstance().level)
            return false;
        photos.request(lastView,directory,target,message);
        return true;
    }

    public static void render(GameRenderer renderer){
        guides=null;
        var mc=Minecraft.getInstance();
        try{
            var target=renderer.mainRenderTarget();
            if(target.getColorTexture().getFormat()!=GpuFormat.RGBA8_UNORM ||
               !(target.getColorTexture() instanceof VulkanGpuTexture texture))
                throw new IllegalStateException("Native PrismBounce requires a Vulkan RGBA8 target");
            if(world!=null&&world!=mc.level)release();
            if(program!=null && (width!=target.width || height!=target.height)){
                boolean wasAsync=async!=null;
                releaseDraw();
                if(wasAsync)closeAcceleration();
            }
            var vk=encoder();
            var vkDevice=((prism.primary.mixin.EncoderDevice)vk).prismPrefixDevice();
            if(captured!=null&&device!=vkDevice.vkDevice())release();
            if(captured==null){
                device=vkDevice.vkDevice();
                captured=snapshot(mc);
                priorRrEnabled=RayReconstruction.enabled;
                world=mc.level;
            }
            var requested=AsyncRrOptions.requested();
            if(requested!=lastRequested){
                lastRequested=requested;
                asyncBlocked=null;
            }
            if(async!=null && (!requested || !displayedThisFrame || frameGeneration())){
                if(requested)blockAsync(frameGeneration()?"DLSS Frame Generation was enabled":"native RR did not publish the previous frame");
                else System.out.println("PRISM_ASYNC_RR effective=off reason=requested");
                releaseDraw();
                closeAcceleration();
                RayReconstruction.requestHistoryReset();
            }
            if(requested&&asyncBlocked==null){
                String conflict=asyncAccelerationConflict();
                if(conflict!=null)blockAsync(conflict);
            }
            boolean changeToAsync=async==null && requested && observedNativeRr && asyncBlocked==null && !photos.pending();
            if(changeToAsync)activateAsync(vkDevice,target.width,target.height);
            if(program==null){
                program=createRenderer(target.width,target.height);
                frame=0;
            }
            width=target.width;height=target.height;
            displayedThisFrame=false;
            var cam=renderer.mainCamera();
            var state=renderer.gameRenderState().levelRenderState.cameraRenderState;
            var forward=new Vector3f(cam.forwardVector());
            var right=new Vector3f(cam.leftVector()).negate();
            var up=new Vector3f(cam.upVector());
            var inverse=new Matrix4f(state.projectionMatrix).invert();
            var d0=inverse.transform(new Vector4f(0,0,0,1));
            var d1=inverse.transform(new Vector4f(0,0,1,1));
            float z0=Math.abs(d0.z/d0.w),z1=Math.abs(d1.z/d1.w);
            float near=Math.min(z0,z1),far=Math.max(z0,z1);
            if(!(near>0&&far>near&&Float.isFinite(far)))throw new IllegalStateException("Invalid projection near/far");
            float x=(float)(state.pos.x-options.ox()),y=(float)(state.pos.y-options.oy()),z=(float)(state.pos.z-options.oz());
            float fov=1f/Math.abs(state.projectionMatrix.m11());
            boolean reset=prevForward==null;
            if(reset){prevForward=forward;prevX=x;prevY=y;prevZ=z;prevFov=fov;}
            float cloudBase=cam.attributeProbe().getValue(net.minecraft.world.attribute.EnvironmentAttributes.CLOUD_HEIGHT,0f)-(float)options.oy();
            photos.prepare(program,captured.words());
            var cmd=vk.allocateAndBeginTransientCommandBuffer();
            ++frame;
            var trace=program;
            if(async==null){
                trace.record(cmd,texture.vkImage(),x,y,z,fov,forward,right,up,prevX,prevY,prevZ,prevFov,
                    prevForward,-1,near,far,cloudBase,0f,frame,options.samples(),options.skyScale());
                photos.trace(cmd);
            }else{
                long sequence=async.nextFrame();
                if(AsyncRrPlan.slot(sequence)==1)trace=alternate;
                var prefix=async.begin();
                trace.recordTrace(prefix,x,y,z,fov,forward,right,up,prevX,prevY,prevZ,prevFov,
                    prevForward,-1,near,far,cloudBase,0f,frame,options.samples(),options.skyScale());
                photos.trace(prefix);
                async.enqueue(vk,prefix,sequence);
                trace.copyToMain(cmd,texture.vkImage());
            }
            photos.copy(cmd);
            prevForward=forward;prevX=x;prevY=y;prevZ=z;prevFov=fov;
            PrimaryCompute.check(vkEndCommandBuffer(cmd),"end native path trace command buffer");
            vk.execute(cmd);
            lastView=trace;
            photos.publish(disposers);
            if(acceleration!=null)acceleration.afterSubmission(disposers);
            guides=new RayReconstructionGuides(rrGuide(trace,0),rrGuide(trace,1),rrGuide(trace,2),rrGuide(trace,3),
                (buffer,src,dst,w,h)->{
                    disposers.add(RrDisplay.record(buffer,src,dst,w,h));
                    displayedThisFrame=true;
                    observedNativeRr=true;
                },
                new ImageBinding(0,0,0),reset,rrGuide(trace,4),null,null);
            RayReconstruction.enabled=true;
        }catch(Exception e){throw new IllegalStateException("Native PrismBounce render failed",e);}
    }

    public static void frameEnd(){
        if(captured==null)return;
        if(!replaceWorld()){release();return;}
        if(program==null)return;
        if(async!=null)async.retire(encoder());
        if(!disposers.isEmpty()){
            pending.addLast(new Pending(encoder().createFence(),disposers));
            disposers=new ArrayList<>();
        }
        while(!pending.isEmpty()&&pending.peekFirst().fence().awaitCompletion(0))pending.removeFirst().close();
    }

    private static void releaseDraw(){
        if(program==null && async==null)return;
        if(async!=null){
            var vk=encoder();
            if(async.retire(vk))vk.submit();
        }
        PrimaryCompute.check(org.lwjgl.vulkan.VK10.vkDeviceWaitIdle(device),"wait for native renderer");
        while(!pending.isEmpty())pending.removeFirst().close();
        disposers.forEach(Runnable::run);disposers.clear();
        photos.cancel();
        lastView=null;
        RrDisplay.close();
        if(alternate!=null){alternate.close();alternate=null;}
        if(program!=null){program.close();program=null;}
        if(async!=null){async.close();async=null;}
        guides=null;prevForward=null;
    }

    private static void closeAcceleration(){
        if(acceleration!=null){acceleration.close();acceleration=null;}
    }

    public static void release(){
        if(captured==null)return;
        releaseDraw();
        closeAcceleration();
        asyncBlocked=null;displayedThisFrame=false;observedNativeRr=false;
        captured=null;
        world=null;device=null;rayFallback=false;
        RayReconstruction.enabled=priorRrEnabled;
    }
}
