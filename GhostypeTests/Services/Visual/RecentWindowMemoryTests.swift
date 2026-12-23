import XCTest
@testable import Ghostype

/// What may be remembered of the window the user left, and where it may be used.
@MainActor
final class RecentWindowMemoryTests: XCTestCase {
    private let mail = RecentWindowMemory.App(processIdentifier: 901, bundleIdentifier: "com.apple.mail", name: "Mail")
    private let slack = RecentWindowMemory.App(processIdentifier: 902, bundleIdentifier: "com.slack", name: "Slack")

    func test_remembersTheWindowJustLeftForOtherAppsOnly() async {
        let memory = RecentWindowMemory(reader: FakeReader(window: window())) { _, _ in true }
        memory.activated(mail)
        memory.activated(slack)
        await waitUntil { !memory.section(typingIn: 902).isEmpty }
        XCTAssertEqual(memory.section(typingIn: 902), ["Seen just before in Mail:\nThe offsite moves to Thursday morning."])
        XCTAssertEqual(memory.section(typingIn: 901), [], "the window being typed in is already on screen")
    }

    func test_chatKeepsItsNewestLines() async {
        let lines = (1...100).map { "This is message number \($0)" }
        let memory = RecentWindowMemory(reader: FakeReader(window: window(lines: lines, endsAtField: true))) { _, _ in true }
        memory.activated(mail)
        memory.activated(slack)
        await waitUntil { !memory.section(typingIn: 902).isEmpty }
        let text = memory.section(typingIn: 902).first ?? ""
        XCTAssertTrue(text.hasSuffix("This is message number 100"))
        XCTAssertLessThanOrEqual(text.count, RecentWindowMemory.maximumCharacters)
    }

    func test_neverRemembersProtectedWindows() async {
        let vault = RecentWindowMemory.App(processIdentifier: 903, bundleIdentifier: "com.1password.1password", name: "1Password")
        let arc = RecentWindowMemory.App(
            processIdentifier: 905, bundleIdentifier: "company.thebrowser.Browser", name: "Arc", isBrowser: true
        )
        let cases: [(name: String, app: RecentWindowMemory.App, window: AppWindowText, site: String?)] = [
            ("password manager", vault, window(), nil),
            ("terminal", .init(processIdentifier: 904, bundleIdentifier: "com.apple.Terminal", name: "Terminal"), window(), nil),
            ("private window", mail, window(title: "Bank - Mail (Anonym)"), nil),
            ("Safari private window", mail, window(title: "Start Page, Private Browsing"), nil),
            ("browser that does not mark private windows", arc, window(), nil),
            ("untitled web page", mail, window(title: nil, urls: ["https://example.com"]), nil),
            ("disabled site", mail, window(urls: ["https://blocked.example/inbox"]), "https://blocked.example/inbox")
        ]
        for testCase in cases {
            let reader = FakeReader(window: testCase.window)
            let memory = RecentWindowMemory(reader: reader) { _, urls in !urls.contains(testCase.site ?? "-") }
            memory.activated(testCase.app)
            memory.activated(slack)
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(memory.section(typingIn: 902), [], testCase.name)
        }
    }

    func test_remembersOrdinaryBrowserWindowsWhereThePrivateMarkIsKnown() {
        let chrome = RecentWindowMemory.App(processIdentifier: 1, bundleIdentifier: "com.google.Chrome", name: "Google Chrome", isBrowser: true)
        let safari = RecentWindowMemory.App(processIdentifier: 2, bundleIdentifier: "com.apple.Safari", name: "Safari", isBrowser: true)
        let work = window(title: "Report (draft) - Google Chrome - Work")
        XCTAssertFalse(PrivateWindowDetector.isPrivate(work, app: chrome, language: "ja-JP"))
        XCTAssertTrue(PrivateWindowDetector.isPrivate(window(title: "Report - Google Chrome (シークレット)"), app: chrome, language: "ja-JP"))
        XCTAssertFalse(PrivateWindowDetector.isPrivate(window(title: "Report"), app: safari, language: "en-GB"))
        XCTAssertTrue(PrivateWindowDetector.isPrivate(window(title: "Report"), app: safari, language: "ja-JP"))
    }

    func test_followsTheUsersOwnRules() {
        let settings = GhostypeTestFixtures.settingsSnapshot(disabledAppBundleIdentifiers: ["com.apple.mail"])
        XCTAssertFalse(settings.allowsRememberingWindow(bundleIdentifier: "com.apple.mail", urls: [], disabledDomains: []))
        XCTAssertTrue(settings.allowsRememberingWindow(bundleIdentifier: "com.slack", urls: [], disabledDomains: []))
        XCTAssertFalse(settings.allowsRememberingWindow(
            bundleIdentifier: "com.slack", urls: ["https://example.com/a"], disabledDomains: ["example.com"]
        ))
        let network = GhostypeTestFixtures.settingsSnapshot(selectedEngine: .openAICompatible)
        XCTAssertFalse(network.allowsRememberingWindow(bundleIdentifier: "com.slack", urls: [], disabledDomains: []))
    }

    private func window(
        title: String? = "Inbox", urls: [String] = [], lines: [String] = ["Reply", "The offsite moves to Thursday morning."],
        endsAtField: Bool = false
    ) -> AppWindowText {
        AppWindowText(
            title: title, urls: urls, lines: lines.map { .init(text: $0, confidence: 1) },
            frame: CGRect(x: 0, y: 0, width: 800, height: 600), endsAtField: endsAtField
        )
    }
}

struct FakeReader: AppTextReading {
    var window: AppWindowText?
    func readAroundFocus(processIdentifier: pid_t) async -> AppWindowText? { window }
    func readWindow(processIdentifier: pid_t) async -> AppWindowText? { window }
}
