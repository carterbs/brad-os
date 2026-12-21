import Testing
@testable import BradOSCore

@Suite("LiftingWeightFormatter")
struct LiftingWeightFormatterTests {
    @Test("Preserves fractional pounds")
    func preservesFractionalPounds() {
        #expect(LiftingWeightFormatter.format(47.5) == "47.5")
        #expect(LiftingWeightFormatter.format(47.25) == "47.25")
        #expect(LiftingWeightFormatter.format(47.125) == "47.125")
    }

    @Test("Omits decimal suffix for whole pounds")
    func omitsDecimalSuffixForWholePounds() {
        #expect(LiftingWeightFormatter.format(50) == "50")
    }
}
