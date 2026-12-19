package prism.primary

@JvmRecord
data class RayVariants(val clustered: Boolean, val partitioned: Boolean) {
    fun usesAlternateAcceleration(): Boolean = clustered || partitioned

    fun supportedBy(clusterAvailable: Boolean, partitionAvailable: Boolean): RayVariants =
        RayVariants(clustered && clusterAvailable, partitioned && partitionAvailable)

    companion object {
        @JvmField val STANDARD: RayVariants = RayVariants(false, false)

        @JvmStatic fun opacity(): Boolean = java.lang.Boolean.getBoolean("prism.rt.opacity")

        @JvmStatic fun compact(): Boolean = java.lang.Boolean.getBoolean("prism.rt.compact")

        @JvmStatic
        fun requested(): RayVariants {
            // KHR triangle builds own the micromap association and compacted-size queries.
            if (opacity() || compact()) return STANDARD
            return RayVariants(
                java.lang.Boolean.parseBoolean(System.getProperty("prism.rt.clustered", "true")),
                java.lang.Boolean.parseBoolean(System.getProperty("prism.rt.partitioned", "true")),
            )
        }
    }
}
