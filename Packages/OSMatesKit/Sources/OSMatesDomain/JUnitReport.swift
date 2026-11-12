import Foundation

// A test report in the JUnit XML format that CI servers read, as the junit-10.xsd of Jenkins' xUnit plugin defines it:
// testsuites, a testsuite per group, a testcase per check, each with its failure, error or skip and its output
// (ADR-0185). The test matrix and the release soak write it.
public struct JUnitReport: Hashable, Sendable {
    public var name: String
    public var suites: [JUnitSuite]
    // Seconds from the first suite's start to the last one's end; suites that ran at once overlap.
    public var time: Double

    public init(name: String, suites: [JUnitSuite], time: Double? = nil) {
        self.name = name
        self.suites = suites
        self.time = time ?? suites.reduce(0) { $0 + $1.time }
    }

    public var tests: Int { suites.reduce(0) { $0 + $1.tests } }
    public var failures: Int { suites.reduce(0) { $0 + $1.failures } }
    public var errors: Int { suites.reduce(0) { $0 + $1.errors } }
    public var skipped: Int { suites.reduce(0) { $0 + $1.skipped } }

    // UTF-8 XML 1.0, written with Foundation's XMLDocument, which escapes markup in text and attributes.
    public func xml() -> Data {
        let root = XMLElement(name: "testsuites")
        root.set("name", name)
        root.set("tests", tests)
        root.set("failures", failures)
        root.set("errors", errors)
        root.set("time", JUnitReport.seconds(time))
        for suite in suites {
            root.addChild(suite.element())
        }
        let document = XMLDocument(rootElement: root)
        document.version = "1.0"
        document.characterEncoding = "UTF-8"
        return document.xmlData(options: [.nodePrettyPrint, .nodeCompactEmptyElement])
    }

    // Seconds to the millisecond, the precision the schema's time pattern allows, never negative.
    public static func seconds(_ value: Double) -> String {
        String(format: "%.3f", value.isFinite ? max(0, value) : 0)
    }

    // XML 1.0 takes tab, line feed, carriage return and the scalars from U+0020 but the surrogates, U+FFFE and U+FFFF;
    // anything else, such as a terminal's escape character, becomes U+FFFD.
    public static func text(_ value: String) -> String {
        guard value.unicodeScalars.contains(where: { !allowed($0) }) else { return value }
        var scalars = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            scalars.append(allowed(scalar) ? scalar : "\u{FFFD}")
        }
        return String(scalars)
    }

    // A reader turns a line break in an attribute into a space, so an attribute holds one line.
    public static func line(_ value: String) -> String {
        text(value).replacing("\r\n", with: " ").replacing("\n", with: " ").replacing("\r", with: " ")
    }

    static func allowed(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x9, 0xA, 0xD, 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF: true
        default: false
        }
    }
}

public struct JUnitSuite: Hashable, Sendable {
    public var name: String
    public var timestamp: Date?
    public var time: Double
    public var properties: [JUnitProperty]
    public var cases: [JUnitCase]
    public var systemOut: String?
    public var systemErr: String?

    public init(
        name: String, timestamp: Date? = nil, time: Double? = nil, properties: [JUnitProperty] = [],
        cases: [JUnitCase], systemOut: String? = nil, systemErr: String? = nil
    ) {
        self.name = name
        self.timestamp = timestamp
        self.time = time ?? cases.reduce(0) { $0 + $1.time }
        self.properties = properties
        self.cases = cases
        self.systemOut = systemOut
        self.systemErr = systemErr
    }

    public var tests: Int { cases.count }
    public var failures: Int { cases.count { if case .failure = $0.result { true } else { false } } }
    public var errors: Int { cases.count { if case .error = $0.result { true } else { false } } }
    public var skipped: Int { cases.count { if case .skipped = $0.result { true } else { false } } }

    func element() -> XMLElement {
        let element = XMLElement(name: "testsuite")
        element.set("name", name)
        element.set("tests", tests)
        element.set("failures", failures)
        element.set("errors", errors)
        element.set("skipped", skipped)
        element.set("time", JUnitReport.seconds(time))
        if let timestamp {
            element.set("timestamp", timestamp.formatted(.iso8601))
        }
        if !properties.isEmpty {
            let list = XMLElement(name: "properties")
            for property in properties {
                let item = XMLElement(name: "property")
                item.set("name", property.name)
                item.set("value", property.value)
                list.addChild(item)
            }
            element.addChild(list)
        }
        for test in cases {
            element.addChild(test.element())
        }
        element.addText("system-out", systemOut)
        element.addText("system-err", systemErr)
        return element
    }
}

public struct JUnitProperty: Hashable, Sendable {
    public var name: String
    public var value: String

    public init(_ name: String, _ value: String) {
        self.name = name
        self.value = value
    }
}

public struct JUnitCase: Hashable, Sendable {
    public enum Result: Hashable, Sendable {
        case passed
        // The check ran and found what it checks wrong, such as a program that exited 1.
        case failure(message: String, type: String, detail: String? = nil)
        // The check could not run to its end, such as a clone that did not start.
        case error(message: String, type: String, detail: String? = nil)
        case skipped(message: String)
    }

    public var name: String
    public var classname: String
    public var time: Double
    public var result: Result
    public var systemOut: String?
    public var systemErr: String?

    public init(
        name: String, classname: String, time: Double = 0, result: Result = .passed, systemOut: String? = nil,
        systemErr: String? = nil
    ) {
        self.name = name
        self.classname = classname
        self.time = time
        self.result = result
        self.systemOut = systemOut
        self.systemErr = systemErr
    }

    func element() -> XMLElement {
        let element = XMLElement(name: "testcase")
        element.set("name", name)
        element.set("classname", classname)
        element.set("time", JUnitReport.seconds(time))
        switch result {
        case .passed:
            break
        case .failure(let message, let type, let detail):
            element.addChild(Self.outcome("failure", message: message, type: type, detail: detail))
        case .error(let message, let type, let detail):
            element.addChild(Self.outcome("error", message: message, type: type, detail: detail))
        case .skipped(let message):
            element.addChild(Self.outcome("skipped", message: message, type: nil, detail: nil))
        }
        element.addText("system-out", systemOut)
        element.addText("system-err", systemErr)
        return element
    }

    static func outcome(_ name: String, message: String, type: String?, detail: String?) -> XMLElement {
        let element = XMLElement(name: name)
        element.set("message", message)
        if let type {
            element.set("type", type)
        }
        if let detail {
            element.stringValue = JUnitReport.text(detail)
        }
        return element
    }
}

extension XMLElement {
    fileprivate func set(_ name: String, _ value: String) {
        // Foundation gives the attribute as Any.
        guard let attribute = XMLNode.attribute(withName: name, stringValue: JUnitReport.line(value)) as? XMLNode
        else { return }
        addAttribute(attribute)
    }

    fileprivate func set(_ name: String, _ value: Int) {
        set(name, String(value))
    }

    fileprivate func addText(_ name: String, _ text: String?) {
        guard let text else { return }
        addChild(XMLElement(name: name, stringValue: JUnitReport.text(text)))
    }
}
