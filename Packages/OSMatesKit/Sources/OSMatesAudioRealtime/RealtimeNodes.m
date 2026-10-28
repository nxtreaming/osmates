#import "OSMatesAudioRealtime.h"

AVAudioSourceNode *OSMMakeSourceNode(AVAudioFormat *format, OSMSampleRing *ring) {
    return [[AVAudioSourceNode alloc]
                 initWithFormat:format
        realtimeSafeRenderBlock:^OSStatus(BOOL *isSilence, const AudioTimeStamp *timestamp,
                                          AVAudioFrameCount frameCount, AudioBufferList *outputData) CA_REALTIME_API {
            OSMSampleRingReadInto(ring, outputData, frameCount);
            return noErr;
        }];
}

AVAudioSinkNode *OSMMakeSinkNode(OSMSampleRing *ring) {
    return [[AVAudioSinkNode alloc]
        initWithRealtimeSafeReceiverBlock:^OSStatus(const AudioTimeStamp *timestamp, AVAudioFrameCount frameCount,
                                                    const AudioBufferList *inputData) CA_REALTIME_API {
            OSMCopyFirstChannel(ring, inputData, frameCount);
            return noErr;
        }];
}
