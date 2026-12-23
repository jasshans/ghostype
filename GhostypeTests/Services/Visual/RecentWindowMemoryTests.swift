import XCTest
@testable import Ghostype

/// What may be remembered of the window the user left, and where it may be used.
@MainActor
final class RecentWindowMemoryTests: XCTestCase {
    private func field(_ processIdentifier: Int32) -> FocusedInputSessionIdentity {
        .init(processIdentifier: processIdentifier, bundleIdentifier: "x", focusChangeSequence: 1, focusedURLString: nil, windowTitle: nil)
    }

    private let mail = RecentWindowMemory.App(processIdentifier: 901, bundleIdentifier: "com.apple.mail", name: "Mail")
    private let slack = RecentWindowMemory.App(processIdentifier: 902, bundleIdentifier: "com.slack", name: "Slack")

    func test_remembersTheWindowJustLeftForOtherAppsOnly() async {
        let memory = RecentWindowMemory(reader: FakeReader(window: window())) { _, _ in true }
        memory.activated(mail)
        memory.activated(slack)
        await waitUntil { memory.text(typingIn: field(902), screen: nil) != nil }
        XCTAssertEqual(memory.text(typingIn: field(902), screen: nil), RecentWindowText(
            heading: "Seen just before in Mail:", body: "The offsite moves to Thursday morning.", keepsEnd: false
        ))
        XCTAssertNil(memory.text(typingIn: field(901), screen: "The offsite moves to Thursday morning."), "the window being typed in is already on screen")
    }

    /// Two chats in one app: the old one can no longer be read once the new one shows.
    func test_carriesTheLastChatIntoTheNextOneInTheSameApp() throws {
        let memory = RecentWindowMemory(reader: FakeReader(window: window())) { _, _ in true }
        let chat = GhostypeTestFixtures.focusedInputSnapshot(precedingText: "", windowTitle: "Ana")
        memory.left(chat, screen: "Ne vedem vineri la ora sase\nOK", written: "Aduc eu tortul de la cofetarie")
        let next = FocusedInputSessionIdentity(
            processIdentifier: chat.processIdentifier, bundleIdentifier: chat.bundleIdentifier, focusChangeSequence: 9,
            focusedURLString: nil, windowTitle: "Mihai")
        XCTAssertNil(memory.text(typingIn: next, screen: nil), "nothing yet tells the two chats apart")
        let text = try XCTUnwrap(memory.text(typingIn: next, screen: "Ce faci in weekend, iesim undeva?"))
        XCTAssertEqual(text.body, "Ne vedem vineri la ora sase\nAduc eu tortul de la cofetarie")

        // Back in the first chat its text is on screen, and stays out even as the chat scrolls.
        let back = FocusedInputSessionIdentity(
            processIdentifier: chat.processIdentifier, bundleIdentifier: chat.bundleIdentifier, focusChangeSequence: 10,
            focusedURLString: nil, windowTitle: "Ana")
        XCTAssertNil(memory.text(typingIn: back, screen: "Ne vedem vineri la ora sase\nAltceva"))
        XCTAssertNil(memory.text(typingIn: back, screen: "Altceva"))
    }

    /// A photo open in a viewer publishes no text at all; a chat behind a photo publishes only the chat.
    func test_carriesTheWordsOfAPictureFromAnotherApp() async {
        for lines in [[], ["Ana found this one for the trip"]] {
            let words = ["Foldable Charger", "25", "$149.99", "www.mobileorigin.com"]
            var viewer = window(lines: lines)
            if !lines.isEmpty { viewer.pictures = [CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.5)] }
            let memory = RecentWindowMemory(reader: FakeReader(window: viewer), pictureReader: FakePictures(words: words)) { _, _ in true }
            memory.activated(mail)
            memory.activated(slack)
            await waitUntil { memory.text(typingIn: field(902), screen: nil) != nil }
            XCTAssertEqual(
                memory.text(typingIn: field(902), screen: nil)?.body,
                (["Foldable Charger", "$149.99", "www.mobileorigin.com"] + lines).joined(separator: "\n")
            )
        }
    }

    /// The picture is closed again before typing, and the chat behind it is on screen.
    func test_carriesAPictureOpenedAndClosedInTheSameApp() async {
        var viewer = window(lines: ["Ana found this one for the trip"])
        viewer.pictures = [CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.5)]
        let memory = RecentWindowMemory(
            reader: FakeReader(window: viewer), pictureReader: FakePictures(words: ["Foldable Charger"])
        ) { _, _ in true }
        memory.activated(mail)
        var isTyping = true
        memory.isTyping = { isTyping }
        memory.looked()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertNil(memory.text(typingIn: field(902), screen: nil), "a focused field's own reading covers the window")
        isTyping = false
        memory.looked()
        await waitUntil { memory.text(typingIn: field(902), screen: nil) != nil }
        XCTAssertEqual(memory.text(typingIn: field(901), screen: "Ana found this one for the trip")?.body, "Foldable Charger")
    }

    /// A feed with a list in the middle: its short facts count, the menu beside it does not, and the top of
    /// a long page is not what the user was reading.
    func test_carriesTheShortFactsInTheMiddleOfAPage() async throws {
        var page = window(title: "Deals - Google Chrome", urls: ["https://deals.example/"], lines: [])
        func add(_ text: String, x: Double, y: Double, width: Double) {
            page.lines.append(.init(text: text, confidence: 1, boundingBox: CGRect(x: x, y: y, width: width, height: 0.02)))
        }
        add("Custom Feeds", x: 0.01, y: 0.5, width: 0.1)
        for index in 0..<30 {
            add("An older post number \(index) that somebody wrote about a very different topic on this site today", x: 0.2, y: 0.95 - Double(index) * 0.012, width: 0.5)
        }
        add("Get 15 months of the unlimited plan for a much lower price. Your plan includes:", x: 0.2, y: 0.55, width: 0.5)
        add("40 connections", x: 0.22, y: 0.5, width: 0.1)
        add("Share", x: 0.3, y: 0.45, width: 0.05)
        let chrome = RecentWindowMemory.App(processIdentifier: 901, bundleIdentifier: "com.google.Chrome", name: "Google Chrome", isBrowser: true)
        let memory = RecentWindowMemory(reader: FakeReader(window: page)) { _, _ in true }
        memory.activated(chrome)
        memory.looked()
        // Another tab of the same browser counts as another place.
        await waitUntil { memory.text(typingIn: field(901), screen: "Do you have a question?") != nil }
        let body = try XCTUnwrap(memory.text(typingIn: field(901), screen: "Do you have a question?")?.body)
        XCTAssertTrue(body.hasSuffix("Your plan includes:\n40 connections"))
        XCTAssertFalse(body.contains("Custom Feeds"))
        XCTAssertFalse(body.contains("post number 0 "))
    }

    /// A look at the next chat of the same app must not replace what was handed over from the last one.
    func test_aLookAtTheWindowKeepsTheChatJustLeft() async {
        let memory = RecentWindowMemory(reader: FakeReader(window: window(lines: ["Mihai wants to know your plans"]))) { _, _ in true }
        memory.activated(slack)
        memory.left(
            GhostypeTestFixtures.focusedInputSnapshot(bundleIdentifier: "com.slack", processIdentifier: 902, precedingText: "", windowTitle: "Ana"),
            screen: "Do we meet on Friday evening?", written: "")
        memory.looked()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(
            memory.text(typingIn: field(902), screen: "Mihai wants to know your plans")?.body, "Do we meet on Friday evening?")
    }

    /// A post with a picture, and the chat left before it: the short comment under the post has the answer.
    func test_aLongPostDoesNotTakeTheCommentUnderItAlong() async throws {
        let post = String(repeating: "I have posted about this app before. ", count: 25)
        let comment = "Bro just use Cutlass instead"
        var page = window(lines: [post, comment])
        page.pictures = [CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.5)]
        let words = (1...12).map { "Setting number \($0) of the picture" }
        let memory = RecentWindowMemory(reader: FakeReader(window: page), pictureReader: FakePictures(words: words)) { _, _ in true }
        memory.activated(mail)
        memory.activated(slack)
        await waitUntil { memory.text(typingIn: field(902), screen: nil) != nil }
        let older = (1...40).map { "An older message number \($0) of this chat" }
        memory.left(
            GhostypeTestFixtures.focusedInputSnapshot(bundleIdentifier: "com.slack", processIdentifier: 902, precedingText: "", windowTitle: "Ana"),
            screen: older.joined(separator: "\n"), written: "")
        let text = try XCTUnwrap(memory.text(typingIn: field(902), screen: "Something else entirely"))
        XCTAssertTrue(text.body.contains(comment))
        XCTAssertTrue(text.body.hasSuffix("An older message number 40 of this chat"))
        XCTAssertLessThanOrEqual(text.heading.count + 1 + text.body.count, RecentWindowMemory.maximumCharacters)
    }

    /// Losing focus for a moment in the app being typed in used to push out what was read elsewhere.
    func test_theAppBeingTypedInDoesNotPushOutTheOneBefore() async throws {
        let memory = RecentWindowMemory(reader: FakeReader(window: window())) { _, _ in true }
        memory.activated(mail)
        memory.activated(slack)
        await waitUntil { memory.text(typingIn: field(902), screen: nil) != nil }
        let chat = GhostypeTestFixtures.focusedInputSnapshot(
            bundleIdentifier: "com.slack", processIdentifier: 902, precedingText: "", windowTitle: "Ana")
        memory.left(chat, screen: "Do we meet on Friday evening?", written: "")
        let same = try XCTUnwrap(memory.text(typingIn: field(902), screen: "Do we meet on Friday evening?"))
        XCTAssertEqual(same.body, "The offsite moves to Thursday morning.")
        memory.left(chat, screen: "Do we meet on Friday evening?", written: "")
        let other = try XCTUnwrap(memory.text(typingIn: field(902), screen: "Another chat about something else"))
        XCTAssertTrue(other.body.contains("The offsite moves to Thursday morning.\nSeen just before in "))
        XCTAssertTrue(other.body.hasSuffix("Do we meet on Friday evening?"))
    }

    func test_neverCarriesProtectedFields() {
        let memory = RecentWindowMemory(reader: FakeReader(window: window())) { _, urls in !urls.contains("https://blocked.example/a") }
        func chat(bundle: String = "com.slack", secure: Bool = false, terminal: Bool = false, url: String? = nil, title: String = "Chat")
            -> FocusedInputSnapshot {
            GhostypeTestFixtures.focusedInputSnapshot(
                bundleIdentifier: bundle, processIdentifier: 99_999, precedingText: "", isSecure: secure, isIntegratedTerminal: terminal,
                focusedURLString: url, windowTitle: title)
        }
        let blocked = [
            chat(secure: true), chat(terminal: true), chat(bundle: "com.apple.Terminal"), chat(bundle: "com.1password.1password"),
            chat(url: "https://blocked.example/a"), chat(bundle: "com.google.Chrome"),
            chat(bundle: "com.google.Chrome", url: "https://fine.example", title: "Bank - Google Chrome (Incognito)")
        ]
        for field in blocked {
            memory.left(field, screen: "The offsite moves to Thursday morning.", written: "")
            XCTAssertNil(memory.text(typingIn: self.field(902), screen: nil), "\(field.bundleIdentifier) \(field.windowTitle ?? "")")
        }
        memory.left(chat(), screen: "The offsite moves to Thursday morning.", written: "")
        XCTAssertNotNil(memory.text(typingIn: field(902), screen: nil))
    }

    func test_chatKeepsItsNewestLines() async throws {
        let lines = (1...100).map { "This is message number \($0)" }
        let memory = RecentWindowMemory(reader: FakeReader(window: window(lines: lines, endsAtField: true))) { _, _ in true }
        memory.activated(mail)
        memory.activated(slack)
        await waitUntil { memory.text(typingIn: field(902), screen: nil) != nil }
        let text = try XCTUnwrap(memory.text(typingIn: field(902), screen: nil))
        XCTAssertTrue(text.body.hasSuffix("This is message number 100"))
        XCTAssertLessThanOrEqual(text.heading.count + 1 + text.body.count, RecentWindowMemory.maximumCharacters)

        // A prompt too small for all of it also keeps the newest message.
        let prompt = BaseCompletionPromptRenderer.prompt(
            prefixText: "Sounds good, see you ", applicationName: "Slack", userName: nil, trailingText: "",
            customRules: [], extendedContext: nil, languageInstruction: nil, clipboardContext: nil,
            visualContextSummary: nil, recentWindow: text, tokenBudget: 150
        )
        XCTAssertTrue(prompt.contains("Seen just before in Mail:"))
        XCTAssertTrue(prompt.contains("This is message number 100"))
        XCTAssertFalse(prompt.contains("This is message number 70\n"))
    }

    /// The limit counts time the Mac spent asleep, and does not depend on a timer firing.
    func test_forgetsAfterTenMinutes() async {
        var now = ContinuousClock.now
        let memory = RecentWindowMemory(reader: FakeReader(window: window()), now: { now }, isAllowed: { _, _ in true })
        memory.activated(mail)
        memory.activated(slack)
        await waitUntil { memory.text(typingIn: field(902), screen: nil) != nil }
        now += .seconds(601)
        XCTAssertNil(memory.text(typingIn: field(902), screen: nil))
    }

    func test_neverRemembersProtectedWindows() async {
        let vault = RecentWindowMemory.App(processIdentifier: 903, bundleIdentifier: "com.1password.1password", name: "1Password")
        let arc = RecentWindowMemory.App(
            processIdentifier: 905, bundleIdentifier: "company.thebrowser.Browser", name: "Arc", isBrowser: true
        )
        let cases: [(name: String, app: RecentWindowMemory.App, window: AppWindowText, site: String?)] = [
            ("password manager", vault, window(), nil),
            ("terminal", .init(processIdentifier: 904, bundleIdentifier: "com.apple.Terminal", name: "Terminal"), window(), nil),
            ("Calendar", .init(processIdentifier: 906, bundleIdentifier: "com.apple.iCal", name: "Calendar"), window(), nil),
            ("code editor", .init(processIdentifier: 907, bundleIdentifier: "com.microsoft.VSCode", name: "Code"), window(), nil),
            ("password manager site", mail, window(urls: ["https://vault.bitwarden.com/#/vault"]), nil),
            ("private window", mail, window(title: "Bank - Mail (Anonym)"), nil),
            ("Safari private window", mail, window(title: "Start Page, Private Browsing"), nil),
            ("browser that does not mark private windows", arc, window(), nil),
            ("browser that gave no address", .init(
                processIdentifier: 908, bundleIdentifier: "com.google.Chrome", name: "Google Chrome", isBrowser: true
            ), window(), nil),
            ("untitled web page", mail, window(title: nil, urls: ["https://example.com"]), nil),
            ("disabled site", mail, window(urls: ["https://blocked.example/inbox"]), "https://blocked.example/inbox")
        ]
        for testCase in cases {
            let reader = FakeReader(window: testCase.window)
            let memory = RecentWindowMemory(reader: reader) { _, urls in !urls.contains(testCase.site ?? "-") }
            memory.activated(testCase.app)
            memory.activated(slack)
            for _ in 0..<20 { await Task.yield() }
            XCTAssertNil(memory.text(typingIn: field(902), screen: nil), testCase.name)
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
        let firefox = RecentWindowMemory.App(processIdentifier: 3, bundleIdentifier: "org.mozilla.firefox", name: "Firefox", isBrowser: true)
        XCTAssertTrue(PrivateWindowDetector.isPrivate(window(title: "Report"), app: firefox, language: "en-GB"))
    }

    func test_followsTheUsersOwnRules() {
        let settings = GhostypeTestFixtures.settingsSnapshot(disabledAppBundleIdentifiers: ["com.apple.mail"])
        XCTAssertFalse(settings.allowsRememberingWindow(bundleIdentifier: "com.apple.mail", urls: [], disabledDomains: []))
        XCTAssertTrue(settings.allowsRememberingWindow(bundleIdentifier: "com.slack", urls: [], disabledDomains: []))
        XCTAssertFalse(settings.allowsRememberingWindow(
            bundleIdentifier: "com.slack", urls: ["https://example.com/a"], disabledDomains: ["example.com"]
        ))
        for engine in [SuggestionEngineKind.openAICompatible, .appleIntelligence] {
            let other = GhostypeTestFixtures.settingsSnapshot(selectedEngine: engine)
            XCTAssertFalse(other.allowsRememberingWindow(bundleIdentifier: "com.slack", urls: [], disabledDomains: []))
        }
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

@MainActor
private struct FakePictures: PictureTextReading {
    let words: [String]
    func lines(of pictures: [CGRect], in window: AppWindowText, processIdentifier: pid_t) async throws -> [[OCRTextHygiene.OCRLine]] {
        pictures.map { _ in words.map { .init(text: $0, confidence: 1) } }
    }
}
