package prism.primary;
import java.nio.file.*;
import java.util.concurrent.atomic.AtomicReference;
import com.mojang.brigadier.CommandDispatcher;
import com.mojang.brigadier.exceptions.CommandSyntaxException;

public final class BloomSettingsTest {
    public static void main(String[] argv) throws Exception {
        var directory=Path.of(argv[0]);
        Files.createDirectories(directory);
        var file=directory.resolve("prismbounce-bloom.properties");
        BloomSettings.initialize(directory);
        check(BloomSettings.current()==BloomSettings.Mode.OFF,"initial off");
        var selected=new AtomicReference<BloomSettings.Mode>();
        var dispatcher=new CommandDispatcher<String>();
        BloomOptions.register(dispatcher,s->1,(source,mode)->{
            try{BloomSettings.save(mode);}
            catch(java.io.IOException failure){throw new java.io.UncheckedIOException(failure);}
            selected.set(mode);return 2;
        });
        check(dispatcher.execute("prismbloom","qa")==1,"query");
        for(var mode:BloomSettings.Mode.values()){
            check(dispatcher.execute("prismbloom "+mode.id(),"qa")==2,"accepted "+mode);
            check(selected.get()==mode&&BloomSettings.current()==mode,"applies "+mode);
            check(Files.readString(file).strip().equals("mode="+mode.id()),"persisted "+mode);
            BloomSettings.initialize(directory);
            check(BloomSettings.current()==mode,"restart "+mode);
        }
        try{dispatcher.execute("prismbloom imaginary","qa");throw new AssertionError("unrecognized mode accepted");}
        catch(CommandSyntaxException expected){}
        Files.writeString(file,"mode=imaginary");
        BloomSettings.initialize(directory);
        check(BloomSettings.current()==BloomSettings.Mode.OFF,"invalid stored mode safe");
        check(NativeBloom.fftExtent(960,540)==1024,"960p padded extent");
        check(NativeBloom.fftExtent(1920,1080)==2048,"1080p padded extent");
        check(NativeBloom.fftExtent(2560,1440)==2048,"1440p overlap-save does not grow FFT");
        check(NativeBloom.fftExtent(3840,2160)==2048,"4K overlap-save does not grow FFT");
        for(int[] size:new int[][]{{0,1080},{1989,0}}){
            try{NativeBloom.fftExtent(size[0],size[1]);throw new AssertionError("unsupported extent accepted");}
            catch(RuntimeException expected){}
        }
        var sh=directory.resolve("display");
        Files.createDirectories(sh);
        for(var mode:BloomSettings.Mode.values())Files.writeString(sh.resolve("rr-"+mode.id()+".comp"),RrDisplay.source(mode));
        System.out.println("PASS: parsed actual Brigadier command; OFF default/invalid, mode persistence/reload, bounded FFT extents");
    }
    static void check(boolean value,String label){if(!value)throw new AssertionError(label);}
}
