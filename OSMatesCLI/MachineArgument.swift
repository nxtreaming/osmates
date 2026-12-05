import ArgumentParser
import OSMatesApplication

// What a command's <machine> takes: an identifier, a host name or a name, quoted when it has spaces (ADR-0235).
extension MachineArgument {
    static let help: ArgumentHelp = "The machine's name, host name or identifier."

    // A library machine's identifier, which the trail and recordings keep under every name it had; the text as typed
    // for a deleted machine, which they find by the names they recorded.
    static func recorded(_ reference: String?, in service: some VirtualMachineService) async -> String? {
        guard let reference else { return nil }
        return (try? await service.info(of: reference))?.status.id.description ?? reference
    }
}
