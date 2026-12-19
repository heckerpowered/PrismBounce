// Isolated macOS GL replay of the captured terrain pipeline.
#pragma once
#define GL_SILENCE_DEPRECATION
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl3.h>
#include <chrono>
#include <iostream>
#include <memory>
#include "surfaces.h"

namespace terrain {
using std::array;
using std::to_string;
using std::string_view;
using std::min;
using std::max;
struct Context{
    CGLContextObj ctx{};
    Context(){
        CGLPixelFormatAttribute a[]={kCGLPFAOpenGLProfile,(CGLPixelFormatAttribute)kCGLOGLPVersion_GL4_Core,kCGLPFAAccelerated,(CGLPixelFormatAttribute)0};
        CGLPixelFormatObj fmt{};GLint n;
        if(CGLChoosePixelFormat(a,&fmt,&n)||!n)throw runtime_error("missing profile");
        auto e=CGLCreateContext(fmt,nullptr,&ctx); CGLReleasePixelFormat(fmt);
        if(e||CGLSetCurrentContext(ctx))throw runtime_error("no context");
        glProvokingVertex(GL_LAST_VERTEX_CONVENTION);
    }
    ~Context(){CGLSetCurrentContext(nullptr);CGLReleaseContext(ctx);}
};
static string code(fs::path p) {auto c=readFile<char>(p);return string(c.begin(),c.end());}
static void check(string label) {
    GLenum error=glGetError();
    if(error!=GL_NO_ERROR)throw runtime_error("GL "+to_string(error)+" "+label);
}
static void replaceOnce(string &src,string_view from,string_view to) {
    auto at=src.find(from);
    if(at==string::npos || src.find(from,at+1)!=string::npos) throw runtime_error("unexpected shader "+string(from));
    src.replace(at,from.size(),to);
}
static GLuint shader(GLenum kind,const string &src) {
    auto h=glCreateShader(kind);
    auto s=src.c_str();
    glShaderSource(h,1,&s,nullptr); glCompileShader(h);
    GLint ok;
    glGetShaderiv(h,GL_COMPILE_STATUS,&ok);
    if(!ok) {
        char log[4096];glGetShaderInfoLog(h,sizeof(log),nullptr,log);throw runtime_error(log);
    }
    return h;
}
static GLuint program(const fs::path &base,Layer layer,bool feedback,bool idInterval=false) {
    auto vs=code(base/(layer==Translucent?"fluid35633.glsl":"active35633.glsl"));
    auto fs=code(base/(layer==Translucent?"fluid35632.glsl":"active35632.glsl"));
    if(layer==Solid)replaceOnce(fs,"if (color.w < 0.5)","if (false)");
    if(feedback) {
        // The last vertex of (0,1,2) identifies half zero and the
        // last vertex of (2,3,0) identifies half one. gl_VertexID
        // includes BaseVertex, so skipping a water range needs no rebasing.
        replaceOnce(vs,"void main()","flat out uint triangleID; uniform uint firstID;\nvoid main()");
        replaceOnce(vs,"    vec3 pos = ",R"(
    uint source=uint(gl_VertexID);
    triangleID=firstID!=0u ? firstID+source/3u : (source/4u)*2u+2u-((source>>1u)&1u);
    vec3 pos = )");
        replaceOnce(fs,"void main()", "layout(location = 1) out uint Hit; flat in uint triangleID;\nvoid main()");
        replaceOnce(fs,"_frag_output_00 = calculateFinalColor(param_4);","_frag_output_00 = calculateFinalColor(param_4);\n    Hit=triangleID;");
    }
    if(idInterval){
        replaceOnce(fs,"flat in uint triangleID;", "flat in uint triangleID; uniform usampler2D interval;");
        replaceOnce(fs,"Hit=triangleID;",R"(
            Hit=triangleID;
            uvec2 endpoints=texelFetch(interval, ivec2(gl_FragCoord.xy), 0).rg;
            if(Hit<=endpoints.x || Hit>=endpoints.y) discard;)");
    }
    auto h=glCreateProgram();
    auto a=shader(GL_VERTEX_SHADER,vs),b=shader(GL_FRAGMENT_SHADER,fs);
    glAttachShader(h,a);glAttachShader(h,b);glLinkProgram(h); glDeleteShader(a);glDeleteShader(b);
    GLint ok;glGetProgramiv(h,GL_LINK_STATUS,&ok);
    if(!ok){char log[4096];glGetProgramInfoLog(h,sizeof(log),nullptr,log);throw runtime_error(log);}
    glUseProgram(h);
    for(int i=0;i<5;i++) {
        string name="_uniform_00_0"+to_string(i);
        GLuint ix=glGetUniformBlockIndex(h,name.c_str());
        if(ix==GL_INVALID_INDEX) throw runtime_error("missing uniform "+name);
        glUniformBlockBinding(h,ix,i);
    }
    glUniform1i(glGetUniformLocation(h,"_uniform_00_05"),0);
    glUniform1i(glGetUniformLocation(h,"_uniform_00_06"),1);
    if(idInterval)glUniform1i(glGetUniformLocation(h,"interval"),3);
    check("link");
    return h;
}
struct Mesh {
    GLuint vao=0,vbo=0,ibo=0,ubo=0;
    vector<Draw> draws;
    std::unique_ptr<Mesh> outer;
    void attach(const TrianglePages &pages) {
        if (pages.triangles()) outer=std::make_unique<Mesh>(pages.source);
    }
    bool layered=false;
    bool needsStencil() const { return outer || layered; }
    size_t stride=0,triangles=0,vertices=0;
    Mesh(){glGenVertexArrays(1,&vao);glGenBuffers(1,&vbo);glGenBuffers(1,&ibo);glGenBuffers(1,&ubo);}
    Mesh(const Mesh&)=delete;
    ~Mesh(){glDeleteVertexArrays(1,&vao);glDeleteBuffers(1,&vbo);glDeleteBuffers(1,&ibo);glDeleteBuffers(1,&ubo);}
    explicit Mesh(const Scene&scene) :Mesh() {
        // The source uses native winding and source-local vertex attributes.
        // One sequential index buffer serves all section draws.
        vector<uint32_t> indices;
        vector<Section> sections;
        for(auto &r:scene.ranges){
            while(indices.size()<size_t(r.count)*6){
                uint32_t k=uint32_t(indices.size()/6*4);
                indices.insert(indices.end(),{k,k+1,k+2,k+2,k+3,k});
            }
            draws.push_back({std::min(r.layer,Translucent),0,r.count*6,r.first*4,r.first*2+1,uint32_t(sections.size())});
            sections.push_back({{r.xyz[0],r.xyz[1],r.xyz[2]},1});
        }
        upload(scene.vertices,indices,sections);
    }
    explicit Mesh(const Geometry &g) :Mesh(){
        draws=g.draws;
        upload(g.vertices,g.indices,g.transforms);
    }
    void upload(std::span<const Vertex> v,std::span<const uint32_t> indices,std::span<const Section> sections) {
        vertices=v.size();
        glBindVertexArray(vao);glBindBuffer(GL_ARRAY_BUFFER,vbo);glBufferData(GL_ARRAY_BUFFER,v.size()*sizeof(Vertex),v.data(),GL_STATIC_DRAW);
        glBindBuffer(GL_ELEMENT_ARRAY_BUFFER,ibo);glBufferData(GL_ELEMENT_ARRAY_BUFFER,indices.size()*4,indices.data(),GL_STATIC_DRAW);
        glVertexAttribPointer(0,3,GL_FLOAT,GL_FALSE,28,nullptr);
        glVertexAttribPointer(1,4,GL_UNSIGNED_BYTE,GL_TRUE,28,(void*)12);
        glVertexAttribPointer(2,2,GL_FLOAT,GL_FALSE,28,(void*)16);
        glVertexAttribIPointer(3,2,GL_SHORT,28,(void*)24);
        for(int i=0;i<4;i++)glEnableVertexAttribArray(i);
        int alignment;glGetIntegerv(GL_UNIFORM_BUFFER_OFFSET_ALIGNMENT,&alignment);
        stride=max(16,alignment);
        vector<unsigned char> bytes(stride*sections.size());
        for(size_t i=0;i<sections.size();i++)memcpy(bytes.data()+i*stride,&sections[i],16);
        glBindBuffer(GL_UNIFORM_BUFFER,ubo);glBufferData(GL_UNIFORM_BUFFER,bytes.size(),bytes.data(),GL_STATIC_DRAW);
        for(auto d:draws) {
            triangles+=d.indices/3;
            layered|=d.layer==Horizon;
        }
        check("upload");
    }
    // Opaque and cutout have one shared depth plane. The paired group must
    // finish tiling before unrelated triangles can cover its helper lanes.
    // GL flush is not a CPU wait. Include it in every measured draw.
    void draw(const array<GLuint,3>&programs,bool water,bool feedback,bool separate=false,std::span<const uint32_t> excluded={})const {
        glBindVertexArray(vao);
        int layer=-1;
        for(auto d:draws) {
            if(water!=(d.layer==Translucent))continue;
            if(separate && layer>=0)glFlush();
            if(int(d.layer)!=layer){
                layer=d.layer;
                // A skinny triangle can win D32 after snapping its vertices
                // even with all three vertices beyond the near chunk boundary.
                // Only open samples belong to the angular domain.
                if(layer==Horizon) {
                    glStencilFunc(GL_EQUAL,0,1);
                    glStencilOp(GL_KEEP,GL_KEEP,GL_KEEP);
                }
                auto h=programs[layer==Horizon?Solid:layer];
                glUseProgram(h);
                if(feedback) {
                    GLint loc=glGetUniformLocation(h,"firstID");
                    glUniform1ui(loc,layer==Horizon?draws.front().firstId:0u);
                }
            }
            glBindBufferRange(GL_UNIFORM_BUFFER,0,ubo,d.transform*stride,16);
            auto submit=[&](uint32_t first,uint32_t stop){
                if(stop==first)return;
                auto bytes=(d.firstIndex+size_t(first)*3)*4;
                glDrawElementsBaseVertex(GL_TRIANGLES,(stop-first)*3,GL_UNSIGNED_INT,reinterpret_cast<void*>(bytes),d.firstVertex);
            };
            uint32_t first=0,n=d.indices/3;
            // Exclusions are sparse, sorted source IDs. They include the
            // live water, whose original ordering is retained unconditionally.
            if(!excluded.empty()){
                auto skip=std::lower_bound(excluded.begin(),excluded.end(),d.firstId);
                while(skip!=excluded.end() && *skip<d.firstId+n){
                    uint32_t k=*skip++-d.firstId;
                    submit(first,k);
                    first=k+1;
                }
            }
            submit(first,n);
        }
        if(!water && outer)outer->draw(programs,false,feedback,false,excluded);
    }
};
struct View {
    fs::path root;
    int w,h,texW,texH;
    GLuint ubo[5]{},light=0,atlas=0,fbo=0,layeredFbo=0,d32=0,layeredDepth=0,color=0,ids=0;
    array<GLuint,3> stock,feedback;
    Camera camera;
    vector<uint32_t> fg,bg;
    // The stencil bit follows actual opaque coverage including alpha tests.
    // Preserve float depth exactly, including during the fluid replay.
    struct LiveSample { uint32_t depth, covered; };
    vector<LiveSample> live;
    View(fs::path p,bool horizon=false) :root(p) {
        auto globals=readFile<int>(p/"canonical-_uniform_00_01.bin");
        auto terrain=readFile<int>(p/"canonical-_uniform_00_03.bin");
        if(globals.size()!=12||terrain.size()!=20)throw runtime_error("Unexpected 26.3 uniform layout");
        camera.anchor={{globals[0],globals[1],globals[2]},1};
        for(int i=0;i<3;i++)camera.offset[i]=std::bit_cast<float>(globals[i+4]);
        w=int(std::bit_cast<float>(globals[8]));h=int(std::bit_cast<float>(globals[9]));texW=terrain[16];texH=terrain[17];
        if(min({w,h,texW,texH})<1)throw runtime_error("viewport");
        glGenBuffers(5,ubo);
        for(Layer i:{Solid,Cutout,Translucent}) {
            stock[i]=program(p,i,false);feedback[i]=program(p,i,true);
        }
        glGenFramebuffers(1,&fbo);glBindFramebuffer(GL_FRAMEBUFFER,fbo);
        auto attach=[&](GLuint &texture,GLenum attachment,GLenum internal,GLenum format,GLenum type) {
            glGenTextures(1,&texture);glBindTexture(GL_TEXTURE_2D,texture);
            glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MIN_FILTER,GL_NEAREST);
            glTexImage2D(GL_TEXTURE_2D,0,internal,w,h,0,format,type,nullptr);
            glFramebufferTexture2D(GL_FRAMEBUFFER,attachment,GL_TEXTURE_2D,texture,0);
        };
        attach(color,GL_COLOR_ATTACHMENT0,GL_RGBA8,GL_RGBA,GL_UNSIGNED_BYTE);
        attach(ids,GL_COLOR_ATTACHMENT1,GL_R32UI,GL_RED_INTEGER,GL_UNSIGNED_INT);
        attach(d32,GL_DEPTH_ATTACHMENT,GL_DEPTH_COMPONENT32F,GL_DEPTH_COMPONENT,GL_FLOAT);
        if(glCheckFramebufferStatus(GL_FRAMEBUFFER)!=GL_FRAMEBUFFER_COMPLETE)throw runtime_error("framebuffer");
        if(horizon) {
            glGenFramebuffers(1,&layeredFbo);
            glBindFramebuffer(GL_FRAMEBUFFER,layeredFbo);
            glFramebufferTexture2D(GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D,color,0);
            glFramebufferTexture2D(GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT1,GL_TEXTURE_2D,ids,0);
            attach(layeredDepth,GL_DEPTH_STENCIL_ATTACHMENT,GL_DEPTH32F_STENCIL8,GL_DEPTH_STENCIL,GL_FLOAT_32_UNSIGNED_INT_24_8_REV);
            if(glCheckFramebufferStatus(GL_FRAMEBUFFER)!=GL_FRAMEBUFFER_COMPLETE)throw runtime_error("layered framebuffer");
            live.resize(size_t(w)*h);
            glBindFramebuffer(GL_FRAMEBUFFER,fbo);
        }
        auto sampler=[&](GLuint &tex,int unit,int levels){
            glActiveTexture(GL_TEXTURE0+unit);glGenTextures(1,&tex);glBindTexture(GL_TEXTURE_2D,tex);
            glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MAX_LEVEL,levels);
            glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MIN_FILTER,GL_LINEAR_MIPMAP_LINEAR);
            glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MAG_FILTER,GL_LINEAR);
            glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_WRAP_S,GL_CLAMP_TO_EDGE);
            glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_WRAP_T,GL_CLAMP_TO_EDGE);
        };
        sampler(light,0,0);
        glTexImage2D(GL_TEXTURE_2D,0,GL_RGBA8,16,16,0,GL_RGBA,GL_UNSIGNED_BYTE,nullptr);
        sampler(atlas,1,4);
        for(int i=0;i<=4;i++){
            auto m=readFile<unsigned char>(root/("atlas1-"+to_string(i)+"-"+to_string(texW>>i)+"-"+to_string(texH>>i)));
            if(m.size()!=size_t(texW>>i)*(texH>>i)*4)throw runtime_error("atlas");
            glTexImage2D(GL_TEXTURE_2D,i,GL_RGBA8,texW>>i,texH>>i,0,GL_RGBA,GL_UNSIGNED_BYTE,m.data());
        }
        glViewport(0,0,w,h);glEnable(GL_CULL_FACE);glEnable(GL_DEPTH_TEST);glDepthFunc(GL_GEQUAL);
        check("start");
    }
    View(const View &) = delete;
    ~View(){
        glDeleteBuffers(5,ubo);
        for(auto h:stock)glDeleteProgram(h);
        for(auto h:feedback)glDeleteProgram(h);
        GLuint textures[]={light,atlas,d32,color,ids,layeredDepth};
        glDeleteTextures(6,textures);
        glDeleteFramebuffers(1,&layeredFbo);
        glDeleteFramebuffers(1,&fbo);
    }
    void phase(const string &tag) {
        for(int i=1;i<5;i++) {
            auto data=readFile<unsigned char>(root/(tag+"-_uniform_00_0"+to_string(i)+".bin"));
            if(data.size() != std::array<size_t,5>{0,48,64,80,40}[i]) throw runtime_error("Invalid camera uniform");
            if(i==1){
                if(memcmp(data.data(),camera.anchor.xyz,12) || memcmp(data.data()+16,camera.offset,12))
                    throw runtime_error("Camera changed between phases");
            }
            data.resize((data.size()+15)&~size_t(15));
            glBindBuffer(GL_UNIFORM_BUFFER,ubo[i]);glBufferData(GL_UNIFORM_BUFFER,data.size(),data.data(),GL_DYNAMIC_DRAW);
            glBindBufferBase(GL_UNIFORM_BUFFER,i,ubo[i]);
        }
        auto lm=readFile<unsigned char>(root/(tag+"-light0-0-16-16"));
        if(lm.size()!=1024)throw runtime_error("lightmap");
        glActiveTexture(GL_TEXTURE0);glBindTexture(GL_TEXTURE_2D,light);
        glTexSubImage2D(GL_TEXTURE_2D,0,0,0,16,16,GL_RGBA,GL_UNSIGNED_BYTE,lm.data());
        auto spec="-0-"+to_string(w)+"-"+to_string(h);
        fg=readFile<uint32_t>(root/(tag+"-foreground"+spec));bg=readFile<uint32_t>(root/(tag+"-background"+spec));
        if(fg.size()!=size_t(w)*h||bg.size()!=fg.size())throw runtime_error("incomplete foreground");
        for(size_t i=0;i<live.size();i++) live[i]={fg[i],uint32_t(fg[i]!=0)};
    }
    void uploadDepth(std::span<const uint32_t> depth) {
        glBindFramebuffer(GL_FRAMEBUFFER,fbo);
        glBindTexture(GL_TEXTURE_2D,d32);
        glTexSubImage2D(GL_TEXTURE_2D,0,0,0,w,h,GL_DEPTH_COMPONENT,GL_FLOAT,depth.data());
    }
    void begin(bool hit=false,bool strict=false,bool protect=true) {
        glActiveTexture(GL_TEXTURE2);
        glBindTexture(GL_TEXTURE_2D,color);glTexSubImage2D(GL_TEXTURE_2D,0,0,0,w,h,GL_RGBA,GL_UNSIGNED_BYTE,bg.data());
        if(protect && layeredFbo) {
            glBindFramebuffer(GL_FRAMEBUFFER,layeredFbo);
            glBindTexture(GL_TEXTURE_2D,layeredDepth);
            glTexSubImage2D(GL_TEXTURE_2D,0,0,0,w,h,GL_DEPTH_STENCIL,GL_FLOAT_32_UNSIGNED_INT_24_8_REV,live.data());
            glEnable(GL_STENCIL_TEST);
            glStencilFunc(GL_ALWAYS,1,1);
            glStencilOp(GL_KEEP,GL_KEEP,GL_REPLACE);
        } else {
            glDisable(GL_STENCIL_TEST);
            uploadDepth(fg);
        }
        constexpr GLenum list[]={GL_COLOR_ATTACHMENT0,GL_COLOR_ATTACHMENT1};
        glDrawBuffers(hit?2:1,list);
        if(hit){GLuint clear[4]={};glClearBufferuiv(GL_COLOR,1,clear);}
        glDepthFunc(strict?GL_GREATER:GL_GEQUAL);
    }
    Frame read(bool hits){
        Frame frame;
        frame.rgba.resize(fg.size());frame.depth.resize(fg.size());
        glReadBuffer(GL_COLOR_ATTACHMENT0);
        glReadPixels(0,0,w,h,GL_RGBA,GL_UNSIGNED_BYTE,frame.rgba.data());
        glReadPixels(0,0,w,h,GL_DEPTH_COMPONENT,GL_FLOAT,frame.depth.data());
        if(hits){
            frame.ids.resize(fg.size());
            glReadBuffer(GL_COLOR_ATTACHMENT1);
            glReadPixels(0,0,w,h,GL_RED_INTEGER,GL_UNSIGNED_INT,frame.ids.data());
        }
        check("readback");
        return frame;
    }
    Frame opaque(const Mesh &mesh,bool hit=false,bool strict=false,bool separate=false){
        if(mesh.needsStencil() && !layeredFbo) throw runtime_error("Horizon draw requires a coverage stencil");
        begin(hit,strict,mesh.needsStencil());
        mesh.draw(hit?feedback:stock,false,hit,separate);
        return read(hit);
    }
    // When all nearby contributors are removed, the stencil may admit
    // a previously hidden horizon fragment. The maximum over any retained
    // subset must be an actual D32 value in that subset. A larger maximum
    // in the full horizon alone therefore proves nothing. Test every
    // fragment against the desired depth and relax only exact coincidences.
    vector<uint32_t> witnessFloor(const Mesh &mesh,const Frame &last,uint32_t nearCount) {
        if(!mesh.outer) return fg;
        begin(true,false,false);
        uploadDepth(last.depth);
        glDepthFunc(GL_EQUAL);
        glDepthMask(GL_FALSE);
        mesh.outer->draw(feedback,false,true);
        glDepthMask(GL_TRUE);
        glDepthFunc(GL_GEQUAL);
        vector<uint32_t> hits(fg.size());
        glReadBuffer(GL_COLOR_ATTACHMENT1);
        glReadPixels(0,0,w,h,GL_RED_INTEGER,GL_UNSIGNED_INT,hits.data());
        check("horizon substitutions");
        for(size_t i=0;i<hits.size();i++) {
            hits[i]=hits[i] && last.ids[i] && last.ids[i]<=nearCount?last.depth[i]:fg[i];
        }
        return hits;
    }
    void verifySource(const Mesh &source,const Frame &solid,const Frame &composite) {
        Frame plain=opaque(source);
        translucent(source);
        if(!Errors(plain,solid).exact() || !Errors(read(false),composite).exact())
            throw runtime_error("Hit instrumentation changed the source frame");
    }
    void translucent(const Mesh &mesh,std::span<const uint32_t> excluded={},bool hit=false){
        if(!live.empty()) glDisable(GL_STENCIL_TEST);
        // The second attachment records the last water triangle at the
        // winning depth. Only the color plane participates in blending.
        constexpr GLenum list[]={GL_COLOR_ATTACHMENT0,GL_COLOR_ATTACHMENT1};
        glDrawBuffers(hit?2:1,list);
        if(hit){GLuint clear[4]={};glClearBufferuiv(GL_COLOR,1,clear);}
        glDepthFunc(GL_GEQUAL);
        glEnablei(GL_BLEND,0);
        glBlendFuncSeparate(GL_SRC_ALPHA,GL_ONE_MINUS_SRC_ALPHA,GL_ONE,GL_ONE_MINUS_SRC_ALPHA);
        mesh.draw(hit?feedback:stock,true,hit,false,excluded);
        glDisable(GL_BLEND);
    }
    // Replay stock blending and D32 over a known opaque pass. This lets
    // the selector try different translucent subsets without rebuilding
    // the opaque geometry or resampling its materials.
    Frame blendOver(const Mesh &mesh,const Frame &opaque,std::span<const uint32_t> excluded={}) {
        begin(false,false,false);
        uploadDepth(opaque.depth);
        glBindTexture(GL_TEXTURE_2D,color);
        glTexSubImage2D(GL_TEXTURE_2D,0,0,0,w,h,GL_RGBA,GL_UNSIGNED_BYTE,opaque.rgba.data());
        translucent(mesh,excluded);
        return read(false);
    }
    // The real translucent pass writes depth. Identify the last fragment
    // at the maximum, or the first for the independent strict-depth audit.
    Frame fluidHits(const Mesh &source,const Frame &opaque,bool strict) {
        begin(true,strict,false);
        uploadDepth(opaque.depth);
        source.draw(feedback,true,true);
        return read(true);
    }
    vector<uint32_t> fluids(const Scene &scene,const Frame &composite) const {
        vector<uint32_t> selected;
        // Keep the complete live stream, then add every winning far fragment.
        for(auto &r:scene.ranges)if(r.layer==ForegroundFluid){
            for(uint32_t id=2*r.first+1;id<=2*(r.first+r.count);id++) selected.push_back(id);
        }
        if(scene.opaqueCount+scene.liveCount==scene.triangles())return selected;
        if(composite.ids.size()!=fg.size()) throw runtime_error("Missing water hit feedback");
        for(auto id:composite.ids){
            if(!id)continue;
            if(id<=scene.opaqueCount||id>scene.triangles()) throw runtime_error("Invalid fluid winner");
            selected.push_back(id);
        }
        uniqueIds(selected);
        return selected;
    }
    // With GEQUAL and depth writes disabled the last remaining layer is
    // observable even behind another water triangle. A layer covering
    // only correct samples cannot fix any current difference.
    bool recoverFluids(const Mesh &source,const Scene &scene,const Frame &opaque,vector<uint32_t> &selected,const Frame &target,const Frame *actual) {
        const size_t initial=selected.size();
        glActiveTexture(GL_TEXTURE2);
        if(!live.empty()) glDisable(GL_STENCIL_TEST);
        uploadDepth(opaque.depth);
        GLenum list[]={GL_COLOR_ATTACHMENT0,GL_COLOR_ATTACHMENT1};
        glDrawBuffers(2,list);
        glDepthFunc(GL_GEQUAL);
        glDepthMask(GL_FALSE);
        vector<uint32_t> pixels(fg.size());
        for(;;){
            const GLuint zeros[4]={};
            glClearBufferuiv(GL_COLOR,1,zeros);
            source.draw(feedback,true,true,false,selected);
            glReadBuffer(GL_COLOR_ATTACHMENT1);
            glReadPixels(0,0,w,h,GL_RED_INTEGER,GL_UNSIGNED_INT,pixels.data());
            check("transparent feedback");
            size_t before=selected.size();
            for(size_t i=0;i<pixels.size();++i){
                uint32_t id=pixels[i];
                if(!id)continue;
                if(actual && target.rgba[i]==actual->rgba[i] && target.depth[i]==actual->depth[i])continue;
                if(id<=scene.opaqueCount||id>scene.triangles())throw runtime_error("Invalid transparent ID");
                selected.push_back(id);
            }
            if(selected.size()==before) break;
            uniqueIds(selected);
            if(selected.size()==before) throw runtime_error("Transparent feedback did not advance");
        }
        glDepthMask(GL_TRUE);
        return selected.size()!=initial;
    }
};
} // namespace terrain
