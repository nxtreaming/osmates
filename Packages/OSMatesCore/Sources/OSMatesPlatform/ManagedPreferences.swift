import CoreFoundation
import Foundation
import OSMatesApplication
import OSMatesDomain

// The managed preferences of the app's domain, which an organization's configuration profile sets with Apple's
// ManagedPreferences payload (com.apple.ManagedClient.preferences, Device Management) or a payload of the domain.
// Only a value CFPreferencesAppValueIsForced reports counts, as UserDefaults' objectIsForced(forKey:inDomain:) does:
// the person's own preferences in the domain set nothing. Every process of the person reads the same values
// (ADR-0195).
public struct ManagedPreferences: ManagedPolicySource {
    private let domain: String
    private let profile: URL?

    // `profile`: a Debug build's tests read that profile's file as if it were installed.
    public init(domain: String = ManagedKey.domain, profile: URL? = nil) {
        self.domain = domain
        self.profile = profile
    }

    public func managedPolicy() -> ManagedPolicy {
        guard let profile else { return ManagedPolicy(values: forcedValues()) }
        do {
            let data = try Data(contentsOf: profile)
            let contents = try PropertyListSerialization.propertyList(from: data, format: nil)
            return ManagedPolicy(values: try ManagedProfile.forcedValues(in: contents, domain: domain))
        } catch {
            return Self.closed("the test profile \(profile.path(percentEncoded: false)) can't be read: \(error)")
        }
    }

    // Read again each time: cfprefsd hands on a profile installed or removed since.
    public func forcedValues() -> [String: ManagedValue] {
        let application = domain as CFString
        CFPreferencesAppSynchronize(application)
        var values: [String: ManagedValue] = [:]
        for key in ManagedKey.allCases {
            let name = key.rawValue as CFString
            guard CFPreferencesAppValueIsForced(name, application),
                let value = CFPreferencesCopyAppValue(name, application)
            else { continue }
            values[key.rawValue] = ManagedValue(propertyList: value)
        }
        return values
    }

    // A profile that can't be read leaves nothing open, as a value of the wrong kind does.
    private static func closed(_ reason: String) -> ManagedPolicy {
        var policy = ManagedPolicy(
            shares: false, clipboard: false, dragAndDrop: false, remoteLocal: false, remoteNetwork: false,
            remoteTailnet: false, remoteCloudClients: false, requiredEgress: .blocked,
            problems: [
                ManagedProblem(key: .requiredEgress, reason: "reads as blocked, as every key is closed: \(reason)")
            ])
        policy.imageRepositories = []
        policy.otherMachineSources = false
        policy.imageSigningKeys = []
        return policy
    }
}
