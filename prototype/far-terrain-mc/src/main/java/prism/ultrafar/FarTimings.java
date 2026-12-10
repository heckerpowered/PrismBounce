package prism.ultrafar;

import com.mojang.renderpearl.api.commands.*;
import com.mojang.renderpearl.api.device.GpuDevice;
import java.io.*;
import java.nio.file.*;
import java.util.Locale;

/** Timestamp slots remain owned by a frame until its GPU results are available. */
final class FarTimings implements AutoCloseable {
    private static final int SLOTS=12;
    private final GpuQueryPool pool;
    private final BufferedWriter csv;
    private final float period;
    private final Sample[] pending=new Sample[SLOTS];
    private Sample previous;
    private int cursor, written;
    record Sample(long frame, String mode, boolean measured, int view, int width, int height, boolean drew,
                  double cpuMs, int slot, long started) {}

    FarTimings(GpuDevice device, Path dir) throws IOException {
        Files.createDirectories(dir);
        var path=Files.createTempFile(dir,"ultrafar-",".csv");
        csv=Files.newBufferedWriter(path);
        csv.write("frame,mode,measured,view,width,height,drawn,frame_interval_ms,submit_cpu_ms,far_pass_gpu_ms\n");
        csv.flush();
        period=device.getDeviceInfo().timestampPeriod();
        pool=period>0 ? device.createTimestampQueryPool(SLOTS*2) : null;
        System.out.println("PRISM_ULTRAFAR csv="+path+" gpu="+device.getDeviceInfo().name()+" timestamp_ns="+period);
    }

    private final double[] intervals=new double[SLOTS];
    private void emit(Sample s,double interval,double gpuMs) throws IOException {
        csv.write(String.format(Locale.ROOT,"%d,%s,%s,%08x,%d,%d,%s,%.5f,%.5f,%s%n",s.frame,s.mode,s.measured,
                s.view,s.width,s.height,s.drew,interval,s.cpuMs,Double.isNaN(gpuMs)?"":String.format(Locale.ROOT,"%.6f",gpuMs)));
        if (++written%60==0) csv.flush();
    }
    void beginFrame(long now) throws IOException {
        if (previous!=null) {
            double dt=(now-previous.started)*1e-6;
            if(previous.slot<0)emit(previous,dt,Double.NaN);
            else {pending[previous.slot]=previous;intervals[previous.slot]=dt;}
            previous=null;
        }
        pollResults();
    }
    private void pollResults() throws IOException {
        if(pool==null)return;
        for(int i=0;i<SLOTS;++i)if(pending[i]!=null) {
            var values=pool.getValues(2*i,2);
            if(values[0].isPresent() && values[1].isPresent()){
                emit(pending[i],intervals[i],(values[1].getAsLong()-values[0].getAsLong())*(double)period*1e-6);
                pending[i]=null;
            }
        }
    }
    int beginGpu(CommandEncoder encoder) {
        if(pool==null)return -1;
        for(int n=0;n<SLOTS;n++) {
            int slot=cursor;cursor=(cursor+1)%SLOTS;
            if(pending[slot]==null){encoder.writeTimestamp(pool,2*slot);return slot;}
        }
        return -1;
    }
    void endGpu(CommandEncoder encoder,int slot) { if(slot>=0)encoder.writeTimestamp(pool,2*slot+1); }
    void endFrame(Sample sample){previous=sample;}
    void breakInterval(){
        if(previous!=null && previous.slot>=0){
            pending[previous.slot]=previous;intervals[previous.slot]=Double.NaN;
        }
        previous=null;
    }
    public void close() throws IOException {
        try {
            if(previous!=null && previous.slot<0)emit(previous,Double.NaN,Double.NaN);
            breakInterval();
            pollResults();
            for(int i=0;i<SLOTS;i++)if(pending[i]!=null)emit(pending[i],intervals[i],Double.NaN);
        } finally {
            // In-flight queries can be destroyed once the encoder has finished.
            if(pool!=null)pool.close();
            csv.close();
        }
    }
}
