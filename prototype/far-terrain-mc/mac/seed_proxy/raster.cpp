// Execute the same position transform and subpixel offsets as Minecraft. The caller supplies opaque inner depth.
#define GL_SILENCE_DEPRECATION
#include <OpenGL/OpenGL.h>
#include <OpenGL/CGLRenderers.h>
#include <OpenGL/gl3ext.h>
#include <OpenGL/gl3.h>
#include <array>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <vector>
using Clock=std::chrono::steady_clock;
struct Context {
    CGLContextObj context{};
    Context() {
        CGLPixelFormatAttribute attr[]={kCGLPFAOpenGLProfile,(CGLPixelFormatAttribute)kCGLOGLPVersion_GL4_Core,kCGLPFAAccelerated,(CGLPixelFormatAttribute)0};
        CGLPixelFormatObj fmt{};int n=0;
        if(CGLChoosePixelFormat(attr,&fmt,&n)||!n||CGLCreateContext(fmt,nullptr,&context))throw std::runtime_error("No hardware OpenGL context");
        CGLReleasePixelFormat(fmt);CGLSetCurrentContext(context);
    }
    ~Context(){CGLSetCurrentContext(nullptr);CGLReleaseContext(context);}
};
GLuint shader(GLenum stage,const char* src) {
    auto sh=glCreateShader(stage);glShaderSource(sh,1,&src,nullptr);glCompileShader(sh);
    int ok;glGetShaderiv(sh,GL_COMPILE_STATUS,&ok);if(!ok)throw std::runtime_error("Shader compile failed");
    return sh;
}
template<class T> void read(std::ifstream& f,T* dest,size_t n){if(!f.read(reinterpret_cast<char*>(dest),n*sizeof(T)))throw std::runtime_error("Incomplete raster input");}
int main(int argc,char** argv) try {
    Context ctx; GLint bits;glGetIntegerv(GL_SUBPIXEL_BITS,&bits);
    if(argc==1){std::cout<<glGetString(GL_RENDERER)<<" subpixel bits "<<bits<<"\n";return 0;}
    if(argc!=4)throw std::runtime_error("usage: raster mesh depth output");
    std::ifstream f(argv[1],std::ios::binary),d(argv[2],std::ios::binary);
    uint32_t triangles; read(f,&triangles,1);
    std::array<float,16> rot,p;read(f,rot.data(),16);read(f,p.data(),16);
    std::vector<float> verts(size_t(triangles)*9);read(f,verts.data(),verts.size());
    uint32_t y0,h;read(d,&y0,1);read(d,&h,1);if(y0+h>540||!h)throw std::runtime_error("Bad strip");
    GLuint pr=glCreateProgram();
    glAttachShader(pr,shader(GL_VERTEX_SHADER,"#version 410 core\nlayout(location=0) in vec3 pos;uniform mat4 proj;uniform mat4 rot;void main(){gl_Position=proj*rot*vec4(pos,1.);}"));
    glAttachShader(pr,shader(GL_FRAGMENT_SHADER,"#version 410 core\nlayout(location=0) out uint id;void main(){id=uint(gl_PrimitiveID)+1u;}"));
    glLinkProgram(pr);GLint ok;glGetProgramiv(pr,GL_LINK_STATUS,&ok);if(!ok)throw std::runtime_error("Shader link failed");glUseProgram(pr);
    GLuint vao,vbo,fb,tex[2];glGenVertexArrays(1,&vao);glBindVertexArray(vao);glGenBuffers(1,&vbo);glBindBuffer(GL_ARRAY_BUFFER,vbo);glBufferData(GL_ARRAY_BUFFER,verts.size()*sizeof(float),verts.data(),GL_STATIC_DRAW);
    glEnableVertexAttribArray(0);glVertexAttribPointer(0,3,GL_FLOAT,0,0,nullptr);
    glGenFramebuffers(1,&fb);glBindFramebuffer(GL_FRAMEBUFFER,fb);glGenTextures(2,tex);
    for(int i=0;i<2;i++) {
        glBindTexture(GL_TEXTURE_2D,tex[i]);
        glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MIN_FILTER,GL_NEAREST);glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MAG_FILTER,GL_NEAREST);
        glTexImage2D(GL_TEXTURE_2D,0,i?GL_DEPTH_COMPONENT32F:GL_R32UI,960,540,0,i?GL_DEPTH_COMPONENT:GL_RED_INTEGER,i?GL_FLOAT:GL_UNSIGNED_INT,nullptr);
        glFramebufferTexture2D(GL_FRAMEBUFFER,i?GL_DEPTH_ATTACHMENT:GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D,tex[i],0);
    }
    if(glCheckFramebufferStatus(GL_FRAMEBUFFER)!=GL_FRAMEBUFFER_COMPLETE)throw std::runtime_error("Incomplete framebuffer");
    glViewport(0,0,960,540);glScissor(0,y0,960,h);glEnable(GL_SCISSOR_TEST);glEnable(GL_DEPTH_TEST);glDepthFunc(GL_GEQUAL);glEnable(GL_CULL_FACE);glCullFace(GL_BACK);
    glUniformMatrix4fv(glGetUniformLocation(pr,"rot"),1,0,rot.data());
    std::vector<uint32_t> hits(960*h);std::vector<float> depth(960*h);std::vector<uint8_t> keep(triangles);
    for(int phase=-1;phase<16;phase++){
        read(d,depth.data(),depth.size());
        glBindTexture(GL_TEXTURE_2D,tex[1]);glTexSubImage2D(GL_TEXTURE_2D,0,0,y0,960,h,GL_DEPTH_COMPONENT,GL_FLOAT,depth.data());
        GLuint zero[4]={};glClearBufferuiv(GL_COLOR,0,zero);
        auto v=p;if(phase>=0){v[8]+=((phase%4+.5f)/4.f-.5f)*2.f/960.f;v[9]-=((phase/4+.5f)/4.f-.5f)*2.f/540.f;}
        glUniformMatrix4fv(glGetUniformLocation(pr,"proj"),1,0,v.data());glDrawArrays(GL_TRIANGLES,0,triangles*3);
        glReadPixels(0,y0,960,h,GL_RED_INTEGER,GL_UNSIGNED_INT,hits.data());
        for(auto id:hits)if(id){if(id>triangles)throw std::runtime_error("Invalid primitive ID");keep[id-1]=1;}
    }
    if(glGetError()!=GL_NO_ERROR)throw std::runtime_error("OpenGL error");
    std::ofstream out(argv[3],std::ios::binary);out.write((char*)keep.data(),keep.size());out.close();if(!out)throw std::runtime_error("Cannot save winners");
    return 0;
} catch(const std::exception& e){std::cerr<<e.what()<<"\n";return 1;}
