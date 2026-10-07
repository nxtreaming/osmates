// Prints the text Vision recognizes in an image, one line per observation, with its box in pixels from the
// top-left corner. Used by spike S6 to tell Windows screens apart.
import AppKit
import Vision

let url = URL(filePath: CommandLine.arguments[1])
guard let image = NSImage(contentsOf: url), let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
else { print("cannot read \(url.path)"); exit(1) }
let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
try VNImageRequestHandler(cgImage: cgImage).perform([request])
for observation in request.results ?? [] {
    guard let text = observation.topCandidates(1).first?.string else { continue }
    let box = observation.boundingBox
    let x = Int(box.midX * Double(cgImage.width)), y = Int((1 - box.midY) * Double(cgImage.height))
    print("\(x),\(y)\t\(text)")
}
