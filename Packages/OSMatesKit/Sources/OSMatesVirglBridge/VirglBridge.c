#include <epoxy/egl.h>
#include <epoxy/gl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <unistd.h>

#include "VirglBridge.h"
#include "virglrenderer.h"

// virgl_hw.h's box.
struct virgl_box {
    uint32_t x, y, z;
    uint32_t w, h, d;
};

// From EGL_ANGLE_platform_angle(_metal) and EGL_ANGLE_robust_resource_initialization: their header clashes.
#define OSM_PLATFORM_ANGLE 0x3202
#define OSM_PLATFORM_ANGLE_TYPE 0x3203
#define OSM_PLATFORM_ANGLE_TYPE_METAL 0x3489
#define OSM_ROBUST_RESOURCE_INITIALIZATION 0x3453
// EGL_ANGLE_device_metal, EGL_ANGLE_metal_texture_client_buffer and EGL_ANGLE_metal_shared_event_sync.
#define OSM_METAL_DEVICE 0x34A6
#define OSM_METAL_TEXTURE 0x34A7
#define OSM_SYNC_METAL_SHARED_EVENT 0x34D8
#define OSM_SYNC_METAL_SHARED_EVENT_OBJECT 0x34D9
#define OSM_SYNC_METAL_SHARED_EVENT_SIGNAL_VALUE_LO 0x34DA
#define OSM_SYNC_METAL_SHARED_EVENT_SIGNAL_VALUE_HI 0x34DB
// virgl_hw.h's VIRGL_RESOURCE_Y_0_TOP: the texture holds the guest's first row at its last, as OpenGL counts rows.
#define OSM_Y_0_TOP 1
// virgl_hw.h's formats, which virglrenderer.h leaves out.
#define OSM_VIRGL_FORMAT_R16G16B16A16_FLOAT 94
#define OSM_VIRGL_FORMAT_R16G16B16X16_FLOAT 236

static EGLDisplay display = EGL_NO_DISPLAY;
static EGLConfig config;
// A guest's shaders must not read past its buffers, nor its textures show what the Mac's memory held before.
static bool robust_access;
static bool robust_initialization;
static void *bridge_cookie;
static osm_virgl_fence_fn fence_fn;
static osm_virgl_context_fence_fn context_fence_fn;
static osm_virgl_log_fn log_fn;
static osm_virgl_server_fn server_fn;
static bool started;
static bool venus;
static bool direct3d;
static char failure[512];
static char host[2048];
// The renderer's context of no share, whose group holds every resource's texture; a reset makes another.
static EGLContext share_root = EGL_NO_CONTEXT;
static void *metal_device;
static bool reads_bgra;

// The display's own context in the renderer's group, and what it draws with; it is made again for a new group.
static EGLContext view_context = EGL_NO_CONTEXT;
static EGLContext view_root = EGL_NO_CONTEXT;
static GLuint source_framebuffer, target_framebuffer, read_framebuffer, read_renderbuffer;
static GLuint cursor_program, cursor_sampler, cursor_vertices;
static GLint cursor_rect, cursor_flip;
static GLsizei read_width, read_height;
static GLenum read_format;
// Each scanout's copy of a blob, a texture of the display's context with its first row at its first.
static struct {
    GLuint texture;
    GLsizei width, height;
    GLenum internal_format;
    // A texture over the guest's memory, which the slot shows in place of a copy.
    EGLImageKHR image;
} copies[OSM_VIRGL_COPY_SLOTS];
static bool has_bgra_textures;

static void say(int level, const char *format, ...)
{
    char line[512];
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(line, sizeof line, format, arguments);
    va_end(arguments);
    if (log_fn)
        log_fn(bridge_cookie, level, line);
}

static int fail(int code, const char *format, ...)
{
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(failure, sizeof failure, format, arguments);
    va_end(arguments);
    return code;
}

static void on_fence(void *cookie, uint32_t fence)
{
    if (fence_fn)
        fence_fn(cookie, fence);
}

static void on_context_fence(void *cookie, uint32_t context, uint32_t ring, uint64_t fence)
{
    if (context_fence_fn)
        context_fence_fn(cookie, context, ring, fence);
}

static void on_log(enum virgl_log_level_flags level, const char *message, void *user)
{
    if (log_fn && message)
        log_fn(user, (int)level, message);
}

static EGLContext make_context(EGLContext share)
{
    EGLint attributes[9];
    int count = 0;
    attributes[count++] = EGL_CONTEXT_MAJOR_VERSION;
    attributes[count++] = 3;
    attributes[count++] = EGL_CONTEXT_MINOR_VERSION;
    attributes[count++] = 0;
    if (robust_access) {
        attributes[count++] = EGL_CONTEXT_OPENGL_ROBUST_ACCESS_EXT;
        attributes[count++] = EGL_TRUE;
    }
    if (robust_initialization) {
        attributes[count++] = OSM_ROBUST_RESOURCE_INITIALIZATION;
        attributes[count++] = EGL_TRUE;
    }
    attributes[count] = EGL_NONE;
    return eglCreateContext(display, config, share, attributes);
}

// virglrenderer asks for the newest version first; ANGLE on Metal has OpenGL ES 3.0, which every context gets.
static virgl_renderer_gl_context create_context(void *cookie, int scanout, struct virgl_renderer_gl_ctx_param *param)
{
    (void)cookie;
    (void)scanout;
    if (param->major_ver > 3 || (param->major_ver == 3 && param->minor_ver > 0))
        return NULL;
    EGLContext share = param->shared ? eglGetCurrentContext() : EGL_NO_CONTEXT;
    EGLContext context = make_context(share);
    if (context == EGL_NO_CONTEXT) {
        say(VIRGL_LOG_LEVEL_ERROR, "eglCreateContext %d.%d failed: 0x%x", param->major_ver, param->minor_ver,
            eglGetError());
        return NULL;
    }
    if (!param->shared)
        share_root = context;
    return context;
}

static void destroy_context(void *cookie, virgl_renderer_gl_context context)
{
    (void)cookie;
    if (context == share_root)
        share_root = EGL_NO_CONTEXT;
    if (context)
        eglDestroyContext(display, context);
}

static int make_current(void *cookie, int scanout, virgl_renderer_gl_context context)
{
    (void)cookie;
    (void)scanout;
    if (eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, context ? context : EGL_NO_CONTEXT))
        return 0;
    say(VIRGL_LOG_LEVEL_ERROR, "eglMakeCurrent failed: 0x%x", eglGetError());
    return -1;
}

static void *get_display(void *cookie)
{
    (void)cookie;
    return display;
}

// For -1 virglrenderer forks and execs a server of its own; a socket whose peer is gone fails its start instead.
static int on_server(void *cookie, uint32_t version)
{
    (void)version;
    int socket = server_fn ? server_fn(cookie) : -1;
    if (socket >= 0)
        return socket;
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0)
        return -1;
    close(pair[1]);
    return pair[0];
}

static struct virgl_renderer_callbacks callbacks = {
    .version = 4,
    .write_fence = on_fence,
    .write_context_fence = on_context_fence,
    .create_gl_context = create_context,
    .destroy_gl_context = destroy_context,
    .make_current = make_current,
    .get_server_fd = on_server,
    .get_egl_display = get_display,
};

static bool has_extension(const char *extensions, const char *name)
{
    size_t length = strlen(name);
    for (const char *at = extensions; at && (at = strstr(at, name)); at += length) {
        if ((at == extensions || at[-1] == ' ') && (at[length] == ' ' || at[length] == '\0'))
            return true;
    }
    return false;
}

static void end_display(void)
{
    if (display != EGL_NO_DISPLAY) {
        eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        eglTerminate(display);
        display = EGL_NO_DISPLAY;
    }
}

int osm_virgl_start(void *cookie, osm_virgl_fence_fn fence, osm_virgl_context_fence_fn context_fence,
                    osm_virgl_log_fn log, osm_virgl_server_fn server, bool with_direct3d, const char *direct3d12,
                    bool shm_images)
{
    if (started)
        return fail(-1, "the renderer has started already");
    bridge_cookie = cookie;
    fence_fn = fence;
    context_fence_fn = context_fence;
    log_fn = log;
    server_fn = server;
    venus = false;
    direct3d = false;
    failure[0] = 0;
    host[0] = 0;

    const char *client = eglQueryString(EGL_NO_DISPLAY, EGL_EXTENSIONS);
    if (!has_extension(client, "EGL_ANGLE_platform_angle_metal"))
        return fail(-2, "EGL has no EGL_ANGLE_platform_angle_metal");
    EGLint platform[] = { OSM_PLATFORM_ANGLE_TYPE, OSM_PLATFORM_ANGLE_TYPE_METAL, EGL_NONE };
    display = eglGetPlatformDisplayEXT(OSM_PLATFORM_ANGLE, (void *)EGL_DEFAULT_DISPLAY, platform);
    if (display == EGL_NO_DISPLAY)
        return fail(-3, "no EGL display of ANGLE on Metal: 0x%x", eglGetError());
    EGLint major = 0, minor = 0;
    if (!eglInitialize(display, &major, &minor)) {
        display = EGL_NO_DISPLAY;
        return fail(-4, "eglInitialize failed: 0x%x", eglGetError());
    }
    if (!eglBindAPI(EGL_OPENGL_ES_API)) {
        end_display();
        return fail(-5, "eglBindAPI(EGL_OPENGL_ES_API) failed: 0x%x", eglGetError());
    }
    EGLint wanted[] = {
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT, EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8,
        EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_NONE,
    };
    EGLint configs = 0;
    if (!eglChooseConfig(display, wanted, &config, 1, &configs) || configs < 1) {
        end_display();
        return fail(-6, "no OpenGL ES 3 configuration: 0x%x", eglGetError());
    }
    const char *extensions = eglQueryString(display, EGL_EXTENSIONS);
    robust_access = has_extension(extensions, "EGL_EXT_create_context_robustness");
    robust_initialization = has_extension(extensions, "EGL_ANGLE_robust_resource_initialization");
    // The machine's window draws the display on Metal textures and learns from Metal events when it is drawn.
    const char *needed[] = { "EGL_KHR_image_base", "EGL_ANGLE_metal_texture_client_buffer",
                             "EGL_ANGLE_metal_shared_event_sync" };
    for (size_t index = 0; index < sizeof needed / sizeof *needed; index++) {
        if (!has_extension(extensions, needed[index])) {
            end_display();
            return fail(-9, "EGL has no %s", needed[index]);
        }
    }
    metal_device = NULL;
    EGLAttrib device = 0, metal = 0;
    if (has_extension(client, "EGL_EXT_device_query") && eglQueryDisplayAttribEXT(display, EGL_DEVICE_EXT, &device) &&
        device && eglQueryDeviceAttribEXT((EGLDeviceEXT)device, OSM_METAL_DEVICE, &metal))
        metal_device = (void *)metal;
    if (!metal_device) {
        end_display();
        return fail(-10, "EGL does not tell its Metal device");
    }

    EGLContext probe = make_context(EGL_NO_CONTEXT);
    if (probe == EGL_NO_CONTEXT || !eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, probe)) {
        EGLint error = eglGetError();
        if (probe != EGL_NO_CONTEXT)
            eglDestroyContext(display, probe);
        end_display();
        return fail(-7, "no OpenGL ES 3.0 context: 0x%x", error);
    }
    snprintf(host, sizeof host, "EGL %d.%d %s; %s; %s; robust access %s, robust initialization %s", major, minor,
             eglQueryString(display, EGL_VERSION), (const char *)glGetString(GL_RENDERER),
             (const char *)glGetString(GL_VERSION), robust_access ? "on" : "off",
             robust_initialization ? "on" : "off");
    bool images = epoxy_has_gl_extension("GL_OES_EGL_image");
    reads_bgra = epoxy_has_gl_extension("GL_EXT_read_format_bgra");
    eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    eglDestroyContext(display, probe);
    if (!images) {
        end_display();
        return fail(-11, "OpenGL ES has no GL_OES_EGL_image");
    }

    virgl_set_log_callback(on_log, cookie, NULL);
    // The render server takes every Venus and Direct3D context; vrend stays in this process.
    int flags = server ? VIRGL_RENDERER_VENUS | VIRGL_RENDERER_RENDER_SERVER : 0;
    if (server && with_direct3d)
        flags |= VIRGL_RENDERER_D3D;
    // Else a library an earlier renderer of the process named stays named.
    bool d3d12 = server && with_direct3d && direct3d12;
    virgl_renderer_set_d3d12_library(d3d12 ? direct3d12 : NULL);
    if (d3d12)
        flags |= VIRGL_RENDERER_D3D12;
    if (server && shm_images)
        flags |= VIRGL_RENDERER_SHM_IMAGES;
    int result = virgl_renderer_init(cookie, flags, &callbacks);
    if (result != 0 && flags != 0) {
        say(VIRGL_LOG_LEVEL_WARNING, "Venus did not start (%d); the renderer goes on with OpenGL alone", result);
        flags = 0;
        result = virgl_renderer_init(cookie, flags, &callbacks);
    }
    if (result != 0) {
        end_display();
        return fail(-8, "virgl_renderer_init failed: %d", result);
    }
    venus = flags != 0;
    direct3d = (flags & VIRGL_RENDERER_D3D) != 0;
    started = true;
    return 0;
}

bool osm_virgl_has_venus(void)
{
    return started && venus;
}

bool osm_virgl_has_direct3d(void)
{
    return started && direct3d;
}

static void end_view(void)
{
    if (view_context != EGL_NO_CONTEXT)
        eglDestroyContext(display, view_context);
    view_context = EGL_NO_CONTEXT;
    view_root = EGL_NO_CONTEXT;
    read_width = read_height = 0;
    read_format = 0;
    for (uint32_t slot = 0; slot < OSM_VIRGL_COPY_SLOTS; slot++) {
        if (copies[slot].image != EGL_NO_IMAGE_KHR)
            eglDestroyImageKHR(display, copies[slot].image);
    }
    memset(copies, 0, sizeof(copies));
}

void osm_virgl_stop(void)
{
    if (!started)
        return;
    eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    end_view();
    virgl_renderer_cleanup(bridge_cookie);
    share_root = EGL_NO_CONTEXT;
    end_display();
    started = false;
    venus = false;
    fence_fn = NULL;
    context_fence_fn = NULL;
    log_fn = NULL;
    server_fn = NULL;
}

const char *osm_virgl_failure(void)
{
    return failure;
}

const char *osm_virgl_host(void)
{
    return host;
}

int osm_virgl_transfer(uint32_t resource, uint32_t context, uint32_t level, uint32_t stride, uint32_t layer_stride,
                       uint32_t x, uint32_t y, uint32_t z, uint32_t width, uint32_t height, uint32_t depth,
                       uint64_t offset, bool to_host)
{
    struct virgl_box box = { x, y, z, width, height, depth };
    if (to_host)
        return virgl_renderer_transfer_write_iov(resource, context, (int)level, stride, layer_stride, &box, offset,
                                                 NULL, 0);
    return virgl_renderer_transfer_read_iov(resource, context, level, stride, layer_stride, &box, offset, NULL, 0);
}

// MARK: - The display

void *osm_virgl_metal_device(void)
{
    return metal_device;
}

// `flip` reads from the last row, where a Y_0_TOP resource keeps the guest's first.
static const char *cursor_vertex_source = "#version 300 es\n"
                                          "uniform vec4 rect;\n"
                                          "uniform bool flip;\n"
                                          "out vec2 place;\n"
                                          "void main() {\n"
                                          "    vec2 corner = vec2(float(gl_VertexID & 1), float(gl_VertexID >> 1));\n"
                                          "    place = vec2(corner.x, flip ? 1.0 - corner.y : corner.y);\n"
                                          "    gl_Position = vec4(rect.xy + corner * rect.zw, 0.0, 1.0);\n"
                                          "}\n";

static const char *cursor_fragment_source = "#version 300 es\n"
                                            "precision mediump float;\n"
                                            "uniform sampler2D shape;\n"
                                            "in vec2 place;\n"
                                            "out vec4 color;\n"
                                            "void main() {\n"
                                            "    color = texture(shape, place);\n"
                                            "}\n";

static GLuint compile(GLenum type, const char *source)
{
    GLuint shader = glCreateShader(type);
    glShaderSource(shader, 1, &source, NULL);
    glCompileShader(shader);
    GLint compiled = 0;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &compiled);
    if (!compiled) {
        glDeleteShader(shader);
        return 0;
    }
    return shader;
}

static bool make_view_objects(void)
{
    glGenFramebuffers(1, &source_framebuffer);
    glGenFramebuffers(1, &target_framebuffer);
    glGenFramebuffers(1, &read_framebuffer);
    glGenRenderbuffers(1, &read_renderbuffer);
    glGenVertexArrays(1, &cursor_vertices);
    glGenSamplers(1, &cursor_sampler);
    glSamplerParameteri(cursor_sampler, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glSamplerParameteri(cursor_sampler, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glSamplerParameteri(cursor_sampler, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glSamplerParameteri(cursor_sampler, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    GLuint vertex = compile(GL_VERTEX_SHADER, cursor_vertex_source);
    GLuint fragment = compile(GL_FRAGMENT_SHADER, cursor_fragment_source);
    if (!vertex || !fragment) {
        glDeleteShader(vertex);
        glDeleteShader(fragment);
        return false;
    }
    cursor_program = glCreateProgram();
    glAttachShader(cursor_program, vertex);
    glAttachShader(cursor_program, fragment);
    glLinkProgram(cursor_program);
    glDeleteShader(vertex);
    glDeleteShader(fragment);
    GLint linked = 0;
    glGetProgramiv(cursor_program, GL_LINK_STATUS, &linked);
    if (!linked)
        return false;
    has_bgra_textures = has_extension((const char *)glGetString(GL_EXTENSIONS), "GL_EXT_texture_format_BGRA8888");
    cursor_rect = glGetUniformLocation(cursor_program, "rect");
    cursor_flip = glGetUniformLocation(cursor_program, "flip");
    glUseProgram(cursor_program);
    glUniform1i(glGetUniformLocation(cursor_program, "shape"), 0);
    glUseProgram(0);
    return glGetError() == GL_NO_ERROR;
}

// The renderer's context is flushed first, as the display reads its work.
static int use_view(EGLContext *previous)
{
    *previous = eglGetCurrentContext();
    if (*previous != EGL_NO_CONTEXT)
        glFlush();
    if (share_root == EGL_NO_CONTEXT)
        return fail(-20, "the renderer has no context");
    if (view_context != EGL_NO_CONTEXT && view_root != share_root) {
        eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        end_view();
    }
    bool made = false;
    if (view_context == EGL_NO_CONTEXT) {
        view_context = make_context(share_root);
        if (view_context == EGL_NO_CONTEXT)
            return fail(-21, "no context for the display: 0x%x", eglGetError());
        view_root = share_root;
        made = true;
    }
    if (!eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, view_context))
        return fail(-22, "the display's context did not become current: 0x%x", eglGetError());
    if (made && !make_view_objects()) {
        eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, *previous);
        end_view();
        return fail(-23, "the display's cursor shader did not build");
    }
    return 0;
}

static void leave_view(EGLContext previous)
{
    eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, previous);
}

// The resource's texture, or 0; `top` says the resource holds the guest's first row at the texture's last.
static GLuint texture_of(uint32_t resource, uint32_t *width, uint32_t *height, bool *top)
{
    struct virgl_renderer_resource_info info;
    if (virgl_renderer_resource_get_info((int)resource, &info) != 0 || !info.tex_id)
        return 0;
    *width = info.width;
    *height = info.height;
    *top = (info.flags & OSM_Y_0_TOP) != 0;
    return info.tex_id;
}

static void draw_cursor(const struct osm_virgl_frame *frame, GLsizei width, GLsizei height)
{
    uint32_t shape_width, shape_height;
    bool top;
    GLuint shape = texture_of(frame->cursor, &shape_width, &shape_height, &top);
    if (!shape)
        return;
    // The target's first row is the guest's first, so the guest's y grows with the clip space's.
    float across = 2.0f / (float)frame->width, down = 2.0f / (float)frame->height;
    glUseProgram(cursor_program);
    glUniform4f(cursor_rect, (float)frame->cursor_x * across - 1.0f, (float)frame->cursor_y * down - 1.0f,
                (float)frame->cursor_width * across, (float)frame->cursor_height * down);
    glUniform1i(cursor_flip, top);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, shape);
    glBindSampler(0, cursor_sampler);
    glBindVertexArray(cursor_vertices);
    glViewport(0, 0, width, height);
    glEnable(GL_BLEND);
    glBlendFuncSeparate(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ZERO, GL_ONE);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    glDisable(GL_BLEND);
    glBindVertexArray(0);
    glBindSampler(0, 0);
    glBindTexture(GL_TEXTURE_2D, 0);
    glUseProgram(0);
}

// Into `target`, bound for drawing, with the guest's first row at the target's first.
static int draw_frame(const struct osm_virgl_frame *frame, GLuint target, GLsizei width, GLsizei height)
{
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, target);
    if (glCheckFramebufferStatus(GL_DRAW_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE)
        return fail(-30, "the display's target is not complete");
    bool copied = frame->copy && frame->copy <= OSM_VIRGL_COPY_SLOTS && copies[frame->copy - 1].texture;
    if (!frame->resource && !copied) {
        glClearColor(0, 0, 0, 1);
        glClear(GL_COLOR_BUFFER_BIT);
        return 0;
    }
    uint32_t texture_width, texture_height;
    bool top = false;
    GLuint texture;
    if (copied) {
        texture = copies[frame->copy - 1].texture;
        texture_width = (uint32_t)copies[frame->copy - 1].width;
        texture_height = (uint32_t)copies[frame->copy - 1].height;
    } else {
        texture = texture_of(frame->resource, &texture_width, &texture_height, &top);
        if (!texture)
            return fail(-31, "resource %u has no texture", frame->resource);
    }
    if (!frame->width || !frame->height || (uint64_t)frame->x + frame->width > texture_width ||
        (uint64_t)frame->y + frame->height > texture_height)
        return fail(-32, "the scanout lies outside resource %u", frame->resource);
    GLint first = top ? (GLint)(texture_height - frame->y) : (GLint)frame->y;
    GLint last = top ? first - (GLint)frame->height : first + (GLint)frame->height;
    glBindFramebuffer(GL_READ_FRAMEBUFFER, source_framebuffer);
    glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    if (glCheckFramebufferStatus(GL_READ_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
        glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, 0, 0);
        return fail(-33, "resource %u cannot be read as a picture", frame->resource);
    }
    glBlitFramebuffer((GLint)frame->x, first, (GLint)(frame->x + frame->width), last, 0, 0, width, height,
                      GL_COLOR_BUFFER_BIT, frame->smooth ? GL_LINEAR : GL_NEAREST);
    glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, 0, 0);
    if (frame->cursor)
        draw_cursor(frame, width, height);
    GLenum error = glGetError();
    return error == GL_NO_ERROR ? 0 : fail(-34, "drawing the display failed: 0x%x", error);
}

int osm_virgl_present(const struct osm_virgl_frame *frame, void *texture, uint32_t width, uint32_t height, void *event,
                      uint64_t value)
{
    if (!started)
        return fail(-1, "the renderer has not started");
    if (!texture || !event || !width || !height)
        return fail(-2, "no texture or event to present with");
    EGLContext previous;
    int result = use_view(&previous);
    if (result != 0)
        return result;
    EGLint none[] = { EGL_NONE };
    EGLImageKHR image = eglCreateImageKHR(display, EGL_NO_CONTEXT, OSM_METAL_TEXTURE, (EGLClientBuffer)texture, none);
    if (image == EGL_NO_IMAGE_KHR) {
        result = fail(-40, "the drawable's texture is not an image: 0x%x", eglGetError());
        leave_view(previous);
        return result;
    }
    GLuint drawable;
    glGenTextures(1, &drawable);
    glBindTexture(GL_TEXTURE_2D, drawable);
    glEGLImageTargetTexture2DOES(GL_TEXTURE_2D, (GLeglImageOES)image);
    glBindTexture(GL_TEXTURE_2D, 0);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, target_framebuffer);
    glFramebufferTexture2D(GL_DRAW_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, drawable, 0);
    result = draw_frame(frame, target_framebuffer, (GLsizei)width, (GLsizei)height);
    EGLSync sync = EGL_NO_SYNC;
    if (result == 0) {
        EGLAttrib signal[] = {
            OSM_SYNC_METAL_SHARED_EVENT_OBJECT, (EGLAttrib)event,
            OSM_SYNC_METAL_SHARED_EVENT_SIGNAL_VALUE_LO, (EGLAttrib)(value & 0xFFFFFFFF),
            OSM_SYNC_METAL_SHARED_EVENT_SIGNAL_VALUE_HI, (EGLAttrib)(value >> 32),
            EGL_NONE,
        };
        sync = eglCreateSync(display, OSM_SYNC_METAL_SHARED_EVENT, signal);
        if (sync == EGL_NO_SYNC)
            result = fail(-41, "no Metal event for the present: 0x%x", eglGetError());
    }
    glFlush();
    if (sync != EGL_NO_SYNC)
        eglDestroySync(display, sync);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, target_framebuffer);
    glFramebufferTexture2D(GL_DRAW_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, 0, 0);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, 0);
    glDeleteTextures(1, &drawable);
    eglDestroyImageKHR(display, image);
    leave_view(previous);
    return result;
}

int osm_virgl_read(const struct osm_virgl_frame *frame, uint32_t width, uint32_t height, void *pixels)
{
    if (!started)
        return fail(-1, "the renderer has not started");
    if (!pixels || !width || !height)
        return fail(-2, "nowhere to read the display into");
    EGLContext previous;
    int result = use_view(&previous);
    if (result != 0)
        return result;
    // A linear floating-point scanout, as HDR's scRGB, reads back sRGB-encoded, which a blit into an sRGB target
    // does; values past 1 clip.
    struct virgl_renderer_resource_info info;
    bool linear = !frame->copy && frame->resource &&
                  virgl_renderer_resource_get_info((int)frame->resource, &info) == 0 &&
                  (info.virgl_format == OSM_VIRGL_FORMAT_R16G16B16A16_FLOAT ||
                   info.virgl_format == OSM_VIRGL_FORMAT_R16G16B16X16_FLOAT);
    GLenum format = linear ? GL_SRGB8_ALPHA8 : GL_RGBA8;
    if (read_width != (GLsizei)width || read_height != (GLsizei)height || read_format != format) {
        glBindRenderbuffer(GL_RENDERBUFFER, read_renderbuffer);
        glRenderbufferStorage(GL_RENDERBUFFER, format, (GLsizei)width, (GLsizei)height);
        glBindRenderbuffer(GL_RENDERBUFFER, 0);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, read_framebuffer);
        glFramebufferRenderbuffer(GL_DRAW_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, read_renderbuffer);
        read_width = (GLsizei)width;
        read_height = (GLsizei)height;
        read_format = format;
    }
    result = draw_frame(frame, read_framebuffer, (GLsizei)width, (GLsizei)height);
    if (result == 0) {
        glBindFramebuffer(GL_READ_FRAMEBUFFER, read_framebuffer);
        glPixelStorei(GL_PACK_ALIGNMENT, 4);
        glPixelStorei(GL_PACK_ROW_LENGTH, 0);
        bool bgra = reads_bgra && !linear;
        glReadPixels(0, 0, (GLsizei)width, (GLsizei)height, bgra ? GL_BGRA_EXT : GL_RGBA, GL_UNSIGNED_BYTE, pixels);
        GLenum error = glGetError();
        if (error != GL_NO_ERROR)
            result = fail(-50, "reading the display failed: 0x%x", error);
        else if (!bgra) {
            uint8_t *bytes = pixels;
            for (size_t offset = 0; offset < (size_t)width * height * 4; offset += 4) {
                uint8_t red = bytes[offset];
                bytes[offset] = bytes[offset + 2];
                bytes[offset + 2] = red;
            }
        }
    }
    glBindFramebuffer(GL_READ_FRAMEBUFFER, 0);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, 0);
    leave_view(previous);
    return result;
}

// With the view's context current.
static void release_copy(uint32_t slot)
{
    if (copies[slot].texture)
        glDeleteTextures(1, &copies[slot].texture);
    if (copies[slot].image != EGL_NO_IMAGE_KHR)
        eglDestroyImageKHR(display, copies[slot].image);
    memset(&copies[slot], 0, sizeof(copies[slot]));
}

// A host without BGRA textures gets the copy's red and blue swapped on the way, into memory of its own.
int osm_virgl_copy(uint32_t slot, const void *pixels, uint32_t width, uint32_t height, uint32_t layout)
{
    if (!started)
        return fail(-1, "the renderer has not started");
    if (slot >= OSM_VIRGL_COPY_SLOTS || !pixels || !width || !height || layout > OSM_VIRGL_COPY_RGB10A2)
        return fail(-2, "nothing to copy for scanout %u", slot);
    EGLContext previous;
    int result = use_view(&previous);
    if (result != 0)
        return result;
    const void *source = pixels;
    uint8_t *swapped = NULL;
    bool bgra = layout == OSM_VIRGL_COPY_BGRA;
    if (bgra && !has_bgra_textures) {
        size_t count = (size_t)width * height * 4;
        swapped = malloc(count);
        if (!swapped) {
            leave_view(previous);
            return fail(-60, "no memory to copy scanout %u", slot);
        }
        const uint8_t *bytes = pixels;
        for (size_t offset = 0; offset < count; offset += 4) {
            swapped[offset] = bytes[offset + 2];
            swapped[offset + 1] = bytes[offset + 1];
            swapped[offset + 2] = bytes[offset];
            swapped[offset + 3] = bytes[offset + 3];
        }
        source = swapped;
    }
    if (copies[slot].image != EGL_NO_IMAGE_KHR)
        release_copy(slot);
    // GLES 3 uploads R10G10B10A2 as RGBA words of 2_10_10_10_REV, red in the low bits, and keeps all 10 bits.
    bool ten_bit = layout == OSM_VIRGL_COPY_RGB10A2;
    bool as_bgra = bgra && has_bgra_textures;
    GLenum format = as_bgra ? GL_BGRA_EXT : GL_RGBA;
    GLenum internal_format = ten_bit ? GL_RGB10_A2 : as_bgra ? GL_BGRA_EXT : GL_RGBA8;
    GLenum type = ten_bit ? GL_UNSIGNED_INT_2_10_10_10_REV : GL_UNSIGNED_BYTE;
    if (!copies[slot].texture)
        glGenTextures(1, &copies[slot].texture);
    glBindTexture(GL_TEXTURE_2D, copies[slot].texture);
    glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
    glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
    if (copies[slot].width != (GLsizei)width || copies[slot].height != (GLsizei)height ||
        copies[slot].internal_format != internal_format) {
        glTexImage2D(GL_TEXTURE_2D, 0, (GLint)internal_format, (GLsizei)width, (GLsizei)height, 0, format, type, source);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        copies[slot].width = (GLsizei)width;
        copies[slot].height = (GLsizei)height;
        copies[slot].internal_format = internal_format;
    } else {
        glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, (GLsizei)width, (GLsizei)height, format, type, source);
    }
    glBindTexture(GL_TEXTURE_2D, 0);
    free(swapped);
    GLenum error = glGetError();
    if (error != GL_NO_ERROR) {
        release_copy(slot);
        result = fail(-61, "copying scanout %u failed: 0x%x", slot, error);
    }
    leave_view(previous);
    return result;
}

int osm_virgl_show(uint32_t slot, void *texture, uint32_t width, uint32_t height)
{
    if (!started)
        return fail(-1, "the renderer has not started");
    if (slot >= OSM_VIRGL_COPY_SLOTS || !texture || !width || !height)
        return fail(-2, "nothing to show for scanout %u", slot);
    EGLContext previous;
    int result = use_view(&previous);
    if (result != 0)
        return result;
    EGLint none[] = { EGL_NONE };
    EGLImageKHR image = eglCreateImageKHR(display, EGL_NO_CONTEXT, OSM_METAL_TEXTURE, (EGLClientBuffer)texture, none);
    if (image == EGL_NO_IMAGE_KHR) {
        result = fail(-62, "scanout %u's memory is not an image: 0x%x", slot, eglGetError());
        leave_view(previous);
        return result;
    }
    GLuint shown;
    glGenTextures(1, &shown);
    glBindTexture(GL_TEXTURE_2D, shown);
    glEGLImageTargetTexture2DOES(GL_TEXTURE_2D, (GLeglImageOES)image);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glBindTexture(GL_TEXTURE_2D, 0);
    // A present and a read take the slot as their framebuffer's source.
    glBindFramebuffer(GL_READ_FRAMEBUFFER, source_framebuffer);
    glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, shown, 0);
    GLenum status = glCheckFramebufferStatus(GL_READ_FRAMEBUFFER);
    glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, 0, 0);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, 0);
    GLenum error = glGetError();
    if (status != GL_FRAMEBUFFER_COMPLETE || error != GL_NO_ERROR) {
        glDeleteTextures(1, &shown);
        eglDestroyImageKHR(display, image);
        result = fail(-63, "scanout %u's memory cannot be read as a picture: 0x%x, 0x%x", slot, status, error);
        leave_view(previous);
        return result;
    }
    release_copy(slot);
    copies[slot].texture = shown;
    copies[slot].image = image;
    copies[slot].width = (GLsizei)width;
    copies[slot].height = (GLsizei)height;
    leave_view(previous);
    return 0;
}

void osm_virgl_drop_copy(uint32_t slot)
{
    if (!started || slot >= OSM_VIRGL_COPY_SLOTS || !copies[slot].texture)
        return;
    EGLContext previous;
    if (use_view(&previous) != 0)
        return;
    release_copy(slot);
    leave_view(previous);
}

void osm_virgl_drop_copies(void)
{
    for (uint32_t slot = 0; slot < OSM_VIRGL_COPY_SLOTS; slot++)
        osm_virgl_drop_copy(slot);
}
