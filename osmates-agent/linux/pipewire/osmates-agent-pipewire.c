// osmates-agent-pipewire <node>: the PipeWire end of a Wayland screen's capture (ADR-0246). `osmates-agent session
// screencast` runs it as the desktop's user with the ScreenCast portal's PipeWire remote as descriptor 3 and its own
// end of a socket pair as standard input and output. It takes the portal's stream in shared memory, in 'BGRx' or
// 'BGRA', or 'RGBx' or 'RGBA', which KWin may give instead, copies each buffer's changed 32-pixel cells into an image
// of its own in blue-first order and gives the buffer back at once. The session
// helper asks for the changed cells and then for the pixels of the rects it sends, so the capture connection's rules
// stay in one place. Messages are a type byte, a 4-byte big-endian length and big-endian fields.

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <pipewire/pipewire.h>
#include <spa/buffer/meta.h>
#include <spa/param/buffers.h>
#include <spa/param/video/format-utils.h>

#define CELL 32
#define MIN_SIDE 64
#define MAX_SIDE 8192
#define MAX_PIXELS 16777216u
#define MAX_RECTS 1024
#define MAX_RECT_BYTES (4u << 20)
#define DAMAGE_REGIONS 16

enum {
    SIZE = 0x01,
    CHANGED = 0x02,
    DAMAGE = 0x03,
    PIXELS = 0x04,
    DONE = 0x05,
    STALE = 0x06,
    FAILED = 0x07,
    TAKE = 0x41,
    READ = 0x42,
};

// The capture connection's held reasons.
enum {
    UNSUPPORTED_FORMAT = 17,
    DISPLAY_TOO_LARGE = 18,
    CAPTURE_FAILED = 19,
};

struct helper {
    struct pw_main_loop *loop;
    struct pw_context *context;
    struct pw_core *core;
    struct pw_stream *stream;
    struct spa_hook core_listener;
    struct spa_hook stream_listener;
    uint32_t width;
    uint32_t height;
    uint32_t generation;
    uint8_t *image;
    // Red first, swapped into the image's blue first.
    int swap;
    uint32_t columns;
    uint32_t rows;
    // Cells that differ from what the session helper took last, and cells a buffer said changed that no buffer with
    // pixels has been compared in yet.
    uint8_t *dirty;
    uint8_t *stale;
    int told;
    int failed;
    uint8_t *staging;
};

static int write_all(const void *bytes, size_t count) {
    const uint8_t *next = bytes;
    while (count > 0) {
        ssize_t written = write(STDOUT_FILENO, next, count);
        if (written < 0 && errno == EINTR) {
            continue;
        }
        if (written <= 0) {
            return -1;
        }
        next += written;
        count -= (size_t)written;
    }
    return 0;
}

static int read_all(void *bytes, size_t count) {
    uint8_t *next = bytes;
    while (count > 0) {
        ssize_t got = read(STDIN_FILENO, next, count);
        if (got < 0 && errno == EINTR) {
            continue;
        }
        if (got <= 0) {
            return -1;
        }
        next += got;
        count -= (size_t)got;
    }
    return 0;
}

static void put32(uint8_t *at, uint32_t value) {
    at[0] = (uint8_t)(value >> 24);
    at[1] = (uint8_t)(value >> 16);
    at[2] = (uint8_t)(value >> 8);
    at[3] = (uint8_t)value;
}

static uint32_t get32(const uint8_t *at) {
    return (uint32_t)at[0] << 24 | (uint32_t)at[1] << 16 | (uint32_t)at[2] << 8 | (uint32_t)at[3];
}

static int send_header(uint8_t type, uint32_t length) {
    uint8_t header[5] = {type};
    put32(header + 1, length);
    return write_all(header, sizeof(header));
}

static void quit(struct helper *h) {
    pw_main_loop_quit(h->loop);
}

static void fail(struct helper *h, uint8_t reason) {
    if (!h->failed) {
        h->failed = 1;
        uint8_t message[6] = {FAILED};
        put32(message + 1, 1);
        message[5] = reason;
        write_all(message, sizeof(message));
    }
    quit(h);
}

static void mark(uint8_t *cells, struct helper *h, int64_t x, int64_t y, int64_t width, int64_t height) {
    int64_t left = x < 0 ? 0 : x;
    int64_t top = y < 0 ? 0 : y;
    int64_t right = x + width < (int64_t)h->width ? x + width : (int64_t)h->width;
    int64_t bottom = y + height < (int64_t)h->height ? y + height : (int64_t)h->height;
    if (right <= left || bottom <= top) {
        return;
    }
    for (int64_t row = top / CELL; row <= (bottom - 1) / CELL; row++) {
        for (int64_t column = left / CELL; column <= (right - 1) / CELL; column++) {
            cells[row * h->columns + column] = 1;
        }
    }
}

// Every stale cell compared with the buffer's pixels: one that differs is copied and marked dirty.
static int refresh(struct helper *h, const uint8_t *pixels, uint32_t stride) {
    uint8_t swapped[CELL * 4];
    int changed = 0;
    for (uint32_t row = 0; row < h->rows; row++) {
        for (uint32_t column = 0; column < h->columns; column++) {
            size_t cell = (size_t)row * h->columns + column;
            if (!h->stale[cell]) {
                continue;
            }
            h->stale[cell] = 0;
            uint32_t x = column * CELL;
            uint32_t width = (x + CELL < h->width ? x + CELL : h->width) - x;
            uint32_t bottom = (row + 1) * CELL < h->height ? (row + 1) * CELL : h->height;
            for (uint32_t y = row * CELL; y < bottom; y++) {
                const uint8_t *from = pixels + (size_t)y * stride + (size_t)x * 4;
                uint8_t *to = h->image + ((size_t)y * h->width + x) * 4;
                if (h->swap) {
                    for (uint32_t pixel = 0; pixel < width; pixel++) {
                        swapped[pixel * 4] = from[pixel * 4 + 2];
                        swapped[pixel * 4 + 1] = from[pixel * 4 + 1];
                        swapped[pixel * 4 + 2] = from[pixel * 4];
                        swapped[pixel * 4 + 3] = from[pixel * 4 + 3];
                    }
                    from = swapped;
                }
                if (memcmp(from, to, (size_t)width * 4) != 0) {
                    memcpy(to, from, (size_t)width * 4);
                    h->dirty[cell] = 1;
                    changed = 1;
                }
            }
        }
    }
    return changed;
}

// The damage a buffer names marks cells stale; without damage, or with none valid, every cell is.
static void mark_damage(struct helper *h, struct spa_buffer *buffer) {
    struct spa_meta *meta = spa_buffer_find_meta(buffer, SPA_META_VideoDamage);
    int marked = 0;
    if (meta != NULL) {
        struct spa_meta_region *region;
        spa_meta_for_each(region, meta) {
            if (!spa_meta_region_is_valid(region)) {
                break;
            }
            mark(h->stale, h, region->region.position.x, region->region.position.y, region->region.size.width,
                 region->region.size.height);
            marked = 1;
        }
    }
    if (!marked) {
        memset(h->stale, 1, (size_t)h->columns * h->rows);
    }
}

// The newest buffer's pixels, after every queued buffer's damage, as only the newest is read.
static void on_process(void *data) {
    struct helper *h = data;
    struct pw_buffer *newest = NULL;
    struct pw_buffer *next;
    while ((next = pw_stream_dequeue_buffer(h->stream)) != NULL) {
        if (h->image != NULL) {
            mark_damage(h, next->buffer);
        }
        if (newest != NULL) {
            pw_stream_queue_buffer(h->stream, newest);
        }
        newest = next;
    }
    if (newest == NULL) {
        return;
    }
    struct spa_buffer *buffer = newest->buffer;
    struct spa_meta_header *header = spa_buffer_find_meta_data(buffer, SPA_META_Header, sizeof(*header));
    struct spa_data *plane = &buffer->datas[0];
    int usable = h->image != NULL && buffer->n_datas > 0 && plane->data != NULL &&
                 (plane->type == SPA_DATA_MemFd || plane->type == SPA_DATA_MemPtr) && plane->chunk != NULL &&
                 !(plane->chunk->flags & SPA_CHUNK_FLAG_CORRUPTED) &&
                 (header == NULL || !(header->flags & SPA_META_HEADER_FLAG_CORRUPTED));
    if (usable) {
        uint32_t stride = plane->chunk->stride > 0 ? (uint32_t)plane->chunk->stride : h->width * 4;
        uint64_t needed = (uint64_t)stride * (h->height - 1) + (uint64_t)h->width * 4;
        uint64_t end = (uint64_t)plane->chunk->offset + needed;
        // A buffer with only cursor or other metadata carries no image: its damage waits for one that does.
        if (stride >= h->width * 4 && plane->chunk->size >= needed && end <= plane->maxsize) {
            const uint8_t *pixels = (const uint8_t *)plane->data + plane->chunk->offset;
            if (refresh(h, pixels, stride) && !h->told) {
                h->told = 1;
                if (send_header(CHANGED, 0) < 0) {
                    quit(h);
                }
            }
        }
    }
    pw_stream_queue_buffer(h->stream, newest);
}

static void ask_for_buffers(struct helper *h) {
    uint8_t space[1024];
    struct spa_pod_builder builder = SPA_POD_BUILDER_INIT(space, sizeof(space));
    const struct spa_pod *params[3];
    params[0] = spa_pod_builder_add_object(
        &builder, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers, SPA_PARAM_BUFFERS_dataType,
        SPA_POD_CHOICE_FLAGS_Int((1 << SPA_DATA_MemFd) | (1 << SPA_DATA_MemPtr)));
    params[1] = spa_pod_builder_add_object(&builder, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta, SPA_PARAM_META_type,
                                           SPA_POD_Id(SPA_META_Header), SPA_PARAM_META_size,
                                           SPA_POD_Int(sizeof(struct spa_meta_header)));
    params[2] = spa_pod_builder_add_object(
        &builder, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta, SPA_PARAM_META_type, SPA_POD_Id(SPA_META_VideoDamage),
        SPA_PARAM_META_size,
        SPA_POD_CHOICE_RANGE_Int(sizeof(struct spa_meta_region) * DAMAGE_REGIONS, sizeof(struct spa_meta_region),
                                 sizeof(struct spa_meta_region) * DAMAGE_REGIONS));
    pw_stream_update_params(h->stream, params, 3);
}

static void on_param_changed(void *data, uint32_t id, const struct spa_pod *param) {
    struct helper *h = data;
    if (param == NULL || id != SPA_PARAM_Format) {
        return;
    }
    uint32_t media_type;
    uint32_t media_subtype;
    struct spa_video_info_raw info;
    if (spa_format_parse(param, &media_type, &media_subtype) < 0 || media_type != SPA_MEDIA_TYPE_video ||
        media_subtype != SPA_MEDIA_SUBTYPE_raw || spa_format_video_raw_parse(param, &info) < 0 ||
        (info.format != SPA_VIDEO_FORMAT_BGRx && info.format != SPA_VIDEO_FORMAT_BGRA &&
         info.format != SPA_VIDEO_FORMAT_RGBx && info.format != SPA_VIDEO_FORMAT_RGBA)) {
        fail(h, UNSUPPORTED_FORMAT);
        return;
    }
    uint32_t width = info.size.width;
    uint32_t height = info.size.height;
    if (width < MIN_SIDE || height < MIN_SIDE || width > MAX_SIDE || height > MAX_SIDE) {
        fail(h, UNSUPPORTED_FORMAT);
        return;
    }
    if ((uint64_t)width * height > MAX_PIXELS) {
        fail(h, DISPLAY_TOO_LARGE);
        return;
    }
    int swap = info.format == SPA_VIDEO_FORMAT_RGBx || info.format == SPA_VIDEO_FORMAT_RGBA;
    if (swap != h->swap && h->stale != NULL) {
        memset(h->stale, 1, (size_t)h->columns * h->rows);
    }
    h->swap = swap;
    if (width != h->width || height != h->height || h->image == NULL) {
        free(h->image);
        free(h->dirty);
        free(h->stale);
        h->width = width;
        h->height = height;
        h->columns = (width + CELL - 1) / CELL;
        h->rows = (height + CELL - 1) / CELL;
        h->image = calloc((size_t)width * height, 4);
        h->dirty = calloc((size_t)h->columns * h->rows, 1);
        h->stale = malloc((size_t)h->columns * h->rows);
        if (h->image == NULL || h->dirty == NULL || h->stale == NULL) {
            fail(h, CAPTURE_FAILED);
            return;
        }
        memset(h->stale, 1, (size_t)h->columns * h->rows);
        h->generation++;
        h->told = 0;
        uint8_t message[17] = {SIZE};
        put32(message + 1, 12);
        put32(message + 5, h->generation);
        put32(message + 9, width);
        put32(message + 13, height);
        if (write_all(message, sizeof(message)) < 0) {
            quit(h);
            return;
        }
    }
    ask_for_buffers(h);
}

static void on_state_changed(void *data, enum pw_stream_state old, enum pw_stream_state state, const char *error) {
    struct helper *h = data;
    (void)old;
    if (state == PW_STREAM_STATE_ERROR) {
        fprintf(stderr, "The screen's PipeWire stream failed: %s\n", error != NULL ? error : "no reason given");
        fail(h, CAPTURE_FAILED);
    } else if (state == PW_STREAM_STATE_UNCONNECTED) {
        fail(h, CAPTURE_FAILED);
    }
}

static void on_core_error(void *data, uint32_t id, int seq, int res, const char *message) {
    struct helper *h = data;
    (void)seq;
    if (id == PW_ID_CORE) {
        fprintf(stderr, "PipeWire ended the connection: %s (%d)\n", message != NULL ? message : "", res);
        fail(h, CAPTURE_FAILED);
    }
}

static const struct pw_stream_events stream_events = {
    PW_VERSION_STREAM_EVENTS,
    .state_changed = on_state_changed,
    .param_changed = on_param_changed,
    .process = on_process,
};

static const struct pw_core_events core_events = {
    PW_VERSION_CORE_EVENTS,
    .error = on_core_error,
};

// The dirty cells as runs per cell row, in the image's pixels, then nothing is dirty.
static int send_damage(struct helper *h) {
    uint32_t count = 0;
    for (uint32_t row = 0; row < h->rows; row++) {
        for (uint32_t column = 0; column < h->columns; column++) {
            uint8_t *cells = h->dirty + (size_t)row * h->columns;
            if (cells[column] && (column == 0 || !cells[column - 1])) {
                count++;
            }
        }
    }
    size_t length = 8 + (size_t)count * 16;
    uint8_t *message = malloc(5 + length);
    if (message == NULL) {
        return -1;
    }
    message[0] = DAMAGE;
    put32(message + 1, (uint32_t)length);
    put32(message + 5, h->generation);
    put32(message + 9, count);
    uint8_t *next = message + 13;
    for (uint32_t row = 0; row < h->rows; row++) {
        uint8_t *cells = h->dirty + (size_t)row * h->columns;
        uint32_t column = 0;
        while (column < h->columns) {
            if (!cells[column]) {
                column++;
                continue;
            }
            uint32_t first = column;
            while (column < h->columns && cells[column]) {
                column++;
            }
            uint32_t x = first * CELL;
            uint32_t y = row * CELL;
            uint32_t right = column * CELL < h->width ? column * CELL : h->width;
            uint32_t bottom = (row + 1) * CELL < h->height ? (row + 1) * CELL : h->height;
            put32(next, x);
            put32(next + 4, y);
            put32(next + 8, right - x);
            put32(next + 12, bottom - y);
            next += 16;
        }
    }
    memset(h->dirty, 0, (size_t)h->columns * h->rows);
    h->told = 0;
    int sent = write_all(message, 5 + length);
    free(message);
    return sent;
}

// The pixels of each rect in turn, rows packed; a generation other than the image's means its size changed since.
static int send_pixels(struct helper *h, const uint8_t *fields, uint32_t length) {
    if (length < 8) {
        return -1;
    }
    uint32_t generation = get32(fields);
    uint32_t count = get32(fields + 4);
    if (count > MAX_RECTS || length != 8 + count * 16) {
        return -1;
    }
    if (generation != h->generation || h->image == NULL) {
        return send_header(STALE, 0);
    }
    for (uint32_t index = 0; index < count; index++) {
        const uint8_t *rect = fields + 8 + index * 16;
        uint32_t x = get32(rect);
        uint32_t y = get32(rect + 4);
        uint32_t width = get32(rect + 8);
        uint32_t height = get32(rect + 12);
        if (width == 0 || height == 0 || x >= h->width || y >= h->height || width > h->width - x ||
            height > h->height - y || (uint64_t)width * height * 4 > MAX_RECT_BYTES) {
            return -1;
        }
        size_t row = (size_t)width * 4;
        for (uint32_t line = 0; line < height; line++) {
            memcpy(h->staging + line * row, h->image + ((size_t)(y + line) * h->width + x) * 4, row);
        }
        if (send_header(PIXELS, (uint32_t)(row * height)) < 0 || write_all(h->staging, row * height) < 0) {
            return -1;
        }
    }
    return send_header(DONE, 0);
}

static void on_request(void *data, int fd, uint32_t mask) {
    struct helper *h = data;
    (void)fd;
    if (!(mask & SPA_IO_IN)) {
        quit(h);
        return;
    }
    uint8_t header[5];
    if (read_all(header, sizeof(header)) < 0) {
        quit(h);
        return;
    }
    uint32_t length = get32(header + 1);
    if (length > 8 + MAX_RECTS * 16) {
        quit(h);
        return;
    }
    uint8_t fields[8 + MAX_RECTS * 16];
    if (read_all(fields, length) < 0) {
        quit(h);
        return;
    }
    int answered;
    if (header[0] == TAKE && length == 0) {
        answered = h->image != NULL ? send_damage(h) : send_header(STALE, 0);
    } else if (header[0] == READ) {
        answered = send_pixels(h, fields, length);
    } else {
        answered = -1;
    }
    if (answered < 0) {
        quit(h);
    }
}

int main(int argc, char **argv) {
    uint64_t node = 0;
    for (const char *digit = argc == 2 ? argv[1] : ""; *digit >= '0' && *digit <= '9' && node < PW_ID_ANY; digit++) {
        node = node * 10 + (uint64_t)(*digit - '0');
        if (digit[1] != '\0' && (digit[1] < '0' || digit[1] > '9')) {
            node = 0;
            break;
        }
    }
    if (argc != 2 || node == 0 || node >= PW_ID_ANY) {
        fprintf(stderr, "usage: osmates-agent-pipewire <node>\n");
        return 64;
    }
    pw_init(&argc, &argv);
    struct helper h = {0};
    h.staging = malloc(MAX_RECT_BYTES);
    h.loop = pw_main_loop_new(NULL);
    if (h.staging == NULL || h.loop == NULL) {
        return 1;
    }
    struct pw_loop *loop = pw_main_loop_get_loop(h.loop);
    h.context = pw_context_new(loop, NULL, 0);
    h.core = h.context != NULL ? pw_context_connect_fd(h.context, 3, NULL, 0) : NULL;
    if (h.core == NULL) {
        fprintf(stderr, "Cannot connect to the portal's PipeWire remote: %s\n", strerror(errno));
        fail(&h, CAPTURE_FAILED);
        return 1;
    }
    pw_core_add_listener(h.core, &h.core_listener, &core_events, &h);
    h.stream = pw_stream_new(h.core, "OSMates screen",
                             pw_properties_new(PW_KEY_MEDIA_TYPE, "Video", PW_KEY_MEDIA_CATEGORY, "Capture",
                                               PW_KEY_MEDIA_ROLE, "Screen", NULL));
    if (h.stream == NULL) {
        fail(&h, CAPTURE_FAILED);
        return 1;
    }
    pw_stream_add_listener(h.stream, &h.stream_listener, &stream_events, &h);
    uint8_t space[1024];
    struct spa_pod_builder builder = SPA_POD_BUILDER_INIT(space, sizeof(space));
    // No modifier, so the compositor gives shared memory rather than DMA-BUF.
    const struct spa_pod *format = spa_pod_builder_add_object(
        &builder, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat, SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video),
        SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw), SPA_FORMAT_VIDEO_format,
        SPA_POD_CHOICE_ENUM_Id(5, SPA_VIDEO_FORMAT_BGRx, SPA_VIDEO_FORMAT_BGRx, SPA_VIDEO_FORMAT_BGRA,
                               SPA_VIDEO_FORMAT_RGBx, SPA_VIDEO_FORMAT_RGBA),
        SPA_FORMAT_VIDEO_size,
        SPA_POD_CHOICE_RANGE_Rectangle(&SPA_RECTANGLE(1280, 800), &SPA_RECTANGLE(1, 1),
                                       &SPA_RECTANGLE(MAX_SIDE, MAX_SIDE)),
        SPA_FORMAT_VIDEO_framerate,
        SPA_POD_CHOICE_RANGE_Fraction(&SPA_FRACTION(30, 1), &SPA_FRACTION(0, 1), &SPA_FRACTION(360, 1)));
    if (pw_stream_connect(h.stream, PW_DIRECTION_INPUT, (uint32_t)node,
                          PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS, &format, 1) < 0) {
        fail(&h, CAPTURE_FAILED);
        return 1;
    }
    if (pw_loop_add_io(loop, STDIN_FILENO, SPA_IO_IN | SPA_IO_HUP | SPA_IO_ERR, false, on_request, &h) == NULL) {
        fail(&h, CAPTURE_FAILED);
        return 1;
    }
    pw_main_loop_run(h.loop);
    pw_stream_destroy(h.stream);
    pw_core_disconnect(h.core);
    pw_context_destroy(h.context);
    pw_main_loop_destroy(h.loop);
    pw_deinit();
    return h.failed ? 1 : 0;
}
