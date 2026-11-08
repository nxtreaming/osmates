import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@Suite struct AllowAheadTests {
    static let key = #"identifier "com.anthropic.claude-code" and anchor apple generic"#
    static let allow = #"osmates agents allow 'identifier "com.anthropic.claude-code" and anchor apple generic'"#
    static let waits = "Call again with the same arguments once they answered."
    static let ahead = " The person answers in OSMates, or allows you ahead by running this themselves on the Mac: "

    func suggestion(_ ahead: AllowAhead?) -> String? {
        let ticket = ApprovalTicket(id: ApprovalID(), summary: "use dev", expiresAt: .distantFuture, allowAhead: ahead)
        return ServiceError.approvalPending(ticket).explanation.suggestion
    }

    // `osmates agents allow` gives all its folders one mode, so a folder of the other mode takes a second command.
    @Test func eachFolderKeepsItsMode() {
        let shares = AllowAhead(
            client: Self.key, target: .machine("dev"), scopes: [.input, .hostTransfer],
            folders: [
                FolderAllowance(path: "/Users/dat/My Code", readOnly: true), FolderAllowance(path: "/Users/dat/docs"),
                FolderAllowance(path: "/Users/dat/notes", readOnly: true),
            ])

        #expect(
            GrantRequest.allowing(shares) == [
                GrantRequest(
                    client: Self.key, target: .machine("dev"), scopes: [.input, .hostTransfer],
                    folders: [
                        FolderAllowance(path: "/Users/dat/My Code", readOnly: true),
                        FolderAllowance(path: "/Users/dat/notes", readOnly: true),
                    ], duration: .day),
                GrantRequest(
                    client: Self.key, target: .machine("dev"), scopes: [.hostTransfer],
                    folders: [FolderAllowance(path: "/Users/dat/docs")], duration: .day),
            ])
        #expect(
            suggestion(shares)
                == Self.waits + Self.ahead
                + "\(Self.allow) --vm dev --scope input,host_transfer --folder '/Users/dat/My Code' --folder "
                + "/Users/dat/notes --read-only --for 24h && \(Self.allow) --vm dev --scope host_transfer --folder "
                + "/Users/dat/docs --for 24h")
    }

    @Test func oneCommandWhenTheFoldersShareTheirMode() {
        let exec = AllowAhead(client: Self.key, target: .machine("dev"), scopes: [.execAdmin, .observe])
        #expect(
            suggestion(exec) == Self.waits + Self.ahead + "\(Self.allow) --vm dev --scope observe,exec_admin --for 24h")

        let push = AllowAhead(
            client: Self.key, target: .machine("dev"), scopes: [.hostTransfer],
            folders: [FolderAllowance(path: "/Users/dat/out", readOnly: true)])
        #expect(
            suggestion(push)
                == Self.waits + Self.ahead
                + "\(Self.allow) --vm dev --scope host_transfer --folder /Users/dat/out --read-only --for 24h")

        let create = AllowAhead(client: "cdhash:1111", target: .newMachines, scopes: [.lifecycle])
        #expect(
            suggestion(create)
                == Self.waits + Self.ahead
                + "osmates agents allow cdhash:1111 --new-machines --scope lifecycle --for 24h")
        #expect(suggestion(nil) == Self.waits)
    }
}

@Suite struct ShellWordsTests {
    @Test func aCommandIsQuotedAsAShellReadsIt() {
        #expect(
            ShellWords.command(["/Users/alex/.local/bin/claude", "mcp", "add-json", "-s", "user", #"{"a":1}"#])
                == #"/Users/alex/.local/bin/claude mcp add-json -s user '{"a":1}'"#)
        #expect(
            ShellWords.command(["/Applications/OS Mates.app/osmates", "", "it's", "observe,input"])
                == #"'/Applications/OS Mates.app/osmates' '' 'it'\''s' observe,input"#)
    }
}
