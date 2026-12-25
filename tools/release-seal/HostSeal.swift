import CryptoKit
import Foundation
import LocalAuthentication
import Security

enum KeyError: Error { case refused }

// Only the installed Mac helper calls Security.framework. Tests supply an in-memory store.
struct KeyStore {
    let read: ([String: Any]) -> (OSStatus, Data?)
    let insert: ([String: Any]) -> OSStatus

    func key(service: String, account: String, create: Bool) throws -> SymmetricKey {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
        var lookup = query
        lookup[kSecReturnData as String] = true
        let context = LAContext()
        context.interactionNotAllowed = true
        lookup[kSecUseAuthenticationContext as String] = context
        let (status, data) = read(lookup)
        if status == errSecItemNotFound && create {
            var item = query
            item[kSecValueData as String] = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard insert(item) == errSecSuccess else { throw KeyError.refused }
            return try key(service: service, account: account, create: false)
        }
        guard status == errSecSuccess, let data, data.count == 32 else { throw KeyError.refused }
        return SymmetricKey(data: data)
    }
}

func process(_ args: [String], input: Data, environment: [String: String], store: KeyStore) throws -> Data {
    guard let service = environment["RELEASE_KEYCHAIN_SERVICE"], !service.isEmpty,
          let account = environment["RELEASE_KEYCHAIN_ACCOUNT"], !account.isEmpty,
          let context = environment["RELEASE_KEY_CONTEXT"], !context.isEmpty,
          (args.count == 3 && args[0] == "seal") || (args.count == 4 && args[0] == "open"),
          ["signing", "testflight"].contains(args[1]),
          args[2].utf8.count == 10,
          args[2].range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
          (1...2048).contains(input.count) else { throw KeyError.refused }

    let aad = Data((context + "/" + args[1] + "/" + args[2]).utf8)
    if args[0] == "seal" {
        _ = try P256.Signing.PrivateKey(pemRepresentation: String(decoding: input, as: UTF8.self))
        let key = try store.key(service: service, account: account, create: true)
        let box = try AES.GCM.seal(input, using: key, authenticating: aad)
        guard let combined = box.combined,
              try AES.GCM.open(box, using: key, authenticating: aad) == input else { throw KeyError.refused }
        return combined
    }
    let key = try store.key(service: service, account: account, create: false)
    let data = try AES.GCM.open(AES.GCM.SealedBox(combined: input), using: key, authenticating: aad)
    let dir = URL(fileURLWithPath: args[3], isDirectory: true)
    var info = stat()
    guard lstat(dir.path, &info) == 0, info.st_uid == getuid(),
          (info.st_mode & 0o170777) == 0o040700 else { throw KeyError.refused }
    let path = dir.appendingPathComponent("AuthKey_" + args[2] + ".p8").path
    let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw KeyError.refused }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try file.write(contentsOf: data)
    try file.close()
    return Data()
}
