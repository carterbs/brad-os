# Native tests on a locked Mac

Use an isolated checkout at the reviewed SHA, a disposable simulator, synthetic Firebase configuration and a loopback fixture or disposable emulator. Keep the screen locked. Never use shared dev data, reset other devices, change plugin trust or disable checks. The usual `qa:start` uses shared data and is unsuitable here.

## Check readiness

Choose an installed runtime with `xcrun simctl list runtimes`. These examples use Xcode 26.6 and iOS 26.2. Run each step only after the previous step succeeds.

```bash
udid=$(xcrun simctl create "BradOS QA $(uuidgen)" com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro com.apple.CoreSimulator.SimRuntime.iOS-26-2)
xcrun simctl bootstatus "$udid" -b
xcrun simctl list devices | grep -F "$udid"
```

Require a completed migration and a Booted device. A list entry alone can appear during migration. A shutdown can also make a waiting bootstatus return Finished. If CoreLocationMigrator stops progressing, save the boot log and shut down only this disposable UDID. Create a fresh device on another supported runtime when acceptance permits it. Record the actual runtime. A substitute cannot satisfy an explicit runtime requirement.

## Run the hosted suite

Generate the Xcode project and build for testing with the BradOS scheme at the reviewed SHA. Keep normal SwiftLint plugin validation. Use the resulting BradOS xctestrun in its build products directory. In a sibling copy named synthetic.xctestrun set the BradOSTests target's EnvironmentVariables for BRAD_OS_API_URL and BRAD_OS_OTEL_BASE_URL to isolated loopback endpoints and BRAD_OS_SKIP_SYSTEM_PROMPTS to 1. Preserve the entire test selection. From the products directory, save the result to a fresh path.

```bash
xcodebuild test-without-building -xctestrun synthetic.xctestrun \
  -destination "platform=iOS Simulator,id=$udid" -parallel-testing-enabled NO \
  -resultBundlePath "$result"
```

If no cases start, inspect the current result bundle's Staging diagnostics from a second shell. In the BradOSTests Session log require **all** of the following before the one-time recovery below.

- This run launched com.bradcarter.brad-os on the disposable UDID with wait_for_debugger set. Take the PID from that launch line.
- The last test state remains AcquiredPID for at least ten seconds, with the Instruments lockdown service error "DTServiceHubClient failed to bless service hub". No test has begun and no debugger is attached.
- The test host is stopped. Check the full executable path against simctl. Never target a name, wildcard, another user's process or a device selected via booted.

Set `pid` to that positive numeric PID and `udid` to the same disposable simulator in the second shell. This resumes the stopped host exactly once. It does not replace XCTest or change its result.

```bash
host=$(xcrun simctl get_app_container "$udid" com.bradcarter.brad-os app) || exit 1
test "$(ps -p "$pid" -o comm=)" = "$host/Brad OS" &&
  test "$(ps -p "$pid" -o state= | cut -c1)" = T &&
  kill -CONT "$pid"
```

If anything is ambiguous or the run still stalls, preserve the logs and block the PR. Never loop on signals. Require the original xcodebuild to exit zero, then inspect the recorded suite.

```bash
xcrun xcresulttool get test-results summary --path "$result"
xcrun xcresulttool get test-results tests --path "$result"
```

Require the expected suites, positive case count, no missing cases, failures or skips. Save the SHA, device, runtime, recovery used and xcresult path. Native tests do not replace journey acceptance. For example, launching Profile does not prove Wallet validation or barcode persistence. After gathering evidence shut down and delete only the disposable UDID.
