import OSMatesDomain

// The person's time zone, locale and keyboard layouts, read in osmatesd, their LaunchAgent, when a Windows creation
// begins or its file is inspected (ADR-0115).
public protocol HostLocaleSource: Sendable {
    func current() async -> HostLocale
}
