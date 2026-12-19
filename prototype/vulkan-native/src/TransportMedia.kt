package prism.primary

import java.io.IOException
import java.nio.file.Files
import java.nio.file.Path
import java.util.HashMap
import java.util.Properties

/** Scene-local optical volumes, independent of the surface shading records. */
object TransportMedia {
    private const val WORDS: Int = 6

    // A closed region can use different sprites on its top and sides.
    @JvmRecord
    private data class Medium(
        val optics: Int,
        val priority: Int,
        val scattering: Float,
        val anisotropy: Float,
        val dispersion: Float,
        val density: Int,
    )

    @JvmRecord
    private data class Grid(
        val path: Path,
        val width: Int,
        val height: Int,
        val depth: Int,
        val x: Float,
        val y: Float,
        val z: Float,
        val cellSize: Float,
    )

    @Throws(IOException::class)
    @JvmStatic
    fun append(
        table: TransportTables,
        scene: IntArray,
        directory: Path,
        settings: Properties,
    ): Int {
        val mtl = 2 + scene[0]
        val count = scene[mtl + 1]
        var records = 0
        val regions = HashMap<Medium, Int>()
        val grids = HashMap<Grid, Int>()
        for (id in 0 until count) {
            val optics = scene[mtl + 4 + 8 * id + 7]
            if (optics == 0) continue
            if (records == 0) {
                records = table.reserve(Math.addExact(1, Math.multiplyExact(WORDS, count)))
            }
            val key = "medium." + id + "."
            val priority = Integer.parseInt(settings.getProperty(key + "priority", "0"))
            val scattering = (table.number(key + "scattering", 0.0, 0.0, 10000.0)).toFloat()
            val anisotropy = (table.number(key + "anisotropy", 0.0, -0.99, 0.99)).toFloat()
            val abbe = table.number(key + "abbeNumber", 0.0, 0.0, 10000.0)
            if (abbe > 0 && abbe < 1)
                throw IllegalArgumentException(key + "abbeNumber must be zero or at least 1")
            val dispersion = cauchyCoefficient(optics, abbe)
            var density = 0
            if (settings.containsKey(key + "densityFile")) {
                val grid = grid(directory, table, settings, key)
                var address = grids.get(grid)
                if (address == null) {
                    address = appendGrid(table, grid)
                    grids.put(grid, address)
                }
                density = address
            }
            val medium = Medium(optics, priority, scattering, anisotropy, dispersion, density)
            regions.putIfAbsent(medium, id + 1)
            // zero is outside air
            val entry = records + 1 + WORDS * id
            table.put(entry, regions.getValue(medium))
            table.put(entry + 1, priority)
            table.putFloat(entry + 2, scattering.toDouble())
            table.putFloat(entry + 3, anisotropy.toDouble())
            table.putFloat(entry + 4, dispersion.toDouble())
            table.put(entry + 5, density)
        }
        if (records != 0) {
            table.put(records, grids.size)
        }
        return records
    }

    // Region IDs are one-based canonical material numbers. The current
    // medium stays unpacked. Three more words hold the inactive layers.
    @JvmStatic
    fun layerBits(scene: IntArray): Int {
        val materialCount = scene[3 + scene[0]]
        return Math.max(4, Integer.SIZE - Integer.numberOfLeadingZeros(materialCount))
    }

    @JvmStatic
    fun hasDensity(scene: IntArray): Boolean {
        val records = scene[scene[scene.size - 5] + 9]
        return records != 0 && scene[records] != 0
    }

    // n(lambda) = nd + B (1/lambda² - 1/d²), wavelengths in micrometers.
    // Vd = (nd - 1)/(nF - nC) fixes the remaining coefficient.
    private fun cauchyCoefficient(optics: Int, abbe: Double): Float {
        if (abbe == 0.0) return 0f
        val f = 0.48613
        val c = 0.65627
        return ((optics ushr 24) * 0.01 / (abbe * (1 / (f * f) - 1 / (c * c)))).toFloat()
    }

    private fun triple(settings: Properties, key: String): Array<String> {
        val values =
            java.util.regex.Pattern.compile("[,\\s]+")
                .split(settings.getProperty(key, "").trim { it <= ' ' })
        if (values.size != 3) throw IllegalArgumentException(key + " needs three coordinates")
        return values
    }

    private fun grid(
        directory: Path,
        table: TransportTables,
        settings: Properties,
        key: String,
    ): Grid {
        val size = triple(settings, key + "densitySize")
        val origin = triple(settings, key + "densityOrigin")
        val width = Integer.parseInt(size[0])
        val height = Integer.parseInt(size[1])
        val depth = Integer.parseInt(size[2])
        if (width <= 0 || height <= 0 || depth <= 0)
            throw IllegalArgumentException(key + "densitySize")
        val x = java.lang.Float.parseFloat(origin[0])
        val y = java.lang.Float.parseFloat(origin[1])
        val z = java.lang.Float.parseFloat(origin[2])
        if (
            !java.lang.Float.isFinite(x) ||
                !java.lang.Float.isFinite(y) ||
                !java.lang.Float.isFinite(z)
        )
            throw IllegalArgumentException(key + "densityOrigin")
        val step = (table.number(key + "densityCellSize", 1.0, 0.00001, 100000.0)).toFloat()
        val path = directory.resolve(settings.getProperty(key + "densityFile")).normalize()
        return Grid(path, width, height, depth, x, y, z, step)
    }

    // X advances fastest. Four normalized densities share a uint. A field
    // reused by different optical volumes occupies one copy in the scene.
    @Throws(IOException::class)
    private fun appendGrid(table: TransportTables, grid: Grid): Int {
        val count = Math.multiplyExact(Math.multiplyExact(grid.width, grid.height), grid.depth)
        if (Files.size(grid.path) != count.toLong())
            throw IOException(
                java.lang.String.valueOf(grid.path) + " must contain " + count + " density bytes"
            )
        val address = table.reserve(7 + Math.ceilDiv(count, 4))
        table.put(address, grid.width)
        table.put(address + 1, grid.height)
        table.put(address + 2, grid.depth)
        table.putFloat(address + 3, grid.x.toDouble())
        table.putFloat(address + 4, grid.y.toDouble())
        table.putFloat(address + 5, grid.z.toDouble())
        table.putFloat(address + 6, grid.cellSize.toDouble())
        java.io.BufferedInputStream(Files.newInputStream(grid.path)).use { input ->
            var packed = 0
            for (i in 0 until count) {
                val value = input.read()
                if (value < 0) throw IOException("Incomplete density field " + grid.path)
                packed = packed or (value shl (8 * (i and 3)))
                if ((i and 3) == 3 || i + 1 == count) {
                    table.put(address + 7 + i / 4, packed)
                    packed = 0
                }
            }
        }
        return address
    }
}
