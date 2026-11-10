import Foundation
import OSMatesDomain

// The browser at this Mac's tailnet name: passkeys are devices, each the person within a paired Mac's limits (ADR-0174).
extension RemoteSessions: RemotePasskeyService, RemotePasskeyHelperService {
    // MARK: - The person's

    public func invitePasskey() async throws -> PasskeyInvite {
        guard try currentSettings().tailnet else {
            throw ServiceError.remoteUnavailable("the browser at this Mac's tailnet name is off: turn it on first")
        }
        guard let site = tailnet.name else {
            let reason = if case .failed(let problem) = tailnet { problem.reason } else { "it isn't serving yet" }
            throw ServiceError.remoteUnavailable("the browser at this Mac's tailnet name can't be reached: \(reason)")
        }
        let at = now()
        invites = invites.filter { $0.value.expiresAt > at }
        let code = PasskeyInvite.makeCode()
        let invite = PasskeyInvite(
            link: PasskeyInvite.link(site, code: code), site: site,
            expiresAt: at.addingTimeInterval(TailnetListener.inviteLifetime))
        invites[RemoteTokenDigest(of: code)] = invite
        return invite
    }

    // MARK: - The helper's

    public func reportTailnet(_ state: TailnetState) async throws {
        guard try currentSettings().tailnet else { return }
        if state.name != tailnet.name {
            invites = [:]
        }
        tailnet = state
    }

    // A passkey the helper checked against its challenge; the link it came through goes once it is used, and a name or
    // key refused before that leaves it for another try.
    public func registerPasskey(_ registration: PasskeyRegistration) async throws -> DeviceReference {
        guard try currentSettings().tailnet, let site = tailnet.name, site == registration.site else {
            throw ServiceError.deviceNotAllowed("this Mac doesn't serve passkeys at \(registration.site) now")
        }
        guard let name = DeviceName.checked(registration.name) else {
            throw ServiceError.invalidInput(
                "A passkey's name is 1 to \(DeviceProtocol.maximumName) printable characters.")
        }
        guard (1...Passkey.maximumCredential).contains(registration.credential.count),
            WebAuthn.isES256Key(registration.publicKey)
        else { throw ServiceError.invalidInput("A passkey takes a P-256 key and a credential id.") }
        guard
            try !deviceBook().passkeys.contains(where: {
                $0.site == site && $0.credential == registration.credential
            })
        else { throw ServiceError.invalidInput("This passkey was added already.") }
        let at = now()
        let digest = RemoteTokenDigest(of: registration.code)
        guard PasskeyInvite.isCode(registration.code),
            let (key, invite) = invites.first(where: { $0.key.matches(digest) }).map({ ($0.key, $0.value) }),
            invite.site == site
        else {
            throw ServiceError.deviceNotAllowed("the link that adds a passkey was used already or isn't this Mac's")
        }
        invites[key] = nil
        guard invite.expiresAt > at else {
            throw ServiceError.deviceNotAllowed("the link that adds a passkey has expired: make a new one")
        }
        let passkey = Passkey(
            name: name, site: site, credential: registration.credential, publicKey: registration.publicKey,
            signCount: registration.signCount, addedAt: at, lastSeenAt: at)
        try changeDevices { $0.passkeys.append(passkey) }
        changed()
        return passkey.reference
    }

    public func passkeySignedIn(_ id: RemoteDeviceID, signCount: UInt32) async throws -> DeviceReference {
        let found = try passkey(id)
        guard WebAuthn.counts(from: found.signCount, to: signCount) else {
            throw ServiceError.deviceNotAllowed("its passkey's counter went back, as a copied passkey's does")
        }
        let at = Date(timeIntervalSince1970: now().timeIntervalSince1970.rounded(.down))
        try changeDevices { book in
            guard let index = book.passkeys.firstIndex(where: { $0.id == id }) else { return }
            book.passkeys[index].signCount = signCount
            book.passkeys[index].lastSeenAt = at
        }
        changed()
        return found.reference
    }

    // The newest subscriptions stay: a browser that subscribes again replaces its own.
    public func addPushSubscription(_ subscription: PushSubscription, for id: RemoteDeviceID) async throws {
        _ = try passkey(id)
        try changeDevices { book in
            guard let index = book.passkeys.firstIndex(where: { $0.id == id }) else { return }
            var subscriptions = book.passkeys[index].subscriptions.filter { $0.endpoint != subscription.endpoint }
            subscriptions.append(subscription)
            book.passkeys[index].subscriptions = Array(subscriptions.suffix(Passkey.maximumSubscriptions))
        }
        changed()
    }

    public func removePushSubscription(_ endpoint: String, for id: RemoteDeviceID) async throws {
        guard let index = try deviceBook().passkeys.firstIndex(where: { $0.id == id }),
            try deviceBook().passkeys[index].subscriptions.contains(where: { $0.endpoint == endpoint })
        else { return }
        try changeDevices { $0.passkeys[index].subscriptions.removeAll { $0.endpoint == endpoint } }
        changed()
    }

    // A passkey speaks only while the Tailnet listener is on, and only at the name it was made at.
    func passkey(_ id: RemoteDeviceID) throws -> Passkey {
        guard try currentSettings().tailnet else {
            throw ServiceError.remoteUnavailable("the browser at this Mac's tailnet name is off")
        }
        guard let passkey = try deviceBook().passkeys.first(where: { $0.id == id }) else {
            throw ServiceError.deviceNotAllowed("its passkey was removed from this Mac")
        }
        return passkey
    }
}
