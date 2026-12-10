package prism.ultrafar;

import com.mojang.blaze3d.pipeline.RenderTarget;
import net.minecraft.resources.Identifier;
import java.nio.charset.StandardCharsets;
import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.renderpearl.api.GpuFormat;
import com.mojang.renderpearl.api.buffers.GpuBuffer;
import com.mojang.renderpearl.api.pipeline.*;
import java.io.*;
import java.nio.file.Path;
import java.util.Optional;
import java.util.Locale;
import net.fabricmc.api.ClientModInitializer;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.state.level.SkyRenderState;
import net.minecraft.world.level.Level;
import org.joml.Matrix4f;
import org.joml.Vector4f;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;

public final class FarRenderer implements ClientModInitializer {
    private static final Identifier SHADER_ID=Identifier.fromNamespaceAndPath("prism_ultrafar","core/terrain");
    private static RenderPipeline pipeline;
    private static CompiledRenderPipeline compiled;
    private static TerrainField tile;
    private static GpuBuffer terrain;
    private static FarTimings timings;
    private static Object world;
    private static boolean compatible;
    private static long frame;
    private static final String MODE=System.getProperty("prism.far.mode","hierarchy").toLowerCase(Locale.ROOT);
    private static final int SAMPLES=Integer.getInteger("prism.far.samples",2);
    private static final boolean SHADOW=Boolean.getBoolean("prism.far.shadow");
    private static final boolean PROFILE=Boolean.getBoolean("prism.far.profile") || MODE.equals("compare");
    private static final int PHASE=360, WARM=60;
    private static final String[] MODES={"off","flat","hierarchy"};

    @Override public void onInitializeClient(){
        if(!java.util.Set.of("off","flat","hierarchy","compare").contains(MODE) || SAMPLES<1 || SAMPLES>4)
            throw new IllegalArgumentException("prism.far.mode=off|flat|hierarchy|compare; prism.far.samples=1..4");
        pipeline=RenderPipeline.builder()
                .withLocation(Identifier.fromNamespaceAndPath("prism_ultrafar","pipeline/terrain"))
                .withVertexShader(SHADER_ID).withFragmentShader(SHADER_ID)
                .withBindGroupLayout(BindGroupLayout.builder().withUniform("FarCamera",UniformType.UNIFORM_BUFFER)
                        .withUniform("FarTerrain",UniformType.TEXEL_BUFFER,GpuFormat.R32_UINT).build())
                .withPrimitiveTopology(PrimitiveTopology.TRIANGLES).withCull(false)
                .withColorTargetState(new ColorTargetState(BlendFunction.TRANSLUCENT)).withDepthStencilState(Optional.empty()).build();
    }
    private static void prepare(Minecraft mc) throws IOException {
        String path=System.getProperty("prism.far.field");
        long start=System.nanoTime();
        tile=TerrainField.load(path==null?null:Path.of(path));
        System.out.printf(Locale.ROOT,"PRISM_ULTRAFAR seed=%d origin=%d,%d cells=%d pitch=%d hierarchy_load_cpu_ms=%.3f%n",
                tile.seed(),tile.x(),tile.z(),tile.cells(),tile.pitch(),(System.nanoTime()-start)*1.e-6);
        if(PROFILE)timings=new FarTimings(RenderSystem.getDevice(),mc.gameDirectory.toPath().resolve("prism-ultrafar"));
    }
    private static String shader(String path) throws IOException {
        String resource="/assets/prism_ultrafar/shaders/"+path;
        try(var in=FarRenderer.class.getResourceAsStream(resource)){
            if(in==null)throw new FileNotFoundException(resource);
            return new String(in.readAllBytes(),StandardCharsets.UTF_8);
        }
    }
    // Load directly from the mod so a Fabric resource-pack provider is optional.
    private static CompiledRenderPipeline compile() throws IOException {
        var vertex=shader("core/terrain.vsh");
        var fragment=shader("core/terrain.fsh");
        var includeId=Identifier.fromNamespaceAndPath("prism_ultrafar","terrain.glsl");
        var include=ShaderSource.CachedIncludeSource.create(includeId,shader("include/terrain.glsl"));
        try(var source=new ShaderSource(){
            public String getShader(Identifier id,ShaderType stage){
                return SHADER_ID.equals(id)?(stage==ShaderType.VERTEX?vertex:fragment):null;
            }
            public CachedIncludeSource getInclude(Identifier id){return includeId.equals(id)?include:null;}
            public void close(){include.close();}
        }){
            var result=RenderSystem.getDevice().compilePipeline(pipeline,source,Runnable::run).join().finishCompile();
            if(result==null)throw new IOException("Could not compile the ultra-far terrain pipeline");
            return result;
        }
    }
    private static void upload(){
        var data=MemoryUtil.memAlloc(tile.words().length*4);
        try {
            data.asIntBuffer().put(tile.words());
            terrain=RenderSystem.getDevice().createBuffer(()->"Prism far terrain",GpuBuffer.USAGE_UNIFORM_TEXEL_BUFFER | GpuBuffer.USAGE_COPY_DST,data);
        } finally {MemoryUtil.memFree(data);}
    }
    private static void worldChanged(Minecraft mc){
        world=mc.level;frame=0;
        if(timings!=null)timings.breakInterval();
        var server=mc.getSingleplayerServer();
        Long seed=server==null?Long.getLong("prism.far.serverSeed"):Long.valueOf(server.overworld().getSeed());
        compatible=mc.level!=null && mc.level.dimension()==Level.OVERWORLD && seed!=null && seed.longValue()==tile.seed();
        System.out.println("PRISM_ULTRAFAR active="+compatible+" worldSeed="+seed+" fieldSeed="+tile.seed());
    }
    // Bound the draw to the projected tile, with a pixel of filter margin.
    private static Vector4f rectangle(Matrix4f vp,float ex,float ey,float ez,int w,int h){
        float span=tile.cells()*tile.pitch();
        var r=new Vector4f(1,1,-1,-1);var v=new Vector4f();int front=0;
        for(int i=0;i<8;++i){
            v.set(((i&1)==0?0:span)-ex,((i&2)==0?-64:320)-ey,((i&4)==0?0:span)-ez,1).mul(vp);
            if(v.w<=.01f)continue;
            ++front;float x=v.x/v.w,y=v.y/v.w;
            r.set(Math.min(r.x,x),Math.min(r.y,y),Math.max(r.z,x),Math.max(r.w,y));
        }
        if(front==0)return null;
        if(front<8)return r.set(-1,-1,1,1);
        r.set(Math.max(-1,r.x-2f/w),Math.max(-1,r.y-2f/h),Math.min(1,r.z+2f/w),Math.min(1,r.w+2f/h));
        return r.x<r.z && r.y<r.w?r:null;
    }
    public static void draw(RenderTarget target,SkyRenderState sky){
        if(MODE.equals("off")&&!PROFILE)return;
        var mc=Minecraft.getInstance();
        if(mc.level==null)return;
        try {
            if(tile==null)prepare(mc);
            if(world!=mc.level)worldChanged(mc);
            if(!compatible)return;
            long start=System.nanoTime();
            if(timings!=null)timings.beginFrame(start);
            long submitStart=System.nanoTime();
            String mode=MODE.equals("compare")?MODES[(int)((frame/PHASE)%3)]:MODE;
            var device=RenderSystem.getDevice();
            var encoder=device.createCommandEncoder();
            var cam=mc.gameRenderer.gameRenderState().levelRenderState.cameraRenderState;
            float x=(float)(cam.pos.x-tile.x()), y=(float)cam.pos.y, z=(float)(cam.pos.z-tile.z());
            var vp=new Matrix4f(cam.projectionMatrix).mul(cam.viewRotationMatrix);
            var rect=rectangle(vp,x,y,z,target.width,target.height);
            boolean draw=rect!=null&&!mode.equals("off");
            int view=0;
            if(timings!=null){
                view=31*(31*(31*vp.hashCode()+Float.hashCode(x))+Float.hashCode(y))+Float.hashCode(z);
            }
            int slot=-1;
            if(draw) {
                if(terrain==null)upload();
                if(compiled==null)compiled=compile();
                try(var stack=MemoryStack.stackPush()){
                    var bytes=stack.malloc(128);
                    vp.invert().get(0,bytes);bytes.position(64);
                    bytes.putFloat(x).putFloat(y).putFloat(z).putFloat(tile.pitch());
                    bytes.putFloat(rect.x).putFloat(rect.y).putFloat(rect.z).putFloat(rect.w);
                    bytes.putInt(tile.cells()).putInt(tile.maskOffset()).putInt(mode.equals("flat")?0:1).putInt(SAMPLES|(SHADOW?8:0));
                    bytes.putFloat(-(float)Math.sin(sky.sunAngle)).putFloat((float)Math.cos(sky.sunAngle)).putFloat(0)
                            .putFloat(16f*(mc.options.getEffectiveRenderDistance()+1)).flip();
                    var uniforms=encoder.transientMemory().uploadGpu(bytes,device.getDeviceInfo().limits().minUniformOffsetAlignment(),GpuBuffer.USAGE_UNIFORM);
                    if(timings!=null)slot=timings.beginGpu(encoder);
                    try(var pass=encoder.createRenderPass(()->"Prism ultra-far terrain",target.getColorTextureView(),Optional.empty())){
                        pass.setPipeline(compiled);pass.setUniform("FarCamera",uniforms);pass.setUniform("FarTerrain",terrain);
                        pass.draw(6,1,0,0);
                    }
                    if(timings!=null)timings.endGpu(encoder,slot);
                }
            }
            if(timings!=null)timings.endFrame(new FarTimings.Sample(frame,mode,(MODE.equals("compare")?frame%PHASE:frame)>=WARM,view,target.width,target.height,
                    draw,(System.nanoTime()-submitStart)*1e-6,slot,start));
            ++frame;
        } catch(IOException ex){throw new UncheckedIOException(ex);}
    }

    public static void close(){
        if(compiled!=null){compiled.close();compiled=null;}
        if(terrain!=null){terrain.close();terrain=null;}
        if(timings!=null){try{timings.close();}catch(IOException ex){throw new UncheckedIOException(ex);}timings=null;}
        tile=null;world=null;compatible=false;frame=0;
    }
}
