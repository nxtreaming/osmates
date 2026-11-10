import Foundation
import OSMatesDomain
import Testing

// What the worker types on an installer boot's console, read from what the guest prints (ADR-0156).
@Suite struct ConsoleSignInTests {
    let signIn = ConsoleSignIn(prompt: "arch login:", user: "root", password: "secret", command: "sh /run/setup")

    // The live ISO's getty, then the installed system's, as Omarchy 4.5 printed them on 2026-11-09.
    @Test func signsInOnTheInstalledSystemAndRunsTheCommand() {
        var driver = ConsoleSignInDriver(signIn)
        #expect(driver.read("\r\nOmarchy 7.3.0-3.1-omarchy (hvc0)\r\n\r\nomarchy-n1x-rescue login: ") == nil)
        #expect(driver.read("\r\n[  OK  ] Reached target Reboot.\r\n") == nil)
        #expect(driver.read("\r\nOmarchy 7.3.0-3.1-omarchy (hvc0)\r\n\r\narch login: ") == "root\n")
        #expect(driver.step == .password)
        #expect(driver.read("root\r\n") == nil)
        #expect(driver.read("Password: ") == "secret\n")
        #expect(driver.read("\r\nLast login: Sun Nov  8 19:41:34 on hvc0\r\n") == nil)
        #expect(driver.read("[root@arch ~]# ") == "sh /run/setup\n")
        #expect(driver.step == .done)
        #expect(driver.read("\r\narch login: ") == nil, "it types once")
    }

    @Test func aPromptSplitAcrossReadsCounts() {
        var driver = ConsoleSignInDriver(signIn)
        #expect(driver.read("\r\narch lo") == nil)
        #expect(driver.read("gin: ") == "root\n")
        #expect(driver.read("Pass") == nil)
        #expect(driver.read("word: ") == "secret\n")
    }

    // agetty and systemd redraw with escape sequences, which the terminal does not show.
    @Test func escapeSequencesAndCarriageReturnsAreNotText() {
        var driver = ConsoleSignInDriver(signIn)
        #expect(driver.read("\u{1B}[H\u{1B}[2J\u{1B}[?25h\u{1B}]0;title\u{07}arch login: ") == "root\n")
        #expect(driver.read("Password:\u{1B}P1$r\u{1B}\\ ") == "secret\n")
        #expect(driver.read("half a line\r\u{1B}[1;32m[root@arch ~]#\u{1B}[0m ") == "sh /run/setup\n")
    }

    @Test func aRefusedPasswordSignsInAgainUpToTheLimit() {
        var driver = ConsoleSignInDriver(signIn)
        for attempt in 1...ConsoleSignInDriver.attemptLimit {
            #expect(driver.read("\r\narch login: ") == "root\n", "attempt \(attempt)")
            #expect(driver.read("Password: ") == "secret\n")
            #expect(driver.read("\r\nLogin incorrect\r\n") == nil)
        }
        #expect(driver.read("\r\narch login: ") == nil)
        #expect(driver.step == .done)
        #expect(driver.attempts == ConsoleSignInDriver.attemptLimit)
    }

    // A getty that times out the password prompt shows the login prompt again.
    @Test func thePromptAgainStartsOver() {
        var driver = ConsoleSignInDriver(signIn)
        #expect(driver.read("arch login: ") == "root\n")
        #expect(driver.read("\r\narch login: ") == "root\n")
        #expect(driver.attempts == 2)
    }

    // Only the whole prompt line: a prompt of a host whose name ends the same, or the prompt inside a line, is not it.
    @Test func otherLinesAreNotThePrompt() {
        var driver = ConsoleSignInDriver(signIn)
        #expect(driver.read("search login: ") == nil)
        #expect(driver.read("\r\nsay arch login: ") == nil)
        #expect(driver.read("\r\narch login: root\r\n") == nil)
        #expect(driver.read("\r\n#") == nil, "no shell before the password")
        #expect(driver.step == .account)
    }

    @Test func aLongLineIsCutWithoutGrowing() {
        var driver = ConsoleSignInDriver(signIn)
        #expect(driver.read(String(repeating: "x", count: 100_000)) == nil)
        #expect(driver.read("\r\narch login: ") == "root\n")
    }

    @Test func validatesItsFields() {
        #expect(throws: Never.self) { try signIn.validate() }
        for (field, broken) in [
            ("prompt", ConsoleSignIn(prompt: "", user: "root", password: "p", command: "c")),
            ("user", ConsoleSignIn(prompt: "a login:", user: "ro\not", password: "p", command: "c")),
            ("password", ConsoleSignIn(prompt: "a login:", user: "root", password: "p\r", command: "c")),
            ("command", ConsoleSignIn(prompt: "a login:", user: "root", password: "p", command: "c\u{7F}")),
        ] {
            #expect(throws: VirtualMachineSpecError.invalidConsoleInput(field)) { try broken.validate() }
        }
    }

    // A spec carries it only with the console it types on.
    @Test func aSpecTakesItWithAConsoleOnly() {
        var spec = VirtualMachineSpec(
            name: "arch", cpuCount: 1, memorySize: 1 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/tmp/vars"))),
            disks: [DiskSpec(image: URL(filePath: "/tmp/disk.img"))], consoleInput: .signIn(signIn))
        #expect(throws: VirtualMachineSpecError.invalidConsoleInput("console")) { try spec.validate() }
        spec.serialConsoleLog = URL(filePath: "/tmp/serial.log")
        #expect(throws: Never.self) { try spec.validate() }
    }
}

// Ubuntu's installer's one question before it writes the disk, as Subiquity's client prints it on a serial console
// (ADR-0173).
@Suite struct ConsoleAnswerTests {
    let answer = AutoinstallAnswers.confirmation

    @Test func answersTheQuestionOnceAsAWholeLine() {
        var driver = ConsoleAnswerDriver(answer)
        #expect(driver.read("start: subiquity/Install/install: installing\r\n") == nil)
        #expect(driver.read("Confirmation is required to continue.\r\n") == nil)
        #expect(driver.read("Add 'autoinstall' to your kernel command line to avoid this\r\n\r\n\r\n\r\n") == nil)
        #expect(driver.read("Continue with autoinstall? (yes|no)\r\n") == "yes\n")
        #expect(driver.isDone)
        #expect(driver.read("\r\n\r\nContinue with autoinstall? (yes|no)\r\n") == nil, "it types once")
    }

    @Test func aQuestionSplitAcrossReadsOrStillOpenCounts() {
        var split = ConsoleAnswerDriver(answer)
        #expect(split.read("\r\nContinue with auto") == nil)
        #expect(split.read("install? (yes|no)\r") == "yes\n")
        var open = ConsoleAnswerDriver(answer)
        #expect(open.read("\u{1B}[0mContinue with autoinstall? (yes|no) ") == "yes\n")
    }

    @Test func otherLinesAreNotTheQuestion() {
        var driver = ConsoleAnswerDriver(answer)
        #expect(driver.read("say Continue with autoinstall? (yes|no)\r\n") == nil)
        #expect(driver.read("Continue with autoinstall? (yes|no) yes\r\n") == nil)
        #expect(driver.read("Continue with autoinstall?\r\n") == nil)
        #expect(!driver.isDone)
    }

    @Test func aLongLineIsCutWithoutGrowing() {
        var driver = ConsoleAnswerDriver(answer)
        #expect(driver.read(String(repeating: "x", count: 100_000)) == nil)
        #expect(driver.read("\r\nContinue with autoinstall? (yes|no)\r\n") == "yes\n")
    }

    @Test func validatesItsFields() {
        #expect(throws: Never.self) { try answer.validate() }
        #expect(throws: VirtualMachineSpecError.invalidConsoleInput("prompt")) {
            try ConsoleAnswer(prompt: "", reply: "yes").validate()
        }
        #expect(throws: VirtualMachineSpecError.invalidConsoleInput("reply")) {
            try ConsoleAnswer(prompt: "Go?", reply: "yes\n").validate()
        }
    }

    // The input a spec carries goes to its own driver, and the worker stops reading once it typed.
    @Test func aSpecsInputDrivesItsKind() {
        var driver = ConsoleInputDriver(.answer(answer))
        #expect(!driver.isDone)
        #expect(driver.read("Continue with autoinstall? (yes|no)\n") == "yes\n")
        #expect(driver.isDone)
        var signIn = ConsoleInputDriver(
            .signIn(ConsoleSignIn(prompt: "arch login:", user: "root", password: "pw", command: "c")))
        #expect(signIn.read("arch login: ") == "root\n")
        #expect(!signIn.isDone)
    }
}

@Suite struct SHA512CryptTests {
    // glibc's crypt/sha512c-test.c: the default rounds, and a salt cut at 16 characters.
    @Test func matchesGlibcsVectors() {
        #expect(
            SHA512Crypt.hash("Hello world!", salt: "saltstring")
                == "$6$saltstring$svn8UoSVapNtMuq1ukKS4tPQd8iKwSMHWjl/O817G3uBnIFNjnQJuesI68u4OTLiBFdcbYEdFCoEOfaS35inz1"
        )
        #expect(
            SHA512Crypt.hash("This is just a test", salt: "toolongsaltstring")
                == "$6$toolongsaltstrin$lQ8jolhgVRVhY4b5pZKaysCLi0QBxGoNeKQzQ3glMhwllF7oGDZxUhx1yxdYcz/e1JSbq3y6JMxxl8audkUEm0"
        )
    }

    // OpenSSL 4.1's `openssl passwd -6 -salt 0123456789abcdef`, on 2026-11-09.
    @Test func matchesOpenSSLWithAFullSalt() {
        #expect(
            SHA512Crypt.hash("correct horse", salt: "0123456789abcdef")
                == "$6$0123456789abcdef$lDHzA5IdO41viXIs6llkDKq4Uh2VG9JXIYJ.taq2zlNFqBnKQ0/fOUW0Zoz49ZnOpe2ACY.PoF6wosL.jL3Af0"
        )
    }

    @Test func aNewSaltEachTime() {
        let one = SHA512Crypt.hash("pw")
        let other = SHA512Crypt.hash("pw")
        #expect(one != other)
        let fields = one.split(separator: "$")
        #expect(fields.count == 3 && fields[0] == "6" && fields[1].count == 16 && fields[2].count == 86)
        #expect(SHA512Crypt.hash("pw", salt: String(fields[1])) == one)
    }
}
