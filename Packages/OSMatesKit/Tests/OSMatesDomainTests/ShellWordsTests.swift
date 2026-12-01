import OSMatesDomain
import Testing

@Suite struct ShellWordsTests {
    @Test func aCommandIsQuotedAsAShellReadsIt() {
        #expect(
            ShellWords.command(["/Users/alex/.local/bin/claude", "mcp", "add-json", "-s", "user", #"{"a":1}"#])
                == #"/Users/alex/.local/bin/claude mcp add-json -s user '{"a":1}'"#)
        #expect(
            ShellWords.command(["/Applications/OS Mates.app/osmates", "", "it's", "observe,input"])
                == #"'/Applications/OS Mates.app/osmates' '' 'it'\''s' observe,input"#)
    }

    @Test func aWordIsPlainOnlyWithTheCharactersItAllows() {
        #expect(ShellWords.word("ubuntu-24.04", plain: "-_.") == "ubuntu-24.04")
        #expect(ShellWords.word("/tmp/disc.iso", plain: "-_.") == "'/tmp/disc.iso'")
        #expect(ShellWords.word("", plain: "-_.") == "''")
    }

    // Matched by Character, the quote and the mark after it are one, and the quote would end the quoting.
    @Test func aQuoteBeforeACombiningMarkIsEscapedToo() {
        #expect(ShellWords.quoted("a'\u{301}b") == "'a'\\''\u{301}b'")
    }
}
