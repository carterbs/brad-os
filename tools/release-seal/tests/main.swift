// Run with synthetic keys only. Do not consult the login Keychain.
import Foundation
import CryptoKit
import Security

func mustFail(_ operation: () throws -> Void) {
    do { try operation(); fatalError("Expected refusal") } catch {}
}
let settings = [
    "RELEASE_KEYCHAIN_SERVICE": "example.service", "RELEASE_KEYCHAIN_ACCOUNT": "example",
    "RELEASE_KEY_CONTEXT": "example/v1"
]
let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
defer { try? FileManager.default.removeItem(at: root) }
let id = "TEST000001"
let input = Data(P256.Signing.PrivateKey().pemRepresentation.utf8)
var stored: Data?
var created = 0
let store = KeyStore(read: { _ in
    guard let stored else { return (errSecItemNotFound, nil) }
    return (errSecSuccess, stored)
}, insert: { item in
    stored = item[kSecValueData as String] as? Data
    created += 1
    return errSecSuccess
})
func run(_ args: [String], _ data: Data, _ env: [String:String] = settings,
         _ keys: KeyStore = store) throws -> Data {
    try process(args, input: data, environment: env, store: keys)
}
let seal = ["seal", "signing", id]
let openKey = ["open", "signing", id, root.path]
mustFail { _ = try run(openKey, input) }
precondition(created == 0)
for args in [[], ["bad","signing",id], ["seal","other",id], ["seal","testflight","../bad"]] {
    mustFail { _ = try run(args, input) }
}
mustFail { _ = try run(seal, input, [:]) }
mustFail { _ = try run(seal, Data("invalid".utf8)) }
let denied = KeyStore(read: { _ in (errSecAuthFailed,nil) }, insert: { _ in fatalError() })
mustFail { _ = try run(seal, input, settings, denied) }
let refused = KeyStore(read: { _ in (errSecItemNotFound,nil) }, insert: { _ in errSecAuthFailed })
mustFail { _ = try run(seal, input, settings, refused) }
let sealed = try run(seal, input)
precondition(created == 1 && sealed != input)
mustFail { _ = try run(["open","testflight",id,root.path], sealed) }
mustFail { _ = try run(["open","signing","TEST000002",root.path], sealed) }
mustFail { _ = try run(openKey, sealed.dropLast()) }
try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
mustFail { _ = try run(openKey, sealed) }
try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
let result = try run(openKey, sealed)
let path = root.appendingPathComponent("AuthKey_" + id + ".p8")
let saved = try Data(contentsOf: path)
let mode = try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? Int
precondition(result.isEmpty && saved == input && mode == 0o600)
mustFail { _ = try run(openKey, sealed) }
print("Synthetic Keychain and file checks passed")
