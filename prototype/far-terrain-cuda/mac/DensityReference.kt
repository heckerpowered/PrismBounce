package mccuda.oracle

import java.nio.file.Files
import java.nio.file.Path
import net.minecraft.SharedConstants
import net.minecraft.server.Bootstrap
import net.minecraft.world.level.levelgen.Beardifier
import net.minecraft.world.level.levelgen.NoiseChunk
import net.minecraft.world.level.levelgen.RandomState
import net.minecraft.world.level.levelgen.blending.Blender
import net.minecraft.world.level.levelgen.densityfunction.DensityVolume

/** One bit per block in Z, X, Y order. The lowest Y in each byte uses the low bit. */
object DensityReference {
    @JvmStatic
    @Throws(Exception::class)
    fun main(args: Array<String>) {
        val seed = args[0].toLong()
        val x0 = args[1].toInt()
        val z0 = args[2].toInt()
        val span = args[3].toInt()
        require((x0 or z0 or span) % 16 == 0 && span > 0) { "chunk alignment" }

        SharedConstants.tryDetectVersion()
        Bootstrap.bootStrap()
        check(Main.MC_VERSION == SharedConstants.getCurrentVersion().name()) { "version" }

        val vanilla = Main.Vanilla()
        val settings = vanilla.overworld
        val picker = ChunkDump.fluidPicker(settings)
        val state = RandomState.create(vanilla.noises, seed, settings)
        val height = settings.noiseSettings().height()
        val minY = settings.noiseSettings().minY()
        val bytesPerColumn = height / 8
        val mask = ByteArray(Math.multiplyExact(span * bytesPerColumn, span))

        for (cz in 0 until span step 16) {
            for (cx in 0 until span step 16) {
                val volume = DensityVolume(16, height, 16, x0 + cx, minY, z0 + cz)
                NoiseChunk(state, Beardifier.EMPTY, settings, picker, Blender.empty(), volume)
                    .use { chunk ->
                        val sampler =
                            chunk.cachingSamplers().get(settings.noiseRouter().finalDensity())
                        sampler.sampleVolume(volume).use { density ->
                            for (z in 0 until 16) {
                                for (x in 0 until 16) {
                                    val offset = ((cz + z) * span + cx + x) * bytesPerColumn
                                    for (y in 0 until height) {
                                        if (density.get(volume.indexUnchecked(x, y, z)) > 0) {
                                            val index = offset + y / 8
                                            mask[index] =
                                                (mask[index].toInt() or (1 shl (y % 8))).toByte()
                                        }
                                    }
                                }
                            }
                        }
                    }
            }
        }

        Files.write(Path.of(args[4]), mask)
        System.out.printf(
            "%d chunks, y=[%d,%d), %,d bytes%n",
            span * span / 256,
            minY,
            minY + height,
            mask.size,
        )
    }
}
