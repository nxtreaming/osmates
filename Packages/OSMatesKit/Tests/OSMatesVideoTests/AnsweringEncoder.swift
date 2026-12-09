import CoreVideo
import Dispatch
import Foundation
import Synchronization

@testable import OSMatesVideo

// Answers each frame at once, a key frame when asked for one, with its parameter sets. The views' tests encode with it,
// as a hosted runner's VideoToolbox can wait for good on CoreMediaIO; LowLatencyEncoderTests cover the hardware's.
final class AnsweringEncoder: ViewEncoder, Sendable {
    let width: Int
    let height: Int
    private let generation: UInt64
    private let handler: LowLatencyEncoder.Handler
    private let invalidated = Mutex(false)

    init(_ settings: ViewEncoderSettings, handler: @escaping LowLatencyEncoder.Handler) {
        (width, height, generation) = (settings.width, settings.height, settings.generation)
        self.handler = handler
    }

    var isInvalidated: Bool { invalidated.withLock { $0 } }

    func encode(_ canvas: CVPixelBuffer, reservation: UInt64, keyFrame: Bool) throws(LowLatencyEncoder.Failure) {
        let output = LowLatencyEncoder.Output(
            reservation: reservation, generation: generation, isKeyFrame: keyFrame,
            data: Data([0, 0, 0, 1, keyFrame ? 0x65 : 0x41]), parameterSets: keyFrame ? Data([1, 0x64, 0, 0x1F]) : nil)
        handler(LowLatencyEncoder.Encoded(reservation: reservation, result: .success(output)))
    }

    func setBitRate(_ bitRate: Double) {}

    func invalidate() {
        invalidated.withLock { $0 = true }
    }
}

// The sessions a view's stream asked for, each answered as `answers` says in turn and then made at once.
final class EncoderSessions: Sendable {
    enum Answer: Sendable {
        case failure
        // Made once the semaphore is signalled, on the stream's thread for making sessions.
        case after(DispatchSemaphore)
    }

    private let state = Mutex<(asked: [ViewEncoderSettings], answers: [Answer], made: [AnsweringEncoder])>(([], [], []))

    init(_ answers: [Answer] = []) {
        state.withLock { $0.answers = answers }
    }

    var settings: [ViewEncoderSettings] { state.withLock { $0.asked } }
    var made: [AnsweringEncoder] { state.withLock { $0.made } }

    func make(_ settings: ViewEncoderSettings, _ handler: @escaping LowLatencyEncoder.Handler) throws -> any ViewEncoder
    {
        let answer = state.withLock { state in
            state.asked.append(settings)
            return state.answers.isEmpty ? nil : state.answers.removeFirst()
        }
        switch answer {
        case .failure?: throw LowLatencyEncoder.Failure.noEncoder(-12902)
        case .after(let semaphore)?: semaphore.wait()
        case nil: break
        }
        let session = AnsweringEncoder(settings, handler: handler)
        state.withLock { $0.made.append(session) }
        return session
    }
}
