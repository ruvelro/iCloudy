import Foundation

/// One `[name]` section of an rclone configuration file: the remote's name and its keys as written.
struct RcloneRemote: Equatable, Identifiable {
    let name: String
    var values: [String: String] = [:]
    var id: String { name }
    /// The backend, lowercased: `webdav`, `sftp`, `s3`, `drive`…
    var type: String { (values["type"] ?? "").lowercased() }
    /// A value that is present and not empty. rclone writes `key =` for options left blank.
    subscript(key: String) -> String? { values[key].flatMap { $0.isEmpty ? nil : $0 } }
    /// A boolean option the way Go's `strconv.ParseBool` reads it, which is how rclone does.
    func flag(_ key: String) -> Bool { ["1", "t", "true"].contains((values[key] ?? "").lowercased()) }
}

/// rclone's configuration file (`rclone.conf`).
///
/// The syntax is that of goconfig, the INI reader rclone uses, checked against `rclone config dump`: `#` and `;` start
/// a comment only at the beginning of a line; a value is the rest of the line, trimmed, with no inline comments; it
/// may be wrapped in backticks or in triple double quotes, which are removed, while single or double quotes are kept
/// as part of the value; a key repeated in a section keeps its last value, and a section that appears twice is one
/// section. A whole file can also be encrypted with a password (`rclone config encryption`), which iCloudy does not
/// read: that is a real cipher, unlike the obscuring of the passwords inside a plain file.
enum RcloneConfig {
    enum Failure: Error, LocalizedError, Equatable {
        case encrypted
        case empty
        var errorDescription: String? {
            switch self {
            case .encrypted:
                return L("Este rclone.conf está cifrado con una contraseña de configuración, y iCloudy no lo lee. Descífralo antes con «rclone config encryption remove», o exporta una copia sin cifrar con «rclone config show > copia.conf», e impórtala.")
            case .empty:
                return L("El archivo no contiene ningún remoto de rclone.")
            }
        }
    }

    /// The marker rclone puts before the ciphertext of an encrypted configuration.
    static let encryptedMarker = "RCLONE_ENCRYPT_V"

    /// `~/.config/rclone/rclone.conf` in the person's real home folder, not in the app's container: the sandbox
    /// moves `NSHomeDirectory()` there.
    static var defaultURL: URL {
        let home = getpwuid(getuid()).flatMap { $0.pointee.pw_dir.map { String(cString: $0) } } ?? NSHomeDirectory()
        return URL(fileURLWithPath: home).appendingPathComponent(".config/rclone/rclone.conf")
    }

    /// The remotes in file order. Throws for an encrypted file or one without a single section.
    static func parse(_ text: String) throws -> [RcloneRemote] {
        var remotes: [RcloneRemote] = []
        var current: Int?
        for raw in text.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("\u{FEFF}") { line.removeFirst() }
            if line.hasPrefix(encryptedMarker) { throw Failure.encrypted }
            guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix(";") else { continue }
            if line.hasPrefix("["), line.hasSuffix("]") {
                let name = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                if let index = remotes.firstIndex(where: { $0.name == name }) { current = index }
                else { remotes.append(RcloneRemote(name: name)); current = remotes.count - 1 }
                continue
            }
            // Keys outside any section belong to goconfig's DEFAULT section, which rclone never uses for remotes.
            guard let current, let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            remotes[current].values[key] = unquoted(line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces))
        }
        guard !remotes.isEmpty else { throw Failure.empty }
        return remotes
    }

    /// goconfig removes a pair of backticks or of triple double quotes, nothing else.
    static func unquoted(_ value: String) -> String {
        if value.count >= 2, value.hasPrefix("`"), value.hasSuffix("`") { return String(value.dropFirst().dropLast()) }
        if value.count >= 6, value.hasPrefix("\"\"\""), value.hasSuffix("\"\"\"") { return String(value.dropFirst(3).dropLast(3)) }
        return value
    }
}

/// rclone's "obscured" passwords: `rclone obscure` and `rclone reveal`.
///
/// This is obfuscation, not encryption. The text is AES-256-CTR under a key that is the same in every copy of rclone
/// and is published in its source (`fs/config/obscure`), with a random 16-byte IV in front, all in unpadded base64url.
/// It only keeps a password from being read over someone's shoulder; anyone with the file has the password, which
/// is why iCloudy can recover it without asking, and why the file deserves the same care as the passwords themselves.
enum RcloneObscure {
    enum Failure: Error, LocalizedError, Equatable {
        case notObscured
        var errorDescription: String? {
            L("La contraseña no está ofuscada como la deja rclone. Escríbela con «rclone obscure» o vuelve a configurarla con «rclone config».")
        }
    }

    /// rclone's fixed key, public by design.
    static let key: [UInt8] = [
        0x9c, 0x93, 0x5b, 0x48, 0x73, 0x0a, 0x55, 0x4d, 0x6b, 0xfd, 0x7c, 0x63, 0xc8, 0x86, 0xa9, 0x2b,
        0xd3, 0x90, 0x19, 0x8e, 0xb8, 0x12, 0x8a, 0xfb, 0xf4, 0xde, 0x16, 0x2b, 0x8b, 0x95, 0xf6, 0x38,
    ]

    /// The password inside an obscured value.
    static func reveal(_ obscured: String) throws -> String {
        var text = obscured.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        // rclone writes it without padding; a value it never wrote may carry padding of its own, which is not its form.
        guard !text.contains("=") else { throw Failure.notObscured }
        while text.count % 4 != 0 { text += "=" }
        guard let data = Data(base64Encoded: text), data.count >= 16 else { throw Failure.notObscured }
        let bytes = [UInt8](data)
        guard let plain = try? AESModes.ctr(Array(bytes[16...]), key: key, iv: Array(bytes[..<16])),
              let password = String(bytes: plain, encoding: .utf8) else { throw Failure.notObscured }
        return password
    }

    /// What `rclone obscure` writes for `password` with this IV. rclone draws the IV at random; it is a parameter here
    /// so that the result can be checked.
    static func obscure(_ password: String, iv: [UInt8]) throws -> String {
        let cipher = try AESModes.ctr([UInt8](password.utf8), key: key, iv: iv)
        return Data(iv + cipher).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
