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
    private static PrimaryCompute program;
    private record CapturedScene(int[] words,NativeRayData rays){}
    private static CapturedScene captured;
    private static HardwareScene acceleration;
    private static PrismAsyncBuilds asBuilds;

    /** Accepted jobs belong to the scheduler; false leaves ownership with the caller. */
    public static boolean offerAsyncBuild(PrismAsyncBuilds.Job job){
        return asBuilds!=null&&asBuilds.offer(job);
    }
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
        RayVariants.validate();
        try{options=Options.read(Path.of(config));}
        catch(java.io.IOException e){throw new java.io.UncheckedIOException("Cannot read native scene configuration",e);}
        if(options.samples()<1 || options.samples()>64)throw new IllegalArgumentException("samples must be 1..64");
        RayReconstruction.guides=()->guides;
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
            if(NativeRayData.mode()==NativeRayData.Mode.RequireHardware||RayVariants.experimental()||PathDispatch.selected().isRayGen())throw invalid;
            System.out.printf("PRISM_NATIVE_RAYS_METADATA_FALLBACK %s%n",invalid.getMessage());
        }
        if(rays!=null)cloudWords=rays.addContacts(cloudWords);
        var packed=NativeEmissionSceneBuffer.pack(mesh,materials,
            Files.readAllBytes(scene.resolve("emission.pbe")),cloudWords).words();
        var output=new int[packed.remaining()];
        packed.get(output);
        return new CapturedScene(output,rays);
    }

    private static PrimaryCompute createRenderer(int w,int h)throws Exception{
        var mode=NativeRayData.mode();
        var dispatch=PathDispatch.selected();
        dispatch.checkVariant();
        boolean useContacts=captured.rays()!=null;
        if(mode!=NativeRayData.Mode.Software&&!rayFallback){
            String unavailable=!useContacts?"scene has no verified section/contact sidecars":
                !HardwareScene.available(device)?"logical device has no KHR ray query":null;
            if(unavailable==null){
                try{
                    if(acceleration==null)acceleration=new HardwareScene(device,captured.words(),
                        captured.rays().owners(),captured.rays().opacity(),captured.rays().editData());
                    var renderer=new PrimaryCompute(device,w,h,captured.words(),acceleration,true);
                    System.out.printf("PRISM_NATIVE_RAYS backend=hardware dispatch=%s clustered=%b partitioned=%b opacity=%b travel=%b edit=%b quantifiedBatch=%b%n",
                        dispatch,acceleration.clustered(),acceleration.partitioned(),acceleration.opacity(),RayVariants.travel(),RayVariants.edit(),RayVariants.batchBlas());
                    return renderer;
                }catch(Exception failure){
                    if(mode==NativeRayData.Mode.RequireHardware || RayVariants.experimental()||PathDispatch.selected().isRayGen() ||
                        failure instanceof PrimaryCompute.VulkanFailure vk && vk.result==org.lwjgl.vulkan.VK10.VK_ERROR_DEVICE_LOST)throw failure;
                    if(acceleration!=null){acceleration.close();acceleration=null;}
                    unavailable=failure.getMessage();
                }
            }
            if(mode==NativeRayData.Mode.RequireHardware||RayVariants.experimental()||PathDispatch.selected().isRayGen())throw new IllegalStateException(unavailable);
            System.out.printf("PRISM_NATIVE_RAYS backend=software fallback=%s%n",unavailable);
            rayFallback=true;
        }
        return new PrimaryCompute(device,w,h,captured.words(),null,useContacts);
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
                if(RayVariants.travel())throw new IllegalStateException("A deterministic AS replay cannot resize while running");
                releaseDraw();
            }
            var vk=encoder();
            var cmd=vk.allocateAndBeginTransientCommandBuffer();

            if(captured!=null&&device!=cmd.getDevice())release();
            if(captured==null){
                device=cmd.getDevice();
                captured=snapshot(mc);
                priorRrEnabled=RayReconstruction.enabled;
                world=mc.level;
                var engineDevice=((prism.primary.mixin.PrismEncoderDevice)vk).prismRenderDevice();
                NativeTelemetry.install(engineDevice);
                if(!System.getProperty("prism.native.asSchedule","off").equalsIgnoreCase("off"))
                    asBuilds=new PrismAsyncBuilds(engineDevice);
            }
            if(program==null){
                program=createRenderer(target.width,target.height);
                width=target.width;height=target.height;frame=0;
            }
            if(asBuilds!=null)asBuilds.publishReady(vk);
            NativeTelemetry.frame(width,height,NativeTelemetry.gpuEnabled()?
                program.allocatedBytes()+NativeBloom.allocatedBytes()+(acceleration==null?0:acceleration.allocatedBytes()):0);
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
            if(RayVariants.travel()){
                x=StreamReplay.x(frame);y=StreamReplay.y(frame);z=StreamReplay.z(frame);
                forward.set(StreamReplay.coordinate("lookX"),StreamReplay.coordinate("lookY"),StreamReplay.coordinate("lookZ"));
                if(EditReplay.VIEW)forward.sub(x,y,z);
                if(forward.lengthSquared()<=1e-8f)throw new IllegalArgumentException("Replay look vector is degenerate");
                forward.normalize().rotateY(StreamReplay.yawOffset(frame));
                right.set(forward).cross(0,1,0).normalize();
                up.set(right).cross(forward).normalize();
                fov=StreamReplay.coordinate("fov");
                if(!(fov>0&&fov<5f))throw new IllegalArgumentException("Invalid replay fov");
            }
            boolean reset=prevForward==null;
            if(reset){prevForward=forward;prevX=x;prevY=y;prevZ=z;prevFov=fov;}
            float cloudBase=cam.attributeProbe().getValue(net.minecraft.world.attribute.EnvironmentAttributes.CLOUD_HEIGHT,0f)-(float)options.oy();
            program.record(cmd,texture.vkImage(),x,y,z,fov,forward,right,up,prevX,prevY,prevZ,prevFov,
                prevForward,-1,near,far,cloudBase,0f,++frame,options.samples(),options.skyScale());
            prevForward=forward;prevX=x;prevY=y;prevZ=z;prevFov=fov;
            PrimaryCompute.check(vkEndCommandBuffer(cmd),"end native path trace command buffer");
            vk.execute(cmd);
            if(asBuilds!=null)asBuilds.beforeRr(vk);
            guides=new RayReconstructionGuides(program.binding(0),program.binding(1),program.binding(2),program.binding(3),
                (buffer,src,dst,w,h)->disposers.add(RrDisplay.record(buffer,src,dst,w,h)),
                new ImageBinding(0,0,0),reset,program.binding(4),null,null);
            RayReconstruction.enabled=true;
        }catch(Exception e){throw new IllegalStateException("Native PrismBounce render failed",e);}
    }

    public static void frameEnd(){
        if(captured==null)return;
        if(!replaceWorld()){release();return;}
        if(program==null)return;
        if(!disposers.isEmpty()){
            pending.addLast(new Pending(encoder().createFence(),disposers));
            disposers=new ArrayList<>();
        }
        if(NativeTelemetry.needsFence())NativeTelemetry.submitted(encoder().createFence());
        while(!pending.isEmpty()&&pending.peekFirst().fence().awaitCompletion(0))pending.removeFirst().close();
    }

    private static void releaseDraw(){
        if(program==null)return;
        program.waitIdle();
        while(!pending.isEmpty())pending.removeFirst().close();
        disposers.forEach(Runnable::run);disposers.clear();
        RrDisplay.close();program.close();program=null;
        guides=null;prevForward=null;
    }

    public static void release(){
        if(captured==null)return;
        releaseDraw();
        NativeTelemetry.uninstall();
        if(asBuilds!=null){asBuilds.close();asBuilds=null;}
        if(acceleration!=null){acceleration.close();acceleration=null;}
        captured=null;
        world=null;device=null;rayFallback=false;
        RayReconstruction.enabled=priorRrEnabled;
    }
}
