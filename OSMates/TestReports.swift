#if DEBUG
    import Foundation
    import OSMatesDomain
    import OSMatesReports

    // ReportsUITests' osmates.com: the TestReportsFolder default names a folder whose `posted/` takes each report and
    // whose `Reports/` is the outbox, and the switches live in the defaults suite `com.osmates.tests.<folder's name>`,
    // so no test touches the person's, even one killed before its tear-down; TestReportsAccepts names the kinds the
    // discovery gives, or `none` for a 404. The first round starts at once (ADR-0126).
    enum TestReports {
        static let folderKey = "TestReportsFolder"
        static let acceptsKey = "TestReportsAccepts"

        private static var folder: URL? {
            UserDefaults.standard.string(forKey: folderKey).map { URL(filePath: $0, directoryHint: .isDirectory) }
        }

        static var switchesSuite: String? {
            folder.map { "com.osmates.tests.\($0.lastPathComponent)" }
        }

        static var current: (transport: FolderReportTransport, outbox: FileReportOutbox)? {
            guard let folder else { return nil }
            let accepts = UserDefaults.standard.string(forKey: acceptsKey) ?? "crash,hang,usage"
            let kinds =
                accepts == "none"
                ? nil : Set(accepts.split(separator: ",").compactMap { ReportKind(rawValue: String($0)) })
            return (
                FolderReportTransport(folder: folder.appending(path: "posted"), accepts: kinds),
                FileReportOutbox(folder: folder.appending(path: "Reports"))
            )
        }
    }
#endif
