package prism.primary

import com.mojang.brigadier.builder.LiteralArgumentBuilder
import java.io.IOException
import java.nio.file.*
import java.util.Properties
import net.fabricmc.api.ClientModInitializer
import net.fabricmc.fabric.api.client.command.v2.ClientCommandRegistrationCallback
import net.fabricmc.fabric.api.client.command.v2.FabricClientCommandSource
import net.fabricmc.loader.api.FabricLoader
import net.minecraft.network.chat.Component

class AsyncRrOptions : ClientModInitializer {
    override fun onInitializeClient() {
        load(FabricLoader.getInstance().getConfigDir())
        ClientCommandRegistrationCallback.EVENT.register({ dispatcher, access ->
            val command =
                LiteralArgumentBuilder.literal<FabricClientCommandSource>("prismasyncrr")
                    .executes({ ctx ->
                        ctx.getSource()
                            .sendFeedback(
                                Component.literal(
                                    "PrismBounce Async RR: requested " +
                                        (if (configured) "on" else "off") +
                                        ", effective " +
                                        PrimaryWorld.asyncStatus()
                                )
                            )
                        1
                    })
            for (on in booleanArrayOf(false, true)) {
                command.then(
                    LiteralArgumentBuilder.literal<FabricClientCommandSource>(
                            if (on) "on" else "off"
                        )
                        .executes({ ctx ->
                            try {
                                save(on)
                                ctx.getSource()
                                    .sendFeedback(
                                        Component.literal(
                                            "PrismBounce Async RR: " +
                                                (if (on) "on" else "off") +
                                                " saved; applies on the next native frame. Run /prismasyncrr to see the effective mode."
                                        )
                                    )
                                1
                            } catch (failure: IOException) {
                                ctx.getSource()
                                    .sendError(
                                        Component.literal(
                                            "Could not save Async RR preference: " + failure.message
                                        )
                                    )
                                0
                            }
                        })
                )
            }
            dispatcher.register(command)
        })
    }

    companion object {
        private var file: Path? = null
        private var configured: Boolean = false

        @JvmStatic fun requested(): Boolean = configured

        @JvmStatic
        fun load(directory: Path) {
            file = directory.resolve("prismbounce-async-rr.properties")
            configured = false
            if (!Files.isRegularFile(file)) return
            try {
                Files.newInputStream(file).use { stream ->
                    val properties = java.util.Properties()
                    properties.load(stream)
                    configured = "on".equals(properties.getProperty("mode"))
                }
            } catch (e: Throwable) {
                if (e !is IOException && e !is IllegalArgumentException) throw e
                System.getLogger(AsyncRrOptions::class.java.name)
                    .log(System.Logger.Level.WARNING, "Invalid async RR config; using OFF", e)
            }
        }

        @Throws(IOException::class)
        @JvmStatic
        fun save(on: Boolean) {
            Files.createDirectories(file!!.getParent())
            val temporary =
                Files.createTempFile(file!!.getParent(), "prismbounce-async-rr-", ".tmp")
            try {
                Files.writeString(temporary, if (on) "mode=on\n" else "mode=off\n")
                try {
                    Files.move(
                        temporary,
                        file,
                        StandardCopyOption.ATOMIC_MOVE,
                        StandardCopyOption.REPLACE_EXISTING,
                    )
                } catch (e: AtomicMoveNotSupportedException) {
                    Files.move(temporary, file, StandardCopyOption.REPLACE_EXISTING)
                }
            } finally {
                Files.deleteIfExists(temporary)
            }
            configured = on
        }
    }
}
