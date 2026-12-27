import Testing
@testable import Brad_OS

@Suite("Recovery detail dismissal")
struct RecoveryDetailDismissalTests {
    @Test("closing clears the presenting state and dismisses the navigation stack")
    func closeClearsPresentation() {
        var isPresented = true
        var environmentDismissed = false

        RecoveryDetailCloseAction(
            closePresentation: { isPresented = false },
            dismissEnvironment: { environmentDismissed = true }
        ).perform()

        #expect(!isPresented)
        #expect(environmentDismissed)
    }
}
