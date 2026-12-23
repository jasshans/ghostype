import AppKit
import Foundation

/// File overview:
/// Remembers what the user was just looking at, for the first words typed somewhere else: an email, then
/// an answer about it in Slack; a web page, then a chat in the next tab. The words inside pictures count
/// too, also of one opened large and closed again. Kept in memory only, for the last three windows, sites
/// or chats, for ten minutes.
///
/// Never remembered: password managers and their sites, private browser windows, terminals and code
/// editors (their built-in terminals print secrets too), Ghostype itself, and any app or site where
/// Ghostype is turned off. The rules run before the text is stored.
nonisolated struct RecentWindowText: Equatable, Sendable {
    let heading: String
    let body: String
    /// A chat: when space is short its last lines stay, not its first.
    let keepsEnd: Bool
}

@MainActor
protocol RecentWindowProviding: AnyObject {
    /// The remembered window, or nil when there is none or `screen` still shows it.
    func text(typingIn field: FocusedInputSessionIdentity, screen: String?) -> RecentWindowText?
}

@MainActor
final class RecentWindowMemory: RecentWindowProviding {
    struct App: Equatable {
        let processIdentifier: Int32
        let bundleIdentifier: String?
        let name: String
        var isBrowser = false
    }

    /// One app, or one site in a browser.
    private struct Place: Hashable {
        let processIdentifier: Int32
        let host: String?
    }

    private struct Line {
        let text: String
        /// Lowest is kept first when space is short.
        let rank: Double
    }

    private struct Remembered {
        let app: App
        let urls: [String]
        /// A chat: its last lines matter most.
        let keepsEnd: Bool
        /// Handed over by the field that was left, so a later look at the window does not replace it.
        var isConversation = false
        var lines: [Line]
        let expires: ContinuousClock.Instant
        var pictures: [String] = []
        var picturesExpire: ContinuousClock.Instant?

        var place: Place {
            Place(processIdentifier: app.processIdentifier, host: urls.first.flatMap { URLComponents(string: $0)?.host })
        }
    }

    private struct Shown {
        let lines: Bool
        let pictures: Bool
    }

    static let lifetime = Duration.seconds(600)
    static let maximumCharacters = 2400
    /// A chat's last messages say what it is about. With 2,400 characters of it the model used it less.
    private static let maximumConversationCharacters = 1200
    private static let maximumPictureCharacters = 1000
    private static let maximumPlaces = 3

    private let reader: any AppTextReading
    private let pictureReader: (any PictureTextReading)?
    /// Whether a text field has focus. Then its own screen reading covers the window.
    var isTyping: () -> Bool = { false }
    /// The page just left takes a moment to read, and by then the next field is already in use.
    var onRemembered: () -> Void = {}
    /// The user's own rules: the switch, pause, disabled apps and disabled sites.
    private let isAllowed: (_ bundleIdentifier: String?, _ urls: [String]) -> Bool
    /// Keeps counting while the Mac sleeps, unlike a plain task sleep on older systems.
    private let now: () -> ContinuousClock.Instant
    private var current: App?
    /// Newest last, one per place.
    private var remembered: [Remembered] = [] { didSet { shown = [:] } }
    /// Decided once per field: the text must not come and go in the prompt while the screen changes.
    private var shown: [Place: Shown] = [:]
    private var shownField: FocusedInputSessionIdentity?
    private var readTask: Task<Void, Never>?
    private var lookTask: Task<Void, Never>?
    private var watchTask: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    private var observer: NSObjectProtocol?

    init(
        reader: any AppTextReading, pictureReader: (any PictureTextReading)? = nil,
        now: @escaping () -> ContinuousClock.Instant = { .now },
        isAllowed: @escaping (_ bundleIdentifier: String?, _ urls: [String]) -> Bool
    ) {
        self.reader = reader
        self.pictureReader = pictureReader
        self.now = now
        self.isAllowed = isAllowed
    }

    // Avoids the isolated-deinit back-deploy double-free that crashes app-hosted tests on macOS 15.
    nonisolated deinit {}

    func start() {
        guard observer == nil else { return }
        current = NSWorkspace.shared.frontmostApplication.map(Self.app)
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { self?.activated(Self.app(app)) }
        }
        // A pause of a second after scrolling or clicking: the user is looking at something.
        watchTask = Task { [weak self] in
            while (try? await Task.sleep(for: .seconds(1))) != nil {
                let quiet = [CGEventType.scrollWheel, .leftMouseUp]
                    .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? 0
                guard let self else { return }
                if (1..<2).contains(quiet) { self.looked() }
            }
        }
    }

    func activated(_ app: App) {
        let left = current
        current = app
        guard let left, left != app, mayRead(left, urls: []) else { return }
        readTask?.cancel()
        readTask = Task { [weak self] in
            guard let self, let read = await self.read(left), !Task.isCancelled else { return }
            self.remember(read)
        }
    }

    /// The user stopped to look at the front window. With a text field in use, its own screen reading sees it.
    func looked() {
        guard !isTyping(), let app = current else { return }
        lookTask?.cancel()
        lookTask = Task { [weak self] in
            guard let self, let read = await self.read(app), !Task.isCancelled, self.current == app, !self.isTyping() else { return }
            guard var chat = self.remembered.first(where: { $0.place == read.place && $0.isConversation && self.now() < $0.expires })
            else { return self.remember(read) }
            guard !read.pictures.isEmpty else { return }
            (chat.pictures, chat.picturesExpire) = (read.pictures, read.picturesExpire)
            self.remember(chat)
        }
    }

    private func read(_ app: App) async -> Remembered? {
        guard mayRead(app, urls: []), let window = await reader.readWindow(processIdentifier: app.processIdentifier),
              // Without its address a web page cannot be held against the sites that are off.
              !(app.isBrowser && window.urls.allSatisfy(\.isEmpty)),
              mayRead(app, urls: window.urls), !PrivateWindowDetector.isPrivate(window, app: app) else { return nil }
        let expires = now() + Self.lifetime
        let read = Remembered(
            app: app, urls: window.urls, keepsEnd: window.endsAtField, lines: Self.lines(of: window), expires: expires,
            pictures: await pictures(in: window, of: app), picturesExpire: expires
        )
        return read.lines.isEmpty && read.pictures.isEmpty ? nil : read
    }

    /// A page is read around its middle, where the eyes are; a chat from its newest message up.
    private static func lines(of window: AppWindowText) -> [Line] {
        // Short lines are facts in a list ("40 connections") when they stand under or over running text,
        // and menus or names anywhere else.
        let paragraphs = window.lines.filter { $0.text.count >= 60 }.compactMap(\.boundingBox)
        var seen = Set<String>()
        return window.lines.enumerated().compactMap { index, line in
            let text = PromptContextSanitizer.sanitize(line.text)
            let box = line.boundingBox
            let isInText = box.map { box in paragraphs.contains { $0.minX <= box.minX + 0.01 && box.maxX <= $0.maxX + 0.01 } } ?? false
            guard isSentence(text) || isInText && text.contains(" ") && text.filter(\.isLetter).count >= 2,
                  seen.insert(text).inserted else { return nil }
            guard !window.endsAtField else { return Line(text: text, rank: -Double(index)) }
            guard let box else { return Line(text: text, rank: Double(index)) }
            let distance = Double(box.midY - 0.5).magnitude
            return Line(text: text, rank: isInText || paragraphs.isEmpty ? distance : distance + 1)
        }
    }

    /// A window that publishes next to nothing, such as an image viewer, counts as one picture.
    private func pictures(in window: AppWindowText, of app: App) async -> [String] {
        var areas = window.pictures.sorted { $0.width * $0.height > $1.width * $1.height }
        if areas.isEmpty, window.lines.reduce(0, { $0 + $1.text.count }) < 200 { areas = [CGRect(x: 0, y: 0, width: 1, height: 1)] }
        let lines = try? await pictureReader?.lines(of: areas, in: window, processIdentifier: app.processIdentifier)
        var seen = Set<String>()
        var remaining = Self.maximumPictureCharacters
        return Array((lines ?? []).joined().map { PromptContextSanitizer.sanitize($0.text) }
            .filter { ($0.filter { $0.isLetter || $0.isNumber }.count >= 3 || Self.isPrice($0)) && seen.insert($0).inserted }
            .prefix {
                remaining -= $0.count + 1
                return remaining >= 0
            })
    }

    /// The user moved on to another chat, perhaps in the same app, where the old one can no longer be read.
    func left(_ field: FocusedInputSnapshot, screen: String, written: String) {
        let app = NSRunningApplication(processIdentifier: field.processIdentifier).map(Self.app) ?? App(
            processIdentifier: field.processIdentifier, bundleIdentifier: field.bundleIdentifier, name: field.applicationName,
            isBrowser: BrowserAppDetector.isBrowser(bundleIdentifier: field.bundleIdentifier)
        )
        let urls = field.focusedURLString.map { [$0] } ?? []
        var lines = screen.components(separatedBy: .newlines)
        if !written.isEmpty, !Self.isShown(written, on: screen) { lines += written.components(separatedBy: .newlines) }
        let window = AppWindowText(title: field.windowTitle, urls: urls, lines: [], frame: .zero)
        // Without its address a web page cannot be held against the sites that are off.
        guard !field.isSecure, !field.isIntegratedTerminal, !(app.isBrowser && urls.isEmpty),
              mayRead(app, urls: urls), !PrivateWindowDetector.isPrivate(window, app: app) else { return }
        var seen = Set<String>()
        let kept = lines.map { PromptContextSanitizer.sanitize($0) }
            .filter { (Self.isSentence($0) || Self.isPhrase($0)) && seen.insert($0).inserted }
        guard !kept.isEmpty else { return }
        remember(Remembered(
            app: app, urls: urls, keepsEnd: true, isConversation: true,
            lines: kept.enumerated().map { Line(text: $1, rank: -Double($0)) }, expires: now() + Self.lifetime
        ))
    }

    func text(typingIn field: FocusedInputSessionIdentity, screen: String?) -> RecentWindowText? {
        if shownField != field { (shownField, shown) = (field, [:]) }
        let parts = remembered.compactMap { visible($0, typingIn: field, screen: screen) }.suffix(2)
        guard let first = parts.first, let last = parts.last else { return nil }
        // Two places share the space, a page more than a chat and the newer page more than the one before it,
        // and what one does not need goes to the other.
        let total = Self.maximumCharacters
        let isOnly = parts.count == 1
        let share = first.isConversation && last.isConversation ? total / 2 : last.isConversation ? total * 2 / 3 : total / 3
        let body = Self.body(of: first, limit: isOnly ? total : max(share, total - Self.size(of: last)))
        guard !isOnly else { return RecentWindowText(heading: Self.heading(first.app), body: body, keepsEnd: first.keepsEnd) }
        let rest = Self.body(of: last, limit: max(total - share, total - Self.size(of: first)) - 1)
        return RecentWindowText(
            heading: Self.heading(first.app), body: body + "\n" + Self.heading(last.app) + "\n" + rest, keepsEnd: true
        )
    }

    /// What is left of `place` once expired text and text that is on screen anyway are taken out.
    private func visible(_ place: Remembered, typingIn field: FocusedInputSessionIdentity, screen: String?) -> Remembered? {
        guard isAllowed(place.app.bundleIdentifier, place.urls) else { return nil }
        var rest = place
        if now() >= place.expires { rest.lines = [] }
        if place.picturesExpire.map({ now() >= $0 }) ?? true { rest.pictures = [] }
        if place.app.processIdentifier == field.processIdentifier {
            // The same app may still show this very chat, and only the screen text can tell.
            if shown[place.place] == nil {
                guard let screen else { return nil }
                shown[place.place] = Shown(
                    lines: Self.isShown(place.lines.map(\.text).joined(separator: "\n"), on: screen),
                    pictures: Self.isShown(place.pictures.joined(separator: "\n"), on: screen)
                )
            }
            if shown[place.place]?.lines == true { rest.lines = [] }
            if shown[place.place]?.pictures == true { rest.pictures = [] }
        }
        return rest.lines.isEmpty && rest.pictures.isEmpty ? nil : rest
    }

    /// Whether at least half of the sentences of `text` are also in `screen`.
    static func isShown(_ text: String, on screen: String) -> Bool {
        let screen = screen.lowercased()
        let lines = text.lowercased().components(separatedBy: .newlines).filter { !$0.isEmpty }
        let sentences = lines.filter(isSentence)
        let compared = sentences.isEmpty ? lines : sentences
        return compared.filter(screen.contains).count * 2 >= compared.count
    }

    private func mayRead(_ app: App, urls: [String]) -> Bool {
        app.processIdentifier != ProcessInfo.processInfo.processIdentifier
            // Reading Calendar's tree closes its open event editor (see `CalendarAccessibilityCapturePolicy`).
            && app.bundleIdentifier != CalendarAccessibilityCapturePolicy.calendarBundleIdentifier
            && !Self.showsSecrets(bundleIdentifier: app.bundleIdentifier, urls: urls)
            && isAllowed(app.bundleIdentifier, urls)
    }

    private static func showsSecrets(bundleIdentifier: String?, urls: [String]) -> Bool {
        let bundle = bundleIdentifier?.lowercased() ?? ""
        let editors = AppSurfaceClassifier.codeEditorBundlePrefixes + ["com.vscodium", "com.todesktop."]
        let vaults = SecureFieldDetector.passwordManagerMarkers + ["pass.proton.me", "passwords.google.com", "password-manager"]
        return SecureFieldDetector.isPasswordManager(bundleIdentifier)
            || TerminalAppDetector.isTerminal(bundleIdentifier: bundleIdentifier)
            || editors.contains(where: bundle.hasPrefix)
            || urls.contains { url in
                let host = URLComponents(string: url)?.host?.lowercased() ?? ""
                return vaults.contains(where: host.contains)
            }
    }

    private func remember(_ window: Remembered) {
        var window = window
        let old = remembered.first { $0.place == window.place }
        // Closing a picture must not lose its words before they are used.
        if window.pictures.isEmpty, let old { (window.pictures, window.picturesExpire) = (old.pictures, old.picturesExpire) }
        remembered = remembered.filter { $0.place != window.place }.suffix(Self.maximumPlaces - 1) + [window]
        scheduleExpiry()
        onRemembered()
    }

    private func scheduleExpiry() {
        expiryTask?.cancel()
        guard !remembered.isEmpty else { return }
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60), clock: .continuous) } catch { return }
            guard let self else { return }
            let isOld = { (time: ContinuousClock.Instant?) in time.map { self.now() >= $0 } ?? true }
            if self.remembered.contains(where: { isOld($0.expires) && isOld($0.picturesExpire) }) {
                self.remembered.removeAll { isOld($0.expires) && isOld($0.picturesExpire) }
            }
            self.scheduleExpiry()
        }
    }

    private static func heading(_ app: App) -> String { "Seen just before in \(app.name):" }

    private static func size(of window: Remembered) -> Int {
        let all = (window.lines.map(\.text) + window.pictures).reduce(heading(window.app).count + 1) { $0 + $1.count + 1 }
        return window.isConversation ? min(all, maximumConversationCharacters) : all
    }

    private static func body(of window: Remembered, limit: Int) -> String {
        var remaining = limit - heading(window.app).count - window.pictures.reduce(0) { $0 + $1.count + 1 }
        // A long post that does not fit must not take the short comment under it along.
        if window.isConversation { remaining = min(remaining, maximumConversationCharacters) }
        let kept = window.lines.indices.sorted { window.lines[$0].rank < window.lines[$1].rank }.filter { index in
            let length = window.lines[index].text.count + 1
            guard length <= remaining else { return false }
            remaining -= length
            return true
        }.sorted().map { window.lines[$0].text }
        return (window.keepsEnd ? kept + window.pictures : window.pictures + kept).joined(separator: "\n")
    }

    private static func isPrice(_ line: String) -> Bool {
        line.contains(/\p{Sc}\s?\d|\d\s?(\p{Sc}|%|(lei|ron|eur|usd|gbp)\b)/.ignoresCase())
    }

    /// Menus, names and buttons say nothing about the topic; a price, a web or a mail address does.
    private static func isSentence(_ line: String) -> Bool {
        line.split(separator: " ").count >= 4 || ["www.", "://", "@"].contains(where: line.contains) || isPrice(line)
    }

    /// Short, but more than a name or a time. For text read around a field, which has few menus.
    private static func isPhrase(_ line: String) -> Bool {
        line.contains(" ") && line.filter(\.isLetter).count >= 10
    }

    private static func app(_ application: NSRunningApplication) -> App {
        // Any app that can be the default browser counts, so an unknown browser is recognised as one.
        let browsers = URL(string: "https://example.com").map(NSWorkspace.shared.urlsForApplications(toOpen:)) ?? []
        return App(
            processIdentifier: application.processIdentifier, bundleIdentifier: application.bundleIdentifier,
            name: application.localizedName ?? "another app",
            isBrowser: BrowserAppDetector.isBrowser(bundleIdentifier: application.bundleIdentifier)
                || browsers.contains { $0 == application.bundleURL }
        )
    }
}

/// Whether a window title marks a private browsing window. Broad on purpose, like
/// `SecureFieldDetector`: a page about privacy is merely not remembered.
nonisolated enum PrivateWindowDetector {
    private static let words = ["incognito", "inkognito", "inprivate", "private browsing", "privat", "privé", "privad", "anonim"]

    /// Browsers that put the mode after their own name in the title, whatever the language.
    private static let nameSuffixBrowsers = ["com.google.chrome", "com.microsoft.edgemac", "org.chromium."]
    /// Browsers that spell the mode out in the system's language, and the languages `words` covers.
    /// Firefox is left out: its language is its own, so a missing word there proves nothing.
    private static let translatedBrowsers = ["com.apple.safari", "com.brave.browser"]
    private static let languages: Set<String> = ["en", "de", "fr", "es", "it", "pt", "ro", "nl"]

    static func isPrivate(
        _ window: AppWindowText, app: RecentWindowMemory.App, language: String? = Locale.preferredLanguages.first
    ) -> Bool {
        // Some browsers do not mark a private window, so any browser not listed here counts as private.
        if app.isBrowser, !marksPrivateWindows(app.bundleIdentifier, language: language) { return true }
        // A web page without a title gives nothing to tell a private window by, so it counts as one.
        guard let title = window.title?.lowercased(), !title.isEmpty else { return app.isBrowser || !window.urls.isEmpty }
        if words.contains(where: title.contains) { return true }
        // "Page - Google Chrome (Anonym)"
        return title.hasSuffix(")") && title.contains("\(app.name.lowercased()) (")
    }

    private static func marksPrivateWindows(_ bundleIdentifier: String?, language: String?) -> Bool {
        guard let bundle = bundleIdentifier?.lowercased() else { return false }
        if nameSuffixBrowsers.contains(where: bundle.hasPrefix) { return true }
        return translatedBrowsers.contains(where: bundle.hasPrefix) && languages.contains(String((language ?? "").prefix(2)))
    }
}

extension SuggestionSettingsSnapshot {
    /// The user's rules for reading a window they are not typing in: the same switches that turn off
    /// suggestions and screen context. Only the Open Source engine uses the text, so nothing is read for the others.
    func allowsRememberingWindow(
        bundleIdentifier: String?, urls: [String], disabledDomains: Set<String> = PerDomainDisableSettings.disabledDomains()
    ) -> Bool {
        isGloballyEnabled && !isTemporarilyPaused && !isFastModeEnabled && selectedEngine == .llamaOpenSource
            && !disabledAppBundleIdentifiers.contains(bundleIdentifier ?? "")
            && !urls.contains {
                BrowserDomain.isHostDisabled(BrowserDomain.host(fromURLString: $0), disabledDomains: disabledDomains)
            }
    }
}
