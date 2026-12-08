package prism.primary;

/** Process-wide launch selections. Unsupported experimental combinations fail instead of falsifying A/B. */
public final class RayVariants {
    private RayVariants(){}
    public static boolean clustered(){return Boolean.getBoolean("prism.rt.clustered");}
    public static boolean partitioned(){return Boolean.getBoolean("prism.rt.partitioned");}
    public static boolean opacity(){return Boolean.getBoolean("prism.rt.opacity");}
    public static boolean travel(){return Boolean.getBoolean("prism.rt.travel");}
    static boolean edit(){return Boolean.getBoolean("prism.rt.edit");}
    static boolean editView(){return Boolean.getBoolean("prism.rt.editView");}
    static boolean batchBlas(){return Boolean.parseBoolean(System.getProperty("prism.rt.batchBlas","true"));}
    public static boolean experimental(){return clustered()||partitioned()||opacity()||travel()||edit()||editView();}
    public static void validate(){
        if(clustered()&&opacity())throw new IllegalArgumentException("CLAS with OMM is not a supported PrismBounce combination");
        if(edit()&&opacity())throw new IllegalArgumentException("OMM with dirty-geometry replay is not certified; compare separate arms");
        if((edit()||editView())&&!travel())throw new IllegalArgumentException("An edit replay requires an explicit route");
        if(experimental()&&NativeRayData.mode()==NativeRayData.Mode.Software)
            throw new IllegalArgumentException("Acceleration replay and experimental AS modes require hardware rays");
    }
}
