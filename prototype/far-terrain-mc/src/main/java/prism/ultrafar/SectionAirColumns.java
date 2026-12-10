package prism.ultrafar;

/** World-space, client-authoritative air sections omitted from the terrain draw list. */
public interface SectionAirColumns {
    int prismEmptyMask(int sectionX, int sectionZ);
}
