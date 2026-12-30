import SwiftUI
import Testing
@testable import Brad_OS

@Suite("Main tab retention")
struct MainTabViewTests {
    @Test("A direct launch mounts only the selected page before the first appearance callback")
    func directLaunch() {
        let pages = MainTabPages()

        #expect(pages.visibility(of: .meals, selection: .meals) == .active)
        #expect(pages.visibility(of: .today, selection: .meals) == .unvisited)
        #expect(pages.visibility(of: .health, selection: .meals) == .unvisited)
        #expect(pages.visibility(of: .profile, selection: .meals) == .unvisited)
    }

    @Test("Switching repeatedly retains visited pages and activates only one at a time")
    func switchingTabs() {
        var pages = MainTabPages()
        let sequence: [MainTab] = [.today, .health, .meals, .health, .meals, .meals, .today]
        var visited = Set<MainTab>()

        for selection in sequence {
            let mounted = TabItem.allCases.map(\.mainTab)
            let active = mounted.filter { pages.visibility(of: $0, selection: selection) == .active }
            #expect(active == [selection])
            for tab in visited where tab != selection {
                #expect(pages.visibility(of: tab, selection: selection) == .retained)
            }
            #expect(pages.visibility(of: .profile, selection: selection) == .unvisited)
            pages.recordVisit(selection)
            visited.insert(selection)
        }
    }

    @Test("Screens presented without a tab host are active")
    func standalonePresentation() {
        #expect(EnvironmentValues().isTabActive)
    }
}
