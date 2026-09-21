import Foundation
import Security

// Adds the signed iCloudy bundles to the access list of every credential iCloudy keeps in the login Keychain.
//
// Why this exists: in the classic Keychain each item carries its own list of applications allowed to decrypt it.
// Items written by an earlier ad hoc build list a signature that no longer exists, so macOS asks for permission
// again on every launch — once to read the credential and once more when the token is refreshed and written back.
// The dialog's "Permitir" only covers that single access; "Permitir siempre" is what adds the app to the list.
// This script does the same thing in one pass, for every item at once, and reports what was already fine.
//
//   swift scripts/repair-keychain-access.swift --check    only report, change nothing
//   swift scripts/repair-keychain-access.swift            add the bundles that are missing
//
// Changing an access list is itself a protected operation, so macOS asks for the login Keychain password once per
// item repaired. Nothing is decrypted, moved or rewritten: the stored tokens are never read by this script.

let service = "dev.icloudy.credentials"
let arguments = Array(CommandLine.arguments.dropFirst())
let checkOnly = arguments.contains("--check")
let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let explicitBundles = arguments.filter { !$0.hasPrefix("--") }
let candidates = explicitBundles.isEmpty
    ? ["dist/iCloudy.app", "dist/debug/iCloudy.app"].map { root.appendingPathComponent($0).path }
    : explicitBundles.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
let bundles = candidates.filter { FileManager.default.fileExists(atPath: $0) }
guard !bundles.isEmpty else {
    print("No hay ningún paquete que autorizar. Compila primero con: bash scripts/build-app.sh")
    exit(1)
}
print("Paquetes a autorizar:"); bundles.forEach { print("  \($0)") }

let query: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: service,
    kSecMatchLimit as String: kSecMatchLimitAll,
    kSecReturnAttributes as String: true,
    kSecReturnRef as String: true,
]
var found: CFTypeRef?
let status = SecItemCopyMatching(query as CFDictionary, &found)
if status == errSecItemNotFound {
    print("No hay credenciales de iCloudy en el Llavero: no hay nada que reparar.")
    exit(0)
}
guard status == errSecSuccess, let items = found as? [[String: Any]] else {
    print("No se pudo consultar el Llavero (\(status))."); exit(1)
}

// The classic Keychain access lists have no replacement: the modern API decides access by team identifier, which
// needs an Apple developer account (docs/OAUTH.md explains why iCloudy cannot use it). Marking these helpers as
// deprecated for the same version silences the warning inside them without hiding it anywhere else.
/// The path each trusted application entry points at, so an entry is never added twice.
@available(macOS, deprecated: 10.10, message: "Las listas de acceso del Llavero clásico no tienen equivalente moderno.")
func paths(of applications: CFArray?) -> [String]? {
    guard let applications = applications as? [SecTrustedApplication] else { return nil }
    return applications.compactMap { application in
        var data: CFData?
        guard SecTrustedApplicationCopyData(application, &data) == errSecSuccess, let data = data as Data? else { return nil }
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\0", with: "")
    }
}

@available(macOS, deprecated: 10.10, message: "Las listas de acceso del Llavero clásico no tienen equivalente moderno.")
func repair(_ items: [[String: Any]]) -> (repaired: Int, alreadyFine: Int, failures: Int) {
    var repaired = 0, alreadyFine = 0, failures = 0
    for item in items.sorted(by: { ($0[kSecAttrAccount as String] as? String ?? "") < ($1[kSecAttrAccount as String] as? String ?? "") }) {
        let account = item[kSecAttrAccount as String] as? String ?? "(sin nombre)"
        guard let reference = item[kSecValueRef as String] else { continue }
        let keychainItem = reference as! SecKeychainItem
        var access: SecAccess?
        guard SecKeychainItemCopyAccess(keychainItem, &access) == errSecSuccess, let access else {
            print("x \(account): no se pudo leer su lista de acceso."); failures += 1; continue
        }
        var list: CFArray?
        guard SecAccessCopyACLList(access, &list) == errSecSuccess, let acls = list as? [SecACL] else {
            print("x \(account): no se pudo leer su lista de acceso."); failures += 1; continue
        }
        var missing: [String] = []
        for acl in acls {
            var applications: CFArray?, description: CFString?
            var prompt = SecKeychainPromptSelector()
            guard SecACLCopyContents(acl, &applications, &description, &prompt) == errSecSuccess else { continue }
            // Only the list that grants decryption decides whether the app can read and rewrite the credential.
            let authorizations = (SecACLCopyAuthorizations(acl) as? [String]) ?? []
            guard authorizations.contains(kSecACLAuthorizationDecrypt as String) else { continue }
            // A list with no application restriction already lets iCloudy in; leaving it alone keeps it no wider.
            guard let current = paths(of: applications) else { continue }
            let absent = bundles.filter { !current.contains($0) }
            guard !absent.isEmpty else { continue }
            missing.append(contentsOf: absent)
            guard !checkOnly else { continue }
            var trusted = (applications as? [SecTrustedApplication]) ?? []
            for path in absent {
                var application: SecTrustedApplication?
                guard SecTrustedApplicationCreateFromPath(path, &application) == errSecSuccess, let application else { continue }
                trusted.append(application)
            }
            _ = SecACLSetContents(acl, trusted as CFArray, description ?? ("" as CFString), prompt)
        }
        if missing.isEmpty { print("ok \(account): ya autorizado."); alreadyFine += 1; continue }
        if checkOnly { print(".. \(account): faltan \(missing.count) paquete(s); preguntará al abrir la app."); repaired += 1; continue }
        let written = SecKeychainItemSetAccess(keychainItem, access)
        if written == errSecSuccess { print("ok \(account): autorizado."); repaired += 1 }
        else { print("x \(account): no se pudo guardar la lista de acceso (\(written))."); failures += 1 }
    }
    return (repaired, alreadyFine, failures)
}

let (repaired, alreadyFine, failures) = repair(items)
print("")
if checkOnly { print("Pendientes: \(repaired). Correctos: \(alreadyFine). Errores: \(failures).") }
else { print("Reparados: \(repaired). Ya correctos: \(alreadyFine). Errores: \(failures).") }
exit(failures == 0 ? 0 : 1)
