#include <algorithm>
#include <cmath>
#include <complex>
#include <numbers>
#include <stdexcept>
#include <iostream>
#include <vector>

namespace {
using Complex=std::complex<double>;
using Pixels=std::vector<Complex>;
constexpr int radius=30;
constexpr int fft=2048;
constexpr int span=fft-2*radius;

void check(bool ok,const char* detail){if(!ok)throw std::runtime_error(detail);}
struct Fft {
    std::vector<int> reverse=std::vector<int>(fft);
    Pixels phase=Pixels(fft);
    Fft(){
        for(int i=0;i<fft;i++){
            int value=i;
            for(int bit=1;bit<fft;bit*=2){reverse[i]=2*reverse[i]+(value&1);value>>=1;}
            phase[i]=std::polar(1.,-2.*std::numbers::pi*i/fft);
        }
    }
    void line(Complex* data,bool inverse) const {
        for(int i=0;i<fft;i++)if(i<reverse[i])std::swap(data[i],data[reverse[i]]);
        for(int length=2;length<=fft;length*=2)
            for(int start=0;start<fft;start+=length)
                for(int j=0;j<length/2;j++){
                    auto a=data[start+j],b=data[start+j+length/2];
                    auto p=phase[j*fft/length];
                    b*=(inverse?std::conj(p):p);
                    data[start+j]=a+b;data[start+j+length/2]=a-b;
                }
        if(inverse)for(int i=0;i<fft;i++)data[i]/=fft;
    }
    void square(Pixels& data,bool inverse)const{
        for(int y=0;y<fft;y++)line(data.data()+y*fft,inverse);
        Pixels column(fft);
        for(int x=0;x<fft;x++){
            for(int y=0;y<fft;y++)column[y]=data[y*fft+x];
            line(column.data(),inverse);
            for(int y=0;y<fft;y++)data[y*fft+x]=column[y];
        }
    }
};
struct Tap {int x,y;double mass;};
struct Impulse {int x,y;double value;};

void verify(int w,int h,const Fft& transform){
    std::vector<Tap> taps;
    double mass=0;
    for(int y=-radius;y<=radius;y++)for(int x=-radius;x<=radius;x++){
        double r=std::hypot(x,y);
        if(r>radius)continue;
        double a=r*45./(h*.5),q=a+.02;
        double v=.384*2.61e6*std::exp(-std::pow(a/.02,2))+.478*20.91/std::pow(q,3)+.138*72.37/(q*q);
        taps.push_back({x,y,v});mass+=v;
    }
    Pixels kernel(fft*fft);
    for(auto& t:taps){
        t.mass/=mass;
        kernel[((t.y+fft)%fft)*fft+((t.x+fft)%fft)]=t.mass;
    }
    transform.square(kernel,false);
    check(std::abs(kernel[0]-1.)<1e-12,"kernel DC");
    std::vector<Impulse> test={{0,0,31.},{w-1,h-1,90.},{span-1,320,9.},{span,323,44.},
        {120,span-1,22.},{126,span,23.},{w-2,0,12000.},{w-1,350,72.}};
    if(w>span*2+1){test.push_back({span*2-1,h-150,8.});test.push_back({span*2,h-153,35.});}
    std::vector<double> direct((size_t)w*h);
    double totalExpected=0;
    for(auto p:test){
        check(p.x<w&&p.y<h,"fixture impulse bounds");
        double inside=0;
        for(auto t:taps){
            int x=p.x+t.x,y=p.y+t.y;
            if(x<0||x>=w||y<0||y>=h)continue;
            direct[(size_t)y*w+x]+=p.value*t.mass;
            inside+=t.mass;
        }
        direct[(size_t)p.y*w+p.x]+=p.value*(1.-inside);
        totalExpected+=p.value;
    }
    // Use a double-precision summed-area reference for frame-boundary retained mass.
    constexpr int acc=2*radius+2;
    double sums[acc][acc]{};
    for(auto t:taps)sums[t.y+radius+1][t.x+radius+1]=t.mass;
    for(int y=1;y<acc;y++)for(int x=1;x<acc;x++)sums[y][x]+=sums[y][x-1]+sums[y-1][x]-sums[y-1][x-1];
    auto admitted=[&](int x,int y){
        int xl=std::max(radius+x-w+1,0),yl=std::max(radius+y-h+1,0);
        int xh=std::min(radius+x,2*radius)+1,yh=std::min(radius+y,2*radius)+1;
        return sums[yh][xh]-sums[yl][xh]-sums[yh][xl]+sums[yl][xl];
    };
    constexpr double flat=.31;
    double error=0,total=0;
    int tileCount=0;size_t pixels=0;
    for(int y0=0;y0<h;y0+=span)for(int x0=0;x0<w;x0+=span){
        ++tileCount;
        Pixels input(fft*fft);
        int readX=x0-radius,readY=y0-radius;
        for(int yy=0;yy<fft;yy++)for(int xx=0;xx<fft;xx++)
            if(readX+xx>=0&&readX+xx<w&&readY+yy>=0&&readY+yy<h)input[yy*fft+xx]=flat;
        for(auto p:test)if(p.x>=readX&&p.x<readX+fft&&p.y>=readY&&p.y<readY+fft)
            input[(p.y-readY)*fft+(p.x-readX)]+=p.value;
        transform.square(input,false);
        for(size_t i=0;i<input.size();i++)input[i]*=kernel[i];
        transform.square(input,true);
        for(int y=y0;y<std::min(h,y0+span);y++)for(int x=x0;x<std::min(w,x0+span);x++){
            double source=flat;
            for(auto p:test)if(p.x==x&&p.y==y)source+=p.value;
            double actual=input[(y-readY)*fft+(x-readX)].real()+(1.-admitted(x,y))*source;
            double expected=flat+direct[(size_t)y*w+x];
            error=std::max(error,std::abs(actual-expected));
            total+=actual-flat;++pixels;
        }
    }
    check(pixels==(size_t)w*h,"output partition is incomplete");
    check(error<1e-8,"tiled FFT disagrees with direct normalized convolution");
    check(std::abs(total-totalExpected)<1e-5,"total impulse energy changed");
    std::cout<<"native "<<w<<'x'<<h<<" tiles="<<tileCount<<" all_pixels="<<pixels
             <<" maximum_error="<<error<<" energy_error="<<std::abs(total-totalExpected)<<'\n';
}
}
int main(){Fft transform;verify(3840,2160,transform);verify(4096,2160,transform);}
