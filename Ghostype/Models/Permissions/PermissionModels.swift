import Foundation

/// File overview:
/// Centralizes Ghostype's permission metadata in one place.
///
/// Before this file, permission titles, subtitles, required/optional rules, and Settings URLs were
/// spread across multiple views and services. Pulling that information into a model gives the app
/// a single source of truth for permission semantics, while leaving the actual permission checks in
/// `PermissionManager`.
nonisolated enum PermissionGuidanceStyle: Equatable, Sendable {
    /// Launch System Settings and show Ghostype's drag-and-drop helper overlay.
    case guidedOverlay

    /// Launch System Settings without the overlay. This is useful for lower-priority or legacy
    /// permissions where investing in a richer walkthrough does not meaningfully improve the core
    /// product experience.
    case settingsOnly
}

/// Describes one macOS privacy permission Ghostype can request.
///
/// This type deliberately owns metadata only. It does not know whether a permission is granted;
/// that runtime state belongs to `PermissionManager`.
enum GhostypePermissionKind: String, CaseIterable, Identifiable, Sendable {
    case accessibility = "Privacy_Accessibility"
    case inputMonitoring = "Privacy_ListenEvent"
    case screenRecording = "Privacy_ScreenCapture"

    var id: Self { self }

    var title: String {
        switch self {
        case .accessibility:
            "Accessibility"
        case .inputMonitoring:
            "Input Monitoring"
        case .screenRecording:
            "Screen Recording"
        }
    }

    /// Title for the compact permission rows (menu-bar panel, Settings list), with an "(Optional)"
    /// qualifier appended for enhancement permissions. Those rows reuse the required rows' styling so
    /// the permission reads as a real, grantable permission rather than a separate feature toggle, and
    /// this suffix is the only thing that marks it optional there. Card surfaces (onboarding, the
    /// reminder window) carry their own "Optional" capsule instead, so they keep using `title`.
    var compactRowTitle: String {
        isOptionalEnhancement ? "\(title) (Optional)" : title
    }

    var systemImageName: String {
        switch self {
        case .accessibility:
            "accessibility"
        case .inputMonitoring:
            "keyboard.fill"
        case .screenRecording:
            "rectangle.dashed.badge.record"
        }
    }

    var onboardingSubtitle: String {
        switch self {
        case .accessibility:
            "Read text fields and caret position."
        case .inputMonitoring:
            "Detect typing and accept with Tab."
        case .screenRecording:
            "Optional: capture screen context for richer suggestions."
        }
    }

    var guidanceStyle: PermissionGuidanceStyle {
        switch self {
        case .accessibility, .inputMonitoring, .screenRecording:
            .guidedOverlay
        }
    }

    /// Whether core autocomplete cannot function without this permission. Screen Recording is
    /// excluded: it only enriches suggestions with screenshot-based visual context, and its absence
    /// simply forces the text-only Fast Mode path rather than disabling autocomplete (see
    /// `SuggestionAvailabilityEvaluator.shouldCaptureVisualContext`).
    var isRequiredForAutocomplete: Bool {
        switch self {
        case .accessibility, .inputMonitoring:
            true
        case .screenRecording:
            false
        }
    }

    /// Whether first-run onboarding surfaces this permission as a skippable enhancement instead of a
    /// required step. Currently only Screen Recording, which unlocks visual context but never blocks
    /// autocomplete, so it is shown as optional rather than dropped from onboarding entirely.
    ///
    /// Intentionally independent of `isRequiredForAutocomplete`, not derived from it. The two
    /// booleans encode three onboarding states: required, optional, or hidden. A future permission
    /// that is neither required nor an onboarding enhancement (a purely background capability) should
    /// return `false` from both so it stays out of onboarding entirely; do not assume one is the
    /// negation of the other.
    var isOptionalEnhancement: Bool {
        switch self {
        case .accessibility, .inputMonitoring:
            false
        case .screenRecording:
            true
        }
    }

    /// Uses the same deep-link family Ghostype already shipped with.
    ///
    /// Keeping the existing URL shape is a pragmatic compatibility choice: these links are already
    /// known to work in this app, so the refactor can focus on the new guided experience rather
    /// than changing URL behavior at the same time.
    var settingsURL: URL {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(rawValue)") else {
            preconditionFailure("Invalid System Settings URL for permission \(rawValue)")
        }
        return url
    }
}

// MARK: - macOS version and the renamed Accessibility list

/// A comparable macOS version value.
///
/// Foundation's `OperatingSystemVersion` is a plain struct with no `Equatable` or `Comparable`
/// conformance, so version gates written against it turn into nested major/minor comparisons at
/// every call site. This value type owns that ordering once, and because it is just three integers
/// the permission guidance below stays a pure function of the version: tests can pin every era
/// boundary without a Mac running that macOS.
nonisolated struct MacOSVersion: Equatable, Comparable, Sendable {
    let major: Int
    let minor: Int
    let patch: Int

    init(major: Int, minor: Int, patch: Int = 0) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    init(_ version: OperatingSystemVersion) {
        self.init(major: version.majorVersion, minor: version.minorVersion, patch: version.patchVersion)
    }

    /// The version of macOS this process is running on. The only impure input to the guidance
    /// mapping; everything downstream of it is deterministic.
    static var current: MacOSVersion {
        MacOSVersion(ProcessInfo.processInfo.operatingSystemVersion)
    }

    static func < (lhs: MacOSVersion, rhs: MacOSVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

/// Which Privacy & Security list holds the grant Ghostype's field reading depends on.
///
/// macOS renamed the Accessibility permission twice. The capability Ghostype needs did not change
/// (read the focused field in whichever app has focus), but the list the user must find in System
/// Settings did, and on macOS 27.3 the granting flow changed with it. Existing grants remain in
/// effect across the renames; only new grants use the new names and flow. On macOS 27.3 the
/// "Accessibility" list itself is reserved for assistive technology holding an Apple entitlement,
/// which Ghostype does not have and must not claim, so guidance must never send a 27.3 user there.
nonisolated enum AccessibilityPermissionListEra: Equatable, Sendable {
    /// macOS 26 and earlier: the list is called "Accessibility".
    case legacyAccessibility

    /// macOS 27.0-27.2: the list is called "Device Control & Data Access".
    case deviceControlAndDataAccess

    /// macOS 27.3 and later: new grants go through "System & App Protection Override", where the
    /// user must explicitly choose full access ("Override System Protections") over the
    /// per-app-limited "Choose Apps" option.
    case systemAndAppProtectionOverride

    init(macOSVersion: MacOSVersion) {
        if macOSVersion >= MacOSVersion(major: 27, minor: 3) {
            self = .systemAndAppProtectionOverride
        } else if macOSVersion >= MacOSVersion(major: 27, minor: 0) {
            self = .deviceControlAndDataAccess
        } else {
            self = .legacyAccessibility
        }
    }

    /// The name printed in System Settings, Privacy & Security for this era.
    var systemSettingsListName: String {
        switch self {
        case .legacyAccessibility:
            "Accessibility"
        case .deviceControlAndDataAccess:
            "Device Control & Data Access"
        case .systemAndAppProtectionOverride:
            "System & App Protection Override"
        }
    }

    /// Whether granting requires picking a scope, where only the full-access choice works for
    /// Ghostype. True only on macOS 27.3+, whose flow offers "Choose Apps" alongside
    /// "Override System Protections".
    var requiresFullAccessChoice: Bool {
        self == .systemAndAppProtectionOverride
    }
}

/// Version-correct instructions for granting one permission in System Settings.
///
/// A value, not a view: onboarding cards, the permission reminder, the Settings pane, and the
/// drag-helper overlay all render slices of the same guide, so the steps cannot drift apart
/// between surfaces. `steps` is the full walkthrough for card and pane surfaces;
/// `overlayInstruction` is the one-line version that fits the floating helper next to System
/// Settings.
nonisolated struct PermissionGrantGuide: Equatable, Sendable {
    /// The Privacy & Security list name to look for on this macOS version.
    let systemSettingsListName: String

    /// Ordered steps, written for the app name the user sees in Finder and System Settings
    /// (the dev build is "Ghostype Dev", so callers pass the host app's display name).
    let steps: [String]

    /// Reassurance for users who granted before a macOS update renamed the list. `nil` where the
    /// rename has not happened and the note would only confuse a first-time grant.
    let existingGrantNote: String?

    /// A trap worth naming explicitly, such as a similarly named list that will not work.
    /// `nil` when there is no known wrong turn.
    let warning: String?

    /// One-line instruction for the drag-helper overlay, which has room for a single label.
    let overlayInstruction: String
}

extension GhostypePermissionKind {
    /// The Privacy & Security list that holds this permission on the given macOS version.
    ///
    /// Only the Accessibility capability was renamed; Input Monitoring and Screen Recording keep
    /// their names on every version Ghostype supports, so they fall through to `title`.
    func systemSettingsListName(macOSVersion: MacOSVersion) -> String {
        switch self {
        case .accessibility:
            AccessibilityPermissionListEra(macOSVersion: macOSVersion).systemSettingsListName
        case .inputMonitoring, .screenRecording:
            title
        }
    }

    /// Step-by-step grant instructions for this permission on the given macOS version.
    ///
    /// Pure: the same version and app name always produce the same guide, which is what lets the
    /// era boundaries be unit-tested on any Mac. The steps describe a *new* grant; a user whose
    /// grant already exists never needs them, and surfaces only show them while the permission is
    /// missing, so an established install sees no new nagging after a macOS update.
    func grantGuide(macOSVersion: MacOSVersion, appName: String) -> PermissionGrantGuide {
        switch self {
        case .accessibility:
            accessibilityGrantGuide(
                era: AccessibilityPermissionListEra(macOSVersion: macOSVersion),
                appName: appName
            )
        case .inputMonitoring, .screenRecording:
            PermissionGrantGuide(
                systemSettingsListName: title,
                steps: [
                    "Open System Settings, then Privacy & Security, then \(title).",
                    "Drag \(appName) into the \(title) list, or turn on its switch if it is already listed.",
                    "Quit \(appName) completely, then reopen it."
                ],
                existingGrantNote: nil,
                warning: nil,
                overlayInstruction: "Drag \(appName) to the list above to allow \(title)"
            )
        }
    }

    private func accessibilityGrantGuide(
        era: AccessibilityPermissionListEra,
        appName: String
    ) -> PermissionGrantGuide {
        // Grants made before a rename stay in effect, so a user who already allowed Ghostype
        // does not need to grant again after updating macOS. The note only exists in the renamed
        // eras; on macOS 26 and earlier there is nothing to reassure anyone about.
        let existingGrantNote = era == .legacyAccessibility
            ? nil
            : "Already granted \(appName) before updating macOS? Your existing grant stays in " +
                "effect under the new name; you do not need to grant it again."

        switch era {
        case .legacyAccessibility:
            return PermissionGrantGuide(
                systemSettingsListName: era.systemSettingsListName,
                steps: [
                    "Open System Settings, then Privacy & Security, then Accessibility.",
                    "Drag \(appName) into the Accessibility list, or turn on its switch if it is already listed.",
                    "Quit \(appName) completely, then reopen it."
                ],
                existingGrantNote: existingGrantNote,
                warning: nil,
                overlayInstruction: "Drag \(appName) to the list above to allow Accessibility"
            )

        case .deviceControlAndDataAccess:
            return PermissionGrantGuide(
                systemSettingsListName: era.systemSettingsListName,
                steps: [
                    "Open System Settings, then Privacy & Security, then Device Control & Data Access.",
                    "Drag \(appName) into the Device Control & Data Access list, or turn on its switch " +
                        "if it is already listed.",
                    "Quit \(appName) completely, then reopen it."
                ],
                existingGrantNote: existingGrantNote,
                warning: nil,
                overlayInstruction: "Drag \(appName) into the Device Control & Data Access list above"
            )

        case .systemAndAppProtectionOverride:
            return PermissionGrantGuide(
                systemSettingsListName: era.systemSettingsListName,
                steps: [
                    "Open System Settings, then Privacy & Security, then System & App Protection Override.",
                    "Click +, then add \(appName). It may already be listed under Recently Requested.",
                    "Choose Override System Protections for full access. Choose Apps limits \(appName) " +
                        "to picked apps and will not work, because \(appName) reads the field in " +
                        "whichever app you are typing in.",
                    "Confirm the warnings and enter your admin password.",
                    "Quit \(appName) completely, then reopen it."
                ],
                existingGrantNote: existingGrantNote,
                warning: "The Accessibility list on macOS 27.3 is for assistive technology only. " +
                    "\(appName) belongs in System & App Protection Override.",
                overlayInstruction: "Add \(appName) with +, choose Override System Protections"
            )
        }
    }
}
