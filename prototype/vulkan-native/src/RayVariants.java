package prism.primary;

public record RayVariants(boolean clustered,boolean partitioned) {
    static final RayVariants STANDARD=new RayVariants(false,false);

    public static RayVariants requested(){
        return new RayVariants(Boolean.getBoolean("prism.rt.clustered"),Boolean.getBoolean("prism.rt.partitioned"));
    }

    public boolean usesAlternateAcceleration(){return clustered || partitioned;}

    RayVariants supportedBy(boolean clusterAvailable,boolean partitionAvailable){
        return new RayVariants(clustered&&clusterAvailable,partitioned&&partitionAvailable);
    }
}
