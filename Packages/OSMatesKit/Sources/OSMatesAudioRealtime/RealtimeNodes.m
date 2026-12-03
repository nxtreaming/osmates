#import "OSMatesAudioRealtime.h"

// Both blocks are CA_REALTIME_API, so the compiler checks what they call either way.
AVAudioSourceNode *OSMMakeSourceNode(AVAudioFormat *format, OSMSampleRing *ring, bool realtimeSafe) {
    if (realtimeSafe) {
        if (@available(macOS 27.0, *)) {
            return [[AVAudioSourceNode alloc]
                         initWithFormat:format
                realtimeSafeRenderBlock:^OSStatus(BOOL *isSilence, const AudioTimeStamp *timestamp,
                                                  AVAudioFrameCount frameCount,
                                                  AudioBufferList *outputData) CA_REALTIME_API {
                    OSMSampleRingReadInto(ring, outputData, frameCount);
                    return noErr;
                }];
        }
    }
    return [[AVAudioSourceNode alloc]
        initWithFormat:format
           renderBlock:^OSStatus(BOOL *isSilence, const AudioTimeStamp *timestamp, AVAudioFrameCount frameCount,
                                 AudioBufferList *outputData) CA_REALTIME_API {
               OSMSampleRingReadInto(ring, outputData, frameCount);
               return noErr;
           }];
}

AVAudioSinkNode *OSMMakeSinkNode(OSMSampleRing *ring, bool realtimeSafe) {
    if (realtimeSafe) {
        if (@available(macOS 27.0, *)) {
            return [[AVAudioSinkNode alloc]
                initWithRealtimeSafeReceiverBlock:^OSStatus(const AudioTimeStamp *timestamp,
                                                            AVAudioFrameCount frameCount,
                                                            const AudioBufferList *inputData) CA_REALTIME_API {
                    OSMCopyFirstChannel(ring, inputData, frameCount);
                    return noErr;
                }];
        }
    }
    return [[AVAudioSinkNode alloc]
        initWithReceiverBlock:^OSStatus(const AudioTimeStamp *timestamp, AVAudioFrameCount frameCount,
                                        const AudioBufferList *inputData) CA_REALTIME_API {
            OSMCopyFirstChannel(ring, inputData, frameCount);
            return noErr;
        }];
}
