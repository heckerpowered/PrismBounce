package prism.primary;

import java.io.IOException;
import java.nio.file.*;
import java.util.Properties;
import com.mojang.brigadier.builder.LiteralArgumentBuilder;
import net.fabricmc.api.ClientModInitializer;
import net.fabricmc.fabric.api.client.command.v2.ClientCommandRegistrationCallback;
import net.fabricmc.fabric.api.client.command.v2.FabricClientCommandSource;
import net.fabricmc.loader.api.FabricLoader;
import net.minecraft.network.chat.Component;

public final class AsyncRrOptions implements ClientModInitializer {
    private static Path file;
    private static boolean configured;
    static boolean requested(){return configured;}
    static void load(Path directory){
        file=directory.resolve("prismbounce-async-rr.properties");
        configured=false;
        if(!Files.isRegularFile(file))return;
        try(var stream=Files.newInputStream(file)){
            var properties=new Properties();
            properties.load(stream);
            configured="on".equals(properties.getProperty("mode"));
        }catch(IOException | IllegalArgumentException e){
            System.getLogger(AsyncRrOptions.class.getName()).log(System.Logger.Level.WARNING,"Invalid async RR config; using OFF",e);
        }
    }
    static void save(boolean on)throws IOException{
        Files.createDirectories(file.getParent());
        Path temporary=Files.createTempFile(file.getParent(),"prismbounce-async-rr-", ".tmp");
        try {
            Files.writeString(temporary,on?"mode=on\n":"mode=off\n");
            try{Files.move(temporary,file,StandardCopyOption.ATOMIC_MOVE,StandardCopyOption.REPLACE_EXISTING);}
            catch(AtomicMoveNotSupportedException e){Files.move(temporary,file,StandardCopyOption.REPLACE_EXISTING);}
        }finally{Files.deleteIfExists(temporary);}
        configured=on;
    }
    @Override public void onInitializeClient(){
        load(FabricLoader.getInstance().getConfigDir());
        ClientCommandRegistrationCallback.EVENT.register((dispatcher,access)->{
            var command=LiteralArgumentBuilder.<FabricClientCommandSource>literal("prismasyncrr")
                .executes(ctx->{
                    ctx.getSource().sendFeedback(Component.literal("PrismBounce Async RR: requested "+
                        (configured?"on":"off")+", effective "+PrimaryWorld.asyncStatus()));
                    return 1;
                });
            for(boolean on:new boolean[]{false,true}){
                command.then(LiteralArgumentBuilder.<FabricClientCommandSource>literal(on?"on":"off").executes(ctx->{
                    try{
                        save(on);
                        ctx.getSource().sendFeedback(Component.literal("PrismBounce Async RR: "+(on?"on":"off")+
                            " saved; applies on the next native frame. Run /prismasyncrr to see the effective mode."));
                        return 1;
                    }catch(IOException failure){
                        ctx.getSource().sendError(Component.literal("Could not save Async RR preference: "+failure.getMessage()));
                        return 0;
                    }
                }));
            }
            dispatcher.register(command);
        });
    }
}
