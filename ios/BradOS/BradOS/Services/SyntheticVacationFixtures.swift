import Foundation
import BradOSCore

extension SyntheticFixtureStore {
    static func makeVacationSnapshot() -> VacationSnapshot {
        let now = Date()
        return VacationSnapshot(
            revision: 0,
            planningDate: VacationDates.planningDate(for: now, in: .current),
            planningTimeZone: TimeZone.current.identifier,
            verifiedAt: now,
            windows: []
        )
    }

    static func requestBody(for request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }

        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { return nil }
            guard count > 0 else { break }
            body.append(buffer, count: count)
        }
        return body.isEmpty ? nil : body
    }

    func vacationResponse(
        method: String,
        path: String,
        request: URLRequest
    ) throws -> any Encodable {
        switch (method, path) {
        case ("GET", "/vacations"):
            return vacationSnapshot
        case ("POST", "/vacations/preview"):
            guard let data = Self.requestBody(for: request),
                  let change = try? JSONDecoder().decode(VacationChangeRequest.self, from: data) else {
                throw URLError(.cannotDecodeContentData)
            }
            return preview(for: change)
        case ("POST", "/vacations"):
            guard let data = Self.requestBody(for: request),
                  let mutation = try? JSONDecoder().decode(VacationMutationRequest.self, from: data) else {
                throw URLError(.cannotDecodeContentData)
            }
            return apply(mutation)
        default:
            throw URLError(.unsupportedURL)
        }
    }

    private func preview(for change: VacationChangeRequest) -> VacationPreview {
        let planningDate = VacationDates.planningDate(for: Date(), in: TimeZone.current)
        let target = targetWindow(for: change)
        let windowsAfter = target.map { [$0] } ?? []
        let before = vacationSnapshot
        let after = VacationSnapshot(
            revision: before.revision,
            planningDate: before.planningDate,
            planningTimeZone: before.planningTimeZone,
            verifiedAt: before.verifiedAt,
            windows: windowsAfter
        )
        let days = target.flatMap { VacationDates.inclusiveDays(from: $0.startDate, through: $0.lastAwayDate) } ?? 0
        let returnDate = target.flatMap { VacationDates.offset($0.lastAwayDate, by: 1) }
        return VacationPreview(
            action: change.action,
            revision: before.revision,
            planningDate: planningDate,
            planningTimeZone: before.planningTimeZone,
            verifiedAt: Date(),
            effectiveDate: change.effectiveDate ?? planningDate,
            days: days,
            returnDate: returnDate,
            phaseBefore: before.state(on: planningDate).phase,
            phaseAfter: after.state(on: planningDate).phase,
            windowsBefore: before.windows,
            windowsAfter: windowsAfter,
            targetWindow: target,
            training: trainingPreview(planningDate: planningDate, returnDate: returnDate),
            meals: VacationMealsPreview(
                changedDates: [],
                pausedDatesBefore: [],
                pausedDatesAfter: [],
                weeks: []
            ),
            unchanged: [
                "Stored meal plans",
                "Progression targets",
                "Actual records and imports",
                "Existing streak credits",
                "Intervals.icu calendar"
            ]
        )
    }

    private func trainingPreview(planningDate: String, returnDate: String?) -> VacationTrainingPreview {
        VacationTrainingPreview(
            changedDates: [],
            pausedDatesBefore: [],
            pausedDatesAfter: [],
            liftCoverage: .complete,
            liftIds: [],
            rideIds: [],
            inProgressWorkoutIds: [],
            rideCoverage: VacationRideCoverage(
                status: .complete,
                coveredFrom: planningDate,
                coveredThrough: returnDate,
                unknownDates: [],
                verifiedThrough: returnDate,
                cacheFetchedAt: Date()
            )
        )
    }

    private func targetWindow(for change: VacationChangeRequest) -> VacationWindow? {
        if change.action == .cancel { return nil }
        guard let start = change.startDate, let last = change.lastAwayDate else {
            return vacationSnapshot.window(withId: change.windowId ?? "")
        }
        return VacationWindow(
            id: change.windowId ?? "synthetic-vacation-1",
            startDate: start,
            lastAwayDate: last,
            scopes: change.scopes ?? [.training, .meals]
        )
    }

    private func apply(_ mutation: VacationMutationRequest) -> VacationSnapshot {
        let revision = vacationSnapshot.revision + 1
        var windows = vacationSnapshot.windows
        switch mutation.action {
        case .create:
            if let window = targetWindow(for: mutation.change) {
                windows.append(window)
            }
        case .cancel:
            windows.removeAll { $0.id == mutation.windowId }
        case .update:
            if let index = windows.firstIndex(where: { $0.id == mutation.windowId }) {
                let existing = windows[index]
                windows[index] = VacationWindow(
                    id: existing.id,
                    startDate: mutation.startDate ?? existing.startDate,
                    lastAwayDate: mutation.lastAwayDate ?? existing.lastAwayDate,
                    scopes: mutation.scopes ?? existing.scopes
                )
            }
        }
        vacationSnapshot = VacationSnapshot(
            revision: revision,
            planningDate: VacationDates.planningDate(for: Date(), in: TimeZone.current),
            planningTimeZone: vacationSnapshot.planningTimeZone,
            verifiedAt: Date(),
            windows: windows
        )
        return vacationSnapshot
    }
}
