import XCTest
@testable import Ghostype

/// Tests for multi-language support: normalization, the soft prompt hint (which must never *force* a
/// language), one-time legacy migration, and how the hint renders into both prompt backends.
final class LanguageSupportTests: XCTestCase {

    // MARK: - normalize

    func test_normalize_trimsDropsEmptiesAndDedupesCaseInsensitively() {
        XCTAssertEqual(
            LanguageCatalog.normalize(["  German ", "", "  ", "english", "English", "GERMAN"]),
            ["German", "english"]
        )
    }

    func test_normalize_truncatesToMaxLength() {
        let long = String(repeating: "a", count: LanguageCatalog.maxLanguageLength + 10)
        XCTAssertEqual(LanguageCatalog.normalize([long]).first?.count, LanguageCatalog.maxLanguageLength)
    }

    func test_normalize_capsCount() {
        let many = (0..<(LanguageCatalog.maxLanguages + 5)).map { "lang\($0)" }
        XCTAssertEqual(LanguageCatalog.normalize(many).count, LanguageCatalog.maxLanguages)
    }

    func test_commonLanguages_haveUniqueCodesAndNames() {
        // Codes drive the legacy migration and names are what gets stored; a duplicate of either
        // would make one palette chip shadow another.
        let codes = LanguageCatalog.commonLanguages.map(\.code)
        let names = LanguageCatalog.commonLanguages.map { $0.name.lowercased() }
        XCTAssertEqual(Set(codes).count, codes.count)
        XCTAssertEqual(Set(names).count, names.count)
    }

    func test_effectiveTokensPerWord_normalizesBeforeMatching() {
        // Case/whitespace duplicates collapse to one language, which then wins its own factor
        // instead of being treated as a multi-language set.
        XCTAssertEqual(LanguageCatalog.effectiveTokensPerWord(for: [" german ", "German"]), 1.7)
    }

    // MARK: - promptInstruction

    func test_promptInstruction_emptyReturnsNil() {
        XCTAssertNil(LanguageCatalog.promptInstruction(for: []))
        XCTAssertNil(LanguageCatalog.promptInstruction(for: ["   "]))
    }

    func test_promptInstruction_isSoftHintNotForce() throws {
        let hint = try XCTUnwrap(LanguageCatalog.promptInstruction(for: ["German", "English"]))
        // Both names appear, joined for the statement and the fallback clause.
        XCTAssertTrue(hint.contains("German and English"))
        XCTAssertTrue(hint.contains("German or English"))
        // It must defer to the surrounding text, never force a single language. The old behavior
        // ("Always write the continuation in …") would break a code-switcher's other language.
        XCTAssertTrue(hint.contains("Match the language of the text before the caret"))
        XCTAssertFalse(hint.contains("Always write"))
    }

    func test_promptInstruction_singleLanguageReadsNaturally() {
        let hint = LanguageCatalog.promptInstruction(for: ["German"])
        XCTAssertEqual(hint, "The user usually writes in German. Match the language of the text before "
            + "the caret. If that text is too short or ambiguous to tell, write in German.")
    }

    func test_promptInstruction_threeLanguagesUseOxfordComma() {
        XCTAssertEqual(
            LanguageCatalog.promptInstruction(for: ["German", "English", "Spanish"]),
            "The user usually writes in German, English, and Spanish. Match the language of the text "
                + "before the caret. If that text is too short or ambiguous to tell, write in German, "
                + "English, or Spanish."
        )
    }

    // MARK: - British English default

    func test_defaultLanguages_isBritishEnglish() {
        // Locks the clean-install default: British English, not generic "English".
        // This is a literal assertion (not self-referential against the constant) so
        // a future refactor can't silently change the default with a green suite.
        XCTAssertEqual(LanguageCatalog.defaultLanguages, ["British English"])
    }

    func test_promptInstruction_britishEnglishIncludesSpellingGuidance() throws {
        let hint = try XCTUnwrap(LanguageCatalog.promptInstruction(for: ["British English"]))
        XCTAssertTrue(hint.contains("British English"))
        // The spelling sentence steers the model away from American forms (color/organize)
        // when the surrounding text is too short to tell.
        XCTAssertTrue(hint.contains("British spelling"))
        XCTAssertTrue(hint.contains("colour"))
    }

    func test_promptInstruction_americanEnglishHasNoSpellingGuidance() throws {
        let hint = try XCTUnwrap(LanguageCatalog.promptInstruction(for: ["English"]))
        XCTAssertFalse(hint.contains("British spelling"))
    }

    /// Measured with Gemma 4: the full hint turned the sentence after a Spanish, German or Romanian one
    /// into English (8 of 40), and even the spelling line did when another language was listed.
    func test_basePromptCarriesOnlyTheBritishSpellingLine() {
        func prompt(_ languages: [String]) -> String {
            SuggestionRequestFactory.buildRequest(
                context: GhostypeTestFixtures.focusedInputContext(precedingText: "Ne vedem vineri. "),
                settings: GhostypeTestFixtures.settingsSnapshot(responseLanguages: languages),
                configuration: .standard
            ).request.prompt
        }
        let spelling = "British spelling: colour, favour, organise, centre, travelled.\n\n"
        XCTAssertEqual(prompt(["British English"]), spelling + prompt([]))
        XCTAssertEqual(prompt(["British English", "English"]), spelling + prompt([]))
        XCTAssertEqual(prompt(["English", "Romanian"]), prompt([]))
        XCTAssertEqual(prompt(["British English", "Spanish"]), prompt([]))
    }

    // MARK: - migration

    func test_migration_knownNonEnglishCodeBecomesThatLanguage() {
        XCTAssertEqual(LanguageCatalog.migratedLanguages(fromLegacyCode: "de"), ["German"])
        XCTAssertEqual(LanguageCatalog.migratedLanguages(fromLegacyCode: "zh-Hans"), ["Simplified Chinese"])
    }

    func test_migration_englishAndUnknownCodesBecomeEmpty() {
        // English was the old "no override" default, so it migrates to no declared languages.
        XCTAssertEqual(LanguageCatalog.migratedLanguages(fromLegacyCode: "en"), [])
        XCTAssertEqual(LanguageCatalog.migratedLanguages(fromLegacyCode: "tlh"), [])
    }

    // MARK: - rendering

    func test_foundationModelInstructions_includeLanguageHint() {
        let request = GhostypeTestFixtures.suggestionRequest(
            languageInstruction: LanguageCatalog.promptInstruction(for: ["Japanese"])
        )
        let instructions = FoundationModelPromptRenderer.sessionInstructions(for: request)

        XCTAssertTrue(instructions.contains("Japanese"))
    }
}

/// Verifies the one-time upgrade path wired into `SuggestionSettingsModel.init`: a user who picked a
/// language in the old single-select UI must not silently lose it. The pure mapping is covered above;
/// this guards that init reads the legacy key and persists the migrated value under the new key.
/// Key strings are hardcoded on purpose — they mirror the model's private defaults keys, so a rename
/// that would orphan existing users fails here.
@MainActor
final class LanguageMigrationTests: XCTestCase {

    // These run `async` (despite not awaiting) to match the other app-hosted tests: a synchronous
    // @MainActor test blocks the main actor while the host app is still doing its own main-actor
    // startup, which can crash the native runtime. Yielding cooperatively avoids that.
    func test_init_migratesLegacySingleLanguageIntoArray() async {
        let defaults = makeUserDefaults()
        defaults.set("de", forKey: "ghostypeResponseLanguage")

        let settings = SuggestionSettingsModel(configuration: .standard, userDefaults: defaults)

        XCTAssertEqual(settings.responseLanguages, ["German"])
        // Persisted under the new key so the migration only runs once.
        XCTAssertEqual(defaults.stringArray(forKey: "ghostypeResponseLanguages"), ["German"])
    }

    func test_init_migratesLegacyEnglishToNoDeclaredLanguages() async {
        let defaults = makeUserDefaults()
        defaults.set("en", forKey: "ghostypeResponseLanguage")

        let settings = SuggestionSettingsModel(configuration: .standard, userDefaults: defaults)

        // English was the old "no override" default; it must not become a spurious declared language.
        XCTAssertEqual(settings.responseLanguages, [])
    }

    func test_init_prefersNewMultiLanguageValueOverLegacy() async {
        let defaults = makeUserDefaults()
        defaults.set("de", forKey: "ghostypeResponseLanguage")
        defaults.set(["French", "Italian"], forKey: "ghostypeResponseLanguages")

        let settings = SuggestionSettingsModel(configuration: .standard, userDefaults: defaults)

        XCTAssertEqual(settings.responseLanguages, ["French", "Italian"])
    }

    private func makeUserDefaults() -> UserDefaults {
        let suiteName = "LanguageMigrationTests-\(UUID().uuidString)"
        guard let userDefaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Expected an isolated UserDefaults suite")
            return .standard
        }

        userDefaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { userDefaults.removePersistentDomain(forName: suiteName) }
        return userDefaults
    }
}
