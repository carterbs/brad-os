# iPhone UX performance

BradOS records these milestones for a cold process launch into Today. Timings
start at the beginning of `BradOSApp.init` and use a monotonic clock. SwiftUI
reports when content is ready for presentation. Use a system launch metric to
measure the earlier process startup and first frame.

| Milestone | OpenTelemetry metric | What counts |
| --- | --- | --- |
| Navigation usable | `brad.ios.ux.launch.usable` | The main tab interface is mounted and the scene is active. |
| First data | `brad.ios.ux.today.first_data` | The first real content appears, such as a workout row, meal, or recovery data. Cached content counts when it is shown. |
| Last data | `brad.ios.ux.today.last_data` | The last Today data source to first populate during this launch. A section that renders empty contributes no data point. |
| Today settled | `brad.ios.ux.today.settled` | Recovery, workouts and activities, training, meals, and vacation have reached their initial results. |

Data milestones cover content laid out in the Today scroll view, including
sections below the fold. The last-data timestamp is captured when content
arrives and published when Today settles. A successful empty launch emits
settled without first- or last-data samples. An observed error, unavailable
ride calendar, or navigation away is represented by a separate
`brados.outcome` on settled. Leaving early discards the unfinished last-data
sample. Restored workout and deep-link launches have their own paths and are
outside the Today benchmark.

## Regression check

The `Today launch budgets` GitHub check uses the synthetic app, an iPhone 17 Pro
simulator, and iOS 26.5. It warms the simulator once and records seven fresh app
processes sequentially. It checks the median and the slowest sample against the
versioned millisecond budgets. The test requires all four successful milestones,
checks their ordering where applicable, and opens Meals and returns to Today
through the real tab buttons. No accounts or external APIs are required.

The initial limits leave headroom for hosted-runner variance. Gather several
runs on the same runner and OS before tightening. Put each tighter ceiling in
the budget file once the improvement repeats. Pull requests cannot raise or
remove an existing ceiling. Raw launches, durations and test failures are kept
in the workflow's `ios-ux-results` artifact. A hosted simulator image change
requires fresh calibration.

To run on a Mac with a booted disposable simulator, generate the project and
run the same test selection as the workflow:

```sh
xcodegen generate --spec ios/BradOS/project.yml
xcodebuild test -project ios/BradOS/BradOS.xcodeproj -scheme BradOSUX \
  -destination 'platform=iOS Simulator,id=<UDID>' -parallel-testing-enabled NO \
  -only-testing:BradOSTests/LaunchUXRecorderTests -only-testing:BradOSUXTests \
  BRAD_OS_SYNTHETIC_QA=YES CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=
```

## Production measurements

The four millisecond histograms use `service.name=brad-os-ios` and the existing
OTLP export. Deploy the API intake allowlist before distributing the iPhone
build so the API accepts the new histograms. Compare p50 and p95 alongside
sample count by app version. View
successful settled launches and errors, unavailable data, and cancellations
separately. Simulator samples measure regression under repeatable fixtures.
Phone samples capture network, Firebase, HealthKit, and device behavior.

Add these journeys in order after collecting a launch baseline:

| Journey | Measure |
| --- | --- |
| Warm resume | Time from foreground to usable cached content and time until refreshed data is visible. |
| Lifting | Open workout to usable sets, then log set to visible confirmation and persistence. |
| Health and Meals | Tab tap to first content and completion of required sections. |
| Scrolling and interactions | Scroll hitches per second on Today and Health, and tap-to-visible-feedback for frequent actions. |
| Unreliable connectivity | Time to usable cached data or a clear offline state, and recovery after connectivity returns. |

Keep a release-device run of those journeys alongside the CI results. Use skip,
failure, and interruption counts with the duration distributions so short
failed attempts do not make releases look faster.
