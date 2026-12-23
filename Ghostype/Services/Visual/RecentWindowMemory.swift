import AppKit
import Foundation

/// File overview:
/// Remembers the text of the window or chat the user just left, for the first words typed in the next
/// one: reading an email, then answering about it in Slack, or moving on to another chat there. Kept
/// in memory only, one window at a time, for ten minutes.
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
        let text: RecentWindowText
        let expires: ContinuousClock.Instant
    }

    static let lifetime = Duration.seconds(600)
    static let maximumCharacters = 1200

    private let reader: any AppTextReading
    /// The user's own rules: the switch, pause, disabled apps and disabled sites.
    private let isAllowed: (_ bundleIdentifier: String?, _ urls: [String]) -> Bool
    /// Keeps counting while the Mac sleeps, unlike a plain task sleep on older systems.
    private let now: () -> ContinuousClock.Instant
    private var current: App?
    private var remembered: Remembered? { didSet { shownVerdict = nil } }
    /// Decided once per field: the text must not come and go in the prompt while the screen changes.
    private var shownVerdict: (field: FocusedInputSessionIdentity, isShown: Bool)?
    private var readTask: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    private var observer: NSObjectProtocol?

    init(
        reader: any AppTextReading, now: @escaping () -> ContinuousClock.Instant = { .now },
        isAllowed: @escaping (_ bundleIdentifier: String?, _ urls: [String]) -> Bool
    ) {
        self.reader = reader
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
        readTask = Task { [weak self, reader] in
            let window = await reader.readWindow(processIdentifier: left.processIdentifier)
            guard !Task.isCancelled, let self, let window, self.mayRead(left, urls: window.urls),
                  !PrivateWindowDetector.isPrivate(window, app: left),
                  let text = Self.text(from: window, app: left) else { return }
            self.remember(Remembered(app: left, urls: window.urls, text: text, expires: self.now() + Self.lifetime))
        }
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
              mayRead(app, urls: urls), !PrivateWindowDetector.isPrivate(window, app: app),
              let text = Self.text(from: window, app: app) else { return }
        remember(Remembered(app: app, urls: urls, text: text, expires: now() + Self.lifetime))
    }

    func text(typingIn field: FocusedInputSessionIdentity, screen: String?) -> RecentWindowText? {
        guard let remembered, now() < remembered.expires,
              isAllowed(remembered.app.bundleIdentifier, remembered.urls) else { return nil }
        guard remembered.app.processIdentifier == field.processIdentifier else { return remembered.text }
        if shownVerdict?.field != field {
            // The same app may still show this very chat, and only the screen text can tell.
            guard let screen else { return nil }
            shownVerdict = (field, Self.isShown(remembered.text.body, on: screen))
        }
        return shownVerdict?.isShown == false ? remembered.text : nil
    }

    /// Whether at least half of the sentences of `text` are also in `screen`.
    static func isShown(_ text: String, on screen: String) -> Bool {
        let screen = screen.lowercased()
        let sentences = text.lowercased().components(separatedBy: .newlines).filter { $0.split(separator: " ").count >= 4 }
        return sentences.filter(screen.contains).count * 2 >= sentences.count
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
        remembered = window
        expiryTask?.cancel()
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.lifetime, clock: .continuous) } catch { return }
            self?.remembered = nil
        }
    }

    /// Sentences only: menus, names and buttons say nothing about the topic. A chat keeps its newest
    /// lines, a page its first.
    private static func text(from window: AppWindowText, app: App) -> RecentWindowText? {
        var seen = Set<String>()
        let sentences = window.lines.map { PromptContextSanitizer.sanitize($0.text) }
            .filter { $0.split(separator: " ").count >= 4 && seen.insert($0).inserted }
        let heading = "Seen just before in \(app.name):"
        var remaining = maximumCharacters - heading.count
        let kept = (window.endsAtField ? sentences.reversed() : sentences).prefix { sentence in
            remaining -= sentence.count + 1
            return remaining >= 0
        }
        guard !kept.isEmpty else { return nil }
        let body = (window.endsAtField ? kept.reversed() : Array(kept)).joined(separator: "\n")
        return RecentWindowText(heading: heading, body: body, keepsEnd: window.endsAtField)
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
