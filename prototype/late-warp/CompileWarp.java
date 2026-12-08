import java.nio.file.*;
import static org.lwjgl.util.shaderc.Shaderc.*;

class CompileWarp {
    public static void main(String[] args) throws Exception {
        long compiler = shaderc_compiler_initialize();
        if (compiler == 0) throw new IllegalStateException("shaderc compiler");
        try {
            long result = shaderc_compile_into_spv(compiler, Files.readString(Path.of(args[0])),
                shaderc_compute_shader, "late-warp.comp", "main", 0);
            if (result == 0) throw new IllegalStateException("shaderc result");
            try {
                if (shaderc_result_get_compilation_status(result) != shaderc_compilation_status_success)
                    throw new IllegalStateException(shaderc_result_get_error_message(result));
                var bytes = shaderc_result_get_bytes(result);
                byte[] output = new byte[bytes.remaining()];
                bytes.get(output);
                Files.write(Path.of(args[1]), output);
                System.out.printf("Compiled %d bytes of compute SPIR-V%n", output.length);
            } finally { shaderc_result_release(result); }
        } finally { shaderc_compiler_release(compiler); }
    }
}
