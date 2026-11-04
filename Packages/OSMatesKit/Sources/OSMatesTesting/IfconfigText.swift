import Foundation

// An interface's lines after its first start with a tab.
public enum IfconfigText {
    // The IPv6 addresses, link-local ones left out, of the interface that holds `address` as its IPv4 address.
    public static func ipv6(onInterfaceHolding address: String, in text: String) -> [String] {
        let interfaces = text.split(separator: "\n").reduce(into: [[[Substring]]]()) { interfaces, line in
            if line.first.map({ !$0.isWhitespace }) ?? false { interfaces.append([]) }
            if !interfaces.isEmpty {
                interfaces[interfaces.count - 1].append(line.split(whereSeparator: \.isWhitespace))
            }
        }
        guard let interface = interfaces.first(where: { $0.contains { $0.starts(with: ["inet", address[...]]) } })
        else { return [] }
        return interface.compactMap { words in
            guard words.first == "inet6", words.count > 1, !words[1].lowercased().hasPrefix("fe80") else { return nil }
            return String(words[1])
        }
    }
}
