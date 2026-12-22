You can catch unsupported XCTest APIs in seconds with this optional compiler check. Run inside your existing sandbox in the private directory containing your standalone Journey.swift, outside the checkout. This uses only the SDK. Never start host simulators or request more access.

```sh
dev="$(xcrun --sdk iphonesimulator --show-sdk-platform-path)/Developer"
xcrun --sdk iphonesimulator swiftc -typecheck -swift-version 5 -target arm64-apple-ios17.0-simulator -module-cache-path "$PWD/swift-cache" -F "$dev/Library/Frameworks" -I "$dev/usr/lib" Journey.swift
```

Fix test mistakes before calling factory-vm. For example, XCUIDevice.Button has no lock or sideButton on this SDK. Home exercises backgrounding only. State explicitly where lock or paired-device behavior could not be exercised. If the SDK or compiler is unavailable, go straight to the guest. This check never counts as QA. Run the required tests and inspect the simulator evidence in all cases.
