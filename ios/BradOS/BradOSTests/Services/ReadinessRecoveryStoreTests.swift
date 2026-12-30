import Foundation
import Testing
@testable import Brad_OS
import BradOSCore

@Suite @MainActor
struct ReadinessRecoveryStoreTests {
    @Test
    func loadingPanelAppearsImmediatelyAndReadsAreSharedAcrossConsumers() async {
        let gate = AsyncAPICallGate()
        let expected = makeRecoveryData()
        var reads = 0
        let store = ReadinessRecoveryStore {
            reads += 1
            await gate.markStarted()
            await gate.waitUntilReleased()
            return expected
        }

        #expect(store.result.needsPlaceholder)
        let card = Task { await store.latest() }
        #expect(await gate.waitUntilAllStarted(timeoutNanoseconds: 1_000_000_000))
        #expect(store.result.needsPlaceholder)
        let dashboard = Task { await store.latest() }
        await Task.yield()
        await gate.releaseAll()

        #expect(await card.value == expected)
        #expect(await dashboard.value == expected)
        #expect(await store.latest() == expected)
        #expect(store.result.status == .loaded)
        #expect(!store.result.needsPlaceholder)
        #expect(reads == 1)
    }

    @Test
    func stableEmptyResultRequiresCompletedRead() async {
        var reads = 0
        let store = ReadinessRecoveryStore {
            reads += 1
            return nil
        }
        #expect(store.result.needsPlaceholder)
        #expect(await store.latest() == nil)
        #expect(!store.result.needsPlaceholder)
        #expect(store.result.status == .empty)
        #expect(await store.latest() == nil)
        #expect(reads == 1)

        // An upload makes the previous empty result obsolete before the next view task.
        store.invalidate()
        #expect(store.result.needsPlaceholder)
        #expect(await store.latest() == nil)
        #expect(reads == 2)
    }

    @Test
    func backgroundRefreshKeepsSameDayContentOnScreenEvenIfRefreshFails() async {
        let gate = AsyncAPICallGate()
        let saved = makeRecoveryData()
        var reads = 0
        let store = ReadinessRecoveryStore {
            reads += 1
            if reads == 1 { return saved }
            await gate.markStarted()
            await gate.waitUntilReleased()
            throw URLError(.timedOut)
        }
        #expect(await store.latest() == saved)
        store.invalidate()
        let refresh = Task { await store.latest() }
        #expect(await gate.waitUntilAllStarted(timeoutNanoseconds: 1_000_000_000))
        #expect(!store.result.needsPlaceholder)
        #expect(store.result.recovery == saved)
        await gate.releaseAll()
        #expect(await refresh.value == saved)
        #expect(store.result.status == .failed)
        #expect(store.result.recovery == saved)
    }

    @Test
    func scopedResetDropsOldResultAndRejectsLateCompletion() async {
        let gate = AsyncAPICallGate()
        let old = makeRecoveryData(score: 31)
        let fresh = makeRecoveryData(score: 82)
        var reads = 0
        let store = ReadinessRecoveryStore {
            reads += 1
            if reads == 1 { return old }
            if reads == 2 {
                await gate.markStarted()
                await gate.waitUntilReleased()
                return old
            }
            return fresh
        }
        #expect(await store.latest() == old)
        store.invalidate()
        let previous = Task { await store.latest() }
        #expect(await gate.waitUntilAllStarted(timeoutNanoseconds: 1_000_000_000))
        store.invalidate(clear: true)
        #expect(store.result.needsPlaceholder)
        #expect(await store.latest() == fresh)
        await gate.releaseAll()
        #expect(await previous.value == nil)
        #expect(store.result.recovery == fresh)
    }

    @Test
    func freshReadsAreReusedUntilExpiryOrUpload() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        var now = try #require(calendar.date(bySettingHour: 11, minute: 0, second: 0, of: Date()))
        var reads = 0
        let store = ReadinessRecoveryStore(now: { now }) {
            reads += 1
            return makeRecoveryData(date: now, score: 70 + reads)
        }
        #expect(await store.latest()?.score == 71)
        now = now.addingTimeInterval(CacheTTL.medium - 1)
        #expect(await store.latest()?.score == 71)
        now = now.addingTimeInterval(1)
        #expect(await store.latest()?.score == 72)
        store.invalidate()
        #expect(await store.latest()?.score == 73)
        #expect(reads == 3)
    }

    @Test
    func midnightInvalidatesCachedResultEvenWhenAPIStillReturnsYesterday() async {
        let yesterday = makeRecoveryData()
        var now = yesterday.date
        var reads = 0
        let store = ReadinessRecoveryStore(now: { now }) {
            reads += 1
            return yesterday
        }

        #expect(await store.latest() == yesterday)
        now = now.addingTimeInterval(86_400 * 2)
        #expect(await store.latest() == nil)
        #expect(store.result.recovery == nil)
        #expect(store.result.status == .empty)
        #expect(reads == 2)
    }
}
