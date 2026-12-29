import Foundation
import Testing
@testable import Brad_OS

@Suite("Vacation presentation copy")
struct VacationPresentationTests {
    @Test("scope copy names only the workflows that are paused")
    func scopeCopyNamesOnlySelectedWorkflows() {
        #expect(VacationCopy.scopeSummary(training: true, meals: true) == "Training and meal planning paused")
        #expect(VacationCopy.scopeSummary(training: true, meals: false) == "Scheduled training paused")
        #expect(VacationCopy.scopeSummary(training: false, meals: true) == "Meal planning paused")
        #expect(VacationCopy.scopeSummary(training: false, meals: false) == "No scopes selected")
    }

    @Test("return copy follows the selected scopes and return date")
    func returnCopyFollowsScopes() {
        #expect(
            VacationCopy.returnSummary(training: true, meals: true, returnDate: "Mon, Jan 25")
                == "Regular plans resume Mon, Jan 25."
        )
        #expect(
            VacationCopy.returnSummary(training: true, meals: false, returnDate: "Mon, Jan 25")
                == "Scheduled training resumes Mon, Jan 25."
        )
        #expect(
            VacationCopy.returnSummary(training: false, meals: true, returnDate: "Mon, Jan 25")
                == "Meal planning resumes Mon, Jan 25."
        )
        #expect(VacationCopy.returnSummary(training: false, meals: false, returnDate: "Mon, Jan 25") == nil)
    }

    @Test("banner titles distinguish planned, active, and ended states")
    func bannerTitles() {
        #expect(VacationCopy.bannerTitle(for: "upcoming") == "Vacation planned")
        #expect(VacationCopy.bannerTitle(for: "active") == "Vacation mode")
        #expect(VacationCopy.bannerTitle(for: "returned") == "Vacation ended")
        #expect(VacationCopy.bannerTitle(for: "off") == nil)
        #expect(VacationCopy.bannerTitle(for: "unknown") == nil)
    }

    @Test("ride coverage never turns unknown data into no plans")
    func coverageCopy() {
        #expect(VacationCopy.coverageDetail(status: "complete", unknownCount: 0) == "Ride calendar coverage is complete.")
        #expect(
            VacationCopy.coverageDetail(status: "partial", unknownCount: 2)
                == "Ride calendar coverage is partial. 2 dates are unknown."
        )
        #expect(
            VacationCopy.coverageDetail(status: "unknown", unknownCount: 4)
                == "Ride calendar coverage is unknown. Refresh Intervals.icu before relying on this preview."
        )
    }

    @Test("stale, conflict, and unavailable copy keep saved state truthful")
    func truthfulStatusCopy() {
        let verified = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(VacationCopy.staleStatus(verifiedAt: verified, locale: Locale(identifier: "en_US_POSIX")).hasPrefix("Saved vacation · last verified "))
        #expect(VacationCopy.conflictMessage == "Vacation changed on another device. Review the latest dates before saving.")
        #expect(VacationCopy.unavailableMutationMessage == "Can’t save vacation changes right now. Your saved vacation is unchanged.")
    }
}
