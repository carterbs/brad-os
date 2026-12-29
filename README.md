# brad-os

A personal operating system for tracking wellness and fitness. Built as a learning project that I actually use daily. Currently focused on workouts, stretching, meditation, and meal planning—will expand as needed.

## Design

The iPhone app uses the Stereo light visual system with a cool flat canvas, restrained inset surfaces, Avenir Next typography, text-only navigation, and a small orange selection marker. See the [Stereo visual system](docs/design/stereo.md) and [design tokens](docs/design/stereo.tokens.json).

<p align="center">
  <img src="docs/screenshots/stereo/today.png" width="30%" alt="Today with a synthetic workout and Recovery unavailable" />
  <img src="docs/screenshots/stereo/health.png" width="30%" alt="Health activities and metrics" />
  <img src="docs/screenshots/stereo/meals.png" width="30%" alt="Editable Dinner meal plan" />
</p>
<p align="center">
  <img src="docs/screenshots/stereo/profile.png" width="30%" alt="Profile" />
  <img src="docs/screenshots/stereo/lifting.png" width="30%" alt="Editable Bench Press sets in a synthetic lifting workout" />
  <img src="docs/screenshots/stereo/rest.png" width="30%" alt="Expanded rest countdown" />
</p>

Captured in the iOS Simulator with synthetic data. See the [screenshot capture guide](docs/guides/ios-screenshot-capture.md) for repeatable setup.

## Features

### 🍽️ Meal Planning
- Weekly meal plans with breakfast, lunch, and dinner
- Generate grocery lists from meal plans
- Home screen widget showing today's meals at a glance
- Disk cache with App Group sharing for instant widget updates

### 🏋️ Weightlifting
- 6-week mesocycle training with automatic progression
- Track warmup sets and working sets
- Real-time workout tracking with rest timers

### 🧘 Guided Stretching
- Target specific body regions (neck, shoulders, back, hip flexors, glutes, hamstrings, quads, calves)
- Customizable duration per region (1-2 minutes)
- Session timer with progress tracking
- Optional Spotify playlist integration

### 🧠 Meditation
- Configurable meditation timer
- Simple, distraction-free interface
- Session history tracking

### 📅 Activity Dashboard
- Today view showing current meal plan and active workouts
- Unified calendar of all activities
- Quick access to all wellness features
- Activity history and streaks

## Architecture

```text
brad-os/
├── ios/BradOS/          # Native SwiftUI iOS app (XcodeGen project)
│   ├── BradOS/          # Main app target
│   ├── BradOSCore/      # Shared framework (models, services)
│   ├── BradOSWatch/     # watchOS companion
│   ├── BradOSWidget/    # Home screen widgets
│   └── project.yml      # XcodeGen spec
├── packages/functions/  # Unified Express API: Cloud Run + standalone local runtime
│   └── src/
│       ├── handlers/    # Express route handlers
│       ├── schemas/     # Zod validation schemas
│       ├── types/       # Shared TypeScript types
│       └── services/    # Business logic
├── docs/                # Conventions, architecture maps, guides
└── scripts/             # Dev tooling (validate, QA, deploy, lint)
```

- **iOS App** — SwiftUI app with shared APIClient, App Check auth, and HealthKit integration
- **Cloud Run API** — One scale-to-zero Express service serves `/api/dev` and `/api/prod`, backed by Firestore
- **Production Routing** — Firebase Hosting sends `/api/**` to Cloud Run; no Firebase Functions are deployed
- **Local QA** — The same Express service runs on loopback and uses the real `dev_*` Firestore namespace; automated integration tests use only the Firestore emulator

## Development

Choose the path that matches what you need to verify:

- **Fast repository validation:** `npm run validate:quick` runs typechecking and linting for quick feedback while editing.
- **Full repository validation:** `npm run validate` runs typechecking, linting, tests, and architecture checks.
- **Credential-free API integration tests:** `npm run test:integration:emulator` runs the standalone API against a fresh, disposable Firestore emulator without accessing shared development data. See [Codex Cloud setup](docs/guides/codex-cloud-setup.md) for the credential-free environment and setup steps.
- **Interactive iOS QA:** On macOS with Xcode and authorized Google credentials, `npm run qa:start` starts the simulator, loopback API, and OTel collector, then builds and launches the app. The API reads and writes shared `dev_*` Firestore collections, so QA data is visible to other local QA sessions. See [Local Dev Quickstart](docs/guides/local-dev-quickstart.md) and [iOS Build and Run](docs/guides/ios-build-and-run.md) before starting.

For a full local bootstrap, start with the [Local Dev Quickstart](docs/guides/local-dev-quickstart.md). Install dependencies with `npm install`; useful additional commands include `npm run build`, `npm run test:integration:container`, `npm run typecheck`, `npm run lint`, `npm run lint:cleanup:ts-eslint:list`, and `npm run test`.

## iOS App

See **[iOS Build and Run](docs/guides/ios-build-and-run.md)** for the full guide.

```bash
# Generate Xcode project from project.yml
cd ios/BradOS && xcodegen generate && cd ../..

# Build for simulator
xcodebuild -project ios/BradOS/BradOS.xcodeproj \
  -scheme BradOS \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -derivedDataPath ~/.cache/brad-os-derived-data \
  -skipPackagePluginValidation \
  build

# Install and launch
xcrun simctl install booted ~/.cache/brad-os-derived-data/Build/Products/Debug-iphonesimulator/BradOS.app
xcrun simctl launch booted com.bradcarter.brad-os
```
