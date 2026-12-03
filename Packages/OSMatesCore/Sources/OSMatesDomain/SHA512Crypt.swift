import CMuslCrypt

// SHA-512-crypt (`$6$`), by musl's implementation; macOS ships no tool that writes it.
public enum SHA512Crypt {
    static let alphabet = Array("./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")
    public static let saltLength = 16
    // musl hashes no longer key, and answers "*" to one.
    public static let maximumPasswordBytes = 256

    public static func hash(_ password: String, rounds: Int? = nil) -> String {
        var generator = SystemRandomNumberGenerator()
        let salt = (0..<saltLength).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &generator)] }
        return hash(password, salt: String(salt), rounds: rounds)
    }

    // crypt(3) cuts a longer salt at 16 characters. Without rounds the hash has the scheme's default 5000 and names
    // none.
    public static func hash(_ password: String, salt: String, rounds: Int? = nil) -> String {
        let setting = rounds.map { "$6$rounds=\($0)$\(salt)$" } ?? "$6$\(salt)$"
        var output = [CChar](repeating: 0, count: 128)
        return output.withUnsafeMutableBufferPointer { buffer in
            String(cString: __crypt_sha512(password, setting, buffer.baseAddress))
        }
    }
}

// A Linux account's password (ADR-0215): hashed on the Mac, carried by the seed or the answer disc until the guest has
// taken it, and never kept.
public enum LinuxPassword: Hashable, Sendable {
    case hash(String)
    // The account has the password it was given, which a seed written again leaves as it is.
    case kept

    // What cloud-init's documentation runs `mkpasswd --method=SHA-512` with.
    public static let rounds = 500_000

    public static func crypt(_ password: String) -> String {
        SHA512Crypt.hash(password, rounds: rounds)
    }

    public var cryptHash: String? {
        if case .hash(let hash) = self { hash } else { nil }
    }

    // Fedora's, CentOS's, openSUSE's and Arch's sshd take a password by default, openSUSE's through PAM's
    // keyboard-interactive too. sshd keeps the first value it reads, and each includes sshd_config.d first.
    public static let sshdSettingsPath = "/etc/ssh/sshd_config.d/10-osmates.conf"
    public static let sshdSettings = "PasswordAuthentication no\nKbdInteractiveAuthentication no\n"
}
