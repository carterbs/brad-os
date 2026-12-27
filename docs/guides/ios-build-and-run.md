# iOS Build and Run Guide

For unattended synthetic verification use [Native tests on a locked Mac](locked-mac-qa.md).
For guest setup and internal distribution, see [Internal TestFlight and disposable Mac QA](internal-testflight-and-vm-qa.md).

## Default Workflow (Humans + Agents)

Use one command:

```bash
npm run qa:start
```

If you only need to regenerate the Xcode project and prepare the simulator, run:

```bash
npm run setup:ios-testing
npm run setup:ios-testing -- --skip-build # optional
```

This is the default local iOS path. It handles the simulator, standalone loopback API,
real `dev_*` Firestore data, OTel, build, and launch in one flow.

Optional stable session ID:

```bash
npm run qa:start -- --id alice
```

Stop when done:

```bash
npm run qa:stop
```

## Synthetic Offline QA

Run the isolated synthetic scenario with:

```bash
npm run qa:synthetic
```

This command stages a private copy of the iOS project with an inert
`GoogleService-Info.plist`, generates the Xcode project, and builds with
`BRAD_OS_SYNTHETIC_QA=YES`. It creates and boots a new iPhone simulator, installs
the app on that simulator's exact UDID, and launches it with a loopback-only fixture
API. It does not start the shared QA services or use Firestore. The fresh simulator
keeps its app data separate from other simulator devices. The command stays open
while you inspect the screens; press Ctrl-C to stop and delete the simulator it
created.

The launch summary prints the simulator UDID, fixture API URL, and artifact
directory. The artifact directory contains the staged project, derived data, and
per-command logs. It is created under the system temporary directory by default.
Set `BRAD_OS_SYNTHETIC_ARTIFACT_ROOT` to choose a different artifact parent
directory.

The deterministic fixture contains:

- An in-progress **Synthetic Upper** workout. Bench Press is **2 of 3** sets done;
  sets one and two are 10 reps at 135 lb and 8 reps at 135 lb, with set three
  pending at 10 reps and 135 lb.
- A finalized meal plan whose dinner changed from **Chickpea Curry** to
  **Lentil Tomato Pasta**. The fixture keeps the swap in the session history.
- Sparse health history: **42 ms HRV**, **61 bpm RHR**, and **406 minutes** of sleep
  on December 18, 2026.

To remove the simulator manually, use the UDID printed by the command:

```bash
xcrun simctl shutdown <UDID>
xcrun simctl delete <UDID>
```

The build is offline and skips Swift package updates. Before running it, the Mac
must already have Xcode and its command line tools, `xcodegen`, `rsync`, Cargo, an
available iOS Simulator runtime and iPhone device type, and the Swift package
checkouts required by `ios/BradOS/project.yml` in
`~/.cache/brad-os-derived-data/SourcePackages`. In particular, that cache must
include Firebase iOS SDK 11, OpenTelemetry Swift Core 2.3 or later within the
declared compatible version range, and SwiftLintPlugins 0.63.2 or later within
its declared compatible version range. The SwiftLint build plugin must be
validated by Xcode as usual. If a package or runtime is missing, the command
fails locally without fetching it.

## Advanced Session Controls

Use these only when you need finer control than `qa:start`:

```bash
# Start env only (no build/launch)
npm run advanced:qa:env:start -- --id alice

# Build and launch separately
npm run qa:build -- --id alice
npm run qa:launch -- --id alice

# Stop a specific session
npm run qa:stop -- --id alice
```

## Advanced: Manual Build and Run (Troubleshooting Only)

Only use this when debugging the QA harness itself.

```bash
cd ios/BradOS && xcodegen generate && cd ../..
xcodebuild -project ios/BradOS/BradOS.xcodeproj \
  -scheme BradOS \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -derivedDataPath ~/.cache/brad-os-derived-data \
  -skipPackagePluginValidation \
  build

xcrun simctl install booted ~/.cache/brad-os-derived-data/Build/Products/Debug-iphonesimulator/BradOS.app
xcrun simctl launch booted com.bradcarter.brad-os
```

## iOS Linting (SwiftLint)

SwiftLint runs as an SPM build tool plugin — it executes automatically during `xcodebuild build`. There is no separate lint command; a successful build means zero SwiftLint errors.

`npm run qa:start` already performs this build step.

For an explicit build-only check against an existing QA session:

```bash
npm run qa:build -- --id alice
```

## Exploratory Testing

Start with `npm run qa:start`, then use `/explore-ios` to run exploratory QA testing on the iOS app. This uses:

| Tool | Purpose |
|------|---------|
| `ui_describe_all` | Get accessibility tree |
| `ui_tap` | Tap at coordinates |
| `ui_swipe` | Swipe gestures |
| `ui_type` | Text input |
| `screenshot` | Capture visual state |
