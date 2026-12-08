package prism.primary;

public record RayVariants(boolean clustered,boolean partitioned) {
    static final RayVariants STANDARD=new RayVariants(false,false);

    public static RayVariants requested(){
        return new RayVariants(Boolean.parseBoolean(System.getProperty("prism.rt.clustered","true")),
            Boolean.parseBoolean(System.getProperty("prism.rt.partitioned","true")));
    }

    public boolean usesAlternateAcceleration(){return clustered || partitioned;}

    public RayVariants supportedBy(boolean clusterAvailable,boolean partitionAvailable){
        return new RayVariants(clustered&&clusterAvailable,partitioned&&partitionAvailable);
    }
}
