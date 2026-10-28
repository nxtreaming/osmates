#include "OSMatesAudioRealtime.h"

#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>

struct OSMSampleRing {
    float *samples;
    uint32_t capacity;
    uint32_t channels;
    // Frames ever written and read: the producer alone stores the first, the consumer alone the second.
    _Atomic uint64_t written;
    _Atomic uint64_t read;
    _Atomic uint64_t underruns;
    // The consumer's: it ran out and has not read in full since.
    bool starved;
};

OSMSampleRing *OSMSampleRingCreate(uint32_t capacity, uint32_t channels) {
    if (capacity == 0 || channels == 0) return NULL;
    OSMSampleRing *ring = calloc(1, sizeof(OSMSampleRing));
    if (ring == NULL) return NULL;
    ring->samples = calloc((size_t)capacity * channels, sizeof(float));
    if (ring->samples == NULL) {
        free(ring);
        return NULL;
    }
    ring->capacity = capacity;
    ring->channels = channels;
    ring->starved = true;
    return ring;
}

void OSMSampleRingDestroy(OSMSampleRing *ring) {
    free(ring->samples);
    free(ring);
}

uint32_t OSMSampleRingCount(const OSMSampleRing *ring) CA_REALTIME_API {
    uint64_t written = atomic_load_explicit(&ring->written, memory_order_acquire);
    uint64_t read = atomic_load_explicit(&ring->read, memory_order_acquire);
    return (uint32_t)(written - read);
}

uint64_t OSMSampleRingUnderruns(const OSMSampleRing *ring) {
    return atomic_load_explicit(&ring->underruns, memory_order_relaxed);
}

uint32_t OSMSampleRingWrite(OSMSampleRing *ring, const float *frames, uint32_t count) CA_REALTIME_API {
    uint64_t written = atomic_load_explicit(&ring->written, memory_order_relaxed);
    uint64_t read = atomic_load_explicit(&ring->read, memory_order_acquire);
    uint32_t room = ring->capacity - (uint32_t)(written - read);
    uint32_t taken = count < room ? count : room;
    for (uint32_t frame = 0; frame < taken; frame++) {
        uint64_t slot = (written + frame) % ring->capacity * ring->channels;
        for (uint32_t channel = 0; channel < ring->channels; channel++) {
            ring->samples[slot + channel] = frames[(uint64_t)frame * ring->channels + channel];
        }
    }
    atomic_store_explicit(&ring->written, written + taken, memory_order_release);
    return taken;
}

// The frames the consumer may take now, counting a gap once.
static uint32_t OSMSampleRingTake(OSMSampleRing *ring, uint32_t count, uint64_t *start) CA_REALTIME_API {
    uint64_t read = atomic_load_explicit(&ring->read, memory_order_relaxed);
    uint64_t written = atomic_load_explicit(&ring->written, memory_order_acquire);
    uint32_t ready = (uint32_t)(written - read);
    uint32_t taken = count < ready ? count : ready;
    if (taken < count) {
        if (!ring->starved) atomic_fetch_add_explicit(&ring->underruns, 1, memory_order_relaxed);
        ring->starved = true;
    } else {
        ring->starved = false;
    }
    *start = read;
    return taken;
}

uint32_t OSMSampleRingRead(OSMSampleRing *ring, float *frames, uint32_t count) CA_REALTIME_API {
    uint64_t start = 0;
    uint32_t taken = OSMSampleRingTake(ring, count, &start);
    for (uint32_t frame = 0; frame < taken; frame++) {
        uint64_t slot = (start + frame) % ring->capacity * ring->channels;
        for (uint32_t channel = 0; channel < ring->channels; channel++) {
            frames[(uint64_t)frame * ring->channels + channel] = ring->samples[slot + channel];
        }
    }
    atomic_store_explicit(&ring->read, start + taken, memory_order_release);
    return taken;
}

void OSMSampleRingReadInto(OSMSampleRing *ring, AudioBufferList *list, uint32_t frames) CA_REALTIME_API {
    uint64_t start = 0;
    uint32_t taken = OSMSampleRingTake(ring, frames, &start);
    for (uint32_t buffer = 0; buffer < list->mNumberBuffers; buffer++) {
        float *data = list->mBuffers[buffer].mData;
        uint32_t room = list->mBuffers[buffer].mDataByteSize / sizeof(float);
        uint32_t channel = buffer < ring->channels ? buffer : ring->channels - 1;
        for (uint32_t frame = 0; frame < frames && frame < room; frame++) {
            data[frame] =
                frame < taken ? ring->samples[(start + frame) % ring->capacity * ring->channels + channel] : 0;
        }
    }
    atomic_store_explicit(&ring->read, start + taken, memory_order_release);
}

void OSMCopyFirstChannel(OSMSampleRing *ring, const AudioBufferList *list, uint32_t frames) CA_REALTIME_API {
    if (list->mNumberBuffers == 0 || ring->channels != 1) return;
    const float *data = list->mBuffers[0].mData;
    uint32_t stride = list->mBuffers[0].mNumberChannels > 0 ? list->mBuffers[0].mNumberChannels : 1;
    uint32_t available = list->mBuffers[0].mDataByteSize / sizeof(float) / stride;
    uint32_t count = frames < available ? frames : available;
    uint64_t written = atomic_load_explicit(&ring->written, memory_order_relaxed);
    uint64_t read = atomic_load_explicit(&ring->read, memory_order_acquire);
    uint32_t room = ring->capacity - (uint32_t)(written - read);
    uint32_t taken = count < room ? count : room;
    for (uint32_t frame = 0; frame < taken; frame++) {
        ring->samples[(written + frame) % ring->capacity] = data[(uint64_t)frame * stride];
    }
    atomic_store_explicit(&ring->written, written + taken, memory_order_release);
}
