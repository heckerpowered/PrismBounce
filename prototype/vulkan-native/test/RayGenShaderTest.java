package prism.primary;

import java.nio.ByteOrder;
import java.nio.file.Files;
import java.nio.file.Path;
import static org.lwjgl.util.shaderc.Shaderc.*;

/** CPU compiler and SPIR-V structure checks; does not instantiate Vulkan. */
public final class RayGenShaderTest {
    private static final int ENTRY_POINT=15, EXTENSION=10, RAY_GENERATION=5313, GL_COMPUTE=5, REORDER_WITH_HINT=5314;
    public static void main(String[] args) throws Exception {
        var source=Files.readString(Path.of(args[0]));
        verify(source,PathDispatch.Compute,false,false);
        verify(source,PathDispatch.Compute,true,true);
        verify(source,PathDispatch.RayGen,true,true);
        verify(source,PathDispatch.Ser,true,true);
        if(RayGenDispatch.align(1,64)!=64 || RayGenDispatch.align(64,64)!=64 ||
                RayGenDispatch.align(65,64)!=128 || RayGenDispatch.align(32,16)!=32)throw new AssertionError("SBT alignment");
        try{RayGenDispatch.align(32,3);throw new AssertionError("Accepted non-power-of-two alignment");}
        catch(IllegalArgumentException expected){}
        try{PathDispatch.Ser.shaderSource(source,false,false);throw new AssertionError("Accepted software SER");}
        catch(IllegalStateException expected){}
    }
    private static void verify(String source,PathDispatch mode,boolean hardware,boolean contacts){
        long compiler=shaderc_compiler_initialize(),options=shaderc_compile_options_initialize(),result=0;
        try{
            if(hardware)shaderc_compile_options_set_target_env(options,shaderc_target_env_vulkan,shaderc_env_version_vulkan_1_2);
            result=shaderc_compile_into_spv(compiler,mode.shaderSource(source,hardware,contacts),
                mode.isRayGen()?shaderc_raygen_shader:shaderc_compute_shader,mode.isRayGen()?"prism-primary.rgen":"prism-primary.comp","main",options);
            if(result==0||shaderc_result_get_compilation_status(result)!=shaderc_compilation_status_success)
                throw new AssertionError(result==0?"No compiler result":shaderc_result_get_error_message(result));
            var bytes=shaderc_result_get_bytes(result).order(ByteOrder.LITTLE_ENDIAN);
            var words=bytes.asIntBuffer();
            if(words.get(0)!=0x07230203)throw new AssertionError("Wrong SPIR-V magic");
            int stage=-1, reorders=0;
            boolean ext=false;
            for(int i=5;i<words.limit();){
                int code=words.get(i)&0xffff,count=words.get(i)>>>16;
                if(count==0||i+count>words.limit())throw new AssertionError("Invalid SPIR-V encoding");
                if(code==ENTRY_POINT)stage=words.get(i+1);
                if(code==REORDER_WITH_HINT)reorders++;
                if(code==EXTENSION){
                    var str=new byte[(count-1)*4];
                    var view=bytes.duplicate();view.position(4*(i+1));view.get(str);
                    if(new String(str,java.nio.charset.StandardCharsets.US_ASCII).startsWith("SPV_EXT_shader_invocation_reorder\0"))ext=true;
                }
                i+=count;
            }
            if(stage!=(mode.isRayGen()?RAY_GENERATION:GL_COMPUTE) || (mode==PathDispatch.Ser)!=(reorders==1&&ext)
                || (mode!=PathDispatch.Ser&&(reorders!=0||ext)))throw new AssertionError("Invalid stage/reordering: "+mode+" "+stage+" "+reorders+" "+ext);
            System.out.printf("SER_SHADER_PASS mode=%s hardware=%s stage=%d reorderOps=%d bytes=%d%n",mode,hardware,stage,reorders,bytes.remaining());
        }finally{if(result!=0)shaderc_result_release(result);shaderc_compile_options_release(options);shaderc_compiler_release(compiler);}
    }
}
