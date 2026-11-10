import CaptureCore
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import OSLog
@preconcurrency import ScreenCaptureKit

// The capture's rules over ScreenCaptureKit: a display stream of the guest's one display without excluded windows,
// '420v' with the ITU-R 709 matrix and sRGB, no cursor.
// Confined to `queue`, on which the stream delivers its samples too.
final class Engine: NSObject, CaptureHost, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let logger = Logger(subsystem: "com.osmates.agent", category: "capture")

    let queue = DispatchQueue(label: "com.osmates.agent.capture")
    private let settings: Settings
    private let connection = Connection()
    private lazy var capturer = Capturer<SurfaceImage>(
        host: self, maximumPixels: settings.maximumPixels,
        pacer: Pacer(interval: settings.interval, credits: settings.credits, newestFull: settings.newestFull))
    private var stream: SCStream?

    init(settings: Settings) {
        self.settings = settings
    }

    func run() {
        connection.read(
            { [self] message in queue.async { self.capturer.take(message, at: .now) } },
            ended: { [self] reason in
                queue.async {
                    if let reason {
                        Self.logger.error("The capture connection broke: \(reason, privacy: .public)")
                        self.capturer.failed()
                    } else {
                        self.capturer.workerClosed()
                    }
                }
            })
        queue.async { self.capturer.start() }
    }

    // On the main run loop.
    func reconfigured(began: Bool) {
        queue.async {
            if began {
                self.capturer.reconfigurationBegan()
            } else {
                self.capturer.reconfigurationEnded()
            }
        }
    }

    // MARK: - CaptureHost

    func send(_ message: Data) {
        connection.write(message)
    }

    func update(to size: Size, generation: Int) {
        guard let stream else { return capturer.updated(generation: generation, succeeded: false) }
        let configuration = configuration(size)
        Task {
            let succeeded: Bool
            do {
                try await stream.updateConfiguration(configuration)
                succeeded = true
            } catch {
                Self.logger.error("The stream took no new size: \(String(describing: error), privacy: .public)")
                succeeded = false
            }
            queue.async { self.capturer.updated(generation: generation, succeeded: succeeded) }
        }
    }

    func restart(at size: Size, generation: Int) {
        let previous = stream
        stream = nil
        let configuration = configuration(size)
        Task {
            if let previous {
                try? await previous.stopCapture()
            }
            do {
                let filter = try await currentFilter()
                let started = SCStream(filter: filter, configuration: configuration, delegate: self)
                try started.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
                try await started.startCapture()
                queue.async {
                    self.stream = started
                    self.capturer.restarted(generation: generation, succeeded: true)
                }
            } catch {
                Self.logger.error("The stream didn't start: \(String(describing: error), privacy: .public)")
                let declined = Self.isUserDeclined(error)
                queue.async {
                    if declined {
                        self.capturer.stopped(userDeclined: true)
                    } else {
                        self.capturer.restarted(generation: generation, succeeded: false)
                    }
                }
            }
        }
    }

    func wake(after delay: Duration) {
        let (seconds, attoseconds) = delay.components
        let nanoseconds = Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000)
        queue.asyncAfter(deadline: .now() + .nanoseconds(nanoseconds)) { self.capturer.wake(at: .now) }
    }

    func finish(_ end: CaptureEnd) {
        connection.finish(end)
    }

    func displayMode() -> Size? {
        Display.mode()
    }

    func isLocked() -> Bool {
        Display.isLocked()
    }

    // MARK: - ScreenCaptureKit

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        capturer.take(Self.sample(sampleBuffer), at: .now)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Self.logger.error("The stream stopped: \(String(describing: error), privacy: .public)")
        let declined = Self.isUserDeclined(error)
        queue.async { self.capturer.stopped(userDeclined: declined) }
    }

    private func currentFilter() async throws -> SCContentFilter {
        let content = try await SCShareableContent.current
        let display = Display.id
        guard let shown = content.displays.first(where: { $0.displayID == display }) ?? content.displays.first else {
            throw SCStreamError(.noDisplayList)
        }
        return SCContentFilter(display: shown, excludingWindows: [])
    }

    private func configuration(_ size: Size) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = size.width
        configuration.height = size.height
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.minimumFrameInterval = CMTime(
            value: CMTimeValue(settings.interval / .milliseconds(1)), timescale: 1000)
        configuration.queueDepth = 3
        configuration.showsCursor = false
        configuration.capturesAudio = false
        return configuration
    }

    private static func isUserDeclined(_ error: any Error) -> Bool {
        let error = error as NSError
        return error.domain == SCStreamErrorDomain && error.code == SCStreamError.Code.userDeclined.rawValue
    }

    private static func sample(_ buffer: CMSampleBuffer) -> Sample<SurfaceImage> {
        guard
            let attachments =
                (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]])?.first,
            let raw = attachments[.status] as? Int, let status = SCFrameStatus(rawValue: raw)
        else { return Sample(status: .idle) }
        let sampleStatus: SampleStatus =
            switch status {
            case .complete: .complete
            case .idle: .idle
            case .blank: .blank
            case .suspended: .suspended
            case .started: .started
            case .stopped: .stopped
            @unknown default: .idle
            }
        return Sample(
            status: sampleStatus, image: CMSampleBufferGetImageBuffer(buffer).map(SurfaceImage.init),
            dirtyRects: (attachments[.dirtyRects] as? [Any])?.compactMap(rect),
            contentRect: (attachments[.contentRect] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) },
            scaleFactor: attachments[.scaleFactor] as? Double)
    }

    // The header says CGRects in NSValues; one in a dictionary, as CGRect writes them, is read too.
    private static func rect(_ value: Any) -> CGRect? {
        if let dictionary = value as? NSDictionary {
            return CGRect(dictionaryRepresentation: dictionary)
        }
        return (value as? NSValue)?.rectValue
    }
}
