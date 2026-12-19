package prism.primary;

import java.nio.ByteOrder;
import java.nio.file.Files;
import java.nio.file.Path;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import static org.lwjgl.util.shaderc.Shaderc.*;

/** CPU compiler and SPIR-V structure checks; does not instantiate Vulkan. */
public final class RayGenShaderTest {
    private static final int ENTRY_POINT=15, EXTENSION=10, RAY_GENERATION=5313, GL_COMPUTE=5, REORDER_WITH_HINT=5314;
    public static void main(String[] args) throws Exception {
        var source=Files.readString(Path.of(args[0]));
        validateStartupPolicy(source);
        for(int strip:new int[]{8,16})verifySwizzleCoverage(strip);
        var plain=new RayVariants(false,false);
        var cluster=new RayVariants(true,false);
        var partition=new RayVariants(false,true);
        var combined=new RayVariants(true,true);
        if(!combined.equals(combined.supportedBy(true,true))||!cluster.equals(combined.supportedBy(true,false))
                ||!partition.equals(combined.supportedBy(false,true))||!plain.equals(combined.supportedBy(false,false)))
            throw new AssertionError("Alternate acceleration modes must resolve independently");
        if(!PathDispatch.eligibleForSer(true,plain)||PathDispatch.eligibleForSer(true,cluster)
                ||PathDispatch.eligibleForSer(true,partition)||PathDispatch.eligibleForSer(true,combined)
                ||PathDispatch.eligibleForSer(false,plain))throw new AssertionError("SER combination gate");
        if(AsyncRrPlan.accelerationConflict(plain,PathDispatch.Compute)!=null
                ||AsyncRrPlan.accelerationConflict(plain,PathDispatch.Ser)==null
                ||AsyncRrPlan.accelerationConflict(cluster,PathDispatch.Compute)==null
                ||AsyncRrPlan.accelerationConflict(partition,PathDispatch.Compute)==null
                ||AsyncRrPlan.accelerationConflict(combined,PathDispatch.Ser)==null)
            throw new AssertionError("Async RR must use the unmodified KHR compute path");
        var property=System.getProperty("prism.rt.dispatch");
        try{
            System.setProperty("prism.rt.dispatch","ser");
            if(PathDispatch.resolved(true,true,plain)!=PathDispatch.Ser
                    ||PathDispatch.resolved(true,false,plain)!=PathDispatch.Compute
                    ||PathDispatch.resolved(true,true,combined)!=PathDispatch.Compute
                    ||PathDispatch.resolved(false,true,plain)!=PathDispatch.Compute)
                throw new AssertionError("SER selection and explicit fallback");
        }finally{
            if(property==null)System.clearProperty("prism.rt.dispatch");
            else System.setProperty("prism.rt.dispatch",property);
        }
        RayGenDispatch.validateDispatchSize(1920,1080,3840L*2160,3840,2160);
        RayGenDispatch.validateDispatchSize(3840,2160,3840L*2160,3840,2160);
        try{RayGenDispatch.validateDispatchSize(7680,4320,3840L*2160,7680,4320);throw new AssertionError("Accepted over-limit resize");}
        catch(IllegalArgumentException expected){}
        try{RayGenDispatch.validateDispatchSize(3850,1024,3840L*2160,3840,2160);throw new AssertionError("Accepted over-limit axis");}
        catch(IllegalArgumentException expected){}
        if(RayGenDispatch.align(1,64)!=64 || RayGenDispatch.align(64,64)!=64 ||
                RayGenDispatch.align(65,64)!=128 || RayGenDispatch.align(32,16)!=32)throw new AssertionError("SBT alignment");
        try{RayGenDispatch.align(32,3);throw new AssertionError("Accepted non-power-of-two alignment");}
        catch(IllegalArgumentException expected){}
        try{PathDispatch.Ser.shaderSource(source,false,false,false);throw new AssertionError("Accepted software SER");}
        catch(IllegalStateException expected){}
    }
    private static void validateStartupPolicy(String source){
        var keys=java.util.List.of("prism.rt.clustered","prism.rt.partitioned","prism.rt.dispatch","prism.swizzle.width");
        var previous=new java.util.HashMap<String,String>();
        for(var key:keys){previous.put(key,System.getProperty(key));System.clearProperty(key);}
        try{
            var requested=RayVariants.requested();
            if(!requested.clustered()||!requested.partitioned()||PathDispatch.selected()!=PathDispatch.Ser
                    ||WorkgroupSwizzle.requestedWidth()!=8||AsyncRrOptions.requested())
                throw new AssertionError("Hardware requested defaults or async OFF changed");
            if(PathDispatch.resolved(true,true,requested)!=PathDispatch.Compute
                    ||PathDispatch.resolved(true,true,requested.supportedBy(false,false))!=PathDispatch.Ser)
                throw new AssertionError("Prefer available alternate AS, otherwise eligible SER");
            if(PathDispatch.Compute.swizzleWidth(true)!=8||PathDispatch.Ser.swizzleWidth(true)!=0
                    ||PathDispatch.Compute.swizzleWidth(false)!=0)
                throw new AssertionError("Workgroup mapping must stay on hardware compute");
            verify(source,PathDispatch.Compute,false,false,false);
            verify(source,PathDispatch.Compute,true,true,false);
            verify(source,PathDispatch.Compute,true,true,true);
            verify(source,PathDispatch.Ser,true,true,false);
            System.setProperty("prism.swizzle.width","16");
            verify(source,PathDispatch.Compute,true,true,true);
            System.setProperty("prism.rt.clustered","false");
            System.setProperty("prism.rt.partitioned","false");
            System.setProperty("prism.rt.dispatch","compute");
            System.setProperty("prism.swizzle.width","0");
            if(RayVariants.requested().usesAlternateAcceleration()||PathDispatch.selected()!=PathDispatch.Compute
                    ||WorkgroupSwizzle.requestedWidth()!=0)
                throw new AssertionError("Explicit disable did not override defaults");
            verify(source,PathDispatch.Compute,true,true,false);
        }finally{
            for(var key:keys){
                String value=previous.get(key);
                if(value==null)System.clearProperty(key);
                else System.setProperty(key,value);
            }
        }
    }

    private static void verifySwizzleCoverage(int strip){
        for(int columns=1;columns<=67;columns++)for(int rows=1;rows<=19;rows++){
            var seen=new java.util.BitSet(columns*rows);
            for(int group=0;group<columns*rows;group++){
                int firstColumn=group/(strip*rows)*strip;
                int actualWidth=Math.min(strip,columns-firstColumn);
                int groupInStrip=group-firstColumn*rows;
                int x=firstColumn+groupInStrip%actualWidth,y=groupInStrip/actualWidth;
                int logical=y*columns+x;
                if(x>=columns||y>=rows||seen.get(logical))throw new AssertionError("Swizzle is not a bijection");
                seen.set(logical);
            }
            if(seen.cardinality()!=columns*rows)throw new AssertionError("Swizzle omitted workgroups");
        }
    }

    private static void verify(String source,PathDispatch mode,boolean hardware,boolean contacts,boolean clustered){
        long compiler=shaderc_compiler_initialize(),options=shaderc_compile_options_initialize(),result=0;
        try{
            if(hardware)shaderc_compile_options_set_target_env(options,shaderc_target_env_vulkan,shaderc_env_version_vulkan_1_2);
            // Match PrimaryCompute. The specialized source can exceed the LWJGL thread stack.
            var shader=MemoryUtil.memUTF8(mode.shaderSource(source,hardware,contacts,clustered),false);
            try(var stack=MemoryStack.stackPush()){
                result=shaderc_compile_into_spv(compiler,shader,mode.isRayGen()?shaderc_raygen_shader:shaderc_compute_shader,
                    stack.UTF8("prism-primary.comp"),stack.UTF8("main"),options);
            }finally{MemoryUtil.memFree(shader);}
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
            System.out.printf("SER_SHADER_PASS mode=%s hardware=%s clustered=%s stage=%d reorderOps=%d bytes=%d%n",mode,hardware,clustered,stage,reorders,bytes.remaining());
        }finally{if(result!=0)shaderc_result_release(result);shaderc_compile_options_release(options);shaderc_compiler_release(compiler);}
    }
}
