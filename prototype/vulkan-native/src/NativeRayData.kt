package prism.primary

import java.io.IOException
import java.nio.*
import java.nio.file.*
import java.security.MessageDigest
import java.security.NoSuchAlgorithmException
import java.util.HexFormat
import java.util.Locale
import java.util.Properties

/** Scene metadata is optional for old software-only scene archives, required for hardware auto. */
class NativeRayData {
    enum class Mode {
        Auto,
        Software,
        RequireHardware,
    }

    private val opacity: ByteArray?
    private val owners: IntBuffer
    private val contacts: IntBuffer
    private val ranks: IntBuffer

    private constructor(
        owners: IntBuffer,
        contacts: IntBuffer,
        ranks: IntBuffer,
        opacity: ByteArray?,
    ) {
        this.opacity = opacity
        this.owners = owners
        this.contacts = contacts
        this.ranks = ranks
    }

    fun opacity(): ByteArray? = opacity

    fun withoutOpacity(): NativeRayData = NativeRayData(owners, contacts, ranks, null)

    fun owners(): IntBuffer = owners.asReadOnlyBuffer()

    fun addContacts(base: IntArray): IntArray {
        val a =
            java.util.Arrays.copyOf(
                base,
                Math.addExact(base.size, Math.addExact(contacts.remaining(), ranks.remaining())),
            )
        contacts.duplicate().get(a, base.size, contacts.remaining())
        ranks.duplicate().get(a, base.size + contacts.remaining(), ranks.remaining())
        return a
    }

    companion object {
        @JvmStatic
        fun mode(): Mode {
            return when (System.getProperty("prism.native.rays", "auto").lowercase(Locale.ROOT)) {
                "auto" -> Mode.Auto
                "software" -> Mode.Software
                "hardware" -> Mode.RequireHardware
                else ->
                    throw IllegalArgumentException(
                        "prism.native.rays must be auto, software or hardware"
                    )
            }
        }

        @Throws(IOException::class)
        @JvmStatic
        fun read(dir: Path, mesh: ByteArray, materials: ByteArray): NativeRayData? {
            val manifest = Properties()
            val names = dir.resolve("ray-layout.properties")
            if (!Files.isRegularFile(names)) return null
            Files.newBufferedReader(names).use { `in` -> manifest.load(`in`) }
            if (!"1".equals(manifest.getProperty("format")))
                throw IllegalArgumentException("Unsupported ray metadata format")
            verify(manifest, "geometry.pbm", mesh)
            verify(manifest, "materials.mtl", materials)
            val owners = words(read(dir, manifest, "sections.pbs"))
            val contacts = words(read(dir, manifest, "contacts.pbc"))
            val ranks = words(read(dir, manifest, "draw-ranks.pbr"))
            val geometry = words(mesh)
            if (geometry.remaining() < 4 || geometry.get(0) != 0x314d4250)
                throw IllegalArgumentException("PBM1")
            val count = geometry.get(2)
            validateOwners(owners, count)
            validateContacts(contacts, count)
            if (
                (ranks.remaining()).toLong() != 2L + count ||
                    ranks.get(0) != 0x31524250 ||
                    ranks.get(1) != count
            )
                throw IllegalArgumentException("Draw rank table does not match PBM1")
            val seen = java.util.BitSet(count)
            for (i in 0 until count) {
                val rank = ranks.get(i + 2)
                if (rank < 0 || rank >= count || seen.get(rank))
                    throw IllegalArgumentException("Invalid draw rank")
                seen.set(rank)
            }
            var opacity: ByteArray? = null
            if (RayVariants.opacity()) {
                try {
                    val candidate = read(dir, manifest, "native-opacity.bin")
                    // A level-one map is a single byte. Only the header and index
                    // array are word-aligned, the payload need not end on a word.
                    val header = ByteBuffer.wrap(candidate).order(ByteOrder.LITTLE_ENDIAN)
                    if (
                        header.remaining() < 16 ||
                            header.getInt(4) != count ||
                            header.getInt(0) != 0x324f4250
                    )
                        throw IllegalArgumentException("Need PBO2 baked for fractional coverage")
                    val level = header.getInt(8)
                    val maps = header.getInt(12)
                    if (
                        level < 1 ||
                            level > 8 ||
                            maps < 0 ||
                            maps > count ||
                            16L + 4L * count + ((1L shl (2 * level)) / 4L) * maps !=
                                candidate.size.toLong()
                    )
                        throw IllegalArgumentException("Bad PBO2 level, count or length")
                    for (i in 0 until count) {
                        val index = header.getInt(16 + i * 4)
                        if (index < -4 || index >= maps)
                            throw IllegalArgumentException("Invalid micromap index")
                    }
                    if (maps > 0) {
                        opacity = candidate
                    } else {
                        System.out.println("PRISM_OMM_DISABLED reason=no mixed microtriangles")
                    }
                } catch (e: Throwable) {
                    if (e !is IOException && e !is IllegalArgumentException) throw e
                    System.out.printf("PRISM_OMM_DISABLED reason=%s%n", e.message)
                }
            }
            return NativeRayData(
                owners.slice(2, count * 3).asReadOnlyBuffer(),
                contacts.asReadOnlyBuffer(),
                ranks.asReadOnlyBuffer(),
                opacity,
            )
        }

        private fun validateOwners(owners: IntBuffer, count: Int) {
            if (
                count <= 0 ||
                    (owners.remaining()).toLong() != 2L + 3L * count ||
                    owners.get(0) != 0x31534250 ||
                    owners.get(1) != count
            )
                throw IllegalArgumentException("Section ownership does not match PBM1")
        }

        private fun validateContacts(contacts: IntBuffer, count: Int) {
            if (
                contacts.remaining() < 5L + count ||
                    contacts.get(0) != 0x31434250 ||
                    contacts.get(1) != count
            )
                throw IllegalArgumentException("Coplanar contact graph does not match PBM1")
            val links = contacts.get(2)
            if (
                links < 0 ||
                    (contacts.remaining()).toLong() != 5L + count + links ||
                    contacts.get(4) != 0 ||
                    contacts.get(4 + count) != links
            )
                throw IllegalArgumentException("Invalid contact graph layout")
            for (i in 0 until count) {
                val first = contacts.get(4 + i)
                val end = contacts.get(5 + i)
                if (first < 0 || end < first || end > links || end - first > 64)
                    throw IllegalArgumentException("Invalid contact adjacency count")
                for (k in first until end) {
                    val peer = contacts.get(5 + count + k)
                    if (peer < 0 || peer >= count || peer == i)
                        throw IllegalArgumentException("Invalid contact peer")
                }
            }
        }

        @Throws(IOException::class)
        private fun read(dir: Path, manifest: Properties, name: String): ByteArray {
            val b = Files.readAllBytes(dir.resolve(name))
            verify(manifest, name, b)
            return b
        }

        private fun verify(manifest: Properties, name: String, bytes: ByteArray) {
            val expected = manifest.getProperty("sha256." + name)
            try {
                val actual =
                    HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(bytes))
                if (
                    expected == null ||
                        !actual.equals(expected.trim { it <= ' ' }, ignoreCase = true)
                )
                    throw IllegalArgumentException(name + " does not match ray-layout.properties")
            } catch (impossible: NoSuchAlgorithmException) {
                throw AssertionError(impossible)
            }
        }

        private fun words(bytes: ByteArray): IntBuffer {
            if ((bytes.size and 3) != 0) throw IllegalArgumentException("Unaligned ray layout data")
            return ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).asIntBuffer()
        }
    }
}
