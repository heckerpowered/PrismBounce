
package prism.qa;

import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.Arrays;
import net.minecraft.client.Minecraft;
import net.minecraft.client.Screenshot;
import org.spongepowered.asm.mixin.*;
import org.spongepowered.asm.mixin.injection.*;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(targets="prism.primary.PrimaryWorld",remap=false)
public abstract class UnifiedAccelWitness {
    @Shadow private static int frame;
    @Shadow private static int width;
    @Shadow private static int height;
    @Unique private static final int LAST=Integer.getInteger("prism.qa.frames",24);
    @Unique private static final int[] CAPTURES={4,9,17,20,28,40,50};
    @Unique private static final AtomicBoolean DONE=new AtomicBoolean();
    @Unique private static final AtomicInteger EXPECTED=new AtomicInteger();
    @Unique private static final AtomicInteger CAPTURED=new AtomicInteger();
    @Unique private static int previous;
    @Inject(method="frameEnd",at=@At("TAIL"))
    private static void witness(CallbackInfo ci){
        var mc=Minecraft.getInstance();
        if(mc.player==null||frame<1||DONE.get())return;
        if(frame!=previous){
            previous=frame;
            if(Boolean.getBoolean("prism.qa.capture")&&Arrays.binarySearch(CAPTURES,frame)>=0&&frame<=LAST){
                EXPECTED.incrementAndGet();
                Screenshot.grab(mc.gameDirectory,"unified-as-"+frame+".png",
                    mc.gameRenderer.mainRenderTarget(),1,msg->CAPTURED.incrementAndGet());
            }
        }
        if(frame>=LAST&&EXPECTED.get()==CAPTURED.get()&&DONE.compareAndSet(false,true)){
            System.out.printf("UNIFIED_AS_SMOKE_OK frame=%d extent=%dx%d captures=%d%n",
                frame,width,height,CAPTURED.get());
            mc.stop();
        }
    }
}
