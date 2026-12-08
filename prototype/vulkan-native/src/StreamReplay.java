package prism.primary;

/** Actual captured section geometry on a deterministic limited-residency camera replay. */
final class StreamReplay {
    static final boolean ENABLED=RayVariants.travel();
    static final int COUNT=50;
    static final int[] CAPTURES={4,9,17,28,40,50};
    private static final float START_X=coordinate("x"), START_Y=coordinate("y"), START_Z=coordinate("z"), STEP_X=coordinate("stepX");
    static float coordinate(String name){
        if(!ENABLED)return 0;
        String key="prism.rt.route."+name;
        var value=System.getProperty(key);
        if(value==null)throw new IllegalArgumentException("Missing "+key);
        float v=Float.parseFloat(value);
        if(!Float.isFinite(v))throw new IllegalArgumentException("Nonfinite "+key);
        return v;
    }
    static float x(int f){return START_X+STEP_X*Math.max(0,f-10);}
    static float y(int f){return START_Y;}
    static float z(int f){return START_Z;}
    static float yawOffset(int f){return f>=5&&f<10?(float)(.18*Math.sin((f-4)*Math.PI/6)):0;}
    static boolean active(int x,int z,int frame){
        if(!ENABLED)return true;
        int cx=(int)Math.floor(x(frame)/16),cz=(int)Math.floor(z(frame)/16);
        return Math.max(Math.abs(cx-x),Math.abs(cz-z))<=1;
    }
}
