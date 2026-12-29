#include "workload.h"
#include <string.h>

#ifdef __APPLE__
#define GL_SILENCE_DEPRECATION
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl3.h>

static void open_context(void) {
    CGLPixelFormatAttribute attributes[] = {
        kCGLPFAAccelerated, kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core, 0
    };
    CGLPixelFormatObj format;
    CGLContextObj context;
    GLint count;
    CHECK(CGLChoosePixelFormat(attributes, &format, &count) == kCGLNoError && count);
    CHECK(CGLCreateContext(format, NULL, &context) == kCGLNoError);
    CGLReleasePixelFormat(format);
    CHECK(CGLSetCurrentContext(context) == kCGLNoError);
}
#else
#include <EGL/egl.h>
#include <EGL/eglext.h>
#define GL_GLEXT_PROTOTYPES
#include <GL/glcorearb.h>

static void open_context(void) {
    EGLDisplay display = eglGetPlatformDisplay(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, NULL);
    CHECK(display != EGL_NO_DISPLAY && eglInitialize(display, NULL, NULL));
    CHECK(eglBindAPI(EGL_OPENGL_API));
    EGLint config_attrs[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT, EGL_NONE};
    EGLConfig config;
    EGLint count;
    CHECK(eglChooseConfig(display, config_attrs, &config, 1, &count) && count == 1);
    EGLint attrs[] = {EGL_CONTEXT_MAJOR_VERSION, 3, EGL_CONTEXT_MINOR_VERSION, 2,
                      EGL_CONTEXT_OPENGL_PROFILE_MASK, EGL_CONTEXT_OPENGL_CORE_PROFILE_BIT, EGL_NONE};
    EGLContext context = eglCreateContext(display, config, EGL_NO_CONTEXT, attrs);
    CHECK(context != EGL_NO_CONTEXT && eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, context));
}
#endif

enum { width = 1920, height = 1080, tile = 60 };
static unsigned char *pixels[2];
static GLint red;

static GLuint shader(GLenum type, const char *source) {
    GLuint id = glCreateShader(type);
    glShaderSource(id, 1, &source, NULL);
    glCompileShader(id);
    GLint ok;
    glGetShaderiv(id, GL_COMPILE_STATUS, &ok);
    CHECK(ok);
    return id;
}

const char *setup_graphics(int upload) {
    open_context();
    const char *renderer = (const char *)glGetString(GL_RENDERER);
    CHECK(renderer);
#ifndef __APPLE__
    CHECK(strstr(renderer, "virgl"));
#endif
    GLuint vao, framebuffer, color;
    glGenVertexArrays(1, &vao);
    glBindVertexArray(vao);
    glGenFramebuffers(1, &framebuffer);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glGenRenderbuffers(1, &color);
    glBindRenderbuffer(GL_RENDERBUFFER, color);
    glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8, width, height);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, color);
    CHECK(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE);
    GLuint program = glCreateProgram();
    glAttachShader(program, shader(GL_VERTEX_SHADER,
        "#version 150\n"
        "void main(){ vec2 p = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);"
        " gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0); }"));
    glAttachShader(program, shader(GL_FRAGMENT_SHADER, upload ?
        "#version 150\nuniform sampler2D image; out vec4 color;"
        "void main(){ color = texelFetch(image, ivec2(gl_FragCoord.xy), 0); }" :
        "#version 150\nuniform float red; out vec4 color;"
        "void main(){ color = vec4(red, 0.0, 1.0, 1.0); }"));
    glLinkProgram(program);
    GLint linked;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    CHECK(linked);
    glUseProgram(program);
    if (upload) {
        GLuint texture;
        glGenTextures(1, &texture);
        glBindTexture(GL_TEXTURE_2D, texture);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, width, height, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
        for (int i = 0; i < 2; i++) {
            pixels[i] = malloc(width * height * 4);
            CHECK(pixels[i]);
            for (int j = 0; j < width * height * 4; j++)
                pixels[i][j] = (unsigned char)((j * 73 + j / width + i * 127) & 255);
        }
        glViewport(0, 0, width, height);
    } else {
        red = glGetUniformLocation(program, "red");
        CHECK(red >= 0);
    }
    CHECK(glGetError() == GL_NO_ERROR);
    return renderer;
}

uint64_t render(uint64_t *frames) {
    for (int i = 0; i < frame_count; i++) {
        uint64_t start = elapsed_ns();
        if (pixels[0]) {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, width, height, GL_RGBA, GL_UNSIGNED_BYTE, pixels[i % 2]);
            glDrawArrays(GL_TRIANGLES, 0, 3);
        } else {
            glUniform1f(red, (float)(i % 2));
            for (int y = 0; y < height; y += tile)
                for (int x = 0; x < width; x += tile) {
                    glViewport(x, y, tile, tile);
                    glDrawArrays(GL_TRIANGLES, 0, 3);
                }
        }
        glFinish();
        frames[i] = elapsed_ns() - start;
    }
    uint32_t result = 0;
    for (int i = 0; i < 2; i++) {
        int x = i * (width - 1), y = i * (height - 1);
        uint8_t rgba[4], magenta[] = {255, 0, 255, 255};
        glReadPixels(x, y, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, rgba);
        CHECK(!memcmp(rgba, pixels[1] ? pixels[1] + (y * width + x) * 4 : magenta, 4));
        result += rgba[0];
    }
    CHECK(glGetError() == GL_NO_ERROR);
    return result;
}
