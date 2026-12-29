# Native iOS screenshot capture

Capture the Stereo gallery from the native SwiftUI app with synthetic data. Use a disposable simulator and never point captures at shared development Firestore or a hosted API.

## Disposable synthetic session

Run `npm run qa:synthetic` from the active checkout. The command stages a private copy of the iOS project with an inert Firebase plist, builds with `BRAD_OS_SYNTHETIC_QA=YES`, creates a disposable simulator, and launches the app with repository-contained synthetic data. This gallery used iPhone 18 Pro on iOS 27.3.

The session uses isolated loopback endpoints for the fixture API and telemetry. The app also uses `SyntheticFixtureURLProtocol` and `SyntheticFixtureStore` for deterministic requests, so captures do not require seeded Firestore data or external services. Keep the command running while capturing, then press Ctrl-C to retire the simulator. Alternatively, shut down and delete only the simulator UDID printed by the command.

## Prepare the UI test build

Keep the capture harness in a temporary UI test target in the staged project only. Before the UI tests, regenerate the staged project and rebuild both the staged QA app and that target for the disposable simulator with `BRAD_OS_SYNTHETIC_QA=YES` and ad-hoc signing using `CODE_SIGNING_ALLOWED=YES`, `CODE_SIGN_IDENTITY=-`, `CODE_SIGNING_REQUIRED=NO`, and `DEVELOPMENT_TEAM=""`.

Run the UI tests on that simulator using only the session's isolated loopback endpoints for `BRAD_OS_API_URL` and `BRAD_OS_OTEL_BASE_URL`. Set `BRAD_OS_SKIP_SYSTEM_PROMPTS=1` and `BRAD_OS_FORCE_MEAL_PLAN_REFRESH=1` in the UI test launch environment. The forced refresh prevents a saved meal draft from replacing the editable synthetic plan.

All six captures come from the normally functioning native simulator build. They do not represent a physical device or verify actual notification delivery.

## Capture the gallery

Use a native XCUITest against the installed app to navigate the real UI and export `XCTAttachment(screenshot:)` captures. Wait for each screen to show loaded synthetic content before capturing.

Capture the following six Stereo screens.

1. **Today** shows the landing dashboard with the synthetic in-progress workout and Recovery unavailable.
2. **Health** shows the Health tab with its loaded activity and metric surfaces.
3. **Meals** shows the **Dinner** tab selected in the editable meal plan.
4. **Profile** shows the Profile tab.
5. **Lifting** shows the synthetic workout with editable Bench Press set fields.
6. **Rest** logs a pending Bench Press set to start the existing 12-second rest timer, then taps the compact Rest Timer bar to expand the countdown overlay and capture it while active.

## Normalize and publish

Scale each exported capture to 1200 px high while preserving aspect ratio.

```sh
sips -Z 1200 raw.png --out docs/screenshots/stereo/<name>.png
```

Use the filenames `today.png`, `health.png`, `meals.png`, `profile.png`, `lifting.png`, and `rest.png` in `docs/screenshots/stereo/`.

## Optional seeded-loopback alternative

`docs/screenshots/fixtures.json` remains available for optional fixture-specific setup in a disposable `synthetic-*` loopback `qa:start` session. See [iOS Build and Run](ios-build-and-run.md) for session setup. It is not required for the in-app `SyntheticFixtureURLProtocol` capture flow above.
