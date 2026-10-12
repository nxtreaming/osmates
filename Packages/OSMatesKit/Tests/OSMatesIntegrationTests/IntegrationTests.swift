import Testing

/// End-to-end tests against a signed build and real virtual machines. The suites share one registered
/// `osmatesd`, so they run one at a time.
@Suite(.serialized, .requiresIntegrationEnvironment, .registeredDaemon, .keepsFailedMachines)
struct IntegrationTests {}
