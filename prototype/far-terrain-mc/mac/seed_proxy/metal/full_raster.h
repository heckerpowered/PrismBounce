// Use Minecraft's OpenGL raster rules for primitive IDs. Metal consumes the
// integer attachments on the same Mac; the host never iterates sample results.
#define GL_SILENCE_DEPRECATION
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl3.h>
#include <algorithm>
#include <array>
#include <cstring>
struct FullRaster {
    CGLContextObj previous=CGLGetCurrentContext();
    CGLContextObj context{};
    GLuint program{}, vao{}, vbo{}, fb{}, textures[2]{}, drawVbo{}, drawIbo{};
    std::array<float, 16> projection{};
    static constexpr size_t samples = 960 * 540;
    static GLuint shader(GLenum type, const char *code) {
        GLuint s = glCreateShader(type);
        glShaderSource(s, 1, &code, nullptr);
        glCompileShader(s);
        GLint ok = 0;
        glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
        if (!ok)
            throw std::runtime_error("Visibility shader compilation failed");
        return s;
    }
    FullRaster(const FullRaster&) = delete;
    FullRaster(id<MTLBuffer> matrices, id<MTLBuffer> inner) {
        try {
            CGLPixelFormatAttribute attrs[] = {kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_GL4_Core, kCGLPFAAccelerated,
                                               (CGLPixelFormatAttribute)0};
            CGLPixelFormatObj format{};
            GLint n = 0;
            if (CGLChoosePixelFormat(attrs, &format, &n) || !n)
                throw std::runtime_error("Missing hardware GL context");
            auto status = CGLCreateContext(format, nullptr, &context);
            CGLReleasePixelFormat(format);
            if (status || CGLSetCurrentContext(context))
                throw std::runtime_error("Cannot activate GL context");
            program = glCreateProgram();
            auto vs =
                shader(GL_VERTEX_SHADER,
                       "#version 410 core\nlayout(location=0) in vec3 pos;uniform mat4 proj;uniform mat4 rot;void main(){gl_Position=proj*rot*vec4(pos,1.);}");
            auto fs = shader(GL_FRAGMENT_SHADER, "#version 410 core\nlayout(location=0) out uint id;void main(){id=uint(gl_PrimitiveID)+1u;}");
            glAttachShader(program, vs);
            glAttachShader(program, fs);
            glLinkProgram(program);
            glDeleteShader(vs);
            glDeleteShader(fs);
            GLint linked = 0;
            glGetProgramiv(program, GL_LINK_STATUS, &linked);
            if (!linked)
                throw std::runtime_error("Visibility program link failed");
            glUseProgram(program);
            glGenVertexArrays(1, &vao);
            glBindVertexArray(vao);
            glGenBuffers(1, &vbo);
            glBindBuffer(GL_ARRAY_BUFFER, vbo);
            glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 0, nullptr);
            glEnableVertexAttribArray(0);
            glGenBuffers(1, &drawVbo);
            glGenBuffers(1, &drawIbo);
            glGenFramebuffers(1, &fb);
            glBindFramebuffer(GL_FRAMEBUFFER, fb);
            glGenTextures(2, textures);
            for (int i = 0; i < 2; ++i) {
                glBindTexture(GL_TEXTURE_2D, textures[i]);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
                glTexImage2D(GL_TEXTURE_2D, 0, i ? GL_DEPTH_COMPONENT32F : GL_R32UI, 960, 540, 0, i ? GL_DEPTH_COMPONENT : GL_RED_INTEGER,
                             i ? GL_FLOAT : GL_UNSIGNED_INT, nullptr);
                glFramebufferTexture2D(GL_FRAMEBUFFER, i ? GL_DEPTH_ATTACHMENT : GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, textures[i], 0);
            }
            if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE)
                throw std::runtime_error("Incomplete visibility framebuffer");
            glViewport(0, 0, 960, 540);
            glScissor(0, 0, 960, 540);
            glEnable(GL_SCISSOR_TEST);
            glEnable(GL_DEPTH_TEST);
            glDepthFunc(GL_GEQUAL);
            glEnable(GL_CULL_FACE);
            glCullFace(GL_BACK);
            if (matrices.length != 128 || inner.length != 17 * samples * 4)
                throw std::runtime_error("Invalid visibility inputs");
            const float *m = (float *)matrices.contents;
            std::copy(m + 16, m + 32, projection.begin());
            glUniformMatrix4fv(glGetUniformLocation(program, "rot"), 1, GL_FALSE, m);
            glFinish();
        } catch (...) {
            if (context) {
                CGLSetCurrentContext(previous);
                CGLReleaseContext(context);
            }
            throw;
        }
    }
    void hits(id<MTLBuffer> positions, uint32_t count, id<MTLBuffer> output, id<MTLBuffer> depthPlanes, unsigned firstRow, unsigned lastRow) {
        if(firstRow>=lastRow || lastRow>540) throw std::runtime_error("Invalid visibility rectangle");
        const GLsizei rows=lastRow-firstRow;
        glScissor(0,firstRow,960,rows);
        glBindBuffer(GL_ARRAY_BUFFER, vbo);
        glBufferData(GL_ARRAY_BUFFER, count * 36ul, positions.contents, GL_STREAM_DRAW);
        for (int i = 0; i < 17; ++i) {
            glBindTexture(GL_TEXTURE_2D, textures[1]);
            auto plane=static_cast<float *>(depthPlanes.contents)+i*samples+firstRow*960;
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, firstRow, 960, rows, GL_DEPTH_COMPONENT, GL_FLOAT, plane);
            GLuint zero[4] = {};
            glClearBufferuiv(GL_COLOR, 0, zero);
            auto p = projection;
            if (i) {
                p[8] += (((i - 1) % 4 + .5f) / 4 - .5f) * 2 / 960;
                p[9] -= (((i - 1) / 4 + .5f) / 4 - .5f) * 2 / 540;
            }
            glUniformMatrix4fv(glGetUniformLocation(program, "proj"), 1, GL_FALSE, p.data());
            glDrawArrays(GL_TRIANGLES, 0, count * 3);
            glReadPixels(0, firstRow, 960, rows, GL_RED_INTEGER, GL_UNSIGNED_INT, static_cast<uint32_t *>(output.contents) + i * 960 * rows);
            glReadPixels(0, firstRow, 960, rows, GL_DEPTH_COMPONENT, GL_FLOAT, plane);
        }
        if (glGetError() != GL_NO_ERROR)
            throw std::runtime_error("Visibility draw failed");
    }
    std::vector<GLuint> resident;
    void upload(id<MTLBuffer> vertices, id<MTLBuffer> ranges) {
        GLuint name;
        glGenBuffers(1, &name);
        resident.push_back(name);
        glBindBuffer(GL_ARRAY_BUFFER, name);
        glBufferData(GL_ARRAY_BUFFER, vertices.length, vertices.contents, GL_STATIC_DRAW);
        GLuint commands;
        glGenBuffers(1, &commands);
        resident.push_back(commands);
        glBindBuffer(GL_ARRAY_BUFFER, commands);
        glBufferData(GL_ARRAY_BUFFER, ranges.length, ranges.contents, GL_STATIC_DRAW);
        glFinish();
        if (glGetError() != GL_NO_ERROR)
            throw std::runtime_error("Full-view vertex upload failed");
    }
    ~FullRaster() {
        if (context) {
            CGLSetCurrentContext(previous);
            CGLReleaseContext(context);
        }
    }
};
