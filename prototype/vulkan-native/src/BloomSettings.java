package prism.primary;

import java.io.IOException;
import java.nio.file.*;
import java.util.*;

final class BloomSettings {
    enum Mode {
        OFF, STANDARD, CONVOLUTION;
        String id(){return name().toLowerCase(Locale.ROOT);}
        static Mode fromId(String value){
            for(var mode:values())if(mode.id().equals(value))return mode;
            return OFF;
        }
    }

    private static final System.Logger LOG=System.getLogger(BloomSettings.class.getName());
    private static Mode current=Mode.OFF;
    private static Path file;
    private BloomSettings(){}
    static Mode current(){return current;}
    static void initialize(Path configDirectory){
        file=configDirectory.resolve("prismbounce-bloom.properties");
        current=Mode.OFF;
        if(!Files.isRegularFile(file))return;
        try(var input=Files.newInputStream(file)){
            var props=new Properties();
            props.load(input);
            current=Mode.fromId(props.getProperty("mode","off"));
        }catch(IOException|IllegalArgumentException failure){
            LOG.log(System.Logger.Level.WARNING,"Could not read PrismBounce Bloom preference; using OFF",failure);
        }
    }
    static void save(Mode next) throws IOException {
        if(file==null)throw new IllegalStateException("PrismBounce client settings not initialized");
        Files.createDirectories(file.getParent());
        var temporary=Files.createTempFile(file.getParent(),"prismbounce-bloom-", ".tmp");
        try{
            Files.writeString(temporary,"mode="+next.id()+System.lineSeparator());
            try{Files.move(temporary,file,StandardCopyOption.REPLACE_EXISTING,StandardCopyOption.ATOMIC_MOVE);}
            catch(AtomicMoveNotSupportedException ignored){Files.move(temporary,file,StandardCopyOption.REPLACE_EXISTING);}
        }finally{Files.deleteIfExists(temporary);}
        current=next;
    }
}
