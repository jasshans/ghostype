import AppKit
import Foundation

/// File overview:
/// Remembers the text of the window or chat the user just left, for the first words typed in the next
/// one: reading an email, then answering about it in Slack, or moving on to another chat there. The words
/// inside pictures count too, also of one opened large and closed again. Kept in memory only, for the
/// last two apps, for ten minutes.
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

    private struct Remembered {
        let app: App
        let urls: [String]
        /// A chat keeps its newest lines, a page its first.
        let keepsEnd: Bool
        let sentences: [String]
        let expires: ContinuousClock.Instant
        var pictures: [String] = []
        var picturesExpire: ContinuousClock.Instant?
    }

    private struct Shown {
        let field: FocusedInputSessionIdentity
        let sentences: Bool
        let pictures: Bool
    }

    static let lifetime = Duration.seconds(600)
    static let maximumCharacters = 1200
    private static let maximumPictureCharacters = 400

    private let reader: any AppTextReading
    private let pictureReader: (any PictureTextReading)?
    /// Whether a text field has focus. Then its own screen reading covers the window.
    var isTyping: () -> Bool = { false }
    /// How long a click gets to open something, such as a picture.
    private let clickSettle: Duration
    /// The user's own rules: the switch, pause, disabled apps and disabled sites.
    private let isAllowed: (_ bundleIdentifier: String?, _ urls: [String]) -> Bool
    /// Keeps counting while the Mac sleeps, unlike a plain task sleep on older systems.
    private let now: () -> ContinuousClock.Instant
    private var current: App?
    /// Newest last, one per app.
    private var remembered: [Remembered] = [] { didSet { shown = nil } }
    /// Decided once per field: the text must not come and go in the prompt while the screen changes.
    private var shown: Shown?
    private var readTask: Task<Void, Never>?
    private var clickTask: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    private var observer: NSObjectProtocol?

    init(
        reader: any AppTextReading, pictureReader: (any PictureTextReading)? = nil,
        clickSettle: Duration = .seconds(1), now: @escaping () -> ContinuousClock.Instant = { .now },
        isAllowed: @escaping (_ bundleIdentifier: String?, _ urls: [String]) -> Bool
    ) {
        self.reader = reader
        self.pictureReader = pictureReader
        self.clickSettle = clickSettle
        self.now = now
        self.isAllowed = isAllowed
    }

    func start() {
        guard observer == nil else { return }
        current = NSWorkspace.shared.frontmostApplication.map(Self.app)
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { self?.activated(Self.app(app)) }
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

    /// A click may have opened a picture, which no text field's screen reading will see. Only its words
    /// are taken: the chat behind it, or one just left, is remembered on its own.
    func clicked() {
        clickTask?.cancel()
        guard pictureReader != nil, let app = current else { return }
        clickTask = Task { [weak self, clickSettle] in
            do { try await Task.sleep(for: clickSettle) } catch { return }
            guard let self, self.current == app, !self.isTyping(), let read = await self.read(app),
                  !Task.isCancelled, !read.pictures.isEmpty else { return }
            guard var known = self.remembered.first(where: { $0.app == app && self.now() < $0.expires }) else {
                return self.remember(read)
            }
            (known.pictures, known.picturesExpire) = (read.pictures, read.picturesExpire)
            self.remember(known)
        }
    }

    private func read(_ app: App) async -> Remembered? {
        guard mayRead(app, urls: []), let window = await reader.readWindow(processIdentifier: app.processIdentifier),
              mayRead(app, urls: window.urls), !PrivateWindowDetector.isPrivate(window, app: app) else { return nil }
        let expires = now() + Self.lifetime
        return Remembered(
            app: app, urls: window.urls, keepsEnd: window.endsAtField,
            sentences: Self.unique(window.lines.map(\.text), where: Self.isSentence), expires: expires,
            pictures: await pictures(in: window, of: app), picturesExpire: expires
        )
    }

    /// A window that publishes next to nothing, such as an image viewer, counts as one picture.
    private func pictures(in window: AppWindowText, of app: App) async -> [String] {
        var areas = window.pictures.sorted { $0.width * $0.height > $1.width * $1.height }
        if areas.isEmpty, window.lines.reduce(0, { $0 + $1.text.count }) < 200 { areas = [CGRect(x: 0, y: 0, width: 1, height: 1)] }
        let lines = try? await pictureReader?.lines(of: areas, in: window, processIdentifier: app.processIdentifier)
        var remaining = Self.maximumPictureCharacters
        return Array(Self.unique((lines ?? []).joined().map(\.text)) { $0.filter(\.isLetter).count >= 3 }.prefix {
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
        let window = AppWindowText(
            title: field.windowTitle, urls: urls, lines: lines.map { .init(text: $0, confidence: 1) }, frame: .zero, endsAtField: true
        )
        // Without its address a web page cannot be held against the sites that are off.
        guard !field.isSecure, !field.isIntegratedTerminal, !(app.isBrowser && urls.isEmpty),
              mayRead(app, urls: urls), !PrivateWindowDetector.isPrivate(window, app: app) else { return }
        remember(Remembered(
            app: app, urls: urls, keepsEnd: true, sentences: Self.unique(lines) { Self.isSentence($0) || Self.isPhrase($0) },
            expires: now() + Self.lifetime
        ))
    }

    func text(typingIn field: FocusedInputSessionIdentity, screen: String?) -> RecentWindowText? {
        let parts = remembered.compactMap { entry -> Remembered? in
            var entry = entry
            guard isAllowed(entry.app.bundleIdentifier, entry.urls) else { return nil }
            if entry.picturesExpire.map({ now() >= $0 }) ?? true { entry.pictures = [] }
            var sentences = now() < entry.expires ? entry.sentences : []
            if entry.app.processIdentifier == field.processIdentifier {
                // The same app may still show this very chat, and only the screen text can tell.
                if shown?.field != field {
                    guard let screen else { return nil }
                    shown = Shown(
                        field: field, sentences: Self.isShown(entry.sentences.joined(separator: "\n"), on: screen),
                        pictures: Self.isShown(entry.pictures.joined(separator: "\n"), on: screen)
                    )
                }
                if shown?.sentences == true { sentences = [] }
                if shown?.pictures == true { entry.pictures = [] }
            }
            guard !sentences.isEmpty || !entry.pictures.isEmpty else { return nil }
            return Remembered(app: entry.app, urls: entry.urls, keepsEnd: entry.keepsEnd, sentences: sentences,
                              expires: entry.expires, pictures: entry.pictures)
        }
        guard let first = parts.first, let last = parts.last else { return nil }
        let limit = Self.maximumCharacters / parts.count
        let rest = parts.dropFirst().map { "\n" + Self.heading($0.app) + "\n" + Self.body(of: $0, limit: limit - 1) }.joined()
        return RecentWindowText(
            heading: Self.heading(first.app), body: Self.body(of: first, limit: limit) + rest, keepsEnd: last.keepsEnd || parts.count > 1
        )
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
        let old = remembered.first { $0.app.processIdentifier == window.app.processIdentifier }
        // Closing a picture must not lose its words before they are used.
        if window.pictures.isEmpty, let old { (window.pictures, window.picturesExpire) = (old.pictures, old.picturesExpire) }
        remembered = remembered.filter { $0.app.processIdentifier != window.app.processIdentifier }.suffix(1) + [window]
        scheduleExpiry()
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

    private static func body(of window: Remembered, limit: Int) -> String {
        var remaining = limit - heading(window.app).count - window.pictures.reduce(0) { $0 + $1.count + 1 }
        let kept = (window.keepsEnd ? window.sentences.reversed() : window.sentences).prefix { sentence in
            remaining -= sentence.count + 1
            return remaining >= 0
        }
        return (window.keepsEnd ? kept.reversed() + window.pictures : window.pictures + kept).joined(separator: "\n")
    }

    private static func unique(_ lines: [String], where isUseful: (String) -> Bool) -> [String] {
        var seen = Set<String>()
        return lines.map { PromptContextSanitizer.sanitize($0) }.filter { isUseful($0) && seen.insert($0).inserted }
    }

    /// Menus, names and buttons say nothing about the topic; a web or mail address does.
    private static func isSentence(_ line: String) -> Bool {
        line.split(separator: " ").count >= 4 || ["www.", "://", "@"].contains(where: line.contains)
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
