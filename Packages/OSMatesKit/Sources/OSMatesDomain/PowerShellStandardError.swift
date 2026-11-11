import Foundation

// Windows PowerShell started with -EncodedCommand writes its own records to standard error as CLIXML: a `#< CLIXML`
// line, then `<Objs>` blocks of serialized objects, progress records among them. What a script wrote there itself
// stays; of a block, only the lines PowerShell wrote as text, error records' among them, as [MS-PSRP] 2.2.5.3.2
// encodes a string. Text without the CLIXML line comes back as it is.
public enum PowerShellStandardError {
    static let header = "#< CLIXML"
    static let blockStart = "<Objs"
    static let blockEnd = "</Objs>"

    public static func text(of standardError: Data) -> String {
        let text = String(decoding: standardError, as: UTF8.self)
        guard text.contains(header) else { return text }
        var rest = text.replacing(header + "\r\n", with: "").replacing(header + "\n", with: "")
            .replacing(header, with: "")[...]
        var result = ""
        while let start = rest.range(of: blockStart) {
            result += rest[..<start.lowerBound]
            // A block cut by the output limit has nothing for a person either.
            guard let end = rest.range(of: blockEnd, range: start.upperBound..<rest.endIndex) else { return result }
            result += lines(in: rest[start.lowerBound..<end.upperBound])
            rest = rest[end.upperBound...]
        }
        return result + rest
    }

    // The strings directly under the block's `<Objs>`; nothing of a block XMLParser refuses.
    static func lines(in block: Substring) -> String {
        let reader = Reader()
        let parser = XMLParser(data: Data(block.utf8))
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.delegate = reader
        guard parser.parse(), !reader.refused else { return "" }
        return decoded(reader.lines.joined())
    }

    // `_xHHHH_` is one UTF-16 code unit, as the serializer writes a character XML cannot carry and an underscore that
    // would read as one.
    static func decoded(_ text: String) -> String {
        let units = Array(text.utf16)
        var result: [UInt16] = []
        result.reserveCapacity(units.count)
        var index = 0
        while index < units.count {
            if index + 7 <= units.count, units[index] == 0x5F, units[index + 1] == 0x78, units[index + 6] == 0x5F,
                let unit = hexadecimal(units[(index + 2)..<(index + 6)])
            {
                result.append(unit)
                index += 7
            } else {
                result.append(units[index])
                index += 1
            }
        }
        return String(decoding: result, as: UTF16.self)
    }

    private static func hexadecimal(_ digits: ArraySlice<UInt16>) -> UInt16? {
        var value: UInt16 = 0
        for digit in digits {
            let nibble: UInt16
            switch digit {
            case 0x30...0x39: nibble = digit - 0x30
            case 0x41...0x46: nibble = digit - 0x41 + 10
            case 0x61...0x66: nibble = digit - 0x61 + 10
            default: return nil
            }
            value = value << 4 | nibble
        }
        return value
    }

    // XMLParser's delegate, which keeps the text of `S` elements under the root and stops at any declaration.
    private final class Reader: NSObject, XMLParserDelegate {
        var depth = 0
        var inLine = false
        var lines: [String] = []
        var refused = false

        func parser(
            _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
            attributes: [String: String] = [:]
        ) {
            depth += 1
            inLine = depth == 2 && elementName == "S"
            if inLine {
                lines.append("")
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard inLine else { return }
            lines[lines.count - 1] += string
        }

        func parser(
            _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?
        ) {
            depth -= 1
            inLine = false
        }

        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
            refuse(parser)
        }

        func parser(
            _ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?,
            systemID: String?
        ) {
            refuse(parser)
        }

        func parser(
            _ parser: XMLParser, foundUnparsedEntityDeclarationWithName name: String, publicID: String?,
            systemID: String?, notationName: String?
        ) {
            refuse(parser)
        }

        private func refuse(_ parser: XMLParser) {
            refused = true
            parser.abortParsing()
        }
    }
}
