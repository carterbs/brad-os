Before spending a VM run, check the standalone test with `/Users/bradcarter/.local/share/brados-factory/live/bin/factory-vm --preflight Journey.swift`. No lease, checkout or VM needed. This prints guest settings and flags likely literal mismatches by line. Correct accidental mismatches. Dynamic URLs and intentional failure probes require your own judgment.

Each guest starts with an empty synthetic database and a running app. Prefer the app's dev API http://127.0.0.1:18221/api/dev. For direct Firestore fixtures use http://127.0.0.1:18223/v1/projects/demo-brad-factory/databases/(default)/documents with the actual dev_ collection, document fields and encoded types used by the repository. A successful seed alone is insufficient. Assert the app's GET response and expected data before navigating. Relaunch with guest settings after seeding if the app cached an empty state. Check for restored navigation before repeating taps. Attach the failure screen and include the failing step, response status or expected element in assertions.

This optional compiler check catches unsupported XCTest APIs in seconds. Run inside your sandbox in the private directory containing Journey.swift, outside the checkout. This uses only the SDK. Never start host simulators or request more access.

```sh
dev="$(xcrun --sdk iphonesimulator --show-sdk-platform-path)/Developer"
xcrun --sdk iphonesimulator swiftc -typecheck -swift-version 5 -target arm64-apple-ios17.0-simulator -module-cache-path "$PWD/swift-cache" -F "$dev/Library/Frameworks" -I "$dev/usr/lib" Journey.swift
```

Fix test mistakes before calling the guest. XCUIDevice.Button has no lock or sideButton on this SDK. Home exercises backgrounding only. State explicitly where lock or paired-device behavior could not be exercised. If the SDK or compiler is unavailable, go straight to the guest. Preflight never counts as QA. Run required tests and inspect simulator evidence in all cases.

For a Journey.swift-only retry within this turn, if the original guest wrote core.receipt and the task permits reuse, run `factory-vm Journey.swift NEW_EVIDENCE_DIR --brados-core --reuse-core ORIGINAL_EVIDENCE_DIR` using the supplied absolute binary path. Keep the original evidence. Changed inputs or lease force fresh core tests. The new guest still runs all requested UI and hosted tests. If core-reused-from.txt appears, report the original passing core result as reused and verify both source trees. Omit --reuse-core when fresh checks or independent workout completion request counts are required. No previous turn, other worker or release gate can rely on this shortcut.
