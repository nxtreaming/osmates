import Foundation

// CTAP 2.1, 8.2: the status byte a response starts with. An error ends a command with this byte alone.
public enum CTAPStatus: UInt8, Error, Sendable, CaseIterable {
    case ok = 0x00
    case invalidCommand = 0x01
    case invalidParameter = 0x02
    case invalidLength = 0x03
    case cborUnexpectedType = 0x11
    case invalidCBOR = 0x12
    case missingParameter = 0x14
    case limitExceeded = 0x15
    case credentialExcluded = 0x19
    case unsupportedAlgorithm = 0x26
    case operationDenied = 0x27
    case keyStoreFull = 0x28
    case unsupportedOption = 0x2B
    case invalidOption = 0x2C
    case keepaliveCancel = 0x2D
    case noCredentials = 0x2E
    case userActionTimeout = 0x2F
    case notAllowed = 0x30
    case pinBlocked = 0x32
    case pinAuthInvalid = 0x33
    case pinNotSet = 0x35
    case puatRequired = 0x36
    case requestTooLarge = 0x39
    case uvBlocked = 0x3C
    case invalidSubcommand = 0x3E
    case uvInvalid = 0x3F
    case unauthorizedPermission = 0x40
    case other = 0x7F
}

// CTAP 2.1, 6 and 8.1: the commands this key implements.
enum CTAPCommand: UInt8 {
    case makeCredential = 0x01
    case getAssertion = 0x02
    case getInfo = 0x04
    case clientPIN = 0x06
    case reset = 0x07
    case getNextAssertion = 0x08
    case credentialManagement = 0x0A
    case selection = 0x0B
}
