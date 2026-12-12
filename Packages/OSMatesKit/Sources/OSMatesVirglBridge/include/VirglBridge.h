#ifndef OSMATES_VIRGL_BRIDGE_H
#define OSMATES_VIRGL_BRIDGE_H

#include <stdbool.h>
#include <stdint.h>

// virglrenderer's levels: 0 debug, 1 info, 2 warning, 3 error.
typedef void (*osm_virgl_fence_fn)(void *cookie, uint32_t fence);
typedef void (*osm_virgl_context_fence_fn)(void *cookie, uint32_t context, uint32_t ring, uint64_t fence);
typedef void (*osm_virgl_log_fn)(void *cookie, int level, const char *message);
// Starts the render server and returns the worker's end of a connected AF_UNIX stream socket to it, or -1.
typedef int (*osm_virgl_server_fn)(void *cookie);

// On the renderer's thread, which every later call shares; 0 on success, else osm_virgl_failure says why.
// Without `server`, or when the server it starts fails, the renderer runs OpenGL alone. `with_direct3d` has the server
// run Direct3D contexts too, on the backend library its contexts' processes load. `direct3d12`, that library's path or
// NULL, lets those contexts reach its Direct3D 12, which the capability set then offers where the library exports it.
// `shm_images` keeps the textures a guest shares in shared memory, linear, which Venus imports, and offers Venus
// contexts external memory over them.
int osm_virgl_start(void *cookie, osm_virgl_fence_fn fence, osm_virgl_context_fence_fn context_fence,
                    osm_virgl_log_fn log, osm_virgl_server_fn server, bool with_direct3d, const char *direct3d12,
                    bool shm_images);
// Whether Venus runs, in the render server `server` started.
bool osm_virgl_has_venus(void);
// Whether that server runs Direct3D contexts too.
bool osm_virgl_has_direct3d(void);
// Ends the renderer and its display; it may start again after.
void osm_virgl_stop(void);
const char *osm_virgl_failure(void);
// The host's EGL and OpenGL ES, as the first context reports them, for the log.
const char *osm_virgl_host(void);
// The box as fields, as virglrenderer.h declares it without them.
int osm_virgl_transfer(uint32_t resource, uint32_t context, uint32_t level, uint32_t stride, uint32_t layer_stride,
                       uint32_t x, uint32_t y, uint32_t z, uint32_t width, uint32_t height, uint32_t depth,
                       uint64_t offset, bool to_host);

// In the guest's pixels; resource 0 is black, cursor 0 no cursor. `copy`, a scanout's slot plus 1, draws that slot's
// copy in place of a resource.
struct osm_virgl_frame {
    uint32_t resource;
    uint32_t x, y, width, height;
    uint32_t cursor;
    int32_t cursor_x, cursor_y;
    uint32_t cursor_width, cursor_height;
    bool smooth;
    uint32_t copy;
};

// The slots a scanout's copy of a blob takes, one a scanout.
#define OSM_VIRGL_COPY_SLOTS 16
// How a copy's pixels lie: B8G8R8A8, R8G8B8A8, or a word of 10-bit red, green and blue from the lowest bits and
// 2-bit alpha.
#define OSM_VIRGL_COPY_BGRA 0u
#define OSM_VIRGL_COPY_RGBA 1u
#define OSM_VIRGL_COPY_RGB10A2 2u
// `width` by `height` pixels as `layout` has them, rows from the top `width` * 4 bytes apart, kept in the slot until
// the next copy, a drop or a stop.
int osm_virgl_copy(uint32_t slot, const void *pixels, uint32_t width, uint32_t height, uint32_t layout);
// `texture`, an id<MTLTexture> over the guest's own memory, kept as the slot's picture in place of a copy until the
// next copy, show, drop or stop: a frame that names the slot reads the memory as the guest last wrote it.
int osm_virgl_show(uint32_t slot, void *texture, uint32_t width, uint32_t height);
void osm_virgl_drop_copy(uint32_t slot);
void osm_virgl_drop_copies(void);

// The id<MTLDevice> ANGLE draws with, unretained, for the textures and events of a present.
void *osm_virgl_metal_device(void);
// `texture` is an id<MTLTexture>, `event` an id<MTLSharedEvent>; a current renderer context stays current.
int osm_virgl_present(const struct osm_virgl_frame *frame, void *texture, uint32_t width, uint32_t height, void *event,
                      uint64_t value);
// The frame scaled to `width` by `height`, as B8G8R8A8 rows from the top into `pixels`, `width` * 4 bytes apart.
int osm_virgl_read(const struct osm_virgl_frame *frame, uint32_t width, uint32_t height, void *pixels);

#endif
