package prism.primary

import com.mojang.brigadier.CommandDispatcher
import com.mojang.brigadier.builder.LiteralArgumentBuilder
import java.io.IOException
import java.util.function.ToIntBiFunction
import java.util.function.ToIntFunction
import net.fabricmc.api.ClientModInitializer
import net.fabricmc.fabric.api.client.command.v2.ClientCommandRegistrationCallback
import net.fabricmc.loader.api.FabricLoader
import net.minecraft.network.chat.Component

class BloomOptions : ClientModInitializer {
    override fun onInitializeClient() {
        BloomSettings.initialize(FabricLoader.getInstance().getConfigDir())
        ClientCommandRegistrationCallback.EVENT.register({ dispatcher, access ->
            register(
                dispatcher,
                { source ->
                    source.sendFeedback(
                        Component.literal(
                            "PrismBounce Bloom: requested " +
                                BloomSettings.current() +
                                ", active " +
                                NativeBloom.status() +
                                ". Options: off, standard, convolution."
                        )
                    )
                    1
                },
                { source, mode ->
                    try {
                        BloomSettings.save(mode)
                        source.sendFeedback(
                            Component.literal(
                                "PrismBounce Bloom: " +
                                    mode +
                                    " saved; applies on the next native RR frame."
                            )
                        )
                        1
                    } catch (failure: IOException) {
                        source.sendError(
                            Component.literal(
                                "Could not save PrismBounce Bloom setting: " + failure.message
                            )
                        )
                        0
                    }
                },
            )
        })
    }

    companion object {
        @JvmStatic
        fun <S> register(
            dispatcher: CommandDispatcher<S>,
            describe: ToIntFunction<S>,
            select: ToIntBiFunction<S, BloomSettings.Mode>,
        ) {
            val command =
                LiteralArgumentBuilder.literal<S>("prismbloom")
                    .executes({ ctx -> describe.applyAsInt(ctx.getSource()) })
            for (mode in BloomSettings.Mode.values()) {
                command.then(
                    LiteralArgumentBuilder.literal<S>(mode.id())
                        .executes({ ctx -> select.applyAsInt(ctx.getSource(), mode) })
                )
            }
            dispatcher.register(command)
        }
    }
}
