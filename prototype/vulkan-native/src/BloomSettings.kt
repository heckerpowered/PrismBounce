package prism.primary

import java.io.IOException
import java.nio.file.*
import java.util.*

object BloomSettings {
    enum class Mode {
        OFF,
        STANDARD,
        CONVOLUTION;

        fun id(): String = name.lowercase(Locale.ROOT)

        companion object {
            @JvmStatic
            fun fromId(value: String): Mode {
                for (mode in values()) {
                    if (mode.id().equals(value)) return mode
                }
                return OFF
            }
        }
    }

    private val LOG: System.Logger = System.getLogger(BloomSettings::class.java.name)
    private var current: Mode = Mode.OFF
    private var file: Path? = null

    @JvmStatic fun current(): Mode = current

    @JvmStatic
    fun initialize(configDirectory: Path) {
        file = configDirectory.resolve("prismbounce-bloom.properties")
        current = Mode.OFF
        if (!Files.isRegularFile(file)) return
        try {
            Files.newInputStream(file).use { input ->
                val props = Properties()
                props.load(input)
                current = Mode.fromId(props.getProperty("mode", "off"))
            }
        } catch (failure: Throwable) {
            if (failure !is IOException && failure !is IllegalArgumentException) throw failure
            LOG.log(
                System.Logger.Level.WARNING,
                "Could not read PrismBounce Bloom preference; using OFF",
                failure,
            )
        }
    }

    @Throws(IOException::class)
    @JvmStatic
    fun save(next: Mode) {
        if (file == null) throw IllegalStateException("PrismBounce client settings not initialized")
        Files.createDirectories(file!!.getParent())
        val temporary = Files.createTempFile(file!!.getParent(), "prismbounce-bloom-", ".tmp")
        try {
            Files.writeString(temporary, "mode=" + next.id() + System.lineSeparator())
            try {
                Files.move(
                    temporary,
                    file,
                    StandardCopyOption.REPLACE_EXISTING,
                    StandardCopyOption.ATOMIC_MOVE,
                )
            } catch (ignored: AtomicMoveNotSupportedException) {
                Files.move(temporary, file, StandardCopyOption.REPLACE_EXISTING)
            }
        } finally {
            Files.deleteIfExists(temporary)
        }
        current = next
    }
}
