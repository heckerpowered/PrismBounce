package prism.primary;

/**
 * Clear-air response to unit irradiance, indexed by source elevation and
 * relative azimuth. Both celestial bodies share the same tables. Distances
 * in the integrator are km. Cloud extinction is local to the actual ray.
 */
final class AtmosphereTables {
    private static final double R = 6360, TOP = 6460;
    private static final double[] RAYLEIGH = {.005802, .013558, .033100};
    private static final double[] OZONE = {.000650, .001881, .000085};
    private static final int TW = 128, TH = 48, MW = 32, MH = 24, W = 64, H = 64;
    private static final double[] ALTITUDES = {0, .5, 4, 16, 50, 100};
    private static final double SUN_Y = .7556 / Math.sqrt(.5667*.5667+.7556*.7556+.3274*.3274);
    private static final int BELOW_HORIZON = 6, ABOVE_HORIZON = 12;
    private static final int SKY_TEXELS = W * H;
    private final double[] transmittance = new double[3*TW*TH];
    private final double[] multiple = new double[3*MW*MH];

    static int append(TransportTables table, boolean physical) {
        var model = new AtmosphereTables();
        if (physical) {
            model.buildTransmittance();
            model.buildMultiple();
        }
        boolean moving = physical && TransportSettings.CELESTIAL;
        int horizon = moving ? BELOW_HORIZON : 0;
        int steps = moving ? ABOVE_HORIZON : 0;
        int slices = horizon + steps + 1;
        int header = table.reserve(13);
        table.put(header, store(table, model.transmittance));
        table.put(header+1, store(table, model.multiple));
        int sky = table.reserve(3 * SKY_TEXELS * ALTITUDES.length * slices);
        int cdf = table.reserve((1 + SKY_TEXELS) * slices);
        int energy = table.reserve(slices);
        table.put(header+2, sky);
        table.put(header+3, cdf);
        table.put(header+4, W);
        table.put(header+5, H);
        table.put(header+6, TW);
        table.put(header+7, TH);
        table.put(header+8, MW);
        table.put(header+9, MH);
        table.put(header+10, horizon);
        table.put(header+11, steps);
        table.put(header+12, energy);
        for (int i = 0; i < slices; i++) {
            // Concentrate samples around sunrise and sunset, where the
            // response changes fastest. The shader inverts this mapping.
            double t = moving ? (double)(i - horizon) / steps : 0;
            double sourceY = moving ? t * Math.abs(t) : SUN_Y;
            model.buildSky(table, physical, sourceY, sky, cdf, energy+i);
            sky += 3 * SKY_TEXELS * ALTITUDES.length;
            cdf += 1 + SKY_TEXELS;
        }
        return header;
    }

    private static int store(TransportTables table, double[] values) {
        int start = table.reserve(values.length);
        for (int i = 0; i < values.length; i++) table.putFloat(start+i, values[i]);
        return start;
    }

    private static double boundary(double r, double mu) {
        double b = r * mu, ground = b*b + R*R - r*r;
        if (b < 0 && ground >= 0) return -Math.max(1.e-10, -b - Math.sqrt(ground));
        return Math.sqrt(Math.max(0, b*b + TOP*TOP - r*r)) - b;
    }

    private static double altitude(double r, double mu, double d) {
        return Math.max(0, Math.sqrt(r*r + d*(2*r*mu+d)) - R);
    }

    private void buildTransmittance() {
        for (int y = 0; y < TH; y++) for (int x = 0; x < TW; x++) {
            double h = 100 * Math.pow((double)y/(TH-1), 2);
            double mu = 2.0*x/(TW-1)-1;
            double d = boundary(R+h,mu);
            if (d < 0) continue;
            double rayleigh = 0, mie = 0, ozone = 0;
            for (int j = 0; j < 64; j++) {
                double z = altitude(R+h, mu, (j+.5)*d/64);
                rayleigh += Math.exp(-z/8);
                mie += Math.exp(-z/1.2);
                ozone += Math.max(0, 1-Math.abs(z-25)/15);
            }
            for (int c = 0; c < 3; c++) {
                double tau = RAYLEIGH[c]*rayleigh + .00444*mie + OZONE[c]*ozone;
                transmittance[3*(y*TW+x)+c] = Math.exp(-tau*d/64);
            }
        }
    }

    private static double lookup(double[] lut, int w, int h, double mu, double z, int c) {
        double x = Math.clamp(mu*.5+.5, 0, 1)*(w-1);
        double y = Math.sqrt(Math.clamp(z*.01, 0, 1))*(h-1);
        int i = Math.min(w-2,(int)x), j = Math.min(h-2,(int)y);
        int a = 3*(j*w+i)+c, b = a+3*w;
        x -= i;
        y -= j;
        return (1-y)*((1-x)*lut[a]+x*lut[a+3])+y*((1-x)*lut[b]+x*lut[b+3]);
    }

    // Integrate radiance and the response to a unit isotropic incident field
    // simultaneously. Their spherical means give the multiple scattering series.
    private void integrate(double r, double mu, double sunMu, double cosSun, int steps, boolean multi,
                           double[] result) {
        double limit = boundary(r,mu);
        double rayPhase = 3*(1+cosSun*cosSun)/(16*Math.PI);
        double miePhase = .36/(4*Math.PI*Math.pow(1.64-1.6*cosSun,1.5));
        double[] through = {1,1,1};
        for (int j = 0; j < steps; j++) {
            double d0 = Math.abs(limit)*j*j/(steps*steps);
            double d1 = Math.abs(limit)*(j+1)*(j+1)/(steps*steps);
            double mid = .5*(d0+d1);
            double z = altitude(r,mu,mid);
            double sun = (r*sunMu + mid*cosSun)/(R+z);
            double rhoR = Math.exp(-z/8), rhoM = Math.exp(-z/1.2);
            double rhoO = Math.max(0,1-Math.abs(z-25)/15);
            for (int c = 0; c < 3; c++) {
                double ray = RAYLEIGH[c]*rhoR, mie = .003996*rhoM;
                double extinction = ray + .00444*rhoM + OZONE[c]*rhoO;
                double t = Math.exp(-extinction*(d1-d0));
                double weight = through[c]*(1-t)/Math.max(1.e-15,extinction);
                double direct = lookup(transmittance,TW,TH,sun,z,c)*(ray*rayPhase+mie*miePhase);
                double indirect = multi ? 0 : (ray+mie)*lookup(multiple,MW,MH,sun,z,c);
                result[c] += weight*(direct+indirect);
                if (multi) result[c+3] += weight*(ray+mie);
                through[c] *= t;
            }
        }
        if (multi && limit < 0) {
            double sun = Math.max(0,(r*sunMu - limit*cosSun)/R);
            for (int c = 0; c < 3; c++)
                result[c] += through[c]*.18*sun*lookup(transmittance,TW,TH,sun,0,c)/Math.PI;
        }
    }

    private void buildMultiple() {
        int rays = 48;
        for (int y = 0; y < MH; y++) for (int x = 0; x < MW; x++) {
            double r = R+100*Math.pow((double)y/(MH-1),2), sun = 2.0*x/(MW-1)-1;
            double[] integral = new double[6];
            for (int k = 0; k < rays; k++) {
                double mu = 2*(k+.5)/rays-1;
                double cosSun = mu*sun+Math.sqrt((1-mu*mu)*(1-sun*sun))*Math.cos(k*2.399963229728653);
                integrate(r,mu,sun,cosSun,20,true,integral);
            }
            for (int c = 0; c < 3; c++)
                multiple[3*(y*MW+x)+c] = integral[c]/Math.max(.001*rays,rays-integral[c+3]);
        }
    }

    private void buildSky(TransportTables table, boolean physical, double sourceY,
                          int sky, int cdf, int energy) {
        double[] cumulative = new double[1 + SKY_TEXELS];
        double[] rgb = new double[3];
        for (int level = 0; level < ALTITUDES.length; level++) {
            for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
                // Mirror symmetry about the source meridian saves half the
                // storage while retaining the original angular resolution.
                double mu = (y + .5) / H, azimuth = Math.PI * (x + .5) / W;
                double cosSource = mu*sourceY + Math.sqrt((1-mu*mu)*(1-sourceY*sourceY))*Math.cos(azimuth);
                if (physical) {
                    java.util.Arrays.fill(rgb, 0);
                    integrate(R+ALTITUDES[level], mu, sourceY, cosSource, 32, false, rgb);
                } else {
                    rgb[0] = .43-.27*Math.sqrt(mu);
                    rgb[1] = .62-.22*Math.sqrt(mu);
                    rgb[2] = .91+.14*Math.sqrt(mu);
                }
                for (double channel : rgb) table.putFloat(sky++, channel);
                if (level == 0) {
                    int i = y*W+x;
                    cumulative[i+1] = cumulative[i]+.2126*rgb[0]+.7152*rgb[1]+.0722*rgb[2];
                }
            }
        }
        double total = cumulative[SKY_TEXELS];
        table.putFloat(energy, total / SKY_TEXELS);
        // Equal solid angle. Preserve support for clouds and high-altitude
        // views even when the ground-level reference receives no direct sun.
        for (int i = 0; i <= SKY_TEXELS; i++) {
            double uniform = (double)i / SKY_TEXELS;
            table.putFloat(cdf+i, total > 0 ? .95*cumulative[i]/total+.05*uniform : uniform);
        }
    }
}
