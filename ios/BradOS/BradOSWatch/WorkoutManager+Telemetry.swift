import Foundation

extension WorkoutManager {
    func beginWorkoutSpan(operation: TelemetryOperation) -> TelemetrySpanHandle {
        let links: [TelemetrySpanLink]
        if let workoutTraceContext, let link = TelemetrySpanLink(traceContext: workoutTraceContext) {
            links = [link]
        } else {
            links = []
        }
        return Telemetry.startSpan(TelemetrySpanDescriptor(
            name: .watchWorkout,
            kind: .internal,
            attributes: TelemetryAttributes(operation: operation, target: .watch, source: .watch),
            links: links
        ))
    }

    func recordWorkoutStarted(span: TelemetrySpanHandle) {
        workoutTraceContext = span.traceContext
        let attributes = TelemetryAttributes(
            operation: .start,
            outcome: .success,
            target: .watch,
            source: .watch
        )
        Telemetry.recordEvent(.watchWorkoutStarted, attributes: attributes, traceContext: span.traceContext)
        Telemetry.count(.bradWatchWorkouts, attributes: attributes)
        span.setOutcome(.success)
        span.end()
        WatchTelemetryBootstrap.setActiveSession(true)
        WatchTelemetryBootstrap.flush()
    }

    func recordWorkoutEnded(span: TelemetrySpanHandle) {
        let attributes = TelemetryAttributes(
            operation: .end,
            outcome: .success,
            target: .watch,
            source: .watch
        )
        Telemetry.recordEvent(.watchWorkoutEnded, attributes: attributes, traceContext: span.traceContext)
        Telemetry.count(.bradWatchWorkouts, attributes: attributes)
        span.setOutcome(.success)
        span.end()
        WatchTelemetryBootstrap.flush()
        WatchTelemetryBootstrap.setActiveSession(false)
        workoutTraceContext = nil
    }

    func recordWorkoutFailure(
        operation: TelemetryOperation,
        errorType: TelemetryErrorCategory,
        span: TelemetrySpanHandle?
    ) {
        let attributes = TelemetryAttributes(
            operation: operation,
            outcome: .error,
            errorType: errorType,
            target: .watch,
            source: .watch
        )
        Telemetry.recordEvent(.watchWorkoutFailed, attributes: attributes, traceContext: span?.traceContext)
        Telemetry.count(.bradWatchWorkouts, attributes: attributes)
        span?.setOutcome(.error, errorCategory: errorType)
        span?.end()
        WatchTelemetryBootstrap.flush()
    }

    func recordConnectivityFailure(operation: TelemetryOperation) {
        let attributes = TelemetryAttributes(
            operation: operation,
            outcome: .error,
            errorType: .network,
            dependency: .watchConnectivity,
            target: .iphone,
            source: .watchConnectivity
        )
        Telemetry.recordEvent(.watchConnectivityFailed, attributes: attributes)
        Telemetry.count(.bradWatchConnectivityFailures, attributes: attributes)
        WatchTelemetryBootstrap.flush()
    }

    func recordRestTimerSyncCompleted() {
        let links: [TelemetrySpanLink]
        if let workoutTraceContext, let link = TelemetrySpanLink(traceContext: workoutTraceContext) {
            links = [link]
        } else {
            links = []
        }
        let span = Telemetry.startSpan(TelemetrySpanDescriptor(
            name: .watchRestTimer,
            kind: .internal,
            attributes: TelemetryAttributes(operation: .sync, target: .watch, source: .watch),
            links: links
        ))
        let attributes = TelemetryAttributes(
            operation: .sync,
            outcome: .success,
            target: .watch,
            source: .watch
        )
        Telemetry.recordEvent(.watchRestTimerSyncCompleted, attributes: attributes, traceContext: span.traceContext)
        Telemetry.count(.bradWatchRestTimerSync, attributes: attributes)
        span.setOutcome(.success)
        span.end()
        WatchTelemetryBootstrap.flush()
    }

    func recordRestTimerSyncFailed(errorType: TelemetryErrorCategory) {
        let attributes = TelemetryAttributes(
            operation: .sync,
            outcome: .error,
            errorType: errorType,
            target: .iphone,
            source: .watch
        )
        Telemetry.recordEvent(.watchRestTimerSyncFailed, attributes: attributes)
        Telemetry.count(.bradWatchRestTimerSync, attributes: attributes)
        WatchTelemetryBootstrap.flush()
    }
}
