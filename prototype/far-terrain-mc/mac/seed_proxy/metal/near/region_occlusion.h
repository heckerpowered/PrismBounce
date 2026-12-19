// A query is run only on the proposed removals. Depth writes are disabled:
// one rejected face must never hide another during the test. Match the
// terrain winding and ignore alpha so cutouts cannot mask a rejected sample.
#define GL_SILENCE_DEPRECATION
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl3.h>
#include <algorithm>
#include <array>
#include <iostream>
#include <vector>

class OcclusionCheck {
    CGLContextObj context{};
    CGLContextObj previous = CGLGetCurrentContext();
    static GLuint compile(GLenum type, const char *source) {
        GLuint shader = glCreateShader(type);
        glShaderSource(shader, 1, &source, nullptr);
        glCompileShader(shader);
        GLint ok = 0;
        glGetShaderiv(shader, GL_COMPILE_STATUS, &ok);
        if (!ok) throw std::runtime_error("Occlusion shader compilation failed");
        return shader;
    }
public:
    OcclusionCheck() {
        CGLPixelFormatAttribute attrs[] = {kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_GL4_Core, kCGLPFAAccelerated, (CGLPixelFormatAttribute)0};
        CGLPixelFormatObj format{};
        GLint n = 0;
        if (CGLChoosePixelFormat(attrs, &format, &n) || !n) throw std::runtime_error("Missing hardware OpenGL context");
        auto status = CGLCreateContext(format, nullptr, &context);
        CGLReleasePixelFormat(format);
        if (status) throw std::runtime_error("Cannot create occlusion context");
    }
    OcclusionCheck(const OcclusionCheck &) = delete;
    OcclusionCheck &operator=(const OcclusionCheck &) = delete;
    ~OcclusionCheck() {
        CGLSetCurrentContext(previous);
        CGLReleaseContext(context);
    }
    int subpixelBits() const {
        if(CGLSetCurrentContext(context)) throw std::runtime_error("Cannot query raster precision");
        GLint bits=0;
        glGetIntegerv(GL_SUBPIXEL_BITS,&bits);
        if(glGetError()!=GL_NO_ERROR || bits<0) throw std::runtime_error("Unavailable raster precision");
        return bits;
    }
    static constexpr uint32_t batch = 1u << 18;
    struct Geometry {
        const void *vertices;
        const uint32_t *counts, *order;
    };
    template<class Expand>
    bool anySample(uint32_t count, id<MTLBuffer> projection, id<MTLBuffer> depth, Expand &expand) {
        if (CGLSetCurrentContext(context)) throw std::runtime_error("Cannot bind occlusion context");
        auto matrix = static_cast<const float *>(projection.contents);
        auto layout = static_cast<const uint32_t *>(projection.contents) + 40;
        int width = layout[0], height = layout[1];
        GLuint program = glCreateProgram();
        auto vs = compile(GL_VERTEX_SHADER, R"GLSL(#version 410 core
layout(location=0) in vec3 Position;
layout(location=1) in ivec3 ChunkPosition;
uniform ivec3 CameraBlockPos;
uniform vec3 CameraOffset;
uniform mat4 ProjMat, ModelViewMat;
void main() {
    vec3 pos = Position + (ChunkPosition - CameraBlockPos) + CameraOffset;
    gl_Position = ProjMat * ModelViewMat * vec4(pos, 1.0);
}
)GLSL");
        auto fs = compile(GL_FRAGMENT_SHADER, "#version 410 core\nvoid main(){}");
        glAttachShader(program, vs);
        glAttachShader(program, fs);
        glLinkProgram(program);
        GLint ok = 0;
        glGetProgramiv(program, GL_LINK_STATUS, &ok);
        if (!ok) throw std::runtime_error("Occlusion shader link failed");
        glUseProgram(program);
        glUniformMatrix4fv(glGetUniformLocation(program, "ModelViewMat"), 1, GL_FALSE, matrix);
        glUniform3i(glGetUniformLocation(program, "CameraBlockPos"), int(matrix[32]), int(matrix[33]), int(matrix[34]));
        glUniform3fv(glGetUniformLocation(program, "CameraOffset"), 1, matrix+36);
        GLuint vao, vbo, indices, fbo, query;
        glGenVertexArrays(1, &vao);
        glBindVertexArray(vao);
        glGenBuffers(1, &vbo);
        glBindBuffer(GL_ARRAY_BUFFER, vbo);
        glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 24, nullptr);
        glVertexAttribIPointer(1, 3, GL_INT, 24, (void *)12);
        glEnableVertexAttribArray(0);
        glEnableVertexAttribArray(1);
        glGenBuffers(1,&indices);
        glBindBuffer(GL_ELEMENT_ARRAY_BUFFER,indices);
        glGenFramebuffers(1, &fbo);
        glBindFramebuffer(GL_FRAMEBUFFER, fbo);
        glDrawBuffer(GL_NONE);
        glReadBuffer(GL_NONE);
        // Each bound is immutable during this query. Upload it only once,
        // regardless of the number of face batches.
        std::vector<GLuint> textures(layout[2]);
        glGenTextures(GLsizei(textures.size()),textures.data());
        for(uint32_t i=0;i<layout[2];++i) {
            glBindTexture(GL_TEXTURE_2D,textures[i]);
            glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MIN_FILTER,GL_NEAREST);
            glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MAG_FILTER,GL_NEAREST);
            auto plane=static_cast<const float *>(depth.contents)+size_t(i)*width*height;
            glTexImage2D(GL_TEXTURE_2D,0,GL_DEPTH_COMPONENT32F,width,height,0,GL_DEPTH_COMPONENT,GL_FLOAT,plane);
            glFramebufferTexture2D(GL_FRAMEBUFFER,GL_DEPTH_ATTACHMENT,GL_TEXTURE_2D,textures[i],0);
            if(glCheckFramebufferStatus(GL_FRAMEBUFFER)!=GL_FRAMEBUFFER_COMPLETE)
                throw std::runtime_error("Incomplete occlusion framebuffer");
        }
        glViewport(0, 0, width, height);
        glEnable(GL_DEPTH_TEST);
        glDepthFunc(GL_GEQUAL);
        glDepthMask(GL_FALSE);
        glEnable(GL_CULL_FACE);
        glGenQueries(1, &query);
        glBeginQuery(GL_ANY_SAMPLES_PASSED, query);
        uint64_t tested=0;
        for (uint32_t first=0; first<count; first+=batch) {
            uint32_t n=std::min(count-first,batch);
            auto block=expand(first,n);
            glBufferData(GL_ARRAY_BUFFER,size_t(n)*96,block.vertices,GL_STREAM_DRAW);
            for (uint32_t i=0; i<layout[2]; ++i) {
                uint32_t checked=block.counts[i];
                if(!checked) continue;
                if(checked>n) throw std::runtime_error("Invalid phase coverage count");
                tested+=checked;
                glBufferData(GL_ELEMENT_ARRAY_BUFFER,size_t(checked)*24,block.order+size_t(i)*6*n,GL_STREAM_DRAW);
                glFramebufferTexture2D(GL_FRAMEBUFFER,GL_DEPTH_ATTACHMENT,GL_TEXTURE_2D,textures[i],0);
                std::array<float,16> p;
                std::copy(matrix+16,matrix+32,p.begin());
                if (i) {
                    p[8] += (((i-1)%4+.5f)/4-.5f)*2/width;
                    p[9] -= (((i-1)/4+.5f)/4-.5f)*2/height;
                }
                glUniformMatrix4fv(glGetUniformLocation(program,"ProjMat"),1,GL_FALSE,p.data());
                glDrawElements(GL_TRIANGLES,checked*6,GL_UNSIGNED_INT,nullptr);
            }
        }
        glEndQuery(GL_ANY_SAMPLES_PASSED);
        GLuint passed=1;
        glGetQueryObjectuiv(query,GL_QUERY_RESULT,&passed);
        glDeleteQueries(1,&query);
        glDeleteFramebuffers(1,&fbo);
        glDeleteTextures(GLsizei(textures.size()),textures.data());
        glDeleteVertexArrays(1,&vao);
        glDeleteBuffers(1,&indices);
        glDeleteBuffers(1,&vbo);
        glUseProgram(0);
        glDeleteProgram(program);
        glDeleteShader(vs);
        glDeleteShader(fs);
        if (glGetError()!=GL_NO_ERROR) throw std::runtime_error("Occlusion query failed");
        std::cout<<"coverage checks "<<tested<<" full "<<uint64_t(count)*layout[2]<<std::endl;
        return passed!=0;
    }
};
