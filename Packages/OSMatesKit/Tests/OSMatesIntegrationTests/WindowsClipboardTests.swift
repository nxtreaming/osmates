import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import OSMatesDomain
import OSMatesTesting
import Testing

// Through the CLI alone, which needs no grant on the Mac and never touches its pasteboard (ADR-0045).
extension IntegrationTests.Windows {
    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // Foundation's Process passes arguments decomposed (NFD), so a script composes the names it makes or looks up.
    func desktop(_ name: String, _ script: String, in environment: IntegrationEnvironment) throws -> String {
        try environment.guestOutput(
            name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-STA", "-Command",
            "Add-Type -AssemblyName System.Windows.Forms; [Console]::OutputEncoding = [Text.Encoding]::UTF8; "
                + script)
    }

    // One color for every pixel, with straight alpha as a PNG keeps it.
    static func png(width: Int, height: Int, rgba: [UInt8]) throws -> Data {
        let pixels = Data((0..<width * height).flatMap { _ in rgba })
        let provider = try #require(CGDataProvider(data: pixels as CFData))
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try #require(
            CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: sRGB, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    // A BITMAPV5HEADER with alpha masks in sRGB, then the pixels bottom-up.
    static func dibv5(width: Int, height: Int, bgra: [UInt8]) -> Data {
        var dib = Data()
        func append<Value: FixedWidthInteger>(_ value: Value) {
            withUnsafeBytes(of: value.littleEndian) { dib.append(contentsOf: $0) }
        }
        append(UInt32(124))
        append(Int32(width))
        append(Int32(height))
        append(UInt16(1))
        append(UInt16(32))
        append(UInt32(3))
        append(UInt32(width * height * 4))
        dib.append(Data(count: 16))
        for mask in [UInt32(0x00FF_0000), 0x0000_FF00, 0x0000_00FF, 0xFF00_0000] {
            append(mask)
        }
        append(UInt32(0x7352_4742))
        dib.append(Data(count: 48))
        append(UInt32(4))
        dib.append(Data(count: 12))
        for _ in 0..<width * height {
            dib.append(contentsOf: bgra)
        }
        return dib
    }

    func checksTheClipboard(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        // A new boot clears earlier accessibility references and watches before the clipboard-only session.
        try environment.run(environment.cli, "vm", "set", name, "--clipboard", "off")
        try await environment.stopsAndWaits(name)
        try await run.start()
        try await run.showsTheDesktop()
        // Text: 1 MiB of Unicode with LF line ends reaches the desktop with CR-LF, and comes back as it was.
        var text = ""
        while text.utf8.count < 1 << 20 {
            text += "Xin chào Việt Nam, 你好, 🇻🇳 ∑\n"
        }
        let written = ContinuousClock.now
        try IntegrationEnvironment.run(environment.cli, ["vm", "clipboard", "write", name], input: text)
        let textTime = ContinuousClock.now - written
        let guestDigest = try desktop(
            name,
            "$t = Get-Clipboard -Raw; -join ([Security.Cryptography.SHA256]::Create().ComputeHash("
                + "[Text.Encoding]::UTF8.GetBytes($t)) | ForEach-Object { $_.ToString('x2') })", in: environment)
        #expect(guestDigest == Self.sha256(Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8)))
        #expect(try environment.run(environment.cli, "vm", "clipboard", "read", name) == text)

        // An image goes as a PNG and as CF_DIBV5, premultiplied.
        let work = environment.workDirectory.appending(path: "\(name)-clipboard", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: work)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let image = work.appending(path: "half-red.png")
        try Self.png(width: 2, height: 2, rgba: [255, 0, 0, 128]).write(to: image)
        try environment.run(environment.cli, "vm", "clipboard", "write", name, "--image", image.path)
        // .NET registers a new format for the name Format17 unless format 17 was looked up by its id first.
        let dibv5 = "[Windows.Forms.DataFormats]::GetFormat(17).Name"
        let formats = try desktop(
            name,
            "$d = [Windows.Forms.Clipboard]::GetDataObject(); $b = $d.GetData(\(dibv5)).ToArray(); "
                + "\"$($d.GetDataPresent('PNG')) $($b.Length) $($b[124..127] -join ',')\"", in: environment)
        #expect(formats == "True 140 0,0,128,128", "\(formats)")

        // A CF_DIBV5 another program placed comes back as a PNG with its pixels.
        let digits = Self.dibv5(width: 1, height: 1, bgra: [0, 255, 0, 255]).map { String(format: "%02x", $0) }
            .joined()
        _ = try desktop(
            name,
            "$h = '\(digits)'; $b = [byte[]]::new($h.Length / 2); "
                + "for ($i = 0; $i -lt $b.Length; $i++) { $b[$i] = [Convert]::ToByte($h.Substring($i * 2, 2), 16) }; "
                + "$o = New-Object Windows.Forms.DataObject; $o.SetData(\(dibv5), $false, (New-Object IO.MemoryStream(,$b))); "
                + "[Windows.Forms.Clipboard]::SetDataObject($o, $true)", in: environment)
        let back = work.appending(path: "green.png")
        try environment.run(environment.cli, "vm", "clipboard", "read", name, "--image", back.path)
        let source = try #require(CGImageSourceCreateWithData(try Data(contentsOf: back) as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var pixel = [UInt8](repeating: 0, count: 4)
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(decoded, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(pixel == [0, 255, 0, 255], "\(pixel)")

        // Files and a folder with names that are not ASCII go into the user's staging folder as the user.
        let folder = work.appending(path: "Thư mục 😀", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let big = Data((0..<(20 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try big.write(to: folder.appending(path: "dữ liệu.bin"))
        // Made empty, then extended: APFS keeps that whole range a hole, which bsdtar packs as zeros.
        let hole = work.appending(path: "hole.bin")
        let descriptor = open(hole.path, O_CREAT | O_WRONLY | O_CLOEXEC, 0o644)
        try #require(descriptor >= 0)
        let isAHole = ftruncate(descriptor, 1 << 20) == 0 && lseek(descriptor, 0, SEEK_HOLE) == 0
        close(descriptor)
        try #require(isAHole)
        var sent: [URL] = [folder, hole]
        for (index, file) in ["Ghi chú.txt", "😀.txt", "plain.txt"].enumerated() {
            let url = work.appending(path: file)
            try Data("file \(index)".utf8).write(to: url)
            sent.append(url)
        }
        let copied = ContinuousClock.now
        try IntegrationEnvironment.run(
            environment.cli, ["vm", "clipboard", "write", name, "--files"] + sent.map(\.path))
        let filesTime = ContinuousClock.now - copied
        // PowerShell 5.1's Get-Clipboard gives the list as one object, and a folder in it as a file.
        let listed = try desktop(
            name,
            "foreach ($f in [Windows.Forms.Clipboard]::GetFileDropList()) { $p = if (Test-Path -LiteralPath $f "
                + "-PathType Container) { Join-Path $f ('dữ liệu.bin'.Normalize()) } else { $f }; "
                + "\"$f|$((Get-FileHash -LiteralPath $p).Hash.ToLower())\" }",
            in: environment
        ).split(whereSeparator: \.isNewline).map(String.init)
        #expect(listed.count == 5, "\(listed)")
        #expect(listed.allSatisfy { $0.contains("\\OSMates Clipboard\\") }, "\(listed)")
        #expect(listed.first?.hasSuffix("|\(Self.sha256(big))") == true, "\(listed)")
        #expect(listed.contains { $0.hasSuffix("\\hole.bin|\(Self.sha256(Data(count: 1 << 20)))") }, "\(listed)")
        #expect(listed.last?.hasSuffix("|\(Self.sha256(Data("file 2".utf8)))") == true, "\(listed)")

        // A kept clone's folder may hold an earlier run's files.
        let fromGuest = ["Báo cáo.txt", "😀 ảnh.txt", "你好 " + String(repeating: "n", count: 100) + ".txt"]
        let quoted = fromGuest.map { "'\($0)'" }.joined(separator: ", ")
        _ = try desktop(
            name,
            "Remove-Item -Recurse -Force C:\\Users\\Public\\clip -ErrorAction SilentlyContinue; "
                + "New-Item -ItemType Directory -Force C:\\Users\\Public\\clip | Out-Null; $i = 0; "
                + "foreach ($n in (\(quoted)).Normalize()) { "
                + "Set-Content -LiteralPath (Join-Path C:\\Users\\Public\\clip $n) -Value $i -NoNewline; $i++ }; "
                + "Set-Clipboard -LiteralPath (Get-ChildItem C:\\Users\\Public\\clip).FullName", in: environment)
        let pulled = work.appending(path: "pulled", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: pulled, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: pulled.appending(path: "mine.txt"))
        try environment.run(environment.cli, "vm", "clipboard", "read", name, "--files", pulled.path)
        for (index, file) in fromGuest.enumerated() {
            #expect(try Data(contentsOf: pulled.appending(path: file)) == Data("\(index)".utf8), "\(file)")
            // Quarantined, as a download is.
            #expect(QuarantineReading.isFromAGuest(pulled.appending(path: file)), "\(file)")
        }
        Quarantine.expectNone(pulled.appending(path: "mine.txt"))
        // A name already in the folder is not replaced, and nothing else arrives.
        let before = try FileManager.default.contentsOfDirectory(atPath: pulled.path).sorted()
        let again = environment.failure(["vm", "clipboard", "read", name, "--files", pulled.path])
        #expect(again?.contains("it is there already") == true, "\(again ?? "it copied")")
        #expect(fromGuest.contains { again?.contains($0) == true }, "\(again ?? "it copied")")
        #expect(try FileManager.default.contentsOfDirectory(atPath: pulled.path).sorted() == before)

        // A program that renders late is no change, and its text reads the same twice. It says when it owns the
        // clipboard, which a busy host can make take seconds (ADR-0071).
        let owner = try detach(
            name, ["--desktop"],
            [
                "powershell.exe", "-NoProfile", "-STA", "-Command",
                "Add-Type -AssemblyName System.Windows.Forms; $o = New-Object Windows.Forms.DataObject; "
                    + "$o.SetData('UnicodeText', 'delayed'); [Windows.Forms.Clipboard]::SetDataObject($o, $false); "
                    + "[Console]::Out.WriteLine('ready'); [Console]::Out.Flush(); "
                    + "$end = (Get-Date).AddSeconds(180); while ((Get-Date) -lt $end) { "
                    + "[Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 20 }",
            ], in: environment)
        #expect(
            try await environment.eventually(timeout: .seconds(120)) {
                try environment.run(environment.cli, "job", "output", owner).contains("ready")
            }, "the owner never set the clipboard")
        #expect(try environment.run(environment.cli, "vm", "clipboard", "read", name) == "delayed")
        #expect(try environment.run(environment.cli, "vm", "clipboard", "read", name) == "delayed")
        try environment.run(environment.cli, "job", "cancel", owner)

        // Over the limit nothing is copied; a sparse file stands for 1.1 GiB. fsutil makes no file where one is, such as
        // an earlier run's or the 1 GiB the throughput step copies.
        _ = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "Remove-Item -LiteralPath C:\\Users\\Public\\big.bin -Force -ErrorAction SilentlyContinue; "
                + "fsutil.exe file createnew C:\\Users\\Public\\big.bin 1181116006; exit $LASTEXITCODE")
        _ = try desktop(name, "Set-Clipboard -LiteralPath C:\\Users\\Public\\big.bin", in: environment)
        let refused = work.appending(path: "refused", directoryHint: .isDirectory)
        let tooLarge = environment.failure(["vm", "clipboard", "read", name, "--files", refused.path])
        #expect(tooLarge?.contains("1 GiB") == true, "\(tooLarge ?? "it copied")")
        #expect((try? FileManager.default.contentsOfDirectory(atPath: refused.path))?.isEmpty ?? true)

        // What a password manager would mark is not read.
        _ = try desktop(
            name,
            "$o = New-Object Windows.Forms.DataObject; $o.SetData('UnicodeText', 'hunter2'); "
                + "$o.SetData('ExcludeClipboardContentFromMonitorProcessing', $false, "
                + "(New-Object IO.MemoryStream(,[byte[]](0, 0, 0, 0)))); [Windows.Forms.Clipboard]::SetDataObject($o, $true)",
            in: environment)
        let withheld = environment.failure(["vm", "clipboard", "read", name])
        #expect(withheld?.contains("concealed") == true, "\(withheld ?? "it was read")")

        // The setting changes while the machine runs, and vm info shows it with the channel.
        try environment.run(environment.cli, "vm", "set", name, "--clipboard", "to-guest")
        #expect(
            try await environment.eventually(timeout: .seconds(10)) {
                try environment.run(environment.cli, "vm", "info", name)
                    .contains("Clipboard: shared from the Mac to the guest; ready for osmates")
            }, "the channel")
        try environment.run(environment.cli, "vm", "set", name, "--clipboard", "off")
        #expect(try environment.run(environment.cli, "vm", "info", name).contains("Clipboard: not shared with the Mac"))

        print(
            "The clipboard took 1 MiB of text in \(textTime), and 21 MiB of files in \(filesTime) "
                + "(\(Double(21 << 20) / 1e6 / Double(filesTime.components.seconds + 1)) MB/s or more).")

        // The session helper ends a minute after its last request.
        try await Task.sleep(for: .seconds(75))
        let helpers = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "@(Get-Process osmates-agent -ErrorAction SilentlyContinue | Where-Object SessionId -ne 0).Count")
        #expect(helpers == "0", "\(helpers) session helpers")
    }
}
