import Foundation
import Security

let keychain = KeyStore(read: { query in
    var value: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &value)
    return (status, value as? Data)
}, insert: { SecItemAdd($0 as CFDictionary, nil) })

do {
    let result = try process(Array(CommandLine.arguments.dropFirst()),
                             input: FileHandle.standardInput.readDataToEndOfFile(),
                             environment: ProcessInfo.processInfo.environment, store: keychain)
    FileHandle.standardOutput.write(result)
} catch {
    fputs("Host Keychain or authenticated release payload unavailable\n", stderr)
    exit(1)
}
