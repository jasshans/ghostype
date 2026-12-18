import XCTest
@testable import Ghostype

/// Pins the permission metadata the onboarding, menu, and Settings permission rows render. The raw
/// values double as System Settings deep-link anchors, so they are a compatibility contract.
final class GhostypePermissionKindTests: XCTestCase {

    func test_allCases_listsPermissionsInOnboardingOrderWithPrivacyAnchorRawValues() {
        XCTAssertEqual(GhostypePermissionKind.allCases, [.accessibility, .inputMonitoring, .screenRecording])
        XCTAssertEqual(GhostypePermissionKind.accessibility.rawValue, "Privacy_Accessibility")
        XCTAssertEqual(GhostypePermissionKind.inputMonitoring.rawValue, "Privacy_ListenEvent")
        XCTAssertEqual(GhostypePermissionKind.screenRecording.rawValue, "Privacy_ScreenCapture")
    }

    func test_presentationCopy_isPinnedPerPermission() {
        let expectations: [(kind: GhostypePermissionKind, title: String, image: String, subtitle: String)] = [
            (.accessibility, "Accessibility", "accessibility", "Read text fields and caret position."),
            (.inputMonitoring, "Input Monitoring", "keyboard.fill", "Detect typing and accept with Tab."),
            (
                .screenRecording,
                "Screen Recording",
                "rectangle.dashed.badge.record",
                "Optional: capture screen context for richer suggestions."
            )
        ]

        for expectation in expectations {
            XCTAssertEqual(expectation.kind.title, expectation.title, "\(expectation.kind) title")
            XCTAssertEqual(expectation.kind.systemImageName, expectation.image, "\(expectation.kind) image")
            XCTAssertEqual(expectation.kind.onboardingSubtitle, expectation.subtitle, "\(expectation.kind) subtitle")
        }
    }

    func test_settingsURL_usesExpectedDeepLinkFormat() {
        for kind in GhostypePermissionKind.allCases {
            let expected = "x-apple.systempreferences:com.apple.preference.security?\(kind.rawValue)"
            XCTAssertEqual(kind.settingsURL.absoluteString, expected)
        }
    }

    func test_guidanceStyle_isGuidedOverlayForAllCases() {
        for kind in GhostypePermissionKind.allCases {
            XCTAssertEqual(kind.guidanceStyle, .guidedOverlay, "\(kind)")
        }
    }

    func test_isRequiredForAutocomplete_isTrueOnlyForCoreInputPermissions() {
        XCTAssertTrue(GhostypePermissionKind.accessibility.isRequiredForAutocomplete)
        XCTAssertTrue(GhostypePermissionKind.inputMonitoring.isRequiredForAutocomplete)
        // Screen Recording is optional: missing it forces the text-only Fast Mode path rather than
        // disabling autocomplete.
        XCTAssertFalse(GhostypePermissionKind.screenRecording.isRequiredForAutocomplete)
    }

    func test_isOptionalEnhancement_isTrueOnlyForScreenRecording() {
        XCTAssertTrue(GhostypePermissionKind.screenRecording.isOptionalEnhancement)
        XCTAssertFalse(GhostypePermissionKind.accessibility.isOptionalEnhancement)
        XCTAssertFalse(GhostypePermissionKind.inputMonitoring.isOptionalEnhancement)
    }

    func test_compactRowTitle_appendsOptionalQualifierOnlyForEnhancements() {
        // Compact rows reuse the required rows' styling, so this suffix is the only thing that
        // marks Screen Recording as optional there.
        XCTAssertEqual(GhostypePermissionKind.accessibility.compactRowTitle, "Accessibility")
        XCTAssertEqual(GhostypePermissionKind.inputMonitoring.compactRowTitle, "Input Monitoring")
        XCTAssertEqual(GhostypePermissionKind.screenRecording.compactRowTitle, "Screen Recording (Optional)")
    }
}

/// Pins the screenshot/OCR budgets and the engine-to-profile privacy mapping.
final class VisualContextModelTests: XCTestCase {

    func test_defaultConfiguration_hasExpectedValues() {
        let config = VisualContextConfiguration.default
        XCTAssertEqual(config.snapshotDimension, 700)
        // 1200 is the measured-tradeoff OCR input cap; see the rationale on the default config.
        XCTAssertEqual(config.maxImageDimension, 1200)
        XCTAssertEqual(config.minRecognizedCharacterCount, 12)
        XCTAssertEqual(config.maxRecognizedCharacters, 5000)
        XCTAssertEqual(config.maxSummaryCharacters, 1500)
        XCTAssertFalse(config.capturesEntireWindow)
    }

    func test_localConfiguration_widensCaptureAndBudgetsForOnDeviceEngines() {
        let config = VisualContextConfiguration.local
        XCTAssertEqual(config.snapshotDimension, 700)
        XCTAssertEqual(config.maxImageDimension, 2400)
        XCTAssertEqual(config.minRecognizedCharacterCount, 12)
        XCTAssertEqual(config.maxRecognizedCharacters, 12000)
        XCTAssertEqual(config.maxSummaryCharacters, 4000)
        XCTAssertTrue(config.capturesEntireWindow)
    }

    func test_forEngine_keepsTheNetworkEndpointOnTheNarrowDefaultProfile() {
        // Choosing a network backend is not consent to send a wider screenshot's worth of text.
        XCTAssertEqual(VisualContextConfiguration.forEngine(.openAICompatible), .default)
        XCTAssertEqual(VisualContextConfiguration.forEngine(.appleIntelligence), .local)
        XCTAssertEqual(VisualContextConfiguration.forEngine(.llamaOpenSource), .local)
    }
}

/// Pins the macOS-version mapping behind the renamed Accessibility permission. macOS 27.0 renamed
/// the Privacy & Security list to "Device Control & Data Access" and 27.3 renamed it again to
/// "System & App Protection Override" with a new granting flow, so the era boundaries are a
/// compatibility contract: an off-by-one here sends users to a list that does not exist on their
/// Mac, or worse, to the assistive-technology-only Accessibility list on 27.3.
final class AccessibilityPermissionListEraTests: XCTestCase {

    func test_era_mapsBoundaryVersionsToTheRightList() {
        let expectations: [(version: MacOSVersion, era: AccessibilityPermissionListEra)] = [
            (MacOSVersion(major: 14, minor: 0), .legacyAccessibility),
            (MacOSVersion(major: 15, minor: 7, patch: 1), .legacyAccessibility),
            (MacOSVersion(major: 26, minor: 0), .legacyAccessibility),
            (MacOSVersion(major: 26, minor: 5, patch: 2), .legacyAccessibility),
            // The last 26.x release must stay legacy no matter how high the minor climbs.
            (MacOSVersion(major: 26, minor: 99), .legacyAccessibility),
            (MacOSVersion(major: 27, minor: 0), .deviceControlAndDataAccess),
            (MacOSVersion(major: 27, minor: 1), .deviceControlAndDataAccess),
            (MacOSVersion(major: 27, minor: 2, patch: 9), .deviceControlAndDataAccess),
            (MacOSVersion(major: 27, minor: 3), .systemAndAppProtectionOverride),
            (MacOSVersion(major: 27, minor: 3, patch: 1), .systemAndAppProtectionOverride),
            (MacOSVersion(major: 27, minor: 10), .systemAndAppProtectionOverride),
            (MacOSVersion(major: 28, minor: 0), .systemAndAppProtectionOverride)
        ]

        for expectation in expectations {
            XCTAssertEqual(
                AccessibilityPermissionListEra(macOSVersion: expectation.version),
                expectation.era,
                "macOS \(expectation.version.major).\(expectation.version.minor).\(expectation.version.patch)"
            )
        }
    }

    func test_listName_matchesTheNamePrintedInSystemSettingsPerEra() {
        XCTAssertEqual(
            AccessibilityPermissionListEra.legacyAccessibility.systemSettingsListName,
            "Accessibility"
        )
        XCTAssertEqual(
            AccessibilityPermissionListEra.deviceControlAndDataAccess.systemSettingsListName,
            "Device Control & Data Access"
        )
        XCTAssertEqual(
            AccessibilityPermissionListEra.systemAndAppProtectionOverride.systemSettingsListName,
            "System & App Protection Override"
        )
    }

    func test_requiresFullAccessChoice_isTrueOnlyForTheOverrideEra() {
        // Only the 27.3 flow asks the user to pick a scope; earlier eras have no wrong choice
        // to warn about.
        XCTAssertFalse(AccessibilityPermissionListEra.legacyAccessibility.requiresFullAccessChoice)
        XCTAssertFalse(AccessibilityPermissionListEra.deviceControlAndDataAccess.requiresFullAccessChoice)
        XCTAssertTrue(AccessibilityPermissionListEra.systemAndAppProtectionOverride.requiresFullAccessChoice)
    }

    func test_macOSVersion_ordersByMajorThenMinorThenPatch() {
        XCTAssertLessThan(MacOSVersion(major: 26, minor: 9), MacOSVersion(major: 27, minor: 0))
        XCTAssertLessThan(MacOSVersion(major: 27, minor: 2, patch: 9), MacOSVersion(major: 27, minor: 3))
        XCTAssertLessThan(MacOSVersion(major: 27, minor: 3), MacOSVersion(major: 27, minor: 3, patch: 1))
        XCTAssertEqual(MacOSVersion(major: 27, minor: 3), MacOSVersion(major: 27, minor: 3, patch: 0))
    }
}

/// Pins the per-version grant instructions the onboarding cards, Settings pane, and drag-helper
/// overlay render, so copy edits cannot silently send a user to the wrong list.
final class PermissionGrantGuideTests: XCTestCase {

    func test_accessibilityGuide_onMacOS26_usesTheAccessibilityListAndDragFlow() {
        let guide = GhostypePermissionKind.accessibility.grantGuide(
            macOSVersion: MacOSVersion(major: 26, minor: 1),
            appName: "Ghostype"
        )

        XCTAssertEqual(guide.systemSettingsListName, "Accessibility")
        XCTAssertTrue(guide.steps.contains { $0.contains("Privacy & Security, then Accessibility") })
        XCTAssertTrue(guide.steps.contains { $0.contains("Drag Ghostype into the Accessibility list") })
        XCTAssertTrue(guide.steps.contains { $0.contains("Quit Ghostype completely, then reopen it") })
        // No rename has happened on 26, so there is no existing-grant reassurance to give and no
        // wrong list to warn about.
        XCTAssertNil(guide.existingGrantNote)
        XCTAssertNil(guide.warning)
        XCTAssertEqual(guide.overlayInstruction, "Drag Ghostype to the list above to allow Accessibility")
    }

    func test_accessibilityGuide_onMacOS270To272_namesDeviceControlAndDataAccess() {
        for minor in [0, 1, 2] {
            let guide = GhostypePermissionKind.accessibility.grantGuide(
                macOSVersion: MacOSVersion(major: 27, minor: minor),
                appName: "Ghostype"
            )

            XCTAssertEqual(guide.systemSettingsListName, "Device Control & Data Access", "27.\(minor)")
            XCTAssertTrue(
                guide.steps.contains { $0.contains("Device Control & Data Access") },
                "27.\(minor) steps name the renamed list"
            )
            XCTAssertFalse(
                guide.steps.contains { $0.contains("then Accessibility") },
                "27.\(minor) steps must not send the user to the old list name"
            )
            XCTAssertNotNil(guide.existingGrantNote, "27.\(minor) reassures existing grants")
            XCTAssertNil(guide.warning, "27.\(minor) has no scope choice to warn about")
        }
    }

    func test_accessibilityGuide_onMacOS273_walksTheOverrideFlow() {
        let guide = GhostypePermissionKind.accessibility.grantGuide(
            macOSVersion: MacOSVersion(major: 27, minor: 3),
            appName: "Ghostype"
        )

        XCTAssertEqual(guide.systemSettingsListName, "System & App Protection Override")
        XCTAssertTrue(guide.steps.contains { $0.contains("System & App Protection Override") })
        XCTAssertTrue(guide.steps.contains { $0.contains("Click +") && $0.contains("Recently Requested") })
        // The scope choice is the step most likely to be gotten wrong: "Choose Apps" looks like
        // the safer option but cannot work for global field reading.
        XCTAssertTrue(guide.steps.contains { $0.contains("Override System Protections for full access") })
        XCTAssertTrue(guide.steps.contains { $0.contains("Choose Apps") && $0.contains("will not work") })
        XCTAssertTrue(guide.steps.contains { $0.contains("admin password") })
        XCTAssertTrue(guide.steps.contains { $0.contains("Quit Ghostype completely, then reopen it") })
        // The 27.3 Accessibility list is assistive-technology-only; the guide must say so.
        XCTAssertTrue(guide.warning?.contains("assistive technology only") == true)
        XCTAssertNotNil(guide.existingGrantNote)
        XCTAssertEqual(
            guide.overlayInstruction,
            "Add Ghostype with +, choose Override System Protections"
        )
    }

    func test_accessibilityGuide_usesTheHostAppNameSoTheDevBuildReadsCorrectly() {
        let guide = GhostypePermissionKind.accessibility.grantGuide(
            macOSVersion: MacOSVersion(major: 27, minor: 3),
            appName: "Ghostype Dev"
        )

        XCTAssertTrue(guide.steps.contains { $0.contains("add Ghostype Dev") })
        XCTAssertTrue(guide.overlayInstruction.contains("Ghostype Dev"))
        XCTAssertFalse(guide.steps.contains { $0.contains("add Ghostype.") })
    }

    func test_otherPermissions_keepTheirListNamesOnEveryVersion() {
        // Only the Accessibility capability was renamed. Input Monitoring and Screen Recording
        // guidance must not pick up era names by accident.
        for version in [MacOSVersion(major: 26, minor: 0), MacOSVersion(major: 27, minor: 3)] {
            for kind in [GhostypePermissionKind.inputMonitoring, .screenRecording] {
                let guide = kind.grantGuide(macOSVersion: version, appName: "Ghostype")
                XCTAssertEqual(guide.systemSettingsListName, kind.title, "\(kind) on \(version.major)")
                XCTAssertEqual(kind.systemSettingsListName(macOSVersion: version), kind.title)
                XCTAssertNil(guide.warning)
                XCTAssertNil(guide.existingGrantNote)
            }
        }
    }

    func test_systemSettingsListName_forAccessibilityFollowsTheEra() {
        XCTAssertEqual(
            GhostypePermissionKind.accessibility.systemSettingsListName(
                macOSVersion: MacOSVersion(major: 26, minor: 2)
            ),
            "Accessibility"
        )
        XCTAssertEqual(
            GhostypePermissionKind.accessibility.systemSettingsListName(
                macOSVersion: MacOSVersion(major: 27, minor: 2)
            ),
            "Device Control & Data Access"
        )
        XCTAssertEqual(
            GhostypePermissionKind.accessibility.systemSettingsListName(
                macOSVersion: MacOSVersion(major: 27, minor: 3)
            ),
            "System & App Protection Override"
        )
    }
}
