import AVFoundation
import CoreMedia
import Foundation
import OSMatesDomain

// A view's frame as the sample buffer either decoder hands the system (ADR-0174 point 11).
enum ViewSamples {
    // Nil for parameter sets or data the system won't take, which the receiver's caller flushes for. Each is made here
    // whole, so it goes to the receiver as its own.
    static func sample(of frame: ViewFrame, format: ViewStreamFormat, at time: CMTime)
        -> sending CMSampleBuffer?
    {
        guard let description = description(of: format) else { return nil }
        var block: CMBlockBuffer?
        let length = frame.data.count
        guard
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: length,
                flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == kCMBlockBufferNoErr,
            let block
        else { return nil }
        let copied = frame.data.withUnsafeBytes { bytes -> OSStatus in
            guard let base = bytes.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var size = length
        var sample: CMSampleBuffer?
        guard
            CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: description, sampleCount: 1,
                sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
            let sample
        else { return nil }
        if !frame.isKeyFrame,
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
            CFArrayGetCount(attachments) > 0
        {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                first, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    private static func description(of format: ViewStreamFormat) -> CMVideoFormatDescription? {
        let extensions =
            [
                kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["avcC": format.parameterSets]
            ] as CFDictionary
        var description: CMVideoFormatDescription?
        guard
            CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_H264, width: Int32(format.size.width),
                height: Int32(format.size.height), extensions: extensions, formatDescriptionOut: &description)
                == noErr,
            let description
        else { return nil }
        return description
    }
}
