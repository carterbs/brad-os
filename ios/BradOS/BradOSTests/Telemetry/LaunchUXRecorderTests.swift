import Testing
@testable import Brad_OS

@MainActor
struct LaunchUXRecorderTests {
    @Test func measuresFirstAndLastNewContentSeparatelyFromSettling() {
        let start = ContinuousClock.now
        let recorder = LaunchUXRecorder(start: start, publish: { _ in })
        recorder.markUsable(at: start + .milliseconds(40))
        recorder.markUsable(at: start + .milliseconds(50))
        recorder.updateToday(content: [.workout], at: start + .milliseconds(65))
        recorder.updateToday(content: [], at: start + .milliseconds(70))
        recorder.updateToday(content: [.workout], at: start + .milliseconds(75))
        recorder.updateToday(content: [.workout, .training], at: start + .milliseconds(90))
        recorder.updateToday(content: [.workout], outcome: .success, at: start + .milliseconds(110))
        recorder.updateToday(content: [.meals], outcome: .success, at: start + .milliseconds(200))

        #expect(recorder.samples.map(\.metric) == [
            .bradIosLaunchUsable, .bradIosTodayFirstData, .bradIosTodayLastData, .bradIosTodaySettled
        ])
        #expect(recorder.samples.map(\.milliseconds) == [40, 65, 90, 110])
        #expect(recorder.samples.allSatisfy { $0.outcome == .success })
    }

    @Test func durationHistogramUsesMillisecondBuckets() throws {
        let metric = TelemetryOTLP.durationMetric(
            name: .bradIosTodayFirstData,
            durationMs: 135,
            attributes: TelemetryAttributes(outcome: .success),
            timeUnixNano: "1700000000000000000"
        )
        let histogram = try #require(metric.histogram)
        let point = try #require(histogram.dataPoints.first)
        #expect(metric.unit == "ms")
        #expect(histogram.aggregationTemporality == 1)
        #expect(point.count == "1")
        #expect(point.sum == 135)
        let bounds = point.explicitBounds
        let counts = point.bucketCounts
        let index = try #require(counts.firstIndex(of: "1"))
        #expect(counts.count == bounds.count + 1)
        #expect(bounds[index] == 150)
        #expect(bounds[index - 1] == 125)
    }

    @Test func emptyAndFailedLoadsNeverInventData() {
        for outcome: TelemetryOutcome in [.success, .error] {
            let start = ContinuousClock.now
            let recorder = LaunchUXRecorder(start: start, publish: { _ in })
            recorder.updateToday(content: [], outcome: outcome, at: start + .milliseconds(30))

            #expect(recorder.samples.map(\.metric) == [.bradIosTodaySettled])
            #expect(recorder.samples.first?.outcome == outcome)
        }
    }

    @Test func aFailedSectionStillAllowsRealDataToCount() {
        let start = ContinuousClock.now
        let recorder = LaunchUXRecorder(start: start, publish: { _ in })
        recorder.updateToday(content: [.meals], outcome: .error, at: start + .milliseconds(30))

        #expect(recorder.samples.map(\.metric) == [
            .bradIosTodayFirstData, .bradIosTodayLastData, .bradIosTodaySettled
        ])
        #expect(recorder.samples.map(\.outcome) == [.success, .error, .error])
    }

    @Test func leavingTodayBeforeCompletionClosesTheLaunchMeasurement() {
        let start = ContinuousClock.now
        let recorder = LaunchUXRecorder(start: start, publish: { _ in })
        recorder.updateToday(content: [.recovery], at: start + .milliseconds(20))
        recorder.abandonToday(at: start + .milliseconds(30))
        recorder.updateToday(content: [.recovery, .training], outcome: .success, at: start + .milliseconds(60))

        #expect(recorder.samples.map(\.metric) == [.bradIosTodayFirstData, .bradIosTodaySettled])
        #expect(recorder.samples.last?.outcome == .cancelled)
    }
}
