import CMuslCrypt

// SHA-512-crypt (`$6$`) at its default 5000 rounds, by musl's implementation; macOS ships no tool that writes it.
public enum SHA512Crypt {
    static let alphabet = Array("./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")
    public static let saltLength = 16

    public static func hash(_ password: String) -> String {
        var generator = SystemRandomNumberGenerator()
        let salt = (0..<saltLength).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &generator)] }
        return hash(password, salt: String(salt))
    }

    // crypt(3) cuts a longer salt at 16 characters.
    public static func hash(_ password: String, salt: String) -> String {
        var output = [CChar](repeating: 0, count: 128)
        return output.withUnsafeMutableBufferPointer { buffer in
            String(cString: __crypt_sha512(password, "$6$\(salt)$", buffer.baseAddress))
        }
    }
}
