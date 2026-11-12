import Foundation

// Taking from the front moves nothing: a guest takes 4 KiB at a time from up to 1 MiB.
struct ByteQueue {
    private var chunks: [Data] = []
    private var offset = 0
    private(set) var count = 0

    var isEmpty: Bool { count == 0 }

    mutating func append(_ data: Data) {
        guard !data.isEmpty else { return }
        chunks.append(data)
        count += data.count
    }

    mutating func take(upTo length: Int) -> Data {
        var taken = Data(capacity: min(length, count))
        while taken.count < length, let first = chunks.first {
            let part = min(length - taken.count, first.count - offset)
            taken.append(first[(first.startIndex + offset)..<(first.startIndex + offset + part)])
            offset += part
            if offset == first.count {
                chunks.removeFirst()
                offset = 0
            }
        }
        count -= taken.count
        return taken
    }
}
