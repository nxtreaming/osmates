import Foundation
import VideoToolbox

let usage = """
    usage: video-decode support
           video-decode streams <folder> [--frames N]
           video-decode y4m <width> <height> <frames>
           video-decode measure [--runs N] [--software] [--copy] [--paced] <file.mp4>...
    """

func sysctlString(_ name: String) -> String {
    var size = 0
    sysctlbyname(name, nil, &size, nil, 0)
    var value = [CChar](repeating: 0, count: max(size, 1))
    sysctlbyname(name, &value, &size, nil, 0)
    return String(cString: value)
}

func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
}

func format(_ value: Double, _ digits: Int = 2) -> String { String(format: "%.\(digits)f", value) }

func support() {
    let os = ProcessInfo.processInfo.operatingSystemVersionString
    print("mac: \(sysctlString("machdep.cpu.brand_string")), \(sysctlString("hw.model")), macOS \(os)")
    let codecs: [(String, CMVideoCodecType)] = [
        ("H.264", kCMVideoCodecType_H264), ("HEVC", kCMVideoCodecType_HEVC), ("AV1", kCMVideoCodecType_AV1),
        ("VP9", kCMVideoCodecType_VP9), ("ProRes 422", kCMVideoCodecType_AppleProRes422),
        ("JPEG", kCMVideoCodecType_JPEG), ("MPEG-4 Part 2", kCMVideoCodecType_MPEG4Video),
        ("MPEG-2", kCMVideoCodecType_MPEG2Video),
    ]
    for (name, codec) in codecs {
        print("hardware decode \(name) (\(fourCC(codec))): \(VTIsHardwareDecodeSupported(codec) ? "yes" : "no")")
    }
}

func streams(_ arguments: [String]) async throws {
    guard let folder = arguments.first else { throw ProbeError.usage(usage) }
    var frames = 600
    if let index = arguments.firstIndex(of: "--frames"), index + 1 < arguments.count,
        let value = Int(arguments[index + 1])
    {
        frames = value
    }
    let url = URL(fileURLWithPath: folder, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    for spec in StreamSpec.all {
        let start = Date()
        let file = try await makeStream(spec, frames: frames, into: url)
        let bytes = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
        let seconds = Double(frames) / Double(StreamSpec.frameRate)
        print(
            "made \(file.lastPathComponent): \(spec.width)x\(spec.height), \(frames) frames, "
                + "\(format(Double(bytes) * 8 / seconds / 1_000_000, 1)) Mbit/s, "
                + "in \(format(Date().timeIntervalSince(start), 1)) s")
    }
}

func measure(_ arguments: [String]) async throws {
    var options = DecodeOptions()
    var runs = 3
    var files: [String] = []
    var index = 0
    while index < arguments.count {
        switch arguments[index] {
        case "--software": options.hardware = false
        case "--copy": options.copiesOut = true
        case "--paced": options.paced = true
        case "--runs":
            index += 1
            runs = index < arguments.count ? Int(arguments[index]) ?? runs : runs
        default: files.append(arguments[index])
        }
        index += 1
    }
    guard !files.isEmpty else { throw ProbeError.usage(usage) }
    let mode =
        (options.hardware ? "hardware" : "software") + (options.copiesOut ? "+copy" : "")
        + (options.paced ? " paced" : "")
    _ = CPUTime.othersServices
    var load = [Double](repeating: 0, count: 3)
    getloadavg(&load, 3)
    print("mac: \(sysctlString("machdep.cpu.brand_string")), load \(load.map { format($0) }.joined(separator: " "))")
    for file in files {
        let clip = try await loadClip(URL(fileURLWithPath: file))
        let size = clip.size
        let seconds = Double(clip.samples.count) / clip.frameRate
        print(
            "\(clip.name): \(clip.codec) \(size.width)x\(size.height), \(clip.samples.count) frames at "
                + "\(format(clip.frameRate, 0)) fps, \(format(Double(clip.bytes) * 8 / seconds / 1_000_000, 1)) Mbit/s")
        var rates: [Double] = []
        var perFrame: [Double] = []
        var busy: [Double] = []
        for number in 1...runs {
            let run: DecodeRun
            do {
                run = try decode(clip, options: options)
            } catch {
                print("  run \(number) \(mode): \(error)")
                break
            }
            let cpu = run.cpu.process + run.cpu.services
            let fps = Double(run.frames) / run.wall
            rates.append(fps)
            perFrame.append(cpu / Double(max(run.frames, 1)) * 1000)
            busy.append(cpu / run.wall * 100)
            print(
                "  run \(number) \(mode): \(run.frames) frames, \(run.errors) errors, hardware \(run.usedHardware), "
                    + "\(run.pixelFormat), \(format(run.wall, 3)) s, \(format(fps, 1)) fps, "
                    + "cpu \(format(run.cpu.process, 3)) s + services \(format(run.cpu.services, 3)) s")
        }
        guard !rates.isEmpty else { continue }
        let atRate = median(perFrame) * clip.frameRate / 10
        print(
            "  summary \(clip.name) \(mode): \(format(median(rates), 1)) fps, "
                + "\(format(median(perFrame), 3)) ms cpu a frame, "
                + (options.paced
                    ? "\(format(median(busy), 1))% of one core while playing"
                    : "\(format(atRate, 1))% of one core at \(format(clip.frameRate, 0)) fps"))
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
do {
    switch arguments.first {
    case "support": support()
    case "streams": try await streams(Array(arguments.dropFirst()))
    case "y4m":
        let values = arguments.dropFirst().compactMap { Int($0) }
        guard values.count == 3 else { throw ProbeError.usage(usage) }
        writeY4M(width: values[0], height: values[1], frames: values[2])
    case "measure": try await measure(Array(arguments.dropFirst()))
    default:
        fputs(usage + "\n", stderr)
        exit(2)
    }
} catch ProbeError.usage(let text) {
    fputs(text + "\n", stderr)
    exit(2)
} catch {
    fputs("video-decode: \(error)\n", stderr)
    exit(1)
}
