package prism.primary;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;

/** RGB2Spec sigmoid polynomials. Use a supplied sRGB SPEC model, or fit a small
 * table against the same observer that integrates the wavelength packets. */
final class SpectralTables {
    private static final int OBSERVER = 81; // 380..780 nm, endpoints included

    static int append(TransportTables table, Path model) throws IOException {
        int header = table.reserve(3);
        double[][] response = observer();
        int start = table.reserve(3*OBSERVER);
        table.put(header, start);
        for (int i=0; i<OBSERVER; i++) for (int c=0; c<3; c++)
            table.putFloat(start+3*i+c, response[i][c]);
        if (Files.isRegularFile(model)) read(table, header, model);
        else fit(table, header, response);
        return header;
    }

    private static void read(TransportTables table, int header, Path path) throws IOException {
        try (var input = new java.io.DataInputStream(new java.io.BufferedInputStream(Files.newInputStream(path)))) {
            if (input.readInt()!=0x53504543) throw new IOException("Expected RGB2Spec SPEC header");
            int n = Integer.reverseBytes(input.readInt());
            if (n<2 || n>128) throw new IOException("Invalid RGB2Spec resolution");
            int count = n + 9*n*n*n;
            int address = table.reserve(count);
            table.put(header+1, n);
            table.put(header+2, address);
            float previous = -1;
            for (int i=0; i<count; i++) {
                int word = Integer.reverseBytes(input.readInt());
                float x = Float.intBitsToFloat(word);
                if (!Float.isFinite(x) || (i<n && (x<0 || x>1 || x<=previous)))
                    throw new IOException("Invalid RGB2Spec table");
                table.put(address+i, word);
                previous=x;
            }
        }
    }

    // Asymmetric Gaussian approximation to the 1931 observer (Wyman et al.).
    private static double bell(double nm,double center,double left,double right) {
        double t = (nm-center)*(nm<center?left:right);
        return Math.exp(-.5*t*t);
    }

    private static double[][] observer() {
        double[][] result = new double[OBSERVER][3];
        double[] white = new double[3];
        for (int i=0; i<OBSERVER; i++) {
            double nm=380+5*i;
            double x=1.056*bell(nm,599.8,.0264,.0323)+.362*bell(nm,442,.0624,.0374)
                -.065*bell(nm,501.1,.049,.0382);
            double y=.821*bell(nm,568.8,.0213,.0247)+.286*bell(nm,530.9,.0613,.0322);
            double z=1.217*bell(nm,437,.0845,.0278)+.681*bell(nm,459,.0385,.0725);
            double daylight=Math.pow(560/nm,5)/Math.expm1(1.4387769e7/(nm*6504));
            double[] rgb=result[i];
            rgb[0]=daylight*(3.2406*x-1.5372*y-.4986*z);
            rgb[1]=daylight*(-.9689*x+1.8758*y+.0415*z);
            rgb[2]=daylight*(.0557*x-.2040*y+1.0570*z);
            for (int c=0; c<3; c++) white[c]+=rgb[c]*(i==0 || i==OBSERVER-1?.5:1);
        }
        for (double[] row:result) for (int c=0; c<3; c++) row[c]*=(OBSERVER-1)/white[c];
        return result;
    }

    private static void fit(TransportTables table, int header, double[][] observer) {
        final int n=12;
        int start=table.reserve(n+9*n*n*n);
        table.put(header+1,n);
        table.put(header+2,start);
        for (int k=0; k<n; k++) {
            double v=k/(double)(n-1);
            double peak=v*v*(3-2*v);
            table.putFloat(start+k,peak);
            for (int axis=0; axis<3; axis++) for (int y=0; y<n; y++) for (int x=0; x<n; x++) {
                double[] target=new double[3];
                target[axis]=peak;
                target[(axis+1)%3]=peak*x/(n-1);
                target[(axis+2)%3]=peak*y/(n-1);
                double[] p=solve(target,observer);
                int offset=start+n+3*(((axis*n+k)*n+y)*n+x);
                // Convert the well-conditioned [-1,1] fit to nanometres.
                double a=p[0]/40000, b=p[1]/200;
                table.putFloat(offset,a);
                table.putFloat(offset+1,b-1160*a);
                table.putFloat(offset+2,p[2]+580*(580*a-b));
            }
        }
    }

    private static double[] solve(double[] target,double[][] observer) {
        double[] p=new double[3];
        double[][] j=new double[3][4];
        for (int iteration=0; iteration<16; iteration++) {
            for (int c=0; c<3; c++) {
                java.util.Arrays.fill(j[c],0);
                j[c][3]=target[c];
            }
            for (int k=0; k<OBSERVER; k++) {
                double u=(k-40)/40.;
                double t=(p[0]*u+p[1])*u+p[2], f=1/Math.sqrt(1+t*t);
                double weight=(k==0||k==OBSERVER-1?.5:1)/(OBSERVER-1);
                for (int c=0; c<3; c++) {
                    double response=observer[k][c]*weight;
                    double d=.5*response*f*f*f;
                    j[c][0]+=d*u*u;
                    j[c][1]+=d*u;
                    j[c][2]+=d;
                    j[c][3]-=.5*response*(1+t*f);
                }
            }
            if (Math.abs(j[0][3])+Math.abs(j[1][3])+Math.abs(j[2][3])<.00005) break;
            for (int i=0; i<3; i++) {
                for (int k=i+1; k<3; k++) if (Math.abs(j[k][i])>Math.abs(j[i][i])) {
                    double[] swap=j[k]; j[k]=j[i]; j[i]=swap;
                }
                double pivot=j[i][i];
                if (Math.abs(pivot)<1.e-12) return p;
                for (int k=i; k<4; k++) j[i][k]/=pivot;
                for (int row=0; row<3; row++) if (row!=i) {
                    double factor=j[row][i];
                    for (int k=i; k<4; k++) j[row][k]-=factor*j[i][k];
                }
            }
            double norm=Math.max(Math.abs(j[0][3]),Math.max(Math.abs(j[1][3]),Math.abs(j[2][3])));
            for (int k=0; k<3; k++) p[k]+=j[k][3]/Math.max(1,norm/12);
        }
        return p;
    }
}
