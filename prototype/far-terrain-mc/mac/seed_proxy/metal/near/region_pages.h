// Shared by the Metal writer kernels and their Objective-C++ dispatcher.
// The first slots are round counters. A ring of page identifiers follows.
// The readable range has WriterHighWater - WriterPriorLive entries starting
// at WriterHead. Retirements append after it and stay invisible this round.
enum { LakeLanes=32, DepositLanes=4, WideDepositLanes=32, GeodeVolume=33*33*33, GeodeRows=(GeodeVolume+31)/32 };
enum { OccupancyBytes=320, WaterPageWords=256 };
enum { FeatureDomainBytes=96 };
enum { AxisBytes=12, AxisPlanBytes=40 };
// Extra positions above the common foliage span use the sparse world-space table.
enum { GrowthRows=1+25+20+20, SurfaceStampWords=64, StampHeaderWords=2 };
enum { MineralSlots=147456, OreClaimSlots=4096, OreClaimTiles=4 };
enum { WideDeposits=9, NarrowDeposits=14, DependentDeposits=6 };
enum { RegionCover=11, ColumnBytes=61+RegionCover, VersionBytes=ColumnBytes+8, LightIndexBytes=8, DumpCover=91, DumpBytes=61+DumpCover };
enum { DeepPageBytes=40, DeepPageBits=25, DeepPageLimit=(1u<<DeepPageBits)-1u };
enum WriterCounter {
    WriterLive, WriterDeep, WriterErrors, WriterJobs, WriterAffected,
    WriterPriorLive, WriterHighWater, WriterHead, WriterRetired, WriterRing
};

// The log covers a contiguous band of writers plus its one-chunk halo.
// Page identifiers, including the per-lane scratch, are local to the band.
struct WriterLimits {
    unsigned int pages, deep, firstColumn, firstWriter;
};
