package prism.primary;

import java.io.IOException;
import java.util.function.ToIntBiFunction;
import java.util.function.ToIntFunction;
import com.mojang.brigadier.CommandDispatcher;
import com.mojang.brigadier.builder.LiteralArgumentBuilder;
import net.fabricmc.api.ClientModInitializer;
import net.fabricmc.fabric.api.client.command.v2.ClientCommandRegistrationCallback;
import net.fabricmc.loader.api.FabricLoader;
import net.minecraft.network.chat.Component;

public final class BloomOptions implements ClientModInitializer {
    @Override public void onInitializeClient(){
        BloomSettings.initialize(FabricLoader.getInstance().getConfigDir());
        ClientCommandRegistrationCallback.EVENT.register((dispatcher,access)->register(dispatcher,source->{
            source.sendFeedback(Component.literal("PrismBounce Bloom: requested "+BloomSettings.current()
                +", active "+NativeBloom.status()+". Options: off, standard, convolution."));
            return 1;
        },(source,mode)->{
            try{
                BloomSettings.save(mode);
                source.sendFeedback(Component.literal("PrismBounce Bloom: "+mode+" saved; applies on the next native RR frame."));
                return 1;
            }catch(IOException failure){
                source.sendError(Component.literal("Could not save PrismBounce Bloom setting: "+failure.getMessage()));
                return 0;
            }
        }));
    }
    static <S> void register(CommandDispatcher<S> dispatcher,ToIntFunction<S> describe,ToIntBiFunction<S,BloomSettings.Mode> select){
        var command=LiteralArgumentBuilder.<S>literal("prismbloom")
            .executes(ctx->describe.applyAsInt(ctx.getSource()));
        for(var mode:BloomSettings.Mode.values()){
            command.then(LiteralArgumentBuilder.<S>literal(mode.id()).executes(ctx->select.applyAsInt(ctx.getSource(),mode)));
        }
        dispatcher.register(command);
    }
}
