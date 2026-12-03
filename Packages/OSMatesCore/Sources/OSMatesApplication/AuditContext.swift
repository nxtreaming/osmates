import OSMatesDomain

public enum AuditContext {
    // Set by `osmates mcp` while it answers a JSON-RPC request; the XPC client sends it with each request.
    @TaskLocal public static var tool: AuditToolCall?
    // Set by the app while one of its App Intents runs; the XPC client sends it with each request (ADR-0180).
    @TaskLocal public static var origin: AuditOrigin?
    // Set by osmatesd's router while it serves a request; JobQueue keeps it with the job it starts.
    @TaskLocal public static var ticket: AuditTicket?
    // The trail seq of the osmatesd request this worker call serves; trajectory inputs name it.
    @TaskLocal public static var seq: UInt64?
}
