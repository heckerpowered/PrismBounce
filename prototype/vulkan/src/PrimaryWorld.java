package prism.primary;

import java.util.TreeMap;
import java.util.ArrayList;
import me.snowmii.dlss.api.*;
import me.snowmii.dlss.render.SceneResources;
import org.joml.Matrix4f;
import org.joml.Vector4f;
import net.fabricmc.api.ClientModInitializer;
import java.util.concurrent.atomic.AtomicInteger;
import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.renderpearl.api.commands.GpuFence;
import com.mojang.renderpearl.backend.vulkan.VulkanCommandEncoder;
import com.mojang.renderpearl.backend.vulkan.VulkanGpuTexture;
import com.mojang.renderpearl.frontend.FrontendCommandEncoder;
import net.minecraft.client.Minecraft;
import net.minecraft.client.Screenshot;
import net.minecraft.client.renderer.GameRenderer;
import net.minecraft.core.BlockPos;
import net.minecraft.core.registries.BuiltInRegistries;
import org.joml.Vector3f;
import static org.lwjgl.vulkan.VK10.vkEndCommandBuffer;
import com.mojang.renderpearl.api.GpuFormat;

public final class PrimaryWorld implements ClientModInitializer {
    private static final boolean ENABLED=Boolean.getBoolean("prism.primary.only");
    private static final int OX=-24, OY=-64, OZ=-24, X=48,Y=24,Z=48;
    private static final AtomicInteger saved=new AtomicInteger();
    private static int worldsSkipped, handSkipped, rendered;
    private static GpuFence fence;
    private static PrimaryCompute program;
    private static boolean complete;
    private static float initialYaw;
    private static float lastX,lastY,lastZ,lastFov;
    private static Vector3f lastForward;
    private static RayReconstructionGuides currentGuides;
    private static final ArrayList<Runnable> descriptors=new ArrayList<>();
    private static float cloudBase, drift; private static int rrDisplayed,rrLastFrame=-1;
    private static final boolean CONVENTIONAL=Boolean.getBoolean("prism.denoise.compute");
    private static final boolean MOVING=Boolean.getBoolean("prism.denoise.moving");
    private static int strictSceneReplacements; private static final boolean RESET=Boolean.getBoolean("prism.cloud.reset"); private static final int[] CAPTURES={23,24,25,26,27,28,34,42};

    @Override public void onInitializeClient(){
        RayReconstruction.guides=()->currentGuides;
    }

    public static boolean hasGuides(){return currentGuides!=null;}
    public static SceneResources strictScene(){
        strictSceneReplacements++;
        return new SceneResources(currentGuides.getNoisyColor(),currentGuides.getDepth());
    }

    public static boolean replaceWorld() {
        return ENABLED && Minecraft.getInstance().level!=null && Minecraft.getInstance().player!=null;
    }
    public static void skippedWorld(){worldsSkipped++;}
    public static void skippedHand(){handSkipped++;}

    private static int[] snapshot(Minecraft mc){
        var scene=new int[X*Y*Z];
        var pos=new BlockPos.MutableBlockPos();
        var counts=new TreeMap<String,Integer>();
        for(int z=0;z<Z;z++)for(int y=0;y<Y;y++)for(int x=0;x<X;x++){
            pos.set(x+OX,y+OY,z+OZ);
            var block=mc.level.getBlockState(pos);
            if(block.isAir()||!block.isSolidRender())continue;
            var color=block.getMapColor(mc.level,pos).col;
            var light=block.getLightEmission();
            scene[x+X*(y+Y*z)]=color|((light+1)<<24);
            counts.merge(BuiltInRegistries.BLOCK.getKey(block.getBlock()).toString(),1,Integer::sum);
        }
        System.out.println("PRISM_PRIMARY_LIVE_BLOCKS "+counts);
        if(counts.size()<3)throw new IllegalStateException("Fixture terrain not ready: "+counts);
        var id=net.minecraft.resources.Identifier.withDefaultNamespace("textures/environment/clouds.png");
        try(var in=mc.getResourceManager().getResourceOrThrow(id).open(); var cloud=com.mojang.blaze3d.platform.NativeImage.read(in)){
            int w=cloud.getWidth(),h=cloud.getHeight();
            var data=java.util.Arrays.copyOf(scene,scene.length+2+w*h);
            data[scene.length]=w; data[scene.length+1]=h;
            int cells=0;
            for(int z=0;z<h;z++)for(int x=0;x<w;x++){
                int alpha=cloud.getPixel(x,z)>>>24;
                data[scene.length+2+z*w+x]=alpha;
                if(alpha>=10)cells++;
            }
            drift=436.68f;
            System.out.printf("PRISM_VANILLA_CLOUD asset=%s %dx%d occupied=%d cloudBase=%f drift=%f%n",id,w,h,cells,cloudBase+OY,drift);
            return data;
        } catch(java.io.IOException e){throw new java.io.UncheckedIOException(e);}
    }

    public static void render(GameRenderer renderer) {
        if(!replaceWorld()||complete||rendered>=50){currentGuides=null;return;}
        if(worldsSkipped<90){currentGuides=null;return;}
        var mc=Minecraft.getInstance();
        try {
            var enc=RenderSystem.getDevice().createCommandEncoder();
            var backend=enc instanceof FrontendCommandEncoder frontend?frontend.backend():enc;
            if(!(backend instanceof VulkanCommandEncoder vk))throw new IllegalStateException("Not Vulkan");
            var target=renderer.mainRenderTarget();
            if(target.getColorTexture().getFormat()!=GpuFormat.RGBA8_UNORM||!(target.getColorTexture() instanceof VulkanGpuTexture texture))
                throw new IllegalStateException("Unexpected scene target format "+target.getColorTexture().getFormat());
            var cmd=vk.allocateAndBeginTransientCommandBuffer();
            if(program==null) {
                cloudBase=renderer.mainCamera().attributeProbe().getValue(net.minecraft.world.attribute.EnvironmentAttributes.CLOUD_HEIGHT,0f)-OY;
                program=new PrimaryCompute(cmd.getDevice(),target.width,target.height,snapshot(mc));
                initialYaw=mc.player.getYRot();
                System.out.printf("PRISM_PRIMARY_READY target=%dx%d eye=%s fov=%f%n",target.width,target.height,renderer.mainCamera().position(),renderer.mainCamera().getFov());
            }
            var cam=renderer.mainCamera();
            var state=renderer.gameRenderState().levelRenderState.cameraRenderState;
            var eye=state.pos;
            var forward=new Vector3f(cam.forwardVector()).normalize();
            var right=forward.cross(0,1,0,new Vector3f()).normalize();
            var up=right.cross(forward,new Vector3f()).normalize();
            var projection=state.projectionMatrix;
            var inverse=new Matrix4f(projection).invert();
            var d0=inverse.transform(new Vector4f(0,0,0,1));
            var d1=inverse.transform(new Vector4f(0,0,1,1));
            float z0=Math.abs(d0.z/d0.w),z1=Math.abs(d1.z/d1.w);
            float near=Math.min(z0,z1),far=Math.max(z0,z1);
            if(!(near>0&&far>near&&Float.isFinite(far)))throw new IllegalStateException("bad clip range "+near+".."+far);
            float x=(float)(eye.x-OX),y=(float)(eye.y-OY),z=(float)(eye.z-OZ);
            float fov=.7954358f; x=24.5f+(MOVING?rendered*.04f:0);y=10.92f;z=33.5f;
            if(lastForward==null){lastForward=forward;lastX=x;lastY=y;lastZ=z;lastFov=fov;}
            int capture=java.util.Arrays.binarySearch(CAPTURES,rendered+1);
            float weatherDrift=drift+(rendered>=24?287.32f:0f);
            if(capture>=0){
                program.record(cmd,texture.vkImage(),x,y,z,fov,forward,right,up,lastX,lastY,lastZ,lastFov,lastForward,8+capture,near,far,cloudBase,weatherDrift,1000+rendered,192);
                System.out.printf("PRISM_HISTORY frame=%d cam=%.5f,%.5f,%.5f fov=%.7f forward=%s offset=%.2f reset=%s%n",rendered+1,x,y,z,fov,forward,weatherDrift,RESET);
            }
            program.record(cmd,texture.vkImage(),x,y,z,fov,forward,right,up,lastX,lastY,lastZ,lastFov,lastForward,capture>=0?capture:-1,near,far,cloudBase,weatherDrift,rendered+1,8);
            lastForward=forward;lastX=x;lastY=y;lastZ=z;lastFov=fov;
            PrimaryCompute.check(vkEndCommandBuffer(cmd),"end path trace command buffer");
            vk.execute(cmd);
            ++rendered;
            final int frame=rendered;
            if(frame==1)System.out.printf("PRISM_STRICT_CAP near=%f far=%f input=%dx%d depth=%x%n",near,far,target.width,target.height,program.binding(4).image());
            if(CONVENTIONAL){
                currentGuides=null;
                RayReconstruction.enabled=false;
                rrLastFrame=frame;
                ++rrDisplayed;
                return;
            }
            currentGuides=new RayReconstructionGuides(program.binding(0),program.binding(1),program.binding(2),program.binding(3),
                (buffer,src,dst,w,h)->{
                    if(frame==rrLastFrame)throw new IllegalStateException("Duplicated native display");
                    rrLastFrame=frame;
                    descriptors.add(RrDisplay.record(buffer,src,dst,w,h));
                    ++rrDisplayed;
                },
                new ImageBinding(0,0,0),frame==1||(RESET&&frame==25),program.binding(4),null,null);
            RayReconstruction.enabled=true;
        } catch(Exception e){throw new RuntimeException(e);}
    }

    public static void frameEnd(){
        if(!replaceWorld()||complete)return;
        var mc=Minecraft.getInstance();
        if(rendered==50 && fence==null){
            var enc=RenderSystem.getDevice().createCommandEncoder();
            var backend=enc instanceof FrontendCommandEncoder front?front.backend():enc;
            fence=((VulkanCommandEncoder)backend).createFence();
        }
        if((java.util.Arrays.binarySearch(CAPTURES,rendered)>=0) && rrLastFrame==rendered){
            Screenshot.grab(mc.gameDirectory,"prism-strict-rr-"+rendered+".png",mc.gameRenderer.mainRenderTarget(),1, msg->{
                System.out.println("PRISM_PRIMARY_CAPTURE "+msg.getString());
                saved.incrementAndGet();
            });
        }

        if(fence!=null && fence.awaitCompletion(0) && rrDisplayed!=50) {
            throw new IllegalStateException("Native RR did not display every strict PT frame: "+rrDisplayed+" of "+rendered+" / bindings "+strictSceneReplacements);
        }
        if(fence!=null && fence.awaitCompletion(0) && saved.get()>=8) {
            complete=true;
            fence.close(); fence=null;
            if(rrDisplayed!=rendered||strictSceneReplacements!=(CONVENTIONAL?0:rendered))
                throw new IllegalStateException("RR displayed="+rrDisplayed+" strict="+strictSceneReplacements+" traced="+rendered);
            for(var d:descriptors)d.run();
            RrDisplay.close();
            try{program.exportGuides(mc.gameDirectory.toPath().resolve("history-guides.bin"));}catch(java.io.IOException e){throw new java.io.UncheckedIOException(e);}
            program.close(); program=null;
            currentGuides=null;
            RayReconstruction.enabled=false;
            System.out.printf("PRISM_STRICT_DENOISE_SUCCESS compute=%s moving=%s frames=%d rrBindings=%d%n",CONVENTIONAL,MOVING,rrDisplayed,strictSceneReplacements);
            System.out.printf("PRISM_PRIMARY_SUCCESS traced=%d skippedWorld=%d skippedHand=%d captures=%d%n",rendered,worldsSkipped,handSkipped,saved.get());
            mc.stop();
        }
    }
}
