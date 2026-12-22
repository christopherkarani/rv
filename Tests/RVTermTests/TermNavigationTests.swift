import Testing
@testable import RVTerm

/// Two views since the plain stop (18 Dec): rv asks nothing, so Needs you
/// is gone and its deep link opens Stream, where the stops are.
@Test func termView_numbersAndDeepLinks() {
    #expect(TermView.allCases.map(\.number) == [1, 2])
    #expect(TermView.allCases.map(\.deepLinkName) == ["glance", "stream"])
    for view in TermView.allCases {
        #expect(TermView(number: view.number) == view)
        #expect(TermView(deepLinkName: view.deepLinkName) == view)
    }
    #expect(TermView(deepLinkName: "Needs_You") == .stream)
    #expect(TermView(deepLinkName: "needs-you") == .stream)
    #expect(TermView(deepLinkName: "watched") == .stream)
    #expect(TermView(deepLinkName: "week") == nil)
    #expect(TermView(deepLinkName: "posture") == nil)
    #expect(TermView(deepLinkName: "now") == nil)
    #expect(TermView(number: 0) == nil)
    #expect(TermView(number: 3) == nil)
}

@Test func navigation_startsOnGlance() {
    let nav = TermNavigation()
    #expect(nav.current == .glance)
    #expect(nav.history.isEmpty)
}

@Test func navigation_digitsOpenViews() {
    var nav = TermNavigation()
    let handled1 = nav.handle(.digit(2))
    #expect(handled1)
    #expect(nav.current == .stream)
    let handled2 = nav.handle(.digit(3))
    #expect(handled2 == false)
    #expect(nav.current == .stream)
}

@Test func navigation_escapeWalksBackTheWayYouCame() {
    var nav = TermNavigation()
    nav.handle(.digit(2))
    nav.handle(.digit(1))
    #expect(nav.current == .glance)
    let handled3 = nav.handle(.escape)
    #expect(handled3)
    #expect(nav.current == .stream)
    let handled4 = nav.handle(.escape)
    #expect(handled4)
    #expect(nav.current == .glance)
    let handled5 = nav.handle(.escape)
    #expect(handled5 == false)
    #expect(nav.current == .glance)
}

@Test func navigation_escapeWithNoHistoryGoesHome() {
    var nav = TermNavigation(start: .stream)
    let handled6 = nav.handle(.escape)
    #expect(handled6)
    #expect(nav.current == .glance)
}

@Test func navigation_reopeningTheSameViewAddsNoHistory() {
    var nav = TermNavigation()
    nav.handle(.digit(2))
    nav.handle(.digit(2))
    #expect(nav.history == [.glance])
}

@Test func navigation_spaceSwapsGlanceAndStream() {
    var nav = TermNavigation()
    nav.handle(.space)
    #expect(nav.current == .stream)
    nav.handle(.space)
    #expect(nav.current == .glance)
}

@Test func navigation_tabWraps() {
    var nav = TermNavigation(start: .stream)
    nav.handle(.tab)
    #expect(nav.current == .glance)
    nav.handle(.backTab)
    #expect(nav.current == .stream)
}

@Test func navigation_historyIsBounded() {
    var nav = TermNavigation()
    for i in 0..<100 {
        nav.handle(.digit(i % 2 == 0 ? 2 : 1))
    }
    #expect(nav.history.count == TermNavigation.historyLimit)
}
