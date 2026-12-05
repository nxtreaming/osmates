import ArgumentParser

// What a command's <machine> takes: an identifier, a host name or a name, quoted when it has spaces (ADR-0235).
extension MachineArgument {
    static let help: ArgumentHelp = "The machine's name, host name or identifier."
}
