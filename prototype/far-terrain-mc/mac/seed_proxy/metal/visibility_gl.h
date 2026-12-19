// Use Minecraft's OpenGL raster rules for primitive IDs. Metal consumes the
// integer attachments on the same Mac; the host never iterates sample results.
#define GL_SILENCE_DEPRECATION
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl3.h>
#include <array>
#include <algorithm>
#include <cstring>
struct VisibilityRaster {
    CGLContextObj context{};
    GLuint program{}, vao{}, vbo{}, fb{}, textures[2]{}, drawVbo{}, drawIbo{};
    std::array<float, 16> projection{};
    std::vector<float> depth;
    static constexpr size_t samples = 960 * 43;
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
    VisibilityRaster(id<MTLBuffer> matrices, id<MTLBuffer> inner) {
        CGLPixelFormatAttribute attrs[] = {kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_GL4_Core, kCGLPFAAccelerated, (CGLPixelFormatAttribute)0};
        CGLPixelFormatObj format{};
        GLint n = 0;
        if (CGLChoosePixelFormat(attrs, &format, &n) || !n)
            throw std::runtime_error("Missing hardware GL context");
        auto status = CGLCreateContext(format, nullptr, &context);
        CGLReleasePixelFormat(format);
        if (status || CGLSetCurrentContext(context))
            throw std::runtime_error("Cannot activate GL context");
        program = glCreateProgram();
        auto vs = shader(GL_VERTEX_SHADER, "#version 410 core\nlayout(location=0) in vec3 pos;uniform mat4 proj;uniform mat4 rot;void main(){gl_Position=proj*rot*vec4(pos,1.);}");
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
            glTexImage2D(GL_TEXTURE_2D, 0, i ? GL_DEPTH_COMPONENT32F : GL_R32UI, 960, 540, 0, i ? GL_DEPTH_COMPONENT : GL_RED_INTEGER, i ? GL_FLOAT : GL_UNSIGNED_INT, nullptr);
            glFramebufferTexture2D(GL_FRAMEBUFFER, i ? GL_DEPTH_ATTACHMENT : GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, textures[i], 0);
        }
        if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE)
            throw std::runtime_error("Incomplete visibility framebuffer");
        glViewport(0, 0, 960, 540);
        glScissor(0, 540 - 217, 960, 43);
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
        depth.resize(17 * samples);
        const float *source = (float *)inner.contents;
        for (size_t p = 0; p < 17; ++p)
            for (size_t y = 0; y < 43; ++y)
                std::memcpy(depth.data() + p * samples + y * 960, source + p * samples + (42 - y) * 960, 960 * sizeof(float));
        glFinish();
    }
    void hits(id<MTLBuffer> positions, uint32_t count, id<MTLBuffer> output) {
        glBindBuffer(GL_ARRAY_BUFFER, vbo);
        glBufferData(GL_ARRAY_BUFFER, count * 36ul, positions.contents, GL_STREAM_DRAW);
        for (int i = 0; i < 17; ++i) {
            glBindTexture(GL_TEXTURE_2D, textures[1]);
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 540 - 217, 960, 43, GL_DEPTH_COMPONENT, GL_FLOAT, depth.data() + i * samples);
            GLuint zero[4] = {};
            glClearBufferuiv(GL_COLOR, 0, zero);
            auto p = projection;
            if (i) {
                p[8] += (((i - 1) % 4 + .5f) / 4 - .5f) * 2 / 960;
                p[9] -= (((i - 1) / 4 + .5f) / 4 - .5f) * 2 / 540;
            }
            glUniformMatrix4fv(glGetUniformLocation(program, "proj"), 1, GL_FALSE, p.data());
            glDrawArrays(GL_TRIANGLES, 0, count * 3);
            glReadPixels(0, 540 - 217, 960, 43, GL_RED_INTEGER, GL_UNSIGNED_INT, (uint32_t *)output.contents + i * samples);
        }
        if (glGetError() != GL_NO_ERROR)
            throw std::runtime_error("Visibility draw failed");
    }
    void upload(id<MTLBuffer> vertices, id<MTLBuffer> indices) {
        glBindBuffer(GL_ARRAY_BUFFER, drawVbo);
        glBufferData(GL_ARRAY_BUFFER, vertices.length, vertices.contents, GL_STATIC_DRAW);
        glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, drawIbo);
        glBufferData(GL_ELEMENT_ARRAY_BUFFER, indices.length, indices.contents, GL_STATIC_DRAW);
        glFinish();
        if (glGetError() != GL_NO_ERROR)
            throw std::runtime_error("Final draw buffer upload failed");
    }
    ~VisibilityRaster() {
        if (context) {
            CGLSetCurrentContext(nullptr);
            CGLReleaseContext(context);
        }
    }
};
