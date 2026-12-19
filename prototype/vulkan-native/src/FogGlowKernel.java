package prism.primary;

/** Photopic core, corneal scatter and broad tail from Spencer et al. §3.2. */
final class FogGlowKernel {
    /** Largest displacement that can fit inside the existing linear-convolution padding. */
    static final int FFT_PADDING=60;
    static final float SCALE=.5f;
    static final float INTENSITY=1.f;
    static final int RADIUS_PIXELS=(int)(FFT_PADDING*SCALE);
    private static final double REFERENCE_VERTICAL_SPAN_DEGREES=45.0;

    private FogGlowKernel(){}

    static float degreesPerPixel(int rasterHeight){
        return (float)(REFERENCE_VERTICAL_SPAN_DEGREES/(rasterHeight*SCALE));
    }

    static float inverseMass(float degreesPerPixel){
        double mass=0.;
        int radius=RADIUS_PIXELS;
        for(int y=-radius;y<=radius;y++)for(int x=-radius;x<=radius;x++){
            int r2=x*x+y*y;
            if(r2<=radius*radius)mass+=opticalResponse(Math.sqrt(r2)*degreesPerPixel);
        }
        return (float)(1./mass);
    }

    static double opticalResponse(double angleDegrees){
        double coreCoordinate=50.*angleDegrees;
        double falloff=1./(angleDegrees+.02);
        return 1_002_240.*Math.exp(-coreCoordinate*coreCoordinate)
            +falloff*falloff*(9.98706+9.99498*falloff);
    }
}
