import Foundation
import OSMatesApplication
import OSMatesDomain

public actor FakeJobOutputStore: JobOutputStore {
    public private(set) var outputs: [JobID: [GuestOutputStream: Data]] = [:]

    public init() {}

    public func append(_ data: Data, to stream: GuestOutputStream, of job: JobID) async throws {
        outputs[job, default: [:]][stream, default: Data()].append(data)
    }

    public func read(_ stream: GuestOutputStream, of job: JobID, at offset: UInt64, length: Int) async throws -> Data {
        let data = outputs[job]?[stream] ?? Data()
        let start = min(Int(offset), data.count)
        return data.subdata(in: start..<min(start + length, data.count))
    }

    public func remove(_ job: JobID) async {
        outputs[job] = nil
    }
}
