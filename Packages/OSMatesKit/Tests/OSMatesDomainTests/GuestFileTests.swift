import Testing

@testable import OSMatesDomain

@Suite struct GuestFileTests {
    @Test(arguments: ["/etc/hosts", "C:\\Users\\dat\\notes.txt", "c:/Users/dat/", "\\\\server\\share\\notes.txt"])
    func takesAbsolutePathsOfEitherSystem(_ path: String) throws {
        try GuestFile.validate(path: path)
    }

    // A drive without a root, or a root without a drive, is relative in Windows.
    @Test(arguments: ["notes.txt", "./notes.txt", "C:notes.txt", "\\Users\\dat", "1:/notes.txt"])
    func refusesRelativePaths(_ path: String) {
        #expect(throws: GuestRequestError.relativePath(path)) { try GuestFile.validate(path: path) }
    }

    @Test func splitsWindowsPathsOnEitherSlash() {
        #expect(GuestFile.lastComponent(of: "C:\\Users\\Public\\big.bin") == "big.bin")
        #expect(GuestFile.lastComponent(of: "C:/Users/Public\\big.bin") == "big.bin")
        #expect(GuestFile.lastComponent(of: "/var/log/a\\b") == "a\\b", "a POSIX name may hold a backslash")
        #expect(GuestFile.isFolder("C:\\Users\\Public\\"))
        #expect(GuestFile.isFolder("/home/dat/"))
        #expect(!GuestFile.isFolder("/home/dat\\"))
    }
}
