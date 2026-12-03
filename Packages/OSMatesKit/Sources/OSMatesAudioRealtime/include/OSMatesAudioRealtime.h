#ifndef OSMATES_AUDIO_REALTIME_H
#define OSMATES_AUDIO_REALTIME_H

// What runs on Core Audio's realtime threads for a machine's sound (ADR-0099): a ring and the blocks of the nodes,
// which only copy. The SDK's realtime-safe initializers, which the compiler checks as nonblocking, are C and
// Objective-C only.

#include <CoreAudioTypes/CoreAudioTypes.h>
#include <stdbool.h>
#include <stdint.h>

#pragma clang assume_nonnull begin

// Interleaved Float32 frames between one producer and one consumer, neither of which ever waits.
typedef struct OSMSampleRing OSMSampleRing;

OSMSampleRing *_Nullable OSMSampleRingCreate(uint32_t capacity, uint32_t channels);
void OSMSampleRingDestroy(OSMSampleRing *ring);
// The frames that fit, and returns how many.
uint32_t OSMSampleRingWrite(OSMSampleRing *ring, const float *frames, uint32_t count) CA_REALTIME_API;
// At most `count` frames, and returns how many.
uint32_t OSMSampleRingRead(OSMSampleRing *ring, float *frames, uint32_t count) CA_REALTIME_API;
uint32_t OSMSampleRingCount(const OSMSampleRing *ring) CA_REALTIME_API;
// Times the consumer ran out after it had read in full: one for each gap, not each render.
uint64_t OSMSampleRingUnderruns(const OSMSampleRing *ring);

// Each buffer of a deinterleaved list takes its channel, and zeros past what the ring has.
void OSMSampleRingReadInto(OSMSampleRing *ring, AudioBufferList *list, uint32_t frames) CA_REALTIME_API;
// The first channel of a list, interleaved or not, into a ring of one channel.
void OSMCopyFirstChannel(OSMSampleRing *ring, const AudioBufferList *list, uint32_t frames) CA_REALTIME_API;

#pragma clang assume_nonnull end

#ifdef __OBJC__
#import <AVFAudio/AVFAudio.h>

#pragma clang assume_nonnull begin

// The nodes, made with the realtime-safe initializers where `realtimeSafe` and macOS 27 allow, else with the ones
// before them (ADR-0221); the blocks are the same, and the ring outlives them.
AVAudioSourceNode *OSMMakeSourceNode(AVAudioFormat *format, OSMSampleRing *ring, bool realtimeSafe);
AVAudioSinkNode *OSMMakeSinkNode(OSMSampleRing *ring, bool realtimeSafe);

#pragma clang assume_nonnull end
#endif

#endif
