"""Art-directed starting values for the 26.3 pixel-art palette, in linear light."""
from dataclasses import dataclass


@dataclass(frozen=True)
class Profile:
    roughness: float                 # Perceptual, GGX alpha = roughness squared
    variation: float                 # Maximum local deviation from roughness
    relief: float                    # Peak-to-peak height in source texels
    ior: float = 1.5
    conductor: tuple[float, float, float] | None = None
    scatter_radius: float = 0.0      # In blocks, for the connected diffusion estimator
    scatter_weight: float = 0.0

    @property
    def f0(self):
        if self.conductor is not None:
            return self.conductor
        return (((self.ior - 1) / (self.ior + 1)) ** 2,) * 3


# Conductors specify RGB reflectance at normal incidence. The painted sprite
# supplies small-scale variation, so even a dark pixel retains a metal lobe.
IRON = (.56, .57, .58)
COPPER = (.95, .64, .54)
GOLD = (1., .77, .34)
BRASS = (.91, .69, .36)
NETHERITE = (.39, .34, .38)

PROFILES = {
    # Rock faces, cut masonry and fired surfaces
    "stone":          Profile(.78, .09, .30, 1.53),
    "rubble":         Profile(.86, .10, .54, 1.53),
    "granite":        Profile(.68, .14, .25, 1.55),
    "diorite":        Profile(.71, .12, .27, 1.54),
    "andesite":       Profile(.75, .09, .28, 1.53),
    "slate":          Profile(.67, .12, .37, 1.56),
    "basalt":         Profile(.74, .12, .40, 1.59),
    "blackstone":     Profile(.62, .13, .36, 1.59),
    "bedrock":        Profile(.79, .10, .33, 1.57),
    "tuff":           Profile(.88, .07, .43, 1.51),
    "limestone":      Profile(.77, .12, .36, 1.56),
    "sandstone":      Profile(.84, .08, .30, 1.52),
    "cut_stone":      Profile(.57, .09, .16, 1.55),
    "polished":       Profile(.30, .08, .08, 1.55),
    "masonry":        Profile(.69, .13, .44, 1.54),
    "brick":          Profile(.81, .11, .46, 1.52),
    "clay":           Profile(.77, .07, .16, 1.49),
    "terracotta":     Profile(.68, .06, .10, 1.52),
    "glaze":          Profile(.23, .06, .055, 1.52),
    "concrete":       Profile(.81, .045, .10, 1.51),
    "prismarine":     Profile(.46, .14, .28, 1.58),
    "purpur":         Profile(.43, .09, .18, 1.54),
    "end_stone":      Profile(.87, .08, .33, 1.51),
    "netherrack":     Profile(.85, .11, .50, 1.55),
    "nether_brick":   Profile(.62, .12, .38, 1.53),
    "obsidian":       Profile(.21, .10, .21, 1.50),
    "flint":          Profile(.31, .12, .19, 1.54),
    "calcite":        Profile(.53, .14, .23, 1.57),
    "sulfur":         Profile(.57, .12, .31, 1.92),
    "cinnabar":       Profile(.46, .15, .25, 2.55),
    # Loose, porous and saturated ground
    "dirt":           Profile(.91, .07, .39, 1.48),
    "tilled":         Profile(.88, .08, .62, 1.48),
    "wet_soil":       Profile(.48, .17, .46, 1.35),
    "mud":            Profile(.58, .16, .31, 1.38),
    "packed_earth":   Profile(.81, .09, .24, 1.48),
    "sand":           Profile(.90, .06, .21, 1.54),
    "gravel":         Profile(.83, .11, .49, 1.53),
    "powder":         Profile(.94, .04, .16, 1.46),
    "snow":           Profile(.82, .10, .19, 1.31, scatter_radius=.055, scatter_weight=.28),
    "powder_snow":    Profile(.93, .05, .22, 1.31, scatter_radius=.075, scatter_weight=.35),
    "sponge":         Profile(.95, .04, .54, 1.47),
    "wet_sponge":     Profile(.56, .16, .43, 1.35),
    # Wood, fibres and organic matter
    "bark":           Profile(.87, .10, .48, 1.49),
    "end_grain":      Profile(.70, .10, .20, 1.49),
    "stripped":       Profile(.64, .09, .18, 1.49),
    "planks":         Profile(.62, .11, .27, 1.49),
    "joinery":        Profile(.52, .10, .21, 1.50),
    "lacquer":        Profile(.34, .07, .10, 1.52),
    "bamboo":         Profile(.48, .10, .16, 1.48),
    "charred":        Profile(.91, .07, .38, 1.55),
    "straw":          Profile(.84, .11, .34, 1.47),
    "rope":           Profile(.82, .09, .23, 1.46),
    "wool":           Profile(.96, .035, .17, 1.46),
    "cloth":          Profile(.84, .06, .12, 1.46),
    "canvas":         Profile(.73, .07, .055, 1.47),
    "paper":          Profile(.79, .05, .045, 1.47),
    "leather":        Profile(.60, .11, .14, 1.49),
    "fur":            Profile(.91, .07, .10, 1.47),
    "feather":        Profile(.69, .08, .09, 1.50),
    "skin":           Profile(.59, .09, .07, 1.41, scatter_radius=.018, scatter_weight=.15),
    "scales":         Profile(.36, .13, .15, 1.45),
    "wet_skin":       Profile(.25, .09, .09, 1.35),
    "bone":           Profile(.55, .10, .18, 1.54, scatter_radius=.013, scatter_weight=.12),
    "shell":          Profile(.44, .11, .16, 1.54),
    "egg":            Profile(.62, .09, .08, 1.51),
    "chitin":         Profile(.42, .09, .13, 1.56),
    "leaf":           Profile(.52, .13, .14, 1.44),
    "grass":          Profile(.70, .12, .18, 1.44),
    "dry_leaf":       Profile(.85, .09, .16, 1.46),
    "petal":          Profile(.64, .09, .09, 1.43),
    "moss":           Profile(.94, .05, .30, 1.45),
    "kelp":           Profile(.32, .10, .12, 1.36),
    "coral":          Profile(.57, .12, .21, 1.48),
    "fungus":         Profile(.69, .12, .18, 1.43),
    "fruit":          Profile(.40, .10, .11, 1.44),
    "food":           Profile(.75, .12, .18, 1.45),
    "flesh":          Profile(.47, .11, .12, 1.40),
    "wax":            Profile(.42, .10, .14, 1.44, scatter_radius=.025, scatter_weight=.36),
    "resin":          Profile(.33, .10, .14, 1.54, scatter_radius=.018, scatter_weight=.19),
    # Dielectrics. Bulk absorption for windows remains in MTL1.
    "water":          Profile(.075, .025, .09, 1.333),
    "milk":           Profile(.15, .035, .04, 1.35),
    "glass":          Profile(.055, .015, .00, 1.50),
    "ice":            Profile(.17, .07, .10, 1.31),
    "packed_ice":     Profile(.36, .10, .14, 1.31, scatter_radius=.085, scatter_weight=.22),
    "blue_ice":       Profile(.12, .045, .05, 1.31, scatter_radius=.045, scatter_weight=.10),
    "slime":          Profile(.20, .09, .17, 1.36, scatter_radius=.09, scatter_weight=.28),
    "honey":          Profile(.16, .055, .13, 1.49, scatter_radius=.055, scatter_weight=.24),
    "sculk":          Profile(.44, .14, .28, 1.43),
    "eye":            Profile(.15, .05, .035, 1.38),
    "vinyl":          Profile(.36, .06, .06, 1.54),
    # Minerals remain dielectric, including the bright faces of diamond.
    "coal":           Profile(.52, .16, .28, 1.76),
    "quartz":         Profile(.37, .08, .13, 1.54),
    "amethyst":       Profile(.21, .11, .26, 1.55),
    "diamond":        Profile(.12, .055, .09, 2.42),
    "emerald":        Profile(.17, .07, .11, 1.58),
    "lapis":          Profile(.43, .11, .17, 1.51),
    "redstone":       Profile(.30, .10, .16, 1.69),
    "crystal":        Profile(.19, .09, .18, 1.62),
    # Oxides and patina have their own nonconductive surface.
    "iron":           Profile(.32, .10, .11, conductor=IRON),
    "cast_iron":      Profile(.55, .13, .23, conductor=(.37, .38, .40)),
    "raw_iron":       Profile(.49, .16, .31, conductor=IRON),
    "gold":           Profile(.19, .065, .07, conductor=GOLD),
    "raw_gold":       Profile(.36, .13, .27, conductor=GOLD),
    "brass":          Profile(.24, .09, .10, conductor=BRASS),
    "copper":         Profile(.29, .11, .16, conductor=COPPER),
    "raw_copper":     Profile(.43, .14, .27, conductor=COPPER),
    "tarnish":        Profile(.58, .12, .20, 1.69),
    "patina":         Profile(.77, .10, .24, 1.59),
    "netherite":      Profile(.39, .12, .19, conductor=NETHERITE),
    "ancient_debris": Profile(.64, .13, .44, conductor=NETHERITE),
    "lamp":           Profile(.29, .08, .08, 1.48),
    "lava":           Profile(.43, .10, .18, 1.52),
    "flame":          Profile(1., 0., 0., 1.),
    "effect":         Profile(1., 0., 0., 1.),
}
