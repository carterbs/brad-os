import Foundation
import Testing
@testable import Brad_OS

@Suite("Telemetry configuration")
struct TelemetryConfigurationTests {
    private let devAPI = URL(string: "https://brad-os.web.app/api/dev")!
    private let prodAPI = URL(string: "https://brad-os.web.app/api/prod")!

    private func resolve(
        environment: [String: String] = [:],
        hosted: Bool = false,
        apiURL: URL? = nil,
        version: String = "1.0.0+2",
        simulator: Bool = false,
        syntheticQA: Bool = false,
        debug: Bool = true,
        factory: Bool = false
    ) -> TelemetryRuntimeConfiguration {
        TelemetryRuntimeResolver.resolve(TelemetryRuntimeResolutionInput(
            environment: environment,
            hostedTelemetryEnabled: hosted,
            apiBaseURL: apiURL ?? devAPI,
            serviceVersion: version,
            isSimulator: simulator,
            isSyntheticQA: syntheticQA,
            isDebugBuild: debug,
            isFactoryBuild: factory
        ))
    }

    @Test("BRAD_OS_TELEMETRY_ENABLED enables local loopback QA")
    func localQAFlag() {
        let configuration = resolve(
            environment: [
                "BRAD_OS_TELEMETRY_ENABLED": "1",
                "BRAD_OS_QA_ID": "qa-123",
                "SIMULATOR_UDID": "SIM-UDID-1",
                "SIMULATOR_DEVICE_NAME": "iPhone 17 Pro"
            ],
            simulator: true
        )
        #expect(configuration.isLocal)
        #expect(configuration.deploymentEnvironment == .qa)
        #expect(configuration.qaSessionId == "qa-123")
        #expect(configuration.simulatorUDID == "SIM-UDID-1")
        #expect(configuration.simulatorName == "iPhone 17 Pro")
        #expect(TelemetryEndpointResolver.endpoint(configuration: configuration, signal: .traces, surface: .ios)?.absoluteString == "http://localhost:4318/v1/traces")
        let keys = Set(configuration.resourceAttributes().otlpAttributes(includeLocalOnly: configuration.isLocal).map(\.key))
        #expect(keys.contains("brad.qa.session_id"))
        #expect(keys.contains("simulator.udid"))
    }

    @Test("Loopback URL alone preserves locked-Mac hosted XCTest telemetry")
    func loopbackURLAlone() {
        let configuration = resolve(environment: [
            "BRAD_OS_OTEL_BASE_URL": "http://127.0.0.1:18224/"
        ])
        #expect(configuration.isLocal)
        #expect(configuration.qaSessionId == nil)
        #expect(TelemetryEndpointResolver.endpoint(configuration: configuration, signal: .logs, surface: .ios)?.absoluteString == "http://127.0.0.1:18224/v1/logs")
        #expect(TelemetryEndpointResolver.endpoint(configuration: configuration, signal: .metrics, surface: .watch)?.absoluteString == "http://127.0.0.1:18224/v1/metrics")
    }

    @Test("Non-loopback OTLP URLs never become local telemetry egress")
    func nonLoopbackRejected() {
        let external = resolve(environment: [
            "BRAD_OS_OTEL_BASE_URL": "https://collector.example.com"
        ])
        #expect(!external.isEnabled)

        let flagWithExternal = resolve(environment: [
            "BRAD_OS_TELEMETRY_ENABLED": "1",
            "BRAD_OS_OTEL_BASE_URL": "https://collector.example.com"
        ])
        #expect(!flagWithExternal.isEnabled)
    }

    @Test("No hosted egress without the build-setting opt-in")
    func noDefaultHostedEgress() {
        #expect(!resolve(debug: true).isEnabled)
        #expect(!resolve(debug: false).isEnabled)
    }

    @Test("Hosted opt-in routes iPhone and Watch intake paths and environments")
    func hostedOptIn() {
        let debugHosted = resolve(hosted: true, apiURL: devAPI, simulator: true, debug: true)
        #expect(debugHosted.isHosted)
        #expect(debugHosted.deploymentEnvironment == .development)
        #expect(debugHosted.apiEnvironment == .dev)
        #expect(TelemetryEndpointResolver.endpoint(configuration: debugHosted, signal: .traces, surface: .ios)?.absoluteString == "https://brad-os.web.app/api/dev/telemetry/ios/v1/traces")
        #expect(TelemetryEndpointResolver.endpoint(configuration: debugHosted, signal: .logs, surface: .watch)?.absoluteString == "https://brad-os.web.app/api/dev/telemetry/watch/v1/logs")

        let releaseProd = resolve(
            environment: [
                "BRAD_OS_QA_ID": "qa-123",
                "SIMULATOR_UDID": "SIM-UDID-1"
            ],
            hosted: true,
            apiURL: prodAPI,
            simulator: true,
            debug: false
        )
        #expect(releaseProd.isHosted)
        #expect(releaseProd.deploymentEnvironment == .production)
        #expect(releaseProd.apiEnvironment == .prod)
        #expect(TelemetryEndpointResolver.endpoint(configuration: releaseProd, signal: .metrics, surface: .ios)?.absoluteString == "https://brad-os.web.app/api/prod/telemetry/ios/v1/metrics")
        let keys = Set(releaseProd.resourceAttributes().otlpAttributes(includeLocalOnly: releaseProd.isLocal).map(\.key))
        #expect(!keys.contains("brad.qa.session_id"))
        #expect(!keys.contains("simulator.udid"))
        #expect(keys.contains("brados.api.environment"))
    }

    @Test("Hosted opt-in requires an API environment path and secure origin")
    func hostedValidation() {
        #expect(!resolve(hosted: true, apiURL: URL(string: "https://example.com/other")!).isEnabled)
        #expect(!resolve(hosted: true, apiURL: URL(string: "http://example.com/api/dev")!).isEnabled)
        #expect(resolve(hosted: true, apiURL: URL(string: "http://127.0.0.1:8787/api/dev")!, debug: true).isHosted)
    }

    @Test("Synthetic QA accepts only an explicitly enabled simulator loopback sink")
    func syntheticQALoopback() {
        let environment = [
            "BRAD_OS_TELEMETRY_ENABLED": "1",
            "BRAD_OS_OTEL_BASE_URL": "http://127.0.0.1:4318"
        ]
        let local = resolve(environment: environment, hosted: true, simulator: true, syntheticQA: true)
        #expect(local.isLocal)
        #expect(local.deploymentEnvironment == .qa)
        #expect(TelemetryEndpointResolver.endpoint(configuration: local, signal: .metrics, surface: .ios)?.port == 4318)
        #expect(!resolve(hosted: true, simulator: true, syntheticQA: true).isEnabled)
        #expect(!resolve(environment: environment, hosted: true, syntheticQA: true).isEnabled)
        #expect(!resolve(environment: environment, simulator: true, syntheticQA: true, debug: false).isEnabled)
    }

    @Test("QA can explicitly disable a configured loopback sink")
    func disabledQAFlag() {
        let configuration = resolve(
            environment: [
                "BRAD_OS_TELEMETRY_ENABLED": "0",
                "BRAD_OS_OTEL_BASE_URL": "http://127.0.0.1:4318"
            ],
            simulator: true
        )
        #expect(!configuration.isEnabled)
    }

    @Test("Factory build uses the offline loopback path with optional session context")
    func factoryBuild() {
        let defaults = resolve(factory: true)
        #expect(defaults.isFactory)
        #expect(defaults.deploymentEnvironment == .qa)
        #expect(TelemetryEndpointResolver.endpoint(configuration: defaults, signal: .traces, surface: .ios)?.absoluteString == "http://localhost:4318/v1/traces")

        let configured = resolve(
            environment: [
                "BRAD_OS_OTEL_BASE_URL": "http://127.0.0.1:19999",
                "BRAD_OS_QA_ID": "factory-session"
            ],
            factory: true
        )
        #expect(configured.isFactory)
        #expect(configured.qaSessionId == "factory-session")
        #expect(TelemetryEndpointResolver.endpoint(configuration: configured, signal: .logs, surface: .ios)?.absoluteString == "http://127.0.0.1:19999/v1/logs")
    }

    @Test("Invalid QA session and simulator values are omitted, invalid version falls back")
    func invalidContextOmitted() {
        let configuration = resolve(
            environment: [
                "BRAD_OS_TELEMETRY_ENABLED": "1",
                "BRAD_OS_QA_ID": "INVALID QA",
                "SIMULATOR_UDID": "bad udid!",
                "SIMULATOR_DEVICE_NAME": "bad\nname"
            ],
            version: "bad version!",
            simulator: true
        )
        #expect(configuration.isLocal)
        #expect(configuration.qaSessionId == nil)
        #expect(configuration.simulatorUDID == nil)
        #expect(configuration.simulatorName == nil)
        #expect(configuration.serviceVersion == "unknown")
    }
}
