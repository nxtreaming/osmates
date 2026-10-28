#if DEBUG
    import Foundation

    // The tests' files in place of the Mac's devices, for a machine the `TestSound` default names (ADR-0099):
    // output.raw takes 48 kHz 16-bit stereo, input.raw gives 48 kHz 16-bit mono, looped.
    public struct FileSound: Sendable {
        public let folder: URL

        public init(folder: URL) {
            self.folder = folder
        }

        public func startOutput() throws -> FileSoundOutput {
            try FileSoundOutput(file: folder.appending(path: "output.raw"))
        }

        public func startInput() throws -> FileSoundInput {
            try FileSoundInput(file: folder.appending(path: "input.raw"))
        }
    }

    // Appends what the guest plays, from a queue of its own, so the scheduler's thread never writes the file.
    // @unchecked Sendable: `pending` and `handle` are guarded by `lock`.
    public final class FileSoundOutput: @unchecked Sendable {
        private let lock = NSLock()
        private var pending = Data()
        private var handle: FileHandle?
        private let timer: any DispatchSourceTimer

        init(file: URL) throws {
            if !FileManager.default.fileExists(atPath: file.path) {
                guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
                    throw CoreAudioSoundError.unavailable("\(file.path) cannot be made")
                }
            }
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            self.handle = handle
            timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.osmates.audio.file", qos: .utility))
            timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.flush() }
            timer.resume()
        }

        public func write(_ frames: UnsafeBufferPointer<Int16>) {
            lock.withLock { pending.append(contentsOf: UnsafeRawBufferPointer(frames)) }
        }

        public func stop() {
            timer.cancel()
            flush()
            lock.withLock {
                try? handle?.close()
                handle = nil
            }
        }

        private func flush() {
            lock.withLock {
                guard !pending.isEmpty, let handle else { return }
                try? handle.write(contentsOf: pending)
                pending = Data()
            }
        }
    }

    // Gives as many frames as asked, from input.raw over and over.
    public final class FileSoundInput: @unchecked Sendable {
        // @unchecked Sendable: `position` is guarded by `lock`.
        private let samples: [Int16]
        private let lock = NSLock()
        private var position = 0

        init(file: URL) throws {
            let data = try Data(contentsOf: file)
            samples = data.withUnsafeBytes { raw in
                (0..<raw.count / 2).map {
                    Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))
                }
            }
            guard !samples.isEmpty else { throw CoreAudioSoundError.unavailable("\(file.path) is empty") }
        }

        public func read(_ frames: UnsafeMutableBufferPointer<Int16>) -> Int {
            lock.withLock {
                for index in frames.indices {
                    frames[index] = samples[position]
                    position = (position + 1) % samples.count
                }
                return frames.count
            }
        }
    }
#endif
