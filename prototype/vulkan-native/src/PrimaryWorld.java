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

    private static int[] snapshot(Minecraft mc) throws java.io.IOException {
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
        var packed=NativeEmissionSceneBuffer.pack(
            Files.readAllBytes(scene.resolve("geometry.pbm")),Files.readAllBytes(scene.resolve("materials.mtl")),
            Files.readAllBytes(scene.resolve("emission.pbe")),cloudWords).words();
        var output=new int[packed.remaining()];
        packed.get(output);
        return output;
    }

    public static void render(GameRenderer renderer){
        guides=null;
        var mc=Minecraft.getInstance();
        try{
            var target=renderer.mainRenderTarget();
            if(target.getColorTexture().getFormat()!=GpuFormat.RGBA8_UNORM ||
               !(target.getColorTexture() instanceof VulkanGpuTexture texture))
                throw new IllegalStateException("Native PrismBounce requires a Vulkan RGBA8 target");
            if(program!=null && (world!=mc.level || width!=target.width || height!=target.height))release();
            var vk=encoder();
            var cmd=vk.allocateAndBeginTransientCommandBuffer();
            if(program==null){
                program=new PrimaryCompute(cmd.getDevice(),target.width,target.height,snapshot(mc));
                priorRrEnabled=RayReconstruction.enabled;
                world=mc.level;width=target.width;height=target.height;frame=0;
            }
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
            program.record(cmd,texture.vkImage(),x,y,z,fov,forward,right,up,prevX,prevY,prevZ,prevFov,
                prevForward,-1,near,far,cloudBase,0f,++frame,options.samples(),options.skyScale());
            prevForward=forward;prevX=x;prevY=y;prevZ=z;prevFov=fov;
            PrimaryCompute.check(vkEndCommandBuffer(cmd),"end native path trace command buffer");
            vk.execute(cmd);
            guides=new RayReconstructionGuides(program.binding(0),program.binding(1),program.binding(2),program.binding(3),
                (buffer,src,dst,w,h)->disposers.add(RrDisplay.record(buffer,src,dst,w,h)),
                new ImageBinding(0,0,0),reset,program.binding(4),null,null);
            RayReconstruction.enabled=true;
        }catch(Exception e){throw new IllegalStateException("Native PrismBounce render failed",e);}
    }

    public static void frameEnd(){
        if(program==null)return;
        if(!replaceWorld()){release();return;}
        if(!disposers.isEmpty()){
            pending.addLast(new Pending(encoder().createFence(),disposers));
            disposers=new ArrayList<>();
        }
        while(!pending.isEmpty()&&pending.peekFirst().fence().awaitCompletion(0))pending.removeFirst().close();
    }

    public static void release(){
        if(program==null)return;
        program.waitIdle();
        while(!pending.isEmpty())pending.removeFirst().close();
        disposers.forEach(Runnable::run);disposers.clear();
        RrDisplay.close();program.close();program=null;
        world=null;guides=null;prevForward=null;
        RayReconstruction.enabled=priorRrEnabled;
    }
}
