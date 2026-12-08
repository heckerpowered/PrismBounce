
import java.nio.file.*;
import static org.lwjgl.util.shaderc.Shaderc.*;

public final class VerifyUnifiedRayShaders {
    public static void main(String[] args)throws Exception{
        String source=Files.readString(Path.of(args[0]));
        verify(source,"software",false,"PRISM_CONTACTS");
        verify(source,"khr",true,"PRISM_CONTACTS");
        verify(source,"cluster",true,"PRISM_CONTACTS","PRISM_CLUSTERS");
        verify(source,"opacity",true,"PRISM_CONTACTS","PRISM_OPACITY");
        verify(source,"khr-dirty",true,"PRISM_CONTACTS","PRISM_STREAM_REPLAY","PRISM_NATIVE_EDIT");
        verify(source,"cluster-dirty",true,"PRISM_CONTACTS","PRISM_STREAM_REPLAY","PRISM_NATIVE_EDIT","PRISM_CLUSTERS");
    }
    private static void verify(String source,String name,boolean hardware,String... defines){
        long c=shaderc_compiler_initialize(),o=shaderc_compile_options_initialize(),r=0;
        if(c==0||o==0)throw new IllegalStateException("Shaderc unavailable");
        try{
            shaderc_compile_options_set_target_env(o,shaderc_target_env_vulkan,shaderc_env_version_vulkan_1_2);
            String header=hardware?"#version 460\n#define PRISM_HARDWARE_RAYS 1":"#version 450";
            for(String define:defines)header+="\n#define "+define+" 1";
            r=shaderc_compile_into_spv(c,source.replace("#version 450",header),shaderc_compute_shader,
                "prism-primary.comp","main",o);
            if(r==0||shaderc_result_get_compilation_status(r)!=shaderc_compilation_status_success)
                throw new IllegalStateException(name+": "+(r==0?"no result":shaderc_result_get_error_message(r)));
            System.out.printf("UNIFIED_AS_SHADER_OK mode=%s bytes=%d%n",name,shaderc_result_get_length(r));
        }finally{
            if(r!=0)shaderc_result_release(r);
            shaderc_compile_options_release(o);
            shaderc_compiler_release(c);
        }
    }
}
