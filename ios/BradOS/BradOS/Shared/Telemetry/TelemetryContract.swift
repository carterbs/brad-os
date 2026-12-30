import Foundation

enum TelemetryService: String, Codable, CaseIterable, Sendable {
    case api = "brad-os-api"
    case cli = "brad-os-cli"
    case ios = "brad-os-ios"
    case watch = "brad-os-watch"
}

enum TelemetrySurface: String, Codable, CaseIterable, Sendable {
    case ios
    case watch
}

enum TelemetrySignal: String, Codable, CaseIterable, Sendable {
    case traces
    case logs
    case metrics
}

enum TelemetryDeploymentEnvironment: String, Codable, CaseIterable, Sendable {
    case production
    case development
    case qa
}

enum TelemetryApiEnvironment: String, Codable, CaseIterable, Sendable {
    case dev
    case prod
}

enum TelemetryHttpMethod: String, Codable, CaseIterable, Sendable {
    case get = "GET"
    case post = "POST"
    case put = "PUT"
    case delete = "DELETE"
    case patch = "PATCH"
}

enum TelemetryOperation: String, Codable, CaseIterable, Sendable {
    case request
    case read
    case write
    case create
    case update
    case delete
    case enqueue
    case verify
    case sync
    case start
    case end
    case delivery
    case launch
    case generate
    case critique
    case revise
    case finalize
    case restore
    case persist
    case clear
}

enum TelemetryOutcome: String, Codable, CaseIterable, Sendable {
    case success
    case error
    case cancelled
    case unavailable
    case queued
    case dropped
}

enum TelemetryErrorCategory: String, Codable, CaseIterable, Sendable {
    case auth
    case configuration
    case network
    case timeout
    case http4xx = "http_4xx"
    case http5xx = "http_5xx"
    case decoding
    case validation
    case notFound = "not_found"
    case conflict
    case storage
    case healthkit
    case workout
    case mealplan
    case unknown
}

enum TelemetryDependency: String, Codable, CaseIterable, Sendable {
    case firestore
    case cloudTasks = "cloud_tasks"
    case googleAuth = "google_auth"
    case openai
    case typesafe
    case strava
    case intervals
    case appCheck = "app_check"
    case watchConnectivity = "watch_connectivity"
    case collector
    case intake
}

enum TelemetryTarget: String, Codable, CaseIterable, Sendable {
    case api
    case collector
    case localSink = "local_sink"
    case watch
    case iphone
}

enum TelemetrySource: String, Codable, CaseIterable, Sendable {
    case api
    case cli
    case ios
    case watch
    case healthkit
    case watchConnectivity = "watch_connectivity"
    case mealplan
}

enum TelemetryCliCommand: String, Codable, CaseIterable, Sendable {
    case training
    case lifting
    case mealplan
    case meals
    case healthSync = "health-sync"
    case shoppinglist
    case recipes
    case ingredients
}

enum TelemetryDropReason: String, Codable, CaseIterable, Sendable {
    case queueFull = "queue_full"
    case expired
    case configuration
    case network
    case timeout
    case http4xx = "http_4xx"
    case http5xx = "http_5xx"
    case invalidPayload = "invalid_payload"
}

enum TelemetrySpanName: String, Codable, CaseIterable, Sendable {
    case httpServerRequest = "http.server.request"
    case httpClientRequest = "http.client.request"
    case firestoreOperation = "firestore.operation"
    case externalDependency = "external.dependency"
    case internalTask = "internal.task"
    case cliCommand = "cli.command"
    case iosAppLaunch = "ios.app.launch"
    case iosHealthSync = "ios.health_sync"
    case iosWorkout = "ios.workout"
    case iosMealplan = "ios.mealplan"
    case watchWorkout = "watch.workout"
    case watchConnectivity = "watch.connectivity"
    case watchRestTimer = "watch.rest_timer"
}

enum TelemetryEventName: String, Codable, CaseIterable, Sendable {
    case apiRequestCompleted = "api.request.completed"
    case apiDependencyCompleted = "api.dependency.completed"
    case apiInternalTaskCompleted = "api.internal_task.completed"
    case apiTelemetryIntakeRejected = "api.telemetry_intake.rejected"
    case telemetryExportFailed = "telemetry.export.failed"
    case telemetryQueueDropped = "telemetry.queue.dropped"
    case cliCommandCompleted = "cli.command.completed"
    case cliHttpRequestCompleted = "cli.http_request.completed"
    case iosAppLaunch = "ios.app.launch"
    case iosApiRequestCompleted = "ios.api.request.completed"
    case iosHealthSyncCompleted = "ios.health_sync.completed"
    case iosWorkoutFailed = "ios.workout.failed"
    case iosMealplanFailed = "ios.mealplan.failed"
    case watchWorkoutStarted = "watch.workout.started"
    case watchWorkoutEnded = "watch.workout.ended"
    case watchWorkoutFailed = "watch.workout.failed"
    case watchConnectivityFailed = "watch.connectivity.failed"
    case watchRestTimerSyncCompleted = "watch.rest_timer.sync.completed"
    case watchRestTimerSyncFailed = "watch.rest_timer.sync.failed"
}

enum TelemetryMetricName: String, Codable, CaseIterable, Sendable {
    case bradApiRequests = "brad.api.requests"
    case bradApiRequestDuration = "brad.api.request.duration"
    case bradApiErrors = "brad.api.errors"
    case bradTelemetryExportFailures = "brad.telemetry.export.failures"
    case bradTelemetryQueueDropped = "brad.telemetry.queue.dropped"
    case bradCliCommands = "brad.cli.commands"
    case bradCliCommandDuration = "brad.cli.command.duration"
    case bradCliHttpRequests = "brad.cli.http.requests"
    case bradIosApiRequests = "brad.ios.api.requests"
    case bradIosApiErrors = "brad.ios.api.errors"
    case bradIosHealthSync = "brad.ios.health_sync"
    case bradIosWorkouts = "brad.ios.workouts"
    case bradIosMealplans = "brad.ios.mealplans"
    case bradIosLaunchUsable = "brad.ios.ux.launch.usable"
    case bradIosTodayFirstData = "brad.ios.ux.today.first_data"
    case bradIosTodayLastData = "brad.ios.ux.today.last_data"
    case bradIosTodaySettled = "brad.ios.ux.today.settled"
    case bradWatchWorkouts = "brad.watch.workouts"
    case bradWatchConnectivityFailures = "brad.watch.connectivity.failures"
    case bradWatchRestTimerSync = "brad.watch.rest_timer.sync"
}

enum TelemetrySpanKind: String, Codable, CaseIterable, Sendable {
    case `internal`
    case server
    case client
    case producer
    case consumer

    var otlpCode: Int {
        switch self {
        case .internal: return 1
        case .server: return 2
        case .client: return 3
        case .producer: return 4
        case .consumer: return 5
        }
    }
}

enum TelemetryAttributeKey: String, Codable, CaseIterable, Sendable {
    case httpRequestMethod = "http.request.method"
    case httpRoute = "http.route"
    case httpResponseStatusCode = "http.response.status_code"
    case apiEnvironment = "brados.api.environment"
    case operation = "brados.operation"
    case outcome = "brados.outcome"
    case errorType = "error.type"
    case dependency = "brados.dependency"
    case target = "brados.target"
    case source = "brados.source"
    case command = "brados.command"
    case signal = "brados.signal"
    case reason = "brados.reason"
}

enum TelemetryAttributeValue: Equatable, Sendable {
    case string(String)
    case int(Int)

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        if case .int(let value) = self { return value }
        return nil
    }
}

struct TelemetryAttributes: Codable, Equatable, Sendable {
    var httpRequestMethod: TelemetryHttpMethod?
    var httpRoute: String?
    var httpResponseStatusCode: Int?
    var apiEnvironment: TelemetryApiEnvironment?
    var operation: TelemetryOperation?
    var outcome: TelemetryOutcome?
    var errorType: TelemetryErrorCategory?
    var dependency: TelemetryDependency?
    var target: TelemetryTarget?
    var source: TelemetrySource?
    var command: TelemetryCliCommand?
    var signal: TelemetrySignal?
    var reason: TelemetryDropReason?

    private var hasInvalidValue = false

    enum CodingKeys: String, CodingKey {
        case httpRequestMethod = "http.request.method"
        case httpRoute = "http.route"
        case httpResponseStatusCode = "http.response.status_code"
        case apiEnvironment = "brados.api.environment"
        case operation = "brados.operation"
        case outcome = "brados.outcome"
        case errorType = "error.type"
        case dependency = "brados.dependency"
        case target = "brados.target"
        case source = "brados.source"
        case command = "brados.command"
        case signal = "brados.signal"
        case reason = "brados.reason"
    }

    init(
        httpRequestMethod: TelemetryHttpMethod? = nil,
        httpRoute: String? = nil,
        httpResponseStatusCode: Int? = nil,
        apiEnvironment: TelemetryApiEnvironment? = nil,
        operation: TelemetryOperation? = nil,
        outcome: TelemetryOutcome? = nil,
        errorType: TelemetryErrorCategory? = nil,
        dependency: TelemetryDependency? = nil,
        target: TelemetryTarget? = nil,
        source: TelemetrySource? = nil,
        command: TelemetryCliCommand? = nil,
        signal: TelemetrySignal? = nil,
        reason: TelemetryDropReason? = nil
    ) {
        self.httpRequestMethod = httpRequestMethod
        self.httpRoute = httpRoute
        self.httpResponseStatusCode = httpResponseStatusCode
        self.apiEnvironment = apiEnvironment
        self.operation = operation
        self.outcome = outcome
        self.errorType = errorType
        self.dependency = dependency
        self.target = target
        self.source = source
        self.command = command
        self.signal = signal
        self.reason = reason
        self.hasInvalidValue = !Self.valuesAreValid(
            httpRoute: httpRoute,
            httpResponseStatusCode: httpResponseStatusCode
        )
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let httpRequestMethod = try container.decodeIfPresent(TelemetryHttpMethod.self, forKey: .httpRequestMethod)
        let httpRoute = try container.decodeIfPresent(String.self, forKey: .httpRoute)
        let httpResponseStatusCode = try container.decodeIfPresent(Int.self, forKey: .httpResponseStatusCode)
        let apiEnvironment = try container.decodeIfPresent(TelemetryApiEnvironment.self, forKey: .apiEnvironment)
        let operation = try container.decodeIfPresent(TelemetryOperation.self, forKey: .operation)
        let outcome = try container.decodeIfPresent(TelemetryOutcome.self, forKey: .outcome)
        let errorType = try container.decodeIfPresent(TelemetryErrorCategory.self, forKey: .errorType)
        let dependency = try container.decodeIfPresent(TelemetryDependency.self, forKey: .dependency)
        let target = try container.decodeIfPresent(TelemetryTarget.self, forKey: .target)
        let source = try container.decodeIfPresent(TelemetrySource.self, forKey: .source)
        let command = try container.decodeIfPresent(TelemetryCliCommand.self, forKey: .command)
        let signal = try container.decodeIfPresent(TelemetrySignal.self, forKey: .signal)
        let reason = try container.decodeIfPresent(TelemetryDropReason.self, forKey: .reason)
        guard Self.valuesAreValid(
            httpRoute: httpRoute,
            httpResponseStatusCode: httpResponseStatusCode
        ) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Telemetry attribute value is not allowlisted"
                )
            )
        }
        self.httpRequestMethod = httpRequestMethod
        self.httpRoute = httpRoute
        self.httpResponseStatusCode = httpResponseStatusCode
        self.apiEnvironment = apiEnvironment
        self.operation = operation
        self.outcome = outcome
        self.errorType = errorType
        self.dependency = dependency
        self.target = target
        self.source = source
        self.command = command
        self.signal = signal
        self.reason = reason
        self.hasInvalidValue = false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(httpRequestMethod, forKey: .httpRequestMethod)
        try container.encodeIfPresent(httpRoute, forKey: .httpRoute)
        try container.encodeIfPresent(httpResponseStatusCode, forKey: .httpResponseStatusCode)
        try container.encodeIfPresent(apiEnvironment, forKey: .apiEnvironment)
        try container.encodeIfPresent(operation, forKey: .operation)
        try container.encodeIfPresent(outcome, forKey: .outcome)
        try container.encodeIfPresent(errorType, forKey: .errorType)
        try container.encodeIfPresent(dependency, forKey: .dependency)
        try container.encodeIfPresent(target, forKey: .target)
        try container.encodeIfPresent(source, forKey: .source)
        try container.encodeIfPresent(command, forKey: .command)
        try container.encodeIfPresent(signal, forKey: .signal)
        try container.encodeIfPresent(reason, forKey: .reason)
    }

    func validated() -> TelemetryAttributes? {
        hasInvalidValue ? nil : self
    }

    mutating func merge(_ other: TelemetryAttributes) {
        Self.mergeOptional(&httpRequestMethod, other.httpRequestMethod)
        Self.mergeOptional(&httpRoute, other.httpRoute)
        Self.mergeOptional(&httpResponseStatusCode, other.httpResponseStatusCode)
        Self.mergeOptional(&apiEnvironment, other.apiEnvironment)
        Self.mergeOptional(&operation, other.operation)
        Self.mergeOptional(&outcome, other.outcome)
        Self.mergeOptional(&errorType, other.errorType)
        Self.mergeOptional(&dependency, other.dependency)
        Self.mergeOptional(&target, other.target)
        Self.mergeOptional(&source, other.source)
        Self.mergeOptional(&command, other.command)
        Self.mergeOptional(&signal, other.signal)
        Self.mergeOptional(&reason, other.reason)
        if other.hasInvalidValue { hasInvalidValue = true }
    }

    private static func mergeOptional<T>(_ target: inout T?, _ source: T?) {
        if let source { target = source }
    }

    var isEmpty: Bool {
        httpRequestMethod == nil
            && httpRoute == nil
            && httpResponseStatusCode == nil
            && apiEnvironment == nil
            && operation == nil
            && outcome == nil
            && errorType == nil
            && dependency == nil
            && target == nil
            && source == nil
            && command == nil
            && signal == nil
            && reason == nil
    }

    func otlpAttributes() -> [TelemetryOTLPAttribute] {
        var pairs: [(String, TelemetryAttributeValue)] = []
        if let value = httpRequestMethod { pairs.append((TelemetryAttributeKey.httpRequestMethod.rawValue, .string(value.rawValue))) }
        if let value = httpRoute { pairs.append((TelemetryAttributeKey.httpRoute.rawValue, .string(value))) }
        if let value = httpResponseStatusCode { pairs.append((TelemetryAttributeKey.httpResponseStatusCode.rawValue, .int(value))) }
        if let value = apiEnvironment { pairs.append((TelemetryAttributeKey.apiEnvironment.rawValue, .string(value.rawValue))) }
        if let value = operation { pairs.append((TelemetryAttributeKey.operation.rawValue, .string(value.rawValue))) }
        if let value = outcome { pairs.append((TelemetryAttributeKey.outcome.rawValue, .string(value.rawValue))) }
        if let value = errorType { pairs.append((TelemetryAttributeKey.errorType.rawValue, .string(value.rawValue))) }
        if let value = dependency { pairs.append((TelemetryAttributeKey.dependency.rawValue, .string(value.rawValue))) }
        if let value = target { pairs.append((TelemetryAttributeKey.target.rawValue, .string(value.rawValue))) }
        if let value = source { pairs.append((TelemetryAttributeKey.source.rawValue, .string(value.rawValue))) }
        if let value = command { pairs.append((TelemetryAttributeKey.command.rawValue, .string(value.rawValue))) }
        if let value = signal { pairs.append((TelemetryAttributeKey.signal.rawValue, .string(value.rawValue))) }
        if let value = reason { pairs.append((TelemetryAttributeKey.reason.rawValue, .string(value.rawValue))) }
        return pairs
            .sorted { $0.0 < $1.0 }
            .map { TelemetryOTLPAttribute(key: $0.0, value: TelemetryOTLPAnyValue($0.1)) }
    }

    private static func valuesAreValid(
        httpRoute: String?,
        httpResponseStatusCode: Int?
    ) -> Bool {
        if let httpRoute, !TelemetryRoute.isAllowedHTTPRoute(httpRoute) {
            return false
        }
        if let httpResponseStatusCode, !(100...599).contains(httpResponseStatusCode) {
            return false
        }
        return true
    }
}
