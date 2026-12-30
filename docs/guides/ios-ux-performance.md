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

## Run the benchmark on a Mac

With Xcode, XcodeGen, and the iOS 27.3 simulator runtime installed, run from the repository root:

```sh
npm run test:ios:ux
```

The command defaults to the iPhone 18 Pro simulator on iOS 27.3. To use another
installed simulator, set `BRAD_OS_UX_DESTINATION` to its Xcode destination:

```sh
BRAD_OS_UX_DESTINATION='platform=iOS Simulator,id=<UDID>' npm run test:ios:ux
```

The test warms the simulator once, records seven fresh app processes sequentially,
and compares the median and the slowest sample against the versioned millisecond
budgets in `ios/BradOS/BradOSUXTests/LaunchUXBudgets.json`. It requires all four
successful milestones and opens Meals and returns to Today through the real tab
buttons. All responses come from synthetic fixtures.

One run on an iPhone 18 Pro simulator with iOS 27.3 measured medians of 955 ms
to usable navigation, 1,001 ms to first data, and 1,084 ms to last data and
settlement. Compare repeated runs on the same Mac, OS, and simulator. Tighten the
budget file when faster timings repeat. Each run prints the timings and keeps
per-launch results in Xcode's result bundle.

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

Keep a release-device run of those journeys alongside the local benchmark results. Use skip,
failure, and interruption counts with the duration distributions so short
failed attempts do not make releases look faster.
