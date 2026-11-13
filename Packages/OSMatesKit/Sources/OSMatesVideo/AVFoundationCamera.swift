import AVFoundation
import CoreMedia
import Foundation
import OSMatesApplication
import OSMatesDomain

// One of the Mac's cameras on an AVCaptureSession for a guest's stream (ADR-0198): the device's format nearest the
// stream's size at its rate, each frame converted on the session's queue, the newest kept. macOS turns the camera's
// light on while the session runs, and asks the person for the process that runs it.
//
// @unchecked: the session is configured before it starts and stopped once, and `lock` guards the newest frame and the
// observers.
public final class AVFoundationCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    public enum Failure: Error, Hashable, Sendable, CustomStringConvertible {
        case noCamera
        case notConnected(String)
        case cannotOpen(String)

        public var description: String {
            switch self {
            case .noCamera: "this Mac has no camera"
            case .notConnected(let name): "the camera “\(name)” is not connected"
            case .cannotOpen(let reason): "the camera did not open: \(reason)"
            }
        }
    }

    public let name: String
    private let session: AVCaptureSession
    private let converter: CameraFrameConverter
    private let queue = DispatchQueue(label: "com.osmates.camera.frames", qos: .userInitiated)
    private let lock = NSLock()
    private var latest: Data?
    private var observers: [any NSObjectProtocol] = []
    private var isStopped = false

    // macOS's answer for this process, read without asking.
    public static func access() -> CameraAccess {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: .granted
        case .denied, .restricted: .denied
        case .notDetermined: .undetermined
        @unknown default: .denied
        }
    }

    public static func requestAccess(_ answer: @escaping @Sendable (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .video, completionHandler: answer)
    }

    // The cameras macOS offers apps now: built in, external, Continuity Camera and Desk View.
    public static func cameras() -> [MacCameraChoice] {
        devices().map { MacCameraChoice(id: $0.uniqueID, name: $0.localizedName) }
    }

    private static func devices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera], mediaType: .video,
            position: .unspecified
        ).devices
    }

    // By unique ID, then by name; nil is the camera macOS prefers.
    static func device(named name: String?) throws(Failure) -> AVCaptureDevice {
        guard let name else {
            guard let preferred = AVCaptureDevice.systemPreferredCamera ?? AVCaptureDevice.default(for: .video) else {
                throw .noCamera
            }
            return preferred
        }
        if let device = AVCaptureDevice(uniqueID: name) { return device }
        guard let device = devices().first(where: { $0.localizedName == name }) else { throw .notConnected(name) }
        return device
    }

    // Waits for the camera; `ended` comes once, on any thread, when the camera goes away or the session fails.
    public static func start(
        device name: String?, stream: CameraStream, ended: @escaping @Sendable (String) -> Void
    ) throws -> AVFoundationCamera {
        let device = try device(named: name)
        let converter = try CameraFrameConverter(stream: stream)
        let camera = AVFoundationCamera(device: device, converter: converter)
        try camera.configure(device, for: stream)
        camera.observe(device, ended: ended)
        camera.session.startRunning()
        guard camera.session.isRunning else {
            camera.stop()
            throw Failure.cannotOpen("its session did not start")
        }
        return camera
    }

    private init(device: AVCaptureDevice, converter: CameraFrameConverter) {
        name = device.localizedName
        session = AVCaptureSession()
        self.converter = converter
        super.init()
    }

    private func configure(_ device: AVCaptureDevice, for stream: CameraStream) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            throw Failure.cannotOpen(error.localizedDescription)
        }
        guard session.canAddInput(input) else { throw Failure.cannotOpen("the session does not take it") }
        session.addInput(input)
        let output = AVCaptureVideoDataOutput()
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        if output.availableVideoPixelFormatTypes.contains(format) {
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format]
        }
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { throw Failure.cannotOpen("the session takes no frame output") }
        session.addOutput(output)
        try Self.choose(format: device, for: stream)
    }

    // The smallest format at least the stream's size that runs at its rate, else the largest at its rate, else the
    // camera's own; a rate outside a format's ranges would raise, so it is set only within them.
    private static func choose(format device: AVCaptureDevice, for stream: CameraStream) throws {
        let rate = Double(stream.framesPerSecond)
        func size(_ format: AVCaptureDevice.Format) -> CMVideoDimensions {
            CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        }
        func area(_ format: AVCaptureDevice.Format) -> Int {
            Int(size(format).width) * Int(size(format).height)
        }
        let rated = device.formats.filter { format in
            format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= rate && rate <= $0.maxFrameRate }
        }
        let large = rated.filter { Int(size($0).width) >= stream.width && Int(size($0).height) >= stream.height }
        guard let chosen = large.min(by: { area($0) < area($1) }) ?? rated.max(by: { area($0) < area($1) }) else {
            return
        }
        do {
            try device.lockForConfiguration()
        } catch {
            throw Failure.cannotOpen(error.localizedDescription)
        }
        device.activeFormat = chosen
        let duration = CMTime(value: 1, timescale: CMTimeScale(stream.framesPerSecond))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        device.unlockForConfiguration()
    }

    private func observe(_ device: AVCaptureDevice, ended: @escaping @Sendable (String) -> Void) {
        let center = NotificationCenter.default
        let gone = center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil)
        {
            _ in ended("the camera was disconnected")
        }
        let failed = center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil)
        { note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            ended(error?.localizedDescription ?? "the camera's session failed")
        }
        lock.withLock { observers = [gone, failed] }
    }

    // The newest frame, converted; nil before the first.
    public var newest: Data? {
        lock.withLock { latest }
    }

    public func stop() {
        let observers = lock.withLock { () -> [any NSObjectProtocol]? in
            guard !isStopped else { return nil }
            isStopped = true
            defer { self.observers = [] }
            return self.observers
        }
        guard let observers else { return }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        session.stopRunning()
        converter.invalidate()
        lock.withLock { latest = nil }
    }

    public func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        guard let image = CMSampleBufferGetImageBuffer(sampleBuffer), let frame = converter.convert(image) else {
            return
        }
        lock.withLock {
            guard !isStopped else { return }
            latest = frame
        }
    }
}

public struct AVFoundationCameraList: MacCameraList {
    public init() {}

    public func cameras() -> [MacCameraChoice] {
        AVFoundationCamera.cameras()
    }
}
