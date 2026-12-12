package prism.primary;

public record RayVariants(boolean clustered,boolean partitioned) {
    static final RayVariants STANDARD=new RayVariants(false,false);

    public static boolean opacity(){return Boolean.getBoolean("prism.rt.opacity");}
    public static boolean compact(){return Boolean.getBoolean("prism.rt.compact");}

    public static RayVariants requested(){
        // KHR triangle builds own the micromap association and compacted-size queries.
        if(opacity() || compact())return STANDARD;
        return new RayVariants(Boolean.parseBoolean(System.getProperty("prism.rt.clustered","true")),
            Boolean.parseBoolean(System.getProperty("prism.rt.partitioned","true")));
    }

    public boolean usesAlternateAcceleration(){return clustered || partitioned;}

    public RayVariants supportedBy(boolean clusterAvailable,boolean partitionAvailable){
        return new RayVariants(clustered&&clusterAvailable,partitioned&&partitionAvailable);
    }
}
