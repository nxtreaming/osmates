// The osmates.com issuer's Ed25519 public keys by kid, each RFC 8037's x. A new key ships in a release before the issuer
// signs with it; osmates-2 is the standby that takes over without a release if osmates-1 leaks (ADR-0095 point 4).
public enum IssuerKeys {
    public static let production = [
        "osmates-1": "pIbk8_FLSmpQCsPJMmCJEMdg6suKFx-Dz690_6WMOBs",
        "osmates-2": "Iqs3-RvKkd4QtjYyfIzK4EJwxg6iKU978eY4PoWHPj0",
    ]

    // Debug builds also trust RFC 8037 A.2's key, whose private half the RFC publishes, for the tests and the issuer's
    // sandbox; `make release` stops if a Release binary carries it.
    public static let trusted: [String: String] = {
        #if DEBUG
            production.merging(["test": "11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo"]) { production, _ in production }
        #else
            production
        #endif
    }()
}
