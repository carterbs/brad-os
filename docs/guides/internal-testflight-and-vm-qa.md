# Internal TestFlight and disposable Mac QA

Run testing and distribution on demand. A PR, push, tag, or simulator result does not start a distribution.

## Test a change in a disposable Mac VM

1. Use a fresh clone of an approved macOS guest with Xcode, an iOS runtime, XcodeGen, Node from `.nvmrc`, and the cached Swift package sources. Give the guest a clean checkout of the exact commit under test. Keep production credentials, personal data, and the host Keychain outside the guest.
2. Run `npm run qa:synthetic` inside the guest. It creates its own iPhone simulator and loopback fixture server and prints the simulator UDID and artifact directory. Press Ctrl-C to retire that simulator. For the hosted test suite, follow [Native tests on a locked Mac](locked-mac-qa.md).
3. Record the commit, runtime, actual interactions, and results. Copy out only the selected logs, screenshots, or XCResult needed for the review. Dispose of the guest clone when finished.

The Mac retains Tart, the stopped base VM, the offline kit, and the matching guest binary under `~/.local/share/brados-factory/live/private/vm`. Preserve those assets when removing the retired broker data. For a new VM pool, copy the base and kit into a separate directory and run a disposable clone with guest networking and clipboard sharing disabled. The [broker, client, and guest implementation](https://github.com/carterbs/brad-os/tree/3fac518db77660a13124b8b57a2ee79ee4d82574/tools/dev-cli/src/factory/vm) is available in Git history. The historical VM client requires a broker-issued lease. The guest-local workflow above uses the ordinary QA command directly.

## Deliver an internal TestFlight build

1. Choose a reviewed commit on protected `main` with successful CI for that exact commit. Use a clean checkout on the trusted signing Mac. Stage the production Firebase configuration from its approved local location and generate the Xcode project with `xcodegen generate` in `ios/BradOS`.
2. Check BradOS in App Store Connect for the highest uploaded iOS version, including builds still processing. Increment the patch component for each new TestFlight deployment and start that version at build `1`. For example, after `1.0.0` the next release is `1.0.1 (1)`, followed by `1.0.2 (1)`. Use a higher major or minor version when explicitly requested.
3. Use the `BradOS` scheme and Release archive with device signing. Pass `MARKETING_VERSION="$release_version" CURRENT_PROJECT_VERSION=1` to `xcodebuild archive`, with `release_version` set to the version chosen in step 2. These settings apply to the iPhone app, embedded Watch app, and widget.
4. In Xcode Organizer, export the archive for internal testing only and turn off **Manage version and build number**. For a command-line Xcode export, set `testFlightInternalTestingOnly` to true and `manageAppVersionAndBuildNumber` to false in the export options plist. Verify the signed IPA locally with the chosen release version and build `1`:

   ```bash
   cargo run --locked -p dev-cli --bin verify-testflight-ipa -- /path/to/BradOS.ipa com.bradcarter.brad-os "$release_version" 1
   ```
5. Upload to App Store Connect and confirm processing and the intended internal group’s build. Record the source SHA, app version, build number, archive, and delivery result. If the upload outcome is unclear, check App Store Connect for the exact version and build before retrying. If Apple accepted it, continue tracking that build. If Apple confirms it never received it, retry the same IPA.

The existing private signing assets and receipts on the release Mac are retained. The [previous archive, signature checks, and upload implementation](https://github.com/carterbs/brad-os/tree/3fac518db77660a13124b8b57a2ee79ee4d82574/tools/dev-cli/src/factory/promotion) is available in Git history. The standalone [Keychain helper](../../tools/release-seal/main.swift) is still in the repository for trusted hosts that use sealed signing or upload keys. The retired timer and its certified-candidate configuration are historical.
