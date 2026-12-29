import Foundation
import FirebaseAppCheck
import FirebaseCore

enum TelemetryBootstrap {
    private static let lock = NSLock()
    private static var installedConfiguration: TelemetryRuntimeConfiguration?
    private static var watchRelayExporter: TelemetryExporter?
    private static var didSetUp = false

    static func setup(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundle: Bundle = .main,
        apiBaseURL: URL = APIConfiguration.default.baseURL,
        isSimulator: Bool = TelemetryBuildFlags.isSimulator,
        isSyntheticQA: Bool = SyntheticQAConfiguration.isEnabled,
        hostedTelemetryEnabled: Bool = TelemetryBootstrap.hostedTelemetryEnabled(),
        isDebugBuild: Bool = TelemetryBuildFlags.isDebugBuild,
        isFactoryBuild: Bool = TelemetryBuildFlags.isFactoryBuild,
        appCheckTokenProvider: @escaping URLSessionTelemetryTransport.AppCheckTokenProvider = TelemetryBootstrap.appCheckToken
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard !didSetUp else { return }
        didSetUp = true
        let configuration = TelemetryRuntimeResolver.resolve(TelemetryRuntimeResolutionInput(
            environment: environment,
            hostedTelemetryEnabled: hostedTelemetryEnabled,
            apiBaseURL: apiBaseURL,
            serviceVersion: serviceVersion(bundle: bundle),
            isSimulator: isSimulator,
            isSyntheticQA: isSyntheticQA,
            isDebugBuild: isDebugBuild,
            isFactoryBuild: isFactoryBuild
        ))
        installedConfiguration = configuration
        guard configuration.isEnabled else {
            Telemetry.install(NoopTelemetrySink())
            return
        }
        let transport = URLSessionTelemetryTransport(
            configuration: configuration,
            appCheckTokenProvider: appCheckTokenProvider
        )
        let iosExporter = TelemetryExporter(
            configuration: configuration,
            surface: .ios,
            transport: transport
        )
        watchRelayExporter = TelemetryExporter(
            configuration: configuration,
            surface: .watch,
            transport: transport
        )
        Telemetry.install(makeRuntime(configuration: configuration, exporter: iosExporter))
    }

    static func flush() {
        Telemetry.flush()
        watchRelayExporter?.flush()
    }

    static func shutdown() {
        Telemetry.shutdown()
        watchRelayExporter?.shutdown()
    }

    static func relayWatchTelemetry(_ data: Data) {
        lock.lock()
        let configuration = installedConfiguration
        let exporter = watchRelayExporter
        lock.unlock()
        guard let configuration, let exporter else { return }
        relayWatchTelemetry(data, configuration: configuration, exporter: exporter)
    }

    static func relayWatchTelemetry(
        _ data: Data,
        configuration: TelemetryRuntimeConfiguration,
        exporter: TelemetryExporter,
        now: Date = Date()
    ) {
        let nowUnixNano = Int64(now.timeIntervalSince1970 * 1_000_000_000)
        guard let batch = WatchTelemetryBatch.decode(from: data, nowUnixNano: nowUnixNano) else {
            exporter.recordQueueDrop(signal: .logs, reason: .invalidPayload)
            return
        }
        let baseResource = configuration.resourceAttributes(
            for: .watch,
            sdkName: "brad-os-watch-relay",
            sdkVersion: "1.0.0"
        )
        let resource = TelemetryResourceAttributes(
            service: .watch,
            serviceVersion: baseResource.serviceVersion,
            deploymentEnvironment: baseResource.deploymentEnvironment,
            apiEnvironment: baseResource.apiEnvironment,
            sdkName: baseResource.sdkName,
            sdkLanguage: baseResource.sdkLanguage,
            sdkVersion: baseResource.sdkVersion,
            qaSessionId: configuration.isLocal ? configuration.qaSessionId : nil,
            simulatorUDID: configuration.isLocal ? batch.simulatorUDID : nil,
            simulatorName: configuration.isLocal ? batch.simulatorName : nil
        )
        let payloads = batch.otlpPayloads(resource: resource, scopeVersion: configuration.serviceVersion)
        if let traces = payloads.traces, let encoded = try? TelemetryOTLP.encode(traces) {
            exporter.enqueue(signal: .traces, payload: encoded, recordCount: batch.spans.count)
        }
        if let logs = payloads.logs, let encoded = try? TelemetryOTLP.encode(logs) {
            exporter.enqueue(signal: .logs, payload: encoded, recordCount: batch.logs.count)
        }
        if let metrics = payloads.metrics, let encoded = try? TelemetryOTLP.encode(metrics) {
            exporter.enqueue(signal: .metrics, payload: encoded, recordCount: batch.metrics.count)
        }
    }

    static func hostedTelemetryEnabled(bundle: Bundle = .main) -> Bool {
        if let value = bundle.object(forInfoDictionaryKey: "HostedTelemetryEnabled") as? Bool {
            return value
        }
        if let value = bundle.object(forInfoDictionaryKey: "HostedTelemetryEnabled") as? String {
            let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return normalized == "yes" || normalized == "true" || normalized == "1"
        }
        return false
    }

    static func serviceVersion(bundle: Bundle = .main) -> String {
        let short = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let build = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let short, let build {
            let combined = "\(short)+\(build)"
            if TelemetryValidation.isValidServiceVersion(combined) { return combined }
        }
        if let short, TelemetryValidation.isValidServiceVersion(short) { return short }
        if let build, TelemetryValidation.isValidServiceVersion(build) { return build }
        return "unknown"
    }

    static func appCheckToken() async throws -> String? {
        if SyntheticQAConfiguration.isEnabled || FirebaseApp.app() == nil {
            return nil
        }
        let token = try await AppCheck.appCheck().token(forcingRefresh: false)
        return token.token
    }

    static func resetForTesting() {
        lock.lock()
        installedConfiguration = nil
        watchRelayExporter = nil
        didSetUp = false
        lock.unlock()
        Telemetry.reset()
    }

    private static func makeRuntime(
        configuration: TelemetryRuntimeConfiguration,
        exporter: TelemetryExporter
    ) -> TelemetrySink {
        #if DEBUG && BRAD_OS_FACTORY_OTLP
        return FactoryTelemetryRuntime(configuration: configuration, exporter: exporter)
        #else
        return OTelTelemetryRuntime(configuration: configuration, exporter: exporter)
        #endif
    }
}
