package prism.ultrafar;

import com.mojang.blaze3d.pipeline.RenderTarget;
import net.minecraft.resources.Identifier;
import java.nio.charset.StandardCharsets;
import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.renderpearl.api.GpuFormat;
import com.mojang.renderpearl.api.buffers.GpuBuffer;
import com.mojang.renderpearl.api.buffers.GpuBufferSlice;
import net.minecraft.client.renderer.DynamicGpuData.ChunkSectionInfo;
import net.minecraft.client.renderer.LevelRenderer;
import net.minecraft.client.renderer.fog.FogData;
import com.mojang.renderpearl.api.pipeline.*;
import java.io.*;
import java.nio.file.Path;
import java.util.Optional;
import java.util.List;
import java.util.Map;
import java.util.HashMap;
import java.util.Locale;
import net.fabricmc.api.ClientModInitializer;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.state.level.SkyRenderState;
import net.minecraft.world.level.Level;
import net.minecraft.world.attribute.EnvironmentAttributes;
import net.minecraft.world.entity.LivingEntity;
import net.minecraft.world.effect.MobEffects;
import net.minecraft.world.level.material.FogType;
import org.joml.Matrix4f;
import org.joml.Vector4f;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;

public final class FarRenderer implements ClientModInitializer {
    private static final Identifier SHADER_ID=Identifier.fromNamespaceAndPath("prism_ultrafar","core/terrain");
    private static RenderPipeline pipeline;
    private static CompiledRenderPipeline compiled;
    private static TerrainField tile;
    private static SurfaceField surface;
    private record LandscapeGrid(int localX,int localZ,int pitch,int sizeX,int sizeZ,boolean complete,int distantOffset){}
    private static LandscapeGrid landscape;
    private static int[][] pendingLandscapeWords;
    private static boolean hasSurface;
    private static GpuBuffer terrain, surfaceBuffer, landscapeBuffer;
    private static final SectionOwnership ownership = new SectionOwnership();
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
                        .withUniform("FarTerrain",UniformType.TEXEL_BUFFER,GpuFormat.R32_UINT)
                        .withUniform("FarSurface",UniformType.TEXEL_BUFFER,GpuFormat.R32_UINT)
                        .withUniform("FarLandscape",UniformType.TEXEL_BUFFER,GpuFormat.R32_UINT)
                        .withUniform("FarOwnership",UniformType.TEXEL_BUFFER,GpuFormat.R32_UINT)
                        .withUniform("Fog",UniformType.UNIFORM_BUFFER).build())
                .withPrimitiveTopology(PrimitiveTopology.TRIANGLES).withCull(false)
                .withColorTargetState(new ColorTargetState(BlendFunction.TRANSLUCENT)).withDepthStencilState(Optional.empty()).build();
    }
    private static void prepare(Minecraft mc) throws IOException {
        String path=System.getProperty("prism.far.field");
        long start=System.nanoTime();
        var coarse=TerrainField.load(path==null?null:Path.of(path));
        String surfacePath=System.getProperty("prism.far.surface");
        var near=surfacePath!=null?SurfaceField.load(Path.of(surfacePath)):SurfaceField.fallback(mc);
        if(surfacePath!=null && (near.seed()!=coarse.seed() || !contains(coarse,near.x(),near.z(),near.sizeX(),near.sizeZ())))
            throw new IOException("Surface data must match the coarse terrain seed and horizontal extent");
        String landPath=System.getProperty("prism.far.landscape");
        var land=landPath==null?SurfaceLandscape.empty():SurfaceLandscape.load(Path.of(landPath));
        if(landPath!=null && (land.seed()!=coarse.seed()
                || !contains(coarse,land.x(),land.z(),(long)land.sizeX()*land.pitch(),(long)land.sizeZ()*land.pitch())))
            throw new IOException("Landscape data must match the coarse terrain seed and horizontal extent");
        String distantPath=System.getProperty("prism.far.distantLandscape");
        var distant=distantPath==null?null:SurfaceLandscape.load(Path.of(distantPath));
        if(distant!=null && (distant.seed()!=coarse.seed() || distant.x()!=coarse.x() || distant.z()!=coarse.z()
                || distant.pitch()!=coarse.pitch() || distant.sizeX()!=coarse.cells() || distant.sizeZ()!=coarse.cells() || !distant.complete()))
            throw new IOException("Distant landscape must match the coarse seed, origin, pitch and grid size and cover every cell");
        if(((long)land.words().length+(distant==null?0:distant.words().length))*Integer.BYTES>Integer.MAX_VALUE)
            throw new IOException("Combined landscape data exceeds the upload buffer size limit");
        if(landPath!=null && distant!=null)land.stitchEdgesTo(distant);
        if(PROFILE)timings=new FarTimings(RenderSystem.getDevice(),mc.gameDirectory.toPath().resolve("prism-ultrafar"));
        tile=coarse;
        surface=near;
        hasSurface=surfacePath!=null;
        landscape=new LandscapeGrid(landPath==null?0:land.x()-coarse.x(),landPath==null?0:land.z()-coarse.z(),
                land.pitch(),land.sizeX(),land.sizeZ(),land.complete(),distant==null?0:land.words().length);
        pendingLandscapeWords=distant==null?new int[][]{land.words()}:new int[][]{land.words(),distant.words()};
        if(landPath!=null)System.out.printf(Locale.ROOT,"PRISM_LANDSCAPE origin=%d,%d cells=%dx%d pitch=%d%n",
                land.x(),land.z(),land.sizeX(),land.sizeZ(),land.pitch());
        if(distant!=null)System.out.printf(Locale.ROOT,"PRISM_DISTANT_LANDSCAPE origin=%d,%d cells=%dx%d pitch=%d offset_words=%d%n",
                distant.x(),distant.z(),distant.sizeX(),distant.sizeZ(),distant.pitch(),landscape.distantOffset());
        System.out.printf(Locale.ROOT,"PRISM_ULTRAFAR seed=%d origin=%d,%d cells=%d pitch=%d hierarchy_load_cpu_ms=%.3f%n",
                tile.seed(),tile.x(),tile.z(),tile.cells(),tile.pitch(),(System.nanoTime()-start)*1.e-6);
    }
    private static boolean contains(TerrainField tile,int x,int z,long spanX,long spanZ){
        long span=(long)tile.cells()*tile.pitch();
        return spanX>0 && spanZ>0 && x>=tile.x() && z>=tile.z()
                && x+spanX<=tile.x()+span && z+spanZ<=tile.z()+span;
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
        var fragment=shader("core/terrain.fsh").replace("#define PRISM_FAR_SHADOWS 0", "#define PRISM_FAR_SHADOWS "+(SHADOW?1:0));
        Map<Identifier,ShaderSource.CachedIncludeSource> includes=new HashMap<>();
        try(var source=new ShaderSource(){
            public String getShader(Identifier id,ShaderType stage){
                return SHADER_ID.equals(id)?(stage==ShaderType.VERTEX?vertex:fragment):null;
            }
            public CachedIncludeSource getInclude(Identifier id){return includes.get(id);}
            public void close(){includes.values().forEach(ShaderSource.CachedIncludeSource::close);}
        }){
            for(String file:List.of("ownership.glsl","terrain.glsl","surface.glsl","landscape_material.glsl","landscape.glsl","scene.glsl")){
                var id=Identifier.fromNamespaceAndPath("prism_ultrafar",file);
                includes.put(id,ShaderSource.CachedIncludeSource.create(id,shader("include/"+file)));
            }
            var result=RenderSystem.getDevice().compilePipeline(pipeline,source,Runnable::run).join().finishCompile();
            if(result==null)throw new IOException("Could not compile the ultra-far terrain pipeline");
            return result;
        }
    }
    private static GpuBuffer upload(String label,int[]... parts){
        int length=0;
        for(var part:parts)length=Math.addExact(length,part.length);
        var data=MemoryUtil.memAlloc(Math.multiplyExact(length,Integer.BYTES));
        try {
            var words=data.asIntBuffer();
            for(var part:parts)words.put(part);
            return RenderSystem.getDevice().createBuffer(()->label,GpuBuffer.USAGE_UNIFORM_TEXEL_BUFFER | GpuBuffer.USAGE_COPY_DST,data);
        } finally {MemoryUtil.memFree(data);}
    }
    private static void worldChanged(Minecraft mc){
        ownership.close();
        world=mc.level;frame=0;
        if(timings!=null)timings.breakInterval();
        var server=mc.getSingleplayerServer();
        Long seed=server==null?Long.getLong("prism.far.serverSeed"):Long.valueOf(server.overworld().getSeed());
        compatible=mc.level!=null && mc.level.dimension()==Level.OVERWORLD && seed!=null && seed.longValue()==tile.seed();
        System.out.println("PRISM_ULTRAFAR active="+compatible+" worldSeed="+seed+" fieldSeed="+tile.seed());
    }
    private static String activeMode(){
        return MODE.equals("compare")?MODES[(int)((frame/PHASE)%3)]:MODE;
    }

    public static void captureOwnership(LevelRenderer renderer,List<ChunkSectionInfo> draws){
        var mc=Minecraft.getInstance();
        if(tile!=null && compatible && world==mc.level && !activeMode().equals("off"))
            ownership.capture(renderer,draws,tile);
    }

    private static boolean ordinaryClearAir(Minecraft mc,FogData fog){
        var server=mc.getSingleplayerServer();
        if(server==null || mc.gameRenderer.gameRenderState().levelRenderState.cameraRenderState.fogType!=FogType.NONE
                || mc.level.getRainLevel(1)>0 || mc.level.getThunderLevel(1)>0
                || mc.gui.hud.getBossOverlay().shouldCreateWorldFog())return false;
        if(mc.getCameraEntity() instanceof LivingEntity living
                && (living.hasEffect(MobEffects.BLINDNESS)||living.hasEffect(MobEffects.DARKNESS)))return false;
        // Only extend the stock clear-air ramp in a known vanilla data-pack configuration.
        // Remote servers and custom environment providers may intentionally use the same endpoints.
        var packs=server.getPackRepository().getSelectedIds();
        return packs.size()==1 && packs.contains("vanilla")
                && fog.environmentalStart==EnvironmentAttributes.FOG_START_DISTANCE.defaultValue()
                && fog.environmentalEnd==EnvironmentAttributes.FOG_END_DISTANCE.defaultValue();
    }

    /** Move the edge fade only when terrain surrounds the entire near view. */

    public static FogData terrainFog(FogData vanilla){
        var mc=Minecraft.getInstance();
        if(!compatible || tile==null || world!=mc.level || activeMode().equals("off"))return vanilla;
        var cam=mc.gameRenderer.gameRenderState().levelRenderState.cameraRenderState;
        double dx=cam.pos.x-tile.x(), dz=cam.pos.z-tile.z(), span=tile.pitch()*tile.cells();
        double inner=Math.min(Math.min(dx,dz),Math.min(span-dx,span-dz));
        // Cylinder enclosing the far corners of the actual near camera frustum at any heading.
        // sqrt(1+tanX^2+tanY^2)*depthFar; use projection scales to also support non-default FOVs.
        float sx=cam.projectionMatrix.m00(),sy=cam.projectionMatrix.m11();
        if(sx==0 || sy==0 || !Float.isFinite(cam.depthFar) || cam.depthFar<=0)return vanilla;
        double outerRadius=cam.depthFar*Math.sqrt(1+1./(sx*sx)+1./(sy*sy));
        if(!(inner>Math.max(vanilla.renderDistanceEnd,outerRadius)+64.))return vanilla;
        var fog=new FogData();
        fog.color=vanilla.color;
        fog.environmentalStart=vanilla.environmentalStart;
        fog.environmentalEnd=ordinaryClearAir(mc,vanilla)
                ?Math.max(vanilla.environmentalEnd,(float)inner):vanilla.environmentalEnd;
        fog.skyEnd=vanilla.skyEnd;
        fog.cloudEnd=vanilla.cloudEnd;
        fog.renderDistanceStart=(float)(inner-64.);
        fog.renderDistanceEnd=(float)inner;
        return fog;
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
    public static void draw(RenderTarget target,SkyRenderState sky,GpuBufferSlice fog){
        if(ExactTerrain.selected() || (MODE.equals("off")&&!PROFILE))return;
        var mc=Minecraft.getInstance();
        if(mc.level==null)return;
        try {
            if(tile==null)prepare(mc);
            if(world!=mc.level)worldChanged(mc);
            if(!compatible)return;
            long start=System.nanoTime();
            if(timings!=null)timings.beginFrame(start);
            long submitStart=System.nanoTime();
            String mode=activeMode();
            var device=RenderSystem.getDevice();
            var encoder=device.createCommandEncoder();
            var cam=mc.gameRenderer.gameRenderState().levelRenderState.cameraRenderState;
            float x=(float)(cam.pos.x-tile.x()), y=(float)cam.pos.y, z=(float)(cam.pos.z-tile.z());
            var vp=new Matrix4f(cam.projectionMatrix).mul(cam.viewRotationMatrix);
            var rect=rectangle(vp,x,y,z,target.width,target.height);
            boolean draw=rect!=null&&!mode.equals("off")&&ownership.ready();
            int view=0;
            if(timings!=null){
                view=31*(31*(31*vp.hashCode()+Float.hashCode(x))+Float.hashCode(y))+Float.hashCode(z);
            }
            int slot=-1;
            if(draw) {
                if(terrain==null)terrain=upload("Prism far terrain",tile.words());
                if(surfaceBuffer==null)surfaceBuffer=upload("Prism far surface",surface.uploadWords());
                if(landscapeBuffer==null){
                    landscapeBuffer=upload("Prism far landscape",pendingLandscapeWords);
                    pendingLandscapeWords=null;
                }
                var nearSections=ownership.upload(encoder);
                if(compiled==null)compiled=compile();
                try(var stack=MemoryStack.stackPush()){
                    var bytes=stack.malloc(192);
                    vp.invert().get(0,bytes);bytes.position(64);
                    bytes.putFloat(x).putFloat(y).putFloat(z).putFloat(tile.pitch());
                    bytes.putFloat(rect.x).putFloat(rect.y).putFloat(rect.z).putFloat(rect.w);
                    bytes.putInt(tile.cells()).putInt(tile.maskOffset()).putInt(mode.equals("flat")?0:1).putInt(SAMPLES|(SHADOW?8:0));
                    bytes.putFloat(-(float)Math.sin(sky.sunAngle)).putFloat((float)Math.cos(sky.sunAngle)).putFloat(0)
                            .putFloat(0);
                    bytes.putFloat(hasSurface?surface.x()-tile.x():0).putFloat(hasSurface?surface.y():0)
                            .putFloat(hasSurface?surface.z()-tile.z():0).putFloat(hasSurface?1:0);
                    bytes.putInt(hasSurface?surface.sizeX():0).putInt(hasSurface?surface.sizeY():0)
                            .putInt(hasSurface?surface.sizeZ():0).putInt(hasSurface && surface.allColumnsValid()?1:0);
                    bytes.putFloat(landscape.localX()).putFloat(landscape.localZ()).putFloat(landscape.pitch()).putFloat(landscape.sizeX()>0?1:0);
                    bytes.putInt(landscape.sizeX()).putInt(landscape.sizeZ()).putInt(landscape.complete()?1:0).putInt(landscape.distantOffset());
                    bytes.flip();
                    var uniforms=encoder.transientMemory().uploadGpu(bytes,device.getDeviceInfo().limits().minUniformOffsetAlignment(),GpuBuffer.USAGE_UNIFORM);
                    if(timings!=null)slot=timings.beginGpu(encoder);
                    try(var pass=encoder.createRenderPass(()->"Prism ultra-far terrain",target.getColorTextureView(),Optional.empty())){
                        pass.setPipeline(compiled);pass.setUniform("FarCamera",uniforms);pass.setUniform("FarTerrain",terrain);
                        pass.setUniform("FarSurface",surfaceBuffer);pass.setUniform("FarOwnership",nearSections);
                        pass.setUniform("FarLandscape",landscapeBuffer);
                        pass.setUniform("Fog",fog);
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
        ExactTerrain.close();
        if(compiled!=null){compiled.close();compiled=null;}
        if(terrain!=null){terrain.close();terrain=null;}
        if(surfaceBuffer!=null){surfaceBuffer.close();surfaceBuffer=null;}
        if(landscapeBuffer!=null){landscapeBuffer.close();landscapeBuffer=null;}
        ownership.close();
        tile=null;surface=null;landscape=null;pendingLandscapeWords=null;world=null;compatible=false;hasSurface=false;frame=0;
        if(timings!=null){try{timings.close();}catch(IOException ex){throw new UncheckedIOException(ex);}finally{timings=null;}}
    }
}
