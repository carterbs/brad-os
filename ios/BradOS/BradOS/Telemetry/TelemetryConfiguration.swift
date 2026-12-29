import Foundation

enum TelemetryRuntimeMode: Equatable, Sendable {
    case disabled
    case localOTLP(baseURL: URL, qaSessionId: String?, simulatorUDID: String?, simulatorName: String?)
    case factoryOTLP(baseURL: URL, qaSessionId: String?, simulatorUDID: String?, simulatorName: String?)
    case hosted(apiBaseURL: URL, apiEnvironment: TelemetryApiEnvironment)
}

struct TelemetryRuntimeConfiguration: Equatable, Sendable {
    let service: TelemetryService
    let serviceVersion: String
    let deploymentEnvironment: TelemetryDeploymentEnvironment
    let mode: TelemetryRuntimeMode

    var isEnabled: Bool {
        if case .disabled = mode { return false }
        return true
    }

    var isLocal: Bool {
        switch mode {
        case .localOTLP, .factoryOTLP: return true
        default: return false
        }
    }

    var isHosted: Bool {
        if case .hosted = mode { return true }
        return false
    }

    var isFactory: Bool {
        if case .factoryOTLP = mode { return true }
        return false
    }

    var qaSessionId: String? {
        switch mode {
        case .localOTLP(_, let qaSessionId, _, _), .factoryOTLP(_, let qaSessionId, _, _):
            return qaSessionId
        default:
            return nil
        }
    }

    var simulatorUDID: String? {
        switch mode {
        case .localOTLP(_, _, let simulatorUDID, _), .factoryOTLP(_, _, let simulatorUDID, _):
            return simulatorUDID
        default:
            return nil
        }
    }

    var simulatorName: String? {
        switch mode {
        case .localOTLP(_, _, _, let simulatorName), .factoryOTLP(_, _, _, let simulatorName):
            return simulatorName
        default:
            return nil
        }
    }

    var apiEnvironment: TelemetryApiEnvironment? {
        if case .hosted(_, let apiEnvironment) = mode { return apiEnvironment }
        return nil
    }

    func resourceAttributes(
        for service: TelemetryService? = nil,
        sdkName: String? = nil,
        sdkVersion: String? = nil
    ) -> TelemetryResourceAttributes {
        TelemetryResourceAttributes(
            service: service ?? self.service,
            serviceVersion: serviceVersion,
            deploymentEnvironment: deploymentEnvironment,
            apiEnvironment: apiEnvironment,
            sdkName: sdkName ?? (isFactory ? "brad-os-swift-otlp" : "opentelemetry"),
            sdkLanguage: "swift",
            sdkVersion: sdkVersion ?? "1.0.0",
            qaSessionId: isLocal ? qaSessionId : nil,
            simulatorUDID: isLocal ? simulatorUDID : nil,
            simulatorName: isLocal ? simulatorName : nil
        )
    }
}

struct TelemetryRuntimeResolutionInput: Equatable, Sendable {
    var environment: [String: String]
    var hostedTelemetryEnabled: Bool
    var apiBaseURL: URL
    var serviceVersion: String
    var isSimulator: Bool
    var isSyntheticQA: Bool
    var isDebugBuild: Bool = TelemetryBuildFlags.isDebugBuild
    var isFactoryBuild: Bool = TelemetryBuildFlags.isFactoryBuild
}

enum TelemetryRuntimeResolver {
    struct LocalInputs {
        let qaSessionId: String?
        let simulatorUDID: String?
        let simulatorName: String?
    }

    static var defaultLocalOTLPBaseURL: URL {
        URL(string: "http://localhost:4318") ?? URL(fileURLWithPath: "/")
    }

    static func resolve(_ input: TelemetryRuntimeResolutionInput) -> TelemetryRuntimeConfiguration {
        let version = TelemetryValidation.isValidServiceVersion(input.serviceVersion) ? input.serviceVersion : "unknown"
        let inputs = localInputs(environment: input.environment, isSimulator: input.isSimulator)
        if input.isSyntheticQA {
            return resolveSynthetic(input: input, version: version, inputs: inputs)
        }
        if input.isDebugBuild {
            return resolveDebug(input: input, version: version, inputs: inputs)
        }
        return resolveRelease(
            hostedTelemetryEnabled: input.hostedTelemetryEnabled,
            apiBaseURL: input.apiBaseURL,
            version: version
        )
    }

    private static func resolveSynthetic(
        input: TelemetryRuntimeResolutionInput,
        version: String,
        inputs: LocalInputs
    ) -> TelemetryRuntimeConfiguration {
        guard input.isDebugBuild,
              input.isSimulator,
              input.environment["BRAD_OS_TELEMETRY_ENABLED"] == "1",
              let baseURL = TelemetryValidation.normalizeLocalOTLPBase(input.environment["BRAD_OS_OTEL_BASE_URL"]) else {
            return disabledConfiguration(version: version, environment: .qa)
        }
        return TelemetryRuntimeConfiguration(
            service: .ios,
            serviceVersion: version,
            deploymentEnvironment: .qa,
            mode: .localOTLP(
                baseURL: baseURL,
                qaSessionId: inputs.qaSessionId,
                simulatorUDID: inputs.simulatorUDID,
                simulatorName: inputs.simulatorName
            )
        )
    }

    private static func resolveDebug(
        input: TelemetryRuntimeResolutionInput,
        version: String,
        inputs: LocalInputs
    ) -> TelemetryRuntimeConfiguration {
        if input.environment["BRAD_OS_TELEMETRY_ENABLED"] == "0" {
            return disabledConfiguration(version: version, environment: .qa)
        }
        if input.isFactoryBuild {
            let baseURL = TelemetryValidation.normalizeLocalOTLPBase(input.environment["BRAD_OS_OTEL_BASE_URL"]) ?? defaultLocalOTLPBaseURL
            return TelemetryRuntimeConfiguration(
                service: .ios,
                serviceVersion: version,
                deploymentEnvironment: .qa,
                mode: .factoryOTLP(
                    baseURL: baseURL,
                    qaSessionId: inputs.qaSessionId,
                    simulatorUDID: inputs.simulatorUDID,
                    simulatorName: inputs.simulatorName
                )
            )
        }
        if let local = resolveLocal(environment: input.environment, inputs: inputs) {
            return TelemetryRuntimeConfiguration(
                service: .ios,
                serviceVersion: version,
                deploymentEnvironment: .qa,
                mode: local
            )
        }
        if let hosted = resolveHosted(
            hostedTelemetryEnabled: input.hostedTelemetryEnabled,
            apiBaseURL: input.apiBaseURL
        ) {
            return TelemetryRuntimeConfiguration(
                service: .ios,
                serviceVersion: version,
                deploymentEnvironment: .development,
                mode: hosted
            )
        }
        return disabledConfiguration(version: version, environment: .development)
    }

    private static func resolveRelease(
        hostedTelemetryEnabled: Bool,
        apiBaseURL: URL,
        version: String
    ) -> TelemetryRuntimeConfiguration {
        if let hosted = resolveHosted(hostedTelemetryEnabled: hostedTelemetryEnabled, apiBaseURL: apiBaseURL) {
            return TelemetryRuntimeConfiguration(
                service: .ios,
                serviceVersion: version,
                deploymentEnvironment: .production,
                mode: hosted
            )
        }
        return disabledConfiguration(version: version, environment: .production)
    }

    private static func disabledConfiguration(
        version: String,
        environment: TelemetryDeploymentEnvironment
    ) -> TelemetryRuntimeConfiguration {
        TelemetryRuntimeConfiguration(
            service: .ios,
            serviceVersion: version,
            deploymentEnvironment: environment,
            mode: .disabled
        )
    }

    private static func localInputs(environment: [String: String], isSimulator: Bool) -> LocalInputs {
        LocalInputs(
            qaSessionId: validatedQASessionId(environment["BRAD_OS_QA_ID"]),
            simulatorUDID: isSimulator ? validatedResourceIdentifier(environment["SIMULATOR_UDID"]) : nil,
            simulatorName: isSimulator ? validatedSimulatorName(environment["SIMULATOR_DEVICE_NAME"]) : nil
        )
    }

    private static func resolveLocal(
        environment: [String: String],
        inputs: LocalInputs
    ) -> TelemetryRuntimeMode? {
        let enabledFlag = environment["BRAD_OS_TELEMETRY_ENABLED"] == "1"
        let rawBase = environment["BRAD_OS_OTEL_BASE_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let rawBase, !rawBase.isEmpty {
            guard let baseURL = TelemetryValidation.normalizeLocalOTLPBase(rawBase) else {
                return .disabled
            }
            return .localOTLP(
                baseURL: baseURL,
                qaSessionId: inputs.qaSessionId,
                simulatorUDID: inputs.simulatorUDID,
                simulatorName: inputs.simulatorName
            )
        }
        guard enabledFlag else { return nil }
        return .localOTLP(
            baseURL: defaultLocalOTLPBaseURL,
            qaSessionId: inputs.qaSessionId,
            simulatorUDID: inputs.simulatorUDID,
            simulatorName: inputs.simulatorName
        )
    }

    private static func resolveHosted(
        hostedTelemetryEnabled: Bool,
        apiBaseURL: URL
    ) -> TelemetryRuntimeMode? {
        guard hostedTelemetryEnabled,
              let apiEnvironment = TelemetryValidation.apiEnvironment(from: apiBaseURL),
              TelemetryValidation.hostedTelemetryBase(apiBaseURL: apiBaseURL, surface: .ios) != nil else {
            return nil
        }
        return .hosted(apiBaseURL: apiBaseURL, apiEnvironment: apiEnvironment)
    }

    private static func validatedQASessionId(_ value: String?) -> String? {
        guard let value, TelemetryValidation.isValidQASessionId(value) else { return nil }
        return value
    }

    private static func validatedResourceIdentifier(_ value: String?) -> String? {
        guard let value, TelemetryValidation.isValidResourceIdentifier(value) else { return nil }
        return value
    }

    private static func validatedSimulatorName(_ value: String?) -> String? {
        guard let value, TelemetryValidation.isValidSimulatorName(value) else { return nil }
        return value
    }
}

enum TelemetryBuildFlags {
    static var isDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    static var isFactoryBuild: Bool {
        #if DEBUG && BRAD_OS_FACTORY_OTLP
        return true
        #else
        return false
        #endif
    }

    static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }
}

enum TelemetryEndpointResolver {
    static func endpoint(
        configuration: TelemetryRuntimeConfiguration,
        signal: TelemetrySignal,
        surface: TelemetrySurface
    ) -> URL? {
        switch configuration.mode {
        case .disabled:
            return nil
        case .localOTLP(let baseURL, _, _, _), .factoryOTLP(let baseURL, _, _, _):
            return baseURL
                .appendingPathComponent("v1")
                .appendingPathComponent(signal.rawValue)
        case .hosted(let apiBaseURL, _):
            return TelemetryValidation.hostedTelemetryBase(apiBaseURL: apiBaseURL, surface: surface)?
                .appendingPathComponent(signal.rawValue)
        }
    }
}
