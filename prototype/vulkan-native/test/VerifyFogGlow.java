package prism.primary;
import java.nio.file.*;
import static org.lwjgl.util.shaderc.Shaderc.*;
public final class VerifyFogGlow {
    public static void main(String[] args)throws Exception {
        for(int[] size:new int[][]{{640,480,1024},{960,540,1024},{540,960,1024},{1280,720,2048},
                                 {1920,1080,2048},{1080,1920,2048},{1988,900,2048}}){
            if(FogGlowKernel.SCALE!=.5f||FogGlowKernel.INTENSITY!=1.f||FogGlowKernel.RADIUS_PIXELS!=30)throw new AssertionError("Preset changed");
            if(NativeBloom.fftExtent(size[0],size[1])!=size[2])throw new AssertionError("Wrong range");
            if(size[2]-Math.max(size[0],size[1])<FogGlowKernel.RADIUS_PIXELS)throw new AssertionError("Insufficient padding");
            float angle=FogGlowKernel.degreesPerPixel(size[1]);
            double sum=0.,tail=0.;
            float norm=FogGlowKernel.inverseMass(angle);
            int kr=FogGlowKernel.RADIUS_PIXELS;
            for(int y=-kr;y<=kr;y++)for(int x=-kr;x<=kr;x++){
                int sq=x*x+y*y;
                if(sq>kr*kr)continue;
                double k=FogGlowKernel.opticalResponse(Math.sqrt(sq)*angle)*norm;
                if(k<0||!Double.isFinite(k))throw new AssertionError("Nonfinite/negative PSF");
                sum+=k;if(sq>15*15)tail+=k;
            }
            if(Math.abs(sum-1)>1e-7||tail<.0001)throw new AssertionError("Bad DC/tail");
            System.out.printf("FOG_GLOW_KERNEL %dx%d fft=%d dc=%.9f tailAfter15=%.7f angleDegrees=%.7f%n",
                size[0],size[1],size[2],sum,tail,angle);
        }
        for(int[] size:new int[][]{{2560,1440,2},{3840,2160,4},{2160,3840,4},{4096,2160,6},{1989,1024,2}}){
            if(NativeBloom.fftExtent(size[0],size[1])!=2048)throw new AssertionError("Native output changed FFT");
            var plan=FogGlowTilePlan.over(size[0],size[1],2048,FogGlowKernel.RADIUS_PIXELS);
            if(plan.tiles().size()!=size[2])throw new AssertionError("Wrong tile count");
        }
        Path input=Path.of(args[0]);
        long compiler=shaderc_compiler_initialize();
        try(var paths=Files.list(input)){
            for(var shader:paths.filter(x->x.getFileName().toString().endsWith(".comp")).sorted().toList()){
                long result=shaderc_compile_into_spv(compiler,Files.readString(shader),shaderc_glsl_compute_shader,shader.getFileName().toString(),"main",0);
                try{
                    if(result==0||shaderc_result_get_compilation_status(result)!=shaderc_compilation_status_success)
                        throw new AssertionError(result==0?"null":shaderc_result_get_error_message(result));
                    System.out.printf("FOG_GLOW_SHADERC %s bytes=%d%n",shader.getFileName(),shaderc_result_get_length(result));
                }finally{if(result!=0)shaderc_result_release(result);}
            }
        }finally{shaderc_compiler_release(compiler);}
    }
}
