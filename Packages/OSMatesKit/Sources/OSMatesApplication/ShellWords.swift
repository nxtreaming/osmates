import Foundation
import OSMatesDomain

// A command for Terminal, its words quoted as a shell reads them.
public enum ShellWords {
    public static func command(_ words: [String]) -> String {
        words.map { word in
            let plain = word.unicodeScalars.allSatisfy {
                $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_./@:=,".unicodeScalars.contains($0))
            }
            return plain && !word.isEmpty ? word : SSHConfiguration.shellQuoted(word)
        }.joined(separator: " ")
    }
}
