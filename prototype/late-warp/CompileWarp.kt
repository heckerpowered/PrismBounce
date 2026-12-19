import java.nio.file.*
import org.lwjgl.util.shaderc.Shaderc.*

object CompileWarp {
    @Throws(Exception::class)
    @JvmStatic
    fun main(args: Array<String>) {
        val compiler = shaderc_compiler_initialize()
        if (compiler == 0L) throw IllegalStateException("shaderc compiler")
        try {
            val result =
                shaderc_compile_into_spv(
                    compiler,
                    Files.readString(Path.of(args[0])),
                    shaderc_compute_shader,
                    "late-warp.comp",
                    "main",
                    0L,
                )
            if (result == 0L) throw IllegalStateException("shaderc result")
            try {
                if (
                    shaderc_result_get_compilation_status(result) !=
                        shaderc_compilation_status_success
                )
                    throw IllegalStateException(shaderc_result_get_error_message(result))
                val bytes = shaderc_result_get_bytes(result)!!
                val output = ByteArray(bytes.remaining())
                bytes.get(output)
                Files.write(Path.of(args[1]), output)
                System.out.printf("Compiled %d bytes of compute SPIR-V%n", output.size)
            } finally {
                shaderc_result_release(result)
            }
        } finally {
            shaderc_compiler_release(compiler)
        }
    }
}
