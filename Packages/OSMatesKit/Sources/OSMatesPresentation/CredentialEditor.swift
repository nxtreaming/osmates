import Foundation
import OSMatesApplication
import OSMatesDomain

// The value is not here: the sheet's secure field holds it until osmatesd has it (ADR-0160 point 2).
public struct CredentialEditor: Hashable, Sendable {
    public enum Place: String, CaseIterable, Hashable, Sendable {
        case header, basic, query
    }

    public struct Use: Identifiable, Hashable, Sendable {
        public let id: UUID
        public var host: String
        public var place: Place
        public var field: String
        // Empty is none.
        public var prefix: String
        public var parameter: String

        public init(
            host: String = "", place: Place = .header, field: String = "Authorization", prefix: String = "Bearer ",
            parameter: String = ""
        ) {
            id = UUID()
            self.host = host
            self.place = place
            self.field = field
            self.prefix = prefix
            self.parameter = parameter
        }

        init(_ use: CredentialUse) {
            switch use.place {
            case .header(let field, let prefix):
                self.init(host: use.host.description, place: .header, field: field, prefix: prefix ?? "")
            case .basic:
                self.init(host: use.host.description, place: .basic)
            case .query(let parameter):
                self.init(host: use.host.description, place: .query, parameter: parameter)
            }
        }

        public func use() throws(CredentialError) -> CredentialUse {
            let host = try CredentialHost(parsing: host.trimmingCharacters(in: .whitespaces))
            let place: CredentialPlace =
                switch self.place {
                case .header: .header(field: field, prefix: prefix.isEmpty ? nil : prefix)
                case .basic: .basic
                case .query: .query(parameter: parameter)
                }
            try place.validate()
            return CredentialUse(host: host, place: place)
        }
    }

    public enum Field: Hashable, Sendable {
        case name
        case use(Use.ID)
        case variable
        case value
    }

    public let original: CredentialSummary?
    public var name: String
    public var uses: [Use]
    // Empty is none.
    public var variable: String
    // A change that keeps the hosts takes a value only when asked; one that changes them always does.
    public var replacesValue = false
    // osmatesd's refusal of the last save, with its actions (ADR-0104).
    public var problem: Explanation?

    public init() {
        original = nil
        name = ""
        uses = [Use()]
        variable = ""
    }

    public init(changing credential: CredentialSummary) {
        original = credential
        name = credential.name
        uses = credential.uses.map(Use.init)
        variable = credential.variable ?? ""
    }

    public var isNew: Bool {
        original == nil
    }

    public var canAddUse: Bool {
        uses.count < Credential.mostUses
    }

    public mutating func addUse() {
        guard canAddUse else { return }
        // A second host most often takes the value the way the first does.
        uses.append(
            uses.last.map { Use(place: $0.place, field: $0.field, prefix: $0.prefix, parameter: $0.parameter) } ?? Use()
        )
    }

    public mutating func removeUse(_ id: Use.ID) {
        guard uses.count > 1 else { return }
        uses.removeAll { $0.id == id }
    }

    public func parsedUses() throws(CredentialError) -> [CredentialUse] {
        var parsed: [CredentialUse] = []
        for use in uses {
            parsed.append(try use.use())
        }
        try Credential.validate(parsed)
        return parsed
    }

    // New hosts take the value again, so no one without it can point it elsewhere (ADR-0160 point 3).
    public var changesUses: Bool {
        guard let original else { return true }
        return (try? parsedUses()) != original.uses
    }

    public var takesValue: Bool {
        isNew || changesUses || replacesValue
    }

    // What a field shows under it once it has text; an empty field only keeps Save off.
    public func problem(of field: Field, value: String = "") -> CredentialError? {
        do throws(CredentialError) {
            switch field {
            case .name:
                guard isNew, !name.isEmpty else { return nil }
                try Credential.validateName(name)
            case .use(let id):
                guard let use = uses.first(where: { $0.id == id }), !use.host.isEmpty else { return nil }
                let parsed = try use.use()
                if uses.contains(where: { $0.id != id && (try? $0.use().host) == parsed.host }) {
                    throw CredentialError.repeatedHost(parsed.host.description)
                }
            case .variable:
                guard !variable.isEmpty else { return nil }
                try Credential.validateVariable(variable)
            case .value:
                guard takesValue, !value.isEmpty, let uses = try? parsedUses() else { return nil }
                try Credential.validateValue(Data(value.utf8), for: uses)
            }
        } catch {
            return error
        }
        return nil
    }

    // Save is on once the fields read and the change changes something; the value is checked as osmatesd checks it.
    public func canSave(value: String) -> Bool {
        if takesValue {
            guard !value.isEmpty, problem(of: .value, value: value) == nil else { return false }
        }
        if isNew {
            return (try? request()) != nil
        }
        return (try? change()) != nil
    }

    public func request() throws(CredentialError) -> CredentialRequest {
        try Credential.validateName(name)
        let request = CredentialRequest(name: name, uses: try parsedUses(), variable: variable.isEmpty ? nil : variable)
        if let variable = request.variable {
            try Credential.validateVariable(variable)
        }
        return request
    }

    public func change() throws(CredentialError) -> CredentialChange {
        guard let original else { throw .nothingToChange }
        var change = CredentialChange(value: takesValue)
        let variable = variable.isEmpty ? nil : variable
        if variable != original.variable {
            change.variable = variable.map(CredentialChange.Variable.set) ?? .remove
        }
        let uses = try parsedUses()
        if uses != original.uses {
            change.uses = uses
        }
        try change.validate()
        return change
    }
}

// Granting again renews the grant and keeps its placeholder (ADR-0160 point 4).
public struct CredentialGrantEditor: Hashable, Sendable {
    public enum Length: Hashable, Sendable, CaseIterable {
        case hour, eightHours, day, week, month, untilStop, always

        public var lifetime: CredentialLifetime {
            switch self {
            case .hour: .duration(seconds: 60 * 60)
            case .eightHours: .duration(seconds: 8 * 60 * 60)
            case .day: .standard
            case .week: .duration(seconds: 7 * 24 * 60 * 60)
            case .month: .duration(seconds: Int(CredentialExpiry.longest.components.seconds))
            case .untilStop: .untilStop
            case .always: .always
            }
        }
    }

    public var credential: CredentialID?
    public var machine: VirtualMachineID?
    public var length = Length.day
    public var includesClones = false
    public let fixesCredential: Bool
    public let fixesMachine: Bool
    public var problem: Explanation?

    public init(credential: CredentialID? = nil, machine: VirtualMachineID? = nil) {
        self.credential = credential
        self.machine = machine
        fixesCredential = credential != nil
        fixesMachine = machine != nil
    }

    // A grant made again keeps what it had; 24 Hours for one that had a time, which counts from the renewal.
    init(renewing grant: CredentialGrantSummary, of credential: CredentialID) {
        self.init(credential: credential, machine: grant.machineID)
        switch grant.expiry {
        case .at: length = .day
        case .machineStop: length = .untilStop
        case .never: length = .always
        }
        includesClones = grant.includesClones
    }

    public var canSave: Bool {
        credential != nil && machine != nil
    }
}
