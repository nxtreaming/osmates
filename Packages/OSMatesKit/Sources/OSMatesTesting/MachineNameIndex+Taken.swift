import OSMatesDomain

extension MachineNameIndex {
    // Names a test holds as both a name and a host name, as machines made before names and host names differed.
    public init(taken names: some Sequence<String>) {
        self.init(names.map { Entry(.reserved, name: $0, hostName: $0) })
    }
}
