import Foundation

// A configuration file edited in place: only the entry at `path` changes, every other byte stays as it was.
protocol ConfigurationDocument {
    init(_ text: String)
    var text: String { get }
    func entryText(at path: [String]) throws -> String?
    func entry(at path: [String]) throws -> ConfigValue?
    mutating func setEntry(_ value: ConfigValue, at path: [String]) throws
    mutating func removeEntry(at path: [String]) throws
}

extension UInt8 {
    static let tab = UInt8(ascii: "\t")
    static let newline = UInt8(ascii: "\n")
    static let carriageReturn = UInt8(ascii: "\r")
    static let space = UInt8(ascii: " ")
    static let quote = UInt8(ascii: "\"")
    static let apostrophe = UInt8(ascii: "'")
    static let hash = UInt8(ascii: "#")
    static let comma = UInt8(ascii: ",")
    static let dot = UInt8(ascii: ".")
    static let slash = UInt8(ascii: "/")
    static let backslash = UInt8(ascii: "\\")
    static let asterisk = UInt8(ascii: "*")
    static let colon = UInt8(ascii: ":")
    static let equals = UInt8(ascii: "=")
    static let openBracket = UInt8(ascii: "[")
    static let closeBracket = UInt8(ascii: "]")
    static let openBrace = UInt8(ascii: "{")
    static let closeBrace = UInt8(ascii: "}")

    var isBlank: Bool { self == .space || self == .tab || self == .carriageReturn }
    var isWhitespace: Bool { isBlank || self == .newline }
}

extension [UInt8] {
    func lineStart(of index: Int) -> Int {
        (self[..<index].lastIndex(of: .newline) ?? -1) + 1
    }

    func startsLine(_ index: Int) -> Bool {
        self[lineStart(of: index)..<index].allSatisfy(\.isBlank)
    }

    func skippingBlanks(from index: Int) -> Int {
        self[index...].firstIndex { !$0.isBlank } ?? count
    }
}

extension BidirectionalCollection<UInt8> {
    var endsWithBlankLine: Bool {
        suffix(2).elementsEqual([.newline, .newline])
    }
}
